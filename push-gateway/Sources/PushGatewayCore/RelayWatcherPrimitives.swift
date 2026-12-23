//
// RelayWatcherPrimitives.swift
// PushGatewayCore
//
// Bounded inbound frame budget, async APNs delivery concurrency limiter, and
// serialized URLSessionWebSocketTask frame sender for RelayWatcher.
//
// This is free and unencumbered software released into the public domain.
//

import Dispatch
import Foundation
import Synchronization

extension RelayWatcher {
    internal final class RelayIngressBudget: Sendable {
        private static let dropReportIntervalSeconds: TimeInterval = 60

        private struct State: Sendable {
            var queuedBytes = 0
            var droppedFrames = 0
            var reportedDrops = 0
            var lastDropReportAt: Date?
        }

        private let state = Mutex(State())
        private let maxQueuedBytes: Int
        private let controlReserveBytes: Int

        init(maxQueuedBytes: Int, controlReserveBytes: Int = 64 * 1024) {
            self.maxQueuedBytes = max(1, maxQueuedBytes)
            self.controlReserveBytes = max(0, controlReserveBytes)
        }

        func tryReserve(byteCount: Int, isControlFrame: Bool = false) -> Bool {
            guard byteCount > 0 else { return true }
            let cap = isControlFrame ? (maxQueuedBytes + controlReserveBytes) : maxQueuedBytes
            return state.withLock { state in
                guard state.queuedBytes + byteCount <= cap else {
                    state.droppedFrames += 1
                    return false
                }
                state.queuedBytes += byteCount
                return true
            }
        }

        func release(byteCount: Int) {
            guard byteCount > 0 else { return }
            state.withLock { state in
                state.queuedBytes = max(0, state.queuedBytes - byteCount)
            }
        }

        /// Returns the drops since the last report, or `nil` when no report is due.
        /// The limit keeps a burst from writing one log line per frame.
        func takeDropReport(now: Date) -> Int? {
            state.withLock { state in
                guard state.droppedFrames > state.reportedDrops else { return nil }
                if let last = state.lastDropReportAt, now.timeIntervalSince(last) < Self.dropReportIntervalSeconds {
                    return nil
                }
                let count = state.droppedFrames - state.reportedDrops
                state.reportedDrops = state.droppedFrames
                state.lastDropReportAt = now
                return count
            }
        }

        var totalDroppedFrames: Int { state.withLock { $0.droppedFrames } }
    }

    /// Cancellation-safe async concurrency semaphore bounding concurrent outbound APNs requests,
    /// using an amortized-O(1) head-indexed FIFO queue with cancellation tombstones and compaction.
    internal final class AsyncDeliveryLimiter: Sendable {
        private enum FastAcquire {
            case acquired
            case rejected
            case queued(UInt64)
        }

        private struct State: Sendable {
            var active = 0
            var isClosed = false
            var nextWaiterID: UInt64 = 1
            var waiterQueue: [UInt64] = []
            var headIndex = 0
            var waitersByID: [UInt64: CheckedContinuation<Bool, Never>] = [:]

            mutating func compactQueueIfNeeded() {
                if waitersByID.isEmpty {
                    if !waiterQueue.isEmpty {
                        waiterQueue.removeAll(keepingCapacity: waiterQueue.capacity <= 1024)
                        headIndex = 0
                    }
                    return
                }
                let remaining = waiterQueue.count - headIndex
                if headIndex >= 64 && headIndex * 2 >= waiterQueue.count {
                    waiterQueue.removeFirst(headIndex)
                    headIndex = 0
                } else if remaining >= 64 && remaining > waitersByID.count * 2 {
                    var compacted: [UInt64] = []
                    compacted.reserveCapacity(waitersByID.count)
                    for idx in headIndex..<waiterQueue.count {
                        let id = waiterQueue[idx]
                        if waitersByID[id] != nil {
                            compacted.append(id)
                        }
                    }
                    waiterQueue = compacted
                    headIndex = 0
                }
            }
        }

        private let state = Mutex(State())
        private let limit: Int

        init(limit: Int) {
            self.limit = max(1, limit)
        }

        func reopen() {
            state.withLock {
                $0.isClosed = false
            }
        }

