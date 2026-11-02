import Foundation

/// A relay can authenticate several keys on a connection (NIP-42). Authorization and retries belong
/// to each key independently: authenticating a channel key must not authorize account or other
/// channel requests. Keys are supplied by the rejected operation and are never chosen by a relay.
///
/// Port of the Android `NostrRelayAuthenticationSession` (bitchat-android #987).
/// Main-actor instead of `@Synchronized`; the identity-cap bound, the
/// challenge replay for late-registered keys, and the proof/OK correlation
/// match the Android implementation one-to-one.
@MainActor
final class NostrRelayAuthenticationSession {
    struct Actions {
        let identity: NostrIdentity
        let actions: NostrRelayAuthentication.Actions
    }

    private final class IdentityState {
        let identity: NostrIdentity
        let authentication = NostrRelayAuthentication()

        init(identity: NostrIdentity) {
            self.identity = identity
        }
    }

    private var challenge: String?
    private var identities: [String: IdentityState] = [:]

    @discardableResult
    func onChallenge(_ value: String) -> [Actions] {
        guard NostrRelayAuthentication.isValidChallenge(value), value != challenge else {
            return []
        }
        challenge = value
        return identities.values.map { Actions(identity: $0.identity, actions: $0.authentication.onChallenge(value)) }
    }

    @discardableResult
    func onSubscriptionRejected(_ id: String, identity: NostrIdentity) -> Actions? {
        guard let state = stateFor(identity) else { return nil }
        return Actions(identity: identity, actions: state.onSubscriptionRejected(id))
    }

    @discardableResult
    func onEventRejected(_ id: String, identity: NostrIdentity) -> Actions? {
        guard let state = stateFor(identity) else { return nil }
        return Actions(identity: identity, actions: state.onEventRejected(id))
    }

    func recordProof(identity: NostrIdentity, challenge: String, eventID: String) -> Bool {
        guard let state = identities[identity.publicKeyHex] else { return false }
        return state.authentication.recordProof(challenge: challenge, eventId: eventID)
    }

    @discardableResult
    func onOk(eventId: String, accepted: Bool) -> Actions? {
        for state in identities.values {
            let result = state.authentication.onOk(eventId: eventId, accepted: accepted)
            if result.authResponse {
                return Actions(identity: state.identity, actions: result)
            }
        }
        return nil
    }

    func forgetSubscription(_ id: String) {
        identities.values.forEach { $0.authentication.forgetSubscription(id) }
    }

    func forgetEvent(_ id: String) {
        identities.values.forEach { $0.authentication.forgetEvent(id) }
    }

    func isAwaitingAuth(forEvent eventId: String, identity: NostrIdentity) -> Bool {
        identities[identity.publicKeyHex]?.authentication.isAwaitingAuth(forEvent: eventId) ?? false
    }

    private func stateFor(_ identity: NostrIdentity) -> NostrRelayAuthentication? {
        if let state = identities[identity.publicKeyHex] {
            return state.authentication
        }
        guard identities.count < NostrRelayAuthenticationSession.maxAuthenticatedIdentities else {
            return nil
        }
        let state = IdentityState(identity: identity)
        if let challenge {
            state.authentication.onChallenge(challenge)
        }
        identities[identity.publicKeyHex] = state
        return state.authentication
    }

    private static let maxAuthenticatedIdentities = 32
}
