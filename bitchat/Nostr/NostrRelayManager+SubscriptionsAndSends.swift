//
// NostrRelayManager+SubscriptionsAndSends.swift
// bitchat
//
// Outbound event sending (confirmed & fire-and-forget), message queueing,
// relay subscription management, EOSE tracking, and idle pool teardown.
//
// This is free and unencumbered software released into the public domain.
//

import BitLogger
import Foundation
import Tor

extension NostrRelayManager {
    /// Send an event to specified relays (or default relays if none specified).
    func sendEvent(
        _ event: NostrEvent,
        to relayUrls: [String]? = nil,
        isolationContext: TorURLSession.IsolationContext? = nil,
        queueIfDisconnected: Bool = true,
        requiresLocationAuthorization: Bool = false
    ) {
        guard dependencies.activationAllowed() else { return }
        if requiresLocationAuthorization,
           !(hasLocationPermission && dependencies.hasLocationPermission()) {
            return
        }
        let context = resolveIsolationContext(explicit: isolationContext, forEvent: event)
        if shouldUseTor && dependencies.torEnforced() && !dependencies.torIsReady() {
            let targetRelays = allowedRelayList(from: relayUrls ?? defaultRelays)
            guard !targetRelays.isEmpty else { return }
            let targetPools = Set(targetRelays.map { RelayPoolKey(url: $0, context: context) })
            if queueIfDisconnected {
                enqueuePendingSend(
                    event,
                    pendingPools: targetPools,
                    requiresLocationAuthorization: requiresLocationAuthorization
                )
            }
            ensureConnections(to: targetRelays, isolationContext: context)
            return
        }
        let requestedRelays = relayUrls ?? defaultRelays
        let targetRelays = allowedRelayList(from: requestedRelays)
        guard !targetRelays.isEmpty else { return }
        recoverGiftWrapSendPoolsIfBackedOff(in: context)
        ensureConnections(to: targetRelays, isolationContext: context)

        let now = dependencies.now()
        var stillPending = Set<RelayPoolKey>()
        var encodedMessage: String?
        for relayUrl in targetRelays {
            let poolKey = RelayPoolKey(url: relayUrl, context: context)
            if let connection = connectedConnection(for: poolKey) {
                let message: String
                if let existing = encodedMessage {
                    message = existing
                } else {
                    guard let encoded = encodeEventMessage(event) else { return }
                    encodedMessage = encoded
                    message = encoded
                }
                if queueIfDisconnected {
                    sendFireAndForgetToRelay(
                        event: event,
                        encodedMessage: message,
                        connection: connection,
                        poolKey: poolKey,
                        requiresLocationAuthorization: requiresLocationAuthorization,
                        enqueuedAt: now,
                        retryCount: 0
                    )
                } else {
                    sendEncodedToRelay(
                        event: event,
                        encodedMessage: message,
                        connection: connection,
                        poolKey: poolKey
                    )
                }
            } else {
                stillPending.insert(poolKey)
            }
        }
        if !stillPending.isEmpty && queueIfDisconnected {
            enqueuePendingSend(
                event,
                pendingPools: stillPending,
                encodedMessage: encodedMessage,
                requiresLocationAuthorization: requiresLocationAuthorization,
                enqueuedAt: now
            )
        }
    }

