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
    struct Snapshot: Equatable {
        let entries: [String: Date]
        let orderedKeys: [String]
    }

    private struct Entry {
        let recorded: Date
        let sequence: UInt64
    }

    private let capacity: Int
    private let lifetime: TimeInterval
    private var cache: BoundedCache<String, Entry>
    private var latestTimestamp: Date?
    private var nextSequence: UInt64 = 0

    init(
        capacity: Int,
        lifetime: TimeInterval,
        entries: [String: Date] = [:],
        orderedKeys: [String]? = nil,
        now: Date = Date()
    ) {
        let sanitizedCapacity = max(1, capacity)
        let sanitizedLifetime = lifetime.isNaN ? 0 : max(0, lifetime)
        self.capacity = sanitizedCapacity
        self.lifetime = sanitizedLifetime

        // Sort persisted entries by their recorded order (breaking equal-date
        // ties with persisted `orderedKeys` before falling back to key) prior
        // to clamping future stamps to `now`, preserving FIFO eviction order
        // across repeated flushes and relaunches without pinning keys past
        // `lifetime` or stalling `BoundedCache` head pruning.
        let clampedEntries = Self.clampedChronologicalEntries(
            from: entries,
            orderedKeys: orderedKeys,
            now: now,
            lifetime: sanitizedLifetime
        )
        let built = Self.makeCache(
            capacity: sanitizedCapacity,
            lifetime: sanitizedLifetime,
            orderedEntries: clampedEntries,
            now: now
        )
        self.cache = built.cache
        self.latestTimestamp = built.latestTimestamp
        self.nextSequence = built.nextSequence
    }

    /// Reconciles the set to `now` (clamping future stamps on a backward step
    /// and pruning expired keys) and returns the surviving dictionary and
    /// oldest-to-newest FIFO key order for disk persistence.
    mutating func liveSnapshot(now: Date) -> Snapshot {
        reconcile(now: now)
        let ordered = cache.allValues.sorted { $0.value.sequence < $1.value.sequence }
        var entries: [String: Date] = [:]
        entries.reserveCapacity(ordered.count)
        var orderedKeys: [String] = []
        orderedKeys.reserveCapacity(ordered.count)
        for (id, entry) in ordered {
            entries[id] = entry.recorded
            orderedKeys.append(id)
        }
        return Snapshot(entries: entries, orderedKeys: orderedKeys)
    }

    mutating func contains(_ id: String, now: Date) -> Bool {
        reconcile(now: now)
        return cache.contains(id, now: now)
    }

    /// Returns false when the ID was already present (and unexpired).
    @discardableResult
    mutating func insert(_ id: String, now: Date) -> Bool {
        guard !contains(id, now: now) else { return false }
        let seq = nextSequence
        nextSequence &+= 1
        cache.set(id, value: Entry(recorded: now, sequence: seq), now: now, refreshOrder: true)
        latestTimestamp = now
        return true
    }

    /// Releases a previously inserted ID so it can be re-added later (e.g. a
    /// queued drop evicted before it ever published must become retryable).
    mutating func remove(_ id: String) {
        cache.remove(id)
        if cache.count == 0 {
            latestTimestamp = nil
            nextSequence = 0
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
            nextSequence = 0
        }
    }

    private mutating func clampFutureEntries(to now: Date) {
        let surviving = cache.allValues
            .sorted { $0.value.sequence < $1.value.sequence }
            .compactMap { id, entry -> (String, Date)? in
                let clamped = min(entry.recorded, now)
                guard now.timeIntervalSince(clamped) <= lifetime else { return nil }
                return (id, clamped)
            }
        let rebuilt = Self.makeCache(
            capacity: capacity,
            lifetime: lifetime,
            orderedEntries: surviving,
            now: now
        )
        cache = rebuilt.cache
        latestTimestamp = rebuilt.latestTimestamp
        nextSequence = rebuilt.nextSequence
    }

    private static func makeCache(
        capacity: Int,
        lifetime: TimeInterval,
        orderedEntries: [(String, Date)],
        now: Date
    ) -> (cache: BoundedCache<String, Entry>, latestTimestamp: Date?, nextSequence: UInt64) {
        var cache = BoundedCache<String, Entry>(capacity: capacity, ttl: lifetime)
        var latest: Date?
        var seq: UInt64 = 0
        for (id, clamped) in orderedEntries {
            cache.set(
                id,
                value: Entry(recorded: clamped, sequence: seq),
                now: clamped,
                refreshOrder: true
            )
            seq &+= 1
            latest = clamped
        }
        cache.pruneExpired(now: now)
        let hasEntries = cache.count > 0
        return (
            cache: cache,
            latestTimestamp: hasEntries ? latest : nil,
            nextSequence: hasEntries ? seq : 0
        )
    }

    private static func clampedChronologicalEntries(
        from source: [String: Date],
        orderedKeys: [String]?,
        now: Date,
        lifetime: TimeInterval
    ) -> [(String, Date)] {
        var rankByID: [String: Int] = [:]
        for id in orderedKeys ?? [] where source[id] != nil && rankByID[id] == nil {
            rankByID[id] = rankByID.count
        }
        return source
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value < rhs.value }
                switch (rankByID[lhs.key], rankByID[rhs.key]) {
                case let (lhsRank?, rhsRank?):
                    return lhsRank < rhsRank
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return lhs.key < rhs.key
                }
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
final class BridgeDropDedupStore: @unchecked Sendable {
    struct Snapshot: Codable {
        var publishedDropKeys: [String: Date]
        var seenDropEventIDs: [String: Date]
        /// Oldest-first key order, so entries clamped to the same date by a
        /// backward clock step keep FIFO eviction order across relaunches.
        /// Optional for snapshots written before order was persisted.
        var publishedDropOrder: [String]?
        var seenDropOrder: [String]?
    }

