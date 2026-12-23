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

extension RelayWatcher {
    internal final class RelayIngressBudget: @unchecked Sendable {
        private let lock = NSLock()
        private let maxQueuedBytes: Int
        private let controlReserveBytes: Int
        private var queuedBytes = 0
        private var droppedFrames = 0

        init(maxQueuedBytes: Int, controlReserveBytes: Int = 64 * 1024) {
            self.maxQueuedBytes = max(1, maxQueuedBytes)
            self.controlReserveBytes = max(0, controlReserveBytes)
        }

        func tryReserve(byteCount: Int, isControlFrame: Bool = false) -> Bool {
            guard byteCount > 0 else { return true }
            let cap = isControlFrame ? (maxQueuedBytes + controlReserveBytes) : maxQueuedBytes
            return lock.withLock {
                guard queuedBytes + byteCount <= cap else {
                    droppedFrames += 1
                    return false
                }
                queuedBytes += byteCount
                return true
            }
        }

        func release(byteCount: Int) {
            guard byteCount > 0 else { return }
            lock.withLock {
                queuedBytes = max(0, queuedBytes - byteCount)
            }
        }

        var currentQueuedBytes: Int { lock.withLock { queuedBytes } }
        var totalDroppedFrames: Int { lock.withLock { droppedFrames } }
    }

    /// Cancellation-safe async concurrency semaphore bounding concurrent outbound APNs requests,
    /// using an amortized-O(1) head-indexed FIFO queue with cancellation tombstones and compaction.
    internal final class AsyncDeliveryLimiter: @unchecked Sendable {
        private enum FastAcquire {
            case acquired
            case rejected
            case queued(UInt64)
        }

        private let lock = NSLock()
        private let limit: Int
        private var active = 0
        private var isClosed = false
        private var nextWaiterID: UInt64 = 1
        private var waiterQueue: [UInt64] = []
        private var headIndex = 0
        private var waitersByID: [UInt64: CheckedContinuation<Bool, Never>] = [:]

        init(limit: Int) {
            self.limit = max(1, limit)
        }

        func reopen() {
            lock.withLock {
                isClosed = false
            }
        }

        func close() {
            let pending: [CheckedContinuation<Bool, Never>] = lock.withLock {
                isClosed = true
                var list: [CheckedContinuation<Bool, Never>] = []
                list.reserveCapacity(waitersByID.count)
                for idx in headIndex..<waiterQueue.count {
                    if let cont = waitersByID.removeValue(forKey: waiterQueue[idx]) {
                        list.append(cont)
                    }
                }
                waiterQueue.removeAll()
                headIndex = 0
                waitersByID.removeAll()
                return list
            }
            for cont in pending {
                cont.resume(returning: false)
            }
        }

        func acquire() async -> Bool {
            if Task.isCancelled { return false }
            let fast: FastAcquire = lock.withLock {
                if isClosed { return .rejected }
                if active < limit {
                    active += 1
                    return .acquired
                }
                let id = nextWaiterID
                nextWaiterID &+= 1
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
                        let immediate: Bool? = lock.withLock {
                            if isClosed || Task.isCancelled {
                                return false
                            }
                            if active < limit {
                                active += 1
                                return true
                            }
                            waiterQueue.append(waiterID)
                            waitersByID[waiterID] = continuation
                            return nil
                        }
                        if let immediate {
                            continuation.resume(returning: immediate)
                        }
                    }
                } onCancel: {
                    let cancelled: CheckedContinuation<Bool, Never>? = lock.withLock {
                        let cont = waitersByID.removeValue(forKey: waiterID)
                        compactQueueIfNeededLocked()
                        return cont
                    }
                    cancelled?.resume(returning: false)
                }
            }
        }

        func release() {
            let nextWaiter: CheckedContinuation<Bool, Never>? = lock.withLock {
                while headIndex < waiterQueue.count {
                    let id = waiterQueue[headIndex]
                    headIndex += 1
                    if let cont = waitersByID.removeValue(forKey: id) {
                        compactQueueIfNeededLocked()
                        return cont
                    }
                }
                if !waiterQueue.isEmpty {
                    waiterQueue.removeAll(keepingCapacity: waiterQueue.capacity <= 1024)
                    headIndex = 0
                }
                if active > 0 {
                    active -= 1
                }
                return nil
            }
            nextWaiter?.resume(returning: true)
        }

        private func compactQueueIfNeededLocked() {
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

        internal var queuedSlotCountForTesting: Int {
            lock.withLock { waiterQueue.count }
        }
    }

    #if !os(Linux)
    /// Enforces strict FIFO wire ordering for outbound `URLSessionWebSocketTask.send` calls.
    internal final class SerialWebSocketTaskSender: @unchecked Sendable {
        private let lock = NSLock()
        private let task: URLSessionWebSocketTask
        private var queue: [String] = []
        private var isSending = false
        private var isClosed = false

        init(task: URLSessionWebSocketTask) {
            self.task = task
        }

        func enqueue(_ frames: [String]) {
            guard !frames.isEmpty else { return }
            let firstToSend: String? = lock.withLock {
                guard !isClosed else { return nil }
                queue.append(contentsOf: frames)
                guard !isSending else { return nil }
                isSending = true
                return queue.removeFirst()
            }
            if let frame = firstToSend {
                sendNext(frame)
            }
        }

        func cancel() {
            lock.withLock {
                isClosed = true
                queue.removeAll()
            }
        }

        private func sendNext(_ frame: String) {
            task.send(.string(frame)) { [weak self] error in
                guard let self else { return }
                let next: String? = self.lock.withLock {
                    if error != nil || self.isClosed || self.queue.isEmpty {
                        self.isSending = false
                        if error != nil {
                            self.queue.removeAll()
                        }
                        return nil
                    }
                    return self.queue.removeFirst()
                }
                if let next {
                    self.sendNext(next)
                }
            }
        }
    }
    #endif
}
