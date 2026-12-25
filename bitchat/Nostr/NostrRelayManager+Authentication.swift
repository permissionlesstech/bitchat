//
// NostrRelayManager+Authentication.swift
// bitchat
//
// Per-socket NIP-42 relay authentication orchestration, authenticated replay
// revalidation, and bounded pending-OK tracking for authenticated deliveries.
//
// This is free and unencumbered software released into the public domain.
//

import BitLogger
import Foundation

/// A relay's NIP-42 authentication session bound to one WebSocket connection.
/// `NostrRelayManager.authentication` keys it by `RelayPoolKey`; the connection
/// identity check keeps a stale session (or its proofs) from a replaced socket.
/// Only the connection the session was created for may act on its actions —
/// replacement, release, quarantine, disconnect, and panic all discard it.
@MainActor
final class RelayAuthenticationState {
    let session = NostrRelayAuthenticationSession()
    let connection: NostrRelayConnectionProtocol

    init(connection: NostrRelayConnectionProtocol) {
        self.connection = connection
    }
}

/// An outbound delivery sent with an explicit NIP-42 signer that is still
/// awaiting a terminal NIP-01 `OK` from its target relay pool.
struct AwaitingAuthOKDelivery {
    let queueID: UInt64
    let event: NostrEvent
    let encodedMessage: String
    let poolKey: RelayPoolKey
    let authenticationIdentity: () -> NostrIdentity?
    let requiresLocationAuthorization: Bool
    let queueIfDisconnected: Bool
    let enqueuedAt: Date
}

extension NostrRelayManager {
    func nextPendingSendQueueID() -> UInt64 {
        pendingSendSequence &+= 1
        return pendingSendSequence
    }

    /// Resolves the identity an operation authenticates with. Only the
    /// originating operation can authorize identity disclosure: an absent
    /// signer disables NIP-42 authentication rather than loading or proving
    /// the persistent account key (Android #987: explicit-signer-only contract).
    func resolveAuthenticationIdentity(_ provider: (() -> NostrIdentity?)?) -> NostrIdentity? {
        provider?()
    }

    private func activeAuthBox(
        for poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier?
    ) -> RelayAuthenticationState? {
        guard let authBox = authentication[poolKey],
              connections[poolKey] === authBox.connection else {
            return nil
        }
        if let connectionID, ObjectIdentifier(authBox.connection) != connectionID {
            return nil
        }
        return authBox
    }

    func recordAwaitingAuthOK(
        queueID: UInt64,
        event: NostrEvent,
        encodedMessage: String,
        poolKey: RelayPoolKey,
        authenticationIdentity: @escaping () -> NostrIdentity?,
        requiresLocationAuthorization: Bool,
        queueIfDisconnected: Bool,
        enqueuedAt: Date
    ) {
        let now = dependencies.now()
        guard !isPendingSendExpired(enqueuedAt: enqueuedAt, now: now) else { return }
        awaitingAuthOKDeliveries.removeAll { delivery in
            let expired = isPendingSendExpired(enqueuedAt: delivery.enqueuedAt, now: now)
            if expired {
                authentication[delivery.poolKey]?.session.forgetEvent(String(delivery.queueID))
            }
            return expired || (delivery.queueID == queueID && delivery.poolKey == poolKey)
        }
        awaitingAuthOKDeliveries.append(
            AwaitingAuthOKDelivery(
                queueID: queueID,
                event: event,
                encodedMessage: encodedMessage,
                poolKey: poolKey,
                authenticationIdentity: authenticationIdentity,
                requiresLocationAuthorization: requiresLocationAuthorization,
                queueIfDisconnected: queueIfDisconnected,
                enqueuedAt: enqueuedAt
            )
        )
        let overflow = awaitingAuthOKDeliveries.count - TransportConfig.nostrPendingSendQueueCap
        if overflow > 0 {
            let evicted = awaitingAuthOKDeliveries.prefix(overflow)
            awaitingAuthOKDeliveries.removeFirst(overflow)
            for delivery in evicted {
                authentication[delivery.poolKey]?.session.forgetEvent(String(delivery.queueID))
            }
        }
    }

    func removeAwaitingAuthOK(queueID: UInt64, poolKey: RelayPoolKey) {
        awaitingAuthOKDeliveries.removeAll { $0.queueID == queueID && $0.poolKey == poolKey }
        authentication[poolKey]?.session.forgetEvent(String(queueID))
    }

