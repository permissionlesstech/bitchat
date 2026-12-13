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

    enum CodingKeys: String, CodingKey {
        case devicesByPubkey
        case tombstones
        case seenEventIDs
        case nextCursor
        case digests
    }

    public init(
        devicesByPubkey: [String: [DeviceRegistration]] = [:],
        tombstones: [String: Date] = [:],
        seenEventIDs: [String: Date] = [:],
        nextCursor: ClusterSyncCursor? = nil,
        digests: ClusterSyncDigests? = nil
    ) {
        self.devicesByPubkey = devicesByPubkey
        self.tombstones = tombstones
        self.seenEventIDs = seenEventIDs
        self.nextCursor = nextCursor
        self.digests = digests
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.devicesByPubkey = try container.decode([String: [DeviceRegistration]].self, forKey: .devicesByPubkey)
        self.tombstones = try container.decode([String: Date].self, forKey: .tombstones)
        self.seenEventIDs = try container.decodeIfPresent([String: Date].self, forKey: .seenEventIDs) ?? [:]
        self.nextCursor = try container.decodeIfPresent(ClusterSyncCursor.self, forKey: .nextCursor)
        self.digests = try container.decodeIfPresent(ClusterSyncDigests.self, forKey: .digests)
    }

    public var asSnapshot: RegistrationSnapshot {
        RegistrationSnapshot(
            devicesByPubkey: devicesByPubkey,
            tombstones: tombstones,
            seenEventIDs: seenEventIDs
        )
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
    public static let defaultPersistDebounceInterval: TimeInterval = 5.0
    public static let defaultSyncPageLimit = 1_000
    public static let maxSyncPageLimit = 2_000
    public static let defaultMaxSyncPageBytes = 1_500_000
    private static let readPruneMinIntervalSeconds: TimeInterval = 1.0

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.store-io")
    private let persistenceURL: URL?
    private let persistDebounceInterval: TimeInterval
    public let registrationTTL: TimeInterval
    public let seenEventTTL: TimeInterval
    public let maxPubkeys: Int
    public let maxTombstones: Int
    private let clock: @Sendable () -> Date
    private var devicesByPubkey: [String: [DeviceRegistration]] = [:]
    private var tombstones: [String: Date] = [:]
    private var seenEventTimestamps: [String: Date] = [:]
    private var seenKeysByEventID: [String: Set<String>] = [:]
    private var inFlightDeliveries: [String: Date] = [:]
    private var inFlightKeysByEventID: [String: Set<String>] = [:]
    private var pubkeySetGeneration: UInt64 = 1
    private var devicesStateGeneration: UInt64 = 1
    private var tombstonesStateGeneration: UInt64 = 1
    private var seenEventsStateGeneration: UInt64 = 1
    private var cachedDevicesDigest: (gen: UInt64, digest: String)?
    private var cachedTombstonesDigest: (gen: UInt64, digest: String)?
    private var cachedSeenEventsDigest: (gen: UInt64, digest: String)?
    private var lastPruneAt: Date?
    private var lastSeenPruneAt: Date?
    private var isDirty = false
    private var scheduledPersistWorkItem: DispatchWorkItem?
    private var completedDiskWrites = 0
    private static let maxSeenEvents = 8192
    private static let maxDevicesPerPubkey = 8
    private static let inFlightDeliveryTTL: TimeInterval = 60

    public init(
        persistenceURL: URL? = nil,
        registrationTTL: TimeInterval = defaultRegistrationTTL,
        seenEventTTL: TimeInterval = defaultSeenEventTTL,
        maxPubkeys: Int = defaultMaxPubkeys,
        maxTombstones: Int = defaultMaxTombstones,
        persistDebounceInterval: TimeInterval = defaultPersistDebounceInterval,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.persistenceURL = persistenceURL
        self.persistDebounceInterval = max(0.01, persistDebounceInterval)
        self.registrationTTL = max(60, registrationTTL)
        self.seenEventTTL = max(60, seenEventTTL)
        self.maxPubkeys = max(1, maxPubkeys)
        self.maxTombstones = max(1, maxTombstones)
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
            self.writeSnapshotToDiskIfDirty()
        }
    }

    public func canAcceptRegistration(forPubkeyHex pubkeyHex: String, now: Date? = nil) -> Bool {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: false)
            return devicesByPubkey[key] != nil || devicesByPubkey.count < maxPubkeys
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
            _ = pruneLocked(at: current, persistIfChanged: false)
            let existed = devicesByPubkey[key]?.isEmpty == false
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
            if tombstones.removeValue(forKey: pairKey) != nil {
                tombstonesStateGeneration &+= 1
            }

            let effectiveDevice = DeviceRegistration(
                token: device.token,
                platform: device.platform,
                bundleID: device.bundleID,
                sandbox: device.sandbox,
                silentOnly: device.silentOnly,
                updatedAt: effectiveUpdatedAt
            )
            upsertDeviceLocked(pubkeyHex: key, device: effectiveDevice)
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
        case .capacityReached:
            return false
        }
    }

    @discardableResult
    public func unregister(pubkeyHex: String, token: String, now: Date? = nil) -> Bool {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: false)
            let pairKey = Self.tombstoneKey(pubkeyHex: key, token: token)
            if let existingTombstone = tombstones[pairKey] {
                if current > existingTombstone {
                    tombstones[pairKey] = current
                    tombstonesStateGeneration &+= 1
                }
            } else {
                tombstones[pairKey] = current
                tombstonesStateGeneration &+= 1
            }
            _ = trimTombstonesLocked()

            guard var list = devicesByPubkey[key] else {
                persistLocked()
                return false
            }
            let before = list.count
            list.removeAll { $0.token.caseInsensitiveCompare(token) == .orderedSame }
            if list.isEmpty {
                devicesByPubkey.removeValue(forKey: key)
                devicesStateGeneration &+= 1
                pubkeySetGeneration &+= 1
            } else {
                devicesByPubkey[key] = list
                if list.count != before {
                    devicesStateGeneration &+= 1
                }
            }
            persistLocked()
            return list.count != before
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
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            let pruneResult = pruneIfDueLocked(at: current, persistIfChanged: false)
            var mutated = pruneResult.removedAny
            var pubkeySetChanged = pruneResult.removedPubkeys > 0
            let existedBefore = devicesByPubkey[key] != nil
            if mergeDeviceLocked(pubkeyHex: key, device: device, at: current) {
                mutated = true
                if !existedBefore && devicesByPubkey[key] != nil {
                    pubkeySetChanged = true
                }
            }
            if mutated {
                persistLocked()
            }
            if pubkeySetChanged {
                pubkeySetGeneration &+= 1
            }
            return pubkeySetChanged
        }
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
                    pubkeySetChanged = true
                }
            }
            if mutated {
                persistLocked()
            }
            if pubkeySetChanged {
                pubkeySetGeneration &+= 1
            }
            return pubkeySetChanged
        }
    }

    /// Returns a pruned snapshot of all registrations, active tombstones, and
    /// recently seen event IDs for peer sync.
    public func snapshot(now: Date? = nil) -> RegistrationSnapshot {
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneLocked(at: current, persistIfChanged: true)
            return RegistrationSnapshot(
                devicesByPubkey: devicesByPubkey,
                tombstones: tombstones,
                seenEventIDs: seenEventTimestamps
            )
        }
    }

    /// Deterministically merges a peer snapshot into local state (CRDT LWW-Element-Set).
    /// Returns `true` if the active registered pubkey set changed.
    @discardableResult
    public func merge(snapshot remote: RegistrationSnapshot, now: Date? = nil) -> Bool {
        let current = now ?? clock()
        return lock.withLock {
            let pruneResult = pruneIfDueLocked(at: current, persistIfChanged: false)
            var mutated = pruneResult.removedAny
            var pubkeySetChanged = pruneResult.removedPubkeys > 0

            // Apply tombstones first so deletions win deterministically over older devices.
            // A digest does not name its device, so index the current devices once.
            var owners: [String: (pubkey: String, token: String)]?
            for (storedKey, deletedAt) in remote.tombstones {
                guard let pairKey = Self.tombstoneDigest(fromStoredKey: storedKey) else { continue }
                // Already applied at this time or later: no device is left to remove.
                if let known = tombstones[pairKey], known >= deletedAt { continue }
                if owners == nil {
                    owners = deviceOwnersByTombstoneKeyLocked()
                }
                let owner = owners?[pairKey]
                let existedBefore = owner.map { devicesByPubkey[$0.pubkey] != nil } ?? false
                if mergeTombstoneLocked(key: pairKey, owner: owner, deletedAt: deletedAt, at: current) {
                    mutated = true
                    if let owner, existedBefore, devicesByPubkey[owner.pubkey] == nil {
                        pubkeySetChanged = true
                    }
                }
            }

            for (rawPubkey, devices) in remote.devicesByPubkey {
                let pubkey = rawPubkey.lowercased()
                let existedBefore = devicesByPubkey[pubkey] != nil
                var mergedForPubkey = false
                for device in devices {
                    if mergeDeviceLocked(pubkeyHex: pubkey, device: device, at: current) {
                        mutated = true
                        mergedForPubkey = true
                    }
                }
                if mergedForPubkey && !existedBefore && devicesByPubkey[pubkey] != nil {
                    pubkeySetChanged = true
                }
            }

            for (storedKey, seenAt) in remote.seenEventIDs {
                guard !storedKey.isEmpty, !isSeenEventExpired(seenAt, at: current) else { continue }
                let eventID = Self.hashedSeenKey(storedKey)
                if let existing = seenEventTimestamps[eventID] {
                    if seenAt > existing {
                        insertSeenKeyLocked(eventID, at: seenAt)
                        mutated = true
                    }
                } else {
                    insertSeenKeyLocked(eventID, at: seenAt)
                    mutated = true
                }
            }
            if trimSeenEventsLocked() {
                mutated = true
            }

            if mutated {
                persistLocked()
            }
            if pubkeySetChanged {
                pubkeySetGeneration &+= 1
            }
            return pubkeySetChanged
        }
    }

    /// Returns cached order-independent per-section SHA-256 multiset digests.
    /// Cache misses copy dictionaries in O(1) via Copy-on-Write and hash outside `lock`.
    public func syncDigests(now: Date? = nil) -> ClusterSyncDigests {
        let current = now ?? clock()
        let state: (
            devGen: UInt64, devCached: String?, devSnapshot: [String: [DeviceRegistration]]?,
            tombGen: UInt64, tombCached: String?, tombSnapshot: [String: Date]?,
            seenGen: UInt64, seenCached: String?, seenSnapshot: [String: Date]?
        ) = lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)

            let devCached = cachedDevicesDigest?.gen == devicesStateGeneration ? cachedDevicesDigest?.digest : nil
            let tombCached = cachedTombstonesDigest?.gen == tombstonesStateGeneration ? cachedTombstonesDigest?.digest : nil
            let seenCached = cachedSeenEventsDigest?.gen == seenEventsStateGeneration ? cachedSeenEventsDigest?.digest : nil

            return (
                devicesStateGeneration, devCached, devCached == nil ? devicesByPubkey : nil,
                tombstonesStateGeneration, tombCached, tombCached == nil ? tombstones : nil,
                seenEventsStateGeneration, seenCached, seenCached == nil ? seenEventTimestamps : nil
            )
        }

        let devicesDigest = state.devCached ?? Self.computeDevicesDigest(state.devSnapshot ?? [:])
        let tombstonesDigest = state.tombCached ?? Self.computeTombstonesDigest(state.tombSnapshot ?? [:])
        let seenDigest = state.seenCached ?? Self.computeSeenEventsDigest(state.seenSnapshot ?? [:])

        if state.devCached == nil || state.tombCached == nil || state.seenCached == nil {
            lock.withLock {
                if state.devCached == nil && devicesStateGeneration == state.devGen {
                    cachedDevicesDigest = (gen: state.devGen, digest: devicesDigest)
                }
                if state.tombCached == nil && tombstonesStateGeneration == state.tombGen {
                    cachedTombstonesDigest = (gen: state.tombGen, digest: tombstonesDigest)
                }
                if state.seenCached == nil && seenEventsStateGeneration == state.seenGen {
                    cachedSeenEventsDigest = (gen: state.seenGen, digest: seenDigest)
                }
            }
        }

        return ClusterSyncDigests(
            devices: devicesDigest,
            tombstones: tombstonesDigest,
            seenEvents: seenDigest
        )
    }

    /// Builds a bounded, cursor-paginated `/internal/sync` response page safely below `maxEncodedBytes`,
    /// performing filtering, sorting, and JSON serialization outside `lock`.
    public func snapshotPage(
        cursor: ClusterSyncCursor? = nil,
        limit: Int = defaultSyncPageLimit,
        maxEncodedBytes: Int = defaultMaxSyncPageBytes,
        includeDevices: Bool = true,
        includeTombstones: Bool = true,
        includeSeenEvents: Bool = true,
        seenSince: Date? = nil,
        includeDigests: Bool = false,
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

        // O(1) Copy-on-Write dictionary capture under `lock`; all filtering/sorting runs unlocked.
        let (devicesCopy, tombstonesCopy, seenCopy): (
            [String: [DeviceRegistration]],
            [String: Date],
            [String: Date]
        ) = lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)
            return (
                pubExhausted ? [:] : devicesByPubkey,
                tombExhausted ? [:] : tombstones,
                seenExhausted ? [:] : seenEventTimestamps
            )
        }

        let pubEntries: [(String, [DeviceRegistration])]
        let hasExtraPub: Bool
        if pubExhausted || devicesCopy.isEmpty {
            pubEntries = []
            hasExtraPub = false
        } else {
            let matchingKeys = devicesCopy.keys
                .filter { key in afterPub.map { key > $0 } ?? true }
                .sorted()
            hasExtraPub = matchingKeys.count > effectiveLimit
            pubEntries = matchingKeys.prefix(effectiveLimit).compactMap { k in
                devicesCopy[k].map { (k, $0) }
            }
        }

        let tombEntries: [(String, Date)]
        let hasExtraTomb: Bool
        if tombExhausted || tombstonesCopy.isEmpty {
            tombEntries = []
            hasExtraTomb = false
        } else {
            let matchingKeys = tombstonesCopy.keys
                .filter { key in afterTomb.map { key > $0 } ?? true }
                .sorted()
            hasExtraTomb = matchingKeys.count > effectiveLimit
            tombEntries = matchingKeys.prefix(effectiveLimit).compactMap { k in
                tombstonesCopy[k].map { (k, $0) }
            }
        }

        let seenEntries: [(String, Date)]
        let hasExtraSeen: Bool
        if seenExhausted || seenCopy.isEmpty {
            seenEntries = []
            hasExtraSeen = false
        } else {
            var filteredKeys: [String] = []
            for (key, seenAt) in seenCopy {
                if let afterSeen, key <= afterSeen { continue }
                if let seenSince, seenAt < seenSince { continue }
                filteredKeys.append(key)
            }
            filteredKeys.sort()
            hasExtraSeen = filteredKeys.count > effectiveLimit
            seenEntries = filteredKeys.prefix(effectiveLimit).compactMap { k in
                seenCopy[k].map { (k, $0) }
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
                digests: responseDigests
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

    /// Encodes outbound paginated `/internal/sync` `ClusterSyncRequest` bodies directly in a
    /// single JSON encoding pass (avoiding throwaway size-probe encodes and unnecessary sorting),
    /// filtered to only the sections that need synchronization.
    internal func encodedPushSyncRequests(
        includeDevices: Bool = true,
        includeTombstones: Bool = true,
        includeSeenEvents: Bool = true,
        seenSince: Date? = nil,
        limit: Int = defaultSyncPageLimit,
        maxEncodedBytes: Int = defaultMaxSyncPageBytes,
        now: Date? = nil
    ) -> [Data] {
        let effectiveLimit = max(1, min(limit, Self.maxSyncPageLimit))
        let safeMaxBytes = max(4_096, maxEncodedBytes)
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

        let pubKeys = Array(devicesCopy.keys)
        let tombKeys = Array(tombstonesCopy.keys)
        let seenKeys: [String]
        if let seenSince {
            var recent: [String] = []
            for (k, ts) in seenCopy where ts >= seenSince {
                recent.append(k)
            }
            seenKeys = recent
        } else {
            seenKeys = Array(seenCopy.keys)
        }

        let encoder = JSONEncoder()
        let reqIncludeDevices: Bool? = includeDevices ? nil : false
        let reqIncludeTombstones: Bool? = includeTombstones ? nil : false
        let reqIncludeSeenEvents: Bool? = includeSeenEvents ? nil : false

        if pubKeys.isEmpty && tombKeys.isEmpty && seenKeys.isEmpty {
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
            return (try? [encoder.encode(emptyPull)]) ?? []
        }

        var encodedRequests: [Data] = []
        var pIdx = 0
        var tIdx = 0
        var sIdx = 0

        while pIdx < pubKeys.count || tIdx < tombKeys.count || sIdx < seenKeys.count {
            let isFirstPage = encodedRequests.isEmpty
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
                    return encodedRequests
                }
                if encoded.count <= safeMaxBytes || step <= 1 {
                    encodedRequests.append(encoded)
                    pIdx = pEnd
                    tIdx = tEnd
                    sIdx = sEnd
                    break
                }
                step = max(1, step / 2)
            }
        }

        return encodedRequests
    }

    /// Removes all registrations and tombstones whose timestamp has exceeded `registrationTTL`.
    /// Returns the number of expired device registrations removed.
    @discardableResult
    public func pruneExpired(now: Date? = nil) -> Int {
        let current = now ?? clock()
        return lock.withLock {
            pruneLocked(at: current, persistIfChanged: true)
        }
    }

    public func devices(forPubkeyHex pubkeyHex: String, now: Date? = nil) -> [DeviceRegistration] {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            pruneIfDueLocked(at: current, persistIfChanged: true)
            guard let list = devicesByPubkey[key] else { return [] }
            if list.contains(where: { isExpired($0.updatedAt, at: current) }) {
                _ = pruneLocked(at: current, persistIfChanged: true)
                return devicesByPubkey[key] ?? []
            }
            return list
        }
    }

    public var pubkeyGeneration: UInt64 {
        lock.withLock { pubkeySetGeneration }
    }

    /// Returns registered pubkeys without sorting + current `pubkeyGeneration` in a single lock pass.
    public func unsortedRegisteredPubkeys(now: Date? = nil) -> (pubkeys: [String], generation: UInt64) {
        let current = now ?? clock()
        return lock.withLock {
            pruneIfDueLocked(at: current, persistIfChanged: true)
            return (Array(devicesByPubkey.keys), pubkeySetGeneration)
        }
    }

    public var allRegisteredPubkeys: [String] {
        let current = clock()
        let raw: [String] = lock.withLock {
            pruneIfDueLocked(at: current, persistIfChanged: true)
            return Array(devicesByPubkey.keys)
        }
        return raw.sorted()
    }

    public var pubkeyCount: Int {
        let current = clock()
        return lock.withLock {
            pruneIfDueLocked(at: current, persistIfChanged: true)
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

    private func insertSeenKeyLocked(_ key: String, at timestamp: Date) {
        seenEventTimestamps[key] = timestamp
        seenKeysByEventID[Self.baseEventID(fromSeenKey: key), default: []].insert(key)
        seenEventsStateGeneration &+= 1
    }

    private func removeSeenKeyLocked(_ key: String) {
        if seenEventTimestamps.removeValue(forKey: key) != nil {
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

    private func rebuildSeenIndexLocked() {
        var rebuilt: [String: Set<String>] = [:]
        rebuilt.reserveCapacity(seenEventTimestamps.count)
        for key in seenEventTimestamps.keys {
            rebuilt[Self.baseEventID(fromSeenKey: key), default: []].insert(key)
        }
        seenKeysByEventID = rebuilt
    }

    private func insertInFlightKeyLocked(_ key: String, at timestamp: Date) {
        inFlightDeliveries[key] = timestamp
        inFlightKeysByEventID[Self.baseEventID(fromSeenKey: key), default: []].insert(key)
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
        var expired: [String] = []
        for (pairKey, startedAt) in inFlightDeliveries where isInFlightExpired(startedAt, at: date) {
            expired.append(pairKey)
        }
        for pairKey in expired {
            removeInFlightKeyLocked(pairKey)
        }
        if inFlightDeliveries.count > Self.maxSeenEvents {
            let overflow = inFlightDeliveries.count - Self.maxSeenEvents
            let oldest = inFlightDeliveries
                .sorted { $0.value < $1.value }
                .prefix(overflow)
            for (pairKey, _) in oldest {
                removeInFlightKeyLocked(pairKey)
            }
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
            _ = pruneSeenEventsIfDueLocked(at: current)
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

    /// Returns `true` the first time `eventID` is seen within `seenEventTTL`,
    /// persisting it so restarts and failovers never re-push already seen events.
    public func markEventSeenIfNew(_ eventID: String, now: Date? = nil) -> Bool {
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneSeenEventsIfDueLocked(at: current)
            if let existing = seenEventTimestamps[eventID], !isSeenEventExpired(existing, at: current) {
                return false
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

    private func deviceOwnersByTombstoneKeyLocked() -> [String: (pubkey: String, token: String)] {
        var owners: [String: (pubkey: String, token: String)] = [:]
        for (pubkey, devices) in devicesByPubkey {
            for device in devices {
                owners[Self.tombstoneKey(pubkeyHex: pubkey, token: device.token)] = (pubkey, device.token)
            }
        }
        return owners
    }

    private func isExpired(_ timestamp: Date, at date: Date) -> Bool {
        date.timeIntervalSince(timestamp) >= registrationTTL
    }

    private func isSeenEventExpired(_ timestamp: Date, at date: Date) -> Bool {
        date.timeIntervalSince(timestamp) >= seenEventTTL
    }

    @discardableResult
    private func pruneSeenEventsIfDueLocked(at date: Date) -> Int {
        if let last = lastSeenPruneAt, abs(date.timeIntervalSince(last)) < Self.readPruneMinIntervalSeconds {
            return 0
        }
        return pruneSeenEventsLocked(at: date)
    }

    @discardableResult
    private func pruneSeenEventsLocked(at date: Date) -> Int {
        lastSeenPruneAt = date
        var expired: [String] = []
        for (key, seenAt) in seenEventTimestamps where isSeenEventExpired(seenAt, at: date) {
            expired.append(key)
        }
        for key in expired {
            removeSeenKeyLocked(key)
        }
        return expired.count
    }

    @discardableResult
    private func trimSeenEventsLocked() -> Bool {
        guard seenEventTimestamps.count > Self.maxSeenEvents else { return false }
        let overflow = seenEventTimestamps.count - Self.maxSeenEvents
        let oldest = seenEventTimestamps
            .sorted { $0.value < $1.value }
            .prefix(overflow)
        for (key, _) in oldest {
            removeSeenKeyLocked(key)
        }
        return true
    }

    @discardableResult
    private func trimTombstonesLocked() -> Bool {
        guard tombstones.count > maxTombstones else { return false }
        let overflow = tombstones.count - maxTombstones
        let oldest = tombstones
            .sorted { $0.value < $1.value }
            .prefix(overflow)
        for (pairKey, _) in oldest {
            tombstones.removeValue(forKey: pairKey)
        }
        tombstonesStateGeneration &+= 1
        return true
    }

    private func upsertDeviceLocked(pubkeyHex: String, device: DeviceRegistration) {
        if devicesByPubkey[pubkeyHex] == nil && devicesByPubkey.count >= maxPubkeys {
            return
        }
        var list = devicesByPubkey[pubkeyHex] ?? []
        list.removeAll { $0.token.caseInsensitiveCompare(device.token) == .orderedSame }
        list.append(device)
        list.sort { $0.updatedAt < $1.updatedAt }
        if list.count > Self.maxDevicesPerPubkey {
            list.removeFirst(list.count - Self.maxDevicesPerPubkey)
        }
        devicesByPubkey[pubkeyHex] = list
        devicesStateGeneration &+= 1
    }

    private func mergeDeviceLocked(pubkeyHex: String, device: DeviceRegistration, at current: Date) -> Bool {
        guard !isExpired(device.updatedAt, at: current) else { return false }
        guard devicesByPubkey[pubkeyHex] != nil || devicesByPubkey.count < maxPubkeys else {
            return false
        }
        // Check the stored device first: it is the common case in a sync, and
        // it needs no digest.
        if let existing = devicesByPubkey[pubkeyHex]?.first(where: {
            $0.token.caseInsensitiveCompare(device.token) == .orderedSame
        }), existing.updatedAt >= device.updatedAt {
            return false
        }
        let pairKey = Self.tombstoneKey(pubkeyHex: pubkeyHex, token: device.token)
        if let deletedAt = tombstones[pairKey], deletedAt >= device.updatedAt {
            return false
        }
        if tombstones.removeValue(forKey: pairKey) != nil {
            tombstonesStateGeneration &+= 1
        }
        upsertDeviceLocked(pubkeyHex: pubkeyHex, device: device)
        return true
    }

    /// `owner` is the registration that `key` stands for, when this node knows it.
    private func mergeTombstoneLocked(
        key pairKey: String,
        owner: (pubkey: String, token: String)?,
        deletedAt: Date,
        at current: Date
    ) -> Bool {
        guard !isExpired(deletedAt, at: current) else { return false }

        var mutated = false
        if let existingTombstone = tombstones[pairKey] {
            if deletedAt > existingTombstone {
                tombstones[pairKey] = deletedAt
                tombstonesStateGeneration &+= 1
                mutated = true
            }
        } else {
            // Only record tombstone if no strictly newer device registration exists.
            let newerDeviceExists = owner.map { owner in
                devicesByPubkey[owner.pubkey]?.contains(where: {
                    $0.token.caseInsensitiveCompare(owner.token) == .orderedSame && $0.updatedAt > deletedAt
                }) ?? false
            } ?? false
            if !newerDeviceExists {
                tombstones[pairKey] = deletedAt
                tombstonesStateGeneration &+= 1
                _ = trimTombstonesLocked()
                mutated = true
            }
        }

        if let owner, var list = devicesByPubkey[owner.pubkey] {
            let before = list.count
            list.removeAll {
                $0.token.caseInsensitiveCompare(owner.token) == .orderedSame && $0.updatedAt <= deletedAt
            }
            if list.count != before {
                mutated = true
                devicesStateGeneration &+= 1
                if list.isEmpty {
                    devicesByPubkey.removeValue(forKey: owner.pubkey)
                } else {
                    devicesByPubkey[owner.pubkey] = list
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
        if let last = lastPruneAt, abs(date.timeIntervalSince(last)) < Self.readPruneMinIntervalSeconds {
            return .none
        }
        return pruneLockedDetailed(at: date, persistIfChanged: persistIfChanged)
    }

    private func pruneLocked(at date: Date, persistIfChanged: Bool) -> Int {
        pruneLockedDetailed(at: date, persistIfChanged: persistIfChanged).removedDevices
    }

    private func pruneLockedDetailed(at date: Date, persistIfChanged: Bool) -> PruneResult {
        lastPruneAt = date
        var keysWithExpired: [String] = []
        for (key, list) in devicesByPubkey {
            if list.contains(where: { isExpired($0.updatedAt, at: date) }) {
                keysWithExpired.append(key)
            }
        }
        var removedDevices = 0
        var removedPubkeys = 0
        for key in keysWithExpired {
            guard var list = devicesByPubkey[key] else { continue }
            let before = list.count
            list.removeAll { isExpired($0.updatedAt, at: date) }
            removedDevices += before - list.count
            if list.isEmpty {
                devicesByPubkey.removeValue(forKey: key)
                removedPubkeys += 1
            } else if list.count != before {
                devicesByPubkey[key] = list
            }
        }
        if removedDevices > 0 {
            devicesStateGeneration &+= 1
        }
        if removedPubkeys > 0 {
            pubkeySetGeneration &+= 1
        }

        var expiredTombstones: [String] = []
        for (pairKey, deletedAt) in tombstones where isExpired(deletedAt, at: date) {
            expiredTombstones.append(pairKey)
        }
        for pairKey in expiredTombstones {
            tombstones.removeValue(forKey: pairKey)
        }
        let removedTombstones = expiredTombstones.count
        if removedTombstones > 0 {
            tombstonesStateGeneration &+= 1
        }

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

    private static func computeDevicesDigest(_ devices: [String: [DeviceRegistration]]) -> String {
        var acc = MultisetHash256()
        for (pubkey, list) in devices {
            let pk = pubkey.lowercased()
            for d in list {
                let line = "dev\0\(pk)\0\(d.token.lowercased())\0\(d.platform)\0\(d.bundleID ?? "")\0\(d.sandbox ? 1 : 0)\0\(d.silentOnly ? 1 : 0)\0\(canonicalTimestampMicros(d.updatedAt))"
                acc.add(hashUTF8String(line))
            }
        }
        return acc.hexString
    }

    private static func computeTombstonesDigest(_ tombstones: [String: Date]) -> String {
        var acc = MultisetHash256()
        for (pairKey, deletedAt) in tombstones {
            let line = "tomb\0\(pairKey)\0\(canonicalTimestampMicros(deletedAt))"
            acc.add(hashUTF8String(line))
        }
        return acc.hexString
    }

    private static func computeSeenEventsDigest(_ seen: [String: Date]) -> String {
        var acc = MultisetHash256()
        for (seenKey, seenAt) in seen {
            let line = "seen\0\(seenKey)\0\(canonicalTimestampMicros(seenAt))"
            acc.add(hashUTF8String(line))
        }
        return acc.hexString
    }

    private func load() {
        guard let url = persistenceURL,
              let data = try? Data(contentsOf: url) else {
            return
        }
        let current = clock()
        if let decodedSnapshot = try? JSONDecoder().decode(RegistrationSnapshot.self, from: data) {
            lock.withLock {
                devicesByPubkey = decodedSnapshot.devicesByPubkey
                for (storedKey, deletedAt) in decodedSnapshot.tombstones {
                    guard let pairKey = Self.tombstoneDigest(fromStoredKey: storedKey) else { continue }
                    tombstones[pairKey] = max(deletedAt, tombstones[pairKey] ?? deletedAt)
                }
                for (storedKey, seenAt) in decodedSnapshot.seenEventIDs {
                    let seenKey = Self.hashedSeenKey(storedKey)
                    seenEventTimestamps[seenKey] = max(seenAt, seenEventTimestamps[seenKey] ?? seenAt)
                }
                // Rewrite a file from an older version, which holds plain-text keys.
                if Set(tombstones.keys) != Set(decodedSnapshot.tombstones.keys)
                    || Set(seenEventTimestamps.keys) != Set(decodedSnapshot.seenEventIDs.keys) {
                    persistLocked()
                }
                rebuildSeenIndexLocked()
                pubkeySetGeneration &+= 1
                devicesStateGeneration &+= 1
                tombstonesStateGeneration &+= 1
                seenEventsStateGeneration &+= 1
                _ = trimSeenEventsLocked()
                _ = trimTombstonesLocked()
                _ = pruneLocked(at: current, persistIfChanged: true)
            }
        } else if let legacy = try? JSONDecoder().decode([String: [DeviceRegistration]].self, from: data) {
            // Backwards-compatible migration from pre-cluster single-region volumes.
            lock.withLock {
                devicesByPubkey = legacy
                tombstones = [:]
                seenEventTimestamps = [:]
                seenKeysByEventID = [:]
                pubkeySetGeneration &+= 1
                devicesStateGeneration &+= 1
                tombstonesStateGeneration &+= 1
                seenEventsStateGeneration &+= 1
                _ = pruneLocked(at: current, persistIfChanged: true)
            }
        }
    }

    private func persistLocked() {
        guard persistenceURL != nil else { return }
        isDirty = true
        guard scheduledPersistWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            self?.writeSnapshotToDiskIfDirty()
        }
        scheduledPersistWorkItem = workItem
        ioQueue.asyncAfter(deadline: .now() + persistDebounceInterval, execute: workItem)
    }

    private func writeSnapshotToDiskIfDirty() {
        guard let url = persistenceURL else { return }
        let snapshotToWrite: RegistrationSnapshot? = lock.withLock {
            scheduledPersistWorkItem = nil
            guard isDirty else { return nil }
            isDirty = false
            return RegistrationSnapshot(
                devicesByPubkey: devicesByPubkey,
                tombstones: tombstones,
                seenEventIDs: seenEventTimestamps
            )
        }
        guard let snapshot = snapshotToWrite else { return }
        let written = Self.writeSnapshot(snapshot, to: url)
        lock.withLock {
            if written {
                completedDiskWrites += 1
            } else {
                // Keep the change pending for the next write or flush. The file
                // on disk can still hold plain-text keys.
                isDirty = true
            }
        }
    }

    private static func writeSnapshot(_ snapshot: RegistrationSnapshot, to url: URL) -> Bool {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(snapshot)
            let tmpURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
            defer {
                if FileManager.default.fileExists(atPath: tmpURL.path) {
                    try? FileManager.default.removeItem(at: tmpURL)
                }
            }
            guard FileManager.default.createFile(
                atPath: tmpURL.path,
                contents: data,
                attributes: [.posixPermissions: NSNumber(value: 0o600)]
            ) else {
                return false
            }
            #if canImport(Darwin) || canImport(Glibc)
            _ = tmpURL.path.withCString { chmod($0, mode_t(0o600)) }
            let renameResult = tmpURL.path.withCString { src in
                url.path.withCString { dst in
                    rename(src, dst)
                }
            }
            guard renameResult == 0 else { return false }
            _ = url.path.withCString { chmod($0, mode_t(0o600)) }
            #else
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: url.path
            )
            #endif
            return true
        } catch {
            // Non-fatal; in-memory registry remains authoritative.
            return false
        }
    }
}