    /// Attempts an event on target relays in the isolated pool and reports
    /// whether at least one relay explicitly accepted it via NIP-01 `OK`.
    func sendEventImmediately(
        _ event: NostrEvent,
        to relayUrls: [String]? = nil,
        isolationContext: TorURLSession.IsolationContext? = nil,
        completion: @escaping (Bool) -> Void
    ) {
        guard dependencies.activationAllowed() else {
            completion(false)
            return
        }
        let context = resolveIsolationContext(explicit: isolationContext, forEvent: event)
        let requestedRelays = relayUrls ?? defaultRelays
        let targetRelays = allowedRelayList(from: requestedRelays)

        if shouldUseTor && dependencies.torEnforced() && !dependencies.torIsReady() {
            // Kick dormant/unstarted Tor and arm pending DM connections so a
            // user sending while queued always wakes the Tor/relay pipeline.
            // A wrap arms the inbox pools: its own pool opens when it is sent.
            if context.carriesAccountDMs, !targetRelays.isEmpty {
                dependencies.ensureTorRunning?()
                ensureConnections(to: targetRelays, isolationContext: .nostrDM)
            }
            completion(false)
            return
        }

        recoverGiftWrapSendPoolsIfBackedOff(in: context)
        let targetPools = targetRelays.map { RelayPoolKey(url: $0, context: context) }
        let connectedTargets = targetPools.compactMap { poolKey -> (RelayPoolKey, NostrRelayConnectionProtocol)? in
            guard let connection = connectedConnection(for: poolKey) else { return nil }
            return (poolKey, connection)
        }
        let eligiblePoolSet = Set(targetPools.filter { !isPermanentlyFailed($0) })

        // Secondary isolated pools (`.nostrCourier`, `.nostrGeo`, gift-wrap
        // pools) open lazily on demand even when `.nostrDM` is already
        // connected (`isDMRelayConnected`), or for the wraps of a place when
        // the inbox of that place is.
        // Allow those isolated sends to open their dedicated sockets within the
        // standard confirmed-send ACK deadline rather than failing solely because
        // the isolated socket hasn't completed its initial PING yet.
        if connectedTargets.isEmpty {
            guard context != .nostrDM, isInboxConnected(forSendsIn: context), !eligiblePoolSet.isEmpty else {
                // If an outbound DM finds zero connected AND zero in-flight DM
                // relays (e.g. all standing relays backed off or hit permanent
                // DNS/attempt limits during a transient outage), kick immediate
                // recovery (rate-limited) instead of silently staying dead.
                if context.carriesAccountDMs,
                   !targetRelays.isEmpty,
                   !connections.keys.contains(where: { $0.context == .nostrDM }) {
                    let now = dependencies.now()
                    let canKick = lastSendTriggeredRecovery[.nostrDM].map {
                        now.timeIntervalSince($0) >= Self.sendTriggeredRecoveryCooldownSeconds
                    } ?? true
                    if canKick {
                        lastSendTriggeredRecovery[.nostrDM] = now
                        if shouldUseTor {
                            dmTorFailedPoolsInCurrentWave.removeAll()
                            dependencies.rotateSessionForContext?(.nostrDM)
                        }
                        // DM pools only: a DM send must not reset geohash or
                        // courier backoff or time their reconnects to itself.
                        recoverFailedRelays(in: .nostrDM)
                        ensureConnections(to: targetRelays, isolationContext: .nostrDM)
                    }
                }
                completion(false)
                return
            }
        }

        guard let encodedMessage = encodeEventMessage(event) else {
            completion(false)
            return
        }

        let connectedPoolSet = Set(connectedTargets.map(\.0))
        let awaitingConnectPools = eligiblePoolSet.subtracting(connectedPoolSet)
        guard !connectedPoolSet.isEmpty || !awaitingConnectPools.isEmpty else {
            completion(false)
            return
        }

        let token = UUID()
        let eventID = event.id
        let replaced = confirmedSends.removeValue(forKey: eventID)
        replaced?.completion?(false)

        var pendingOKCountByPool: [RelayPoolKey: Int] = [:]
        var pendingWriteTokensByPool: [RelayPoolKey: Set<UUID>] = [:]
        for poolKey in connectedPoolSet {
            pendingOKCountByPool[poolKey] = (replaced?.pendingOKCountByPool[poolKey] ?? 0) + 1
            var writes = replaced?.pendingWriteTokensByPool[poolKey] ?? []
            writes.insert(token)
            pendingWriteTokensByPool[poolKey] = writes
        }

        confirmedSends[eventID] = ConfirmedSendState(
            token: token,
            event: event,
            startedAt: dependencies.now(),
            awaitingPools: connectedPoolSet,
            awaitingConnectPools: awaitingConnectPools,
            pendingOKCountByPool: pendingOKCountByPool,
            pendingWriteTokensByPool: pendingWriteTokensByPool,
            completion: completion
        )
        dependencies.scheduleAfter(TransportConfig.nostrConfirmedSendAckTimeoutSeconds) { [weak self] in
            Task { @MainActor [weak self] in
                self?.timeoutConfirmedSend(eventID: eventID, token: token)
            }
        }

        if !awaitingConnectPools.isEmpty {
            ensureConnections(to: awaitingConnectPools.map(\.url), isolationContext: context)
        }

        for (poolKey, connection) in connectedTargets {
            sendEncodedToRelay(
                event: event,
                encodedMessage: encodedMessage,
                connection: connection,
                poolKey: poolKey
            ) { [weak self] succeeded in
                self?.finishConfirmedWrite(eventID: eventID, poolKey: poolKey, token: token, succeeded: succeeded)
            }
        }
    }

    /// Writes the confirmed sends that waited for `poolKey`, oldest first and
    /// at most `limit` of them. Returns how many waited.
    @discardableResult
    func flushConfirmedSendsAwaitingConnect(for poolKey: RelayPoolKey, limit: Int = .max) -> Int {
        guard let connection = connectedConnection(for: poolKey) else { return 0 }
        let matchingIDs = confirmedSends
            .filter { $0.value.awaitingConnectPools.contains(poolKey) }
            .sorted { $0.value.startedAt < $1.value.startedAt }
            .map(\.key)
        for eventID in matchingIDs.prefix(limit) {
            guard var state = confirmedSends[eventID],
                  state.awaitingConnectPools.remove(poolKey) != nil else { continue }
            guard let encodedMessage = encodeEventMessage(state.event) else {
                if state.awaitingPools.isEmpty && state.awaitingConnectPools.isEmpty {
                    confirmedSends.removeValue(forKey: eventID)
                    state.completion?(false)
                } else {
                    confirmedSends[eventID] = state
                }
                continue
            }
            if state.completion == nil {
                // Already accepted by another relay; perform best-effort fan-out
                // to the newly connected relay without queueing in `messageQueue`
                // or re-invoking the caller's completion.
                if state.awaitingConnectPools.isEmpty {
                    confirmedSends.removeValue(forKey: eventID)
                } else {
                    confirmedSends[eventID] = state
                }
                sendEncodedToRelay(
                    event: state.event,
                    encodedMessage: encodedMessage,
                    connection: connection,
                    poolKey: poolKey
                )
                continue
            }
            state.awaitingPools.insert(poolKey)
            state.pendingOKCountByPool[poolKey, default: 0] += 1
            let token = state.token
            state.pendingWriteTokensByPool[poolKey, default: []].insert(token)
            confirmedSends[eventID] = state
            sendEncodedToRelay(
                event: state.event,
                encodedMessage: encodedMessage,
                connection: connection,
                poolKey: poolKey
            ) { [weak self] succeeded in
                self?.finishConfirmedWrite(eventID: eventID, poolKey: poolKey, token: token, succeeded: succeeded)
            }
        }
        return matchingIDs.count
    }

