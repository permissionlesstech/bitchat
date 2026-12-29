//
// NostrRelayManager+Authentication.swift
// bitchat
//
// Per-socket NIP-42 relay authentication orchestration for `#p` inbox `REQ`
// subscriptions and active-state replay revalidation.
//
// This is free and unencumbered software released into the public domain.
//

import BitLogger
import Foundation

extension NostrRelayManager {
    func forgetSubscriptionFromAllAuthSessions(_ id: String) {
        for poolKey in Array(authentication.keys) {
            authentication[poolKey]?.forgetSubscription(id)
        }
    }

    private func activeAuthConnection(
        for poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier?
    ) -> NostrRelayConnectionProtocol? {
        guard let connection = connections[poolKey],
              let authState = authentication[poolKey],
              authState.connectionID == ObjectIdentifier(connection) else {
            return nil
        }
        if let connectionID, ObjectIdentifier(connection) != connectionID {
            return nil
        }
        return connection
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
        guard let connection = activeAuthConnection(for: poolKey, connectionID: connectionID),
              let authResult = authentication[poolKey]?.onOk(eventId: eventId, accepted: success) else {
            return false
        }
        if authResult.actions.rejected {
            SecureLogger.warning("Relay authentication rejected", category: .nostr)
            for id in authResult.actions.rejectedSubscriptionIds.sorted() {
                settleClosedSubscription(id: id, poolKey: poolKey)
            }
            return true
        }
        _ = applyAuthenticationActions(
            authResult,
            poolKey: poolKey,
            connection: connection
        )
        return true
    }

    func handleAuthenticationChallenge(
        _ challenge: String,
        poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier?
    ) {
        guard let connection = activeAuthConnection(for: poolKey, connectionID: connectionID),
              let scopedList = authentication[poolKey]?.onChallenge(challenge) else {
            return
        }
        for scoped in scopedList {
            _ = applyAuthenticationActions(scoped, poolKey: poolKey, connection: connection)
        }
    }

    /// Handles a relay `CLOSED` frame on the active connection. Schedules
    /// NIP-42 authentication/replay only for `#p` inbox subscriptions with a
    /// matching explicit signer; otherwise clears local subscription tracking
    /// and settles `eoseTrackers` immediately.
    func handleClosed(
        subscriptionId: String,
        message: String,
        poolKey: RelayPoolKey,
        connectionID: ObjectIdentifier?
    ) {
        guard let activeConnection = connections[poolKey],
              connectionID == nil || ObjectIdentifier(activeConnection) == connectionID else {
            return
        }
        let expectedConnectionID = ObjectIdentifier(activeConnection)
        guard NostrRelayAuthentication.isAuthRequired(message),
              authentication[poolKey]?.connectionID == expectedConnectionID,
              let requestState = subscriptionRequestState[subscriptionId],
              let initialGeneration = subscriptionGeneration[subscriptionId],
              requestState.isolationContext == poolKey.context,
              requestState.relayURLs.contains(poolKey.url),
              subscriptions[poolKey]?.contains(subscriptionId) == true ||
              pendingSubscriptions[poolKey]?[subscriptionId] != nil,
              let authProvider = subscriptionAuthentication[subscriptionId] else {
            settleClosedSubscription(id: subscriptionId, poolKey: poolKey)
            return
        }
        let identity = authProvider()
        // If signer resolution unsubscribed, replaced, disconnected, or wiped
        // this subscription, do not touch the replacement's state or EOSE.
        guard connections[poolKey] === activeConnection,
              authentication[poolKey]?.connectionID == expectedConnectionID,
              subscriptionGeneration[subscriptionId] == initialGeneration,
              subscriptionRequestState[subscriptionId] == requestState else {
            return
        }
        guard let identity else {
            settleClosedSubscription(id: subscriptionId, poolKey: poolKey)
            return
        }
        let scoped = authentication[poolKey]?.onSubscriptionRejected(subscriptionId, identity: identity)
        let replayed = applyAuthenticationActions(scoped, poolKey: poolKey, connection: activeConnection)
        guard connections[poolKey] === activeConnection,
              authentication[poolKey]?.connectionID == expectedConnectionID,
              subscriptionGeneration[subscriptionId] == initialGeneration,
              subscriptionRequestState[subscriptionId] == requestState else {
            return
        }
        if replayed.contains(subscriptionId) {
            return
        }
        if authentication[poolKey]?.isAwaitingAuth(forSubscription: subscriptionId, identity: identity) == true {
            return
        }
        authentication[poolKey]?.forgetSubscription(subscriptionId)
        settleClosedSubscription(id: subscriptionId, poolKey: poolKey)
    }

    /// Clears local subscription tracking and drops `poolKey` from the EOSE
    /// tracker when a relay closes a subscription without scheduling a retry.
    func settleClosedSubscription(id: String, poolKey: RelayPoolKey) {
        subscriptions[poolKey]?.remove(id)
        if let expectedContext = subscriptionRequestState[id]?.isolationContext,
           expectedContext == poolKey.context,
           var tracker = eoseTrackers[id] {
            tracker.dropRelay(poolKey.url)
            if tracker.isComplete {
                eoseTrackers.removeValue(forKey: id)
                tracker.callback()
            } else {
                eoseTrackers[id] = tracker
            }
        }
        scheduleIdleTeardownIfUnused(for: poolKey)
    }

    // MARK: - Action Execution & Replay Revalidation