    func acknowledgeAuthOK(eventID: String, poolKey: RelayPoolKey) {
        guard !awaitingAuthOKDeliveries.isEmpty else { return }
        var acknowledgedQueueIDs: [UInt64] = []
        awaitingAuthOKDeliveries.removeAll { delivery in
            guard delivery.event.id == eventID && delivery.poolKey == poolKey else { return false }
            acknowledgedQueueIDs.append(delivery.queueID)
            return true
        }
        for queueID in acknowledgedQueueIDs {
            authentication[poolKey]?.session.forgetEvent(String(queueID))
        }
    }

    func dropAwaitingAuthOKDeliveries(for poolKeys: Set<RelayPoolKey>) {
        guard !poolKeys.isEmpty, !awaitingAuthOKDeliveries.isEmpty else { return }
        var removed: [(queueID: UInt64, poolKey: RelayPoolKey)] = []
        awaitingAuthOKDeliveries.removeAll { delivery in
            guard poolKeys.contains(delivery.poolKey) else { return false }
            removed.append((delivery.queueID, delivery.poolKey))
            return true
        }
        for item in removed {
            authentication[item.poolKey]?.session.forgetEvent(String(item.queueID))
        }
    }

    func purgeLocationAuthorizedAwaitingAuthOKDeliveries() {
        guard !awaitingAuthOKDeliveries.isEmpty else { return }
        var removedQueueIDs: [UInt64] = []
        awaitingAuthOKDeliveries.removeAll { delivery in
            guard delivery.requiresLocationAuthorization else { return false }
            removedQueueIDs.append(delivery.queueID)
            return true
        }
        for queueID in removedQueueIDs {
            let key = String(queueID)
            for state in authentication.values {
                state.session.forgetEvent(key)
            }
        }
    }

    /// Moves unacknowledged authenticated deliveries that permit queueing back
    /// onto `messageQueue` when their socket disconnects, so they replay and
    /// re-authenticate against a fresh challenge after reconnect.
    func requeueAwaitingAuthOKDeliveries(for targetPool: RelayPoolKey?) {
        guard !awaitingAuthOKDeliveries.isEmpty else { return }
        var extracted: [AwaitingAuthOKDelivery] = []
        awaitingAuthOKDeliveries.removeAll { delivery in
            let matches = targetPool.map { delivery.poolKey == $0 } ?? true
            if matches {
                extracted.append(delivery)
            }
            return matches
        }
        guard !extracted.isEmpty else { return }
        let now = dependencies.now()
        let locationAuthorized = hasLocationPermission && dependencies.hasLocationPermission()
        for delivery in extracted {
            guard delivery.queueIfDisconnected,
                  relayIndexByKey[delivery.poolKey] != nil,
                  !isPendingSendExpired(enqueuedAt: delivery.enqueuedAt, now: now) else {
                continue
            }
            if delivery.requiresLocationAuthorization && !locationAuthorized {
                continue
            }
            if let existingIndex = messageQueue.firstIndex(where: { $0.queueID == delivery.queueID }) {
                messageQueue[existingIndex].pendingPools.insert(delivery.poolKey)
                if messageQueue[existingIndex].encodedMessage == nil {
                    messageQueue[existingIndex].encodedMessage = delivery.encodedMessage
                }
                if messageQueue[existingIndex].authenticationIdentity == nil {
                    messageQueue[existingIndex].authenticationIdentity = delivery.authenticationIdentity
                }
            } else {
                enqueuePendingSend(
                    delivery.event,
                    pendingPools: [delivery.poolKey],
                    encodedMessage: delivery.encodedMessage,
                    requiresLocationAuthorization: delivery.requiresLocationAuthorization,
                    enqueuedAt: delivery.enqueuedAt,
                    queueID: delivery.queueID,
                    authenticationIdentity: delivery.authenticationIdentity
                )
            }
        }
    }

    // MARK: - Inbound NIP-42 Frame Handling

    /// Returns `true` when `eventId` matched an in-flight NIP-42 proof on this
    /// socket (so the `OK` belongs to authentication, not to a publication).
    func handleAuthenticationProofOK(
        eventId: String,
        success: Bool,
        poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier?
    ) -> Bool {
        guard let authBox = activeAuthBox(for: poolKey, connectionID: connectionID),
              let authResult = authBox.session.onOk(eventId: eventId, accepted: success) else {
            return false
        }
        if authResult.actions.rejected {
            SecureLogger.warning("Relay authentication rejected", category: .nostr)
            failRejectedConfirmedSendsAfterAuthDenial(
                for: poolKey,
                identity: authResult.identity,
                authBox: authBox
            )
        }
        applyAuthenticationActions(authResult, poolKey: poolKey, authBox: authBox)
        return true
    }

