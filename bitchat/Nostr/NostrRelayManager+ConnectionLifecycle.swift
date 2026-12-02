import BitLogger
import Combine
import Foundation
import os

extension NostrRelayManager {
    // MARK: - Private Methods

    var shouldWaitForTorBeforeConnecting: Bool {
        shouldUseTor && dependencies.torEnforced() && !dependencies.torIsReady()
    }

    func connectToRelays(_ relayUrls: [String], shouldLog: Bool = false) {
        guard dependencies.activationAllowed() else { return }
        sweepStalePendingSubscriptions()
        let targets = allowedRelayList(from: relayUrls).filter {
            connections[$0] == nil && !isPermanentlyFailed($0)
        }
        guard !targets.isEmpty else { return }

        if shouldWaitForTorBeforeConnecting {
            queueConnectionsUntilTorReady(targets)
            return
        }

        if shouldLog {
            let route = shouldUseTor ? "via Tor" : "direct"
            SecureLogger.debug("🌐 Connecting to \(targets.count) Nostr relay(s) (\(route))", category: .nostr)
        }

        for url in targets {
            connectToRelay(url)
        }
    }

    func queueConnectionsUntilTorReady(_ relayUrls: [String]) {
        let targets = allowedRelayList(from: relayUrls).filter {
            connections[$0] == nil && !isPermanentlyFailed($0)
        }
        guard !targets.isEmpty else { return }

        pendingTorConnectionURLs.formUnion(targets)
        guard !awaitingTorForConnections else { return }

        awaitingTorForConnections = true
        let generation = connectionGeneration
        dependencies.awaitTorReady { [weak self] ready in
            guard let self else { return }
            guard generation == self.connectionGeneration else { return }

            let pending = Array(self.pendingTorConnectionURLs)
            self.pendingTorConnectionURLs.removeAll()
            self.awaitingTorForConnections = false

            guard ready else {
                self.torReadyWaitAttempts += 1
                if self.torReadyWaitAttempts < TransportConfig.nostrTorReadyMaxWaitAttempts {
                    SecureLogger.warning("Tor not ready; re-queueing \(pending.count) relay connection(s) (attempt \(self.torReadyWaitAttempts))", category: .nostr)
                    self.queueConnectionsUntilTorReady(pending)
                } else {
                    // Still fail-closed (no network), but unblock any callers
                    // waiting on EOSE so the UI doesn't hang indefinitely.
                    // Queued subscriptions/sends are kept and flush if a later
                    // trigger (e.g. app foreground) brings Tor up.
                    SecureLogger.error("❌ Tor not ready after \(self.torReadyWaitAttempts) wait(s); aborting relay connections (fail-closed)", category: .nostr)
                    self.torReadyWaitAttempts = 0
                    self.unblockPendingEOSECallbacks(reason: "tor-unavailable")
                }
                return
            }

            self.torReadyWaitAttempts = 0
            self.promoteAllPendingEOSECallbacks()
            self.connectToRelays(pending, shouldLog: true)
        }
    }

