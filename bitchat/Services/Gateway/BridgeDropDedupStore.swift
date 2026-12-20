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
///
/// The store applies `Policy` on every load and save but does not observe
/// mode changes: `BridgeCourierService` holds the live entries and saves them
/// again when the mode changes. Calls come from the main actor and writes run
/// on one serial queue, so a later save or delete always lands last.
@MainActor
final class BridgeDropDedupStore {
    struct Snapshot: Codable {
        var publishedDropKeys: [String: Date]
        var seenDropEventIDs: [String: Date]

        static let empty = Snapshot(publishedDropKeys: [:], seenDropEventIDs: [:])

        var isEmpty: Bool { publishedDropKeys.isEmpty && seenDropEventIDs.isEmpty }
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
                return .empty
            case .handledDropsOnly:
                return Snapshot(publishedDropKeys: [:], seenDropEventIDs: snapshot.seenDropEventIDs)
            case .everything:
                return snapshot
            }
        }
    }

    private let fileStore: AppSupportFileStore
    private let defaults: UserDefaults

    /// - Parameters:
    ///   - persistsToDisk: When false, leaves the store strictly in-memory.
    ///   - fileURL: Overrides the on-disk location (tests). Ignored
    ///     when `persistsToDisk` is false.
    ///   - defaults: `UserDefaults` read for the privacy mode.
    init(
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "courier",
            fileName: "bridge-drop-dedup.json",
            protection: .untilFirstUserAuthentication
        )
        self.defaults = defaults
    }

    func load() -> Snapshot {
        let policy = Policy.current(in: defaults)
        guard policy != .nothing else {
            wipe()
            return .empty
        }
        guard let stored = try? fileStore.loadJSON(Snapshot.self) else { return .empty }
        let allowed = policy.filter(stored)
        if allowed.publishedDropKeys.count != stored.publishedDropKeys.count {
            // The file is from a launch with local history on.
            save(allowed, synchronous: true)
        }
        return allowed
    }

    /// Writes the part of `snapshot` that the current `Policy` allows, or
    /// deletes the file when nothing is left.
    func save(_ snapshot: Snapshot, synchronous: Bool = false) {
        let allowed = Policy.current(in: defaults).filter(snapshot)
        do {
            try fileStore.saveJSON(allowed, isEmpty: allowed.isEmpty)
        } catch {
            SecureLogger.error("Failed to persist bridge drop dedup record: \(error)", category: .courier)
        }
        if synchronous {
            fileStore.drainPendingWrites()
        }
    }

    /// Panic wipe: forget which drops we published or handled.
    func wipe() {
        fileStore.removeIgnoringErrors()
    }
}
