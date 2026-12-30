//
// RelayWatcher+Connection.swift
// PushGatewayCore
//
// Subscription frame builders, EOSE/CLOSED recovery timers, and WebSocket
// connection/keepalive loops (Linux WebSocketKit & Apple URLSession) for RelayWatcher.
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
#if os(Linux)
import NIOCore
import NIOPosix
import WebSocketKit
#endif

extension RelayWatcher {
    #if os(Linux)
    internal static func sendOrdered(_ frames: [String], on ws: WebSocket) {
        guard !frames.isEmpty else { return }
        let box = LinuxWebSocketBox(ws: ws)
        box.ws.eventLoop.execute {
            for frame in frames {
                box.ws.send(frame)
            }
        }
    }

    internal static func closeAsync(_ ws: WebSocket) {
        let box = LinuxWebSocketBox(ws: ws)
        box.ws.eventLoop.execute {
            _ = box.ws.close(code: .goingAway)
        }
    }
    #endif

    internal func closeAllSubscriptionsLocked(forRelayKey key: String) -> [String] {
        cancelEOSETimeoutLocked(forRelayKey: key)
        var state = subStateByRelay[key] ?? RelaySubscriptionState()
        let allIDs = state.pendingSubIDs
            .union(state.pendingEOSEDSubIDs)
            .union(state.liveSubIDs)
            .sorted()
        state.pendingSubIDs.removeAll()
        state.pendingEOSEDSubIDs.removeAll()
        state.liveSubIDs.removeAll()
        state.slotLiveSubID.removeAll()
        state.slotPendingSubID.removeAll()
        state.slotBySubID.removeAll()
        state.replacesLiveSubID.removeAll()
        state.pendingIsFullRebuild = true
        state.hasOutdatedChunkLayout = false
        state.pendingGeneration &+= 1
        subStateByRelay[key] = state
        return allIDs.map { makeCloseFrame(subID: $0) }
    }

    internal func openPendingSubscriptionsLocked(
        newChunks: [BuiltChunk],
        forRelayKey key: String
    ) -> [String] {
        var state = subStateByRelay[key] ?? RelaySubscriptionState()
        var frames: [String] = []
        // Close any superseded pending chunks that never finished EOSE as a full generation.
        // Normally keeps `liveSubIDs` open (make-before-break) until all new chunks hit EOSE;
        // when this relay previously rejected subscriptions due to `max_subscriptions` limits
        // (`preferCloseBeforeOpen == true`), close old live subs FIRST so peak open `REQ`s
        // never double during rebuilds.
        let supersededPending = state.pendingSubIDs
            .union(state.pendingEOSEDSubIDs)
            .subtracting(state.liveSubIDs)
            .sorted()
        for oldPending in supersededPending {
            frames.append(makeCloseFrame(subID: oldPending))
            state.slotBySubID.removeValue(forKey: oldPending)
            state.replacesLiveSubID.removeValue(forKey: oldPending)
        }
        if state.preferCloseBeforeOpen && !state.liveSubIDs.isEmpty {
            let oldLive = state.liveSubIDs.sorted()
            for oldID in oldLive {
                frames.append(makeCloseFrame(subID: oldID))
                state.slotBySubID.removeValue(forKey: oldID)
                state.replacesLiveSubID.removeValue(forKey: oldID)
            }
            state.liveSubIDs.removeAll()
            state.slotLiveSubID.removeAll()
        }
        state.pendingSubIDs = Set(newChunks.map(\.subID))
        state.pendingEOSEDSubIDs.removeAll()
        state.pendingIsFullRebuild = true
        state.hasOutdatedChunkLayout = false
        state.slotPendingSubID.removeAll()
        state.replacesLiveSubID.removeAll()
        for chunk in newChunks {
            state.slotPendingSubID[chunk.slotID] = chunk.subID
            state.slotBySubID[chunk.subID] = chunk.slotID
        }
        state.pendingGeneration &+= 1
        let gen = state.pendingGeneration
        subStateByRelay[key] = state
        if !state.pendingSubIDs.isEmpty {
            scheduleEOSETimeoutLocked(forRelayKey: key, generation: gen)
        } else {
            cancelEOSETimeoutLocked(forRelayKey: key)
        }
        frames.append(contentsOf: newChunks.map(\.frame))
        return frames
    }