    private final class PersistenceGate: @unchecked Sendable {
        private let lock = NSLock()
        private let fileLock = NSLock()
        private var generation: UInt64 = 0
        private let defaults: UserDefaults

        init(defaults: UserDefaults) {
            self.defaults = defaults
        }

        var canPersist: Bool {
            PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        }

        @discardableResult
        func bump() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            generation &+= 1
            return generation
        }

        func matches(_ expectedGeneration: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return generation == expectedGeneration
        }

        func canWrite(generation expectedGeneration: UInt64) -> Bool {
            lock.lock()
            let currentGeneration = generation
            lock.unlock()
            return currentGeneration == expectedGeneration && canPersist
        }

        /// Serializes filesystem reads/writes/deletes across main-thread `ioQueue`
        /// tasks and off-main `@unchecked Sendable` callers without holding
        /// `fileLock` while calling `AppSupportFileStore.drainPendingWrites()`.
        func withFileLock<T>(_ operation: () throws -> T) rethrows -> T {
            fileLock.lock()
            defer { fileLock.unlock() }
            return try operation()
        }
    }

    private let fileStore: AppSupportFileStore
    private let notificationCenter: NotificationCenter
    private let persistenceGate: PersistenceGate
    private nonisolated(unsafe) var privacyModeObserver: NSObjectProtocol?

    /// - Parameters:
    ///   - persistsToDisk: When false, leaves the store strictly in-memory.
    ///   - fileURL: Overrides the on-disk location (tests). Ignored
    ///     when `persistsToDisk` is false.
    ///   - defaults: `UserDefaults` read for Stealth / RAM-only persistence policy.
    ///   - notificationCenter: Notification center observed for privacy mode changes.
    init(
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        self.fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "courier",
            fileName: "bridge-drop-dedup.json",
            protection: .untilFirstUserAuthentication
        )
        self.notificationCenter = notificationCenter
        self.persistenceGate = PersistenceGate(defaults: defaults)
        if self.fileStore.fileURL != nil {
            if !self.persistenceGate.canPersist {
                self.scrub()
            }
            self.privacyModeObserver = notificationCenter.addObserver(
                forName: PrivacyModeSettings.didChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self, !self.persistenceGate.canPersist else { return }
                self.scrub()
            }
        }
    }

    deinit {
        if let privacyModeObserver {
            notificationCenter.removeObserver(privacyModeObserver)
        }
    }

    func load() -> Snapshot {
        let empty = Snapshot(publishedDropKeys: [:], seenDropEventIDs: [:])
        guard let fileURL = fileStore.fileURL else {
            return empty
        }
        guard persistenceGate.canPersist else {
            scrub()
            return empty
        }
        AppSupportFileStore.drainPendingWrites()
        return persistenceGate.withFileLock {
            guard persistenceGate.canPersist else {
                persistenceGate.bump()
                try? FileManager.default.removeItem(at: fileURL)
                return empty
            }
            guard FileManager.default.fileExists(atPath: fileURL.path),
                  let data = try? Data(contentsOf: fileURL),
                  let decoded = try? JSONDecoder().decode(Snapshot.self, from: data) else {
                return empty
            }
            return decoded
        }
    }

    func save(_ snapshot: Snapshot, synchronous: Bool = false) {
        guard let fileURL = fileStore.fileURL else { return }
        guard persistenceGate.canPersist else {
            scrub()
            return
        }
        let isEmpty = snapshot.publishedDropKeys.isEmpty && snapshot.seenDropEventIDs.isEmpty
        let gate = persistenceGate
        let expectedGeneration = gate.bump()
        let store = fileStore
        if isEmpty {
            AppSupportFileStore.performOffMain {
                gate.withFileLock {
                    guard gate.matches(expectedGeneration) else { return }
                    try? FileManager.default.removeItem(at: fileURL)
                }
            }
            if synchronous {
                AppSupportFileStore.drainPendingWrites()
            }
            return
        }
        AppSupportFileStore.performOffMain {
            guard gate.canWrite(generation: expectedGeneration) else { return }
            do {
                let encoded = try JSONEncoder().encode(snapshot)
                try gate.withFileLock {
                    guard gate.canWrite(generation: expectedGeneration) else { return }
                    try store.writeRaw(encoded)
                }
            } catch {
                SecureLogger.error("Failed to persist bridge drop dedup record: \(error)", category: .courier)
            }
        }
        if synchronous {
            AppSupportFileStore.drainPendingWrites()
        }
    }

    /// Removes any persisted dedup record and invalidates queued off-main writes.
    func scrub() {
        persistenceGate.bump()
        guard let fileURL = fileStore.fileURL else { return }
        AppSupportFileStore.drainPendingWrites()
        persistenceGate.withFileLock {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    /// Panic wipe: forget which drops we published or handled.
    func wipe() {
        scrub()
    }
}