    private func finishConfirmedWrite(eventID: String, poolKey: RelayPoolKey, token: UUID, succeeded: Bool) {
        guard var state = confirmedSends[eventID],
              state.pendingWriteTokensByPool[poolKey]?.remove(token) != nil else { return }
        if state.pendingWriteTokensByPool[poolKey]?.isEmpty == true {
            state.pendingWriteTokensByPool.removeValue(forKey: poolKey)
        }
        confirmedSends[eventID] = state
        if !succeeded {
            // No relay OK will arrive for this write, even if its caller was
            // already superseded. Release exactly one outstanding ACK slot.
            resolveConfirmedSend(eventID: eventID, poolKey: poolKey, accepted: false)
        }
    }

    func resolveConfirmedSend(eventID: String, poolKey: RelayPoolKey, accepted: Bool) {
        guard var state = confirmedSends[eventID] else { return }
        let isAwaiting = state.awaitingPools.contains(poolKey)
        let isConnecting = state.awaitingConnectPools.contains(poolKey)
        guard isAwaiting || isConnecting else { return }

        if accepted {
            let completion = state.completion
            state.completion = nil
            state.pendingOKCountByPool.removeAll()
            state.pendingWriteTokensByPool.removeAll()
            state.awaitingPools.removeAll()
            state.awaitingConnectPools.remove(poolKey)
            if poolKey.context.isGiftWrapSend {
                confirmedSends.removeValue(forKey: eventID)
                sendAcceptedGiftWrap(state.event, to: state.awaitingConnectPools.union(state.failedConnectPools))
            } else if state.awaitingConnectPools.isEmpty {
                confirmedSends.removeValue(forKey: eventID)
            } else {
                confirmedSends[eventID] = state
            }
            completion?(true)
            return
        }

        // If the socket is still connected and an earlier replaced attempt left
        // an unanswered write on this same pool, consume one pending rejection
        // without failing the active attempt.
        if isAwaiting,
           connectedConnection(for: poolKey) != nil,
           let pendingCount = state.pendingOKCountByPool[poolKey],
           pendingCount > 1 {
            state.pendingOKCountByPool[poolKey] = pendingCount - 1
            confirmedSends[eventID] = state
            return
        }

        state.pendingOKCountByPool.removeValue(forKey: poolKey)
        state.pendingWriteTokensByPool.removeValue(forKey: poolKey)
        state.awaitingPools.remove(poolKey)
        if state.awaitingConnectPools.remove(poolKey) != nil {
            state.failedConnectPools.insert(poolKey)
        }
        if state.awaitingPools.isEmpty && state.awaitingConnectPools.isEmpty {
            confirmedSends.removeValue(forKey: eventID)
            state.completion?(false)
        } else {
            confirmedSends[eventID] = state
        }
    }

    func timeoutConfirmedSend(eventID: String, token: UUID) {
        guard let state = confirmedSends[eventID], state.token == token else { return }
        confirmedSends.removeValue(forKey: eventID)
        for poolKey in state.awaitingPools {
            probeKeepaliveNowIfIdle(for: poolKey)
        }
        state.completion?(false)
    }

    /// Cancels `.nostrGeo` confirmed gift wraps that have not yet been written to
    /// any connected socket (still waiting in `awaitingConnectPools`), strips
    /// unopened `.nostrGeo` fan-out pools from already-transmitted wraps so no
    /// additional sockets publish a retired geohash persona, prevents failed
    /// in-flight `.nostrGeo` fire-and-forget writes from requeuing, and drops
    /// queued unconfirmed `.nostrGeo` wraps from `messageQueue`.
    ///
    /// Only gift wraps are cancelled. On a `.nostrGeo` pool, every gift wrap is
    /// a geohash DM or ACK of this device: `NostrTransport` sends account-key
    /// wraps on `.nostrDM`, and the gateway and bridge carry only public kinds
    /// (`GatewayService.supportedCarriedKinds`). A peer event that they queued
    /// must stay queued. The carrier already marked it as published, so it
    /// rejects a new deposit of the same event.
    func cancelDeferredGeohashSends() {
        let giftWrapKind = NostrProtocol.EventKind.giftWrap.rawValue
        var cancelledCompletions: [(Bool) -> Void] = []
        for (eventID, var state) in Array(confirmedSends) where state.event.kind == giftWrapKind {
            let hasGeoAwaiting = state.awaitingPools.contains(where: { $0.context.isDynamicGeohash })
            let hasGeoConnecting = state.awaitingConnectPools.contains(where: { $0.context.isDynamicGeohash })
            guard hasGeoAwaiting || hasGeoConnecting else { continue }

            state.awaitingConnectPools = state.awaitingConnectPools.filter { !$0.context.isDynamicGeohash }
            if state.awaitingPools.isEmpty && state.awaitingConnectPools.isEmpty {
                confirmedSends.removeValue(forKey: eventID)
                // `nil` means that a relay already accepted the wrap and only
                // its fan-out was left, so there is nothing to report.
                if let completion = state.completion {
                    cancelledCompletions.append(completion)
                }
            } else {
                confirmedSends[eventID] = state
            }
        }
        if !inFlightFireAndForgetWrites.isEmpty {
            inFlightFireAndForgetWrites = inFlightFireAndForgetWrites.filter { key, entry in
                !(entry.event.kind == giftWrapKind && key.poolKey.context.isDynamicGeohash)
            }
        }
        if !messageQueue.isEmpty {
            var remaining: [PendingSend] = []
            remaining.reserveCapacity(messageQueue.count)
            for var item in messageQueue {
                guard item.event.kind == giftWrapKind else {
                    remaining.append(item)
                    continue
                }
                item.pendingPools = item.pendingPools.filter { !$0.context.isDynamicGeohash }
                item.retryCountByPool = item.retryCountByPool.filter { !$0.key.context.isDynamicGeohash }
                if !item.pendingPools.isEmpty {
                    remaining.append(item)
                }
            }
            messageQueue = remaining
        }
        for completion in cancelledCompletions {
            completion(false)
        }
    }

