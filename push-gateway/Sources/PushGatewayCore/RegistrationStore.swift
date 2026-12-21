//
// RegistrationStore.swift
// PushGatewayCore
//
// Zero-knowledge registry mapping Nostr x-only pubkeys to APNs device tokens,
// with LWW tombstones for conflict-free multi-region snapshot replication and
// a bounded LRU event-ID dedup set so multi-relay delivery emits exactly one
// APNs notification per kind-1059 gift wrap.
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

public struct DeviceRegistration: Codable, Equatable, Sendable {
    public let token: String
    public let platform: String
    public let bundleID: String?
    public let sandbox: Bool
    public let silentOnly: Bool
    public let updatedAt: Date

    public init(
        token: String,
        platform: String,
        bundleID: String?,
        sandbox: Bool,
        silentOnly: Bool,
        updatedAt: Date = Date()
    ) {
        self.token = token
        self.platform = platform
        self.bundleID = bundleID
        self.sandbox = sandbox
        self.silentOnly = silentOnly
        self.updatedAt = updatedAt
    }
}

/// Replicated state exchanged between peer machines and persisted to disk.
/// Tombstones are keyed by a digest of the pubkey and token (`tombstoneKey`) and
/// expire after `registrationTTL` so deleted tokens cannot resurrect during sync.
/// `seenEventIDs` records recently seen kind-1059 event IDs with their arrival
/// timestamp so restarts and cluster failovers never re-push already delivered DMs.
/// Neither of the two holds a removed pubkey or a device token in plain text.
public struct RegistrationSnapshot: Codable, Equatable, Sendable {
    public let devicesByPubkey: [String: [DeviceRegistration]]
    public let tombstones: [String: Date]
    public let seenEventIDs: [String: Date]

    enum CodingKeys: String, CodingKey {
        case devicesByPubkey
        case tombstones
        case seenEventIDs
    }

    public init(
        devicesByPubkey: [String: [DeviceRegistration]] = [:],
        tombstones: [String: Date] = [:],
        seenEventIDs: [String: Date] = [:]
    ) {
        self.devicesByPubkey = devicesByPubkey
        self.tombstones = tombstones
        self.seenEventIDs = seenEventIDs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.devicesByPubkey = try container.decode([String: [DeviceRegistration]].self, forKey: .devicesByPubkey)
        self.tombstones = try container.decode([String: Date].self, forKey: .tombstones)
        self.seenEventIDs = try container.decodeIfPresent([String: Date].self, forKey: .seenEventIDs) ?? [:]
    }

    public var isEmpty: Bool {
        devicesByPubkey.isEmpty && tombstones.isEmpty && seenEventIDs.isEmpty
    }
}

/// Monotonic lexicographical cursor for paginated `/internal/sync` snapshot pulls.
public struct ClusterSyncCursor: Codable, Equatable, Sendable {
    public let afterPubkey: String?
    public let pubkeysExhausted: Bool
    public let afterTombstone: String?
    public let tombstonesExhausted: Bool
    public let afterSeenEvent: String?
    public let seenEventsExhausted: Bool

    public init(
        afterPubkey: String? = nil,
        pubkeysExhausted: Bool = false,
        afterTombstone: String? = nil,
        tombstonesExhausted: Bool = false,
        afterSeenEvent: String? = nil,
        seenEventsExhausted: Bool = false
    ) {
        self.afterPubkey = afterPubkey
        self.pubkeysExhausted = pubkeysExhausted
        self.afterTombstone = afterTombstone
        self.tombstonesExhausted = tombstonesExhausted
        self.afterSeenEvent = afterSeenEvent
        self.seenEventsExhausted = seenEventsExhausted
    }
}

/// Per-section deterministic digests allowing `/internal/sync` peers to skip unchanged
/// snapshot sections (and turn converged periodic anti-entropy ticks into a single tiny probe).
public struct ClusterSyncDigests: Codable, Equatable, Sendable {
    public let devices: String
    public let tombstones: String
    public let seenEvents: String

    public init(devices: String, tombstones: String, seenEvents: String) {
        self.devices = devices
        self.tombstones = tombstones
        self.seenEvents = seenEvents
    }
}

/// Paginated `/internal/sync` request envelope supporting bounded push chunks,
/// selective section pulls, and cursor pagination.
public struct ClusterSyncRequest: Codable, Equatable, Sendable {
    public let paginated: Bool
    public let pushSnapshot: RegistrationSnapshot?
    public let pull: Bool
    public let cursor: ClusterSyncCursor?
    public let limit: Int?
    public let includeDevices: Bool?
    public let includeTombstones: Bool?
    public let includeSeenEvents: Bool?
    public let seenSince: Date?

    public init(
        paginated: Bool = true,
        pushSnapshot: RegistrationSnapshot? = nil,
        pull: Bool = true,
        cursor: ClusterSyncCursor? = nil,
        limit: Int? = nil,
        includeDevices: Bool? = nil,
        includeTombstones: Bool? = nil,
        includeSeenEvents: Bool? = nil,
        seenSince: Date? = nil
    ) {
        self.paginated = paginated
        self.pushSnapshot = pushSnapshot
        self.pull = pull
        self.cursor = cursor
        self.limit = limit
        self.includeDevices = includeDevices
        self.includeTombstones = includeTombstones
        self.includeSeenEvents = includeSeenEvents
        self.seenSince = seenSince
    }
}

/// Paginated `/internal/sync` response envelope (wire-compatible superset of `RegistrationSnapshot`).
public struct ClusterSyncResponse: Codable, Equatable, Sendable {
    public let devicesByPubkey: [String: [DeviceRegistration]]
    public let tombstones: [String: Date]
    public let seenEventIDs: [String: Date]
    public let nextCursor: ClusterSyncCursor?
    public let digests: ClusterSyncDigests?
    public let devicesCapacityRejected: Bool?

    enum CodingKeys: String, CodingKey {
        case devicesByPubkey
        case tombstones
        case seenEventIDs
        case nextCursor
        case digests
        case devicesCapacityRejected
    }

    public init(
        devicesByPubkey: [String: [DeviceRegistration]] = [:],
        tombstones: [String: Date] = [:],
        seenEventIDs: [String: Date] = [:],
        nextCursor: ClusterSyncCursor? = nil,
        digests: ClusterSyncDigests? = nil,
        devicesCapacityRejected: Bool? = nil
    ) {
        self.devicesByPubkey = devicesByPubkey
        self.tombstones = tombstones
        self.seenEventIDs = seenEventIDs
        self.nextCursor = nextCursor
        self.digests = digests
        self.devicesCapacityRejected = devicesCapacityRejected
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.devicesByPubkey = try container.decode([String: [DeviceRegistration]].self, forKey: .devicesByPubkey)
        self.tombstones = try container.decode([String: Date].self, forKey: .tombstones)
        self.seenEventIDs = try container.decodeIfPresent([String: Date].self, forKey: .seenEventIDs) ?? [:]
        self.nextCursor = try container.decodeIfPresent(ClusterSyncCursor.self, forKey: .nextCursor)
        self.digests = try container.decodeIfPresent(ClusterSyncDigests.self, forKey: .digests)
        self.devicesCapacityRejected = try container.decodeIfPresent(Bool.self, forKey: .devicesCapacityRejected)
    }

    public var asSnapshot: RegistrationSnapshot {
        RegistrationSnapshot(
            devicesByPubkey: devicesByPubkey,
            tombstones: tombstones,
            seenEventIDs: seenEventIDs
        )
    }
}

/// Streaming single-pass encoder that yields one bounded `/internal/sync` request body at a time
/// without buffering all encoded pages in memory or double-encoding chunks.
internal struct PushSyncPaginator: Sendable {
    private let devicesCopy: [String: [DeviceRegistration]]
    private let tombstonesCopy: [String: Date]
    private let seenCopy: [String: Date]
    private let pubKeys: [String]
    private let tombKeys: [String]
    private let seenKeys: [String]
    private let effectiveLimit: Int
    private let safeMaxBytes: Int
    private let reqIncludeDevices: Bool?
    private let reqIncludeTombstones: Bool?
    private let reqIncludeSeenEvents: Bool?
    private let seenSince: Date?

    private var pIdx = 0
    private var tIdx = 0
    private var sIdx = 0
    private var emittedAny = false

    init(
        devicesCopy: [String: [DeviceRegistration]],
        tombstonesCopy: [String: Date],
        seenCopy: [String: Date],
        includeDevices: Bool,
        includeTombstones: Bool,
        includeSeenEvents: Bool,
        seenSince: Date?,
        limit: Int,
        maxEncodedBytes: Int
    ) {
        self.devicesCopy = devicesCopy
        self.tombstonesCopy = tombstonesCopy
        self.seenCopy = seenCopy
        self.pubKeys = Array(devicesCopy.keys)
        self.tombKeys = Array(tombstonesCopy.keys)
        if let seenSince {
            var recent: [String] = []
            for (k, ts) in seenCopy where ts >= seenSince {
                recent.append(k)
            }
            self.seenKeys = recent
        } else {
            self.seenKeys = Array(seenCopy.keys)
        }
        self.effectiveLimit = max(1, min(limit, RegistrationStore.maxSyncPageLimit))
        self.safeMaxBytes = max(4_096, maxEncodedBytes)
        self.reqIncludeDevices = includeDevices ? nil : false
        self.reqIncludeTombstones = includeTombstones ? nil : false
        self.reqIncludeSeenEvents = includeSeenEvents ? nil : false
        self.seenSince = seenSince
    }

