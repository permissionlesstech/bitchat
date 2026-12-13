import Foundation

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

    private enum State: Equatable {
        case active
        case cancelled
    }

    private struct Entry {
        var state: State
        var updatedAt: Date
    }

    private let lock = NSLock()
    private let maxActiveEntries = 512
    private let maxCancelledTombstones = 512
    private let lifetime: TimeInterval = 60 * 60
    private let onActiveExpired: (String) -> Void
    private var entries: [String: Entry] = [:]
    private var activeCount = 0
    private var cancelledCount = 0
    /// Monotonic lower bound on `entries.values.map(\.updatedAt)` so `pruneLocked`
    /// short-circuits in O(1) without allocating until an entry can actually expire.
    private var earliestUpdatedAt: Date?

    init(onActiveExpired: @escaping (String) -> Void) {
        self.onActiveExpired = onActiveExpired
    }

    func begin(_ transferId: String, now: Date = Date()) -> BeginResult {
        guard !transferId.isEmpty else { return .alreadyKnown }
        lock.lock()
        let expiredActive = pruneLocked(now: now)
        // Transfer IDs are invocation-unique. Never revive a cancellation or
        // admit a duplicate invocation that reused an in-flight identifier.
        let result: BeginResult
        if entries[transferId] != nil {
            result = .alreadyKnown
        } else if activeCount >= maxActiveEntries {
            // Never evict an admitted transfer: doing so strands its UI
            // placeholder with no completion event. Reject the newcomer and
            // let the caller surface the bounded-pressure failure instead.
            result = .capacityExhausted
        } else {
            entries[transferId] = Entry(state: .active, updatedAt: now)
            activeCount += 1
            recordUpdatedAtLowerBoundLocked(now)
            result = .admitted
        }
        lock.unlock()
        notifyExpired(expiredActive)
        return result
    }

    func cancel(_ transferId: String, now: Date = Date()) {
        guard !transferId.isEmpty else { return }
        lock.lock()
        // Cancel the requested active entry before expiry pruning so a user
        // cancellation wins over a simultaneous timeout notification.
        if let previous = entries[transferId] {
            if previous.state == .active {
                activeCount -= 1
                cancelledCount += 1
            }
        } else {
            cancelledCount += 1
        }
        entries[transferId] = Entry(state: .cancelled, updatedAt: now)
        recordUpdatedAtLowerBoundLocked(now)
        let expiredActive = pruneLocked(now: now)
        lock.unlock()
        notifyExpired(expiredActive)
    }

    func cancelAll(now: Date = Date()) {
        lock.lock()
        for key in Array(entries.keys) where entries[key]?.state == .active {
            entries[key] = Entry(state: .cancelled, updatedAt: now)
        }
        let expiredActive = pruneLocked(now: now)
        trimCancelledTombstonesLocked()
        lock.unlock()
        notifyExpired(expiredActive)
    }

    func isActive(_ transferId: String, now: Date = Date()) -> Bool {
        lock.lock()
        let expiredActive = pruneLocked(now: now)
        let active = entries[transferId]?.state == .active
        if active {
            entries[transferId]?.updatedAt = now
            recordUpdatedAtLowerBoundLocked(now)
        }
        lock.unlock()
        notifyExpired(expiredActive)
        return active
    }

    /// Runs `body` while holding the admission lock. Callers use this at the
    /// collections-queue append/submit boundary so cancellation and admission
    /// have one deterministic order: whichever acquires this lock first wins.
    func withActive<Result>(
        _ transferId: String,
        now: Date = Date(),
        _ body: () -> Result
    ) -> Result? {
        lock.lock()
        let expiredActive = pruneLocked(now: now)
        guard entries[transferId]?.state == .active else {
            lock.unlock()
            notifyExpired(expiredActive)
            return nil
        }
        entries[transferId]?.updatedAt = now
        recordUpdatedAtLowerBoundLocked(now)
        let result = body()
        lock.unlock()
        notifyExpired(expiredActive)
        return result
    }

    func finish(_ transferId: String) {
        lock.lock()
        if let removed = entries.removeValue(forKey: transferId) {
            if removed.state == .active {
                activeCount -= 1
            } else {
                cancelledCount -= 1
            }
            if entries.isEmpty {
                earliestUpdatedAt = nil
            }
        }
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        let expiredActive = pruneLocked(now: Date())
        let result = entries.count
        lock.unlock()
        notifyExpired(expiredActive)
        return result
    }

    func prune(now: Date = Date()) {
        lock.lock()
        let expiredActive = pruneLocked(now: now)
        lock.unlock()
        notifyExpired(expiredActive)
    }

    private func recordUpdatedAtLowerBoundLocked(_ date: Date) {
        if let existing = earliestUpdatedAt {
            if date < existing {
                earliestUpdatedAt = date
            }
        } else {
            earliestUpdatedAt = date
        }
    }

    /// Removes stale tombstones silently and stale active admissions with a
    /// caller-visible timeout notification. Must be called with `lock` held;
    /// notifications are delivered only after the lock is released.
    private func pruneLocked(now: Date) -> [String] {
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
            trimCancelledTombstonesLocked()
        }
        return expiredActive
    }

    private func trimCancelledTombstonesLocked() {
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

    private func notifyExpired(_ transferIds: [String]) {
        for transferId in transferIds {
            onActiveExpired(transferId)
        }
    }
}