    func isPendingSendExpired(enqueuedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(enqueuedAt) >= TransportConfig.nostrPendingSendTTLSeconds
    }

    func removeExpiredPendingSends() {
        let now = dependencies.now()
        messageQueue.removeAll { isPendingSendExpired(enqueuedAt: $0.enqueuedAt, now: now) }
    }

    func sendFireAndForgetToRelay(
        event: NostrEvent,
        encodedMessage: String,
        connection: NostrRelayConnectionProtocol,
        poolKey: RelayPoolKey,
        requiresLocationAuthorization: Bool,
        enqueuedAt: Date,
        retryCount: Int
    ) {
        let writeKey = FireAndForgetWriteKey(eventID: event.id, poolKey: poolKey)
        let token = UUID()
        inFlightFireAndForgetWrites[writeKey] = InFlightFireAndForgetWrite(
            token: token,
            connectionID: ObjectIdentifier(connection),
            event: event,
            encodedMessage: encodedMessage,
            poolKey: poolKey,
            requiresLocationAuthorization: requiresLocationAuthorization,
            enqueuedAt: enqueuedAt,
            retryCount: retryCount
        )
        sendEncodedToRelay(
            event: event,
            encodedMessage: encodedMessage,
            connection: connection,
            poolKey: poolKey
        ) { [weak self] succeeded in
            self?.finishFireAndForgetWrite(key: writeKey, token: token, succeeded: succeeded)
        }
    }

    private func finishFireAndForgetWrite(
        key: FireAndForgetWriteKey,
        token: UUID,
        succeeded: Bool
    ) {
        guard let entry = inFlightFireAndForgetWrites[key],
              entry.token == token else { return }
        inFlightFireAndForgetWrites.removeValue(forKey: key)
        guard !succeeded else { return }
        requeueFailedFireAndForgetWrite(entry)
        probeKeepaliveNowIfIdle(for: key.poolKey)
    }

    func requeueInFlightFireAndForgetWrites(
        for poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier
    ) {
        let matchingKeys = inFlightFireAndForgetWrites.compactMap { key, entry -> FireAndForgetWriteKey? in
            guard key.poolKey == poolKey, entry.connectionID == connectionID else { return nil }
            return key
        }
        guard !matchingKeys.isEmpty else { return }
        let entries = matchingKeys
            .compactMap { inFlightFireAndForgetWrites.removeValue(forKey: $0) }
            .sorted { $0.enqueuedAt < $1.enqueuedAt }
        for entry in entries {
            requeueFailedFireAndForgetWrite(entry)
        }
    }

    private func requeueFailedFireAndForgetWrite(_ entry: InFlightFireAndForgetWrite) {
        guard dependencies.activationAllowed(),
              relayIndexByKey[entry.poolKey] != nil else { return }
        if entry.requiresLocationAuthorization,
           !(hasLocationPermission && dependencies.hasLocationPermission()) {
            return
        }
        let nextRetry = entry.retryCount + 1
        guard nextRetry <= TransportConfig.nostrPendingSendMaxRetries else {
            SecureLogger.warning(
                "📤 Dropping fire-and-forget event id=\(entry.event.id.prefix(16))… for \(entry.poolKey.pipelineKey) after \(entry.retryCount) retries",
                category: .nostr
            )
            return
        }
        let now = dependencies.now()
        guard !isPendingSendExpired(enqueuedAt: entry.enqueuedAt, now: now) else { return }
        if let existingIndex = messageQueue.firstIndex(where: { $0.event.id == entry.event.id }) {
            messageQueue[existingIndex].pendingPools.insert(entry.poolKey)
            let priorRetries = messageQueue[existingIndex].retryCountByPool[entry.poolKey] ?? 0
            messageQueue[existingIndex].retryCountByPool[entry.poolKey] = max(priorRetries, nextRetry)
            if messageQueue[existingIndex].encodedMessage == nil {
                messageQueue[existingIndex].encodedMessage = entry.encodedMessage
            }
            return
        }
        enqueuePendingSend(
            entry.event,
            pendingPools: [entry.poolKey],
            encodedMessage: entry.encodedMessage,
            requiresLocationAuthorization: entry.requiresLocationAuthorization,
            enqueuedAt: entry.enqueuedAt,
            retryCountByPool: [entry.poolKey: nextRetry]
        )
    }

    func resolveFireAndForgetOK(eventID: String, poolKey: RelayPoolKey, accepted: Bool) {
        let writeKey = FireAndForgetWriteKey(eventID: eventID, poolKey: poolKey)
        inFlightFireAndForgetWrites.removeValue(forKey: writeKey)
        guard accepted, !messageQueue.isEmpty else { return }
        for index in (0..<messageQueue.count).reversed() {
            guard messageQueue[index].event.id == eventID,
                  messageQueue[index].pendingPools.remove(poolKey) != nil else { continue }
            messageQueue[index].retryCountByPool.removeValue(forKey: poolKey)
            if messageQueue[index].pendingPools.isEmpty {
                messageQueue.remove(at: index)
            }
        }
    }