    /// Replaces only the affected chunk slots on a single relay using per-slot make-before-break:
    /// unaffected chunks stay live with zero `REQ`/`CLOSE` churn.
    internal func applyIncrementalChunkUpdateLocked(
        dirtyChunks: [BuiltChunk],
        removedSlotIDs: Set<Int>,
        forRelayKey key: String
    ) -> [String] {
        var state = subStateByRelay[key] ?? RelaySubscriptionState()
        var frames: [String] = []

        for removedSlot in removedSlotIDs.sorted() {
            var toClose: [String] = []
            if let liveID = state.slotLiveSubID.removeValue(forKey: removedSlot) {
                state.liveSubIDs.remove(liveID)
                state.slotBySubID.removeValue(forKey: liveID)
                toClose.append(liveID)
            }
            if let pendID = state.slotPendingSubID.removeValue(forKey: removedSlot) {
                state.pendingSubIDs.remove(pendID)
                state.pendingEOSEDSubIDs.remove(pendID)
                state.slotBySubID.removeValue(forKey: pendID)
                state.replacesLiveSubID.removeValue(forKey: pendID)
                if !toClose.contains(pendID) {
                    toClose.append(pendID)
                }
            }
            for id in toClose.sorted() {
                frames.append(makeCloseFrame(subID: id))
            }
        }

        for chunk in dirtyChunks {
            if let oldPending = state.slotPendingSubID[chunk.slotID], oldPending != chunk.subID {
                state.pendingSubIDs.remove(oldPending)
                state.pendingEOSEDSubIDs.remove(oldPending)
                state.slotBySubID.removeValue(forKey: oldPending)
                state.replacesLiveSubID.removeValue(forKey: oldPending)
                frames.append(makeCloseFrame(subID: oldPending))
            }
            if state.preferCloseBeforeOpen, let liveID = state.slotLiveSubID.removeValue(forKey: chunk.slotID) {
                state.liveSubIDs.remove(liveID)
                state.slotBySubID.removeValue(forKey: liveID)
                frames.append(makeCloseFrame(subID: liveID))
            }
            state.slotPendingSubID[chunk.slotID] = chunk.subID
            state.slotBySubID[chunk.subID] = chunk.slotID
            state.pendingSubIDs.insert(chunk.subID)
            if let liveID = state.slotLiveSubID[chunk.slotID] {
                state.replacesLiveSubID[chunk.subID] = liveID
            }
            frames.append(chunk.frame)
        }

        state.pendingIsFullRebuild = false
        state.pendingGeneration &+= 1
        let gen = state.pendingGeneration
        subStateByRelay[key] = state
        if !state.pendingSubIDs.isEmpty {
            scheduleEOSETimeoutLocked(forRelayKey: key, generation: gen)
        } else {
            cancelEOSETimeoutLocked(forRelayKey: key)
        }
        return frames
    }

    /// Applies a global refresh plan to a single relay. Relays with an adaptive chunk size
    /// larger than `maxPubkeysPerSubscription` use their own coalesced slot layout rather
    /// than the smaller global `logicalChunkSlots`, so they must be rebuilt with their
    /// adaptive chunks rather than patched with incompatible global incremental diffs.
    internal func applyRefreshToRelayLocked(
        relayKey: String,
        isFullRebuild: Bool,
        globalBuiltChunks: [BuiltChunk],
        removedSlotIDs: Set<Int>,
        adaptiveBuiltChunksBySize: [Int: [BuiltChunk]]
    ) -> [String] {
        if let adaptiveSize = subStateByRelay[relayKey]?.adaptiveChunkSize,
           adaptiveSize > maxPubkeysPerSubscription {
            if let adaptiveChunks = adaptiveBuiltChunksBySize[adaptiveSize], !adaptiveChunks.isEmpty {
                return openPendingSubscriptionsLocked(newChunks: adaptiveChunks, forRelayKey: relayKey)
            }
            scheduleClosedRecoveryLocked(forRelayKey: relayKey, backoffExponent: 0)
            return []
        }
        if isFullRebuild {
            return openPendingSubscriptionsLocked(newChunks: globalBuiltChunks, forRelayKey: relayKey)
        }
        if subStateByRelay[relayKey]?.hasOutdatedChunkLayout == true {
            // The recovery rebuilds this relay from the current pubkeys.
            scheduleClosedRecoveryLocked(forRelayKey: relayKey)
            return []
        }
        return applyIncrementalChunkUpdateLocked(
            dirtyChunks: globalBuiltChunks,
            removedSlotIDs: removedSlotIDs,
            forRelayKey: relayKey
        )
    }