    /// Park an EOSE callback while Tor is not yet ready, and schedule the same
    /// fallback timeout `startEOSETracking` uses. Without it, a parked callback
    /// would only be unblocked by Tor-readiness retry exhaustion (several
    /// awaitReady timeouts, i.e. minutes), leaving callers hanging far past the
    /// normal EOSE fallback. If Tor recovers first the callback is promoted to
    /// a real EOSE tracker (`startPendingEOSETrackingIfNeeded`), and if retry
    /// exhaustion fires first it is drained by `unblockPendingEOSECallbacks`;
    /// either way it leaves `pendingEOSECallbacks` and this timer is a no-op.
    func parkEOSECallbackUntilTorReady(id: String, callback: @escaping () -> Void) {
        eoseTrackerEpoch += 1
        let epoch = eoseTrackerEpoch
        pendingEOSECallbacks[id] = ParkedEOSECallback(epoch: epoch, callback: callback)
        let generation = connectionGeneration
        dependencies.scheduleAfter(TransportConfig.nostrSubscriptionEOSEFallbackSeconds) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Stale timers from a previous connection generation or a
                // replaced subscription epoch are void.
                guard generation == self.connectionGeneration,
                      let parked = self.pendingEOSECallbacks[id],
                      parked.epoch == epoch else { return }
                self.pendingEOSECallbacks.removeValue(forKey: id)
                SecureLogger.warning("Unblocking Tor-parked EOSE callback for \(id) after fallback timeout", category: .nostr)
                parked.callback()
            }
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
        return requestState.relayURLs.allSatisfy { url in
            pendingSubscriptions[url]?[id]?.messageString == requestState.messageString ||
                subscriptions[url]?.contains(id) == true
        }
    }

    func queuePendingSubscription(id: String, messageString: String, for url: String) {
        var map = pendingSubscriptions[url] ?? [:]
        pendingSubscriptionSequence &+= 1
        map[id] = PendingSubscription(
            messageString: messageString,
            queuedAt: dependencies.now(),
            sequence: pendingSubscriptionSequence
        )
        // Bound per-relay pending REQs; evict oldest by insertion order. The
        // durable intent stays in subscriptionRequestState, so an evicted REQ
        // is still replayed if its subscription is active when the relay
        // (re)connects.
        var evictedCount = 0
        while map.count > TransportConfig.nostrPendingSubscriptionsPerRelayCap,
              let oldest = map.min(by: { $0.value.sequence < $1.value.sequence }) {
            map.removeValue(forKey: oldest.key)
            evictedCount += 1
        }
        if evictedCount > 0 {
            // Bounds proof: the cap eviction actually removed entries.
            SecureLogger.warning(
                "📋 Evicted \(evictedCount) pending sub(s) over cap for \(url)",
                category: .nostr
            )
        }
        pendingSubscriptions[url] = map
    }

    /// Drop pending REQs older than the TTL. Runs on connect attempts (the
    /// natural maintenance path: connect/ensureConnections/reconnects all
    /// funnel through connectToRelays) so stale entries for relays that never
    /// come up cannot accumulate without bound.
    func sweepStalePendingSubscriptions() {
        let now = dependencies.now()
        for (url, map) in pendingSubscriptions {
            let fresh = map.filter {
                now.timeIntervalSince($0.value.queuedAt) <= TransportConfig.nostrPendingSubscriptionTTLSeconds
            }
            guard fresh.count != map.count else { continue }
            // Bounds proof: the age sweep actually removed entries. Warning
            // (not debug) — stale pending REQs mean a relay never came up.
            SecureLogger.warning(
                "📋 Swept \(map.count - fresh.count) stale pending sub(s) for \(url)",
                category: .nostr
            )
            pendingSubscriptions[url] = fresh.isEmpty ? nil : fresh
        }
    }

    func startEOSETracking(id: String, relayURLs: Set<String>, callback: @escaping () -> Void) {
        eoseTrackerEpoch += 1
        let epoch = eoseTrackerEpoch
        eoseTrackers[id] = NostrRelayEOSETracker(relayURLs: relayURLs, epoch: epoch, callback: callback)
        // Fallback timeout to avoid hanging if a relay never sends EOSE.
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

        if requestState.relayURLs.isEmpty {
            parked.callback()
        } else {
            startEOSETracking(id: id, relayURLs: requestState.relayURLs, callback: parked.callback)
        }
    }

    func connectToRelay(_ urlString: String) {
        // Global network policy gate
        guard dependencies.activationAllowed() else { return }
        guard let url = URL(string: urlString) else { 
            SecureLogger.warning("Invalid relay URL: \(urlString)", category: .nostr)
            return 
        }

        // Avoid initiating connections while app is backgrounded; we'll reconnect on foreground
        if shouldUseTor && dependencies.torEnforced() && !dependencies.torIsForeground() {
            return
        }
        
        // Skip if we already have a connection object
        if connections[urlString] != nil {
            return
        }
        if isPermanentlyFailed(urlString) {
            return
        }
        // If this relay previously reached maxReconnectAttempts and its cooldown
        // has now decayed, reset attempts so it gets full exponential backoff
        // instead of an instant 1-strike re-ban on a single transient error.
        if let index = relayIndexByURL[urlString],
           relayStates[index].reconnectAttempts >= maxReconnectAttempts {
            relayStates[index].reconnectAttempts = 0
            relayStates[index].lastError = nil
        }
        
        // Attempting to connect to Nostr relay via the proxied session
        
        // If Tor is enforced but not ready, delay connection until it is.
        if shouldWaitForTorBeforeConnecting {
            queueConnectionsUntilTorReady([urlString])
            return
        }
        
        let session = dependencies.makeSession()
        let task = session.webSocketTask(with: url)
        
        connections[urlString] = task
        idleTeardownTokens.removeValue(forKey: urlString)
        task.resume()

        // Bring up this relay's own serial verify pipeline before arming the
        // socket, so inbound frames have somewhere to land.
        let connectionID = ObjectIdentifier(task)
        ensureRelayInboundPipeline(for: urlString, connectionID: connectionID)

        // Start receiving messages (re-arms directly off-main via InboundFrameRouter)
        receiveMessage(from: task, relayUrl: urlString, connectionID: connectionID)
        
        // Send initial ping to verify connection, bounded by a one-shot timeout
        // so wedged SOCKS5 / TLS / WebSocket handshakes cannot leave
        // `connections[urlString]` stuck forever without backoff/retry.
        let connectGeneration = connectionGeneration
        let handled = OSAllocatedUnfairLock(initialState: false)
        cancelConnectTimeoutTask(for: urlString)
        let timeoutSeconds = connectPingTimeoutSeconds
        if timeoutSeconds > 0 {
            let timeoutNs = UInt64(timeoutSeconds * 1_000_000_000)
            connectTimeoutTasks[urlString] = Task { @MainActor [weak self, weak task] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard !Task.isCancelled else { return }
                let shouldHandle = handled.withLock { alreadyHandled -> Bool in
                    if alreadyHandled { return false }
                    alreadyHandled = true
                    return true
                }
                guard shouldHandle,
                      let self,
                      let task,
                      self.connectionGeneration == connectGeneration,
                      self.connections[urlString] === task else { return }
                self.connectTimeoutTasks.removeValue(forKey: urlString)
                SecureLogger.warning("⏱️ Timed out connecting to Nostr relay \(urlString)", category: .nostr)
                task.cancel(with: .goingAway, reason: nil)
                let timeoutError = URLError(.timedOut)
                self.updateRelayStatus(urlString, isConnected: false, error: timeoutError)
                self.handleDisconnection(
                    relayUrl: urlString,
                    error: timeoutError,
                    connection: task
                )
            }
        }
        task.sendPing { [weak self] error in
            let shouldHandle = handled.withLock { alreadyHandled -> Bool in
                if alreadyHandled { return false }
                alreadyHandled = true
                return true
            }
            guard shouldHandle else { return }
            Task { @MainActor [weak self] in
                guard let self, self.connections[urlString] === task else { return }
                self.cancelConnectTimeoutTask(for: urlString)
                if error == nil {
                    SecureLogger.debug("✅ Connected to Nostr relay: \(urlString)", category: .nostr)
                    self.updateRelayStatus(urlString, isConnected: true)
                    // Flush any pending subscriptions for this relay
                    self.flushPendingSubscriptions(for: urlString)
                    self.scheduleKeepalivePing(for: urlString, connection: task, generation: connectGeneration)
                } else {
                    SecureLogger.error("❌ Failed to connect to Nostr relay \(urlString): \(error?.localizedDescription ?? "Unknown error")", category: .nostr)
                    self.updateRelayStatus(urlString, isConnected: false, error: error)
                    // Trigger disconnection handler for proper backoff
                    self.handleDisconnection(
                        relayUrl: urlString,
                        error: error ?? NSError(domain: "NostrRelay", code: -1, userInfo: nil),
                        connection: task
                    )
                }
            }
        }
    }

    nonisolated static let defaultConnectPingTimeoutSeconds: TimeInterval = 20.0
    nonisolated static let keepalivePingIntervalSeconds: TimeInterval = 45.0

    func cancelConnectTimeoutTask(for relayUrl: String) {
        connectTimeoutTasks.removeValue(forKey: relayUrl)?.cancel()
    }

    func cancelAllConnectTimeoutTasks() {
        for task in connectTimeoutTasks.values {
            task.cancel()
        }
        connectTimeoutTasks.removeAll(keepingCapacity: false)
    }

    func cancelKeepaliveTask(for relayUrl: String) {
        keepaliveTokens.removeValue(forKey: relayUrl)
        keepaliveTasks.removeValue(forKey: relayUrl)?.cancel()
    }

    func cancelAllKeepaliveTasks() {
        keepaliveTokens.removeAll(keepingCapacity: false)
        for task in keepaliveTasks.values {
            task.cancel()
        }
        keepaliveTasks.removeAll(keepingCapacity: false)
    }

    /// Maximum time to wait for a WebSocket PONG before treating the circuit/socket as dead.
    nonisolated static let keepalivePongTimeoutSeconds: TimeInterval = 15.0

    /// Periodically pings connected WebSockets so half-open Tor circuits or
    /// silently dropped mobile TCP connections are detected and reconnected
    /// instead of leaving `isConnected == true` indefinitely.
    func scheduleKeepalivePing(
        for relayUrl: String,
        connection: NostrRelayConnectionProtocol,
        generation: Int,
        intervalSeconds: TimeInterval = keepalivePingIntervalSeconds,
        pongTimeoutSeconds: TimeInterval = keepalivePongTimeoutSeconds,
        ignoreTestGuard: Bool = false
    ) {
        guard ignoreTestGuard || !TestEnvironment.isRunningTests else { return }
        cancelKeepaliveTask(for: relayUrl)
        let token = UUID()
        keepaliveTokens[relayUrl] = token
        let intervalNs = UInt64(max(0, intervalSeconds) * 1_000_000_000)
        keepaliveTasks[relayUrl] = Task { @MainActor [weak self, weak connection] in
            if intervalNs > 0 {
                try? await Task.sleep(nanoseconds: intervalNs)
            }
            guard !Task.isCancelled,
                  let self,
                  let connection,
                  self.keepaliveTokens[relayUrl] == token,
                  self.connectionGeneration == generation,
                  self.connections[relayUrl] === connection else { return }
            self.sendKeepalivePing(
                for: relayUrl,
                connection: connection,
                generation: generation,
                token: token,
                intervalSeconds: intervalSeconds,
                pongTimeoutSeconds: pongTimeoutSeconds,
                ignoreTestGuard: ignoreTestGuard
            )
        }
    }

    func sendKeepalivePing(
        for relayUrl: String,
        connection: NostrRelayConnectionProtocol,
        generation: Int,
        token: UUID,
        intervalSeconds: TimeInterval,
        pongTimeoutSeconds: TimeInterval = keepalivePongTimeoutSeconds,
        ignoreTestGuard: Bool
    ) {
        // Avoid CheckedContinuation around URLSessionWebSocketTask.sendPing:
        // CFNetwork can invoke pongReceiveHandler more than once on concurrent
        // pong/teardown (which fatal-errors CheckedContinuation.resume) or drop
        // it on invalidation (which leaks the continuation). Gate both the pong
        // callback and a bounded pong-timeout task with a one-shot lock so a
        // blackholed Tor stream cannot keep `isConnected == true` forever.
        let handled = OSAllocatedUnfairLock(initialState: false)
        let timeoutNs = UInt64(max(0, pongTimeoutSeconds) * 1_000_000_000)
        if timeoutNs > 0 {
            keepaliveTasks[relayUrl] = Task { @MainActor [weak self, weak connection] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard !Task.isCancelled else { return }
                let shouldHandle = handled.withLock { alreadyHandled -> Bool in
                    if alreadyHandled { return false }
                    alreadyHandled = true
                    return true
                }
                guard shouldHandle,
                      let self,
                      let connection,
                      self.keepaliveTokens[relayUrl] == token,
                      self.connectionGeneration == generation,
                      self.connections[relayUrl] === connection else { return }
                SecureLogger.debug("💔 Relay keepalive pong timed out for \(relayUrl)", category: .nostr)
                self.handleDisconnection(
                    relayUrl: relayUrl,
                    error: URLError(.timedOut),
                    connection: connection
                )
            }
        }
        connection.sendPing { [weak self, weak connection] error in
            let shouldHandle = handled.withLock { alreadyHandled -> Bool in
                if alreadyHandled { return false }
                alreadyHandled = true
                return true
            }
            guard shouldHandle else { return }
            Task { @MainActor [weak self, weak connection] in
                guard let self,
                      let connection,
                      self.keepaliveTokens[relayUrl] == token,
                      self.connectionGeneration == generation,
                      self.connections[relayUrl] === connection else { return }
                self.keepaliveTasks.removeValue(forKey: relayUrl)?.cancel()
                if let error {
                    SecureLogger.debug("💔 Relay keepalive ping failed for \(relayUrl): \(error.localizedDescription)", category: .nostr)
                    self.handleDisconnection(relayUrl: relayUrl, error: error, connection: connection)
                } else {
                    self.scheduleKeepalivePing(
                        for: relayUrl,
                        connection: connection,
                        generation: generation,
                        intervalSeconds: intervalSeconds,
                        pongTimeoutSeconds: pongTimeoutSeconds,
                        ignoreTestGuard: ignoreTestGuard
                    )
                }
            }
        }
    }

    /// Send queued subscriptions and replay durable ones for a relay that just
    /// (re)connected. Relays drop subscriptions with the socket, so every
    /// active subscription targeting this relay must be re-sent.
    func flushPendingSubscriptions(for relayUrl: String) {
        guard let connection = connections[relayUrl] else { return }
        var toSend = (pendingSubscriptions[relayUrl] ?? [:]).mapValues(\.messageString)
        for (id, state) in subscriptionRequestState where state.relayURLs.contains(relayUrl) && toSend[id] == nil {
            toSend[id] = state.messageString
        }
        for (id, messageString) in toSend {
            if self.subscriptions[relayUrl]?.contains(id) == true {
                // Already subscribed on this relay (e.g. a tracker promoted
                // after an earlier flush): its EOSE is coming, count it.
                markEOSESubscribed(id: id, relayUrl: relayUrl)
                continue
            }
            startPendingEOSETrackingIfNeeded(id: id)
            // Mark active and dequeue synchronously at send initiation so:
            // 1) overlapping flushes never double-send the same REQ, and
            // 2) an intervening `unsubscribe(id:)` always sends CLOSE and never
            //    leaks the subscription (blocking idle relay teardown).
            subscriptions[relayUrl, default: []].insert(id)
            pendingSubscriptions[relayUrl]?.removeValue(forKey: id)
            markEOSESubscribed(id: id, relayUrl: relayUrl)
            connection.send(.string(messageString)) { [weak self, weak connection] error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let error = error {
                        SecureLogger.error("❌ Failed to send pending subscription to \(relayUrl): \(error)", category: .nostr)
                        guard let connection, self.connections[relayUrl] === connection else { return }
                        // Revert active mark and re-queue if subscription is still wanted.
                        self.subscriptions[relayUrl]?.remove(id)
                        if self.subscriptionRequestState[id] != nil {
                            self.queuePendingSubscription(id: id, messageString: messageString, for: relayUrl)
                        }
                        if var tracker = self.eoseTrackers[id] {
                            tracker.markSendFailed(relayURL: relayUrl)
                            if tracker.isComplete {
                                self.eoseTrackers.removeValue(forKey: id)
                                tracker.callback()
                            } else {
                                self.eoseTrackers[id] = tracker
                            }
                        }
                    }
                }
            }
        }
    }
    
    nonisolated func receiveMessage(
        from task: NostrRelayConnectionProtocol,
        relayUrl: String,
        connectionID: ObjectIdentifier
    ) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            
            switch result {
            case .success(let message):
                // Hand the raw frame to this relay's serial inbound pipeline and
                // re-arm directly off-main when this socket is still active —
                // zero main-actor hop per WebSocket frame.
                if self.inboundRouter.yield(InboundFrame(message: message), to: relayUrl, from: connectionID) {
                    self.receiveMessage(from: task, relayUrl: relayUrl, connectionID: connectionID)
                }
                
            case .failure(let error):
                Task { @MainActor in
                    self.handleDisconnection(relayUrl: relayUrl, error: error, connection: task)
                }
            }
        }
    }
    
    // Parsed inbound message type (off-main)
    // Note: declared at file scope below to avoid MainActor isolation inside this class
    // and keep parsing off the main actor.

    /// Single main-actor hop, after off-main precheck, signature verification,
    /// and authoritative dedup recording: handler dispatch only.
    func deliverVerifiedInboundEvent(subscriptionID subId: String, event: NostrEvent, from relayUrl: String) {
        if event.kind != 1059 {
            // Per-event logging floods dev builds in busy geohashes; sample it.
            inboundEventLogCount += 1
            if inboundEventLogCount == 1 || inboundEventLogCount.isMultiple(of: TransportConfig.nostrInboundEventLogInterval) {
                SecureLogger.debug("📥 Event #\(inboundEventLogCount) kind=\(event.kind) id=\(event.id.prefix(16))… relay=\(relayUrl)", category: .nostr)
            }
        }
        if let handler = self.messageHandlers[subId] {
            handler(event)
        } else {
            SecureLogger.warning("⚠️ No handler for subscription \(subId)", category: .nostr)
        }
    }

    // Handle parsed non-EVENT messages on MainActor (state updates and handlers)
    func handleParsedMessage(_ parsed: ParsedInbound, from relayUrl: String) {
        switch parsed {
        case .event:
            // Events flow through the serial inbound pipeline (precheck →
            // off-main signature verification → deliverVerifiedInboundEvent)
            // and never reach this fallback.
            assertionFailure("inbound EVENT bypassed the verified pipeline")
        case .eose(let subId):
            if var tracker = eoseTrackers[subId] {
                tracker.recordEOSE(from: relayUrl)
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
            resolveConfirmedSend(eventID: eventId, relayURL: relayUrl, accepted: success)
            if success {
                _ = Self.removePendingGiftWrap(id: eventId)
                SecureLogger.debug("✅ Accepted id=\(eventId.prefix(16))… relay=\(relayUrl)", category: .nostr)
            } else {
                let isGiftWrap = Self.removePendingGiftWrap(id: eventId)
                if isGiftWrap {
                    SecureLogger.warning("📮 Rejected id=\(eventId.prefix(16))… relay=\(relayUrl) reason=\(reason)", category: .nostr)
                } else {
                    SecureLogger.error("📮 Rejected id=\(eventId.prefix(16))… relay=\(relayUrl) reason=\(reason)", category: .nostr)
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
        relayUrl: String,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        SecureLogger.debug("📤 Send kind=\(event.kind) id=\(event.id.prefix(16))… relay=\(relayUrl)", category: .nostr)

        connection.send(.string(encodedMessage)) { [weak self] error in
            Task { @MainActor [weak self] in
                if let error = error {
                    SecureLogger.error("❌ Failed to send event to \(relayUrl): \(error)", category: .nostr)
                    completion?(false)
                } else {
                    // Update relay stats
                    if let index = self?.relayIndexByURL[relayUrl] {
                        self?.relayStates[index].messagesSent += 1
                    }
                    completion?(true)
                }
            }
        }
    }
    
    func updateRelayStatus(_ url: String, isConnected: Bool, error: Error? = nil) {
        if let index = relayIndexByURL[url] {
            relayStates[index].isConnected = isConnected
            relayStates[index].lastError = error
            if isConnected {
                relayStates[index].reconnectAttempts = 0  // Reset on successful connection
                relayStates[index].nextReconnectTime = nil
            } else {
                relayStates[index].lastDisconnectedAt = dependencies.now()
            }
        }
        updateConnectionStatus()
        // If we just connected to this relay, flush any queued sends targeting it
        if isConnected {
            flushMessageQueue(for: url)
        }
    }
    
    func updateConnectionStatus() {
        let nextConnected = relayStates.contains { $0.isConnected }
        if nextConnected != isConnected {
            isConnected = nextConnected
        }
        // Relay URLs are normalized before entries are created, so direct
        // set membership is sound.
        let nextDMConnected = relayStates.contains { $0.isConnected && defaultRelaySet.contains($0.url) }
        if nextDMConnected != isDMRelayConnected {
            isDMRelayConnected = nextDMConnected
        }
    }
    
    /// A relay that drops before sending EOSE must not stall initial-load
    /// callbacks; treat it as done and let the remaining relays (or the
    /// fallback timeout) drive completion.
    func settleEOSETrackers(droppingRelay relayUrl: String) {
        for (id, var tracker) in eoseTrackers where tracker.tracks(relayURL: relayUrl) {
            tracker.dropRelay(relayUrl)
            if tracker.isComplete {
                eoseTrackers.removeValue(forKey: id)
                tracker.callback()
            } else {
                eoseTrackers[id] = tracker
            }
        }
    }

    /// Whether any of `relayUrls` currently holds a live connection. Lets
    /// subscribers distinguish "loaded, empty" from "never reached a relay"
    /// when an EOSE fallback fires.
    func isAnyRelayConnected(among relayUrls: [String]) -> Bool {
        for rawURL in relayUrls {
            let url = NostrRelayURL.normalized(rawURL) ?? rawURL
            if let index = relayIndexByURL[url], relayStates[index].isConnected {
                return true
            }
        }
        return false
    }

    /// Marks the REQ as delivered to `relayUrl`: EOSE completion now waits on
    /// this relay instead of the never-connected remainder.
    func markEOSESubscribed(id: String, relayUrl: String) {
        guard var tracker = eoseTrackers[id],
              tracker.markSubscribed(relayURL: relayUrl) else { return }
        eoseTrackers[id] = tracker
    }

    func handleDisconnection(
        relayUrl: String,
        error: Error,
        connection: NostrRelayConnectionProtocol? = nil
    ) {
        if let connection, connections[relayUrl] !== connection { return }
        connections.removeValue(forKey: relayUrl)
        idleTeardownTokens.removeValue(forKey: relayUrl)
        cancelConnectTimeoutTask(for: relayUrl)
        cancelKeepaliveTask(for: relayUrl)
        teardownRelayInboundPipeline(for: relayUrl)
        subscriptions.removeValue(forKey: relayUrl)
        let awaitingConfirmation = confirmedSends.compactMap { eventID, state in
            state.awaitingRelays.contains(relayUrl) ? eventID : nil
        }
        for eventID in awaitingConfirmation {
            resolveConfirmedSend(eventID: eventID, relayURL: relayUrl, accepted: false)
        }
        let hadErrorBefore = relayIndexByURL[relayUrl].map { relayStates[$0].lastError != nil } ?? false
        updateRelayStatus(relayUrl, isConnected: false, error: error)
        settleEOSETrackers(droppingRelay: relayUrl)
        // If networking is disallowed, do not schedule reconnection
        if !dependencies.activationAllowed() {
            return
        }
        
        // Check if this is a DNS or (direct-mode) handshake error; treat as permanent
        let ns = error as NSError
        if backoffPolicy.isPermanentDisconnectError(error, viaTor: shouldUseTor) {
            if let index = relayIndexByURL[relayUrl] {
                if !hadErrorBefore {
                    SecureLogger.warning("Nostr relay permanent failure for \(relayUrl) - not retrying (code=\(ns.code))", category: .nostr)
                }
                relayStates[index].lastError = error
                relayStates[index].reconnectAttempts = maxReconnectAttempts
                relayStates[index].nextReconnectTime = nil
            }
            pendingSubscriptions[relayUrl] = nil
            return
        }
        
        // Implement exponential backoff for non-DNS errors
        guard let index = relayIndexByURL[relayUrl] else { return }
        
        relayStates[index].reconnectAttempts += 1
        
        // Stop attempting after max attempts
        if relayStates[index].reconnectAttempts >= maxReconnectAttempts {
            SecureLogger.warning("Max reconnection attempts (\(maxReconnectAttempts)) reached for \(relayUrl)", category: .nostr)
            return
        }
        
        // Calculate backoff interval with ±jitterRatio random jitter so relays
        // that dropped together don't all reconnect at the same instant.
        let (baseBackoffInterval, backoffInterval) = backoffPolicy.backoffInterval(
            forAttempt: relayStates[index].reconnectAttempts,
            jitterUnit: dependencies.jitterUnit()
        )

        let nextReconnectTime = dependencies.now().addingTimeInterval(backoffInterval)
        relayStates[index].nextReconnectTime = nextReconnectTime

        // Reconnects are bounded by maxReconnectAttempts and exponentially
        // backed off, so this is low-frequency: plain debug, no sampling.
        SecureLogger.debug(
            "🔄 Reconnect \(relayUrl) in \(String(format: "%.1f", backoffInterval))s (base \(String(format: "%.1f", baseBackoffInterval))s, attempt \(relayStates[index].reconnectAttempts)/\(maxReconnectAttempts))",
            category: .nostr
        )

        // Schedule reconnection with exponential backoff
        let gen = connectionGeneration
        dependencies.scheduleAfter(backoffInterval) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                // Ignore stale scheduled reconnects from a previous generation
                guard gen == self.connectionGeneration else { return }
                // Check if we should still reconnect (relay might have been removed)
                if self.relayIndexByURL[relayUrl] != nil {
                    self.connectToRelay(relayUrl)
                }
            }
        }
    }
    
    // MARK: - Public Utility Methods
    
    /// Manually retry connection to a specific relay
    func retryConnection(to relayUrl: String) {
        let normalizedRelayUrl = NostrRelayURL.normalized(relayUrl) ?? relayUrl
        guard let index = relayIndexByURL[normalizedRelayUrl] else { return }
        
        // Reset reconnection attempts and mark disconnected until the new
        // socket completes its ping handshake so writes never race onto an
        // unverified socket and durable subscriptions replay cleanly.
        relayStates[index].isConnected = false
        relayStates[index].reconnectAttempts = 0
        relayStates[index].nextReconnectTime = nil
        relayStates[index].lastError = nil
        subscriptions.removeValue(forKey: normalizedRelayUrl)
        idleTeardownTokens.removeValue(forKey: normalizedRelayUrl)
        cancelConnectTimeoutTask(for: normalizedRelayUrl)
        cancelKeepaliveTask(for: normalizedRelayUrl)
        let awaitingConfirmation = confirmedSends.compactMap { eventID, state in
            state.awaitingRelays.contains(normalizedRelayUrl) ? eventID : nil
        }
        for eventID in awaitingConfirmation {
            resolveConfirmedSend(eventID: eventID, relayURL: normalizedRelayUrl, accepted: false)
        }
        
        // Disconnect if connected
        if let connection = connections[normalizedRelayUrl] {
            connection.cancel(with: .goingAway, reason: nil)
            connections.removeValue(forKey: normalizedRelayUrl)
            teardownRelayInboundPipeline(for: normalizedRelayUrl)
        }
        updateConnectionStatus()

        // Attempt immediate reconnection
        connectToRelay(normalizedRelayUrl)
    }
    
    /// Get detailed status for all relays
    func getRelayStatuses() -> [(url: String, isConnected: Bool, reconnectAttempts: Int, nextReconnectTime: Date?)] {
        return relayStates.map { relay in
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

    func debugPendingSubscriptionCount(for relayUrl: String) -> Int {
        pendingSubscriptions[relayUrl]?.count ?? 0
    }

    func debugPendingSubscriptionIDs(for relayUrl: String) -> Set<String> {
        guard let map = pendingSubscriptions[relayUrl] else { return [] }
        return Set(map.keys)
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

    func debugScheduleKeepalivePing(
        for relayUrl: String,
        intervalSeconds: TimeInterval,
        pongTimeoutSeconds: TimeInterval = keepalivePongTimeoutSeconds
    ) {
        let normalized = NostrRelayURL.normalized(relayUrl) ?? relayUrl
        guard let connection = connections[normalized] else { return }
        scheduleKeepalivePing(
            for: normalized,
            connection: connection,
            generation: connectionGeneration,
            intervalSeconds: intervalSeconds,
            pongTimeoutSeconds: pongTimeoutSeconds,
            ignoreTestGuard: true
        )
    }
    #endif
    
    /// Reset all relay connections
    func resetAllConnections() {
        disconnect()
        // New generation begins now
        connectionGeneration &+= 1
        
        // Reset all relay states
        for index in relayStates.indices {
            relayStates[index].reconnectAttempts = 0
            relayStates[index].nextReconnectTime = nil
            relayStates[index].lastError = nil
        }
        
        // Reconnect
        connect()
    }

    // MARK: - Failure classification
    func isPermanentlyFailed(_ url: String) -> Bool {
        guard let index = relayIndexByURL[url] else { return false }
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
