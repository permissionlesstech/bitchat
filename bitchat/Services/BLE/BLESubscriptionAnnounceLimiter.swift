import Foundation

enum BLESubscriptionAnnounceDecision: Equatable {
    case allowed
    case rateLimited(backoffSeconds: TimeInterval, attemptCount: Int, suppressAnnounce: Bool)
}

/// Times come from `ContinuousClock`, not the wall clock. A wall-clock step
/// (NTP, a manual change) can then neither pin an entry in the future, which
/// locked a central out for the size of the step, nor reset its backoff.
struct BLESubscriptionAnnounceLimiter {
    private struct State {
        var lastAnnounceTime: ContinuousClock.Instant
        var attemptCount: Int
        var currentBackoffSeconds: TimeInterval
    }

    private var states: [String: State] = [:]

    var trackedCentralCount: Int {
        states.count
    }

    mutating func removeAll() {
        states.removeAll()
    }

    mutating func decision(for centralID: String, now: ContinuousClock.Instant) -> BLESubscriptionAnnounceDecision {
        pruneStaleEntries(now: now)

        guard let existing = states[centralID] else {
            recordAllowedAttempt(for: centralID, now: now)
            return .allowed
        }

        let timeSinceLastAnnounce = existing.lastAnnounceTime.duration(to: now)
        guard timeSinceLastAnnounce < .seconds(existing.currentBackoffSeconds) else {
            recordAllowedAttempt(for: centralID, now: now)
            return .allowed
        }

        let newAttemptCount = existing.attemptCount + 1
        let newBackoff = min(
            existing.currentBackoffSeconds * TransportConfig.bleSubscriptionRateLimitBackoffFactor,
            TransportConfig.bleSubscriptionRateLimitMaxBackoffSeconds
        )
        // `lastAnnounceTime` deliberately keeps the time of the last *allowed*
        // announce. It is the reference for both the backoff and
        // `pruneStaleEntries`, so refreshing it on a rejection restarts the
        // tracking window on every attempt — a central resubscribing faster
        // than the maximum backoff could then never reach the window and
        // stayed suppressed for as long as it kept trying.
        // 9cd955a intentionally reset blocked attempts after the remediation
        // in 99896bc; 193cfdc extracted the limiter without that rationale.
        // Keeping the allowed timestamp preserves backoff while permitting
        // recovery during a continuous retry stream.
        states[centralID] = State(
            lastAnnounceTime: existing.lastAnnounceTime,
            attemptCount: newAttemptCount,
            currentBackoffSeconds: newBackoff
        )

        return .rateLimited(
            backoffSeconds: existing.currentBackoffSeconds,
            attemptCount: existing.attemptCount,
            suppressAnnounce: newAttemptCount >= TransportConfig.bleSubscriptionRateLimitMaxAttempts
        )
    }

    private mutating func recordAllowedAttempt(for centralID: String, now: ContinuousClock.Instant) {
        states[centralID] = State(
            lastAnnounceTime: now,
            attemptCount: 1,
            currentBackoffSeconds: TransportConfig.bleSubscriptionRateLimitMinSeconds
        )
    }

    private mutating func pruneStaleEntries(now: ContinuousClock.Instant) {
        let window = Duration.seconds(TransportConfig.bleSubscriptionRateLimitWindowSeconds)
        states = states.filter { _, state in
            state.lastAnnounceTime.duration(to: now) < window
        }
    }
}