        func close() {
            let pending: [CheckedContinuation<Bool, Never>] = state.withLock { state in
                state.isClosed = true
                var list: [CheckedContinuation<Bool, Never>] = []
                list.reserveCapacity(state.waitersByID.count)
                for idx in state.headIndex..<state.waiterQueue.count {
                    if let cont = state.waitersByID.removeValue(forKey: state.waiterQueue[idx]) {
                        list.append(cont)
                    }
                }
                state.waiterQueue.removeAll()
                state.headIndex = 0
                state.waitersByID.removeAll()
                return list
            }
            for cont in pending {
                cont.resume(returning: false)
            }
        }

        func acquire() async -> Bool {
            if Task.isCancelled { return false }
            let fast: FastAcquire = state.withLock { state in
                if state.isClosed { return .rejected }
                if state.active < limit {
                    state.active += 1
                    return .acquired
                }
                let id = state.nextWaiterID
                state.nextWaiterID &+= 1
                return .queued(id)
            }
            switch fast {
            case .acquired:
                return true
            case .rejected:
                return false
            case .queued(let waiterID):
                return await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        let immediate: Bool? = state.withLock { state in
                            if state.isClosed || Task.isCancelled {
                                return false
                            }
                            if state.active < limit {
                                state.active += 1
                                return true
                            }
                            state.waiterQueue.append(waiterID)
                            state.waitersByID[waiterID] = continuation
                            return nil
                        }
                        if let immediate {
                            continuation.resume(returning: immediate)
                        }
                    }
                } onCancel: {
                    let cancelled: CheckedContinuation<Bool, Never>? = state.withLock { state in
                        let cont = state.waitersByID.removeValue(forKey: waiterID)
                        state.compactQueueIfNeeded()
                        return cont
                    }
                    cancelled?.resume(returning: false)
                }
            }
        }

        func release() {
            let nextWaiter: CheckedContinuation<Bool, Never>? = state.withLock { state in
                while state.headIndex < state.waiterQueue.count {
                    let id = state.waiterQueue[state.headIndex]
                    state.headIndex += 1
                    if let cont = state.waitersByID.removeValue(forKey: id) {
                        state.compactQueueIfNeeded()
                        return cont
                    }
                }
                if !state.waiterQueue.isEmpty {
                    state.waiterQueue.removeAll(keepingCapacity: state.waiterQueue.capacity <= 1024)
                    state.headIndex = 0
                }
                if state.active > 0 {
                    state.active -= 1
                }
                return nil
            }
            nextWaiter?.resume(returning: true)
        }

        internal var queuedSlotCountForTesting: Int {
            state.withLock { $0.waiterQueue.count }
        }
    }

    #if !os(Linux)
    /// Enforces strict FIFO wire ordering for outbound `URLSessionWebSocketTask.send` calls.
    internal final class SerialWebSocketTaskSender: Sendable {
        private struct State: Sendable {
            var queue: [String] = []
            var isSending = false
            var isClosed = false
        }

        private let state = Mutex(State())
        private let task: URLSessionWebSocketTask

        init(task: URLSessionWebSocketTask) {
            self.task = task
        }

        func enqueue(_ frames: [String]) {
            guard !frames.isEmpty else { return }
            let firstToSend: String? = state.withLock { state in
                guard !state.isClosed else { return nil }
                state.queue.append(contentsOf: frames)
                guard !state.isSending else { return nil }
                state.isSending = true
                return state.queue.removeFirst()
            }
            if let frame = firstToSend {
                sendNext(frame)
            }
        }

        func cancel() {
            state.withLock { state in
                state.isClosed = true
                state.queue.removeAll()
            }
        }

        private func sendNext(_ frame: String) {
            task.send(.string(frame)) { [weak self] error in
                guard let self else { return }
                let next: String? = self.state.withLock { state in
                    if error != nil || state.isClosed || state.queue.isEmpty {
                        state.isSending = false
                        if error != nil {
                            state.queue.removeAll()
                        }
                        return nil
                    }
                    return state.queue.removeFirst()
                }
                if let next {
                    self.sendNext(next)
                }
            }
        }
    }
    #endif
}
