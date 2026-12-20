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

    private enum WALRecord: Codable {
        case upsertDevice(pubkey: String, device: DeviceRegistration)
        case seenEvent(key: String, seenAt: Date)
        case tombstone(pairKey: String, deletedAt: Date)
    }

    private enum PersistAction {
        case none
        case fullSnapshot(DurableRegistrationSnapshot)
        case appendWAL([WALRecord])
    }

    /// Disk format extending `RegistrationSnapshot` without promoting unmatched
    /// tombstones to verified on restart. Older readers ignore `unmatchedTombstones`.
    private struct DurableRegistrationSnapshot: Encodable {
        let devicesByPubkey: [String: [DeviceRegistration]]
        let tombstones: [String: Date]
        let seenEventIDs: [String: Date]
        let unmatchedTombstones: [String: Date]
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
    private let walURL: URL?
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
    private var isDirty = false
    private var hasBaseSnapshotOnDisk = false
    private var needsFullSnapshot = true
    private var pendingWALRecords: [WALRecord] = []
    private var walRecordsSinceSnapshot = 0
    private var walBytesSinceSnapshot = 0
    private var scheduledPersistWorkItem: DispatchWorkItem?
    private var scheduledPersistIsUnmatchedOnly = false
    private static let unmatchedPersistDebounceSeconds: TimeInterval = 5
    private var completedDiskWrites = 0
    private static let maxSeenEvents = 8192
    private static let maxDevicesPerPubkey = 8
    private static let inFlightDeliveryTTL: TimeInterval = 60
    private static let walCompactionRecordThreshold = 512
    private static let walCompactionByteThreshold = 256 * 1024

    public init(
        persistenceURL: URL? = nil,
        registrationTTL: TimeInterval = defaultRegistrationTTL,
        seenEventTTL: TimeInterval = defaultSeenEventTTL,
        maxPubkeys: Int = defaultMaxPubkeys,
        replicationHeadroom: Int? = nil,
        maxTombstones: Int = defaultMaxTombstones,
        persistDebounceInterval: TimeInterval = defaultPersistDebounceInterval,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.persistenceURL = persistenceURL
        self.walURL = persistenceURL.map { url in
            url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).wal")
        }
        self.persistDebounceInterval = max(0.01, persistDebounceInterval)
        let clampedRegTTL = max(60, registrationTTL)
        let clampedSeenTTL = max(60, seenEventTTL)
        self.registrationTTL = clampedRegTTL
        self.seenEventTTL = clampedSeenTTL
        let clampedMaxPubkeys = max(1, maxPubkeys)
        self.maxPubkeys = clampedMaxPubkeys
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

    internal var diskWriteCount: Int {
        lock.withLock { completedDiskWrites }
    }

    internal func currentTime() -> Date {
        clock()
    }

    /// Synchronously flushes any pending coalesced registration snapshot to disk outside `lock`
    /// and waits for any in-flight background write to finish. Call on graceful shutdown and in tests.
    public func flush() {
        guard persistenceURL != nil else { return }
        let pendingItem: DispatchWorkItem? = lock.withLock {
            let item = scheduledPersistWorkItem
            scheduledPersistWorkItem = nil
            return item
        }
        pendingItem?.cancel()
        ioQueue.sync {
            self.writeSnapshotToDiskIfDirty(forceFullSnapshot: true)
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

    public enum RegisterResult: Equatable, Sendable {
        case registered(isNewPubkey: Bool, device: DeviceRegistration)
        case capacityReached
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
            recordWALLocked(.upsertDevice(pubkey: key, device: effectiveDevice))
            persistLocked()
            return .registered(isNewPubkey: !existed, device: effectiveDevice)
        }
    }

    @discardableResult
    public func register(pubkeyHex: String, device: DeviceRegistration, now: Date? = nil) -> Bool {
        switch registerChecked(pubkeyHex: pubkeyHex, device: device, now: now) {
        case .registered(let isNewPubkey, _):
            return isNewPubkey
        case .capacityReached:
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
                markNeedsFullSnapshotLocked()
                persistLocked()
                return true
            }

            if let existingTombstone = tombstones[pairKey] {
                if current > existingTombstone {
                    let isVerified = verifiedTombstones.contains(pairKey)
                    setTombstoneLocked(key: pairKey, deletedAt: current, verified: isVerified)
                    markNeedsFullSnapshotLocked()
                    persistLocked(unmatchedOnly: !isVerified)
                }
            } else if verifiedTombstones.count < maxTombstones {
                setTombstoneLocked(key: pairKey, deletedAt: current, verified: false)
                _ = trimTombstonesLocked()
                if tombstones[pairKey] != nil {
                    markNeedsFullSnapshotLocked()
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
            if pruneResult.removedDevices > 0 {
                markNeedsFullSnapshotLocked()
            }
            if devicesByPubkey[key] == nil && devicesByPubkey.count >= replicationMaxPubkeys {
                let capPrune = pruneLockedDetailed(at: current, persistIfChanged: false)
                if capPrune.removedAny { mutated = true }
                if capPrune.removedDevices > 0 { markNeedsFullSnapshotLocked() }
                if capPrune.removedPubkeys > 0 { pubkeySetChanged = true }
            }
            let existedBefore = devicesByPubkey[key] != nil
            var capacityRejected = false
            switch mergeDeviceLocked(pubkeyHex: key, device: device, at: current) {
            case .merged:
                mutated = true
                recordWALLocked(.upsertDevice(pubkey: key, device: device))
                if !existedBefore && devicesByPubkey[key] != nil {
                    pubkeySetGeneration &+= 1
                    pubkeySetChanged = true
                }
            case .promotedTombstone:
                mutated = true
                markNeedsFullSnapshotLocked()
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
                markNeedsFullSnapshotLocked()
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
            var forceFullSnapshot = pruneResult.removedAny
            var walBatch: [WALRecord] = []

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
                    forceFullSnapshot = true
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
                        forceFullSnapshot = true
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
                        if !forceFullSnapshot && walBatch.count < 64 {
                            walBatch.append(.upsertDevice(pubkey: pubkey, device: device))
                        } else {
                            forceFullSnapshot = true
                        }
                    case .promotedTombstone:
                        mutated = true
                        forceFullSnapshot = true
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
                if seenEventTimestamps.count >= Self.maxSeenEvents,
                   let oldest = oldestLiveSeenTimestampLocked(),
                   isSeenEventExpired(oldest, at: current) {
                    if pruneSeenEventsLocked(at: current) > 0 {
                        mutated = true
                        forceFullSnapshot = true
                    }
                }
                for (storedKey, seenAt) in remote.seenEventIDs {
                    guard !storedKey.isEmpty, !isSeenEventExpired(seenAt, at: current) else { continue }
                    // Fast cutoff at capacity: strictly older than the minimum live timestamp
                    // can neither update an existing key nor survive eviction.
                    if seenEventTimestamps.count >= Self.maxSeenEvents,
                       let oldest = oldestLiveSeenTimestampLocked(),
                       seenAt < oldest {
                        continue
                    }
                    let eventID = Self.hashedSeenKey(storedKey)
                    if let existing = seenEventTimestamps[eventID] {
                        if seenAt > existing {
                            insertSeenKeyLocked(eventID, at: seenAt)
                            mutated = true
                            if !forceFullSnapshot && walBatch.count < 64 {
                                walBatch.append(.seenEvent(key: eventID, seenAt: seenAt))
                            } else {
                                forceFullSnapshot = true
                            }
                        }
                    } else {
                        insertSeenKeyLocked(eventID, at: seenAt)
                        if seenEventTimestamps.count > Self.maxSeenEvents {
                            _ = trimSeenEventsLocked()
                        }
                        mutated = true
                        if !forceFullSnapshot && walBatch.count < 64 {
                            walBatch.append(.seenEvent(key: eventID, seenAt: seenAt))
                        } else {
                            forceFullSnapshot = true
                        }
                    }
                }
                if trimSeenEventsLocked() {
                    mutated = true
                }
            }

            if mutated {
                if forceFullSnapshot {
                    markNeedsFullSnapshotLocked()
                } else {
                    for rec in walBatch {
                        recordWALLocked(rec)
                    }
                }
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
        if let existing = tombstones[key] {
            if existing == deletedAt {
                if verified && !wasVerified {
                    verifiedTombstoneOrderHeap.push(key: key, timestamp: deletedAt)
                }
                return
            }
            tombstonesDigestAcc.subtract(Self.tombstoneDigestEntry(pairKey: key, deletedAt: existing))
        }
        tombstones[key] = deletedAt
        tombstonesDigestAcc.add(Self.tombstoneDigestEntry(pairKey: key, deletedAt: deletedAt))
        tombstoneOrderHeap.push(key: key, timestamp: deletedAt)
        if verified || wasVerified {
            verifiedTombstoneOrderHeap.push(key: key, timestamp: deletedAt)
        } else {
            unmatchedTombstoneOrderHeap.push(key: key, timestamp: deletedAt)
        }
        tombstonesStateGeneration &+= 1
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
        }
    }

    private func insertSeenKeyLocked(_ key: String, at timestamp: Date) {
        if let existing = seenEventTimestamps[key] {
            if existing == timestamp { return }
            seenEventsDigestAcc.subtract(Self.seenEventDigestEntry(seenKey: key, seenAt: existing))
        }
        seenEventTimestamps[key] = timestamp
        seenEventsDigestAcc.add(Self.seenEventDigestEntry(seenKey: key, seenAt: timestamp))
        seenKeysByEventID[Self.baseEventID(fromSeenKey: key), default: []].insert(key)
        seenOrderHeap.push(key: key, timestamp: timestamp)
        seenEventsStateGeneration &+= 1
    }

    private func removeSeenKeyLocked(_ key: String) {
        if let removed = seenEventTimestamps.removeValue(forKey: key) {
            seenEventsDigestAcc.subtract(Self.seenEventDigestEntry(seenKey: key, seenAt: removed))
            seenEventsStateGeneration &+= 1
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

    private func oldestLiveSeenTimestampLocked() -> Date? {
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

    private func rebuildSeenIndexLocked() {
        var rebuilt: [String: Set<String>] = [:]
        rebuilt.reserveCapacity(seenEventTimestamps.count)
        for key in seenEventTimestamps.keys {
            rebuilt[Self.baseEventID(fromSeenKey: key), default: []].insert(key)
        }
        seenKeysByEventID = rebuilt
        seenOrderHeap.rebuild(from: seenEventTimestamps)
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
            recordWALLocked(.seenEvent(key: pairKey, seenAt: current))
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
            insertSeenKeyLocked(eventID, at: current)
            _ = trimSeenEventsLocked()
            recordWALLocked(.seenEvent(key: eventID, seenAt: current))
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
        markNeedsFullSnapshotLocked()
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
        guard seenEventTimestamps.count > Self.maxSeenEvents else {
            if seenOrderHeap.count > max(Self.maxSeenEvents * 2, seenEventTimestamps.count * 2 + 128) {
                seenOrderHeap.rebuild(from: seenEventTimestamps)
            }
            return false
        }
        var evicted = false
        while seenEventTimestamps.count > Self.maxSeenEvents {
            if let entry = seenOrderHeap.popMin() {
                if seenEventTimestamps[entry.key] == entry.timestamp {
                    removeSeenKeyLocked(entry.key)
                    evicted = true
                }
            } else {
                seenOrderHeap.rebuild(from: seenEventTimestamps)
                guard let entry = seenOrderHeap.popMin() else { break }
                if seenEventTimestamps[entry.key] == entry.timestamp {
                    removeSeenKeyLocked(entry.key)
                    evicted = true
                }
            }
        }
        if seenOrderHeap.count > max(Self.maxSeenEvents * 2, seenEventTimestamps.count * 2 + 128) {
            seenOrderHeap.rebuild(from: seenEventTimestamps)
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
            }
            list.removeFirst(overflow)
        }
        devicesByPubkey[pubkeyHex] = list
        for active in list {
            if active.token.caseInsensitiveCompare(device.token) == .orderedSame {
                let pairKey = Self.tombstoneKey(pubkeyHex: pubkeyHex, token: active.token)
                deviceOwnerByTombstoneKey[pairKey] = (pubkeyHex, active.token)
                deviceOrderHeap.push(key: pairKey, timestamp: active.updatedAt)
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
                    markNeedsFullSnapshotLocked()
                    persistLocked(unmatchedOnly: true)
                }
            } else if removedDevice {
                verifiedTombstoneOrderHeap.push(key: pairKey, timestamp: existingTombstone)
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
                    markNeedsFullSnapshotLocked()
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
        if result.removedAny {
            if removedDevices > 0 || removedTombstones > 0 {
                markNeedsFullSnapshotLocked()
            }
            if persistIfChanged {
                persistLocked()
            }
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

    private static func truncateWAL(at walURL: URL, toBytes length: Int) -> Bool {
        guard length >= 0 else { return false }
        #if canImport(Darwin) || canImport(Glibc)
        let fd = walURL.path.withCString { pathPtr in
            open(pathPtr, O_WRONLY)
        }
        guard fd >= 0 else {
            let err = errno
            logError("failed opening WAL file for truncation (errno=\(err))")
            return false
        }
        var fdClosed = false
        defer {
            if !fdClosed {
                _ = close(fd)
            }
        }
        while ftruncate(fd, off_t(length)) < 0 {
            let err = errno
            if err == EINTR { continue }
            logError("ftruncate failed on WAL file (errno=\(err))")
            return false
        }
        while fsync(fd) < 0 {
            let err = errno
            if err == EINTR { continue }
            if err == EINVAL || err == EOPNOTSUPP || err == EROFS {
                break
            }
            logError("fsync failed after WAL truncation (errno=\(err))")
            return false
        }
        let closeRC = close(fd)
        fdClosed = true
        guard closeRC == 0 else {
            let err = errno
            logError("close failed after WAL truncation (errno=\(err))")
            return false
        }
        return true
        #else
        do {
            let handle = try FileHandle(forUpdating: walURL)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(length))
            return true
        } catch {
            let nsErr = error as NSError
            logError("failed truncating WAL file (domain=\(nsErr.domain), code=\(nsErr.code))")
            return false
        }
        #endif
    }

    private func replayWALLocked(
        from walURL: URL,
        at current: Date
    ) -> (records: Int, bytes: Int, needsFullSnapshot: Bool) {
        guard FileManager.default.fileExists(atPath: walURL.path) else {
            return (0, 0, false)
        }
        let data: Data
        do {
            data = try Data(contentsOf: walURL)
        } catch {
            let nsErr = error as NSError
            Self.logError("failed reading WAL file (domain=\(nsErr.domain), code=\(nsErr.code))")
            return (0, 0, true)
        }
        guard !data.isEmpty else {
            return (0, 0, false)
        }
        let decoder = JSONDecoder()
        var replayed = 0
        let newline: UInt8 = 0x0A
        var lineStart = data.startIndex
        var validEndOffset = data.startIndex
        var hadCorruptTail = false
        var hadUnterminatedLine = false
        while lineStart < data.endIndex {
            let lineEnd = data[lineStart...].firstIndex(of: newline) ?? data.endIndex
            let hasNewline = lineEnd < data.endIndex
            let nextLineStart = hasNewline ? data.index(after: lineEnd) : data.endIndex
            let slice = data[lineStart..<lineEnd]
            lineStart = nextLineStart
            guard !slice.isEmpty else {
                if hasNewline {
                    validEndOffset = nextLineStart
                }
                continue
            }
            guard let record = try? decoder.decode(WALRecord.self, from: Data(slice)) else {
                // Stop cleanly at any partial/corrupt trailing line from an unclean crash.
                hadCorruptTail = true
                break
            }
            switch record {
            case .upsertDevice(let pubkey, let device):
                let normalizedPubkey = pubkey.lowercased()
                let existedBefore = devicesByPubkey[normalizedPubkey] != nil
                if case .merged = mergeDeviceLocked(pubkeyHex: normalizedPubkey, device: device, at: current) {
                    if !existedBefore && devicesByPubkey[normalizedPubkey] != nil {
                        pubkeySetGeneration &+= 1
                    }
                }
            case .seenEvent(let key, let seenAt):
                guard !key.isEmpty, !isSeenEventExpired(seenAt, at: current) else { break }
                let seenKey = Self.hashedSeenKey(key)
                if let existing = seenEventTimestamps[seenKey] {
                    if seenAt > existing {
                        insertSeenKeyLocked(seenKey, at: seenAt)
                    }
                } else {
                    insertSeenKeyLocked(seenKey, at: seenAt)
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
            if hasNewline {
                validEndOffset = nextLineStart
            } else {
                hadUnterminatedLine = true
            }
        }
        if hadCorruptTail {
            let validByteCount = data.distance(from: data.startIndex, to: validEndOffset)
            if Self.truncateWAL(at: walURL, toBytes: validByteCount) {
                Self.logError("truncated corrupt WAL tail from \(data.count) to \(validByteCount) bytes")
                return (replayed, validByteCount, false)
            }
            // Fall back to forcing a full snapshot compaction before allowing any WAL appends.
            return (replayed, data.count, true)
        }
        if hadUnterminatedLine {
            // The final valid record lacked a trailing newline; compact via full snapshot
            // before accepting append-only writes so the next record cannot concatenate onto it.
            return (replayed, data.count, true)
        }
        return (replayed, data.count, false)
    }

    private func load() {
        guard let url = persistenceURL else {
            return
        }
        Self.sweepStaleTempFiles(near: url)
        let current = clock()
        let baseExists = FileManager.default.fileExists(atPath: url.path)
        let walExists = walURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        guard baseExists || walExists else {
            return
        }

        if baseExists {
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                let nsErr = error as NSError
                Self.logError("failed reading persisted snapshot (domain=\(nsErr.domain), code=\(nsErr.code))")
                return
            }
            if let decodedSnapshot = try? JSONDecoder().decode(RegistrationSnapshot.self, from: data) {
                lock.withLock {
                    devicesByPubkey = decodedSnapshot.devicesByPubkey.filter { Self.isHexPubkey($0.key) }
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
                        seenEventTimestamps[seenKey] = max(seenAt, seenEventTimestamps[seenKey] ?? seenAt)
                    }
                    hasBaseSnapshotOnDisk = true
                    needsFullSnapshot = false
                    // Rewrite a file from an older version: plain-text keys, or a pubkey that is not hex.
                    if devicesByPubkey.count != decodedSnapshot.devicesByPubkey.count
                        || verifiedTombstones != Set(decodedSnapshot.tombstones.keys)
                        || Set(seenEventTimestamps.keys) != Set(decodedSnapshot.seenEventIDs.keys) {
                        markNeedsFullSnapshotLocked()
                        persistLocked()
                    }
                    rebuildDeviceIndexesLocked()
                    rebuildTombstoneHeapsLocked()
                    rebuildSeenIndexLocked()
                    rebuildDigestAccumulatorsLocked()
                    if let walURL, walExists {
                        let replayed = replayWALLocked(from: walURL, at: current)
                        walRecordsSinceSnapshot = replayed.records
                        walBytesSinceSnapshot = replayed.bytes
                        if replayed.needsFullSnapshot {
                            markNeedsFullSnapshotLocked()
                            persistLocked()
                        }
                    }
                    pubkeySetGeneration &+= 1
                    devicesStateGeneration &+= 1
                    tombstonesStateGeneration &+= 1
                    seenEventsStateGeneration &+= 1
                    _ = trimSeenEventsLocked()
                    _ = trimTombstonesLocked()
                    _ = pruneLockedDetailed(at: current, persistIfChanged: true)
                }
                return
            } else if let legacy = try? JSONDecoder().decode([String: [DeviceRegistration]].self, from: data) {
                // Backwards-compatible migration from pre-cluster single-region volumes.
                lock.withLock {
                    devicesByPubkey = legacy.filter { Self.isHexPubkey($0.key) }
                    tombstones = [:]
                    verifiedTombstones = []
                    rebuildTombstoneHeapsLocked()
                    seenEventTimestamps = [:]
                    seenKeysByEventID = [:]
                    seenOrderHeap.rebuild(from: [:])
                    hasBaseSnapshotOnDisk = true
                    needsFullSnapshot = false
                    rebuildDeviceIndexesLocked()
                    rebuildDigestAccumulatorsLocked()
                    if let walURL, walExists {
                        let replayed = replayWALLocked(from: walURL, at: current)
                        walRecordsSinceSnapshot = replayed.records
                        walBytesSinceSnapshot = replayed.bytes
                        if replayed.needsFullSnapshot {
                            markNeedsFullSnapshotLocked()
                            persistLocked()
                        }
                    }
                    pubkeySetGeneration &+= 1
                    devicesStateGeneration &+= 1
                    tombstonesStateGeneration &+= 1
                    seenEventsStateGeneration &+= 1
                    _ = pruneLockedDetailed(at: current, persistIfChanged: true)
                }
                return
            } else {
                Self.logError("failed decoding persisted snapshot JSON (bytes=\(data.count)); starting with empty store")
            }
        }

        if let walURL, walExists {
            lock.withLock {
                let replayed = replayWALLocked(from: walURL, at: current)
                walRecordsSinceSnapshot = replayed.records
                walBytesSinceSnapshot = replayed.bytes
                if replayed.needsFullSnapshot {
                    markNeedsFullSnapshotLocked()
                    persistLocked()
                }
                if replayed.records > 0 {
                    pubkeySetGeneration &+= 1
                    devicesStateGeneration &+= 1
                    tombstonesStateGeneration &+= 1
                    seenEventsStateGeneration &+= 1
                    _ = trimSeenEventsLocked()
                    _ = trimTombstonesLocked()
                    _ = pruneLockedDetailed(at: current, persistIfChanged: true)
                }
            }
        }
    }

    private func markNeedsFullSnapshotLocked() {
        needsFullSnapshot = true
        if !pendingWALRecords.isEmpty {
            pendingWALRecords.removeAll(keepingCapacity: true)
        }
    }

    private func recordWALLocked(_ record: WALRecord) {
        guard persistenceURL != nil, hasBaseSnapshotOnDisk, !needsFullSnapshot else { return }
        pendingWALRecords.append(record)
        if pendingWALRecords.count >= Self.walCompactionRecordThreshold {
            markNeedsFullSnapshotLocked()
        }
    }

    private func persistLocked(unmatchedOnly: Bool = false) {
        guard persistenceURL != nil else { return }
        isDirty = true
        if let scheduledPersistWorkItem {
            // Coalesce churn from unmatched IDs without holding up verified work.
            guard !unmatchedOnly, scheduledPersistIsUnmatchedOnly else { return }
            scheduledPersistWorkItem.cancel()
        }
        let workItem = DispatchWorkItem { [weak self] in
            self?.writeSnapshotToDiskIfDirty(forceFullSnapshot: false)
        }
        scheduledPersistWorkItem = workItem
        scheduledPersistIsUnmatchedOnly = unmatchedOnly
        let delay = unmatchedOnly
            ? max(persistDebounceInterval, Self.unmatchedPersistDebounceSeconds)
            : persistDebounceInterval
        ioQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func writeSnapshotToDiskIfDirty(forceFullSnapshot: Bool = false) {
        guard let url = persistenceURL else { return }
        let action: PersistAction = lock.withLock {
            scheduledPersistWorkItem = nil
            let hasPendingWALToCompact = forceFullSnapshot && walRecordsSinceSnapshot > 0
            guard isDirty || hasPendingWALToCompact else { return .none }
            let shouldWriteFull = forceFullSnapshot
                || !hasBaseSnapshotOnDisk
                || needsFullSnapshot
                || pendingWALRecords.isEmpty
                || (walRecordsSinceSnapshot + pendingWALRecords.count) >= Self.walCompactionRecordThreshold
                || walBytesSinceSnapshot >= Self.walCompactionByteThreshold
            isDirty = false
            if shouldWriteFull {
                needsFullSnapshot = false
                pendingWALRecords.removeAll(keepingCapacity: true)
                return .fullSnapshot(
                    DurableRegistrationSnapshot(
                        devicesByPubkey: devicesByPubkey,
                        tombstones: tombstones.filter { verifiedTombstones.contains($0.key) },
                        seenEventIDs: seenEventTimestamps,
                        unmatchedTombstones: tombstones.filter { !verifiedTombstones.contains($0.key) }
                    )
                )
            } else {
                let batch = pendingWALRecords
                pendingWALRecords.removeAll(keepingCapacity: true)
                return .appendWAL(batch)
            }
        }
        switch action {
        case .none:
            return
        case .fullSnapshot(let snapshot):
            let written = Self.writeSnapshot(snapshot, to: url)
            if written, let walURL {
                _ = walURL.path.withCString { unlink($0) }
            }
            lock.withLock {
                if written {
                    completedDiskWrites += 1
                    hasBaseSnapshotOnDisk = true
                    walRecordsSinceSnapshot = 0
                    walBytesSinceSnapshot = 0
                } else {
                    // Keep the change pending for the next write or flush. The file
                    // on disk can still hold plain-text keys.
                    isDirty = true
                    markNeedsFullSnapshotLocked()
                }
            }
        case .appendWAL(let batch):
            guard let walURL else { return }
            let appendedBytes = Self.appendWALRecords(batch, to: walURL)
            lock.withLock {
                if let bytes = appendedBytes {
                    completedDiskWrites += 1
                    walRecordsSinceSnapshot += batch.count
                    walBytesSinceSnapshot += bytes
                } else {
                    isDirty = true
                    markNeedsFullSnapshotLocked()
                }
            }
        }
    }

    private static func appendWALRecords(_ records: [WALRecord], to walURL: URL) -> Int? {
        guard !records.isEmpty else { return 0 }
        let encoder = JSONEncoder()
        var payload = Data()
        payload.reserveCapacity(records.count * 160)
        for record in records {
            guard let line = try? encoder.encode(record) else {
                logError("failed encoding WAL record")
                return nil
            }
            payload.append(line)
            payload.append(0x0A)
        }
        #if canImport(Darwin) || canImport(Glibc)
        let fd = walURL.path.withCString { pathPtr in
            open(pathPtr, O_WRONLY | O_CREAT | O_APPEND, mode_t(0o600))
        }
        guard fd >= 0 else {
            let err = errno
            logError("failed opening WAL file (errno=\(err))")
            return nil
        }
        var fdClosed = false
        defer {
            if !fdClosed {
                _ = close(fd)
            }
        }
        _ = fchmod(fd, mode_t(0o600))
        let writeOK: Bool = payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return payload.isEmpty }
            var totalWritten = 0
            while totalWritten < payload.count {
                let n = write(fd, base.advanced(by: totalWritten), payload.count - totalWritten)
                if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    logError("failed appending WAL records (errno=\(err))")
                    return false
                }
                if n == 0 {
                    logError("short write on WAL file (0 bytes written)")
                    return false
                }
                totalWritten += n
            }
            return true
        }
        guard writeOK else { return nil }
        while fsync(fd) < 0 {
            let err = errno
            if err == EINTR { continue }
            if err == EINVAL || err == EOPNOTSUPP || err == EROFS {
                break
            }
            logError("fsync failed on WAL file (errno=\(err))")
            return nil
        }
        let closeRC = close(fd)
        fdClosed = true
        guard closeRC == 0 else {
            let err = errno
            logError("close failed on WAL file (errno=\(err))")
            return nil
        }
        return payload.count
        #else
        do {
            if FileManager.default.fileExists(atPath: walURL.path) {
                let handle = try FileHandle(forWritingTo: walURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: payload)
            } else {
                try payload.write(to: walURL, options: .atomic)
                try? FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: 0o600)],
                    ofItemAtPath: walURL.path
                )
            }
            return payload.count
        } catch {
            let nsErr = error as NSError
            logError("failed appending WAL records (domain=\(nsErr.domain), code=\(nsErr.code))")
            return nil
        }
        #endif
    }

    private static func writeSnapshot(_ snapshot: DurableRegistrationSnapshot, to url: URL) -> Bool {
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true
            )
        } catch {
            let nsErr = error as NSError
            logError("failed creating snapshot directory (domain=\(nsErr.domain), code=\(nsErr.code))")
            return false
        }

        let data: Data
        do {
            data = try JSONEncoder().encode(snapshot)
        } catch {
            let nsErr = error as NSError
            logError("failed encoding snapshot JSON (domain=\(nsErr.domain), code=\(nsErr.code))")
            return false
        }

        let tmpURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        #if canImport(Darwin) || canImport(Glibc)
        let fd = tmpURL.path.withCString { pathPtr in
            open(pathPtr, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        }
        guard fd >= 0 else {
            let err = errno
            logError("failed creating temp snapshot file (errno=\(err))")
            return false
        }

        var fdClosed = false
        var succeeded = false
        defer {
            if !fdClosed {
                _ = close(fd)
            }
            if !succeeded {
                _ = tmpURL.path.withCString { unlink($0) }
            }
        }

        // Enforce 0600 explicitly regardless of process umask.
        _ = fchmod(fd, mode_t(0o600))

        let writeOK: Bool = data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return data.isEmpty }
            var totalWritten = 0
            while totalWritten < data.count {
                let n = write(fd, base.advanced(by: totalWritten), data.count - totalWritten)
                if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    logError("failed writing temp snapshot (errno=\(err))")
                    return false
                }
                if n == 0 {
                    logError("short write on temp snapshot (0 bytes written)")
                    return false
                }
                totalWritten += n
            }
            return true
        }
        guard writeOK else { return false }

        while fsync(fd) < 0 {
            let err = errno
            if err == EINTR { continue }
            if err == EINVAL || err == EOPNOTSUPP || err == EROFS {
                break
            }
            logError("fsync failed on temp snapshot (errno=\(err))")
            return false
        }

        let closeRC = close(fd)
        fdClosed = true
        if closeRC != 0 {
            let err = errno
            logError("close failed on temp snapshot (errno=\(err))")
            return false
        }

        let renameResult = tmpURL.path.withCString { src in
            url.path.withCString { dst in
                rename(src, dst)
            }
        }
        guard renameResult == 0 else {
            let err = errno
            logError("atomic rename failed on snapshot (errno=\(err))")
            return false
        }

        // Best-effort directory fsync so the atomic rename is durable across power loss.
        let dirFD = dir.path.withCString { open($0, O_RDONLY) }
        if dirFD >= 0 {
            while fsync(dirFD) < 0 && errno == EINTR {}
            _ = close(dirFD)
        }

        succeeded = true
        return true
        #else
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: url.path
            )
            return true
        } catch {
            let nsErr = error as NSError
            logError("failed writing snapshot (domain=\(nsErr.domain), code=\(nsErr.code))")
            return false
        }
        #endif
    }
}
