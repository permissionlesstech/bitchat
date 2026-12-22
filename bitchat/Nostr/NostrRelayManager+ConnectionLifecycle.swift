import BitLogger
import Combine
import Foundation
import os
import Tor

extension NostrRelayManager {
    // MARK: - Private Methods

    var shouldWaitForTorBeforeConnecting: Bool {
        shouldUseTor && dependencies.torEnforced() && !dependencies.torIsReady()
    }

    func deduplicatedAllowedPoolKeys(from poolKeys: [RelayPoolKey]) -> [RelayPoolKey] {
        let allowedURLs = Set(allowedRelayList(from: poolKeys.map(\.url)))
        var seen = Set<RelayPoolKey>()
        var targets: [RelayPoolKey] = []
        targets.reserveCapacity(poolKeys.count)
        for rawKey in poolKeys {
            let url = defaultRelaySet.contains(rawKey.url) || knownNormalizedURLs.contains(rawKey.url)
                ? rawKey.url
                : (NostrRelayURL.normalized(rawKey.url) ?? rawKey.url)
            guard allowedURLs.contains(url) else { continue }
            let key = RelayPoolKey(url: url, context: rawKey.context)
            guard connections[key] == nil, !isPermanentlyFailed(key) else { continue }
            if seen.insert(key).inserted {
                targets.append(key)
            }
        }
        return targets
    }

    func connectToRelayPools(_ poolKeys: [RelayPoolKey], shouldLog: Bool = false) {
        guard dependencies.activationAllowed() else { return }
        sweepStalePendingSubscriptions()
        let targets = deduplicatedAllowedPoolKeys(from: poolKeys)
        guard !targets.isEmpty else { return }

        if shouldWaitForTorBeforeConnecting {
            queueConnectionsUntilTorReady(targets)
            return
        }

        if shouldLog {
            let route = shouldUseTor ? "via Tor" : "direct"
            SecureLogger.debug("🌐 Connecting to \(targets.count) Nostr relay pool(s) (\(route))", category: .nostr)
        }

        for poolKey in targets {
            connectToRelayPool(poolKey)
        }
    }

    func queueConnectionsUntilTorReady(_ poolKeys: [RelayPoolKey]) {
        let targets = deduplicatedAllowedPoolKeys(from: poolKeys)
        guard !targets.isEmpty else { return }

        pendingTorConnectionKeys.formUnion(targets)
        guard !awaitingTorForConnections else { return }

        awaitingTorForConnections = true
        let generation = connectionGeneration
        dependencies.awaitTorReady { [weak self] ready in
            guard let self else { return }
            guard generation == self.connectionGeneration else { return }

            let pending = Array(self.pendingTorConnectionKeys)
            self.pendingTorConnectionKeys.removeAll()
            self.awaitingTorForConnections = false

            guard ready else {
                self.torReadyWaitAttempts += 1
                if self.torReadyWaitAttempts < TransportConfig.nostrTorReadyMaxWaitAttempts {
                    SecureLogger.warning("Tor not ready; re-queueing \(pending.count) relay connection(s) (attempt \(self.torReadyWaitAttempts))", category: .nostr)
                    self.queueConnectionsUntilTorReady(pending)
                } else {
                    SecureLogger.error("❌ Tor not ready after \(self.torReadyWaitAttempts) wait(s); aborting relay connections (fail-closed)", category: .nostr)
                    self.torReadyWaitAttempts = 0
                    self.unblockPendingEOSECallbacks(reason: "tor-unavailable")
                }
                return
            }

            self.torReadyWaitAttempts = 0
            self.promoteAllPendingEOSECallbacks()
            self.connectToRelayPools(pending, shouldLog: true)
        }
    }