    internal func cancelEOSETimeoutLocked(forRelayKey key: String) {
        if let existing = eoseTimersByRelay.removeValue(forKey: key) {
            existing.cancel()
        }
    }

    internal func scheduleEOSETimeoutLocked(forRelayKey key: String, generation: UInt64) {
        cancelEOSETimeoutLocked(forRelayKey: key)
        guard !isStopped else { return }
        let workItem = DispatchWorkItem { [weak self] in
            self?.handleEOSETimeout(relayKey: key, generation: generation)
        }
        eoseTimersByRelay[key] = workItem
        let delayMs = max(20, Int((eoseTimeoutSeconds * 1000).rounded()))
        subscriptionQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: workItem)
    }

    internal func scheduleClosedRecoveryLocked(forRelayKey key: String, backoffExponent: Int = 0) {
        guard !isStopped, closedRecoveryWorkItemsByRelay[key] == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            _ = self.lock.withLock {
                self.closedRecoveryWorkItemsByRelay.removeValue(forKey: key)
            }
            self.recoverSingleRelayOnSubscriptionQueue(relayKey: key)
        }
        closedRecoveryWorkItemsByRelay[key] = workItem
        let clampedExp = max(0, min(4, backoffExponent))
        let scaledDelay = min(
            reconnectMaxDelaySeconds,
            closedRecoveryDelaySeconds * pow(2.0, Double(clampedExp))
        )
        let delayMs = max(10, Int((scaledDelay * 1000).rounded()))
        subscriptionQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: workItem)
    }

    internal static func buildChunkSlots(pubkeys: [String], chunkSize: Int) -> [ChunkSlot] {
        let size = max(1, chunkSize)
        var slots: [ChunkSlot] = []
        slots.reserveCapacity((pubkeys.count + size - 1) / size)
        var idx = 0
        var slotID = 0
        while idx < pubkeys.count {
            let end = min(idx + size, pubkeys.count)
            slots.append(ChunkSlot(slotID: slotID, pubkeys: Array(pubkeys[idx..<end])))
            slotID += 1
            idx = end
        }
        return slots
    }

    /// True when a relay complains about what is inside one filter, for example
    /// "too many tags in filter". Larger chunks would make that worse.
    internal static func isFilterClosedReason(_ reason: String) -> Bool {
        let words = Set(reason.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        return !words.isDisjoint(with: [
            "filter", "filters", "tag", "tags", "pubkey", "pubkeys", "author", "authors",
            "value", "values", "item", "items", "element", "elements"
        ])
    }

    internal static func isSubscriptionLimitClosedReason(_ reason: String) -> Bool {
        guard !isFilterClosedReason(reason) else { return false }
        let lowered = reason.lowercased()
        if lowered.contains("too many")
            || lowered.contains("max_sub")
            || lowered.contains("max sub")
            || lowered.contains("subscription limit")
            || lowered.contains("rate-limit")
            || lowered.contains("rate limit") {
            return true
        }
        return lowered.contains("subscription") && lowered.contains("limit")
    }

    internal func makeCloseFrame(subID: String) -> String {
        "[\"CLOSE\",\"\(subID)\"]"
    }

    internal static func isSafeHexToken(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }
    }

    internal func makeReqFrame(subID: String, for pubkeys: [String], now: Date) -> String? {
        guard !pubkeys.isEmpty else { return nil }
        let since = max(0, Int(now.timeIntervalSince1970 - Self.subscriptionSinceLookbackSeconds))
        if pubkeys.allSatisfy(Self.isSafeHexToken) {
            var out = String()
            out.reserveCapacity(64 + subID.utf8.count + pubkeys.count * 67)
            out.append("[\"REQ\",\"")
            out.append(subID)
            out.append("\",{\"kinds\":[1059],\"#p\":[")
            for (idx, pk) in pubkeys.enumerated() {
                if idx > 0 { out.append(",") }
                out.append("\"")
                out.append(pk)
                out.append("\"")
            }
            out.append("],\"limit\":0,\"since\":")
            out.append(String(since))
            out.append("}]")
            return out
        }
        let filter: [String: Any] = [
            "kinds": [1059],
            "#p": pubkeys,
            "limit": 0,
            "since": since
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: ["REQ", subID, filter]),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    internal func scheduleReconnect(url: URL, epoch: UInt64) {
        let scheduled: (delayMs: Int, workItem: DispatchWorkItem)? = lock.withLock {
            guard isRunning, runEpoch == epoch, reconnectTimersByURL[url] == nil else {
                return nil
            }
            let attempt = reconnectAttemptByURL[url] ?? 0
            reconnectAttemptByURL[url] = attempt + 1
            let delay = Self.reconnectDelay(
                attempt: attempt,
                baseDelay: reconnectBaseDelaySeconds,
                maxDelay: reconnectMaxDelaySeconds
            )
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                _ = self.lock.withLock {
                    self.reconnectTimersByURL.removeValue(forKey: url)
                }
                self.connect(url: url, expectedEpoch: epoch)
            }
            reconnectTimersByURL[url] = workItem
            return (max(10, Int((delay * 1000).rounded())), workItem)
        }
        if let scheduled {
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + .milliseconds(scheduled.delayMs),
                execute: scheduled.workItem
            )
        }
    }

    internal func connect(url: URL, expectedEpoch: UInt64? = nil) {
        let epoch: UInt64? = lock.withLock {
            guard isRunning else { return nil }
            if let expectedEpoch, expectedEpoch != runEpoch { return nil }
            return runEpoch
        }
        guard let epoch else { return }
        let relayKey = url.absoluteString
        let relayInbound = inboundQueue(forRelayKey: relayKey)
        let relayBudget = inboundBudget(forRelayKey: relayKey)

        #if os(Linux)
        let attemptID = UUID()
        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let timedOut: Bool = self.lock.withLock {
                guard self.connectAttemptsByURL[url]?.id == attemptID else { return false }
                self.connectAttemptsByURL.removeValue(forKey: url)
                return self.isRunning && self.runEpoch == epoch && self.socketsByURL[url] == nil
            }
            if timedOut {
                Self.logWarning("WebSocket handshake timed out for \(Self.relayHostLabel(relayKey))")
                self.scheduleReconnect(url: url, epoch: epoch)
            }
        }
        let installedAttempt: Bool = lock.withLock {
            guard isRunning, runEpoch == epoch else { return false }
            connectAttemptsByURL[url]?.timeout.cancel()
            connectAttemptsByURL[url] = (id: attemptID, timeout: timeoutWorkItem)
            return true
        }
        guard installedAttempt else { return }
        let timeoutMs = max(50, Int((connectTimeoutSeconds * 1000).rounded()))
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + .milliseconds(timeoutMs),
            execute: timeoutWorkItem
        )

        WebSocket.connect(
            to: url.absoluteString,
            configuration: WebSocketClient.Configuration(maxFrameSize: maxInboundFrameBytes),
            on: eventLoopGroup
        ) { [weak self] ws in
            guard let self else {
                _ = ws.close()
                return
            }
            // Validate connect attempt immediately on upgrade; close stale/timed-out sockets.
            let attemptValid: Bool = self.lock.withLock {
                guard self.isRunning, self.runEpoch == epoch,
                      self.connectAttemptsByURL[url]?.id == attemptID else {
                    return false
                }
                self.connectAttemptsByURL.removeValue(forKey: url)?.timeout.cancel()
                return true
            }
            guard attemptValid else {
                _ = ws.close(code: .goingAway)
                return
            }

            // Enable automatic WebSocket ping/pong keepalive on Linux (closes dead half-open sockets).
            ws.pingInterval = .seconds(Int64(max(1, Int(self.pingIntervalSeconds.rounded()))))

            // Offload all JSON parsing, Schnorr verification, and store access off the NIO EventLoop
            // onto a per-relay serial queue bounded by `RelayIngressBudget` so EventLoop latency
            // stays sub-millisecond and bursty frames cannot accumulate unbounded RAM.
            ws.onText { [weak self] _, text in
                _ = self?.enqueueInboundFrame(text, fromRelay: relayKey, queue: relayInbound, budget: relayBudget)
            }

            // Enqueue subscription registration BEFORE attaching `onClose` so close cleanup
            // can never overtake initial registration on `subscriptionQueue`.
            let wsBox = LinuxWebSocketBox(ws: ws)
            self.subscriptionQueue.async { [weak self] in
                guard let self else {
                    Self.closeAsync(wsBox.ws)
                    return
                }
                let pubkeys = self.currentOwnedPubkeys()
                let now = self.clock()
                let planned: (slots: [ChunkSlot], subIDs: [String])? = self.lock.withLock {
                    guard self.isRunning, self.runEpoch == epoch else { return nil }
                    let slots = self.activeChunkSlotsLocked(forRelayKey: relayKey, fallbackPubkeys: pubkeys)
                    let subIDs = self.reserveSubscriptionIDsLocked(count: slots.count)
                    return (slots, subIDs)
                }
                guard let planned else {
                    Self.closeAsync(wsBox.ws)
                    return
                }
                let builtChunks = self.serializeBuiltChunks(slots: planned.slots, subIDs: planned.subIDs, now: now)
                let connectOutcome: (stillRunning: Bool, displaced: WebSocket?, initialReqs: [String]) = self.lock.withLock {
                    guard self.isRunning, self.runEpoch == epoch else {
                        return (false, nil, [])
                    }
                    let displaced = self.socketsByURL.updateValue(wsBox.ws, forKey: url)
                    self.connectedRelayKeys.insert(relayKey)
                    self.installFullConnectionStateLocked(relayKey: relayKey, chunks: builtChunks)
                    return (true, displaced, builtChunks.map(\.frame))
                }
                if let displaced = connectOutcome.displaced, displaced !== wsBox.ws {
                    Self.closeAsync(displaced)
                }
                guard connectOutcome.stillRunning else {
                    Self.closeAsync(wsBox.ws)
                    return
                }
                Self.sendOrdered(connectOutcome.initialReqs, on: wsBox.ws)
            }

            ws.onClose.whenComplete { [weak self] _ in
                guard let self else { return }
                self.subscriptionQueue.async { [weak self] in
                    guard let self else { return }
                    let shouldReconnect = self.lock.withLock { () -> Bool in
                        guard self.socketsByURL[url] === wsBox.ws else { return false }
                        self.socketsByURL.removeValue(forKey: url)
                        self.connectedRelayKeys.remove(relayKey)
                        self.subStateByRelay.removeValue(forKey: relayKey)
                        self.cancelEOSETimeoutLocked(forRelayKey: relayKey)
                        self.closedRecoveryWorkItemsByRelay.removeValue(forKey: relayKey)?.cancel()
                        return self.isRunning && self.runEpoch == epoch
                    }
                    guard shouldReconnect else { return }
                    Self.logWarning("relay disconnected: \(Self.relayHostLabel(relayKey))")
                    self.scheduleReconnect(url: url, epoch: epoch)
                }
            }
        }.whenFailure { [weak self] error in
            guard let self else { return }
            let shouldReconnect: Bool = self.lock.withLock {
                guard self.connectAttemptsByURL[url]?.id == attemptID else { return false }
                self.connectAttemptsByURL.removeValue(forKey: url)?.timeout.cancel()
                return self.isRunning && self.runEpoch == epoch && self.socketsByURL[url] == nil
            }
            guard shouldReconnect else { return }
            Self.logWarning("relay connect failed for \(Self.relayHostLabel(relayKey)): \(Self.scrubbedErrorSummary(error))")
            self.scheduleReconnect(url: url, epoch: epoch)
        }
        #else
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = maxInboundFrameBytes
        let taskSender = SerialWebSocketTaskSender(task: task)

        let connectOutcome: (stillRunning: Bool, displacedTask: URLSessionWebSocketTask?, displacedSender: SerialWebSocketTaskSender?, initialReqs: [String]) = subscriptionQueue.sync {
            let pubkeys = currentOwnedPubkeys()
            let now = clock()
            let planned: (slots: [ChunkSlot], subIDs: [String])? = lock.withLock {
                guard isRunning, runEpoch == epoch else { return nil }
                let slots = activeChunkSlotsLocked(forRelayKey: relayKey, fallbackPubkeys: pubkeys)
                let subIDs = reserveSubscriptionIDsLocked(count: slots.count)
                return (slots, subIDs)
            }
            guard let planned else {
                return (false, nil, nil, [])
            }
            let builtChunks = serializeBuiltChunks(slots: planned.slots, subIDs: planned.subIDs, now: now)
            let result: (Bool, URLSessionWebSocketTask?, SerialWebSocketTaskSender?, [String]) = lock.withLock {
                guard isRunning, runEpoch == epoch else {
                    return (false, nil, nil, [])
                }
                let displacedTask = tasksByURL.updateValue(task, forKey: url)
                let displacedSender = sendersByURL.updateValue(taskSender, forKey: url)
                pingTimersByURL.removeValue(forKey: url)?.cancel()
                awaitingPongByURL.removeValue(forKey: url)
                handshakeTimeoutsByURL.removeValue(forKey: url)?.cancel()
                connectedRelayKeys.remove(relayKey)
                installFullConnectionStateLocked(relayKey: relayKey, chunks: builtChunks)
                return (true, displacedTask, displacedSender, builtChunks.map(\.frame))
            }
            if result.0 {
                task.resume()
                taskSender.enqueue(result.3)
            }
            return result
        }
        if let displacedSender = connectOutcome.displacedSender {
            displacedSender.cancel()
        }
        if let displacedTask = connectOutcome.displacedTask, displacedTask !== task {
            displacedTask.cancel(with: .goingAway, reason: nil)
        }
        guard connectOutcome.stillRunning else {
            taskSender.cancel()
            task.cancel(with: .goingAway, reason: nil)
            return
        }

        // Enforce connect handshake timeout and start periodic WebSocket ping keepalive on macOS.
        startHandshakeTimeoutAndKeepalive(task: task, url: url, epoch: epoch)
        receiveLoop(task: task, url: url, epoch: epoch, inboundQueue: relayInbound, inboundBudget: relayBudget)
        #endif
    }

    #if !os(Linux)
    internal func startHandshakeTimeoutAndKeepalive(task: URLSessionWebSocketTask, url: URL, epoch: UInt64) {
        let relayKey = url.absoluteString
        let handshakeTimeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let timedOut: Bool = self.lock.withLock {
                guard self.tasksByURL[url] === task,
                      !self.connectedRelayKeys.contains(relayKey),
                      self.isRunning, self.runEpoch == epoch else {
                    return false
                }
                self.handshakeTimeoutsByURL.removeValue(forKey: url)
                return true
            }
            if timedOut {
                Self.logWarning("WebSocket handshake timed out for \(Self.relayHostLabel(relayKey))")
                task.cancel(with: .goingAway, reason: nil)
            }
        }
        lock.withLock {
            guard tasksByURL[url] === task else { return }
            handshakeTimeoutsByURL[url]?.cancel()
            handshakeTimeoutsByURL[url] = handshakeTimeout
        }
        let timeoutMs = max(50, Int((connectTimeoutSeconds * 1000).rounded()))
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + .milliseconds(timeoutMs),
            execute: handshakeTimeout
        )

        // An immediate ping resolves as soon as the WebSocket HTTP 101 handshake completes.
        task.sendPing { [weak self] error in
            guard let self else { return }
            if let error {
                let isCurrent = self.lock.withLock { self.tasksByURL[url] === task }
                if isCurrent {
                    Self.logWarning("WebSocket handshake ping failed for \(Self.relayHostLabel(relayKey)): \(Self.scrubbedErrorSummary(error))")
                    task.cancel(with: .goingAway, reason: nil)
                }
                return
            }
            self.markMacRelayConnectedAndStartPings(task: task, url: url, epoch: epoch)
        }
    }

    internal func markMacRelayConnectedAndStartPings(task: URLSessionWebSocketTask, url: URL, epoch: UInt64) {
        let relayKey = url.absoluteString
        lock.withLock {
            guard tasksByURL[url] === task, isRunning, runEpoch == epoch else { return }
            handshakeTimeoutsByURL.removeValue(forKey: url)?.cancel()
            connectedRelayKeys.insert(relayKey)
            guard pingTimersByURL[url] == nil else { return }
            let intervalMs = max(1000, Int((pingIntervalSeconds * 1000).rounded()))
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(
                deadline: .now() + .milliseconds(intervalMs),
                repeating: .milliseconds(intervalMs)
            )
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let shouldCancelDead: Bool = self.lock.withLock {
                    guard self.tasksByURL[url] === task, self.isRunning, self.runEpoch == epoch else {
                        return false
                    }
                    if self.awaitingPongByURL[url] == true {
                        return true
                    }
                    self.awaitingPongByURL[url] = true
                    return false
                }
                if shouldCancelDead {
                    Self.logWarning("WebSocket ping timeout for \(Self.relayHostLabel(relayKey))")
                    task.cancel(with: .goingAway, reason: nil)
                    return
                }
                let stillCurrent = self.lock.withLock { self.tasksByURL[url] === task && self.isRunning && self.runEpoch == epoch }
                guard stillCurrent else { return }
                task.sendPing { [weak self] error in
                    guard let self else { return }
                    if let error {
                        let current = self.lock.withLock { self.tasksByURL[url] === task }
                        if current {
                            Self.logWarning("WebSocket keepalive ping failed for \(Self.relayHostLabel(relayKey)): \(Self.scrubbedErrorSummary(error))")
                            task.cancel(with: .goingAway, reason: nil)
                        }
                    } else {
                        self.lock.withLock {
                            if self.tasksByURL[url] === task {
                                self.awaitingPongByURL[url] = false
                            }
                        }
                    }
                }
            }
            timer.resume()
            pingTimersByURL[url] = timer
        }
    }

    internal func receiveLoop(
        task: URLSessionWebSocketTask,
        url: URL,
        epoch: UInt64,
        inboundQueue: DispatchQueue,
        inboundBudget: RelayIngressBudget
    ) {
        let relayKey = url.absoluteString
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                self.markMacRelayConnectedAndStartPings(task: task, url: url, epoch: epoch)
                if case .string(let text) = message {
                    _ = self.enqueueInboundFrame(text, fromRelay: relayKey, queue: inboundQueue, budget: inboundBudget)
                }
                self.receiveLoop(task: task, url: url, epoch: epoch, inboundQueue: inboundQueue, inboundBudget: inboundBudget)
            case .failure(let error):
                self.subscriptionQueue.async { [weak self] in
                    guard let self else { return }
                    let (shouldReconnect, senderToCancel): (Bool, SerialWebSocketTaskSender?) = self.lock.withLock {
                        guard self.tasksByURL[url] === task else { return (false, nil) }
                        self.tasksByURL.removeValue(forKey: url)
                        let s = self.sendersByURL.removeValue(forKey: url)
                        self.pingTimersByURL.removeValue(forKey: url)?.cancel()
                        self.awaitingPongByURL.removeValue(forKey: url)
                        self.handshakeTimeoutsByURL.removeValue(forKey: url)?.cancel()
                        self.connectedRelayKeys.remove(relayKey)
                        self.subStateByRelay.removeValue(forKey: relayKey)
                        self.cancelEOSETimeoutLocked(forRelayKey: relayKey)
                        self.closedRecoveryWorkItemsByRelay.removeValue(forKey: relayKey)?.cancel()
                        return (self.isRunning && self.runEpoch == epoch, s)
                    }
                    senderToCancel?.cancel()
                    guard shouldReconnect else { return }
                    Self.logWarning("relay disconnected: \(Self.relayHostLabel(relayKey)) (\(Self.scrubbedErrorSummary(error)))")
                    self.scheduleReconnect(url: url, epoch: epoch)
                }
            }
        }
    }
    #endif

    internal func forceReconnectRelay(relayKey: String) {
        guard let url = URL(string: relayKey) else { return }
        #if os(Linux)
        let wsToClose: WebSocket? = lock.withLock { socketsByURL[url] }
        if let ws = wsToClose {
            Self.closeAsync(ws)
        }
        #else
        let taskToCancel: URLSessionWebSocketTask? = lock.withLock { tasksByURL[url] }
        taskToCancel?.cancel(with: .goingAway, reason: nil)
        #endif
    }

}
