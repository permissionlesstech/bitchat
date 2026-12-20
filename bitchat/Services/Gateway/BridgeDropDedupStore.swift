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
    private var cache: BoundedCache<String, Date>

    var entries: [String: Date] { cache.allValues }

    init(capacity: Int, lifetime: TimeInterval, entries: [String: Date] = [:], now: Date = Date()) {
        var cache = BoundedCache<String, Date>(capacity: capacity, ttl: lifetime)
        // Insert persisted entries in chronological order so oldest age out first.
        for (id, recorded) in entries.sorted(by: { $0.value < $1.value })
        where now.timeIntervalSince(recorded) <= lifetime {
            cache.set(id, value: recorded, now: recorded, refreshOrder: true)
        }
        cache.pruneExpired(now: now)
        self.cache = cache
    }

    func contains(_ id: String, now: Date) -> Bool {
        cache.contains(id, now: now)
    }

    /// Returns false when the ID was already present (and unexpired).
    @discardableResult
    mutating func insert(_ id: String, now: Date) -> Bool {
        guard !contains(id, now: now) else { return false }
        cache.set(id, value: now, now: now, refreshOrder: true)
        return true
    }

    /// Releases a previously inserted ID so it can be re-added later (e.g. a
    /// queued drop evicted before it ever published must become retryable).
    mutating func remove(_ id: String) {
        cache.remove(id)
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
/// `Policy` decides what may stay on disk. With local history off the bridge
/// still runs, so the handled event IDs stay: without them every relaunch
/// opens our own old drops again and hands old drops to mesh peers again. The
/// sent-drop keys do not stay: the outbox that re-deposits is RAM-only then.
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
    }

    enum Policy {
        /// Stealth Mode: the bridge is off and nothing stays on disk.
        case nothing
        /// Everyday Mode with local history off.
        case handledDropsOnly
        /// Everyday Mode with local history on.
        case everything

        static func current(in defaults: UserDefaults) -> Policy {
            if PrivacyModeSettings.currentMode(in: defaults) == .stealth { return .nothing }
            return PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) ? .everything : .handledDropsOnly
        }

        func filter(_ snapshot: Snapshot) -> Snapshot {
            switch self {
            case .nothing:
                return Snapshot(publishedDropKeys: [:], seenDropEventIDs: [:])
            case .handledDropsOnly:
                return Snapshot(publishedDropKeys: [:], seenDropEventIDs: snapshot.seenDropEventIDs)
            case .everything:
                return snapshot
            }
        }
    }

    private final class PersistenceGate: @unchecked Sendable {
        private let lock = NSLock()
        private let fileLock = NSLock()
        private var generation: UInt64 = 0
        private let defaults: UserDefaults

        init(defaults: UserDefaults) {
            self.defaults = defaults
        }

        var policy: Policy { Policy.current(in: defaults) }

        var canPersist: Bool { policy != .nothing }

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
        let stored: Snapshot = persistenceGate.withFileLock {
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
        let allowed = persistenceGate.policy.filter(stored)
        if allowed.publishedDropKeys.count != stored.publishedDropKeys.count {
            // The file is from a launch with local history on.
            save(allowed, synchronous: true)
        }
        return allowed
    }

    /// Writes the part of `snapshot` that the current `Policy` allows.
    func save(_ snapshot: Snapshot, synchronous: Bool = false) {
        guard let fileURL = fileStore.fileURL else { return }
        guard persistenceGate.canPersist else {
            scrub()
            return
        }
        let gate = persistenceGate
        let allowed = gate.policy.filter(snapshot)
        let isEmpty = allowed.publishedDropKeys.isEmpty && allowed.seenDropEventIDs.isEmpty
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
                // Filter again: the mode can change while this write waits.
                let encoded = try JSONEncoder().encode(gate.policy.filter(allowed))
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
