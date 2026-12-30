//
// RegistrationStore.swift
// PushGatewayCore
//
// Zero-knowledge registry mapping Nostr x-only pubkeys to APNs device tokens,
// with LWW tombstones and bounded LRU event-ID deduplication.
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Dispatch
import Foundation

public final class RegistrationStore: @unchecked Sendable {
    public static let defaultRegistrationTTL: TimeInterval = 30 * 24 * 60 * 60
    /// Retain seen kind-1059 event IDs for 72 hours (comfortably longer than
    /// `RelayWatcher.maxGiftWrapLookbackSeconds` of 54 hours) so restarts and
    /// multi-region failovers never re-push already delivered DMs.
    public static let defaultSeenEventTTL: TimeInterval = 3 * 24 * 60 * 60
    public static let defaultMaxPubkeys = 50_000
    public static let defaultMaxPubkeysPerDeviceToken = 8
    public static let defaultMaxTombstones = 50_000
    public static let defaultPersistDebounceInterval: TimeInterval = 2.0
    public static let defaultSyncPageLimit = 1_000
    public static let maxSyncPageLimit = 2_000
    public static let defaultMaxSyncPageBytes = 1_500_000
    internal static let fullPruneMaxIntervalSeconds: TimeInterval = 300.0

    /// Lazy binary min-heap keyed by `Date` for O(log N) oldest eviction and O(1) non-expired checks.
    internal struct TimestampMinHeap {
        struct Entry {
            let timestamp: Date
            let key: String
        }

        private var elements: [Entry] = []

        var count: Int { elements.count }
        var minEntry: Entry? { elements.first }

        mutating func push(key: String, timestamp: Date) {
            elements.append(Entry(timestamp: timestamp, key: key))
            siftUp(elements.count - 1)
        }

        mutating func popMin() -> Entry? {
            guard !elements.isEmpty else { return nil }
            if elements.count == 1 {
                return elements.removeLast()
            }
            let first = elements[0]
            elements[0] = elements.removeLast()
            siftDown(0)
            return first
        }

        mutating func rebuild(from map: [String: Date]) {
            elements.removeAll(keepingCapacity: true)
            elements.reserveCapacity(map.count)
            for (key, ts) in map {
                elements.append(Entry(timestamp: ts, key: key))
            }
            if elements.count > 1 {
                for idx in stride(from: (elements.count / 2) - 1, through: 0, by: -1) {
                    siftDown(idx)
                }
            }
        }

        private mutating func siftUp(_ startIndex: Int) {
            var child = startIndex
            while child > 0 {
                let parent = (child - 1) / 2
                if elements[child].timestamp < elements[parent].timestamp {
                    elements.swapAt(child, parent)
                    child = parent
                } else {
                    break
                }
            }
        }

        private mutating func siftDown(_ startIndex: Int) {
            var parent = startIndex
            let n = elements.count
            while true {
                let left = 2 * parent + 1
                let right = left + 1
                var smallest = parent
                if left < n && elements[left].timestamp < elements[smallest].timestamp {
                    smallest = left
                }
                if right < n && elements[right].timestamp < elements[smallest].timestamp {
                    smallest = right
                }
                if smallest == parent { break }
                elements.swapAt(parent, smallest)
                parent = smallest
            }
        }
    }

    internal enum LegacyWALRecord: Decodable {
        case upsertDevice(pubkey: String, device: DeviceRegistration)
        case seenEvent(key: String, seenAt: Date)
        case tombstone(pairKey: String, deletedAt: Date)
    }

    internal enum PersistAction {
        case none
        case checkpointOnly
        case incremental(SQLitePendingMutations, markMigratedLegacy: Bool)
        case fullSync(SQLiteFullSnapshot, markMigratedLegacy: Bool)
    }

    internal struct DurableUnmatchedTombstones: Decodable {
        let unmatchedTombstones: [String: Date]?
    }

    internal enum MergeDeviceResult {
        case unchanged
        case merged
        case promotedTombstone
        case capacityRejected
    }

    public struct MergeOutcome: Equatable, Sendable {
        public let pubkeySetChanged: Bool
        public let capacityRejected: Bool

        public init(pubkeySetChanged: Bool, capacityRejected: Bool) {
            self.pubkeySetChanged = pubkeySetChanged
            self.capacityRejected = capacityRejected
        }
    }

    public struct RemoteRegisterOutcome: Equatable, Sendable {
        public let pubkeySetChanged: Bool
        public let capacityRejected: Bool

        public init(pubkeySetChanged: Bool, capacityRejected: Bool) {
            self.pubkeySetChanged = pubkeySetChanged
            self.capacityRejected = capacityRejected
        }
    }