    /// Returns `true` when a confirmed send (`sendEventImmediately`) with an
    /// explicit signer received `auth-required:` and is now awaiting/replaying
    /// authentication rather than failing immediately.
    func handleAuthRequiredConfirmedSend(
        eventId: String,
        success: Bool,
        reason: String,
        poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier?
    ) -> Bool {
        guard !success,
              NostrRelayAuthentication.isAuthRequired(reason),
              let authBox = activeAuthBox(for: poolKey, connectionID: connectionID),
              let initialState = confirmedSends[eventId],
              initialState.awaitingPools.contains(poolKey),
              initialState.completion != nil,
              let identity = resolveAuthenticationIdentity(initialState.authenticationIdentity) else {
            return false
        }
        guard let currentState = confirmedSends[eventId],
              currentState.queueID == initialState.queueID,
              currentState.awaitingPools.contains(poolKey),
              currentState.completion != nil,
              connections[poolKey] === authBox.connection,
              authentication[poolKey] === authBox else {
            return false
        }
        let queueKey = String(currentState.queueID)
        let scoped = authBox.session.onEventRejected(queueKey, identity: identity)
        let immediatelyRetried = scoped?.actions.eventIds.contains(queueKey) == true
        if immediatelyRetried {
            confirmedSends[eventId]?.authRetryingPools.insert(poolKey)
        }
        applyAuthenticationActions(scoped, poolKey: poolKey, authBox: authBox)
        let stillAwaitingAuth = authBox.session.isAwaitingAuth(forEvent: queueKey, identity: identity)
        if immediatelyRetried || stillAwaitingAuth {
            confirmedSends[eventId]?.authRetryingPools.insert(poolKey)
            return true
        }
        authBox.session.forgetEvent(queueKey)
        confirmedSends[eventId]?.authRetryingPools.remove(poolKey)
        return false
    }

    /// Returns `true` when one or more queued/fire-and-forget deliveries with
    /// explicit signers matched `(eventId, poolKey)` on `auth-required:` and
    /// stay pending for authenticated replay.
    func handleAuthRequiredQueuedDeliveries(
        eventId: String,
        success: Bool,
        reason: String,
        poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier?
    ) -> Bool {
        guard !success,
              NostrRelayAuthentication.isAuthRequired(reason),
              let authBox = activeAuthBox(for: poolKey, connectionID: connectionID) else {
            return false
        }
        let pending = awaitingAuthOKDeliveries.filter {
            $0.poolKey == poolKey && $0.event.id == eventId
        }
        guard !pending.isEmpty else { return false }

        let now = dependencies.now()
        let locationAuthorized = hasLocationPermission && dependencies.hasLocationPermission()
        var retainedPending = false
        for delivery in pending {
            if isPendingSendExpired(enqueuedAt: delivery.enqueuedAt, now: now)
                || (delivery.requiresLocationAuthorization && !locationAuthorized) {
                removeAwaitingAuthOK(queueID: delivery.queueID, poolKey: poolKey)
                continue
            }
            retainedPending = true
            guard let identity = resolveAuthenticationIdentity(delivery.authenticationIdentity) else {
                continue
            }
            guard connections[poolKey] === authBox.connection,
                  authentication[poolKey] === authBox,
                  awaitingAuthOKDeliveries.contains(where: {
                      $0.queueID == delivery.queueID && $0.poolKey == poolKey
                  }) else {
                continue
            }
            applyAuthenticationActions(
                authBox.session.onEventRejected(String(delivery.queueID), identity: identity),
                poolKey: poolKey,
                authBox: authBox
            )
        }
        return retainedPending
    }

    func handleAuthenticationChallenge(
        _ challenge: String,
        poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier?
    ) {
        guard let authBox = activeAuthBox(for: poolKey, connectionID: connectionID) else { return }
        for scoped in authBox.session.onChallenge(challenge) {
            applyAuthenticationActions(scoped, poolKey: poolKey, authBox: authBox)
        }
    }