    @discardableResult
    private func applyAuthenticationActions(
        _ scopedActions: NostrRelayAuthentication.ScopedActions?,
        poolKey: RelayPoolKey,
        connection: NostrRelayConnectionProtocol
    ) -> Set<String> {
        guard let scopedActions else { return [] }
        let actions = scopedActions.actions
        let identity = scopedActions.identity
        let expectedConnectionID = ObjectIdentifier(connection)
        guard dependencies.activationAllowed(),
              connections[poolKey] === connection,
              authentication[poolKey]?.connectionID == expectedConnectionID else {
            return []
        }

        if let challenge = actions.challenge {
            sendProofIfBlockedSubscriptionStillConsents(
                challenge: challenge,
                identity: identity,
                proofSubscriptionIds: actions.proofSubscriptionIds,
                poolKey: poolKey,
                connection: connection
            )
            return []
        }

        return replayAuthenticatedSubscriptions(
            actions.subscriptionIds,
            identity: identity,
            poolKey: poolKey,
            connection: connection
        )
    }

    private func sendProofIfBlockedSubscriptionStillConsents(
        challenge: String,
        identity: NostrIdentity,
        proofSubscriptionIds: Set<String>,
        poolKey: RelayPoolKey,
        connection: NostrRelayConnectionProtocol
    ) {
        let expectedConnectionID = ObjectIdentifier(connection)
        var lostConsent: [(id: String, generation: UInt64, request: SubscriptionRequestState)] = []
        for id in proofSubscriptionIds.sorted() {
            guard let initialRequest = subscriptionRequestState[id],
                  let initialGeneration = subscriptionGeneration[id],
                  initialRequest.isolationContext == poolKey.context,
                  initialRequest.relayURLs.contains(poolKey.url),
                  let authProvider = subscriptionAuthentication[id] else {
                continue
            }
            let resolved = authProvider()
            guard dependencies.activationAllowed(),
                  connections[poolKey] === connection,
                  authentication[poolKey]?.connectionID == expectedConnectionID,
                  subscriptionGeneration[id] == initialGeneration,
                  subscriptionRequestState[id] == initialRequest else {
                continue
            }
            guard resolved?.publicKeyHex == identity.publicKeyHex else {
                lostConsent.append((id: id, generation: initialGeneration, request: initialRequest))
                continue
            }
            sendProof(
                challenge: challenge,
                identity: identity,
                poolKey: poolKey,
                connection: connection
            )
            return
        }
        // No blocked subscription still consents: clear entries that are still
        // the same generation so they do not stall EOSE or trigger future
        // challenges, while leaving the challenge unattempted for later subs.
        for item in lostConsent {
            guard connections[poolKey] === connection,
                  authentication[poolKey]?.connectionID == expectedConnectionID,
                  subscriptionGeneration[item.id] == item.generation,
                  subscriptionRequestState[item.id] == item.request else {
                continue
            }
            authentication[poolKey]?.forgetSubscription(item.id)
            settleClosedSubscription(id: item.id, poolKey: poolKey)
        }
    }

    private func replayAuthenticatedSubscriptions(
        _ subscriptionIds: Set<String>,
        identity: NostrIdentity,
        poolKey: RelayPoolKey,
        connection: NostrRelayConnectionProtocol
    ) -> Set<String> {
        let expectedConnectionID = ObjectIdentifier(connection)
        var replayed = Set<String>()
        for id in subscriptionIds.sorted() {
            guard let initialRequest = subscriptionRequestState[id],
                  let initialGeneration = subscriptionGeneration[id],
                  initialRequest.isolationContext == poolKey.context,
                  initialRequest.relayURLs.contains(poolKey.url),
                  let authProvider = subscriptionAuthentication[id] else {
                continue
            }
            let resolved = authProvider()
            // Signer resolution can overlap unsubscribe, replacement, reset,
            // or disconnect. Keep the final active-subscription check and
            // socket enqueue atomic on the main actor after resolution.
            guard dependencies.activationAllowed(),
                  connections[poolKey] === connection,
                  authentication[poolKey]?.connectionID == expectedConnectionID,
                  subscriptionGeneration[id] == initialGeneration,
                  let currentRequest = subscriptionRequestState[id],
                  currentRequest == initialRequest,
                  currentRequest.isolationContext == poolKey.context,
                  currentRequest.relayURLs.contains(poolKey.url) else {
                continue
            }
            guard resolved?.publicKeyHex == identity.publicKeyHex else {
                settleClosedSubscription(id: id, poolKey: poolKey)
                continue
            }
            subscriptions[poolKey, default: []].insert(id)
            replayed.insert(id)
            connection.send(.string(currentRequest.messageString)) { error in
                if let error {
                    SecureLogger.error(
                        "❌ Failed to retry subscription \(id) on \(poolKey.pipelineKey) after authentication: \(error)",
                        category: .nostr
                    )
                }
            }
        }
        return replayed
    }

    private func sendProof(
        challenge: String,
        identity: NostrIdentity,
        poolKey: RelayPoolKey,
        connection: NostrRelayConnectionProtocol
    ) {
        let expectedConnectionID = ObjectIdentifier(connection)
        guard connections[poolKey] === connection,
              authentication[poolKey]?.connectionID == expectedConnectionID else {
            return
        }
        do {
            let event = try NostrProtocol.createRelayAuthentication(
                relayURL: poolKey.url,
                challenge: challenge,
                identity: identity
            )
            let request = NostrRequest.auth(event)
            let message = String(data: try encoder.encode(request), encoding: .utf8) ?? ""
            guard authentication[poolKey]?.recordProof(
                identity: identity,
                challenge: challenge,
                eventID: event.id
            ) == true else {
                return
            }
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