    internal let lock = NSLock()
    internal let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.store-io")
    internal let persistenceURL: URL?
    internal let databaseURL: URL?
    internal let legacyJSONURL: URL?
    internal let legacyWALURL: URL?
    internal var sqliteBacking: SQLiteRegistrationBacking?
    internal var seenEventHMACKeyData: Data?
    internal var seenEventHMACKey: SymmetricKey?
    internal let persistDebounceInterval: TimeInterval
    public let registrationTTL: TimeInterval
    public let seenEventTTL: TimeInterval
    public let maxPubkeys: Int
    public let replicationMaxPubkeys: Int
    public let maxTombstones: Int
    internal let fullPruneMinIntervalSeconds: TimeInterval
    internal let clock: @Sendable () -> Date
    internal var devicesByPubkey: [String: [DeviceRegistration]] = [:]
    /// Incremental reverse index from `tombstoneKey(pubkey, token)` to `(pubkey, token)`
    /// so merging unknown remote tombstones never re-hashes the entire device table.
    internal var deviceOwnerByTombstoneKey: [String: (pubkey: String, token: String)] = [:]
    /// Lazy min-heap over live devices keyed by `tombstoneKey(pubkey, token)` -> `updatedAt`
    /// so `pruneLockedDetailed` exits in O(1) when no devices are expired.
    internal var deviceOrderHeap = TimestampMinHeap()
    internal var tombstones: [String: Date] = [:]
    internal var verifiedTombstones: Set<String> = []
    internal var tombstoneOrderHeap = TimestampMinHeap()
    internal var unmatchedTombstoneOrderHeap = TimestampMinHeap()
    internal var verifiedTombstoneOrderHeap = TimestampMinHeap()
    internal var seenEventTimestamps: [String: Date] = [:]
    internal var seenKeysByEventID: [String: Set<String>] = [:]
    internal var seenOrderHeap = TimestampMinHeap()
    /// Persisted one-way HMAC-SHA256 seen event hashes loaded from SQLite on restart.
    /// Kept separate from replicable `seenEventTimestamps` so restarts retain full local
    /// deduplication without storing plaintext kind-1059 event IDs on disk or leaking
    /// per-database HMAC hashes to cluster peers.
    internal var persistedSeenHashes: [String: Date] = [:]
    internal var persistedBaseHashByEventHash: [String: String] = [:]
    internal var persistedSeenByBaseHash: [String: Set<String>] = [:]
    internal var persistedSeenOrderHeap = TimestampMinHeap()
    internal var inFlightDeliveries: [String: Date] = [:]
    internal var inFlightKeysByEventID: [String: Set<String>] = [:]
    internal var inFlightOrderHeap = TimestampMinHeap()
    internal var pubkeySetGeneration: UInt64 = 1
    internal var devicesStateGeneration: UInt64 = 1
    internal var tombstonesStateGeneration: UInt64 = 1
    internal var seenEventsStateGeneration: UInt64 = 1
    internal var devicesDigestAcc = MultisetHash256()
    internal var tombstonesDigestAcc = MultisetHash256()
    internal var seenEventsDigestAcc = MultisetHash256()
    internal var cachedDevicesDigest: (gen: UInt64, digest: String)?
    internal var cachedTombstonesDigest: (gen: UInt64, digest: String)?
    internal var cachedSeenEventsDigest: (gen: UInt64, digest: String)?
    internal var cachedSortedDeviceKeys: (gen: UInt64, keys: [String])?
    internal var cachedSortedTombstoneKeys: (gen: UInt64, keys: [String])?
    internal var cachedSortedSeenKeys: (gen: UInt64, keys: [String])?
    internal var lastPruneAt: Date?
    internal var isLoading = false
    internal var isDirty = false
    internal var needsFullSync = false
    internal var pendingMutations = SQLitePendingMutations()
    internal var hasUncheckpointedWrites = false
    internal var pendingLegacyCleanup = false
    internal var scheduledPersistWorkItem: DispatchWorkItem?
    internal var scheduledPersistIsUnmatchedOnly = false
    internal static let unmatchedPersistDebounceSeconds: TimeInterval = 5
    internal var completedDiskWrites = 0
    internal static let maxSeenEvents = 8192
    internal static let maxDevicesPerPubkey = 8
    internal let maxPubkeysPerDeviceToken: Int
    internal static let inFlightDeliveryTTL: TimeInterval = 60

    /// Resolves the SQLite database path corresponding to a configured `persistenceURL`
    /// (e.g., `/data/registrations.json` -> `/data/registrations.sqlite`, while `.sqlite`/`.db`
    /// paths are used directly).
    public static func databaseURL(for persistenceURL: URL) -> URL {
        SQLiteRegistrationBacking.databaseURL(for: persistenceURL)
    }

    public init(
        persistenceURL: URL? = nil,
        registrationTTL: TimeInterval = defaultRegistrationTTL,
        seenEventTTL: TimeInterval = defaultSeenEventTTL,
        maxPubkeys: Int = defaultMaxPubkeys,
        maxPubkeysPerDeviceToken: Int = defaultMaxPubkeysPerDeviceToken,
        replicationHeadroom: Int? = nil,
        maxTombstones: Int = defaultMaxTombstones,
        persistDebounceInterval: TimeInterval = defaultPersistDebounceInterval,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.persistenceURL = persistenceURL
        self.databaseURL = persistenceURL.map { SQLiteRegistrationBacking.databaseURL(for: $0) }
        let legacyJSON = persistenceURL.map { SQLiteRegistrationBacking.legacyJSONURL(for: $0) }
        self.legacyJSONURL = legacyJSON
        self.legacyWALURL = legacyJSON.map { SQLiteRegistrationBacking.legacyWALURL(for: $0) }
        self.persistDebounceInterval = max(0.01, persistDebounceInterval)
        let clampedRegTTL = max(60, registrationTTL)
        let clampedSeenTTL = max(60, seenEventTTL)
        self.registrationTTL = clampedRegTTL
        self.seenEventTTL = clampedSeenTTL
        let clampedMaxPubkeys = max(1, maxPubkeys)
        self.maxPubkeys = clampedMaxPubkeys
        self.maxPubkeysPerDeviceToken = max(1, maxPubkeysPerDeviceToken)
        let resolvedHeadroom: Int
        if let replicationHeadroom {
            resolvedHeadroom = max(0, replicationHeadroom)
        } else {
            resolvedHeadroom = clampedMaxPubkeys >= 32 ? max(16, clampedMaxPubkeys / 20) : 0
        }
        self.replicationMaxPubkeys = clampedMaxPubkeys + resolvedHeadroom
        self.maxTombstones = max(1, maxTombstones)
        self.fullPruneMinIntervalSeconds = min(
            Self.fullPruneMaxIntervalSeconds,
            max(1.0, min(clampedRegTTL, clampedSeenTTL) / 2.0)
        )
        self.clock = now
        load()
    }

