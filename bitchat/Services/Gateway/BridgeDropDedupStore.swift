//
// BridgeDropDedupStore.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import Foundation

/// ID set with per-entry timestamps: entries expire after `lifetime` and the
/// oldest are evicted past `capacity`. The bridge's dedup caches use this
/// instead of `BoundedIDSet` because their contents persist across relaunches
/// and must age out with the 24h drop window they guard.
struct ExpiringIDSet {
    private let capacity: Int
    private let lifetime: TimeInterval
    private var cache: BoundedCache<String, Date>
    private var latestTimestamp: Date?

    init(capacity: Int, lifetime: TimeInterval, entries: [String: Date] = [:], now: Date = Date()) {
        let sanitizedCapacity = max(1, capacity)
        let sanitizedLifetime = lifetime.isNaN ? 0 : max(0, lifetime)
        self.capacity = sanitizedCapacity
        self.lifetime = sanitizedLifetime

        // Sort persisted entries by their recorded order before clamping future
        // stamps (from backward NTP/manual clock steps across relaunch) to `now`,
        // preserving FIFO eviction order without pinning keys past `lifetime` or
        // stalling `BoundedCache` head pruning.
        let clampedEntries = Self.clampedChronologicalEntries(
            from: entries,
            now: now,
            lifetime: sanitizedLifetime
        )

        var cache = BoundedCache<String, Date>(capacity: sanitizedCapacity, ttl: sanitizedLifetime)
        var latest: Date?
        for (id, clamped) in clampedEntries {
            cache.set(id, value: clamped, now: clamped, refreshOrder: true)
            latest = clamped
        }
        cache.pruneExpired(now: now)
        self.cache = cache
        self.latestTimestamp = cache.count > 0 ? latest : nil
    }

    /// Reconciles the set to `now` (clamping future stamps on a backward step
    /// and pruning expired keys) and returns the surviving snapshot for disk.
    mutating func liveEntries(now: Date) -> [String: Date] {
        reconcile(now: now)
        return cache.allValues
    }

    mutating func contains(_ id: String, now: Date) -> Bool {
        reconcile(now: now)
        return cache.contains(id, now: now)
    }

    /// Returns false when the ID was already present (and unexpired).
    @discardableResult
    mutating func insert(_ id: String, now: Date) -> Bool {
        guard !contains(id, now: now) else { return false }
        cache.set(id, value: now, now: now, refreshOrder: true)
        latestTimestamp = now
        return true
    }

    /// Releases a previously inserted ID so it can be re-added later (e.g. a
    /// queued drop evicted before it ever published must become retryable).
    mutating func remove(_ id: String) {
        cache.remove(id)
        if cache.count == 0 {
            latestTimestamp = nil
        }
    }

    private mutating func reconcile(now: Date) {
        if let latest = latestTimestamp, now < latest {
            clampFutureEntries(to: now)
            return
        }
        cache.pruneExpired(now: now)
        if cache.count == 0 {
            latestTimestamp = nil
        }
    }

    private mutating func clampFutureEntries(to now: Date) {
        let surviving = Self.clampedChronologicalEntries(
            from: cache.allValues,
            now: now,
            lifetime: lifetime
        )
        var rebuilt = BoundedCache<String, Date>(capacity: capacity, ttl: lifetime)
        var latest: Date?
        for (id, clamped) in surviving {
            rebuilt.set(id, value: clamped, now: clamped, refreshOrder: true)
            latest = clamped
        }
        cache = rebuilt
        latestTimestamp = rebuilt.count > 0 ? latest : nil
    }

    private static func clampedChronologicalEntries(
        from source: [String: Date],
        now: Date,
        lifetime: TimeInterval
    ) -> [(String, Date)] {
        source
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value < rhs.value }
                return lhs.key < rhs.key
            }
            .compactMap { id, recorded in
                let clamped = min(recorded, now)
                guard now.timeIntervalSince(clamped) <= lifetime else { return nil }
                return (id, clamped)
            }
    }
}

/// Disk persistence for the bridge courier's drop-dedup record. Relays hold
/// drops for the full 24h NIP-40 window and redeliver them on every launch,
/// and the 120s outbox sweep re-deposits anything undelivered — so with
/// in-memory-only dedup every relaunch republished the same message as a
/// fresh drop (fresh throwaway seal, undeduplicatable downstream) and every
/// gateway relaunch re-delivered the whole backlog. Field-verified: ~20
/// copies of one DM delivered in 40ms fed the storm behind a permanent
/// device freeze. Persisting both sides caps this at one drop per
/// recipient/message pair per 24h regardless of relaunch count.
///
/// Contents are opaque hashes and relay event IDs — no plaintext or peer
/// identities — so until-first-unlock protection matches
/// `NostrProcessedEventStore`, and the file must load during a
/// locked-background restoration relaunch. Wiped on panic with the rest of
/// the courier state.
final class BridgeDropDedupStore {
    struct Snapshot: Codable {
        var publishedDropKeys: [String: Date]
        var seenDropEventIDs: [String: Date]
    }

    private let fileStore: AppSupportFileStore

    /// - Parameter fileURL: Overrides the on-disk location (tests). Ignored
    ///   when `persistsToDisk` is false.
    init(persistsToDisk: Bool = true, fileURL: URL? = nil) {
        self.fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "courier",
            fileName: "bridge-drop-dedup.json",
            protection: .untilFirstUserAuthentication
        )
    }

    func load() -> Snapshot {
        (try? fileStore.loadJSON(Snapshot.self))
            ?? Snapshot(publishedDropKeys: [:], seenDropEventIDs: [:])
    }

    func save(_ snapshot: Snapshot) {
        do {
            try fileStore.saveJSON(
                snapshot,
                isEmpty: snapshot.publishedDropKeys.isEmpty && snapshot.seenDropEventIDs.isEmpty
            )
        } catch {
            SecureLogger.error("Failed to persist bridge drop dedup record: \(error)", category: .courier)
        }
    }

    /// Panic wipe: forget which drops we published or handled.
    func wipe() {
        fileStore.removeIgnoringErrors()
    }
}