    func enqueuePendingSend(
        _ event: NostrEvent,
        pendingPools: Set<RelayPoolKey>,
        encodedMessage: String? = nil,
        requiresLocationAuthorization: Bool,
        enqueuedAt: Date? = nil,
        retryCountByPool: [RelayPoolKey: Int] = [:]
    ) {
        let now = dependencies.now()
        let timestamp = enqueuedAt ?? now
        guard !isPendingSendExpired(enqueuedAt: timestamp, now: now) else { return }
        removeExpiredPendingSends()
        messageQueue.append(
            PendingSend(
                event: event,
                pendingPools: pendingPools,
                encodedMessage: encodedMessage,
                requiresLocationAuthorization: requiresLocationAuthorization,
                enqueuedAt: timestamp,
                retryCountByPool: retryCountByPool
            )
        )
        let overflow = messageQueue.count - TransportConfig.nostrPendingSendQueueCap
        if overflow > 0 {
            messageQueue.removeFirst(overflow)
        }
        guard overflow > 0 else { return }
        pendingSendDropCount += overflow
        if pendingSendDropCount == 1 ||
            pendingSendDropCount.isMultiple(of: TransportConfig.nostrPendingSendDropLogInterval) {
            SecureLogger.warning(
                "📤 Relay send queue full — dropped \(pendingSendDropCount) oldest event(s)",
                category: .nostr
            )
        }
    }

    /// Writes what is queued for `targetPool`, or for every connected pool when
    /// nil. `limit` counts the events for `targetPool`, oldest first.
    func flushMessageQueue(for targetPool: RelayPoolKey? = nil, limit: Int = .max) {
        guard !messageQueue.isEmpty else { return }
        let now = dependencies.now()
        let locationAuthorized = hasLocationPermission && dependencies.hasLocationPermission()
        var remaining: [PendingSend] = []
        remaining.reserveCapacity(messageQueue.count)

        if let target = targetPool {
            guard let conn = connectedConnection(for: target) else { return }
            var written = 0
            for var item in messageQueue {
                if item.requiresLocationAuthorization && !locationAuthorized {
                    continue
                }
                if isPendingSendExpired(enqueuedAt: item.enqueuedAt, now: now) {
                    continue
                }
                if written < limit, item.pendingPools.contains(target) {
                    written += 1
                    let retryCount = item.retryCountByPool.removeValue(forKey: target) ?? 0
                    item.pendingPools.remove(target)
                    if item.encodedMessage == nil {
                        item.encodedMessage = encodeEventMessage(item.event)
                    }
                    if let message = item.encodedMessage {
                        sendFireAndForgetToRelay(
                            event: item.event,
                            encodedMessage: message,
                            connection: conn,
                            poolKey: target,
                            requiresLocationAuthorization: item.requiresLocationAuthorization,
                            enqueuedAt: item.enqueuedAt,
                            retryCount: retryCount
                        )
                    }
                }
                if !item.pendingPools.isEmpty {
                    remaining.append(item)
                }
            }
        } else {
            for var item in messageQueue {
                if item.requiresLocationAuthorization && !locationAuthorized {
                    continue
                }
                if isPendingSendExpired(enqueuedAt: item.enqueuedAt, now: now) {
                    continue
                }
                for poolKey in item.pendingPools {
                    guard let conn = connectedConnection(for: poolKey) else { continue }
                    if item.encodedMessage == nil {
                        item.encodedMessage = encodeEventMessage(item.event)
                    }
                    guard let message = item.encodedMessage else { break }
                    let retryCount = item.retryCountByPool.removeValue(forKey: poolKey) ?? 0
                    item.pendingPools.remove(poolKey)
                    sendFireAndForgetToRelay(
                        event: item.event,
                        encodedMessage: message,
                        connection: conn,
                        poolKey: poolKey,
                        requiresLocationAuthorization: item.requiresLocationAuthorization,
                        enqueuedAt: item.enqueuedAt,
                        retryCount: retryCount
                    )
                }
                if !item.pendingPools.isEmpty {
                    remaining.append(item)
                }
            }
        }
        messageQueue = remaining
    }

    func connectedConnection(for poolKey: RelayPoolKey) -> NostrRelayConnectionProtocol? {
        guard let connection = connections[poolKey],
              let index = relayIndexByKey[poolKey],
              relayStates[index].isConnected else {
            return nil
        }
        return connection
    }

