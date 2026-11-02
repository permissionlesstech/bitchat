//
// NostrRelayManager+InboundPipeline.swift
// bitchat
//
// Batched off-main inbound relay frame decoding, verified event dispatch,
// forged-signature strike tracking/quarantine, and failure classification.
//
// This is free and unencumbered software released into the public domain.
//

import BitLogger
import Foundation

extension NostrRelayManager {
    // MARK: - Inbound Pipeline

    nonisolated func ensureRelayInboundPipeline(for poolKey: RelayPoolKey, connectionID: ObjectIdentifier) {
        let pipelineKey = poolKey.pipelineKey
        let pipelineEpoch = inboundRouter.currentResetEpoch()
        let started = inboundRouter.startBatchedPipeline(
            for: pipelineKey,
            connectionID: connectionID,
            requireRegisteredConnection: true
        ) { [weak self] stream in
            Task.detached(priority: .userInitiated) {
                for await frameBatch in stream {
                    guard !Task.isCancelled else { break }
                    guard let self else { return }
                    var verifiedEvents: [(subId: String, event: NostrEvent, expectedResetEpoch: UInt64)] = []
                    var quarantined = false
                    for frame in frameBatch {
                        guard !Task.isCancelled else { break }
                        guard let parsed = ParsedInbound(frame.message) else { continue }
                        switch parsed {
                        case .event(let subId, let event):
                            let resetEpoch: UInt64
                            let subscriptionGeneration: UInt64
                            switch self.inboundRouter.precheckInboundEvent(
                                subscriptionID: subId,
                                eventID: event.id,
                                relayUrl: pipelineKey,
                                isolationContextKey: poolKey.context.rawValue,
                                expectedRelayURL: poolKey.url
                            ) {
                            case .proceed(let epoch, let generation):
                                resetEpoch = epoch
                                subscriptionGeneration = generation
                            case .duplicate(let total, let subTotal):
                                Self.logDuplicateInboundEventDropIfSampled(
                                    total: total,
                                    subscriptionID: subId,
                                    subscriptionTotal: subTotal
                                )
                                continue
                            case .rejectedScopeMismatch:
                                SecureLogger.warning(
                                    "⚠️ Dropped cross-pool or unsubscribed Nostr event id=\(event.id.prefix(16))… sub=\(subId) pool=\(poolKey.context.rawValue) relay=\(poolKey.url)",
                                    category: .nostr
                                )
                                continue
                            }
                            guard !Task.isCancelled,
                                  await self.inboundRouter.verifySignatureCoalesced(event) else {
                                if !Task.isCancelled {
                                    SecureLogger.warning(
                                        "⚠️ Dropped invalid Nostr event id=\(event.id.prefix(16))… sub=\(subId) relay=\(poolKey.url)",
                                        category: .nostr
                                    )
                                    if await self.recordInvalidSignatureStrike(
                                        for: poolKey,
                                        connectionID: connectionID,
                                        expectedResetEpoch: pipelineEpoch
                                    ) {
                                        quarantined = true
                                        break
                                    }
                                }
                                continue
                            }
                            switch self.inboundRouter.recordVerifiedInboundEvent(
                                subscriptionID: subId,
                                eventID: event.id,
                                expectedResetEpoch: resetEpoch,
                                expectedGeneration: subscriptionGeneration,
                                isolationContextKey: poolKey.context.rawValue,
                                expectedRelayURL: poolKey.url
                            ) {
                            case .recorded:
                                verifiedEvents.append((subId: subId, event: event, expectedResetEpoch: resetEpoch))
                            case .staleSubscription:
                                continue
                            case .duplicate(let total, let subTotal):
                                Self.logDuplicateInboundEventDropIfSampled(
                                    total: total,
                                    subscriptionID: subId,
                                    subscriptionTotal: subTotal
                                )
                                continue
                            }
                        case .eose, .ok, .auth, .closed:
                            // Flush preceding verified events before EOSE/OK/AUTH/CLOSED so
                            // subscription completion and authentication ordering stay exact.
                            if !verifiedEvents.isEmpty {
                                let batchToDeliver = verifiedEvents
                                verifiedEvents.removeAll(keepingCapacity: true)
                                await self.deliverVerifiedInboundEvents(batchToDeliver, from: poolKey)
                            }
                            guard !Task.isCancelled,
                                  self.inboundRouter.currentResetEpoch() == pipelineEpoch else { break }
                            await self.handleParsedMessage(
                                parsed,
                                from: poolKey,
                                expectedResetEpoch: pipelineEpoch,
                                connectionID: connectionID
                            )
                        }
                    }
                    if quarantined { break }
                    if !Task.isCancelled && !verifiedEvents.isEmpty {
                        await self.deliverVerifiedInboundEvents(verifiedEvents, from: poolKey)
                    }
                }
            }
        }
        if started {
            SecureLogger.debug("🧵 Started inbound verify pipeline for \(pipelineKey)", category: .nostr)
        }
    }

    nonisolated private static func logDuplicateInboundEventDropIfSampled(
        total: Int,
        subscriptionID: String,
        subscriptionTotal: Int
    ) {
        if total == 1 || total.isMultiple(of: TransportConfig.nostrDuplicateEventLogInterval) {
            SecureLogger.debug(
                "Dropped duplicate Nostr event deliveries total=\(total) sub=\(subscriptionID) sub_total=\(subscriptionTotal)",
                category: .nostr
            )
        }
    }

    func teardownRelayInboundPipeline(
        for poolKey: RelayPoolKey,
        dropBuffered: Bool = false,
        cancelTask: Bool = false
    ) {
        inboundRouter.finishPipeline(
            for: poolKey.pipelineKey,
            dropBuffered: dropBuffered,
            cancelTask: cancelTask
        )
    }

    func teardownAllRelayInboundPipelines(cancelTasks: Bool = false) {
        inboundRouter.finishAll(cancelTasks: cancelTasks)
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
                self.ensureRelayInboundPipeline(for: poolKey, connectionID: connectionID)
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
        expectedResetEpoch: UInt64,
        connectionID: ObjectIdentifier? = nil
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
            if handleAuthenticationProofOK(
                eventId: eventId,
                success: success,
                poolKey: poolKey,
                connectionID: connectionID
            ) {
                return
            }
            let confirmedRetryingAuth = handleAuthRequiredConfirmedSend(
                eventId: eventId,
                success: success,
                reason: reason,
                poolKey: poolKey,
                connectionID: connectionID
            )
            if !confirmedRetryingAuth {
                resolveConfirmedSend(eventID: eventId, poolKey: poolKey, accepted: success)
            }
            let queuedRetryingAuth = handleAuthRequiredQueuedDeliveries(
                eventId: eventId,
                success: success,
                reason: reason,
                poolKey: poolKey,
                connectionID: connectionID
            )
            if !queuedRetryingAuth {
                resolveFireAndForgetOK(eventID: eventId, poolKey: poolKey, accepted: success)
                acknowledgeAuthOK(eventID: eventId, poolKey: poolKey)
            }
            if confirmedRetryingAuth || queuedRetryingAuth {
                return
            }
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
        case .auth(let challenge):
            handleAuthenticationChallenge(challenge, poolKey: poolKey, connectionID: connectionID)
        case .closed(let subscriptionId, let message):
            handleAuthenticationClosed(
                subscriptionId: subscriptionId,
                message: message,
                poolKey: poolKey,
                connectionID: connectionID
            )
        }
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
        dropAwaitingAuthOKDeliveries(for: [poolKey])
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