    func handleAuthenticationClosed(
        subscriptionId: String,
        message: String,
        poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier?
    ) {
        guard NostrRelayAuthentication.isAuthRequired(message) else { return }
        guard let requestState = subscriptionRequestState[subscriptionId],
              let initialGeneration = subscriptionGeneration[subscriptionId],
              requestState.isolationContext == poolKey.context,
              requestState.relayURLs.contains(poolKey.url) else {
            return
        }
        guard subscriptions[poolKey]?.contains(subscriptionId) == true ||
              pendingSubscriptions[poolKey]?[subscriptionId] != nil else {
            return
        }
        guard let authBox = activeAuthBox(for: poolKey, connectionID: connectionID) else { return }
        guard let identity = resolveAuthenticationIdentity(subscriptionAuthentication[subscriptionId]) else {
            return
        }
        // Re-check after signer resolution in case it unsubscribed, replaced,
        // disconnected, or wiped this subscription.
        guard connections[poolKey] === authBox.connection,
              authentication[poolKey] === authBox,
              subscriptionGeneration[subscriptionId] == initialGeneration,
              subscriptionRequestState[subscriptionId] == requestState else {
            return
        }
        applyAuthenticationActions(
            authBox.session.onSubscriptionRejected(subscriptionId, identity: identity),
            poolKey: poolKey,
            authBox: authBox
        )
    }

    // MARK: - Action Execution & Replay Revalidation

    private func failRejectedConfirmedSendsAfterAuthDenial(
        for poolKey: RelayPoolKey,
        identity: NostrIdentity,
        authBox: RelayAuthenticationState
    ) {
        let candidateEventIDs = confirmedSends.compactMap { eventID, state in
            state.authRetryingPools.contains(poolKey) ? eventID : nil
        }.sorted()
        for eventID in candidateEventIDs {
            guard let state = confirmedSends[eventID],
                  state.authRetryingPools.contains(poolKey) else { continue }
            let resolvedPubkey = resolveAuthenticationIdentity(state.authenticationIdentity)?.publicKeyHex
            guard resolvedPubkey == nil || resolvedPubkey == identity.publicKeyHex else { continue }
            guard confirmedSends[eventID]?.queueID == state.queueID else { continue }
            confirmedSends[eventID]?.authRetryingPools.remove(poolKey)
            authBox.session.forgetEvent(String(state.queueID))
            resolveConfirmedSend(eventID: eventID, poolKey: poolKey, accepted: false)
        }
    }

    func applyAuthenticationActions(
        _ scopedActions: NostrRelayAuthenticationSession.Actions?,
        poolKey: RelayPoolKey,
        authBox: RelayAuthenticationState
    ) {
        guard let scopedActions else { return }
        let actions = scopedActions.actions
        let identity = scopedActions.identity
        guard dependencies.activationAllowed(),
              connections[poolKey] === authBox.connection,
              authentication[poolKey] === authBox else {
            return
        }

        if let challenge = actions.challenge {
            sendProofIfBlockedOperationStillConsents(
                challenge: challenge,
                identity: identity,
                proofSubscriptionIds: actions.proofSubscriptionIds,
                proofEventIds: actions.proofEventIds,
                poolKey: poolKey,
                authBox: authBox
            )
            return
        }

        replayAuthenticatedSubscriptions(
            actions.subscriptionIds,
            identity: identity,
            poolKey: poolKey,
            authBox: authBox
        )
        replayAuthenticatedQueuedDeliveries(
            actions.eventIds,
            identity: identity,
            poolKey: poolKey,
            authBox: authBox
        )
        replayAuthenticatedConfirmedSends(
            actions.eventIds,
            identity: identity,
            poolKey: poolKey,
            authBox: authBox
        )
    }