    /// Subscribe to events matching a filter. If `relayUrls` provided, targets only those relays.
    /// `allowsEOSEGrace` fires `onEOSE` 2 s after the first EOSE instead of waiting for every
    /// relay: opt in only when EOSE just ends a spinner and the subscription stays open.
    func subscribe(
        filter: NostrFilter,
        id: String = UUID().uuidString,
        relayUrls: [String]? = nil,
        isolationContext: TorURLSession.IsolationContext? = nil,
        allowsEOSEGrace: Bool = false,
        handler: @escaping (NostrEvent) -> Void,
        onEOSE: (() -> Void)? = nil
    ) {
        guard dependencies.activationAllowed() else {
            onEOSE?()
            return
        }
        let now = dependencies.now()
        let req = NostrRequest.subscribe(id: id, filters: [filter])

        do {
            let message = try encoder.encode(req)
            guard let messageString = String(data: message, encoding: .utf8) else {
                SecureLogger.error("❌ Failed to encode subscription request", category: .nostr)
                onEOSE?()
                return
            }

            let resolvedContext = resolveIsolationContext(
                explicit: isolationContext,
                forFilter: filter,
                encodedRequestData: message
            )
            // A subscription names keys. The pools that publish gift wraps
            // must never carry one.
            guard !resolvedContext.isGiftWrapSend else {
                SecureLogger.error("❌ Refused subscription id=\(id): \(resolvedContext.rawValue) only publishes", category: .nostr)
                onEOSE?()
                return
            }
            let usesDefaultRelays = (relayUrls == nil)
            let baseUrls = relayUrls ?? defaultRelays
            let desiredUrls = allowedRelayList(from: baseUrls)
            let desiredSet = Set(desiredUrls)
            let activeUrls = desiredUrls.filter {
                !isPermanentlyFailed(RelayPoolKey(url: $0, context: resolvedContext))
            }
            let activeSet = Set(activeUrls)
            let allowedAuthors: Set<String>? = filter.authors.map { Set($0.map { $0.lowercased() }) }
            let allowedKinds: Set<Int>? = filter.kinds.map { Set($0) }
            let requestState = SubscriptionRequestState(
                messageString: messageString,
                relayURLs: desiredSet,
                usesDefaultRelays: usesDefaultRelays,
                isolationContext: resolvedContext,
                allowedAuthors: allowedAuthors,
                allowedKinds: allowedKinds
            )

            let isIdenticalRequest = subscriptionRequestState[id] == requestState
            let withinCoalesceWindow = subscribeCoalesce[id].map { now.timeIntervalSince($0) < subscribeCoalesceInterval } ?? false
            if isIdenticalRequest && (withinCoalesceWindow || subscriptionStateExists(id: id, requestState: requestState)) {
                messageHandlers[id] = handler
                if let onEOSE {
                    if var tracker = eoseTrackers[id] {
                        let existing = tracker.callback
                        tracker.callback = {
                            existing()
                            onEOSE()
                        }
                        eoseTrackers[id] = tracker
                    } else if var parked = pendingEOSECallbacks[id] {
                        let existing = parked.callback
                        parked.callback = {
                            existing()
                            onEOSE()
                        }
                        pendingEOSECallbacks[id] = parked
                    } else {
                        onEOSE()
                    }
                }
                return
            }
            subscribeCoalesce[id] = now
            messageHandlers[id] = handler

            // Release any displaced EOSE callbacks before overwriting/tearing down
            // this subscription ID so previous callers cannot hang indefinitely.
            var displacedEOSECallbacks: [() -> Void] = []
            if let oldParked = pendingEOSECallbacks.removeValue(forKey: id) {
                displacedEOSECallbacks.append(oldParked.callback)
            }
            if let oldTracker = eoseTrackers.removeValue(forKey: id) {
                displacedEOSECallbacks.append(oldTracker.callback)
            }

            let targetPoolSet = Set(activeUrls.map { RelayPoolKey(url: $0, context: resolvedContext) })
            if let previous = subscriptionRequestState[id] {
                let previousPoolSet = Set(previous.relayURLs.map { RelayPoolKey(url: $0, context: previous.isolationContext) })
                let removedPools = previousPoolSet.subtracting(targetPoolSet)
                if !removedPools.isEmpty,
                   let closeData = try? encoder.encode(NostrRequest.close(id: id)),
                   let closeString = String(data: closeData, encoding: .utf8) {
                    for oldPool in removedPools {
                        pendingSubscriptions[oldPool]?.removeValue(forKey: id)
                        if subscriptions[oldPool]?.remove(id) != nil,
                           let conn = connections[oldPool] {
                            conn.send(.string(closeString)) { _ in }
                            scheduleIdleTeardownIfUnused(for: oldPool)
                        }
                    }
                }
                if previous.messageString != messageString {
                    for retained in targetPoolSet {
                        subscriptions[retained]?.remove(id)
                    }
                }
            }
            if desiredSet.isEmpty {
                subscriptionRequestState.removeValue(forKey: id)
                inboundRouter.unregisterSubscriptionScope(subscriptionID: id)
                messageHandlers.removeValue(forKey: id)
                subscribeCoalesce.removeValue(forKey: id)
                displacedEOSECallbacks.forEach { $0() }
                onEOSE?()
                return
            }
            // Retain the full desired relay set (including currently failed pools)
            // so `resetForNetworkRecovery()` and `recoverFailedRelays()` restore
            // the subscription once connectivity returns.
            subscriptionRequestState[id] = requestState
            inboundRouter.registerSubscriptionScope(
                subscriptionID: id,
                contextKey: requestState.isolationContext.rawValue,
                relayURLs: requestState.relayURLs,
                allowedAuthors: requestState.allowedAuthors,
                allowedKinds: requestState.allowedKinds
            )

            for poolKey in targetPoolSet {
                appendRelayIfMissing(poolKey)
            }
            for url in activeUrls {
                queuePendingSubscription(
                    id: id,
                    messageString: messageString,
                    for: RelayPoolKey(url: url, context: resolvedContext)
                )
            }
            displacedEOSECallbacks.forEach { $0() }
            if let onEOSE = onEOSE {
                if activeUrls.isEmpty {
                    onEOSE()
                } else if shouldWaitForTorBeforeConnecting {
                    parkEOSECallbackUntilTorReady(id: id, allowsEOSEGrace: allowsEOSEGrace, callback: onEOSE)
                } else {
                    startEOSETracking(
                        id: id,
                        relayURLs: activeSet,
                        allowsEOSEGrace: allowsEOSEGrace,
                        keepsTargetsUntilFirstSend: false,
                        callback: onEOSE
                    )
                }
            }
            guard !activeUrls.isEmpty else {
                SecureLogger.debug("📋 Retained subscription id=\(id) context=\(resolvedContext.rawValue) for \(desiredSet.count) temporarily failed relay(s)", category: .nostr)
                return
            }
            SecureLogger.debug("📋 Queued subscription id=\(id) context=\(resolvedContext.rawValue) for \(activeUrls.count) relay(s)", category: .nostr)
            ensureConnections(to: activeUrls, isolationContext: resolvedContext)
            for url in activeUrls {
                let poolKey = RelayPoolKey(url: url, context: resolvedContext)
                if let index = relayIndexByKey[poolKey], relayStates[index].isConnected {
                    flushPendingSubscriptions(for: poolKey)
                }
            }
        } catch {
            SecureLogger.error("❌ Failed to encode subscription request: \(error)", category: .nostr)
            onEOSE?()
        }
    }