    mutating func nextEncodedRequest() -> Data? {
        let encoder = JSONEncoder()
        if !emittedAny && pubKeys.isEmpty && tombKeys.isEmpty && seenKeys.isEmpty {
            emittedAny = true
            let emptyPull = ClusterSyncRequest(
                paginated: true,
                pushSnapshot: nil,
                pull: true,
                cursor: nil,
                limit: effectiveLimit,
                includeDevices: reqIncludeDevices,
                includeTombstones: reqIncludeTombstones,
                includeSeenEvents: reqIncludeSeenEvents,
                seenSince: seenSince
            )
            return try? encoder.encode(emptyPull)
        }

        guard pIdx < pubKeys.count || tIdx < tombKeys.count || sIdx < seenKeys.count else {
            return nil
        }

        let isFirstPage = !emittedAny
        var step = effectiveLimit
        while true {
            let pEnd = min(pubKeys.count, pIdx + step)
            let tEnd = min(tombKeys.count, tIdx + step)
            let sEnd = min(seenKeys.count, sIdx + step)

            var pDict: [String: [DeviceRegistration]] = [:]
            pDict.reserveCapacity(pEnd - pIdx)
            for k in pubKeys[pIdx..<pEnd] {
                if let v = devicesCopy[k] { pDict[k] = v }
            }

            var tDict: [String: Date] = [:]
            tDict.reserveCapacity(tEnd - tIdx)
            for k in tombKeys[tIdx..<tEnd] {
                if let v = tombstonesCopy[k] { tDict[k] = v }
            }

            var sDict: [String: Date] = [:]
            sDict.reserveCapacity(sEnd - sIdx)
            for k in seenKeys[sIdx..<sEnd] {
                if let v = seenCopy[k] { sDict[k] = v }
            }

            let pageSnapshot = RegistrationSnapshot(
                devicesByPubkey: pDict,
                tombstones: tDict,
                seenEventIDs: sDict
            )
            let reqPayload = ClusterSyncRequest(
                paginated: true,
                pushSnapshot: pageSnapshot,
                pull: isFirstPage,
                cursor: nil,
                limit: effectiveLimit,
                includeDevices: isFirstPage ? reqIncludeDevices : nil,
                includeTombstones: isFirstPage ? reqIncludeTombstones : nil,
                includeSeenEvents: isFirstPage ? reqIncludeSeenEvents : nil,
                seenSince: isFirstPage ? seenSince : nil
            )
            guard let encoded = try? encoder.encode(reqPayload) else {
                pIdx = pubKeys.count
                tIdx = tombKeys.count
                sIdx = seenKeys.count
                return nil
            }
            if encoded.count <= safeMaxBytes || step <= 1 {
                emittedAny = true
                pIdx = pEnd
                tIdx = tEnd
                sIdx = sEnd
                return encoded
            }
            step = max(1, step / 2)
        }
    }
}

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
    private static let fullPruneMaxIntervalSeconds: TimeInterval = 300.0

    /// Lazy binary min-heap keyed by `Date` for O(log N) oldest eviction and O(1) non-expired checks.
    private struct TimestampMinHeap {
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

    private enum LegacyWALRecord: Decodable {
        case upsertDevice(pubkey: String, device: DeviceRegistration)
        case seenEvent(key: String, seenAt: Date)
        case tombstone(pairKey: String, deletedAt: Date)
    }

    private enum PersistAction {
        case none
        case checkpointOnly
        case incremental(SQLitePendingMutations, markMigratedLegacy: Bool)
        case fullSync(SQLiteFullSnapshot, markMigratedLegacy: Bool)
    }

    private struct DurableUnmatchedTombstones: Decodable {
        let unmatchedTombstones: [String: Date]?
    }

    private enum MergeDeviceResult {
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

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.store-io")
    private let persistenceURL: URL?
    private let databaseURL: URL?
    private let legacyJSONURL: URL?
    private let legacyWALURL: URL?
    private var sqliteBacking: SQLiteRegistrationBacking?
    private let externalSeenEventKey: Data?
    private var seenEventHMACKeyData: Data?
    private var seenEventHMACKey: SymmetricKey?
    private let persistDebounceInterval: TimeInterval
    public let registrationTTL: TimeInterval
    public let seenEventTTL: TimeInterval
    public let maxPubkeys: Int
    public let replicationMaxPubkeys: Int
    public let maxTombstones: Int
    private let fullPruneMinIntervalSeconds: TimeInterval
    private let clock: @Sendable () -> Date
    private var devicesByPubkey: [String: [DeviceRegistration]] = [:]
    /// Incremental reverse index from `tombstoneKey(pubkey, token)` to `(pubkey, token)`
    /// so merging unknown remote tombstones never re-hashes the entire device table.
    private var deviceOwnerByTombstoneKey: [String: (pubkey: String, token: String)] = [:]
    /// Lazy min-heap over live devices keyed by `tombstoneKey(pubkey, token)` -> `updatedAt`
    /// so `pruneLockedDetailed` exits in O(1) when no devices are expired.
    private var deviceOrderHeap = TimestampMinHeap()
    private var tombstones: [String: Date] = [:]
    private var verifiedTombstones: Set<String> = []
    private var tombstoneOrderHeap = TimestampMinHeap()
    private var unmatchedTombstoneOrderHeap = TimestampMinHeap()
    private var verifiedTombstoneOrderHeap = TimestampMinHeap()
    private var seenEventTimestamps: [String: Date] = [:]
    private var seenKeysByEventID: [String: Set<String>] = [:]
    private var seenOrderHeap = TimestampMinHeap()
    /// Persisted one-way HMAC-SHA256 seen event hashes loaded from SQLite on restart.
    /// Kept separate from replicable `seenEventTimestamps` so restarts retain full local
    /// deduplication without storing plaintext kind-1059 event IDs on disk or leaking
    /// per-database HMAC hashes to cluster peers.
    private var persistedSeenHashes: [String: Date] = [:]
    private var persistedBaseHashByEventHash: [String: String] = [:]
    private var persistedSeenByBaseHash: [String: Set<String>] = [:]
    private var persistedSeenOrderHeap = TimestampMinHeap()
    private var inFlightDeliveries: [String: Date] = [:]
    private var inFlightKeysByEventID: [String: Set<String>] = [:]
    private var inFlightOrderHeap = TimestampMinHeap()
    private var pubkeySetGeneration: UInt64 = 1
    private var devicesStateGeneration: UInt64 = 1
    private var tombstonesStateGeneration: UInt64 = 1
    private var seenEventsStateGeneration: UInt64 = 1
    private var devicesDigestAcc = MultisetHash256()
    private var tombstonesDigestAcc = MultisetHash256()
    private var seenEventsDigestAcc = MultisetHash256()
    private var cachedDevicesDigest: (gen: UInt64, digest: String)?
    private var cachedTombstonesDigest: (gen: UInt64, digest: String)?
    private var cachedSeenEventsDigest: (gen: UInt64, digest: String)?
    private var cachedSortedDeviceKeys: (gen: UInt64, keys: [String])?
    private var cachedSortedTombstoneKeys: (gen: UInt64, keys: [String])?
    private var cachedSortedSeenKeys: (gen: UInt64, keys: [String])?
    private var lastPruneAt: Date?
    private var isLoading = false
    private var isDirty = false
    private var needsFullSync = false
    private var pendingMutations = SQLitePendingMutations()
    private var hasUncheckpointedWrites = false
    private var pendingLegacyCleanup = false
    private var scheduledPersistWorkItem: DispatchWorkItem?
    private var scheduledPersistIsUnmatchedOnly = false
    private static let unmatchedPersistDebounceSeconds: TimeInterval = 5
    private var completedDiskWrites = 0
    private static let maxSeenEvents = 8192
    private static let maxDevicesPerPubkey = 8
    private let maxPubkeysPerDeviceToken: Int
    private static let inFlightDeliveryTTL: TimeInterval = 60

    /// Resolves the SQLite database path corresponding to a configured `persistenceURL`
    /// (e.g., `/data/registrations.json` -> `/data/registrations.sqlite`, while `.sqlite`/`.db`
    /// paths are used directly).
    public static func databaseURL(for persistenceURL: URL) -> URL {
        SQLiteRegistrationBacking.databaseURL(for: persistenceURL)
    }

    /// Key for the stored seen-event hashes, derived from the APNs signing key. That key is a
    /// deployment secret, so a copy of the data volume alone cannot match hashes to event IDs,
    /// which are public on relays.
    public static func seenEventKey(fromPrivateKeyPEM pem: String) -> Data {
        Data(SHA256.hash(data: Data("bitchat-push-seen-events-v1:\(pem)".utf8)))
    }

    /// Without `seenEventKey`, the database stores a random key next to the hashes.
    public init(
        persistenceURL: URL? = nil,
        seenEventKey: Data? = nil,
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
        self.externalSeenEventKey = seenEventKey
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
    }

    public func registerChecked(
        pubkeyHex: String,
        device: DeviceRegistration,
        now: Date? = nil
    ) -> RegisterResult {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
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
            if !existed {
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
        case .capacityReached, .tokenLimitReached:
            return false
        }
    }

    @discardableResult
    public func unregister(pubkeyHex: String, token: String, now: Date? = nil) -> Bool {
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

    /// Applies a registration replicated from a peer machine using last-write-wins rules.
    /// Returns both whether the active pubkey set changed and whether replication capacity was hit.
    public func applyRemoteRegisterDetailed(
        pubkeyHex: String,
        device: DeviceRegistration,
        now: Date? = nil
    ) -> RemoteRegisterOutcome {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            let pruneResult = pruneIfDueLocked(at: current, persistIfChanged: false)
            var mutated = pruneResult.removedAny
            var pubkeySetChanged = pruneResult.removedPubkeys > 0
            if devicesByPubkey[key] == nil && devicesByPubkey.count >= replicationMaxPubkeys {
                let capPrune = pruneLockedDetailed(at: current, persistIfChanged: false)
                if capPrune.removedAny { mutated = true }
                if capPrune.removedPubkeys > 0 { pubkeySetChanged = true }
            }
            let existedBefore = devicesByPubkey[key] != nil
            var capacityRejected = false
            switch mergeDeviceLocked(pubkeyHex: key, device: device, at: current) {
            case .merged:
                mutated = true
                if !existedBefore && devicesByPubkey[key] != nil {
                    pubkeySetGeneration &+= 1
                    pubkeySetChanged = true
                }
            case .promotedTombstone:
                mutated = true
            case .capacityRejected:
                capacityRejected = true
            case .unchanged:
                break
            }
            if mutated {
                persistLocked()
            }
            return RemoteRegisterOutcome(
                pubkeySetChanged: pubkeySetChanged,
                capacityRejected: capacityRejected
            )
        }
    }

    /// Applies a registration replicated from a peer machine using last-write-wins rules.
    /// Returns `true` if the active registered pubkey set changed.
    @discardableResult
    public func applyRemoteRegister(
        pubkeyHex: String,
        device: DeviceRegistration,
        now: Date? = nil
    ) -> Bool {
        applyRemoteRegisterDetailed(pubkeyHex: pubkeyHex, device: device, now: now).pubkeySetChanged
    }

    /// Applies an unregistration tombstone replicated from a peer machine using LWW rules.
    /// Returns `true` if the active registered pubkey set changed.
    @discardableResult
    public func applyRemoteUnregister(
        pubkeyHex: String,
        token: String,
        deletedAt: Date,
        now: Date? = nil
    ) -> Bool {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            let pruneResult = pruneIfDueLocked(at: current, persistIfChanged: false)
            var mutated = pruneResult.removedAny
            var pubkeySetChanged = pruneResult.removedPubkeys > 0
            let existedBefore = devicesByPubkey[key] != nil
            if mergeTombstoneLocked(
                key: Self.tombstoneKey(pubkeyHex: key, token: token),
                owner: (pubkey: key, token: token),
                deletedAt: deletedAt,
                at: current
            ) {
                mutated = true
                if existedBefore && devicesByPubkey[key] == nil {
                    pubkeySetGeneration &+= 1
                    pubkeySetChanged = true
                }
            }
            if mutated {
                persistLocked()
            }
            return pubkeySetChanged
        }
    }

    /// Returns a pruned snapshot of all registrations, active tombstones, and
    /// recently seen event IDs for peer sync.
    public func snapshot(now: Date? = nil) -> RegistrationSnapshot {
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneLockedDetailed(at: current, persistIfChanged: true)
            return RegistrationSnapshot(
                devicesByPubkey: devicesByPubkey,
                tombstones: tombstones,
                seenEventIDs: seenEventTimestamps
            )
        }
    }

    /// Deterministically merges a peer snapshot into local state (CRDT LWW-Element-Set).
    /// Returns both whether the active pubkey set changed and whether any remote device
    /// was rejected due to reaching `replicationMaxPubkeys`.
    public func mergeDetailed(snapshot remote: RegistrationSnapshot, now: Date? = nil) -> MergeOutcome {
        let current = now ?? clock()
        return lock.withLock {
            let pruneResult = pruneIfDueLocked(at: current, persistIfChanged: false)
            var mutated = pruneResult.removedAny
            var pubkeySetChangedFromPrune = pruneResult.removedPubkeys > 0
            var removedByTombstone: Set<String> = []
            var addedNewPubkey = false
            var didCapacityPrune = false
            var capacityRejected = false

            // Apply tombstones first so deletions win deterministically over older devices.
            // Fast-path known canonical tombstones before running hex/legacy key parsing.
            for (storedKey, deletedAt) in remote.tombstones {
                if let known = tombstones[storedKey], known >= deletedAt { continue }
                guard let pairKey = Self.tombstoneDigest(fromStoredKey: storedKey) else { continue }
                // Already applied at this time or later (covers legacy `pubkey:token` or uppercase hex).
                if pairKey != storedKey, let known = tombstones[pairKey], known >= deletedAt { continue }
                let owner = deviceOwnerByTombstoneKey[pairKey]
                let existedBefore = owner.map { devicesByPubkey[$0.pubkey] != nil } ?? false
                if mergeTombstoneLocked(key: pairKey, owner: owner, deletedAt: deletedAt, at: current) {
                    mutated = true
                    if let owner, existedBefore, devicesByPubkey[owner.pubkey] == nil {
                        removedByTombstone.insert(owner.pubkey)
                    }
                }
            }

            for (rawPubkey, devices) in remote.devicesByPubkey {
                let pubkey = rawPubkey.lowercased()
                guard Self.isHexPubkey(pubkey) else { continue }
                if !didCapacityPrune && devicesByPubkey[pubkey] == nil && devicesByPubkey.count >= replicationMaxPubkeys {
                    didCapacityPrune = true
                    let capPrune = pruneLockedDetailed(at: current, persistIfChanged: false)
                    if capPrune.removedAny {
                        mutated = true
                    }
                    if capPrune.removedPubkeys > 0 { pubkeySetChangedFromPrune = true }
                }
                let existedBefore = devicesByPubkey[pubkey] != nil
                var mergedForPubkey = false
                for device in devices {
                    switch mergeDeviceLocked(pubkeyHex: pubkey, device: device, at: current) {
                    case .merged:
                        mutated = true
                        mergedForPubkey = true
                    case .promotedTombstone:
                        mutated = true
                    case .capacityRejected:
                        capacityRejected = true
                    case .unchanged:
                        break
                    }
                }
                if mergedForPubkey && !existedBefore && devicesByPubkey[pubkey] != nil {
                    if removedByTombstone.remove(pubkey) == nil {
                        addedNewPubkey = true
                    }
                }
            }

            if !remote.seenEventIDs.isEmpty {
                if totalSeenCountLocked() >= Self.maxSeenEvents,
                   let oldest = oldestLiveSeenTimestampLocked(),
                   isSeenEventExpired(oldest, at: current) {
                    if pruneSeenEventsLocked(at: current) > 0 {
                        mutated = true
                    }
                }
                for (storedKey, seenAt) in remote.seenEventIDs {
                    guard !storedKey.isEmpty, !isSeenEventExpired(seenAt, at: current) else { continue }
                    // Fast cutoff at capacity: strictly older than the minimum live timestamp
                    // can neither update an existing key nor survive eviction.
                    if totalSeenCountLocked() >= Self.maxSeenEvents,
                       let oldest = oldestLiveSeenTimestampLocked(),
                       seenAt < oldest {
                        continue
                    }
                    let eventID = Self.hashedSeenKey(storedKey)
                    if let existing = seenEventTimestamps[eventID] {
                        if seenAt > existing {
                            insertSeenKeyLocked(eventID, at: seenAt)
                            mutated = true
                        }
                    } else if let hashes = seenEventHashesLocked(for: eventID),
                              let persistedTS = persistedSeenHashes[hashes.eventHash] {
                        // Promote pre-restart persisted hash into in-memory replicable set
                        // so cluster digests converge; only persist if remote timestamp is newer.
                        let effectiveTS = max(seenAt, persistedTS)
                        removePersistedSeenHashLocked(hashes.eventHash, recordPersistence: false)
                        let shouldWrite = seenAt > persistedTS
                        insertSeenKeyLocked(eventID, at: effectiveTS, recordPersistence: shouldWrite)
                        if shouldWrite {
                            mutated = true
                        }
                    } else {
                        insertSeenKeyLocked(eventID, at: seenAt)
                        if totalSeenCountLocked() > Self.maxSeenEvents {
                            _ = trimSeenEventsLocked()
                        }
                        mutated = true
                    }
                }
                if trimSeenEventsLocked() {
                    mutated = true
                }
            }

            if mutated {
                persistLocked()
            }
            let mergePubkeySetChanged = !removedByTombstone.isEmpty || addedNewPubkey
            if mergePubkeySetChanged {
                pubkeySetGeneration &+= 1
            }
            return MergeOutcome(
                pubkeySetChanged: pubkeySetChangedFromPrune || mergePubkeySetChanged,
                capacityRejected: capacityRejected
            )
        }
    }

    /// Deterministically merges a peer snapshot into local state (CRDT LWW-Element-Set).
    /// Returns `true` if the active registered pubkey set changed.
    @discardableResult
    public func merge(snapshot remote: RegistrationSnapshot, now: Date? = nil) -> Bool {
        mergeDetailed(snapshot: remote, now: now).pubkeySetChanged
    }

    /// Returns O(1) incrementally maintained order-independent per-section SHA-256 multiset digests.
    public func syncDigests(now: Date? = nil) -> ClusterSyncDigests {
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)

            let devicesDigest: String
            if let cached = cachedDevicesDigest, cached.gen == devicesStateGeneration {
                devicesDigest = cached.digest
            } else {
                devicesDigest = devicesDigestAcc.hexString
                cachedDevicesDigest = (gen: devicesStateGeneration, digest: devicesDigest)
            }

            let tombstonesDigest: String
            if let cached = cachedTombstonesDigest, cached.gen == tombstonesStateGeneration {
                tombstonesDigest = cached.digest
            } else {
                tombstonesDigest = tombstonesDigestAcc.hexString
                cachedTombstonesDigest = (gen: tombstonesStateGeneration, digest: tombstonesDigest)
            }

            let seenDigest: String
            if let cached = cachedSeenEventsDigest, cached.gen == seenEventsStateGeneration {
                seenDigest = cached.digest
            } else {
                seenDigest = seenEventsDigestAcc.hexString
                cachedSeenEventsDigest = (gen: seenEventsStateGeneration, digest: seenDigest)
            }

            return ClusterSyncDigests(
                devices: devicesDigest,
                tombstones: tombstonesDigest,
                seenEvents: seenDigest
            )
        }
    }

    /// Full recomputation of section digests for verification tests.
    internal func recomputedSyncDigestsForTesting(now: Date? = nil) -> ClusterSyncDigests {
        let current = now ?? clock()
        let (devSnap, tombSnap, seenSnap) = lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: false)
            return (devicesByPubkey, tombstones, seenEventTimestamps)
        }
        return ClusterSyncDigests(
            devices: Self.computeDevicesDigest(devSnap),
            tombstones: Self.computeTombstonesDigest(tombSnap),
            seenEvents: Self.computeSeenEventsDigest(seenSnap)
        )
    }

    private static func firstIndexStrictlyGreater(in sorted: [String], than cursor: String?) -> Int {
        guard let cursor else { return 0 }
        var low = 0
        var high = sorted.count
        while low < high {
            let mid = low + (high - low) / 2
            if sorted[mid] <= cursor {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    /// Builds a bounded, cursor-paginated `/internal/sync` response page safely below `maxEncodedBytes`,
    /// reusing generation-cached sorted key arrays with O(log N) binary-search cursor positioning.
    public func snapshotPage(
        cursor: ClusterSyncCursor? = nil,
        limit: Int = defaultSyncPageLimit,
        maxEncodedBytes: Int = defaultMaxSyncPageBytes,
        includeDevices: Bool = true,
        includeTombstones: Bool = true,
        includeSeenEvents: Bool = true,
        seenSince: Date? = nil,
        includeDigests: Bool = false,
        devicesCapacityRejected: Bool? = nil,
        now: Date? = nil
    ) -> (response: ClusterSyncResponse, encoded: Data) {
        let effectiveLimit = max(1, min(limit, Self.maxSyncPageLimit))
        let safeMaxBytes = max(4_096, maxEncodedBytes)
        let current = now ?? clock()

        let afterPub = cursor?.afterPubkey
        let pubExhausted = !includeDevices || (cursor?.pubkeysExhausted ?? false)
        let afterTomb = cursor?.afterTombstone
        let tombExhausted = !includeTombstones || (cursor?.tombstonesExhausted ?? false)
        let afterSeen = cursor?.afterSeenEvent
        let seenExhausted = !includeSeenEvents || (cursor?.seenEventsExhausted ?? false)

        // O(1) Copy-on-Write dictionary and cached sorted-key capture under `lock`;
        // any cache-miss sort and all JSON encoding run unlocked.
        let captured: (
            devices: [String: [DeviceRegistration]],
            pubGen: UInt64,
            cachedPubKeys: [String]?,
            tombstones: [String: Date],
            tombGen: UInt64,
            cachedTombKeys: [String]?,
            seen: [String: Date],
            seenGen: UInt64,
            cachedSeenKeys: [String]?
        ) = lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)
            let d = pubExhausted ? [:] : devicesByPubkey
            let cPub = (!pubExhausted && cachedSortedDeviceKeys?.gen == pubkeySetGeneration)
                ? cachedSortedDeviceKeys?.keys : nil
            let t = tombExhausted ? [:] : tombstones
            let cTomb = (!tombExhausted && cachedSortedTombstoneKeys?.gen == tombstonesStateGeneration)
                ? cachedSortedTombstoneKeys?.keys : nil
            let s = seenExhausted ? [:] : seenEventTimestamps
            let cSeen = (!seenExhausted && cachedSortedSeenKeys?.gen == seenEventsStateGeneration)
                ? cachedSortedSeenKeys?.keys : nil
            return (
                d, pubkeySetGeneration, cPub,
                t, tombstonesStateGeneration, cTomb,
                s, seenEventsStateGeneration, cSeen
            )
        }

        var newlySortedPubKeys: [String]?
        var newlySortedTombKeys: [String]?
        var newlySortedSeenKeys: [String]?

        let pubEntries: [(String, [DeviceRegistration])]
        let hasExtraPub: Bool
        if pubExhausted || captured.devices.isEmpty {
            pubEntries = []
            hasExtraPub = false
        } else {
            let sortedKeys: [String]
            if let cached = captured.cachedPubKeys {
                sortedKeys = cached
            } else {
                let built = Array(captured.devices.keys).sorted()
                newlySortedPubKeys = built
                sortedKeys = built
            }
            let startIdx = Self.firstIndexStrictlyGreater(in: sortedKeys, than: afterPub)
            let remaining = sortedKeys.count - startIdx
            hasExtraPub = remaining > effectiveLimit
            let endIdx = min(sortedKeys.count, startIdx + effectiveLimit)
            var entries: [(String, [DeviceRegistration])] = []
            entries.reserveCapacity(endIdx - startIdx)
            for idx in startIdx..<endIdx {
                let k = sortedKeys[idx]
                if let v = captured.devices[k] {
                    entries.append((k, v))
                }
            }
            pubEntries = entries
        }

        let tombEntries: [(String, Date)]
        let hasExtraTomb: Bool
        if tombExhausted || captured.tombstones.isEmpty {
            tombEntries = []
            hasExtraTomb = false
        } else {
            let sortedKeys: [String]
            if let cached = captured.cachedTombKeys {
                sortedKeys = cached
            } else {
                let built = Array(captured.tombstones.keys).sorted()
                newlySortedTombKeys = built
                sortedKeys = built
            }
            let startIdx = Self.firstIndexStrictlyGreater(in: sortedKeys, than: afterTomb)
            let remaining = sortedKeys.count - startIdx
            hasExtraTomb = remaining > effectiveLimit
            let endIdx = min(sortedKeys.count, startIdx + effectiveLimit)
            var entries: [(String, Date)] = []
            entries.reserveCapacity(endIdx - startIdx)
            for idx in startIdx..<endIdx {
                let k = sortedKeys[idx]
                if let v = captured.tombstones[k] {
                    entries.append((k, v))
                }
            }
            tombEntries = entries
        }

        let seenEntries: [(String, Date)]
        let hasExtraSeen: Bool
        if seenExhausted || captured.seen.isEmpty {
            seenEntries = []
            hasExtraSeen = false
        } else if let seenSince, captured.cachedSeenKeys == nil {
            // Delta sync fast-path: filter first and sort only the small recent subset.
            var filteredKeys: [String] = []
            for (key, seenAt) in captured.seen {
                if let afterSeen, key <= afterSeen { continue }
                if seenAt < seenSince { continue }
                filteredKeys.append(key)
            }
            filteredKeys.sort()
            hasExtraSeen = filteredKeys.count > effectiveLimit
            seenEntries = filteredKeys.prefix(effectiveLimit).compactMap { k in
                captured.seen[k].map { (k, $0) }
            }
        } else {
            let sortedKeys: [String]
            if let cached = captured.cachedSeenKeys {
                sortedKeys = cached
            } else {
                let built = Array(captured.seen.keys).sorted()
                newlySortedSeenKeys = built
                sortedKeys = built
            }
            let startIdx = Self.firstIndexStrictlyGreater(in: sortedKeys, than: afterSeen)
            if let seenSince {
                var entries: [(String, Date)] = []
                entries.reserveCapacity(min(effectiveLimit, max(0, sortedKeys.count - startIdx)))
                var extra = false
                for idx in startIdx..<sortedKeys.count {
                    let k = sortedKeys[idx]
                    guard let ts = captured.seen[k], ts >= seenSince else { continue }
                    if entries.count < effectiveLimit {
                        entries.append((k, ts))
                    } else {
                        extra = true
                        break
                    }
                }
                seenEntries = entries
                hasExtraSeen = extra
            } else {
                let remaining = sortedKeys.count - startIdx
                hasExtraSeen = remaining > effectiveLimit
                let endIdx = min(sortedKeys.count, startIdx + effectiveLimit)
                var entries: [(String, Date)] = []
                entries.reserveCapacity(endIdx - startIdx)
                for idx in startIdx..<endIdx {
                    let k = sortedKeys[idx]
                    if let v = captured.seen[k] {
                        entries.append((k, v))
                    }
                }
                seenEntries = entries
            }
        }

        if newlySortedPubKeys != nil || newlySortedTombKeys != nil || newlySortedSeenKeys != nil {
            lock.withLock {
                if let keys = newlySortedPubKeys, pubkeySetGeneration == captured.pubGen {
                    cachedSortedDeviceKeys = (gen: captured.pubGen, keys: keys)
                }
                if let keys = newlySortedTombKeys, tombstonesStateGeneration == captured.tombGen {
                    cachedSortedTombstoneKeys = (gen: captured.tombGen, keys: keys)
                }
                if let keys = newlySortedSeenKeys, seenEventsStateGeneration == captured.seenGen {
                    cachedSortedSeenKeys = (gen: captured.seenGen, keys: keys)
                }
            }
        }

        let responseDigests = includeDigests ? syncDigests(now: current) : nil
        let encoder = JSONEncoder()
        var currentCap = effectiveLimit
        while true {
            let pTake = Array(pubEntries.prefix(currentCap))
            let tTake = Array(tombEntries.prefix(currentCap))
            let sTake = Array(seenEntries.prefix(currentCap))

            let pStillMore = hasExtraPub || pTake.count < pubEntries.count
            let tStillMore = hasExtraTomb || tTake.count < tombEntries.count
            let sStillMore = hasExtraSeen || sTake.count < seenEntries.count

            let nextCursor: ClusterSyncCursor?
            if pStillMore || tStillMore || sStillMore {
                nextCursor = ClusterSyncCursor(
                    afterPubkey: pTake.last?.0 ?? afterPub,
                    pubkeysExhausted: !pStillMore,
                    afterTombstone: tTake.last?.0 ?? afterTomb,
                    tombstonesExhausted: !tStillMore,
                    afterSeenEvent: sTake.last?.0 ?? afterSeen,
                    seenEventsExhausted: !sStillMore
                )
            } else {
                nextCursor = nil
            }

            let response = ClusterSyncResponse(
                devicesByPubkey: Dictionary(uniqueKeysWithValues: pTake),
                tombstones: Dictionary(uniqueKeysWithValues: tTake),
                seenEventIDs: Dictionary(uniqueKeysWithValues: sTake),
                nextCursor: nextCursor,
                digests: responseDigests,
                devicesCapacityRejected: devicesCapacityRejected
            )
            let encoded = (try? encoder.encode(response)) ?? Data("{}".utf8)
            if encoded.count <= safeMaxBytes || currentCap <= 1 {
                return (response, encoded)
            }
            currentCap = max(1, currentCap / 2)
        }
    }

    /// Splits the store's current snapshot into bounded `RegistrationSnapshot` chunks
    /// so outbound `/internal/sync` pushes never approach the 4 MiB wire limit.
    public func snapshotPagesForPush(
        limit: Int = defaultSyncPageLimit,
        maxEncodedBytes: Int = defaultMaxSyncPageBytes,
        now: Date? = nil
    ) -> [RegistrationSnapshot] {
        let effectiveLimit = max(1, min(limit, Self.maxSyncPageLimit))
        let safeMaxBytes = max(4_096, maxEncodedBytes)
        let full = snapshot(now: now)
        if full.isEmpty {
            return [RegistrationSnapshot()]
        }

        let pubKeys = Array(full.devicesByPubkey.keys)
        let tombKeys = Array(full.tombstones.keys)
        let seenKeys = Array(full.seenEventIDs.keys)
        let encoder = JSONEncoder()

        var pages: [RegistrationSnapshot] = []
        var pIdx = 0
        var tIdx = 0
        var sIdx = 0

        while pIdx < pubKeys.count || tIdx < tombKeys.count || sIdx < seenKeys.count {
            var step = effectiveLimit
            while true {
                let pEnd = min(pubKeys.count, pIdx + step)
                let tEnd = min(tombKeys.count, tIdx + step)
                let sEnd = min(seenKeys.count, sIdx + step)

                var pDict: [String: [DeviceRegistration]] = [:]
                pDict.reserveCapacity(pEnd - pIdx)
                for k in pubKeys[pIdx..<pEnd] {
                    if let v = full.devicesByPubkey[k] { pDict[k] = v }
                }

                var tDict: [String: Date] = [:]
                tDict.reserveCapacity(tEnd - tIdx)
                for k in tombKeys[tIdx..<tEnd] {
                    if let v = full.tombstones[k] { tDict[k] = v }
                }

                var sDict: [String: Date] = [:]
                sDict.reserveCapacity(sEnd - sIdx)
                for k in seenKeys[sIdx..<sEnd] {
                    if let v = full.seenEventIDs[k] { sDict[k] = v }
                }

                let candidate = RegistrationSnapshot(
                    devicesByPubkey: pDict,
                    tombstones: tDict,
                    seenEventIDs: sDict
                )
                let encodedCount = (try? encoder.encode(candidate).count) ?? 0
                if encodedCount <= safeMaxBytes || step <= 1 {
                    pages.append(candidate)
                    pIdx = pEnd
                    tIdx = tEnd
                    sIdx = sEnd
                    break
                }
                step = max(1, step / 2)
            }
        }

        return pages.isEmpty ? [RegistrationSnapshot()] : pages
    }

    /// Creates a streaming single-encode paginator for outbound `/internal/sync` pushes.
    /// Captures O(1) CoW dictionary references under `lock` and encodes one page at a time.
    internal func makePushSyncPaginator(
        includeDevices: Bool = true,
        includeTombstones: Bool = true,
        includeSeenEvents: Bool = true,
        seenSince: Date? = nil,
        limit: Int = defaultSyncPageLimit,
        maxEncodedBytes: Int = defaultMaxSyncPageBytes,
        now: Date? = nil
    ) -> PushSyncPaginator {
        let current = now ?? clock()
        let (devicesCopy, tombstonesCopy, seenCopy): (
            [String: [DeviceRegistration]],
            [String: Date],
            [String: Date]
        ) = lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)
            return (
                includeDevices ? devicesByPubkey : [:],
                includeTombstones ? tombstones : [:],
                includeSeenEvents ? seenEventTimestamps : [:]
            )
        }
        return PushSyncPaginator(
            devicesCopy: devicesCopy,
            tombstonesCopy: tombstonesCopy,
            seenCopy: seenCopy,
            includeDevices: includeDevices,
            includeTombstones: includeTombstones,
            includeSeenEvents: includeSeenEvents,
            seenSince: seenSince,
            limit: limit,
            maxEncodedBytes: maxEncodedBytes
        )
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
    private static let hashedDeviceMark = "sha256-"

    /// SHA-256 over a fixed label and the parts. Every input holds an APNs device
    /// token, which nobody can guess, so no secret key is needed.
    private static func digest(_ label: String, _ parts: String...) -> String {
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
    private static func hashedSeenKey(_ storedKey: String) -> String {
        guard let colon = storedKey.lastIndex(of: ":") else { return storedKey }
        let device = storedKey[storedKey.index(after: colon)...]
        guard !device.hasPrefix(hashedDeviceMark) else { return storedKey }
        return deliveryKey(eventID: String(storedKey[..<colon]), deviceToken: String(device))
    }

    private static func baseEventID(fromSeenKey key: String) -> String {
        if let colon = key.lastIndex(of: ":") {
            return String(key[..<colon]).lowercased()
        }
        return key.lowercased()
    }

    private func setTombstoneLocked(key: String, deletedAt: Date, verified: Bool) {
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

    private func rebuildTombstoneHeapsLocked() {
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

    private func removeTombstoneLocked(key: String) {
        verifiedTombstones.remove(key)
        if let removed = tombstones.removeValue(forKey: key) {
            tombstonesDigestAcc.subtract(Self.tombstoneDigestEntry(pairKey: key, deletedAt: removed))
            tombstonesStateGeneration &+= 1
            recordDeleteTombstoneLocked(pairKey: key)
        }
    }

    private func seenEventHashesLocked(for key: String) -> (eventHash: String, baseEventHash: String)? {
        guard let hmacKey = seenEventHMACKey else { return nil }
        let normalizedKey = key.lowercased()
        let base = Self.baseEventID(fromSeenKey: normalizedKey)
        return (
            eventHash: SQLiteRegistrationBacking.hmacSeenKey(normalizedKey, using: hmacKey),
            baseEventHash: SQLiteRegistrationBacking.hmacBaseEventID(base, using: hmacKey)
        )
    }

    private func totalSeenCountLocked() -> Int {
        seenEventTimestamps.count + persistedSeenHashes.count
    }

    private func insertPersistedSeenHashLocked(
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

    private func removePersistedSeenHashLocked(_ eventHash: String, recordPersistence: Bool = true) {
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

    private func insertSeenKeyLocked(_ key: String, at timestamp: Date, recordPersistence: Bool = true) {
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

    private func removeSeenKeyLocked(_ key: String, recordPersistence: Bool = true) {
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

    private func oldestLiveInMemorySeenTimestampLocked() -> Date? {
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

    private func oldestLivePersistedSeenTimestampLocked() -> Date? {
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

    private func oldestLiveSeenTimestampLocked() -> Date? {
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

    private func rebuildSeenIndexLocked() {
        var rebuilt: [String: Set<String>] = [:]
        rebuilt.reserveCapacity(seenEventTimestamps.count)
        for key in seenEventTimestamps.keys {
            rebuilt[Self.baseEventID(fromSeenKey: key), default: []].insert(key)
        }
        seenKeysByEventID = rebuilt
        seenOrderHeap.rebuild(from: seenEventTimestamps)
        persistedSeenOrderHeap.rebuild(from: persistedSeenHashes)
    }

    private func rebuildDeviceIndexesLocked() {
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

    private func rebuildDeviceOrderHeapLocked() {
        var heapTimestamps: [String: Date] = [:]
        heapTimestamps.reserveCapacity(deviceOwnerByTombstoneKey.count)
        for (pubkey, devices) in devicesByPubkey {
            for device in devices {
                heapTimestamps[Self.tombstoneKey(pubkeyHex: pubkey, token: device.token)] = device.updatedAt
            }
        }
        deviceOrderHeap.rebuild(from: heapTimestamps)
    }

    private func rebuildDigestAccumulatorsLocked() {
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

    private func insertInFlightKeyLocked(_ key: String, at timestamp: Date) {
        inFlightDeliveries[key] = timestamp
        inFlightKeysByEventID[Self.baseEventID(fromSeenKey: key), default: []].insert(key)
        inFlightOrderHeap.push(key: key, timestamp: timestamp)
    }

    private func removeInFlightKeyLocked(_ key: String) {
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

    private func isInFlightExpired(_ startedAt: Date, at date: Date) -> Bool {
        date.timeIntervalSince(startedAt) >= Self.inFlightDeliveryTTL
    }

    private func pruneInFlightLocked(at date: Date) {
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

    private func hasUnexpiredDeliveredLocked(eventID cleanEvent: String, deviceToken cleanToken: String, at current: Date) -> Bool {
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
    private static func isHexPubkey(_ key: String) -> Bool {
        NIP98Verifier.isStrictLowercaseHex(key.lowercased(), expectedLength: 64)
    }

    /// Storage key of a removed registration. It holds no pubkey and no token.
    public static func tombstoneKey(pubkeyHex: String, token: String) -> String {
        digest("tombstone", pubkeyHex.lowercased(), token.lowercased())
    }

    /// The key to use for a stored or replicated tombstone. Converts the old
    /// plain-text `pubkey:token` form; returns `nil` for any other shape.
    private static func tombstoneDigest(fromStoredKey key: String) -> String? {
        guard let colon = key.firstIndex(of: ":") else {
            return key.utf8.count == 64 && key.allSatisfy(\.isHexDigit) ? key.lowercased() : nil
        }
        let pubkey = String(key[..<colon])
        let token = String(key[key.index(after: colon)...])
        guard !pubkey.isEmpty, !token.isEmpty else { return nil }
        return tombstoneKey(pubkeyHex: pubkey, token: token)
    }

    private func isExpired(_ timestamp: Date, at date: Date) -> Bool {
        date.timeIntervalSince(timestamp) >= registrationTTL
    }

    private func isSeenEventExpired(_ timestamp: Date, at date: Date) -> Bool {
        date.timeIntervalSince(timestamp) >= seenEventTTL
    }

    @discardableResult
    private func pruneSinglePubkeyLocked(_ key: String, at date: Date) -> Bool {
        guard let list = devicesByPubkey[key],
              list.contains(where: { isExpired($0.updatedAt, at: date) }) else {
            return false
        }
        var kept: [DeviceRegistration] = []
        kept.reserveCapacity(list.count)
        for d in list {
            if isExpired(d.updatedAt, at: date) {
                devicesDigestAcc.subtract(Self.deviceDigestEntry(pubkeyHex: key, device: d))
                deviceOwnerByTombstoneKey.removeValue(forKey: Self.tombstoneKey(pubkeyHex: key, token: d.token))
                recordDeleteDeviceLocked(pubkey: key, token: d.token)
            } else {
                kept.append(d)
            }
        }
        if kept.isEmpty {
            devicesByPubkey.removeValue(forKey: key)
            pubkeySetGeneration &+= 1
        } else {
            devicesByPubkey[key] = kept
        }
        devicesStateGeneration &+= 1
        return true
    }

    @discardableResult
    private func pruneSeenEventsLocked(at date: Date) -> Int {
        var removed = 0
        while let top = seenOrderHeap.minEntry {
            guard let currentTS = seenEventTimestamps[top.key], currentTS == top.timestamp else {
                _ = seenOrderHeap.popMin()
                continue
            }
            guard isSeenEventExpired(top.timestamp, at: date) else {
                break
            }
            _ = seenOrderHeap.popMin()
            removeSeenKeyLocked(top.key)
            removed += 1
        }
        while let top = persistedSeenOrderHeap.minEntry {
            guard let currentTS = persistedSeenHashes[top.key], currentTS == top.timestamp else {
                _ = persistedSeenOrderHeap.popMin()
                continue
            }
            guard isSeenEventExpired(top.timestamp, at: date) else {
                break
            }
            _ = persistedSeenOrderHeap.popMin()
            removePersistedSeenHashLocked(top.key)
            removed += 1
        }
        return removed
    }

    @discardableResult
    private func pruneTombstonesLocked(at date: Date) -> Int {
        var removed = 0
        while let top = tombstoneOrderHeap.minEntry {
            guard let currentTS = tombstones[top.key], currentTS == top.timestamp else {
                _ = tombstoneOrderHeap.popMin()
                continue
            }
            guard isExpired(top.timestamp, at: date) else {
                break
            }
            _ = tombstoneOrderHeap.popMin()
            removeTombstoneLocked(key: top.key)
            removed += 1
        }
        return removed
    }

    @discardableResult
    private func trimSeenEventsLocked() -> Bool {
        guard totalSeenCountLocked() > Self.maxSeenEvents else {
            if seenOrderHeap.count > max(Self.maxSeenEvents * 2, seenEventTimestamps.count * 2 + 128) {
                seenOrderHeap.rebuild(from: seenEventTimestamps)
            }
            if persistedSeenOrderHeap.count > max(Self.maxSeenEvents * 2, persistedSeenHashes.count * 2 + 128) {
                persistedSeenOrderHeap.rebuild(from: persistedSeenHashes)
            }
            return false
        }
        var evicted = false
        while totalSeenCountLocked() > Self.maxSeenEvents {
            let memOldest = oldestLiveInMemorySeenTimestampLocked()
            let diskOldest = oldestLivePersistedSeenTimestampLocked()
            let evictPersisted: Bool
            switch (memOldest, diskOldest) {
            case (.some(let m), .some(let d)):
                evictPersisted = d < m
            case (.none, .some):
                evictPersisted = true
            case (.some, .none):
                evictPersisted = false
            case (.none, .none):
                return evicted
            }
            if evictPersisted {
                if let entry = persistedSeenOrderHeap.popMin(),
                   persistedSeenHashes[entry.key] == entry.timestamp {
                    removePersistedSeenHashLocked(entry.key)
                    evicted = true
                }
            } else {
                if let entry = seenOrderHeap.popMin(),
                   seenEventTimestamps[entry.key] == entry.timestamp {
                    removeSeenKeyLocked(entry.key)
                    evicted = true
                }
            }
        }
        if seenOrderHeap.count > max(Self.maxSeenEvents * 2, seenEventTimestamps.count * 2 + 128) {
            seenOrderHeap.rebuild(from: seenEventTimestamps)
        }
        if persistedSeenOrderHeap.count > max(Self.maxSeenEvents * 2, persistedSeenHashes.count * 2 + 128) {
            persistedSeenOrderHeap.rebuild(from: persistedSeenHashes)
        }
        return evicted
    }

    @discardableResult
    private func trimTombstonesLocked() -> Bool {
        let heapBudget = max(maxTombstones * 2, tombstones.count * 2 + 128)
        guard tombstones.count > maxTombstones else {
            if tombstoneOrderHeap.count > heapBudget
                || unmatchedTombstoneOrderHeap.count > heapBudget
                || verifiedTombstoneOrderHeap.count > heapBudget {
                rebuildTombstoneHeapsLocked()
            }
            return false
        }
        var evicted = false
        var rebuiltHeaps = false
        while tombstones.count > maxTombstones {
            var removedOne = false
            // Always evict unmatched tombstones first so unverified unregister floods
            // cannot evict verified panic-wipe / device-removal tombstones.
            if tombstones.count > verifiedTombstones.count {
                while let entry = unmatchedTombstoneOrderHeap.popMin() {
                    if !verifiedTombstones.contains(entry.key), tombstones[entry.key] == entry.timestamp {
                        removeTombstoneLocked(key: entry.key)
                        evicted = true
                        removedOne = true
                        break
                    }
                }
            }
            if !removedOne, tombstones.count <= verifiedTombstones.count {
                while let entry = verifiedTombstoneOrderHeap.popMin() {
                    if verifiedTombstones.contains(entry.key), tombstones[entry.key] == entry.timestamp {
                        removeTombstoneLocked(key: entry.key)
                        evicted = true
                        removedOne = true
                        break
                    }
                }
            }
            if !removedOne {
                if rebuiltHeaps { break }
                rebuildTombstoneHeapsLocked()
                rebuiltHeaps = true
            }
        }
        if tombstoneOrderHeap.count > heapBudget
            || unmatchedTombstoneOrderHeap.count > heapBudget
            || verifiedTombstoneOrderHeap.count > heapBudget {
            rebuildTombstoneHeapsLocked()
        }
        return evicted
    }

    private func upsertDeviceLocked(pubkeyHex: String, device: DeviceRegistration, maxCapacity: Int) {
        if devicesByPubkey[pubkeyHex] == nil && devicesByPubkey.count >= maxCapacity {
            return
        }
        let existingList = devicesByPubkey[pubkeyHex] ?? []
        var list: [DeviceRegistration] = []
        list.reserveCapacity(existingList.count + 1)
        for existing in existingList {
            if existing.token.caseInsensitiveCompare(device.token) == .orderedSame {
                devicesDigestAcc.subtract(Self.deviceDigestEntry(pubkeyHex: pubkeyHex, device: existing))
                deviceOwnerByTombstoneKey.removeValue(
                    forKey: Self.tombstoneKey(pubkeyHex: pubkeyHex, token: existing.token)
                )
            } else {
                list.append(existing)
            }
        }
        list.append(device)
        devicesDigestAcc.add(Self.deviceDigestEntry(pubkeyHex: pubkeyHex, device: device))
        list.sort { $0.updatedAt < $1.updatedAt }
        if list.count > Self.maxDevicesPerPubkey {
            let overflow = list.count - Self.maxDevicesPerPubkey
            for evicted in list.prefix(overflow) {
                devicesDigestAcc.subtract(Self.deviceDigestEntry(pubkeyHex: pubkeyHex, device: evicted))
                deviceOwnerByTombstoneKey.removeValue(
                    forKey: Self.tombstoneKey(pubkeyHex: pubkeyHex, token: evicted.token)
                )
                recordDeleteDeviceLocked(pubkey: pubkeyHex, token: evicted.token)
            }
            list.removeFirst(overflow)
        }
        devicesByPubkey[pubkeyHex] = list
        for active in list {
            if active.token.caseInsensitiveCompare(device.token) == .orderedSame {
                let pairKey = Self.tombstoneKey(pubkeyHex: pubkeyHex, token: active.token)
                deviceOwnerByTombstoneKey[pairKey] = (pubkeyHex, active.token)
                deviceOrderHeap.push(key: pairKey, timestamp: active.updatedAt)
                recordUpsertDeviceLocked(pubkey: pubkeyHex, device: active)
                break
            }
        }
        devicesStateGeneration &+= 1
    }

    private func mergeDeviceLocked(pubkeyHex: String, device: DeviceRegistration, at current: Date) -> MergeDeviceResult {
        guard !isExpired(device.updatedAt, at: current) else { return .unchanged }
        // Check the stored device first: it is the common case in a sync, and
        // it needs no digest.
        if let existing = devicesByPubkey[pubkeyHex]?.first(where: {
            $0.token.caseInsensitiveCompare(device.token) == .orderedSame
        }), existing.updatedAt >= device.updatedAt {
            return .unchanged
        }
        if devicesByPubkey[pubkeyHex] == nil && devicesByPubkey.count >= replicationMaxPubkeys {
            let pairKey = Self.tombstoneKey(pubkeyHex: pubkeyHex, token: device.token)
            if let deletedAt = tombstones[pairKey], deletedAt >= device.updatedAt {
                if verifiedTombstones.insert(pairKey).inserted {
                    verifiedTombstoneOrderHeap.push(key: pairKey, timestamp: deletedAt)
                    recordUpsertTombstoneLocked(pairKey: pairKey, deletedAt: deletedAt, verified: true)
                    _ = trimTombstonesLocked()
                    return .promotedTombstone
                }
                return .unchanged
            }
            return .capacityRejected
        }
        let pairKey = Self.tombstoneKey(pubkeyHex: pubkeyHex, token: device.token)
        if let deletedAt = tombstones[pairKey], deletedAt >= device.updatedAt {
            if verifiedTombstones.insert(pairKey).inserted {
                verifiedTombstoneOrderHeap.push(key: pairKey, timestamp: deletedAt)
                recordUpsertTombstoneLocked(pairKey: pairKey, deletedAt: deletedAt, verified: true)
                _ = trimTombstonesLocked()
                return .promotedTombstone
            }
            return .unchanged
        }
        removeTombstoneLocked(key: pairKey)
        upsertDeviceLocked(pubkeyHex: pubkeyHex, device: device, maxCapacity: replicationMaxPubkeys)
        return .merged
    }

    /// `owner` is the registration that `key` stands for, when this node knows it.
    private func mergeTombstoneLocked(
        key pairKey: String,
        owner: (pubkey: String, token: String)?,
        deletedAt: Date,
        at current: Date
    ) -> Bool {
        guard !isExpired(deletedAt, at: current) else { return false }

        var removedDevice = false
        if let owner, let existingList = devicesByPubkey[owner.pubkey] {
            var remaining: [DeviceRegistration] = []
            remaining.reserveCapacity(existingList.count)
            for item in existingList {
                if item.token.caseInsensitiveCompare(owner.token) == .orderedSame && item.updatedAt <= deletedAt {
                    devicesDigestAcc.subtract(Self.deviceDigestEntry(pubkeyHex: owner.pubkey, device: item))
                    deviceOwnerByTombstoneKey.removeValue(
                        forKey: Self.tombstoneKey(pubkeyHex: owner.pubkey, token: item.token)
                    )
                    recordDeleteDeviceLocked(pubkey: owner.pubkey, token: item.token)
                    removedDevice = true
                } else {
                    remaining.append(item)
                }
            }
            if removedDevice {
                devicesStateGeneration &+= 1
                if remaining.isEmpty {
                    devicesByPubkey.removeValue(forKey: owner.pubkey)
                } else {
                    devicesByPubkey[owner.pubkey] = remaining
                }
            }
        }

        if removedDevice {
            verifiedTombstones.insert(pairKey)
        }

        var mutated = removedDevice
        if let existingTombstone = tombstones[pairKey] {
            if deletedAt > existingTombstone {
                let isVerified = verifiedTombstones.contains(pairKey)
                setTombstoneLocked(key: pairKey, deletedAt: deletedAt, verified: isVerified)
                if isVerified {
                    mutated = true
                } else {
                    persistLocked(unmatchedOnly: true)
                }
            } else if removedDevice {
                verifiedTombstoneOrderHeap.push(key: pairKey, timestamp: existingTombstone)
                recordUpsertTombstoneLocked(pairKey: pairKey, deletedAt: existingTombstone, verified: true)
            }
        } else {
            // Only record tombstone if no strictly newer device registration exists.
            let newerDeviceExists = owner.map { owner in
                devicesByPubkey[owner.pubkey]?.contains(where: {
                    $0.token.caseInsensitiveCompare(owner.token) == .orderedSame && $0.updatedAt > deletedAt
                }) ?? false
            } ?? false
            if !newerDeviceExists && (removedDevice || verifiedTombstones.count < maxTombstones) {
                setTombstoneLocked(key: pairKey, deletedAt: deletedAt, verified: removedDevice)
                _ = trimTombstonesLocked()
                if verifiedTombstones.contains(pairKey) {
                    mutated = true
                } else if tombstones[pairKey] != nil {
                    persistLocked(unmatchedOnly: true)
                }
            }
        }

        return mutated
    }

    private struct PruneResult {
        let removedDevices: Int
        let removedPubkeys: Int
        let removedTombstones: Int
        let removedSeenEvents: Int

        var removedAny: Bool {
            removedDevices > 0 || removedTombstones > 0 || removedSeenEvents > 0
        }

        static let none = PruneResult(removedDevices: 0, removedPubkeys: 0, removedTombstones: 0, removedSeenEvents: 0)
    }

    @discardableResult
    private func pruneIfDueLocked(at date: Date, persistIfChanged: Bool) -> PruneResult {
        if let last = lastPruneAt, abs(date.timeIntervalSince(last)) < fullPruneMinIntervalSeconds {
            return .none
        }
        return pruneLockedDetailed(at: date, persistIfChanged: persistIfChanged)
    }

    private func pruneLockedDetailed(at date: Date, persistIfChanged: Bool) -> PruneResult {
        lastPruneAt = date
        var removedDevices = 0
        var removedPubkeys = 0
        while let top = deviceOrderHeap.minEntry {
            guard let owner = deviceOwnerByTombstoneKey[top.key],
                  let list = devicesByPubkey[owner.pubkey],
                  let idx = list.firstIndex(where: {
                      $0.token.caseInsensitiveCompare(owner.token) == .orderedSame
                  }),
                  list[idx].updatedAt == top.timestamp else {
                _ = deviceOrderHeap.popMin()
                continue
            }
            guard isExpired(top.timestamp, at: date) else {
                break
            }
            _ = deviceOrderHeap.popMin()
            let expiredDevice = list[idx]
            devicesDigestAcc.subtract(Self.deviceDigestEntry(pubkeyHex: owner.pubkey, device: expiredDevice))
            deviceOwnerByTombstoneKey.removeValue(forKey: top.key)
            recordDeleteDeviceLocked(pubkey: owner.pubkey, token: expiredDevice.token)
            var updatedList = list
            updatedList.remove(at: idx)
            removedDevices += 1
            if updatedList.isEmpty {
                devicesByPubkey.removeValue(forKey: owner.pubkey)
                removedPubkeys += 1
            } else {
                devicesByPubkey[owner.pubkey] = updatedList
            }
        }
        if deviceOrderHeap.count > max(1024, deviceOwnerByTombstoneKey.count * 2 + 128) {
            rebuildDeviceOrderHeapLocked()
        }
        if removedDevices > 0 {
            devicesStateGeneration &+= 1
        }
        if removedPubkeys > 0 {
            pubkeySetGeneration &+= 1
        }

        let removedTombstones = pruneTombstonesLocked(at: date)
        let removedSeenEvents = pruneSeenEventsLocked(at: date)
        pruneInFlightLocked(at: date)

        let result = PruneResult(
            removedDevices: removedDevices,
            removedPubkeys: removedPubkeys,
            removedTombstones: removedTombstones,
            removedSeenEvents: removedSeenEvents
        )
        if result.removedAny && persistIfChanged {
            persistLocked()
        }
        return result
    }

    private struct MultisetHash256 {
        var w0: UInt64 = 0
        var w1: UInt64 = 0
        var w2: UInt64 = 0
        var w3: UInt64 = 0

        mutating func add(_ digest: SHA256.Digest) {
            digest.withUnsafeBytes { raw in
                w0 &+= Self.readLE64(raw, offset: 0)
                w1 &+= Self.readLE64(raw, offset: 8)
                w2 &+= Self.readLE64(raw, offset: 16)
                w3 &+= Self.readLE64(raw, offset: 24)
            }
        }

        mutating func subtract(_ digest: SHA256.Digest) {
            digest.withUnsafeBytes { raw in
                w0 &-= Self.readLE64(raw, offset: 0)
                w1 &-= Self.readLE64(raw, offset: 8)
                w2 &-= Self.readLE64(raw, offset: 16)
                w3 &-= Self.readLE64(raw, offset: 24)
            }
        }

        private static func readLE64(_ raw: UnsafeRawBufferPointer, offset: Int) -> UInt64 {
            var value: UInt64 = 0
            for i in 0..<8 {
                value |= UInt64(raw[offset + i]) << (UInt64(i) * 8)
            }
            return value
        }

        var hexString: String {
            var bytes = [UInt8](repeating: 0, count: 32)
            for (wordIdx, word) in [w0, w1, w2, w3].enumerated() {
                let base = wordIdx * 8
                for i in 0..<8 {
                    bytes[base + i] = UInt8(truncatingIfNeeded: word >> (UInt64(i) * 8))
                }
            }
            return NIP98Verifier.lowercaseHex(bytes)
        }
    }

    private static func canonicalTimestampMicros(_ date: Date) -> Int64 {
        let micros = (date.timeIntervalSince1970 * 1_000_000.0).rounded()
        if !micros.isFinite { return 0 }
        if micros >= Double(Int64.max) { return Int64.max }
        if micros <= Double(Int64.min) { return Int64.min }
        return Int64(micros)
    }

    private static func hashUTF8String(_ s: String) -> SHA256.Digest {
        var copy = s
        return copy.withUTF8 { buf in
            var hasher = SHA256()
            hasher.update(bufferPointer: UnsafeRawBufferPointer(buf))
            return hasher.finalize()
        }
    }

    private static func deviceDigestEntry(pubkeyHex: String, device: DeviceRegistration) -> SHA256.Digest {
        let pk = pubkeyHex.lowercased()
        let line = "dev\0\(pk)\0\(device.token.lowercased())\0\(device.platform)\0\(device.bundleID ?? "")\0\(device.sandbox ? 1 : 0)\0\(device.silentOnly ? 1 : 0)\0\(canonicalTimestampMicros(device.updatedAt))"
        return hashUTF8String(line)
    }

    private static func tombstoneDigestEntry(pairKey: String, deletedAt: Date) -> SHA256.Digest {
        let line = "tomb\0\(pairKey)\0\(canonicalTimestampMicros(deletedAt))"
        return hashUTF8String(line)
    }

    private static func seenEventDigestEntry(seenKey: String, seenAt: Date) -> SHA256.Digest {
        let line = "seen\0\(seenKey)\0\(canonicalTimestampMicros(seenAt))"
        return hashUTF8String(line)
    }

    private static func computeDevicesDigest(_ devices: [String: [DeviceRegistration]]) -> String {
        var acc = MultisetHash256()
        for (pubkey, list) in devices {
            for d in list {
                acc.add(deviceDigestEntry(pubkeyHex: pubkey, device: d))
            }
        }
        return acc.hexString
    }

    private static func computeTombstonesDigest(_ tombstones: [String: Date]) -> String {
        var acc = MultisetHash256()
        for (pairKey, deletedAt) in tombstones {
            acc.add(tombstoneDigestEntry(pairKey: pairKey, deletedAt: deletedAt))
        }
        return acc.hexString
    }

    private static func computeSeenEventsDigest(_ seen: [String: Date]) -> String {
        var acc = MultisetHash256()
        for (seenKey, seenAt) in seen {
            acc.add(seenEventDigestEntry(seenKey: seenKey, seenAt: seenAt))
        }
        return acc.hexString
    }

    private static func logError(_ message: String) {
        fputs("RegistrationStore error: \(message)\n", stderr)
    }

    private static func sweepStaleTempFiles(near url: URL) {
        let dir = url.deletingLastPathComponent()
        let prefix = ".\(url.lastPathComponent).tmp."
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
            return
        }
        var swept = 0
        for entry in entries where entry.hasPrefix(prefix) {
            let staleURL = dir.appendingPathComponent(entry)
            if (try? FileManager.default.removeItem(at: staleURL)) != nil {
                swept += 1
            }
        }
        if swept > 0 {
            fputs("RegistrationStore: removed \(swept) stale temp snapshot file(s) on startup\n", stderr)
        }
    }

    private func replayLegacyWALLocked(from walURL: URL, at current: Date) -> Int {
        guard FileManager.default.fileExists(atPath: walURL.path) else {
            return 0
        }
        let data: Data
        do {
            data = try Data(contentsOf: walURL)
        } catch {
            let nsErr = error as NSError
            Self.logError("failed reading legacy WAL file (domain=\(nsErr.domain), code=\(nsErr.code))")
            return 0
        }
        guard !data.isEmpty else {
            return 0
        }
        let decoder = JSONDecoder()
        var replayed = 0
        let newline: UInt8 = 0x0A
        var lineStart = data.startIndex
        while lineStart < data.endIndex {
            let lineEnd = data[lineStart...].firstIndex(of: newline) ?? data.endIndex
            let hasNewline = lineEnd < data.endIndex
            let nextLineStart = hasNewline ? data.index(after: lineEnd) : data.endIndex
            let slice = data[lineStart..<lineEnd]
            lineStart = nextLineStart
            guard !slice.isEmpty else { continue }
            guard let record = try? decoder.decode(LegacyWALRecord.self, from: Data(slice)) else {
                // Stop cleanly at any partial/corrupt trailing line from an unclean crash.
                Self.logError("stopped legacy WAL replay at corrupt tail after \(replayed) record(s)")
                break
            }
            switch record {
            case .upsertDevice(let pubkey, let device):
                let normalizedPubkey = pubkey.lowercased()
                guard Self.isHexPubkey(normalizedPubkey) else { break }
                let existedBefore = devicesByPubkey[normalizedPubkey] != nil
                if case .merged = mergeDeviceLocked(pubkeyHex: normalizedPubkey, device: device, at: current) {
                    if !existedBefore && devicesByPubkey[normalizedPubkey] != nil {
                        pubkeySetGeneration &+= 1
                    }
                }
            case .seenEvent(let key, let seenAt):
                guard !key.isEmpty, !isSeenEventExpired(seenAt, at: current) else { break }
                let seenKey = Self.hashedSeenKey(key)
                if let hashes = seenEventHashesLocked(for: seenKey) {
                    insertPersistedSeenHashLocked(
                        eventHash: hashes.eventHash,
                        baseEventHash: hashes.baseEventHash,
                        seenAt: seenAt
                    )
                }
            case .tombstone(let pairKey, let deletedAt):
                guard let canonicalKey = Self.tombstoneDigest(fromStoredKey: pairKey) else { break }
                let owner = deviceOwnerByTombstoneKey[canonicalKey]
                let existedBefore = owner.map { devicesByPubkey[$0.pubkey] != nil } ?? false
                if mergeTombstoneLocked(key: canonicalKey, owner: owner, deletedAt: deletedAt, at: current) {
                    if let owner, existedBefore, devicesByPubkey[owner.pubkey] == nil {
                        pubkeySetGeneration &+= 1
                    }
                }
            }
            replayed += 1
        }
        return replayed
    }

    private func load() {
        guard let dbURL = databaseURL,
              let legacyJSONURL,
              let legacyWALURL else {
            return
        }
        Self.sweepStaleTempFiles(near: legacyJSONURL)
        let current = clock()
        let fm = FileManager.default
        let dbExists = fm.fileExists(atPath: dbURL.path)
        let legacyJSONExists = fm.fileExists(atPath: legacyJSONURL.path)
        let legacyWALExists = fm.fileExists(atPath: legacyWALURL.path)

        guard dbExists || legacyJSONExists || legacyWALExists else {
            let keyData = externalSeenEventKey ?? SQLiteRegistrationBacking.generateRandomHMACKeyData()
            lock.withLock {
                seenEventHMACKeyData = keyData
                seenEventHMACKey = SymmetricKey(data: keyData)
            }
            return
        }

        var loadedFromSQLite = false
        var migratedLegacyV1 = false
        if dbExists {
            do {
                let backing = try SQLiteRegistrationBacking(
                    databaseURL: dbURL,
                    externalHMACKeyData: externalSeenEventKey
                )
                let loaded = try backing.loadAllState()
                self.sqliteBacking = backing
                loadedFromSQLite = true
                migratedLegacyV1 = loaded.migratedLegacyV1
                lock.withLock {
                    isLoading = true
                    defer { isLoading = false }
                    seenEventHMACKeyData = loaded.hmacKeyData
                    seenEventHMACKey = SymmetricKey(data: loaded.hmacKeyData)
                    devicesByPubkey = loaded.devicesByPubkey.filter { Self.isHexPubkey($0.key) }
                    tombstones = loaded.tombstones
                    verifiedTombstones = loaded.verifiedTombstones
                    for (eventHash, row) in loaded.seenEvents {
                        insertPersistedSeenHashLocked(
                            eventHash: eventHash,
                            baseEventHash: row.baseEventHash,
                            seenAt: row.seenAt
                        )
                    }
                    rebuildDeviceIndexesLocked()
                    rebuildTombstoneHeapsLocked()
                    rebuildSeenIndexLocked()
                    rebuildDigestAccumulatorsLocked()
                    pubkeySetGeneration &+= 1
                    devicesStateGeneration &+= 1
                    tombstonesStateGeneration &+= 1
                    seenEventsStateGeneration &+= 1
                }
            } catch {
                Self.logError("failed opening/loading SQLite store: \(error)")
                let keyData = externalSeenEventKey ?? SQLiteRegistrationBacking.generateRandomHMACKeyData()
                lock.withLock {
                    seenEventHMACKeyData = keyData
                    seenEventHMACKey = SymmetricKey(data: keyData)
                }
                return
            }
        } else {
            let keyData = externalSeenEventKey ?? SQLiteRegistrationBacking.generateRandomHMACKeyData()
            lock.withLock {
                seenEventHMACKeyData = keyData
                seenEventHMACKey = SymmetricKey(data: keyData)
            }
        }

        if !migratedLegacyV1 && (legacyJSONExists || legacyWALExists) {
            migrateLegacyFiles(
                legacyJSONURL: legacyJSONURL,
                legacyWALURL: legacyWALURL,
                dbURL: dbURL,
                hadExistingSQLite: loadedFromSQLite,
                at: current
            )
        }

        lock.withLock {
            let trimmedSeen = trimSeenEventsLocked()
            let trimmedTombs = trimTombstonesLocked()
            let pruned = pruneLockedDetailed(at: current, persistIfChanged: false)
            if trimmedSeen || trimmedTombs || pruned.removedAny {
                persistLocked()
            }
        }
    }

    private func migrateLegacyFiles(
        legacyJSONURL: URL,
        legacyWALURL: URL,
        dbURL: URL,
        hadExistingSQLite: Bool,
        at current: Date
    ) {
        let fm = FileManager.default
        let baseExists = fm.fileExists(atPath: legacyJSONURL.path)
        let walExists = fm.fileExists(atPath: legacyWALURL.path)
        var decodedAnyLegacy = false

        if baseExists {
            let data: Data
            do {
                data = try Data(contentsOf: legacyJSONURL)
            } catch {
                let nsErr = error as NSError
                Self.logError("failed reading legacy snapshot (domain=\(nsErr.domain), code=\(nsErr.code))")
                return
            }
            if let decodedSnapshot = try? JSONDecoder().decode(RegistrationSnapshot.self, from: data) {
                decodedAnyLegacy = true
                lock.withLock {
                    isLoading = true
                    defer { isLoading = false }
                    for (rawPubkey, devices) in decodedSnapshot.devicesByPubkey {
                        let pubkey = rawPubkey.lowercased()
                        guard Self.isHexPubkey(pubkey) else { continue }
                        if hadExistingSQLite {
                            for device in devices {
                                _ = mergeDeviceLocked(pubkeyHex: pubkey, device: device, at: current)
                            }
                        } else {
                            devicesByPubkey[pubkey] = devices
                        }
                    }
                    for (storedKey, deletedAt) in decodedSnapshot.tombstones {
                        guard let pairKey = Self.tombstoneDigest(fromStoredKey: storedKey) else { continue }
                        tombstones[pairKey] = max(deletedAt, tombstones[pairKey] ?? deletedAt)
                        verifiedTombstones.insert(pairKey)
                    }
                    let unmatched = try? JSONDecoder().decode(DurableUnmatchedTombstones.self, from: data)
                    for (storedKey, deletedAt) in unmatched?.unmatchedTombstones ?? [:] {
                        guard let pairKey = Self.tombstoneDigest(fromStoredKey: storedKey),
                              !verifiedTombstones.contains(pairKey) else { continue }
                        tombstones[pairKey] = max(deletedAt, tombstones[pairKey] ?? deletedAt)
                    }
                    for (storedKey, seenAt) in decodedSnapshot.seenEventIDs {
                        let seenKey = Self.hashedSeenKey(storedKey)
                        if let hashes = seenEventHashesLocked(for: seenKey) {
                            insertPersistedSeenHashLocked(
                                eventHash: hashes.eventHash,
                                baseEventHash: hashes.baseEventHash,
                                seenAt: seenAt
                            )
                        }
                    }
                    rebuildDeviceIndexesLocked()
                    rebuildTombstoneHeapsLocked()
                    rebuildSeenIndexLocked()
                    rebuildDigestAccumulatorsLocked()
                }
            } else if let legacy = try? JSONDecoder().decode([String: [DeviceRegistration]].self, from: data) {
                decodedAnyLegacy = true
                lock.withLock {
                    isLoading = true
                    defer { isLoading = false }
                    for (rawPubkey, devices) in legacy {
                        let pubkey = rawPubkey.lowercased()
                        guard Self.isHexPubkey(pubkey) else { continue }
                        if hadExistingSQLite {
                            for device in devices {
                                _ = mergeDeviceLocked(pubkeyHex: pubkey, device: device, at: current)
                            }
                        } else {
                            devicesByPubkey[pubkey] = devices
                        }
                    }
                    rebuildDeviceIndexesLocked()
                    rebuildTombstoneHeapsLocked()
                    rebuildSeenIndexLocked()
                    rebuildDigestAccumulatorsLocked()
                }
            } else {
                Self.logError("failed decoding legacy snapshot JSON (bytes=\(data.count)); starting with empty store")
                if !walExists {
                    return
                }
            }
        }

        if walExists {
            let replayed: Int = lock.withLock {
                isLoading = true
                defer { isLoading = false }
                return replayLegacyWALLocked(from: legacyWALURL, at: current)
            }
            if replayed > 0 || decodedAnyLegacy {
                decodedAnyLegacy = true
            }
        }

        guard decodedAnyLegacy || walExists else { return }

        let (initialKeyData, fullSnapshot): (Data?, SQLiteFullSnapshot) = lock.withLock {
            isLoading = true
            defer { isLoading = false }
            _ = trimSeenEventsLocked()
            _ = trimTombstonesLocked()
            _ = pruneLockedDetailed(at: current, persistIfChanged: false)
            rebuildDeviceIndexesLocked()
            rebuildTombstoneHeapsLocked()
            rebuildSeenIndexLocked()
            rebuildDigestAccumulatorsLocked()
            pubkeySetGeneration &+= 1
            devicesStateGeneration &+= 1
            tombstonesStateGeneration &+= 1
            seenEventsStateGeneration &+= 1
            pendingMutations.removeAll(keepingCapacity: true)
            return (seenEventHMACKeyData, captureFullSQLiteSnapshotLocked(markMigratedLegacyV1: true))
        }

        do {
            let backing: SQLiteRegistrationBacking
            if let existing = sqliteBacking {
                backing = existing
            } else {
                let opened = try SQLiteRegistrationBacking(
                    databaseURL: dbURL,
                    initialHMACKeyData: initialKeyData,
                    externalHMACKeyData: externalSeenEventKey
                )
                self.sqliteBacking = opened
                backing = opened
            }
            try backing.replaceAllState(fullSnapshot, checkpointTruncate: true)
            Self.removeLegacyFiles(legacyJSONURL: legacyJSONURL, legacyWALURL: legacyWALURL)
            lock.withLock {
                isDirty = false
                needsFullSync = false
                pendingMutations.removeAll(keepingCapacity: true)
                hasUncheckpointedWrites = false
                pendingLegacyCleanup = false
            }
            fputs("RegistrationStore: migrated legacy JSON/WAL state into SQLite\n", stderr)
        } catch {
            Self.logError("failed migrating legacy JSON/WAL into SQLite: \(error)")
            lock.withLock {
                isDirty = true
                needsFullSync = true
                pendingLegacyCleanup = true
                pendingMutations.removeAll(keepingCapacity: true)
            }
        }
    }

    private static func removeLegacyFiles(legacyJSONURL: URL, legacyWALURL: URL) {
        let fm = FileManager.default
        if fm.fileExists(atPath: legacyJSONURL.path) {
            try? fm.removeItem(at: legacyJSONURL)
        }
        if fm.fileExists(atPath: legacyWALURL.path) {
            try? fm.removeItem(at: legacyWALURL)
        }
    }

    private func recordUpsertDeviceLocked(pubkey: String, device: DeviceRegistration) {
        guard databaseURL != nil, !needsFullSync else { return }
        pendingMutations.upsertDevice(pubkey: pubkey, device: device)
    }

    private func recordDeleteDeviceLocked(pubkey: String, token: String) {
        guard databaseURL != nil, !needsFullSync else { return }
        pendingMutations.deleteDevice(pubkey: pubkey, token: token)
    }

    private func recordUpsertTombstoneLocked(pairKey: String, deletedAt: Date, verified: Bool) {
        guard databaseURL != nil, !needsFullSync else { return }
        pendingMutations.upsertTombstone(pairKey: pairKey, deletedAt: deletedAt, verified: verified)
    }

    private func recordDeleteTombstoneLocked(pairKey: String) {
        guard databaseURL != nil, !needsFullSync else { return }
        pendingMutations.deleteTombstone(pairKey: pairKey)
    }

    private func recordUpsertSeenEventLocked(eventHash: String, baseEventHash: String, seenAt: Date) {
        guard databaseURL != nil, !needsFullSync else { return }
        pendingMutations.upsertSeenEvent(eventHash: eventHash, baseEventHash: baseEventHash, seenAt: seenAt)
    }

    private func recordDeleteSeenEventLocked(eventHash: String) {
        guard databaseURL != nil, !needsFullSync else { return }
        pendingMutations.deleteSeenEvent(eventHash: eventHash)
    }

    private func captureFullSQLiteSnapshotLocked(markMigratedLegacyV1: Bool) -> SQLiteFullSnapshot {
        var deviceRows: [(pubkey: String, device: DeviceRegistration)] = []
        deviceRows.reserveCapacity(deviceOwnerByTombstoneKey.count)
        for (pubkey, devices) in devicesByPubkey {
            for device in devices {
                deviceRows.append((pubkey: pubkey, device: device))
            }
        }

        var tombstoneRows: [(pairKey: String, deletedAt: Date, verified: Bool)] = []
        tombstoneRows.reserveCapacity(tombstones.count)
        for (pairKey, deletedAt) in tombstones {
            tombstoneRows.append((
                pairKey: pairKey,
                deletedAt: deletedAt,
                verified: verifiedTombstones.contains(pairKey)
            ))
        }

        var seenByHash: [String: (baseEventHash: String, seenAt: Date)] = [:]
        seenByHash.reserveCapacity(persistedSeenHashes.count + seenEventTimestamps.count)
        for (eventHash, seenAt) in persistedSeenHashes {
            let baseHash = persistedBaseHashByEventHash[eventHash] ?? eventHash
            seenByHash[eventHash] = (baseEventHash: baseHash, seenAt: seenAt)
        }
        for (seenKey, seenAt) in seenEventTimestamps {
            guard let hashes = seenEventHashesLocked(for: seenKey) else { continue }
            if let existing = seenByHash[hashes.eventHash], existing.seenAt >= seenAt {
                continue
            }
            seenByHash[hashes.eventHash] = (baseEventHash: hashes.baseEventHash, seenAt: seenAt)
        }
        let seenRows = seenByHash.map { (eventHash: $0.key, baseEventHash: $0.value.baseEventHash, seenAt: $0.value.seenAt) }

        return SQLiteFullSnapshot(
            devices: deviceRows,
            tombstones: tombstoneRows,
            seenEvents: seenRows,
            markMigratedLegacyV1: markMigratedLegacyV1
        )
    }

    private func persistLocked(unmatchedOnly: Bool = false) {
        guard databaseURL != nil, !isLoading else { return }
        isDirty = true
        if let scheduledPersistWorkItem {
            // Coalesce churn from unmatched IDs without holding up verified work.
            guard !unmatchedOnly, scheduledPersistIsUnmatchedOnly else { return }
            scheduledPersistWorkItem.cancel()
        }
        let workItem = DispatchWorkItem { [weak self] in
            self?.writeChangesToDiskIfDirty(forceCheckpoint: false)
        }
        scheduledPersistWorkItem = workItem
        scheduledPersistIsUnmatchedOnly = unmatchedOnly
        let delay = unmatchedOnly
            ? max(persistDebounceInterval, Self.unmatchedPersistDebounceSeconds)
            : persistDebounceInterval
        ioQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func writeChangesToDiskIfDirty(forceCheckpoint: Bool) {
        guard let dbURL = databaseURL else { return }
        let action: PersistAction = lock.withLock {
            scheduledPersistWorkItem = nil
            if !isDirty {
                if forceCheckpoint && hasUncheckpointedWrites {
                    hasUncheckpointedWrites = false
                    return .checkpointOnly
                }
                return .none
            }
            isDirty = false
            let shouldMarkLegacy = pendingLegacyCleanup
            if needsFullSync {
                needsFullSync = false
                pendingMutations.removeAll(keepingCapacity: true)
                return .fullSync(
                    captureFullSQLiteSnapshotLocked(markMigratedLegacyV1: shouldMarkLegacy),
                    markMigratedLegacy: shouldMarkLegacy
                )
            }
            let batch = pendingMutations
            pendingMutations.removeAll(keepingCapacity: true)
            if batch.isEmpty {
                if forceCheckpoint && hasUncheckpointedWrites {
                    hasUncheckpointedWrites = false
                    return .checkpointOnly
                }
                return .none
            }
            return .incremental(batch, markMigratedLegacy: shouldMarkLegacy)
        }

        switch action {
        case .none:
            return
        case .checkpointOnly:
            if let backing = sqliteBacking {
                _ = backing.checkpoint(truncate: true)
            }
            return
        case .incremental(let batch, let markMigratedLegacy):
            guard let (backing, adoptedDifferentKey) = ensureSQLiteBackingOpen(at: dbURL) else {
                markPersistFailedLocked()
                return
            }
            do {
                let didTruncate: Bool
                if adoptedDifferentKey {
                    let fullSnap = lock.withLock {
                        captureFullSQLiteSnapshotLocked(markMigratedLegacyV1: markMigratedLegacy)
                    }
                    try backing.replaceAllState(fullSnap, checkpointTruncate: true)
                    didTruncate = true
                } else {
                    try backing.applyMutations(batch, checkpointTruncate: forceCheckpoint)
                    didTruncate = forceCheckpoint || batch.hasDeviceDeletion
                }
                if markMigratedLegacy, let legacyJSONURL, let legacyWALURL {
                    Self.removeLegacyFiles(legacyJSONURL: legacyJSONURL, legacyWALURL: legacyWALURL)
                }
                lock.withLock {
                    completedDiskWrites += 1
                    hasUncheckpointedWrites = !didTruncate
                    if markMigratedLegacy {
                        pendingLegacyCleanup = false
                    }
                }
            } catch {
                Self.logError("SQLite incremental write failed: \(error)")
                markPersistFailedLocked()
            }
        case .fullSync(let snapshot, let markMigratedLegacy):
            guard let (backing, adoptedDifferentKey) = ensureSQLiteBackingOpen(at: dbURL) else {
                markPersistFailedLocked()
                return
            }
            do {
                let effectiveSnapshot: SQLiteFullSnapshot
                if adoptedDifferentKey {
                    effectiveSnapshot = lock.withLock {
                        captureFullSQLiteSnapshotLocked(markMigratedLegacyV1: markMigratedLegacy)
                    }
                } else {
                    effectiveSnapshot = snapshot
                }
                try backing.replaceAllState(effectiveSnapshot, checkpointTruncate: true)
                if markMigratedLegacy, let legacyJSONURL, let legacyWALURL {
                    Self.removeLegacyFiles(legacyJSONURL: legacyJSONURL, legacyWALURL: legacyWALURL)
                }
                lock.withLock {
                    completedDiskWrites += 1
                    hasUncheckpointedWrites = false
                    if markMigratedLegacy {
                        pendingLegacyCleanup = false
                    }
                }
            } catch {
                Self.logError("SQLite full sync write failed: \(error)")
                markPersistFailedLocked()
            }
        }
    }

    private func ensureSQLiteBackingOpen(at dbURL: URL) -> (backing: SQLiteRegistrationBacking, adoptedDifferentKey: Bool)? {
        if let existing = sqliteBacking {
            return (existing, false)
        }
        let initialKeyData = lock.withLock { seenEventHMACKeyData }
        do {
            let opened = try SQLiteRegistrationBacking(
                databaseURL: dbURL,
                initialHMACKeyData: initialKeyData,
                externalHMACKeyData: externalSeenEventKey
            )
            self.sqliteBacking = opened
            var adoptedDifferent = false
            if let initialKeyData, opened.hmacKeyData != initialKeyData {
                adoptedDifferent = true
                lock.withLock {
                    seenEventHMACKeyData = opened.hmacKeyData
                    seenEventHMACKey = opened.hmacKey
                }
            }
            return (opened, adoptedDifferent)
        } catch {
            Self.logError("failed opening SQLite database: \(error)")
            return nil
        }
    }

    private func markPersistFailedLocked() {
        lock.withLock {
            isDirty = true
            needsFullSync = true
            pendingMutations.removeAll(keepingCapacity: true)
        }
    }
}