    private func sendProofIfBlockedOperationStillConsents(
        challenge: String,
        identity: NostrIdentity,
        proofSubscriptionIds: Set<String>,
        proofEventIds: Set<String>,
        poolKey: RelayPoolKey,
        authBox: RelayAuthenticationState
    ) {
        // Bind the proof itself to an originating operation's consent: no
        // proof is sent unless a blocked operation still exists, still routes
        // to this exact pool, passes privacy/expiry checks, and still resolves
        // to this identity.
        for id in proofSubscriptionIds.sorted() {
            guard let initialRequest = subscriptionRequestState[id],
                  let initialGeneration = subscriptionGeneration[id],
                  initialRequest.isolationContext == poolKey.context,
                  initialRequest.relayURLs.contains(poolKey.url),
                  let authProvider = subscriptionAuthentication[id] else {
                continue
            }
            guard resolveAuthenticationIdentity(authProvider)?.publicKeyHex == identity.publicKeyHex else {
                continue
            }
            guard dependencies.activationAllowed(),
                  connections[poolKey] === authBox.connection,
                  authentication[poolKey] === authBox,
                  subscriptionGeneration[id] == initialGeneration,
                  subscriptionRequestState[id] == initialRequest else {
                continue
            }
            sendProof(challenge: challenge, identity: identity, poolKey: poolKey, authBox: authBox)
            return
        }

        let now = dependencies.now()
        let locationAuthorized = hasLocationPermission && dependencies.hasLocationPermission()
        let matchingDeliveries = awaitingAuthOKDeliveries.filter {
            $0.poolKey == poolKey && proofEventIds.contains(String($0.queueID))
        }
        for delivery in matchingDeliveries {
            guard !isPendingSendExpired(enqueuedAt: delivery.enqueuedAt, now: now),
                  !delivery.requiresLocationAuthorization || locationAuthorized else {
                continue
            }
            guard resolveAuthenticationIdentity(delivery.authenticationIdentity)?.publicKeyHex == identity.publicKeyHex else {
                continue
            }
            guard dependencies.activationAllowed(),
                  !delivery.requiresLocationAuthorization || (hasLocationPermission && dependencies.hasLocationPermission()),
                  connections[poolKey] === authBox.connection,
                  authentication[poolKey] === authBox,
                  awaitingAuthOKDeliveries.contains(where: {
                      $0.queueID == delivery.queueID && $0.poolKey == poolKey
                  }) else {
                continue
            }
            sendProof(challenge: challenge, identity: identity, poolKey: poolKey, authBox: authBox)
            return
        }

        let matchingConfirmedIDs = confirmedSends.compactMap { eventID, state -> String? in
            guard state.awaitingPools.contains(poolKey),
                  state.completion != nil,
                  proofEventIds.contains(String(state.queueID)) else {
                return nil
            }
            return eventID
        }.sorted()
        for eventID in matchingConfirmedIDs {
            guard let initialState = confirmedSends[eventID],
                  resolveAuthenticationIdentity(initialState.authenticationIdentity)?.publicKeyHex == identity.publicKeyHex else {
                continue
            }
            guard dependencies.activationAllowed(),
                  connections[poolKey] === authBox.connection,
                  authentication[poolKey] === authBox,
                  let currentState = confirmedSends[eventID],
                  currentState.queueID == initialState.queueID,
                  currentState.awaitingPools.contains(poolKey),
                  currentState.completion != nil else {
                continue
            }
            sendProof(challenge: challenge, identity: identity, poolKey: poolKey, authBox: authBox)
            return
        }
    }

    private func replayAuthenticatedSubscriptions(
        _ subscriptionIds: Set<String>,
        identity: NostrIdentity,
        poolKey: RelayPoolKey,
        authBox: RelayAuthenticationState
    ) {
        for id in subscriptionIds.sorted() {
            guard let initialRequest = subscriptionRequestState[id],
                  let initialGeneration = subscriptionGeneration[id],
                  initialRequest.isolationContext == poolKey.context,
                  initialRequest.relayURLs.contains(poolKey.url),
                  let authProvider = subscriptionAuthentication[id] else {
                continue
            }
            guard resolveAuthenticationIdentity(authProvider)?.publicKeyHex == identity.publicKeyHex else {
                continue
            }
            // Signer resolution can overlap unsubscribe, replacement, reset,
            // or disconnect. Keep the final active-subscription check and
            // socket enqueue atomic on the main actor after resolution.
            guard dependencies.activationAllowed(),
                  connections[poolKey] === authBox.connection,
                  authentication[poolKey] === authBox,
                  subscriptionGeneration[id] == initialGeneration,
                  let currentRequest = subscriptionRequestState[id],
                  currentRequest == initialRequest,
                  currentRequest.isolationContext == poolKey.context,
                  currentRequest.relayURLs.contains(poolKey.url) else {
                continue
            }
            subscriptions[poolKey, default: []].insert(id)
            authBox.connection.send(.string(currentRequest.messageString)) { error in
                if let error {
                    SecureLogger.error(
                        "❌ Failed to retry subscription \(id) on \(poolKey.pipelineKey) after authentication: \(error)",
                        category: .nostr
                    )
                }
            }
        }
    }