    func applyDefaultRelayPolicy(force: Bool = false) {
        let shouldAllow = hasMutualFavorites
            || hasLocationPermission
            || dependencies.isInLocationChannel()
            || hasNostrGroups
            || hasFollowedAuthors
        let wasAllowed = allowDefaultRelays
        if !force && shouldAllow == wasAllowed { return }
        allowDefaultRelays = shouldAllow
        if shouldAllow {
            for url in defaultRelays {
                appendRelayIfMissing(RelayPoolKey(url: url, context: .nostrDM))
            }
            attachAddedDefaultRelaysToSubscriptions(defaultRelaySet)
            if dependencies.activationAllowed() {
                ensureConnections(to: defaultRelays, isolationContext: .nostrDM)
            }
        } else {
            dropRelays(defaultRelaySet, pruneSubscriptionIntent: false)
        }
        if shouldAllow != wasAllowed {
            defaultRelayPolicySubject.send(shouldAllow)
        }
    }

    /// Closes and forgets a set of relay URLs across all isolation pools.
    func dropRelays(_ urls: Set<String>, pruneSubscriptionIntent: Bool = true) {
        guard !urls.isEmpty else { return }
        let matchingPools = Set(relayIndexByKey.keys.filter { urls.contains($0.url) })
            .union(connections.keys.filter { urls.contains($0.url) })
            .union(pendingTorConnectionKeys.filter { urls.contains($0.url) })
            .union(messageQueue.flatMap(\.pendingPools).filter { urls.contains($0.url) })
        if !matchingPools.isEmpty {
            dropRelayPools(matchingPools, pruneSubscriptionIntent: pruneSubscriptionIntent)
        } else if pruneSubscriptionIntent {
            let unblocked = pruneSubscriptionIntentRelays { _ in urls }
            for callback in unblocked {
                callback()
            }
        }
    }

    /// Closes and forgets specific `(relayURL, isolationContext)` pool entries.
    func dropRelayPools(_ poolKeys: Set<RelayPoolKey>, pruneSubscriptionIntent: Bool = true) {
        guard !poolKeys.isEmpty else { return }
        for poolKey in poolKeys {
            idleTeardownTokens.removeValue(forKey: poolKey)
            cancelConnectTimeoutTask(for: poolKey)
            cancelKeepaliveTask(for: poolKey)
            if let connection = removeConnection(for: poolKey) {
                connection.cancel(with: .goingAway, reason: nil)
            }
            teardownRelayInboundPipeline(for: poolKey)
            subscriptions.removeValue(forKey: poolKey)
            pendingSubscriptions.removeValue(forKey: poolKey)
            let awaitingConfirmation = confirmedSends.compactMap { eventID, state in
                (state.awaitingPools.contains(poolKey) || state.awaitingConnectPools.contains(poolKey)) ? eventID : nil
            }
            for eventID in awaitingConfirmation {
                resolveConfirmedSend(eventID: eventID, poolKey: poolKey, accepted: false)
            }
            settleEOSETrackers(droppingPoolKey: poolKey)
            invalidSignatureStrikes.removeValue(forKey: poolKey)
        }
        let droppedInFlightKeys = inFlightFireAndForgetWrites.keys.filter { poolKeys.contains($0.poolKey) }
        for key in droppedInFlightKeys {
            inFlightFireAndForgetWrites.removeValue(forKey: key)
        }
        let unblockedParkedEOSE: [() -> Void]
        if pruneSubscriptionIntent {
            let urlsByContext = Dictionary(grouping: poolKeys, by: \.context)
                .mapValues { Set($0.map(\.url)) }
            unblockedParkedEOSE = pruneSubscriptionIntentRelays { urlsByContext[$0] ?? [] }
        } else {
            unblockedParkedEOSE = []
        }
        for index in (0..<messageQueue.count).reversed() {
            var item = messageQueue[index]
            item.pendingPools.subtract(poolKeys)
            for poolKey in poolKeys {
                item.retryCountByPool.removeValue(forKey: poolKey)
            }
            if item.pendingPools.isEmpty {
                messageQueue.remove(at: index)
            } else {
                messageQueue[index] = item
            }
        }
        pendingTorConnectionKeys.subtract(poolKeys)
        removeRelayPools(in: poolKeys)
        syncActiveGeohashContexts()
        updateConnectionStatus()
        for callback in unblockedParkedEOSE {
            callback()
        }
    }

    private func pruneSubscriptionIntentRelays(
        matchingURLsForContext: (TorURLSession.IsolationContext) -> Set<String>
    ) -> [() -> Void] {
        var unblockedCallbacks: [() -> Void] = []
        for id in subscriptionRequestState.keys.sorted() {
            guard var state = subscriptionRequestState[id] else { continue }
            let matchingURLs = matchingURLsForContext(state.isolationContext)
            guard !matchingURLs.isEmpty else { continue }
            let before = state.relayURLs.count
            state.relayURLs.subtract(matchingURLs)
            guard state.relayURLs.count != before else { continue }
            subscriptionRequestState[id] = state
            inboundRouter.registerSubscriptionScope(
                subscriptionID: id,
                contextKey: state.isolationContext.rawValue,
                relayURLs: state.relayURLs,
                allowedAuthors: state.allowedAuthors,
                allowedKinds: state.allowedKinds
            )
            if state.relayURLs.isEmpty,
               let parked = pendingEOSECallbacks.removeValue(forKey: id) {
                unblockedCallbacks.append(parked.callback)
            }
        }
        return unblockedCallbacks
    }

