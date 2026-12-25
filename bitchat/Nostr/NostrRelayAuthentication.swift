import Foundation

/// NIP-42 state for one identity on one WebSocket. Nothing survives reconnect.
/// A challenge advertises support; only an auth-required rejection triggers disclosure of identity.
/// Callers execute returned actions outside this object's lock and recheck routing/privacy there.
///
/// Port of the Android `NostrRelayAuthentication` (bitchat-android #987).
/// Main-actor instead of `@Synchronized`; the action semantics, bounds, and
/// guard order match the Android implementation one-to-one.
@MainActor
final class NostrRelayAuthentication {
    struct Actions: Equatable {
        var challenge: String?
        var subscriptionIds: Set<String> = []
        var eventIds: Set<String> = []
        var authResponse = false
        var rejected = false
        var proofSubscriptionIds: Set<String> = []
        var proofEventIds: Set<String> = []

        static let none = Actions()
    }

    private var challenge: String?
    private var attempted = false
    private var attempts = 0
    private var proofId: String?
    private var authenticated = false
    private var blockedSubscriptions: [String] = []
    private var blockedEvents: [String] = []
    private var retriedSubscriptions = Set<String>()
    private var retriedEvents = Set<String>()

    @discardableResult
    func onChallenge(_ value: String) -> Actions {
        guard NostrRelayAuthentication.isValidChallenge(value), value != challenge else {
            return .none
        }
        challenge = value
        attempted = false
        proofId = nil
        authenticated = false
        retriedSubscriptions.removeAll()
        retriedEvents.removeAll()
        return nextActions()
    }

    @discardableResult
    func onSubscriptionRejected(_ id: String) -> Actions {
        if retriedSubscriptions.contains(id) || retriedSubscriptions.count >= maxPendingRequests {
            return .none
        }
        if !blockedSubscriptions.contains(id), blockedSubscriptions.count < maxPendingRequests {
            blockedSubscriptions.append(id)
        }
        return nextActions()
    }

    @discardableResult
    func onEventRejected(_ id: String) -> Actions {
        if retriedEvents.contains(id) || retriedEvents.count >= maxPendingRequests {
            return .none
        }
        if !blockedEvents.contains(id), blockedEvents.count < maxPendingRequests {
            blockedEvents.append(id)
        }
        return nextActions()
    }

    func recordProof(challenge: String, eventId: String) -> Bool {
        guard self.challenge == challenge, attempted, proofId == nil else {
            return false
        }
        proofId = eventId
        return true
    }

    @discardableResult
    func onOk(eventId: String, accepted: Bool) -> Actions {
        guard eventId == proofId else { return .none }
        proofId = nil
        authenticated = accepted
        if accepted {
            var actions = retries()
            actions.authResponse = true
            return actions
        }
        return Actions(authResponse: true, rejected: true)
    }

    func forgetSubscription(_ id: String) {
        blockedSubscriptions.removeAll { $0 == id }
        retriedSubscriptions.remove(id)
    }

    func forgetEvent(_ id: String) {
        blockedEvents.removeAll { $0 == id }
        // Keep the retry guard until the challenge changes, including after a terminal rejection.
    }

    /// True while `eventId` is waiting on either an upcoming challenge or an
    /// in-flight proof response (not stalled behind a rejected proof or
    /// exhausted attempt budget).
    func isAwaitingAuth(forEvent eventId: String) -> Bool {
        guard blockedEvents.contains(eventId) else { return false }
        if challenge == nil { return true }
        return proofId != nil
    }

    private func nextActions() -> Actions {
        if authenticated {
            return retries()
        }
        guard let currentChallenge = challenge else { return .none }
        if attempted || attempts >= maxAuthAttempts ||
            (blockedSubscriptions.isEmpty && blockedEvents.isEmpty) {
            return .none
        }
        attempted = true
        attempts += 1
        return Actions(
            challenge: currentChallenge,
            proofSubscriptionIds: Set(blockedSubscriptions),
            proofEventIds: Set(blockedEvents)
        )
    }

    private func retries() -> Actions {
        // Insertion-ordered (Android: LinkedHashSet) so retries are deterministic.
        let subscriptions = blockedSubscriptions.filter { !retriedSubscriptions.contains($0) }
        let events = blockedEvents.filter { !retriedEvents.contains($0) }
        retriedSubscriptions.formUnion(subscriptions)
        retriedEvents.formUnion(events)
        blockedSubscriptions.removeAll()
        blockedEvents.removeAll()
        return Actions(subscriptionIds: Set(subscriptions), eventIds: Set(events))
    }

    // MARK: - Bounds (Android companion constants)

    private static let maxChallengeLength = 4096
    private static let maxAuthAttempts = 3
    private static let maxPendingRequests = 500

    static func isValidChallenge(_ value: String) -> Bool {
        !value.isEmpty && value.count <= maxChallengeLength
    }

    static func isAuthRequired(_ message: String?) -> Bool {
        guard let message else { return false }
        return message.hasPrefix("auth-required:")
    }
}