    deinit {
        scheduledPersistWorkItem?.cancel()
    }

    internal var diskWriteCount: Int {
        lock.withLock { completedDiskWrites }
    }

    internal var sqliteDatabaseURL: URL? {
        databaseURL
    }

    internal func sqliteDiagnosticsForTesting() -> SQLiteDiagnostics? {
        guard databaseURL != nil else { return nil }
        return ioQueue.sync {
            try? self.sqliteBacking?.diagnostics()
        }
    }

    internal func sqliteTombstoneVerifiedForTesting(pairKey: String) -> Bool? {
        guard databaseURL != nil else { return nil }
        return ioQueue.sync {
            try? self.sqliteBacking?.tombstoneVerifiedFlag(forPairKey: pairKey)
        }
    }

    internal func currentTime() -> Date {
        clock()
    }

    /// Synchronously flushes any pending coalesced SQLite mutations to disk outside `lock`,
    /// waits for any in-flight background write to finish, and truncates the SQLite WAL cleanly.
    /// Call on graceful shutdown and in tests.
    public func flush() {
        guard databaseURL != nil else { return }
        let pendingItem: DispatchWorkItem? = lock.withLock {
            let item = scheduledPersistWorkItem
            scheduledPersistWorkItem = nil
            return item
        }
        pendingItem?.cancel()
        ioQueue.sync {
            self.writeChangesToDiskIfDirty(forceCheckpoint: true)
        }
    }