    func parkEOSECallbackUntilTorReady(id: String, allowsEOSEGrace: Bool, callback: @escaping () -> Void) {
        eoseTrackerEpoch += 1
        let epoch = eoseTrackerEpoch
        pendingEOSECallbacks[id] = ParkedEOSECallback(epoch: epoch, allowsEOSEGrace: allowsEOSEGrace, callback: callback)
        let generation = connectionGeneration
        dependencies.scheduleAfter(TransportConfig.nostrSubscriptionEOSEFallbackSeconds) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard generation == self.connectionGeneration,
                      let parked = self.pendingEOSECallbacks[id],
                      parked.epoch == epoch else { return }
                self.pendingEOSECallbacks.removeValue(forKey: id)
                SecureLogger.warning("Unblocking Tor-parked EOSE callback for \(id) after fallback timeout", category: .nostr)
                parked.callback()
            }
        }
    }

    /// Re-arm parked EOSE fallback timers after `disconnect()` advances
    /// `connectionGeneration` during a Tor restart so callers keep their
    /// 10s fallback if the restarted bootstrap stalls.
    func rearmPendingEOSECallbacks() {
        guard !pendingEOSECallbacks.isEmpty else { return }
        let parked = pendingEOSECallbacks
        for id in parked.keys.sorted() {
            guard let entry = parked[id] else { continue }
            parkEOSECallbackUntilTorReady(id: id, allowsEOSEGrace: entry.allowsEOSEGrace, callback: entry.callback)
        }
    }

    /// Fire and clear all EOSE callbacks that are parked waiting for Tor.
    /// Callers treat EOSE as "initial fetch finished"; firing with no data is
    /// safe and prevents indefinite hangs when Tor cannot bootstrap.
    func unblockPendingEOSECallbacks(reason: String) {
        guard !pendingEOSECallbacks.isEmpty else { return }
        let callbacks = pendingEOSECallbacks
        pendingEOSECallbacks.removeAll()
        SecureLogger.warning("Unblocking \(callbacks.count) pending EOSE callback(s) without data (\(reason))", category: .nostr)
        for (_, parked) in callbacks {
            parked.callback()
        }
    }

    func subscriptionStateExists(id: String, requestState: SubscriptionRequestState) -> Bool {
        guard !requestState.relayURLs.isEmpty else { return true }
        let activeURLs = requestState.relayURLs.filter {
            !isPermanentlyFailed(RelayPoolKey(url: $0, context: requestState.isolationContext))
        }
        guard !activeURLs.isEmpty else { return true }
        return activeURLs.allSatisfy { url in
            let poolKey = RelayPoolKey(url: url, context: requestState.isolationContext)
            return pendingSubscriptions[poolKey]?[id]?.messageString == requestState.messageString ||
                subscriptions[poolKey]?.contains(id) == true
        }
    }

    func queuePendingSubscription(id: String, messageString: String, for poolKey: RelayPoolKey) {
        var map = pendingSubscriptions[poolKey] ?? [:]
        pendingSubscriptionSequence &+= 1
        map[id] = PendingSubscription(
            messageString: messageString,
            queuedAt: dependencies.now(),
            sequence: pendingSubscriptionSequence
        )
        var evictedCount = 0
        while map.count > TransportConfig.nostrPendingSubscriptionsPerRelayCap,
              let oldest = map.min(by: { $0.value.sequence < $1.value.sequence }) {
            map.removeValue(forKey: oldest.key)
            evictedCount += 1
        }
        if evictedCount > 0 {
            SecureLogger.warning(
                "📋 Evicted \(evictedCount) pending sub(s) over cap for \(poolKey.pipelineKey)",
                category: .nostr
            )
        }
        pendingSubscriptions[poolKey] = map
    }

    func sweepStalePendingSubscriptions() {
        let now = dependencies.now()
        for (poolKey, map) in pendingSubscriptions {
            let fresh = map.filter {
                now.timeIntervalSince($0.value.queuedAt) <= TransportConfig.nostrPendingSubscriptionTTLSeconds
            }
            guard fresh.count != map.count else { continue }
            SecureLogger.warning(
                "📋 Swept \(map.count - fresh.count) stale pending sub(s) for \(poolKey.pipelineKey)",
                category: .nostr
            )
            pendingSubscriptions[poolKey] = fresh.isEmpty ? nil : fresh
        }
    }

    func startEOSETracking(
        id: String,
        relayURLs: Set<String>,
        allowsEOSEGrace: Bool,
        keepsTargetsUntilFirstSend: Bool,
        callback: @escaping () -> Void
    ) {
        eoseTrackerEpoch += 1
        let epoch = eoseTrackerEpoch
        var tracker = NostrRelayEOSETracker(
            relayURLs: relayURLs,
            epoch: epoch,
            allowsGrace: allowsEOSEGrace,
            callback: callback
        )
        tracker.keepsTargetsUntilFirstSend = keepsTargetsUntilFirstSend
        eoseTrackers[id] = tracker
        dependencies.scheduleAfter(TransportConfig.nostrSubscriptionEOSEFallbackSeconds) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard let tracker = self.eoseTrackers[id], tracker.epoch == epoch else { return }
                self.eoseTrackers.removeValue(forKey: id)
                tracker.callback()
            }
        }
    }

    func promoteAllPendingEOSECallbacks() {
        let ids = Array(pendingEOSECallbacks.keys)
        for id in ids {
            startPendingEOSETrackingIfNeeded(id: id)
        }
    }

    func startPendingEOSETrackingIfNeeded(id: String) {
        guard eoseTrackers[id] == nil,
              let parked = pendingEOSECallbacks.removeValue(forKey: id),
              let requestState = subscriptionRequestState[id]
        else {
            return
        }

        let activeURLs = Set(requestState.relayURLs.filter {
            !isPermanentlyFailed(RelayPoolKey(url: $0, context: requestState.isolationContext))
        })
        if activeURLs.isEmpty {
            parked.callback()
        } else {
            startEOSETracking(
                id: id,
                relayURLs: activeURLs,
                allowsEOSEGrace: parked.allowsEOSEGrace,
                keepsTargetsUntilFirstSend: true,
                callback: parked.callback
            )
        }
    }

    func connectToRelayPool(_ poolKey: RelayPoolKey) {
        guard dependencies.activationAllowed() else { return }
        guard let url = URL(string: poolKey.url) else {
            SecureLogger.warning("Invalid relay URL: \(poolKey.url)", category: .nostr)
            return
        }

        if shouldUseTor && dependencies.torEnforced() && !dependencies.torIsForeground() {
            return
        }

        if connections[poolKey] != nil {
            return
        }
        if isPermanentlyFailed(poolKey) {
            return
        }
        if let index = relayIndexByKey[poolKey] {
            if let nextReconnectTime = relayStates[index].nextReconnectTime,
               dependencies.now() < nextReconnectTime {
                return
            }
            relayStates[index].nextReconnectTime = nil
            if relayStates[index].reconnectAttempts >= maxReconnectAttempts {
                relayStates[index].reconnectAttempts = 0
                relayStates[index].lastError = nil
            }
        }

        if shouldWaitForTorBeforeConnecting {
            queueConnectionsUntilTorReady([poolKey])
            return
        }

        syncActiveGeohashContexts(including: poolKey.context)
        let session = dependencies.makeSessionForContext?(poolKey.context) ?? dependencies.makeSession()
        let task = session.webSocketTask(with: url)

        storeConnection(task, for: poolKey)
        idleTeardownTokens.removeValue(forKey: poolKey)
        task.resume()

        let connectionID = ObjectIdentifier(task)
        ensureRelayInboundPipeline(for: poolKey, connectionID: connectionID)
        receiveMessage(from: task, poolKey: poolKey, connectionID: connectionID)

        let connectGeneration = connectionGeneration
        cancelConnectTimeoutTask(for: poolKey)
        connectTimeoutTasks[poolKey] = sendBoundedPing(
            on: task,
            timeoutSeconds: connectPingTimeoutSeconds
        ) { [weak self, weak task] outcome in
            guard let self,
                  let task,
                  self.connectionGeneration == connectGeneration,
                  self.connections[poolKey] === task else { return }
            self.cancelConnectTimeoutTask(for: poolKey)
            switch outcome {
            case .timedOut:
                SecureLogger.warning("⏱️ Timed out connecting to Nostr relay \(poolKey.pipelineKey)", category: .nostr)
                self.handleDisconnection(
                    poolKey: poolKey,
                    error: URLError(.timedOut),
                    connection: task
                )
            case .pong(nil):
                SecureLogger.debug("✅ Connected to Nostr relay: \(poolKey.pipelineKey)", category: .nostr)
                self.updateRelayStatus(poolKey, isConnected: true)
                self.flushPendingSubscriptions(for: poolKey)
                self.scheduleKeepalivePing(for: poolKey, connection: task, generation: connectGeneration)
            case .pong(let error?):
                SecureLogger.error(
                    "❌ Failed to connect to Nostr relay \(poolKey.pipelineKey): \(Self.diagnosticDescription(for: error, viaTor: self.shouldUseTor))",
                    category: .nostr
                )
                self.handleDisconnection(
                    poolKey: poolKey,
                    error: error,
                    connection: task
                )
            }
        }
    }

    nonisolated static func diagnosticDescription(for error: Error, viaTor: Bool) -> String {
        let ns = error as NSError
        if viaTor && ns.domain == NSURLErrorDomain && ns.code == NSURLErrorBadURL {
            // CFNetwork maps Tor SOCKS5 connect failures (e.g. RFC 1928 status 5:
            // connection refused / exit blocked) to NSURLErrorBadURL (-1000).
            return "Tor SOCKS5 connection refused or blocked (CFNetwork NSURLErrorBadURL -1000)"
        }
        return error.localizedDescription
    }

    nonisolated static let defaultConnectPingTimeoutSeconds: TimeInterval = 20.0
    nonisolated static let defaultKeepalivePingIntervalSeconds: TimeInterval = 45.0
    nonisolated static let defaultKeepalivePongTimeoutSeconds: TimeInterval = 15.0
    nonisolated static let stalledTorRestartCooldownSeconds: TimeInterval = 120.0
    nonisolated static let stalledTorRestartMaxCooldownSeconds: TimeInterval = 1800.0
    nonisolated static let sendTriggeredRecoveryCooldownSeconds: TimeInterval = 5.0
    nonisolated static let stalledTorFailedWaveThreshold: Int = 2

    /// Minimum time after the last stalled-Tor restart before the next one:
    /// 120s after the first, doubling after each restart that brought no DM
    /// relay back, capped at 30 minutes.
    nonisolated static func stalledTorRestartCooldown(afterConsecutiveRestarts restarts: Int) -> TimeInterval {
        let doublings = min(max(restarts - 1, 0), 16)
        return min(
            stalledTorRestartCooldownSeconds * pow(2.0, Double(doublings)),
            stalledTorRestartMaxCooldownSeconds
        )
    }

    enum BoundedPingOutcome: Sendable {
        case pong(Error?)
        case timedOut
    }

    func sendBoundedPing(
        on connection: NostrRelayConnectionProtocol,
        timeoutSeconds: TimeInterval,
        onCompletion: @escaping @MainActor @Sendable (BoundedPingOutcome) -> Void
    ) -> Task<Void, Never>? {
        let settled = OSAllocatedUnfairLock(initialState: false)
        let timeoutTask: Task<Void, Never>? = timeoutSeconds > 0
            ? Task { @MainActor in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                guard !Task.isCancelled else { return }
                let shouldHandle = settled.withLock { alreadySettled -> Bool in
                    guard !alreadySettled else { return false }
                    alreadySettled = true
                    return true
                }
                guard shouldHandle else { return }
                onCompletion(.timedOut)
            }
            : nil
        connection.sendPing { error in
            let shouldHandle = settled.withLock { alreadySettled -> Bool in
                guard !alreadySettled else { return false }
                alreadySettled = true
                return true
            }
            guard shouldHandle else { return }
            timeoutTask?.cancel()
            Task { @MainActor in
                onCompletion(.pong(error))
            }
        }
        return timeoutTask
    }

    func cancelConnectTimeoutTask(for poolKey: RelayPoolKey) {
        connectTimeoutTasks.removeValue(forKey: poolKey)?.cancel()
    }

    func cancelAllConnectTimeoutTasks() {
        for task in connectTimeoutTasks.values {
            task.cancel()
        }
        connectTimeoutTasks.removeAll(keepingCapacity: false)
    }

    func cancelKeepaliveTask(for poolKey: RelayPoolKey) {
        keepalives.removeValue(forKey: poolKey)?.task?.cancel()
    }

    func cancelAllKeepaliveTasks() {
        for state in keepalives.values {
            state.task?.cancel()
        }
        keepalives.removeAll(keepingCapacity: false)
    }

    private func isKeepaliveCurrent(
        for poolKey: RelayPoolKey,
        token: UUID,
        connection: NostrRelayConnectionProtocol,
        generation: Int
    ) -> Bool {
        guard let state = keepalives[poolKey] else { return false }
        return state.token == token
            && state.connection === connection
            && state.generation == generation
            && connectionGeneration == generation
            && connections[poolKey] === connection
    }

    func scheduleKeepalivePing(
        for poolKey: RelayPoolKey,
        connection: NostrRelayConnectionProtocol,
        generation: Int
    ) {
        guard isKeepaliveEnabled else { return }
        cancelKeepaliveTask(for: poolKey)
        let token = UUID()
        let intervalSeconds = keepaliveIntervalSeconds
        let sleepTask = Task { @MainActor [weak self, weak connection] in
            if intervalSeconds > 0 {
                try? await Task.sleep(for: .seconds(intervalSeconds))
            }
            guard !Task.isCancelled,
                  let self,
                  let connection,
                  self.isKeepaliveCurrent(
                      for: poolKey,
                      token: token,
                      connection: connection,
                      generation: generation
                  ) else { return }
            self.sendKeepalivePing(
                for: poolKey,
                connection: connection,
                generation: generation,
                token: token
            )
        }
        keepalives[poolKey] = KeepaliveState(
            token: token,
            connection: connection,
            generation: generation,
            phase: .sleeping,
            task: sleepTask
        )
    }

    func probeKeepaliveNowIfIdle(for poolKey: RelayPoolKey) {
        guard isKeepaliveEnabled,
              let connection = connectedConnection(for: poolKey) else { return }
        let generation = connectionGeneration
        if let existing = keepalives[poolKey],
           existing.phase == .awaitingPong,
           existing.connection === connection,
           existing.generation == generation {
            return
        }
        cancelKeepaliveTask(for: poolKey)
        let token = UUID()
        keepalives[poolKey] = KeepaliveState(
            token: token,
            connection: connection,
            generation: generation,
            phase: .awaitingPong,
            task: nil
        )
        sendKeepalivePing(
            for: poolKey,
            connection: connection,
            generation: generation,
            token: token
        )
    }

    private func sendKeepalivePing(
        for poolKey: RelayPoolKey,
        connection: NostrRelayConnectionProtocol,
        generation: Int,
        token: UUID
    ) {
        let timeoutTask = sendBoundedPing(
            on: connection,
            timeoutSeconds: keepalivePongTimeoutSeconds
        ) { [weak self, weak connection] outcome in
            guard let self,
                  let connection,
                  self.isKeepaliveCurrent(
                      for: poolKey,
                      token: token,
                      connection: connection,
                      generation: generation
                  ) else { return }
            self.keepalives[poolKey]?.task?.cancel()
            self.keepalives[poolKey]?.task = nil
            switch outcome {
            case .timedOut:
                SecureLogger.debug("💔 Relay keepalive pong timed out for \(poolKey.pipelineKey)", category: .nostr)
                self.handleDisconnection(
                    poolKey: poolKey,
                    error: URLError(.timedOut),
                    connection: connection
                )
            case .pong(let error?):
                SecureLogger.debug(
                    "💔 Relay keepalive ping failed for \(poolKey.pipelineKey): \(Self.diagnosticDescription(for: error, viaTor: self.shouldUseTor))",
                    category: .nostr
                )
                self.handleDisconnection(
                    poolKey: poolKey,
                    error: error,
                    connection: connection
                )
            case .pong(nil):
                self.scheduleKeepalivePing(
                    for: poolKey,
                    connection: connection,
                    generation: generation
                )
            }
        }
        keepalives[poolKey] = KeepaliveState(
            token: token,
            connection: connection,
            generation: generation,
            phase: .awaitingPong,
            task: timeoutTask
        )
    }

    func flushPendingSubscriptions(for poolKey: RelayPoolKey) {
        guard let connection = connections[poolKey] else { return }
        var toSend = (pendingSubscriptions[poolKey] ?? [:]).mapValues(\.messageString)
        for (id, state) in subscriptionRequestState
        where state.isolationContext == poolKey.context
            && state.relayURLs.contains(poolKey.url)
            && toSend[id] == nil {
            toSend[id] = state.messageString
        }
        for (id, messageString) in toSend {
            if self.subscriptions[poolKey]?.contains(id) == true {
                markEOSESubscribed(id: id, poolKey: poolKey)
                continue
            }
            startPendingEOSETrackingIfNeeded(id: id)
            subscriptions[poolKey, default: []].insert(id)
            pendingSubscriptions[poolKey]?.removeValue(forKey: id)
            markEOSESubscribed(id: id, poolKey: poolKey)
            let sendGeneration = connectionGeneration
            connection.send(.string(messageString)) { [weak self, weak connection] error in
                Task { @MainActor [weak self, weak connection] in
                    guard let self,
                          self.connectionGeneration == sendGeneration,
                          let connection,
                          self.connections[poolKey] === connection else { return }
                    if let error = error {
                        SecureLogger.error("❌ Failed to send pending subscription to \(poolKey.pipelineKey): \(error)", category: .nostr)
                        self.subscriptions[poolKey]?.remove(id)
                        if self.subscriptionRequestState[id]?.isolationContext == poolKey.context {
                            self.queuePendingSubscription(id: id, messageString: messageString, for: poolKey)
                        }
                        if self.subscriptionRequestState[id]?.isolationContext == poolKey.context,
                           var tracker = self.eoseTrackers[id] {
                            tracker.markSendFailed(relayURL: poolKey.url)
                            if tracker.isComplete {
                                self.eoseTrackers.removeValue(forKey: id)
                                tracker.callback()
                            } else {
                                self.eoseTrackers[id] = tracker
                            }
                        }
                    } else if self.subscriptionRequestState[id]?.isolationContext == poolKey.context {
                        self.eoseTrackers[id]?.hasSentREQ = true
                    }
                }
            }
        }
    }

    nonisolated func receiveMessage(
        from task: NostrRelayConnectionProtocol,
        poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier
    ) {
        let pipelineKey = poolKey.pipelineKey
        task.receive { [weak self] result in
            guard let self = self else { return }

            switch result {
            case .success(let message):
                if self.inboundRouter.yield(InboundFrame(message: message), to: pipelineKey, from: connectionID) {
                    self.receiveMessage(from: task, poolKey: poolKey, connectionID: connectionID)
                }

            case .failure(let error):
                Task { @MainActor in
                    self.handleDisconnection(poolKey: poolKey, error: error, connection: task)
                }
            }
        }
    }

    func deliverVerifiedInboundEvents(
        _ batch: [(subId: String, event: NostrEvent, expectedResetEpoch: UInt64)],
        from poolKey: RelayPoolKey
    ) {
        if !batch.isEmpty, invalidSignatureStrikes[poolKey] != nil {
            maybeResetInvalidSignatureEscalationForHealthyConnection(for: poolKey, now: dependencies.now())
        }
        for item in batch {
            deliverVerifiedInboundEvent(
                subscriptionID: item.subId,
                event: item.event,
                from: poolKey,
                expectedResetEpoch: item.expectedResetEpoch
            )
        }
    }

    func deliverVerifiedInboundEvent(
        subscriptionID subId: String,
        event: NostrEvent,
        from poolKey: RelayPoolKey,
        expectedResetEpoch: UInt64
    ) {
        guard inboundRouter.currentResetEpoch() == expectedResetEpoch else { return }
        if let expectedContext = subscriptionRequestState[subId]?.isolationContext,
           expectedContext != poolKey.context {
            SecureLogger.warning(
                "⚠️ Dropped cross-pool Nostr event id=\(event.id.prefix(16))… sub=\(subId) expected=\(expectedContext.rawValue) got=\(poolKey.context.rawValue)",
                category: .nostr
            )
            return
        }
        if event.kind != 1059 {
            inboundEventLogCount += 1
            if inboundEventLogCount == 1 || inboundEventLogCount.isMultiple(of: TransportConfig.nostrInboundEventLogInterval) {
                SecureLogger.debug("📥 Event #\(inboundEventLogCount) kind=\(event.kind) id=\(event.id.prefix(16))… relay=\(poolKey.pipelineKey)", category: .nostr)
            }
        }
        if let handler = self.messageHandlers[subId] {
            handler(event)
        } else {
            SecureLogger.warning("⚠️ No handler for subscription \(subId)", category: .nostr)
        }
    }

    func handleParsedMessage(
        _ parsed: ParsedInbound,
        from poolKey: RelayPoolKey,
        expectedResetEpoch: UInt64
    ) {
        guard inboundRouter.currentResetEpoch() == expectedResetEpoch else { return }
        switch parsed {
        case .event:
            assertionFailure("inbound EVENT bypassed the verified pipeline")
        case .eose(let subId):
            if let expectedContext = subscriptionRequestState[subId]?.isolationContext,
               expectedContext != poolKey.context {
                return
            }
            if var tracker = eoseTrackers[subId] {
                tracker.recordEOSE(from: poolKey.url)
                if tracker.isComplete {
                    eoseTrackers.removeValue(forKey: subId)
                    tracker.callback()
                } else {
                    let shouldScheduleGrace = tracker.consumeGraceSchedule()
                    let epoch = tracker.epoch
                    eoseTrackers[subId] = tracker
                    if shouldScheduleGrace {
                        dependencies.scheduleAfter(TransportConfig.nostrSubscriptionEOSEGraceSeconds) { [weak self] in
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                guard let current = self.eoseTrackers[subId], current.epoch == epoch else { return }
                                self.eoseTrackers.removeValue(forKey: subId)
                                current.callback()
                            }
                        }
                    }
                }
            }
        case .ok(let eventId, let success, let reason):
            resolveConfirmedSend(eventID: eventId, poolKey: poolKey, accepted: success)
            resolveFireAndForgetOK(eventID: eventId, poolKey: poolKey, accepted: success)
            if success {
                _ = Self.removePendingGiftWrap(id: eventId)
                SecureLogger.debug("✅ Accepted id=\(eventId.prefix(16))… relay=\(poolKey.pipelineKey)", category: .nostr)
            } else {
                let isGiftWrap = Self.removePendingGiftWrap(id: eventId)
                if isGiftWrap {
                    SecureLogger.warning("📮 Rejected id=\(eventId.prefix(16))… relay=\(poolKey.pipelineKey) reason=\(reason)", category: .nostr)
                } else {
                    SecureLogger.error("📮 Rejected id=\(eventId.prefix(16))… relay=\(poolKey.pipelineKey) reason=\(reason)", category: .nostr)
                }
            }
        }
    }

    func encodeEventMessage(_ event: NostrEvent) -> String? {
        let req = NostrRequest.event(event)
        do {
            let data = try encoder.encode(req)
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            SecureLogger.error("Failed to encode event: \(error)", category: .nostr)
            return nil
        }
    }

    func sendEncodedToRelay(
        event: NostrEvent,
        encodedMessage: String,
        connection: NostrRelayConnectionProtocol,
        poolKey: RelayPoolKey,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        SecureLogger.debug("📤 Send kind=\(event.kind) id=\(event.id.prefix(16))… relay=\(poolKey.pipelineKey)", category: .nostr)

        let sendGeneration = connectionGeneration
        connection.send(.string(encodedMessage)) { [weak self, weak connection] error in
            Task { @MainActor [weak self, weak connection] in
                guard let self,
                      self.connectionGeneration == sendGeneration,
                      let connection,
                      self.connections[poolKey] === connection else { return }
                if let error = error {
                    SecureLogger.error("❌ Failed to send event to \(poolKey.pipelineKey): \(error)", category: .nostr)
                    completion?(false)
                } else {
                    if let index = self.relayIndexByKey[poolKey] {
                        self.relayStates[index].messagesSent += 1
                    }
                    completion?(true)
                }
            }
        }
    }

    func updateRelayStatus(_ poolKey: RelayPoolKey, isConnected: Bool, error: Error? = nil) {
        let now = dependencies.now()
        if let index = relayIndexByKey[poolKey] {
            relayStates[index].isConnected = isConnected
            relayStates[index].lastError = error
            if isConnected {
                relayStates[index].reconnectAttempts = 0
                relayStates[index].nextReconnectTime = nil
            } else {
                relayStates[index].lastDisconnectedAt = now
            }
        }
        if invalidSignatureStrikes[poolKey] != nil {
            if isConnected {
                invalidSignatureStrikes[poolKey]?.connectedAt = now
                invalidSignatureStrikes[poolKey]?.cooldownUntil = nil
            } else {
                invalidSignatureStrikes[poolKey]?.connectedAt = nil
            }
        }
        updateConnectionStatus()
        if isConnected {
            if poolKey.context == .nostrDM {
                dmTorFailedPoolsInCurrentWave.removeAll()
                dmTorFailedWaveCount = 0
                lastStalledTorRestartAt = nil
                consecutiveStalledTorRestarts = 0
            }
            flushConfirmedSendsAwaitingConnect(for: poolKey)
            flushMessageQueue(for: poolKey)
        }
    }

    func updateConnectionStatus() {
        let nextConnected = relayStates.contains { $0.isConnected }
        if nextConnected != isConnected {
            isConnected = nextConnected
        }
        let nextDMConnected = relayStates.contains {
            $0.isConnected && $0.isolationContext == .nostrDM && defaultRelaySet.contains($0.url)
        }
        if nextDMConnected != isDMRelayConnected {
            isDMRelayConnected = nextDMConnected
        }
        let nextFeedConnected = relayStates.contains {
            $0.isConnected && $0.isolationContext == .nostrFeed && defaultRelaySet.contains($0.url)
        }
        if nextFeedConnected != isFeedRelayConnected {
            isFeedRelayConnected = nextFeedConnected
        }
    }

    func settleEOSETrackers(droppingPoolKey poolKey: RelayPoolKey) {
        for (id, var tracker) in eoseTrackers where tracker.tracks(relayURL: poolKey.url) {
            if let expectedContext = subscriptionRequestState[id]?.isolationContext,
               expectedContext != poolKey.context {
                continue
            }
            tracker.dropRelay(poolKey.url)
            if tracker.isComplete {
                eoseTrackers.removeValue(forKey: id)
                tracker.callback()
            } else {
                eoseTrackers[id] = tracker
            }
        }
    }

    /// Whether any of `relayUrls` currently holds a live connection (optionally
    /// scoped to `isolationContext`).
    func isAnyRelayConnected(
        among relayUrls: [String],
        isolationContext: TorURLSession.IsolationContext? = nil
    ) -> Bool {
        let normalizedSet = Set(relayUrls.map { NostrRelayURL.normalized($0) ?? $0 })
        if let isolationContext {
            for url in normalizedSet {
                if let index = relayIndexByKey[RelayPoolKey(url: url, context: isolationContext)],
                   relayStates[index].isConnected {
                    return true
                }
            }
            return false
        }
        return relayStates.contains { $0.isConnected && normalizedSet.contains($0.url) }
    }

    func markEOSESubscribed(id: String, poolKey: RelayPoolKey) {
        if let expectedContext = subscriptionRequestState[id]?.isolationContext,
           expectedContext != poolKey.context {
            return
        }
        guard var tracker = eoseTrackers[id],
              tracker.markSubscribed(relayURL: poolKey.url) else { return }
        eoseTrackers[id] = tracker
    }

    func handleDisconnection(
        poolKey: RelayPoolKey,
        error: Error,
        connection: NostrRelayConnectionProtocol? = nil
    ) {
        if let connection, connections[poolKey] !== connection { return }
        let removedConnection = removeConnection(for: poolKey)
        removedConnection?.cancel(with: .goingAway, reason: nil)
        if let removedConnection {
            requeueInFlightFireAndForgetWrites(for: poolKey, connectionID: ObjectIdentifier(removedConnection))
        }
        if invalidSignatureStrikes[poolKey] != nil {
            maybeResetInvalidSignatureEscalationForHealthyConnection(for: poolKey, now: dependencies.now())
        }
        syncActiveGeohashContexts()
        idleTeardownTokens.removeValue(forKey: poolKey)
        cancelConnectTimeoutTask(for: poolKey)
        cancelKeepaliveTask(for: poolKey)
        teardownRelayInboundPipeline(for: poolKey)
        subscriptions.removeValue(forKey: poolKey)
        let awaitingConfirmation = confirmedSends.compactMap { eventID, state in
            (state.awaitingPools.contains(poolKey) || state.awaitingConnectPools.contains(poolKey)) ? eventID : nil
        }
        for eventID in awaitingConfirmation {
            resolveConfirmedSend(eventID: eventID, poolKey: poolKey, accepted: false)
        }
        let hadErrorBefore = relayIndexByKey[poolKey].map { relayStates[$0].lastError != nil } ?? false
        updateRelayStatus(poolKey, isConnected: false, error: error)
        settleEOSETrackers(droppingPoolKey: poolKey)
        if !dependencies.activationAllowed() {
            return
        }

        if shouldUseTor && handleTorCircuitRotationAndStallRecovery(afterFailureOf: poolKey) {
            return
        }

        let ns = error as NSError
        if backoffPolicy.isPermanentDisconnectError(error, viaTor: shouldUseTor) {
            if let index = relayIndexByKey[poolKey] {
                if !hadErrorBefore {
                    SecureLogger.warning("Nostr relay permanent failure for \(poolKey.pipelineKey) - not retrying (code=\(ns.code))", category: .nostr)
                }
                relayStates[index].lastError = error
                relayStates[index].reconnectAttempts = maxReconnectAttempts
                relayStates[index].nextReconnectTime = nil
            }
            pendingSubscriptions[poolKey] = nil
            // Standing default DM pools, and feed pools with a registered
            // subscription, must not stay dead forever after a transient
            // DNS/WAF outage: schedule a cooldown retry so they recover
            // automatically once `failureCooldownSeconds` elapses.
            if recoversAfterFailureCooldown(poolKey) && allowDefaultRelays {
                scheduleStandingPoolCooldownRetry(for: poolKey, delay: backoffPolicy.failureCooldownSeconds + 1.0)
            }
            return
        }

        guard let index = relayIndexByKey[poolKey] else { return }

        relayStates[index].reconnectAttempts += 1

        if relayStates[index].reconnectAttempts >= maxReconnectAttempts {
            SecureLogger.warning("Max reconnection attempts (\(maxReconnectAttempts)) reached for \(poolKey.pipelineKey)", category: .nostr)
            if recoversAfterFailureCooldown(poolKey) && allowDefaultRelays {
                let retryDelay = isDMRelayConnected
                    ? backoffPolicy.failureCooldownSeconds + 1.0
                    : backoffPolicy.maxBackoffInterval
                scheduleStandingPoolCooldownRetry(for: poolKey, delay: retryDelay)
            }
            return
        }

        let (baseBackoffInterval, backoffInterval) = backoffPolicy.backoffInterval(
            forAttempt: relayStates[index].reconnectAttempts,
            jitterUnit: dependencies.jitterUnit()
        )

        let nextReconnectTime = dependencies.now().addingTimeInterval(backoffInterval)
        relayStates[index].nextReconnectTime = nextReconnectTime

        SecureLogger.debug(
            "🔄 Reconnect \(poolKey.pipelineKey) in \(String(format: "%.1f", backoffInterval))s (base \(String(format: "%.1f", baseBackoffInterval))s, attempt \(relayStates[index].reconnectAttempts)/\(maxReconnectAttempts))",
            category: .nostr
        )

        let gen = connectionGeneration
        let expectedAttempt = relayStates[index].reconnectAttempts
        dependencies.scheduleAfter(backoffInterval) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                guard gen == self.connectionGeneration else { return }
                guard let currentIndex = self.relayIndexByKey[poolKey],
                      self.relayStates[currentIndex].nextReconnectTime == nextReconnectTime,
                      self.relayStates[currentIndex].reconnectAttempts == expectedAttempt else {
                    return
                }
                self.relayStates[currentIndex].nextReconnectTime = nil
                self.connectToRelayPool(poolKey)
            }
        }
    }

    /// Rotates the Tor SOCKS5 circuit for `poolKey.context` once all sockets in
    /// that context have failed with no connected relay left, so retries never
    /// keep hitting the same broken or blocked exit node. For standing `.nostrDM`
    /// pools, if every default relay fails across consecutive rotated circuits
    /// while Tor still claims ready (e.g. blackholed guard TCP socket after an
    /// interface roam), triggers a rate-limited Arti restart and returns `true`.
    private func handleTorCircuitRotationAndStallRecovery(afterFailureOf poolKey: RelayPoolKey) -> Bool {
        let context = poolKey.context
        let hasConnectedInContext = relayStates.contains {
            $0.isolationContext == context && $0.isConnected
        }
        guard !hasConnectedInContext else { return false }

        if isStandingDefaultPool(poolKey) {
            dmTorFailedPoolsInCurrentWave.insert(poolKey)
            let eligibleStandingCount = max(1, defaultRelays.reduce(into: 0) { count, url in
                let key = RelayPoolKey(url: url, context: .nostrDM)
                guard relayIndexByKey[key] != nil else { return }
                if dmTorFailedPoolsInCurrentWave.contains(key) || !isPermanentlyFailed(key) {
                    count += 1
                }
            })
            guard dmTorFailedPoolsInCurrentWave.count >= eligibleStandingCount else {
                return false
            }
            dmTorFailedPoolsInCurrentWave.removeAll()
            dependencies.rotateSessionForContext?(.nostrDM)
            dmTorFailedWaveCount += 1

            if dmTorFailedWaveCount >= Self.stalledTorFailedWaveThreshold,
               dependencies.torIsReady(),
               dependencies.torIsForeground(),
               dependencies.restartTorForStalledCircuits != nil {
                let now = dependencies.now()
                let cooldown = Self.stalledTorRestartCooldown(afterConsecutiveRestarts: consecutiveStalledTorRestarts)
                let cooldownPassed = lastStalledTorRestartAt.map {
                    now.timeIntervalSince($0) >= cooldown
                } ?? true
                if cooldownPassed {
                    lastStalledTorRestartAt = now
                    consecutiveStalledTorRestarts += 1
                    dmTorFailedWaveCount = 0
                    SecureLogger.warning(
                        "🔄 All DM relays failed across consecutive Tor circuits while Tor reported ready; restarting Arti",
                        category: .nostr
                    )
                    dependencies.restartTorForStalledCircuits?()
                    return true
                }
            }
            return false
        }

        // Non-DM contexts (geohash / courier): rotate circuit once no socket in
        // this context remains connected or in flight.
        let hasInFlightInContext = connections.keys.contains { $0.context == context }
        if !hasInFlightInContext {
            dependencies.rotateSessionForContext?(context)
        }
        return false
    }

    private func scheduleStandingPoolCooldownRetry(for poolKey: RelayPoolKey, delay: TimeInterval) {
        let scheduledReconnectTime = dependencies.now().addingTimeInterval(delay)
        if let index = relayIndexByKey[poolKey] {
            relayStates[index].nextReconnectTime = scheduledReconnectTime
        }
        let gen = connectionGeneration
        dependencies.scheduleAfter(delay) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      gen == self.connectionGeneration,
                      self.dependencies.activationAllowed(),
                      self.recoversAfterFailureCooldown(poolKey),
                      self.allowDefaultRelays,
                      let index = self.relayIndexByKey[poolKey],
                      self.relayStates[index].nextReconnectTime == scheduledReconnectTime,
                      !self.relayStates[index].isConnected,
                      self.connections[poolKey] == nil else { return }
                self.relayStates[index].reconnectAttempts = 0
                self.relayStates[index].nextReconnectTime = nil
                self.relayStates[index].lastError = nil
                self.connectToRelayPool(poolKey)
            }
        }
    }

    // MARK: - Public Utility Methods

    /// Manually retry connection to a specific relay (in `isolationContext`, or all pools for `relayUrl` if nil).
    func retryConnection(
        to relayUrl: String,
        isolationContext: TorURLSession.IsolationContext? = nil
    ) {
        let normalizedRelayUrl = NostrRelayURL.normalized(relayUrl) ?? relayUrl
        let matchingKeys: [RelayPoolKey]
        if let isolationContext {
            let single = RelayPoolKey(url: normalizedRelayUrl, context: isolationContext)
            matchingKeys = relayIndexByKey[single] != nil ? [single] : []
        } else {
            matchingKeys = relayStates
                .filter { $0.url == normalizedRelayUrl }
                .map { RelayPoolKey(url: $0.url, context: $0.isolationContext) }
        }
        guard !matchingKeys.isEmpty else { return }

        for poolKey in matchingKeys {
            guard let index = relayIndexByKey[poolKey] else { continue }
            relayStates[index].isConnected = false
            relayStates[index].reconnectAttempts = 0
            relayStates[index].nextReconnectTime = nil
            relayStates[index].lastError = nil
            invalidSignatureStrikes.removeValue(forKey: poolKey)
            subscriptions.removeValue(forKey: poolKey)
            idleTeardownTokens.removeValue(forKey: poolKey)
            cancelConnectTimeoutTask(for: poolKey)
            cancelKeepaliveTask(for: poolKey)
            let awaitingConfirmation = confirmedSends.compactMap { eventID, state in
                (state.awaitingPools.contains(poolKey) || state.awaitingConnectPools.contains(poolKey)) ? eventID : nil
            }
            for eventID in awaitingConfirmation {
                resolveConfirmedSend(eventID: eventID, poolKey: poolKey, accepted: false)
            }

            if let connection = removeConnection(for: poolKey) {
                requeueInFlightFireAndForgetWrites(for: poolKey, connectionID: ObjectIdentifier(connection))
                connection.cancel(with: .goingAway, reason: nil)
                teardownRelayInboundPipeline(for: poolKey)
            }
        }
        updateConnectionStatus()

        for poolKey in matchingKeys {
            connectToRelayPool(poolKey)
        }
        syncActiveGeohashContexts()
    }

    /// Get detailed status for all relays
    func getRelayStatuses() -> [(url: String, isConnected: Bool, reconnectAttempts: Int, nextReconnectTime: Date?)] {
        relayStates.map { relay in
            (url: relay.url,
             isConnected: relay.isConnected,
             reconnectAttempts: relay.reconnectAttempts,
             nextReconnectTime: relay.nextReconnectTime)
        }
    }

    #if DEBUG
    var debugPendingMessageQueueCount: Int {
        messageQueue.count
    }

    var debugInFlightFireAndForgetWriteCount: Int {
        inFlightFireAndForgetWrites.count
    }

    func debugInvalidSignatureStrikeCount(for relayUrl: String) -> Int {
        let normalized = NostrRelayURL.normalized(relayUrl) ?? relayUrl
        return invalidSignatureStrikes[RelayPoolKey(url: normalized, context: .nostrDM)]?.strikeTimestamps.count ?? 0
    }

    func debugPendingSubscriptionCount(
        for relayUrl: String,
        isolationContext: TorURLSession.IsolationContext = .nostrDM
    ) -> Int {
        let normalized = NostrRelayURL.normalized(relayUrl) ?? relayUrl
        return pendingSubscriptions[RelayPoolKey(url: normalized, context: isolationContext)]?.count ?? 0
    }

    func debugPendingSubscriptionIDs(
        for relayUrl: String,
        isolationContext: TorURLSession.IsolationContext = .nostrDM
    ) -> Set<String> {
        let normalized = NostrRelayURL.normalized(relayUrl) ?? relayUrl
        guard let map = pendingSubscriptions[RelayPoolKey(url: normalized, context: isolationContext)] else { return [] }
        return Set(map.keys)
    }

    func debugActivePoolContexts(for relayUrl: String) -> Set<TorURLSession.IsolationContext> {
        let normalized = NostrRelayURL.normalized(relayUrl) ?? relayUrl
        return Set(connections.keys.filter { $0.url == normalized }.map(\.context))
    }

    var debugMessageHandlerCount: Int {
        messageHandlers.count
    }

    var debugSubscriptionRequestCount: Int {
        subscriptionRequestState.count
    }

    var debugPendingEOSECallbackCount: Int {
        pendingEOSECallbacks.count
    }

    var debugDuplicateInboundEventDropCount: Int {
        inboundRouter.totalDuplicateInboundEventDropCount
    }

    func debugDuplicateInboundEventDropCount(forSubscriptionID subscriptionID: String) -> Int {
        inboundRouter.duplicateInboundEventDropCount(forSubscriptionID: subscriptionID)
    }

    func debugFlushMessageQueue() {
        flushMessageQueue(for: nil)
    }
    #endif

    /// Reset all relay connections
    func resetAllConnections() {
        disconnect()
        connectionGeneration &+= 1

        for index in relayStates.indices {
            relayStates[index].reconnectAttempts = 0
            relayStates[index].nextReconnectTime = nil
            relayStates[index].lastError = nil
        }

        connect()
    }

    // MARK: - Forged-Signature Strike Tracking & Cooldown

    nonisolated static func invalidSignatureCooldownSeconds(forEscalation escalation: Int) -> TimeInterval {
        let ladder = TransportConfig.nostrInvalidSignatureCooldownLadderSeconds
        guard !ladder.isEmpty else { return 60.0 }
        let index = min(max(escalation - 1, 0), ladder.count - 1)
        return ladder[index]
    }

    func isStrikeCooldownActive(_ poolKey: RelayPoolKey) -> Bool {
        guard let cooldownUntil = invalidSignatureStrikes[poolKey]?.cooldownUntil else { return false }
        let now = dependencies.now()
        if now >= cooldownUntil {
            invalidSignatureStrikes[poolKey]?.cooldownUntil = nil
            return false
        }
        let maxCooldown = TransportConfig.nostrInvalidSignatureCooldownLadderSeconds.last ?? 300.0
        if cooldownUntil.timeIntervalSince(now) > maxCooldown {
            let clamped = now.addingTimeInterval(maxCooldown)
            invalidSignatureStrikes[poolKey]?.cooldownUntil = clamped
            if let index = relayIndexByKey[poolKey] {
                relayStates[index].nextReconnectTime = clamped
            }
        }
        return true
    }

    func maybeResetInvalidSignatureEscalationForHealthyConnection(for poolKey: RelayPoolKey, now: Date) {
        guard var state = invalidSignatureStrikes[poolKey] else { return }
        let window = TransportConfig.nostrInvalidSignatureStrikeWindowSeconds
        state.strikeTimestamps.removeAll { ts in
            let age = now.timeIntervalSince(ts)
            return age < 0 || age >= window
        }
        if let connectedAt = state.connectedAt {
            let uptime = now.timeIntervalSince(connectedAt)
            if uptime < 0 {
                state.connectedAt = now
            } else if state.strikeTimestamps.isEmpty,
                      uptime >= TransportConfig.nostrInvalidSignatureHealthyResetSeconds {
                state.escalationCount = 0
            }
        }
        if state.strikeTimestamps.isEmpty && state.escalationCount == 0 && state.cooldownUntil == nil {
            invalidSignatureStrikes.removeValue(forKey: poolKey)
        } else {
            invalidSignatureStrikes[poolKey] = state
        }
    }

    /// Records a Schnorr signature verification failure for `poolKey`.
    /// Returns `true` when the relay pool exceeded the rolling strike threshold
    /// and has been disconnected into cooldown so the inbound consumer stops
    /// processing remaining frames immediately.
    func recordInvalidSignatureStrike(
        for poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier,
        expectedResetEpoch: UInt64
    ) -> Bool {
        guard inboundRouter.currentResetEpoch() == expectedResetEpoch,
              let activeConnection = connections[poolKey],
              ObjectIdentifier(activeConnection) == connectionID else {
            return false
        }
        let now = dependencies.now()
        let window = TransportConfig.nostrInvalidSignatureStrikeWindowSeconds
        var state = invalidSignatureStrikes[poolKey] ?? InvalidSignatureStrikeState()
        if state.connectedAt == nil,
           let index = relayIndexByKey[poolKey],
           relayStates[index].isConnected {
            state.connectedAt = now
        }
        state.strikeTimestamps.removeAll { ts in
            let age = now.timeIntervalSince(ts)
            return age < 0 || age >= window
        }
        if state.strikeTimestamps.isEmpty, let connectedAt = state.connectedAt {
            let uptime = now.timeIntervalSince(connectedAt)
            if uptime < 0 {
                state.connectedAt = now
            } else if uptime >= TransportConfig.nostrInvalidSignatureHealthyResetSeconds {
                state.escalationCount = 0
            }
        }
        state.strikeTimestamps.append(now)
        if state.strikeTimestamps.count < TransportConfig.nostrInvalidSignatureStrikeThreshold {
            invalidSignatureStrikes[poolKey] = state
            return false
        }

        state.strikeTimestamps.removeAll(keepingCapacity: false)
        state.connectedAt = nil
        state.escalationCount += 1
        let cooldown = Self.invalidSignatureCooldownSeconds(forEscalation: state.escalationCount)
        let cooldownUntil = now.addingTimeInterval(cooldown)
        state.cooldownUntil = cooldownUntil
        invalidSignatureStrikes[poolKey] = state

        quarantineRelayPoolForForgedSignatures(
            poolKey: poolKey,
            connection: activeConnection,
            cooldown: cooldown,
            cooldownUntil: cooldownUntil,
            escalation: state.escalationCount,
            now: now
        )
        return true
    }

    private func quarantineRelayPoolForForgedSignatures(
        poolKey: RelayPoolKey,
        connection: NostrRelayConnectionProtocol,
        cooldown: TimeInterval,
        cooldownUntil: Date,
        escalation: Int,
        now: Date
    ) {
        guard connections[poolKey] === connection else { return }
        SecureLogger.warning(
            "🚫 Quarantining Nostr relay \(poolKey.pipelineKey) after \(TransportConfig.nostrInvalidSignatureStrikeThreshold) invalid signatures in \(Int(TransportConfig.nostrInvalidSignatureStrikeWindowSeconds))s (ban #\(escalation), cooldown \(Int(cooldown))s)",
            category: .nostr
        )
        let removedConnection = removeConnection(for: poolKey)
        removedConnection?.cancel(with: .policyViolation, reason: nil)
        let quarantinedWriteKeys = inFlightFireAndForgetWrites.keys.filter { $0.poolKey == poolKey }
        for key in quarantinedWriteKeys {
            inFlightFireAndForgetWrites.removeValue(forKey: key)
        }
        syncActiveGeohashContexts()
        idleTeardownTokens.removeValue(forKey: poolKey)
        cancelConnectTimeoutTask(for: poolKey)
        cancelKeepaliveTask(for: poolKey)
        teardownRelayInboundPipeline(for: poolKey, dropBuffered: true, cancelTask: true)
        subscriptions.removeValue(forKey: poolKey)
        let awaitingConfirmation = confirmedSends.compactMap { eventID, state in
            (state.awaitingPools.contains(poolKey) || state.awaitingConnectPools.contains(poolKey)) ? eventID : nil
        }
        for eventID in awaitingConfirmation {
            resolveConfirmedSend(eventID: eventID, poolKey: poolKey, accepted: false)
        }
        if let index = relayIndexByKey[poolKey] {
            relayStates[index].isConnected = false
            relayStates[index].lastError = RelaySecurityError.forgedSignatureFlood
            relayStates[index].lastDisconnectedAt = now
            relayStates[index].nextReconnectTime = cooldownUntil
        }
        updateConnectionStatus()
        settleEOSETrackers(droppingPoolKey: poolKey)

        guard dependencies.activationAllowed(), relayIndexByKey[poolKey] != nil else { return }
        scheduleStrikeCooldownReconnect(for: poolKey, cooldown: cooldown, cooldownUntil: cooldownUntil)
    }

    private func scheduleStrikeCooldownReconnect(
        for poolKey: RelayPoolKey,
        cooldown: TimeInterval,
        cooldownUntil: Date
    ) {
        let gen = connectionGeneration
        dependencies.scheduleAfter(cooldown) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      gen == self.connectionGeneration,
                      self.dependencies.activationAllowed(),
                      let index = self.relayIndexByKey[poolKey],
                      self.invalidSignatureStrikes[poolKey]?.cooldownUntil == cooldownUntil,
                      !self.relayStates[index].isConnected,
                      self.connections[poolKey] == nil else {
                    return
                }
                self.invalidSignatureStrikes[poolKey]?.cooldownUntil = nil
                self.relayStates[index].nextReconnectTime = nil
                self.relayStates[index].lastError = nil
                self.connectToRelayPool(poolKey)
            }
        }
    }

    // MARK: - Failure classification
    func isPermanentlyFailed(_ poolKey: RelayPoolKey) -> Bool {
        if isStrikeCooldownActive(poolKey) {
            return true
        }
        guard let index = relayIndexByKey[poolKey] else { return false }
        let r = relayStates[index]
        return backoffPolicy.isPermanentlyFailed(
            reconnectAttempts: r.reconnectAttempts,
            lastError: r.lastError,
            lastDisconnectedAt: r.lastDisconnectedAt,
            now: dependencies.now(),
            viaTor: shouldUseTor
        )
    }
}
