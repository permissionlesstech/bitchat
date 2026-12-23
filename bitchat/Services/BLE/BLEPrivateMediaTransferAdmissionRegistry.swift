import Foundation
import Synchronization

/// Linearizes app-private-media admission against cancellation before work is
/// handed to the fragment scheduler. A transfer starts here synchronously,
/// before its `messageQueue` work item is enqueued; cancel/delete can therefore
/// leave a tombstone that the deferred work must observe.
///
/// Active admissions and cancellation tombstones have independent count
/// bounds. Tombstones may age out or evict older tombstones; active entries
/// are never evicted under pressure. A one-hour active timeout is reported as
/// an explicit transfer failure and removes any handshake-queued payload.
final class BLEPrivateMediaTransferAdmissionRegistry {
    enum BeginResult: Equatable {
        case admitted
        case alreadyKnown
        case capacityExhausted
    }

    private enum State: Equatable, Sendable {
        case active
        case cancelled
    }

    private struct Entry: Sendable {
        var state: State
        var updatedAt: Date
    }

    private struct RegistryState: Sendable {
        var entries: [String: Entry] = [:]
        var activeCount = 0
        var cancelledCount = 0
        /// Monotonic lower bound on `entries.values.map(\.updatedAt)` so `prune`
        /// short-circuits in O(1) without allocating until an entry can actually expire.
        var earliestUpdatedAt: Date?

        mutating func recordUpdatedAtLowerBound(_ date: Date) {
            if let existing = earliestUpdatedAt {
                if date < existing {
                    earliestUpdatedAt = date
                }
            } else {
                earliestUpdatedAt = date
            }
        }

        /// Removes stale tombstones silently and stale active admissions with a
        /// caller-visible timeout notification. Notifications are delivered only
        /// after the mutex is released.
        mutating func prune(now: Date, lifetime: TimeInterval, maxCancelledTombstones: Int) -> [String] {
            var expiredActive: [String] = []
            if let earliest = earliestUpdatedAt, now.timeIntervalSince(earliest) > lifetime {
                var expiredKeys: [String] = []
                var nextEarliest: Date?
                for (transferId, entry) in entries {
                    if now.timeIntervalSince(entry.updatedAt) > lifetime {
                        expiredKeys.append(transferId)
                    } else if let currentMin = nextEarliest {
                        if entry.updatedAt < currentMin { nextEarliest = entry.updatedAt }
                    } else {
                        nextEarliest = entry.updatedAt
                    }
                }
                for transferId in expiredKeys {
                    if let removed = entries.removeValue(forKey: transferId) {
                        if removed.state == .active {
                            activeCount -= 1
                            expiredActive.append(transferId)
                        } else {
                            cancelledCount -= 1
                        }
                    }
                }
                earliestUpdatedAt = nextEarliest
            }
            if cancelledCount > maxCancelledTombstones {
                trimCancelledTombstones(maxCancelledTombstones: maxCancelledTombstones)
            }
            return expiredActive
        }

        private mutating func trimCancelledTombstones(maxCancelledTombstones: Int) {
            let overflow = cancelledCount - maxCancelledTombstones
            guard overflow > 0 else { return }
            var cancelled: [(key: String, updatedAt: Date)] = []
            cancelled.reserveCapacity(cancelledCount)
            for (key, entry) in entries where entry.state == .cancelled {
                cancelled.append((key, entry.updatedAt))
            }
            cancelled.sort { $0.updatedAt < $1.updatedAt }
            for victim in cancelled.prefix(overflow) {
                if entries.removeValue(forKey: victim.key) != nil {
                    cancelledCount -= 1
                }
            }
            if entries.isEmpty {
                earliestUpdatedAt = nil
            }
        }
    }

    private let state = Mutex(RegistryState())
    private let maxActiveEntries = 512
    private let maxCancelledTombstones = 512
    private let lifetime: TimeInterval = 60 * 60
    private let onActiveExpired: (String) -> Void

    init(onActiveExpired: @escaping (String) -> Void) {
        self.onActiveExpired = onActiveExpired
    }

