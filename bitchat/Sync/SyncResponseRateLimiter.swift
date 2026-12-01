import BitFoundation
import Foundation

/// Sliding-window limiter for REQUEST_SYNC responses.
///
/// A single sync response can replay the entire gossip store, so a peer that
/// requests in a tight loop must not be able to drain the airtime and battery
/// of everyone in radio range. Legitimate peers send at most a few requests
/// per maintenance tick (one per type schedule, plus the initial sync).
struct SyncResponseRateLimiter {
    private let maxResponses: Int
    private let window: TimeInterval
    private var history: [PeerID: [Date]] = [:]

    init(maxResponses: Int, window: TimeInterval) {
        self.maxResponses = max(1, maxResponses)
        self.window = max(0, window)
    }

    /// Returns true (and records the response) if the peer is under its
    /// response budget for the current window.
    mutating func shouldRespond(to peerID: PeerID, now: Date) -> Bool {
        var recent = inWindow(history[peerID] ?? [], now: now)
        guard recent.count < maxResponses else {
            history[peerID] = recent
            return false
        }
        recent.append(now)
        history[peerID] = recent
        return true
    }

    /// Drops history outside the window so departed peers don't accumulate.
    mutating func prune(now: Date) {
        history = history.compactMapValues { dates in
            let recent = inWindow(dates, now: now)
            return recent.isEmpty ? nil : recent
        }
    }

    /// Stamps strictly after `now` are not responses in this window. A
    /// backward clock step would otherwise leave them counted until wall
    /// time caught up, and the peer would get no sync replies for the size
    /// of the step.
    private func inWindow(_ dates: [Date], now: Date) -> [Date] {
        let cutoff = now.addingTimeInterval(-window)
        return dates.filter { $0 >= cutoff && $0 <= now }
    }
}
