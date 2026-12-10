import BitFoundation
import Foundation

/// Sliding-window limiter for REQUEST_SYNC and /ping responses.
///
/// A single sync response can replay the entire gossip store, so a peer that
/// requests in a tight loop must not be able to drain the airtime and battery
/// of everyone in radio range. Legitimate peers send at most a few requests
/// per maintenance tick (one per type schedule, plus the initial sync).
///
/// Times come from `ContinuousClock`, not the wall clock. A wall-clock step
/// (NTP, a manual change) can then neither pin recorded timestamps in the
/// future, locking a peer out for the size of the step, nor clear them early.
struct SlidingWindowResponseLimiter<Key: Hashable> {
    private let maxResponses: Int
    private let window: Duration
    private var history: [Key: [ContinuousClock.Instant]] = [:]

    init(maxResponses: Int, window: TimeInterval) {
        self.maxResponses = max(1, maxResponses)
        self.window = .seconds(max(0, window))
    }

    #if DEBUG
    var trackedKeyCount: Int {
        history.count
    }

    var trackedPeerCount: Int {
        history.count
    }
    #endif

    /// Returns true (and records the response) if `key` is under its
    /// response budget for the current window.
    mutating func shouldRespond(to key: Key, now: ContinuousClock.Instant) -> Bool {
        prune(now: now)
        var recent = history[key] ?? []
        guard recent.count < maxResponses else {
            return false
        }
        recent.append(now)
        history[key] = recent
        return true
    }

    /// Drops history outside the window so departed keys don't accumulate.
    mutating func prune(now: ContinuousClock.Instant) {
        guard !history.isEmpty else { return }
        var needsPrune = false
        for instants in history.values {
            if let oldest = instants.first, oldest.duration(to: now) > window {
                needsPrune = true
                break
            }
        }
        guard needsPrune else { return }
        history = history.compactMapValues { instants in
            let recent = instants.filter { $0.duration(to: now) <= window }
            return recent.isEmpty ? nil : recent
        }
    }
}

typealias SyncResponseRateLimiter = SlidingWindowResponseLimiter<PeerID>
