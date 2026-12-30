//
// NostrRelayAuthentication.swift
// bitchat
//
// Per-WebSocket NIP-42 authentication state for `#p` inbox `REQ` subscriptions.
//
// This is free and unencumbered software released into the public domain.
//

import Foundation

/// Per-WebSocket NIP-42 authentication state for `#p` inbox `REQ` subscriptions.
///
/// Nothing survives reconnect, pool release, quarantine, or panic wipe: each
/// socket gets a fresh instance bound to its exact `connectionID`. A relay
/// `AUTH` challenge alone never discloses identity; only a `CLOSED` frame with
/// `auth-required:` (or `ERROR: auth-required:`) on a `#p` inbox subscription
/// with an explicit matching signer triggers a kind-22242 proof. Authorization
/// and retries are tracked independently per public key on the socket.
@MainActor
struct NostrRelayAuthentication {
    struct Actions: Equatable, Sendable {
        var challenge: String?
        var subscriptionIds: Set<String> = []
        var authResponse = false
        var rejected = false
        var proofSubscriptionIds: Set<String> = []
        var rejectedSubscriptionIds: Set<String> = []

        static let none = Actions()
    }

    struct ScopedActions {
        let identity: NostrIdentity
        let actions: Actions
    }

    @MainActor
    private struct KeyState {
        let identity: NostrIdentity
        var challenge: String?
        var attempted = false
        var attempts = 0
        var proofId: String?
        var authenticated = false
        var blockedSubscriptions: Set<String> = []
        var retriedSubscriptions: Set<String> = []

        var hasPendingAuth: Bool {
            !blockedSubscriptions.isEmpty && (challenge == nil || proofId != nil)
        }

        mutating func onChallenge(_ value: String) -> Actions {
            guard NostrRelayAuthentication.isValidChallenge(value), value != challenge else {
                return .none
            }
            challenge = value
            attempted = false
            proofId = nil
            authenticated = false
            retriedSubscriptions.removeAll()
            return nextActions()
        }

        mutating func onSubscriptionRejected(_ id: String) -> Actions {
            if retriedSubscriptions.contains(id)
                || retriedSubscriptions.count >= NostrRelayAuthentication.maxPendingRequests {
                return .none
            }
            if blockedSubscriptions.count < NostrRelayAuthentication.maxPendingRequests {
                blockedSubscriptions.insert(id)
            }
            return nextActions()
        }

        mutating func recordProof(challenge: String, eventId: String) -> Bool {
            guard self.challenge == challenge,
                  !attempted,
                  attempts < NostrRelayAuthentication.maxAuthAttempts,
                  proofId == nil else {
                return false
            }
            attempted = true
            attempts += 1
            proofId = eventId
            return true
        }

        mutating func onOk(eventId: String, accepted: Bool) -> Actions {
            guard eventId == proofId else { return .none }
            proofId = nil
            authenticated = accepted
            if accepted {
                var actions = retries()
                actions.authResponse = true
                return actions
            }
            let rejectedSubscriptions = blockedSubscriptions
            blockedSubscriptions.removeAll()
            return Actions(
                authResponse: true,
                rejected: true,
                rejectedSubscriptionIds: rejectedSubscriptions
            )
        }

        mutating func forgetSubscription(_ id: String) {
            blockedSubscriptions.remove(id)
            retriedSubscriptions.remove(id)
        }

        func isAwaitingAuth(forSubscription id: String) -> Bool {
            guard blockedSubscriptions.contains(id) else { return false }
            return challenge == nil || proofId != nil
        }

        private mutating func nextActions() -> Actions {
            if authenticated {
                return retries()
            }
            guard let currentChallenge = challenge else { return .none }
            if attempted
                || attempts >= NostrRelayAuthentication.maxAuthAttempts
                || blockedSubscriptions.isEmpty {
                return .none
            }
            return Actions(
                challenge: currentChallenge,
                proofSubscriptionIds: blockedSubscriptions
            )
        }

        private mutating func retries() -> Actions {
            let subscriptions = blockedSubscriptions.subtracting(retriedSubscriptions)
            retriedSubscriptions.formUnion(subscriptions)
            blockedSubscriptions.removeAll()
            return Actions(subscriptionIds: subscriptions)
        }
    }

    let connectionID: ObjectIdentifier?
    private var challenge: String?
    private var statesByPubkey: [String: KeyState] = [:]

    init(connectionID: ObjectIdentifier? = nil) {
        self.connectionID = connectionID
    }

    var hasPendingAuth: Bool {
        statesByPubkey.values.contains { $0.hasPendingAuth }
    }

    @discardableResult
    mutating func onChallenge(_ value: String) -> [ScopedActions] {
        guard Self.isValidChallenge(value), value != challenge else {
            return []
        }
        challenge = value
        var results: [ScopedActions] = []
        results.reserveCapacity(statesByPubkey.count)
        for key in statesByPubkey.keys.sorted() {
            guard var state = statesByPubkey[key] else { continue }
            let actions = state.onChallenge(value)
            statesByPubkey[key] = state
            results.append(ScopedActions(identity: state.identity, actions: actions))
        }
        return results
    }

    @discardableResult
    mutating func onSubscriptionRejected(_ id: String, identity: NostrIdentity) -> ScopedActions? {
        let key = identity.publicKeyHex
        var state: KeyState
        if let existing = statesByPubkey[key] {
            state = existing
        } else {
            guard statesByPubkey.count < Self.maxAuthenticatedIdentities else {
                return nil
            }
            state = KeyState(identity: identity)
            if let challenge {
                _ = state.onChallenge(challenge)
            }
        }
        let actions = state.onSubscriptionRejected(id)
        statesByPubkey[key] = state
        return ScopedActions(identity: identity, actions: actions)
    }

    mutating func recordProof(identity: NostrIdentity, challenge: String, eventID: String) -> Bool {
        let key = identity.publicKeyHex
        guard var state = statesByPubkey[key] else { return false }
        let recorded = state.recordProof(challenge: challenge, eventId: eventID)
        statesByPubkey[key] = state
        return recorded
    }

    @discardableResult
    mutating func onOk(eventId: String, accepted: Bool) -> ScopedActions? {
        for key in statesByPubkey.keys.sorted() {
            guard var state = statesByPubkey[key] else { continue }
            let result = state.onOk(eventId: eventId, accepted: accepted)
            if result.authResponse {
                statesByPubkey[key] = state
                return ScopedActions(identity: state.identity, actions: result)
            }
        }
        return nil
    }

    mutating func forgetSubscription(_ id: String) {
        for key in Array(statesByPubkey.keys) {
            statesByPubkey[key]?.forgetSubscription(id)
        }
    }

    func isAwaitingAuth(forSubscription id: String, identity: NostrIdentity) -> Bool {
        statesByPubkey[identity.publicKeyHex]?.isAwaitingAuth(forSubscription: id) ?? false
    }

    // MARK: - Bounds

    nonisolated private static let maxChallengeLength = 4096
    nonisolated private static let maxAuthAttempts = 3
    nonisolated private static let maxPendingRequests = 500
    nonisolated private static let maxAuthenticatedIdentities = 32

    nonisolated static func isValidChallenge(_ value: String) -> Bool {
        !value.isEmpty && value.count <= Self.maxChallengeLength
    }

    nonisolated static func isAuthRequired(_ message: String?) -> Bool {
        guard let message else { return false }
        return message.hasPrefix("auth-required:") || message.hasPrefix("ERROR: auth-required:")
    }
}
