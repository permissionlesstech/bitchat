import Foundation
import Synchronization

// MARK: - Message Deduplicator

/// Thread-safe bounded deduplicator with monotonic time-based expiry.
///
/// Timestamps come from `ContinuousClock` rather than the wall clock so NTP or
/// manual clock adjustments can neither pin recorded IDs in the future nor
/// flush live entries early.
final class MessageDeduplicator: Sendable {
    private struct State {
        var cache: BoundedCache<String, Void>
        var lastNowSeconds: TimeInterval = -.infinity
    }

    private let state: Mutex<State>
    private let origin: ContinuousClock.Instant
    private let nowOverride: (@Sendable () -> ContinuousClock.Instant)?

    init(
        maxAge: TimeInterval = TransportConfig.messageDedupMaxAgeSeconds,
        maxCount: Int = TransportConfig.messageDedupMaxCount,
        now: (@Sendable () -> ContinuousClock.Instant)? = nil
    ) {
        let sanitizedMaxAge = maxAge.isNaN ? 0 : max(0, maxAge)
        let initialInstant = now?() ?? ContinuousClock.now
        self.origin = initialInstant
        self.nowOverride = now
        self.state = Mutex(
            State(
                cache: BoundedCache(capacity: max(1, maxCount), ttl: sanitizedMaxAge)
            )
        )
    }

    /// Check if message is duplicate and add if not.
    /// - Parameter id: The message identifier to check.
    /// - Returns: `true` if the message was already seen within `maxAge`, `false` otherwise.
    func isDuplicate(_ id: String) -> Bool {
        let raw = currentRawSeconds()
        return state.withLock { state in
            let nowSeconds = advanceClockLocked(&state, raw: raw)
            return state.cache.containsOrInsert(id, value: (), nowSeconds: nowSeconds)
        }
    }

    /// Record an ID as processed without returning duplicate status.
    func markProcessed(_ id: String) {
        let raw = currentRawSeconds()
        state.withLock { state in
            let nowSeconds = advanceClockLocked(&state, raw: raw)
            _ = state.cache.containsOrInsert(id, value: (), nowSeconds: nowSeconds)
        }
    }

    /// Check if an unexpired ID exists without adding or pruning.
    func contains(_ id: String) -> Bool {
        let raw = currentRawSeconds()
        return state.withLock { state in
            let nowSeconds = advanceClockLocked(&state, raw: raw)
            return state.cache.contains(id, nowSeconds: nowSeconds)
        }
    }

    /// Clear all entries.
    func reset() {
        state.withLock { state in
            state.cache.removeAll(keepingCapacity: true)
            state.lastNowSeconds = -.infinity
        }
    }

    /// Periodic cleanup of expired entries and memory optimization.
    func cleanup() {
        let raw = currentRawSeconds()
        state.withLock { state in
            let nowSeconds = advanceClockLocked(&state, raw: raw)
            state.cache.pruneExpiredFast(nowSeconds: nowSeconds)
            state.cache.shrinkIfOversized()
        }
    }

    /// Exposed for unit tests verifying physical storage eviction on `cleanup()` and `reset()`.
    var countForTesting: Int {
        state.withLock { $0.cache.count }
    }

    @inline(__always)
    private func currentRawSeconds() -> TimeInterval {
        let instant = nowOverride?() ?? ContinuousClock.now
        let parts = origin.duration(to: instant).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    @inline(__always)
    private func advanceClockLocked(_ state: inout State, raw: TimeInterval) -> TimeInterval {
        let clamped = max(state.lastNowSeconds, raw)
        state.lastNowSeconds = clamped
        return clamped
    }
}
