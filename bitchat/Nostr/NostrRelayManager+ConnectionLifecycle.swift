import BitLogger
import Foundation
import Synchronization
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
        closeGiftWrapSendPoolWhenQuiet(poolKey, connection: task)

        let connectionID = ObjectIdentifier(task)
        inboundRouter.registerActiveConnection(connectionID, for: poolKey.pipelineKey)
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
                self.ensureRelayInboundPipeline(for: poolKey, connectionID: connectionID)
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
        final class PingLatch: Sendable {
            private let settled = Mutex(false)

            func claim() -> Bool {
                settled.withLock { alreadySettled in
                    guard !alreadySettled else { return false }
                    alreadySettled = true
                    return true
                }
            }
        }
        let latch = PingLatch()
        let timeoutTask: Task<Void, Never>? = timeoutSeconds > 0
            ? Task { @MainActor in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                guard !Task.isCancelled else { return }
                guard latch.claim() else { return }
                onCompletion(.timedOut)
            }
            : nil
        connection.sendPing { error in
            guard latch.claim() else { return }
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
        if poolKey.context.isDynamicGeohash,
           !poolKey.context.isGiftWrapSend,
           !retainedPoolKeys().contains(poolKey) {
            dropRelayPools([poolKey], pruneSubscriptionIntent: false)
            if !relayStates.contains(where: { $0.isolationContext == poolKey.context }) {
                dependencies.evictSessionForContext?(poolKey.context)
            }
            return
        }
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
            if poolKey.context.isGiftWrapSend {
                sendWaitingGiftWraps(to: poolKey)
            } else {
                flushConfirmedSendsAwaitingConnect(for: poolKey)
                flushMessageQueue(for: poolKey)
            }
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


    func handleDisconnection(
        poolKey: RelayPoolKey,
        error: Error,
        connection: NostrRelayConnectionProtocol? = nil
    ) {
        if let connection, connections[poolKey] !== connection { return }
        let wasConnected = connectedConnection(for: poolKey) != nil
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
        // A wrap pool that never opened keeps its backoff: the wrap that wanted
        // it can be sent again. One that was open has nothing to come back for.
        if wasConnected {
            forgetUnusedGiftWrapSendPools(among: [poolKey])
            guard relayIndexByKey[poolKey] != nil else { return }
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
            // Standing default DM pools, feed pools with a registered
            // subscription, and geographic pools with active subscription or
            // pending write intent must not stay dead forever after a transient
            // DNS/WAF outage: schedule a cooldown retry so they recover
            // automatically once `failureCooldownSeconds` elapses.
            if shouldScheduleCooldownRecovery(for: poolKey) {
                schedulePoolCooldownRetry(for: poolKey, delay: backoffPolicy.failureCooldownSeconds + 1.0)
            }
            return
        }

        guard let index = relayIndexByKey[poolKey] else { return }

        relayStates[index].reconnectAttempts += 1

        if relayStates[index].reconnectAttempts >= maxReconnectAttempts {
            SecureLogger.warning("Max reconnection attempts (\(maxReconnectAttempts)) reached for \(poolKey.pipelineKey)", category: .nostr)
            if shouldScheduleCooldownRecovery(for: poolKey) {
                let hasConnectedPeer: Bool
                if poolKey.context.isDynamicGeohash {
                    hasConnectedPeer = relayStates.contains {
                        $0.isolationContext == poolKey.context && $0.isConnected
                    }
                } else {
                    hasConnectedPeer = isDMRelayConnected
                }
                let retryDelay = hasConnectedPeer
                    ? backoffPolicy.failureCooldownSeconds + 1.0
                    : backoffPolicy.maxBackoffInterval
                schedulePoolCooldownRetry(for: poolKey, delay: retryDelay)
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
        let expectedRelayID = relayStates[index].id
        dependencies.scheduleAfter(backoffInterval) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                guard gen == self.connectionGeneration else { return }
                guard let currentIndex = self.relayIndexByKey[poolKey],
                      self.relayStates[currentIndex].id == expectedRelayID,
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

    private func schedulePoolCooldownRetry(for poolKey: RelayPoolKey, delay: TimeInterval) {
        guard let initialIndex = relayIndexByKey[poolKey] else { return }
        let expectedRelayID = relayStates[initialIndex].id
        let scheduledReconnectTime = dependencies.now().addingTimeInterval(delay)
        relayStates[initialIndex].nextReconnectTime = scheduledReconnectTime
        let gen = connectionGeneration
        dependencies.scheduleAfter(delay) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      gen == self.connectionGeneration,
                      self.dependencies.activationAllowed() else { return }
                self.removeExpiredPendingSends()
                guard self.shouldScheduleCooldownRecovery(for: poolKey) else {
                    if poolKey.context.isDynamicGeohash && !poolKey.context.isGiftWrapSend {
                        self.pruneUnusedGeoRelayPools(disconnectedOnly: true)
                    }
                    return
                }
                guard let index = self.relayIndexByKey[poolKey],
                      self.relayStates[index].id == expectedRelayID,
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

}