    func begin(_ transferId: String, now: Date = Date()) -> BeginResult {
        guard !transferId.isEmpty else { return .alreadyKnown }
        let (result, expiredActive) = state.withLock { state -> (BeginResult, [String]) in
            let expiredActive = state.prune(
                now: now,
                lifetime: lifetime,
                maxCancelledTombstones: maxCancelledTombstones
            )
            // Transfer IDs are invocation-unique. Never revive a cancellation or
            // admit a duplicate invocation that reused an in-flight identifier.
            let result: BeginResult
            if state.entries[transferId] != nil {
                result = .alreadyKnown
            } else if state.activeCount >= maxActiveEntries {
                // Never evict an admitted transfer: doing so strands its UI
                // placeholder with no completion event. Reject the newcomer and
                // let the caller surface the bounded-pressure failure instead.
                result = .capacityExhausted
            } else {
                state.entries[transferId] = Entry(state: .active, updatedAt: now)
                state.activeCount += 1
                state.recordUpdatedAtLowerBound(now)
                result = .admitted
            }
            return (result, expiredActive)
        }
        notifyExpired(expiredActive)
        return result
    }

    func cancel(_ transferId: String, now: Date = Date()) {
        guard !transferId.isEmpty else { return }
        let expiredActive = state.withLock { state -> [String] in
            // Cancel the requested active entry before expiry pruning so a user
            // cancellation wins over a simultaneous timeout notification.
            if let previous = state.entries[transferId] {
                if previous.state == .active {
                    state.activeCount -= 1
                    state.cancelledCount += 1
                }
            } else {
                state.cancelledCount += 1
            }
            state.entries[transferId] = Entry(state: .cancelled, updatedAt: now)
            state.recordUpdatedAtLowerBound(now)
            return state.prune(
                now: now,
                lifetime: lifetime,
                maxCancelledTombstones: maxCancelledTombstones
            )
        }
        notifyExpired(expiredActive)
    }

    func cancelAll(now: Date = Date()) {
        state.withLock { state in
            for key in Array(state.entries.keys) where state.entries[key]?.state == .active {
                state.entries[key] = Entry(state: .cancelled, updatedAt: now)
                state.activeCount -= 1
                state.cancelledCount += 1
                state.recordUpdatedAtLowerBound(now)
            }
            // No active entry is left, so this prune has no expiry to report.
            _ = state.prune(
                now: now,
                lifetime: lifetime,
                maxCancelledTombstones: maxCancelledTombstones
            )
        }
    }

    func isActive(_ transferId: String, now: Date = Date()) -> Bool {
        let (active, expiredActive) = state.withLock { state -> (Bool, [String]) in
            let expiredActive = state.prune(
                now: now,
                lifetime: lifetime,
                maxCancelledTombstones: maxCancelledTombstones
            )
            let active = state.entries[transferId]?.state == .active
            if active {
                state.entries[transferId]?.updatedAt = now
                state.recordUpdatedAtLowerBound(now)
            }
            return (active, expiredActive)
        }
        notifyExpired(expiredActive)
        return active
    }

    /// Runs `body` while holding the admission lock. Callers use this at the
    /// collections-queue append/submit boundary so cancellation and admission
    /// have one deterministic order: whichever acquires this lock first wins.
    func withActive<Result>(
        _ transferId: String,
        now: Date = Date(),
        _ body: () -> sending Result
    ) -> Result? {
        let (result, expiredActive) = state.withLock { state -> (Result?, [String]) in
            let expiredActive = state.prune(
                now: now,
                lifetime: lifetime,
                maxCancelledTombstones: maxCancelledTombstones
            )
            guard state.entries[transferId]?.state == .active else {
                return (nil, expiredActive)
            }
            state.entries[transferId]?.updatedAt = now
            state.recordUpdatedAtLowerBound(now)
            return (body(), expiredActive)
        }
        notifyExpired(expiredActive)
        return result
    }

    func finish(_ transferId: String) {
        state.withLock { state in
            if let removed = state.entries.removeValue(forKey: transferId) {
                if removed.state == .active {
                    state.activeCount -= 1
                } else {
                    state.cancelledCount -= 1
                }
                if state.entries.isEmpty {
                    state.earliestUpdatedAt = nil
                }
            }
        }
    }

    var count: Int {
        let (result, expiredActive) = state.withLock { state -> (Int, [String]) in
            let expiredActive = state.prune(
                now: Date(),
                lifetime: lifetime,
                maxCancelledTombstones: maxCancelledTombstones
            )
            return (state.entries.count, expiredActive)
        }
        notifyExpired(expiredActive)
        return result
    }

    func prune(now: Date = Date()) {
        let expiredActive = state.withLock { state in
            state.prune(
                now: now,
                lifetime: lifetime,
                maxCancelledTombstones: maxCancelledTombstones
            )
        }
        notifyExpired(expiredActive)
    }

    private func notifyExpired(_ transferIds: [String]) {
        for transferId in transferIds {
            onActiveExpired(transferId)
        }
    }
}