    private func replayAuthenticatedQueuedDeliveries(
        _ eventIds: Set<String>,
        identity: NostrIdentity,
        poolKey: RelayPoolKey,
        authBox: RelayAuthenticationState
    ) {
        guard !eventIds.isEmpty else { return }
        let snapshot = awaitingAuthOKDeliveries.filter {
            $0.poolKey == poolKey && eventIds.contains(String($0.queueID))
        }
        for delivery in snapshot {
            guard resolveAuthenticationIdentity(delivery.authenticationIdentity)?.publicKeyHex == identity.publicKeyHex else {
                continue
            }
            // Resolving a signer or replaying an earlier delivery can overlap
            // a panic reset, disconnect, or location-permission revocation.
            // Re-verify immediately before writing to the socket.
            guard dependencies.activationAllowed(),
                  !isPendingSendExpired(enqueuedAt: delivery.enqueuedAt, now: dependencies.now()),
                  !delivery.requiresLocationAuthorization || (hasLocationPermission && dependencies.hasLocationPermission()),
                  let connection = connections[poolKey],
                  connection === authBox.connection,
                  authentication[poolKey] === authBox,
                  awaitingAuthOKDeliveries.contains(where: {
                      $0.queueID == delivery.queueID && $0.poolKey == poolKey
                  }) else {
                continue
            }
            sendEncodedToRelay(
                event: delivery.event,
                encodedMessage: delivery.encodedMessage,
                connection: connection,
                poolKey: poolKey
            )
        }
    }

    private func replayAuthenticatedConfirmedSends(
        _ eventIds: Set<String>,
        identity: NostrIdentity,
        poolKey: RelayPoolKey,
        authBox: RelayAuthenticationState
    ) {
        guard !eventIds.isEmpty else { return }
        let matchingEventIDs = confirmedSends.compactMap { eventID, state -> String? in
            guard state.awaitingPools.contains(poolKey),
                  state.completion != nil,
                  eventIds.contains(String(state.queueID)) else {
                return nil
            }
            return eventID
        }.sorted()
        for eventID in matchingEventIDs {
            guard let initialState = confirmedSends[eventID],
                  resolveAuthenticationIdentity(initialState.authenticationIdentity)?.publicKeyHex == identity.publicKeyHex else {
                continue
            }
            guard dependencies.activationAllowed(),
                  let connection = connections[poolKey],
                  connection === authBox.connection,
                  authentication[poolKey] === authBox,
                  var currentState = confirmedSends[eventID],
                  currentState.queueID == initialState.queueID,
                  currentState.awaitingPools.contains(poolKey),
                  currentState.completion != nil,
                  let encodedMessage = encodeEventMessage(currentState.event) else {
                continue
            }
            let retryWriteToken = UUID()
            currentState.pendingWriteTokensByPool[poolKey, default: []].insert(retryWriteToken)
            confirmedSends[eventID] = currentState
            sendEncodedToRelay(
                event: currentState.event,
                encodedMessage: encodedMessage,
                connection: connection,
                poolKey: poolKey
            ) { [weak self] succeeded in
                self?.finishConfirmedWrite(
                    eventID: eventID,
                    poolKey: poolKey,
                    token: retryWriteToken,
                    succeeded: succeeded
                )
            }
        }
    }

    private func sendProof(
        challenge: String,
        identity: NostrIdentity,
        poolKey: RelayPoolKey,
        authBox: RelayAuthenticationState
    ) {
        guard let connection = connections[poolKey],
              connection === authBox.connection,
              authentication[poolKey] === authBox else {
            return
        }
        do {
            let event = try NostrProtocol.createRelayAuthentication(
                relayURL: poolKey.url,
                challenge: challenge,
                identity: identity
            )
            guard authBox.session.recordProof(identity: identity, challenge: challenge, eventID: event.id) else {
                return
            }
            let request = NostrRequest.auth(event)
            let message = String(data: try encoder.encode(request), encoding: .utf8) ?? ""
            connection.send(.string(message)) { error in
                if let error {
                    SecureLogger.warning("Failed to send relay authentication: \(error)", category: .nostr)
                }
            }
        } catch {
            SecureLogger.warning("Unable to sign relay authentication", category: .nostr)
        }
    }
}