    /// Attaches newly added custom relays to existing default-relay durable
    /// subscriptions in each subscription's own isolation pool.
    func attachAddedDefaultRelaysToSubscriptions(_ added: Set<String>) {
        guard !added.isEmpty else { return }
        for (id, var state) in subscriptionRequestState where state.usesDefaultRelays {
            state.relayURLs.formUnion(added)
            subscriptionRequestState[id] = state
            inboundRouter.registerSubscriptionScope(
                subscriptionID: id,
                contextKey: state.isolationContext.rawValue,
                relayURLs: state.relayURLs,
                allowedAuthors: state.allowedAuthors,
                allowedKinds: state.allowedKinds
            )
            for url in added {
                let poolKey = RelayPoolKey(url: url, context: state.isolationContext)
                appendRelayIfMissing(poolKey)
                queuePendingSubscription(id: id, messageString: state.messageString, for: poolKey)
            }
            if dependencies.activationAllowed() && allowDefaultRelays {
                ensureConnections(to: Array(added), isolationContext: state.isolationContext)
            }
        }
    }

    func allowedRelayList(from urls: [String]) -> [String] {
        var seen = Set<String>()
        seen.reserveCapacity(urls.count)
        var result: [String] = []
        result.reserveCapacity(urls.count)
        for rawURL in urls {
            let url: String
            if defaultRelaySet.contains(rawURL) || knownNormalizedURLs.contains(rawURL) {
                url = rawURL
            } else if let normalized = NostrRelayURL.normalized(rawURL) {
                url = normalized
            } else {
                continue
            }
            if !allowDefaultRelays && defaultRelaySet.contains(url) { continue }
            if NostrRelayURL.isOnionURL(url) && !shouldUseTor { continue }
            if seen.insert(url).inserted {
                result.append(url)
            }
        }
        return result
    }

    /// Unsubscribe from a subscription
    func unsubscribe(id: String) {
        messageHandlers.removeValue(forKey: id)
        inboundRouter.removeRecentInboundEvents(forSubscriptionID: id)
        subscribeCoalesce.removeValue(forKey: id)
        subscriptionRequestState.removeValue(forKey: id)
        var unblockedCallbacks: [() -> Void] = []
        if let parked = pendingEOSECallbacks.removeValue(forKey: id) {
            unblockedCallbacks.append(parked.callback)
        }
        if let tracker = eoseTrackers.removeValue(forKey: id) {
            unblockedCallbacks.append(tracker.callback)
        }
        defer {
            for callback in unblockedCallbacks {
                callback()
            }
        }
        var affectedPools = Set<RelayPoolKey>()
        for poolKey in Array(pendingSubscriptions.keys) {
            if pendingSubscriptions[poolKey]?.removeValue(forKey: id) != nil {
                affectedPools.insert(poolKey)
            }
        }

        let req = NostrRequest.close(id: id)
        let message = try? encoder.encode(req)

        guard let messageData = message,
              let messageString = String(data: messageData, encoding: .utf8) else { return }

        for (poolKey, connection) in connections {
            if subscriptions[poolKey]?.contains(id) == true {
                subscriptions[poolKey]?.remove(id)
                affectedPools.insert(poolKey)
                connection.send(.string(messageString)) { _ in }
            }
        }

        for poolKey in affectedPools {
            scheduleIdleTeardownIfUnused(for: poolKey)
        }
    }

    func hasPendingMessages(for poolKey: RelayPoolKey) -> Bool {
        messageQueue.contains { $0.pendingPools.contains(poolKey) }
    }

    func isRelayPoolIdle(_ poolKey: RelayPoolKey) -> Bool {
        let hasActiveSubs = !(subscriptions[poolKey]?.isEmpty ?? true)
        let hasPendingSubs = !(pendingSubscriptions[poolKey]?.isEmpty ?? true)
        let hasConfirmedSends = confirmedSends.values.contains {
            $0.awaitingPools.contains(poolKey)
                || $0.awaitingConnectPools.contains(poolKey)
                || $0.failedConnectPools.contains(poolKey)
        }
        let hasInFlightWrites = inFlightFireAndForgetWrites.keys.contains { $0.poolKey == poolKey }
        return !hasActiveSubs && !hasPendingSubs && !hasConfirmedSends && !hasInFlightWrites && !hasPendingMessages(for: poolKey)
    }

    func scheduleIdleTeardownIfUnused(for poolKey: RelayPoolKey) {
        guard !isStandingDefaultPool(poolKey),
              connections[poolKey] != nil,
              isRelayPoolIdle(poolKey) else {
            return
        }
        let token = UUID()
        idleTeardownTokens[poolKey] = token
        let generation = connectionGeneration
        dependencies.scheduleAfter(TransportConfig.nostrIdleRelayTeardownSeconds) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.connectionGeneration == generation,
                      self.idleTeardownTokens[poolKey] == token else {
                    return
                }
                self.idleTeardownTokens.removeValue(forKey: poolKey)
                guard !self.isStandingDefaultPool(poolKey),
                      self.connections[poolKey] != nil,
                      self.isRelayPoolIdle(poolKey) else {
                    return
                }
                SecureLogger.debug("🧹 Closing idle Nostr relay pool: \(poolKey.pipelineKey)", category: .nostr)
                self.dropRelayPools([poolKey])
                if poolKey.context.isDynamicGeohash,
                   !self.relayStates.contains(where: { $0.isolationContext == poolKey.context }) {
                    self.dependencies.evictSessionForContext?(poolKey.context)
                }
            }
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

}