    public func canAcceptRegistration(forPubkeyHex pubkeyHex: String, now: Date? = nil) -> Bool {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: false)
            if devicesByPubkey[key]?.isEmpty == false || devicesByPubkey.count < maxPubkeys {
                return true
            }
            // Prune-before-reject when at capacity so expired entries free space immediately.
            _ = pruneLockedDetailed(at: current, persistIfChanged: false)
            return devicesByPubkey[key]?.isEmpty == false || devicesByPubkey.count < maxPubkeys
        }
    }

    public func hasPubkey(_ pubkeyHex: String, now: Date? = nil) -> Bool {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneSinglePubkeyLocked(key, at: current)
            return devicesByPubkey[key]?.isEmpty == false
        }
    }

    public enum RegisterResult: Equatable, Sendable {
        case registered(isNewPubkey: Bool, device: DeviceRegistration)
        case capacityReached
        case tokenLimitReached
        case unregisteredSince
    }

    /// The time of the last unregister of this pair, while the store still knows it.
    internal func lastUnregister(ofPubkeyHex pubkeyHex: String, token: String) -> Date? {
        let pairKey = Self.tombstoneKey(pubkeyHex: pubkeyHex, token: token)
        return lock.withLock { tombstones[pairKey] }
    }

    /// Answers `.unregisteredSince` if this pair has an unregister newer than
    /// `lastKnownUnregister`. A caller that waits before it stores a device needs this,
    /// because the user can turn push off during the wait.
    public func registerChecked(
        pubkeyHex: String,
        device: DeviceRegistration,
        now: Date? = nil,
        lastKnownUnregister: Date = .distantFuture
    ) -> RegisterResult {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            if let deletedAt = tombstones[Self.tombstoneKey(pubkeyHex: key, token: device.token)],
               deletedAt > lastKnownUnregister {
                return .unregisteredSince
            }
            _ = pruneIfDueLocked(at: current, persistIfChanged: false)
            _ = pruneSinglePubkeyLocked(key, at: current)
            var existed = devicesByPubkey[key]?.isEmpty == false
            if !existed && devicesByPubkey.count >= maxPubkeys {
                // Prune-before-reject at capacity so expired registrations cannot block new users.
                _ = pruneLockedDetailed(at: current, persistIfChanged: false)
                existed = devicesByPubkey[key]?.isEmpty == false
            }
            guard existed || devicesByPubkey.count < maxPubkeys else {
                return .capacityReached
            }
            // The limit counts every pubkey that takes the token, also a pubkey that is
            // already registered and adds it as a further device.
            let holdsToken = devicesByPubkey[key]?.contains(where: {
                $0.token.caseInsensitiveCompare(device.token) == .orderedSame
            }) ?? false
            if !holdsToken {
                let normalizedToken = device.token.lowercased()
                var distinctPubkeysForToken = 0
                for (existingPubkey, existingDevices) in devicesByPubkey where existingPubkey != key {
                    if existingDevices.contains(where: { $0.token.lowercased() == normalizedToken }) {
                        distinctPubkeysForToken += 1
                        if distinctPubkeysForToken >= maxPubkeysPerDeviceToken {
                            return .tokenLimitReached
                        }
                    }
                }
            }
            let pairKey = Self.tombstoneKey(pubkeyHex: key, token: device.token)

            // Ensure a local re-registration always strictly beats any prior local tombstone.
            let effectiveUpdatedAt: Date
            if let deletedAt = tombstones[pairKey], deletedAt >= device.updatedAt {
                effectiveUpdatedAt = deletedAt.addingTimeInterval(0.001)
            } else {
                effectiveUpdatedAt = device.updatedAt
            }
            removeTombstoneLocked(key: pairKey)

            let effectiveDevice = DeviceRegistration(
                token: device.token,
                platform: device.platform,
                bundleID: device.bundleID,
                sandbox: device.sandbox,
                silentOnly: device.silentOnly,
                updatedAt: effectiveUpdatedAt
            )
            upsertDeviceLocked(pubkeyHex: key, device: effectiveDevice, maxCapacity: maxPubkeys)
            if !existed {
                pubkeySetGeneration &+= 1
            }
            persistLocked()
            return .registered(isNewPubkey: !existed, device: effectiveDevice)
        }
    }

    @discardableResult
    public func register(pubkeyHex: String, device: DeviceRegistration, now: Date? = nil) -> Bool {
        switch registerChecked(pubkeyHex: pubkeyHex, device: device, now: now) {
        case .registered(let isNewPubkey, _):
            return isNewPubkey
        case .capacityReached, .tokenLimitReached, .unregisteredSince:
            return false
        }
    }

    /// Removes the registration of `token` for `pubkeyHex` and returns true if there was one.
    /// Finding it and removing it are one step, so of several callers for one registration
    /// only one gets true. With `onlyIfHeld` a pair this machine does not hold is left as
    /// it is; otherwise its tombstone is written or renewed.
    @discardableResult
    public func unregister(pubkeyHex: String, token: String, onlyIfHeld: Bool = false, now: Date? = nil) -> Bool {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: false)
            _ = pruneSinglePubkeyLocked(key, at: current)
            let pairKey = Self.tombstoneKey(pubkeyHex: key, token: token)

            var removed = false
            if var list = devicesByPubkey[key] {
                let before = list.count
                var remaining: [DeviceRegistration] = []
                remaining.reserveCapacity(list.count)
                for item in list {
                    if item.token.caseInsensitiveCompare(token) == .orderedSame {
                        devicesDigestAcc.subtract(Self.deviceDigestEntry(pubkeyHex: key, device: item))
                        deviceOwnerByTombstoneKey.removeValue(forKey: Self.tombstoneKey(pubkeyHex: key, token: item.token))
                        recordDeleteDeviceLocked(pubkey: key, token: item.token)
                    } else {
                        remaining.append(item)
                    }
                }
                list = remaining
                removed = list.count != before
                if removed {
                    if list.isEmpty {
                        devicesByPubkey.removeValue(forKey: key)
                        devicesStateGeneration &+= 1
                        pubkeySetGeneration &+= 1
                    } else {
                        devicesByPubkey[key] = list
                        devicesStateGeneration &+= 1
                    }
                }
            }

            if removed {
                let updatedDeletedAt = max(current, tombstones[pairKey] ?? current)
                setTombstoneLocked(key: pairKey, deletedAt: updatedDeletedAt, verified: true)
                _ = trimTombstonesLocked()
                persistLocked()
                return true
            }
            guard !onlyIfHeld else { return false }

            if let existingTombstone = tombstones[pairKey] {
                if current > existingTombstone {
                    let isVerified = verifiedTombstones.contains(pairKey)
                    setTombstoneLocked(key: pairKey, deletedAt: current, verified: isVerified)
                    persistLocked(unmatchedOnly: !isVerified)
                }
            } else if verifiedTombstones.count < maxTombstones {
                setTombstoneLocked(key: pairKey, deletedAt: current, verified: false)
                _ = trimTombstonesLocked()
                if tombstones[pairKey] != nil {
                    persistLocked(unmatchedOnly: true)
                }
            }
            return false
        }
    }


    /// Removes all registrations and tombstones whose timestamp has exceeded `registrationTTL`.
    /// Returns the number of expired device registrations removed.
    @discardableResult
    public func pruneExpired(now: Date? = nil) -> Int {
        let current = now ?? clock()
        return lock.withLock {
            pruneLockedDetailed(at: current, persistIfChanged: true).removedDevices
        }
    }

    public func devices(forPubkeyHex pubkeyHex: String, now: Date? = nil) -> [DeviceRegistration] {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)
            if pruneSinglePubkeyLocked(key, at: current) {
                persistLocked()
            }
            return devicesByPubkey[key] ?? []
        }
    }

    public var pubkeyGeneration: UInt64 {
        lock.withLock { pubkeySetGeneration }
    }

    internal func currentPubkeyGenerationWithPruneIfDue(now: Date? = nil) -> UInt64 {
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)
            return pubkeySetGeneration
        }
    }

    /// Returns registered pubkeys without sorting + current `pubkeyGeneration` in a single lock pass.
    public func unsortedRegisteredPubkeys(now: Date? = nil) -> (pubkeys: [String], generation: UInt64) {
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)
            return (Array(devicesByPubkey.keys), pubkeySetGeneration)
        }
    }

    /// Returns sorted registered pubkeys along with the exact `pubkeyGeneration` captured
    /// under the same lock acquisition (preventing TOCTOU generation drift under concurrent writes).
    internal func sortedRegisteredPubkeysWithGeneration(now: Date? = nil) -> (pubkeys: [String], generation: UInt64) {
        let current = now ?? clock()
        let captured: (gen: UInt64, cached: [String]?, raw: [String]?) = lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)
            if let cached = cachedSortedDeviceKeys, cached.gen == pubkeySetGeneration {
                return (pubkeySetGeneration, cached.keys, nil)
            }
            return (pubkeySetGeneration, nil, Array(devicesByPubkey.keys))
        }
        if let cached = captured.cached {
            return (cached, captured.gen)
        }
        let sorted = (captured.raw ?? []).sorted()
        lock.withLock {
            if pubkeySetGeneration == captured.gen {
                cachedSortedDeviceKeys = (gen: captured.gen, keys: sorted)
            }
        }
        return (sorted, captured.gen)
    }

    public var allRegisteredPubkeys: [String] {
        sortedRegisteredPubkeysWithGeneration().pubkeys
    }

    public var pubkeyCount: Int {
        let current = clock()
        return lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)
            return devicesByPubkey.count
        }
    }

    /// Marks a hashed device part in a delivery key. APNs tokens are hex, so a
    /// stored key without this mark still holds a plain-text token.
    internal static let hashedDeviceMark = "sha256-"

    /// SHA-256 over a fixed label and the parts. Every input holds an APNs device
    /// token, which nobody can guess, so no secret key is needed.
    internal static func digest(_ label: String, _ parts: String...) -> String {
        let input = (["bitchat-push-gateway", label] + parts).joined(separator: "\n")
        return NIP98Verifier.lowercaseHex(SHA256.hash(data: Data(input.utf8)))
    }

    /// Canonical per-device delivery dedup key. The event ID stays readable for
    /// the event index; the device token is only stored as a digest.
    public static func deliveryKey(eventID: String, deviceToken: String) -> String {
        let event = eventID.lowercased()
        return "\(event):\(hashedDeviceMark)\(digest("delivery", event, deviceToken.lowercased()))"
    }

    /// Converts an old `eventID:token` marker. Other markers pass through.
    internal static func hashedSeenKey(_ storedKey: String) -> String {
        guard let colon = storedKey.lastIndex(of: ":") else { return storedKey }
        let device = storedKey[storedKey.index(after: colon)...]
        guard !device.hasPrefix(hashedDeviceMark) else { return storedKey }
        return deliveryKey(eventID: String(storedKey[..<colon]), deviceToken: String(device))
    }

    internal static func baseEventID(fromSeenKey key: String) -> String {
        if let colon = key.lastIndex(of: ":") {
            return String(key[..<colon]).lowercased()
        }
        return key.lowercased()
    }

    internal func setTombstoneLocked(key: String, deletedAt: Date, verified: Bool) {
        let wasVerified = verifiedTombstones.contains(key)
        if verified {
            verifiedTombstones.insert(key)
        }
        let finalVerified = verified || wasVerified
        if let existing = tombstones[key] {
            if existing == deletedAt {
                if verified && !wasVerified {
                    verifiedTombstoneOrderHeap.push(key: key, timestamp: deletedAt)
                    recordUpsertTombstoneLocked(pairKey: key, deletedAt: deletedAt, verified: true)
                }
                return
            }
            tombstonesDigestAcc.subtract(Self.tombstoneDigestEntry(pairKey: key, deletedAt: existing))
        }
        tombstones[key] = deletedAt
        tombstonesDigestAcc.add(Self.tombstoneDigestEntry(pairKey: key, deletedAt: deletedAt))
        tombstoneOrderHeap.push(key: key, timestamp: deletedAt)
        if finalVerified {
            verifiedTombstoneOrderHeap.push(key: key, timestamp: deletedAt)
        } else {
            unmatchedTombstoneOrderHeap.push(key: key, timestamp: deletedAt)
        }
        tombstonesStateGeneration &+= 1
        recordUpsertTombstoneLocked(pairKey: key, deletedAt: deletedAt, verified: finalVerified)
    }

    internal func rebuildTombstoneHeapsLocked() {
        tombstoneOrderHeap.rebuild(from: tombstones)
        var verifiedMap: [String: Date] = [:]
        var unmatchedMap: [String: Date] = [:]
        verifiedMap.reserveCapacity(verifiedTombstones.count)
        for (k, v) in tombstones {
            if verifiedTombstones.contains(k) {
                verifiedMap[k] = v
            } else {
                unmatchedMap[k] = v
            }
        }
        verifiedTombstoneOrderHeap.rebuild(from: verifiedMap)
        unmatchedTombstoneOrderHeap.rebuild(from: unmatchedMap)
    }

    internal func removeTombstoneLocked(key: String) {
        verifiedTombstones.remove(key)
        if let removed = tombstones.removeValue(forKey: key) {
            tombstonesDigestAcc.subtract(Self.tombstoneDigestEntry(pairKey: key, deletedAt: removed))
            tombstonesStateGeneration &+= 1
            recordDeleteTombstoneLocked(pairKey: key)
        }
    }

    internal func seenEventHashesLocked(for key: String) -> (eventHash: String, baseEventHash: String)? {
        guard let hmacKey = seenEventHMACKey else { return nil }
        let normalizedKey = key.lowercased()
        let base = Self.baseEventID(fromSeenKey: normalizedKey)
        return (
            eventHash: SQLiteRegistrationBacking.hmacSeenKey(normalizedKey, using: hmacKey),
            baseEventHash: SQLiteRegistrationBacking.hmacBaseEventID(base, using: hmacKey)
        )
    }

    internal func totalSeenCountLocked() -> Int {
        seenEventTimestamps.count + persistedSeenHashes.count
    }

    internal func insertPersistedSeenHashLocked(
        eventHash: String,
        baseEventHash: String,
        seenAt: Date
    ) {
        if let existing = persistedSeenHashes[eventHash], existing >= seenAt {
            return
        }
        persistedSeenHashes[eventHash] = seenAt
        persistedBaseHashByEventHash[eventHash] = baseEventHash
        persistedSeenByBaseHash[baseEventHash, default: []].insert(eventHash)
        persistedSeenOrderHeap.push(key: eventHash, timestamp: seenAt)
    }

    internal func removePersistedSeenHashLocked(_ eventHash: String, recordPersistence: Bool = true) {
        guard persistedSeenHashes.removeValue(forKey: eventHash) != nil else { return }
        if let baseHash = persistedBaseHashByEventHash.removeValue(forKey: eventHash),
           var set = persistedSeenByBaseHash[baseHash] {
            set.remove(eventHash)
            if set.isEmpty {
                persistedSeenByBaseHash.removeValue(forKey: baseHash)
            } else {
                persistedSeenByBaseHash[baseHash] = set
            }
        }
        if recordPersistence {
            recordDeleteSeenEventLocked(eventHash: eventHash)
        }
    }

    internal func insertSeenKeyLocked(_ key: String, at timestamp: Date, recordPersistence: Bool = true) {
        if let existing = seenEventTimestamps[key] {
            if existing == timestamp { return }
            seenEventsDigestAcc.subtract(Self.seenEventDigestEntry(seenKey: key, seenAt: existing))
        }
        seenEventTimestamps[key] = timestamp
        seenEventsDigestAcc.add(Self.seenEventDigestEntry(seenKey: key, seenAt: timestamp))
        seenKeysByEventID[Self.baseEventID(fromSeenKey: key), default: []].insert(key)
        seenOrderHeap.push(key: key, timestamp: timestamp)
        seenEventsStateGeneration &+= 1
        if let hashes = seenEventHashesLocked(for: key) {
            if persistedSeenHashes[hashes.eventHash] != nil {
                removePersistedSeenHashLocked(hashes.eventHash, recordPersistence: false)
            }
            if recordPersistence {
                recordUpsertSeenEventLocked(
                    eventHash: hashes.eventHash,
                    baseEventHash: hashes.baseEventHash,
                    seenAt: timestamp
                )
            }
        }
    }

    internal func removeSeenKeyLocked(_ key: String, recordPersistence: Bool = true) {
        if let removed = seenEventTimestamps.removeValue(forKey: key) {
            seenEventsDigestAcc.subtract(Self.seenEventDigestEntry(seenKey: key, seenAt: removed))
            seenEventsStateGeneration &+= 1
            if recordPersistence, let hashes = seenEventHashesLocked(for: key) {
                recordDeleteSeenEventLocked(eventHash: hashes.eventHash)
            }
        }
        let base = Self.baseEventID(fromSeenKey: key)
        if var set = seenKeysByEventID[base] {
            set.remove(key)
            if set.isEmpty {
                seenKeysByEventID.removeValue(forKey: base)
            } else {
                seenKeysByEventID[base] = set
            }
        }
    }

    internal func oldestLiveInMemorySeenTimestampLocked() -> Date? {
        while let top = seenOrderHeap.minEntry {
            if let currentTS = seenEventTimestamps[top.key], currentTS == top.timestamp {
                return top.timestamp
            }
            _ = seenOrderHeap.popMin()
        }
        guard !seenEventTimestamps.isEmpty else { return nil }
        seenOrderHeap.rebuild(from: seenEventTimestamps)
        return seenOrderHeap.minEntry?.timestamp
    }

    internal func oldestLivePersistedSeenTimestampLocked() -> Date? {
        while let top = persistedSeenOrderHeap.minEntry {
            if let currentTS = persistedSeenHashes[top.key], currentTS == top.timestamp {
                return top.timestamp
            }
            _ = persistedSeenOrderHeap.popMin()
        }
        guard !persistedSeenHashes.isEmpty else { return nil }
        persistedSeenOrderHeap.rebuild(from: persistedSeenHashes)
        return persistedSeenOrderHeap.minEntry?.timestamp
    }

    internal func oldestLiveSeenTimestampLocked() -> Date? {
        let memOldest = oldestLiveInMemorySeenTimestampLocked()
        let diskOldest = oldestLivePersistedSeenTimestampLocked()
        switch (memOldest, diskOldest) {
        case (.some(let a), .some(let b)):
            return min(a, b)
        case (.some(let a), .none):
            return a
        case (.none, .some(let b)):
            return b
        case (.none, .none):
            return nil
        }
    }

    internal func rebuildSeenIndexLocked() {
        var rebuilt: [String: Set<String>] = [:]
        rebuilt.reserveCapacity(seenEventTimestamps.count)
        for key in seenEventTimestamps.keys {
            rebuilt[Self.baseEventID(fromSeenKey: key), default: []].insert(key)
        }
        seenKeysByEventID = rebuilt
        seenOrderHeap.rebuild(from: seenEventTimestamps)
        persistedSeenOrderHeap.rebuild(from: persistedSeenHashes)
    }

    internal func rebuildDeviceIndexesLocked() {
        var rebuiltOwners: [String: (pubkey: String, token: String)] = [:]
        var heapTimestamps: [String: Date] = [:]
        rebuiltOwners.reserveCapacity(devicesByPubkey.count)
        heapTimestamps.reserveCapacity(devicesByPubkey.count)
        for (pubkey, devices) in devicesByPubkey {
            for device in devices {
                let pairKey = Self.tombstoneKey(pubkeyHex: pubkey, token: device.token)
                rebuiltOwners[pairKey] = (pubkey, device.token)
                heapTimestamps[pairKey] = device.updatedAt
            }
        }
        deviceOwnerByTombstoneKey = rebuiltOwners
        deviceOrderHeap.rebuild(from: heapTimestamps)
    }

    internal func rebuildDeviceOrderHeapLocked() {
        var heapTimestamps: [String: Date] = [:]
        heapTimestamps.reserveCapacity(deviceOwnerByTombstoneKey.count)
        for (pubkey, devices) in devicesByPubkey {
            for device in devices {
                heapTimestamps[Self.tombstoneKey(pubkeyHex: pubkey, token: device.token)] = device.updatedAt
            }
        }
        deviceOrderHeap.rebuild(from: heapTimestamps)
    }

    internal func rebuildDigestAccumulatorsLocked() {
        var devAcc = MultisetHash256()
        for (pubkey, list) in devicesByPubkey {
            for d in list {
                devAcc.add(Self.deviceDigestEntry(pubkeyHex: pubkey, device: d))
            }
        }
        devicesDigestAcc = devAcc

        var tombAcc = MultisetHash256()
        for (pairKey, deletedAt) in tombstones {
            tombAcc.add(Self.tombstoneDigestEntry(pairKey: pairKey, deletedAt: deletedAt))
        }
        tombstonesDigestAcc = tombAcc

        var seenAcc = MultisetHash256()
        for (seenKey, seenAt) in seenEventTimestamps {
            seenAcc.add(Self.seenEventDigestEntry(seenKey: seenKey, seenAt: seenAt))
        }
        seenEventsDigestAcc = seenAcc
    }

    internal func insertInFlightKeyLocked(_ key: String, at timestamp: Date) {
        inFlightDeliveries[key] = timestamp
        inFlightKeysByEventID[Self.baseEventID(fromSeenKey: key), default: []].insert(key)
        inFlightOrderHeap.push(key: key, timestamp: timestamp)
    }

    internal func removeInFlightKeyLocked(_ key: String) {
        inFlightDeliveries.removeValue(forKey: key)
        let base = Self.baseEventID(fromSeenKey: key)
        if var set = inFlightKeysByEventID[base] {
            set.remove(key)
            if set.isEmpty {
                inFlightKeysByEventID.removeValue(forKey: base)
            } else {
                inFlightKeysByEventID[base] = set
            }
        }
    }

    internal func isInFlightExpired(_ startedAt: Date, at date: Date) -> Bool {
        date.timeIntervalSince(startedAt) >= Self.inFlightDeliveryTTL
    }

    internal func pruneInFlightLocked(at date: Date) {
        while let top = inFlightOrderHeap.minEntry {
            guard let currentTS = inFlightDeliveries[top.key], currentTS == top.timestamp else {
                _ = inFlightOrderHeap.popMin()
                continue
            }
            guard isInFlightExpired(top.timestamp, at: date) else {
                break
            }
            _ = inFlightOrderHeap.popMin()
            removeInFlightKeyLocked(top.key)
        }
        while inFlightDeliveries.count > Self.maxSeenEvents {
            if let entry = inFlightOrderHeap.popMin() {
                if inFlightDeliveries[entry.key] == entry.timestamp {
                    removeInFlightKeyLocked(entry.key)
                }
            } else {
                inFlightOrderHeap.rebuild(from: inFlightDeliveries)
                guard let entry = inFlightOrderHeap.popMin() else { break }
                if inFlightDeliveries[entry.key] == entry.timestamp {
                    removeInFlightKeyLocked(entry.key)
                }
            }
        }
        if inFlightOrderHeap.count > max(Self.maxSeenEvents * 2, inFlightDeliveries.count * 2 + 128) {
            inFlightOrderHeap.rebuild(from: inFlightDeliveries)
        }
    }

    internal func hasUnexpiredDeliveredLocked(eventID cleanEvent: String, deviceToken cleanToken: String, at current: Date) -> Bool {
        let pairKey = Self.deliveryKey(eventID: cleanEvent, deviceToken: cleanToken)
        if let deliveredAt = seenEventTimestamps[pairKey] {
            if !isSeenEventExpired(deliveredAt, at: current) {
                return true
            }
            removeSeenKeyLocked(pairKey)
        }
        // Honor legacy/global event markers written via `markEventSeenIfNew`.
        for globalCandidate in [cleanEvent, cleanEvent.lowercased()] {
            if let globalSeenAt = seenEventTimestamps[globalCandidate] {
                if !isSeenEventExpired(globalSeenAt, at: current) {
                    return true
                }
                removeSeenKeyLocked(globalCandidate)
            }
        }
        if let hmacKey = seenEventHMACKey {
            let pairHash = SQLiteRegistrationBacking.hmacSeenKey(pairKey.lowercased(), using: hmacKey)
            if let deliveredAt = persistedSeenHashes[pairHash] {
                if !isSeenEventExpired(deliveredAt, at: current) {
                    return true
                }
                removePersistedSeenHashLocked(pairHash)
            }
            let globalHash = SQLiteRegistrationBacking.hmacSeenKey(cleanEvent.lowercased(), using: hmacKey)
            if let globalSeenAt = persistedSeenHashes[globalHash] {
                if !isSeenEventExpired(globalSeenAt, at: current) {
                    return true
                }
                removePersistedSeenHashLocked(globalHash)
            }
        }
        return false
    }

    /// Atomically claims in-flight delivery for `(eventID, deviceToken)` when the pair
    /// has neither been permanently delivered within `seenEventTTL` nor has an active
    /// in-flight attempt. Returns `false` if already delivered or currently in flight.
    public func tryBeginDelivery(eventID: String, deviceToken: String, now: Date? = nil) -> Bool {
        let cleanEvent = eventID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = deviceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEvent.isEmpty, !cleanToken.isEmpty else { return false }
        let current = now ?? clock()
        let pairKey = Self.deliveryKey(eventID: cleanEvent, deviceToken: cleanToken)
        return lock.withLock {
            pruneInFlightLocked(at: current)
            guard !hasUnexpiredDeliveredLocked(eventID: cleanEvent, deviceToken: cleanToken, at: current) else {
                return false
            }
            if let startedAt = inFlightDeliveries[pairKey], !isInFlightExpired(startedAt, at: current) {
                return false
            }
            insertInFlightKeyLocked(pairKey, at: current)
            return true
        }
    }

    /// Permanently marks `(eventID, deviceToken)` as delivered (bounded by `seenEventTTL`
    /// and `maxSeenEvents`, persisted across restarts, and replicated via cluster snapshots),
    /// clearing any in-flight marker for that pair.
    public func markDelivered(eventID: String, deviceToken: String, now: Date? = nil) {
        let cleanEvent = eventID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = deviceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEvent.isEmpty, !cleanToken.isEmpty else { return }
        let current = now ?? clock()
        let pairKey = Self.deliveryKey(eventID: cleanEvent, deviceToken: cleanToken)
        lock.withLock {
            removeInFlightKeyLocked(pairKey)
            _ = pruneSeenEventsLocked(at: current)
            insertSeenKeyLocked(pairKey, at: current)
            _ = trimSeenEventsLocked()
            persistLocked()
        }
    }

    /// Clears the in-flight marker for `(eventID, deviceToken)` after a transient APNs
    /// failure (`5xx`, `429`, timeout) so subsequent relay deliveries or backoff retries
    /// re-attempt ONLY the failed device without double-pushing already-delivered devices.
    public func clearInFlight(eventID: String, deviceToken: String) {
        let cleanEvent = eventID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = deviceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEvent.isEmpty, !cleanToken.isEmpty else { return }
        let pairKey = Self.deliveryKey(eventID: cleanEvent, deviceToken: cleanToken)
        lock.withLock {
            removeInFlightKeyLocked(pairKey)
        }
    }

    /// Returns `true` if `(eventID, deviceToken)` has been permanently marked delivered
    /// within `seenEventTTL`.
    public func hasDelivered(eventID: String, deviceToken: String, now: Date? = nil) -> Bool {
        let cleanEvent = eventID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = deviceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEvent.isEmpty, !cleanToken.isEmpty else { return false }
        let current = now ?? clock()
        return lock.withLock {
            hasUnexpiredDeliveredLocked(eventID: cleanEvent, deviceToken: cleanToken, at: current)
        }
    }

    /// Returns `true` if `(eventID, deviceToken)` currently has an unexpired in-flight APNs attempt.
    public func isDeliveryInFlight(eventID: String, deviceToken: String, now: Date? = nil) -> Bool {
        let cleanEvent = eventID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = deviceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEvent.isEmpty, !cleanToken.isEmpty else { return false }
        let current = now ?? clock()
        let pairKey = Self.deliveryKey(eventID: cleanEvent, deviceToken: cleanToken)
        return lock.withLock {
            pruneInFlightLocked(at: current)
            guard let startedAt = inFlightDeliveries[pairKey] else { return false }
            return !isInFlightExpired(startedAt, at: current)
        }
    }

    /// Single-lock fast check returning `true` when `(eventID, deviceToken)` is either already
    /// delivered or currently in flight (avoids redundant BIP-340 Schnorr verification across sibling relays).
    public func isDeliveredOrInFlight(eventID: String, deviceToken: String, now: Date? = nil) -> Bool {
        let cleanEvent = eventID.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = deviceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEvent.isEmpty, !cleanToken.isEmpty else { return false }
        let current = now ?? clock()
        let pairKey = Self.deliveryKey(eventID: cleanEvent, deviceToken: cleanToken)
        return lock.withLock {
            if hasUnexpiredDeliveredLocked(eventID: cleanEvent, deviceToken: cleanToken, at: current) {
                return true
            }
            if let startedAt = inFlightDeliveries[pairKey] {
                if !isInFlightExpired(startedAt, at: current) {
                    return true
                }
                removeInFlightKeyLocked(pairKey)
            }
            return false
        }
    }

    /// Returns `true` the first time `eventID` is seen within `seenEventTTL`,
    /// persisting it so restarts and failovers never re-push already seen events.
    public func markEventSeenIfNew(_ eventID: String, now: Date? = nil) -> Bool {
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneSeenEventsLocked(at: current)
            if let existing = seenEventTimestamps[eventID], !isSeenEventExpired(existing, at: current) {
                return false
            }
            if let hmacKey = seenEventHMACKey {
                let hash = SQLiteRegistrationBacking.hmacSeenKey(eventID.lowercased(), using: hmacKey)
                if let existing = persistedSeenHashes[hash], !isSeenEventExpired(existing, at: current) {
                    return false
                }
            }
            insertSeenKeyLocked(eventID, at: current)
            _ = trimSeenEventsLocked()
            persistLocked()
            return true
        }
    }

    /// Records `eventID` as already seen (e.g., historical pre-EOSE relay backlog)
    /// without returning whether it was previously seen.
    public func recordSeenEvent(_ eventID: String, now: Date? = nil) {
        _ = markEventSeenIfNew(eventID, now: now)
    }

    public func hasSeenEvent(_ eventID: String, now: Date? = nil) -> Bool {
        let current = now ?? clock()
        let lower = eventID.lowercased()
        return lock.withLock {
            if let seenAt = seenEventTimestamps[eventID], !isSeenEventExpired(seenAt, at: current) {
                return true
            }
            if let keys = seenKeysByEventID[lower] {
                for key in keys {
                    if let seenAt = seenEventTimestamps[key], !isSeenEventExpired(seenAt, at: current) {
                        return true
                    }
                }
            }
            if let hmacKey = seenEventHMACKey {
                let directHash = SQLiteRegistrationBacking.hmacSeenKey(lower, using: hmacKey)
                if let seenAt = persistedSeenHashes[directHash], !isSeenEventExpired(seenAt, at: current) {
                    return true
                }
                let baseHash = SQLiteRegistrationBacking.hmacBaseEventID(lower, using: hmacKey)
                if let hashes = persistedSeenByBaseHash[baseHash] {
                    for hash in hashes {
                        if let seenAt = persistedSeenHashes[hash], !isSeenEventExpired(seenAt, at: current) {
                            return true
                        }
                    }
                }
            }
            if let inFlightKeys = inFlightKeysByEventID[lower] {
                for key in inFlightKeys {
                    if let startedAt = inFlightDeliveries[key], !isInFlightExpired(startedAt, at: current) {
                        return true
                    }
                }
            }
            return false
        }
    }

    /// A relay rejects a whole `#p` filter when one value is not hex, so a peer
    /// or an older store file must not add such a key.
}
