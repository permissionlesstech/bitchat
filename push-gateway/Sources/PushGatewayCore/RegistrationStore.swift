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
/// Tombstones are keyed by a domain-separated HMAC-SHA256 digest of `(pubkey, token)`
/// and expire after `tombstoneTTL` (default 1 hour) so deleted tokens cannot resurrect
/// during anti-entropy sync without persisting plaintext identifiers on disk.
/// `seenEventIDs` records recently seen kind-1059 event IDs (or HMAC-SHA256 digests of
/// `(eventID, deviceToken)`) with their arrival timestamp so restarts and cluster
/// failovers never re-push already delivered DMs without persisting device tokens.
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

/// Paginated `/internal/sync` request envelope supporting bounded push chunks and cursor pulls.
public struct ClusterSyncRequest: Codable, Equatable, Sendable {
    public let paginated: Bool
    public let pushSnapshot: RegistrationSnapshot?
    public let pull: Bool
    public let cursor: ClusterSyncCursor?
    public let limit: Int?

    public init(
        paginated: Bool = true,
        pushSnapshot: RegistrationSnapshot? = nil,
        pull: Bool = true,
        cursor: ClusterSyncCursor? = nil,
        limit: Int? = nil
    ) {
        self.paginated = paginated
        self.pushSnapshot = pushSnapshot
        self.pull = pull
        self.cursor = cursor
        self.limit = limit
    }
}

/// Paginated `/internal/sync` response envelope (wire-compatible superset of `RegistrationSnapshot`).
public struct ClusterSyncResponse: Codable, Equatable, Sendable {
    public let devicesByPubkey: [String: [DeviceRegistration]]
    public let tombstones: [String: Date]
    public let seenEventIDs: [String: Date]
    public let nextCursor: ClusterSyncCursor?

    enum CodingKeys: String, CodingKey {
        case devicesByPubkey
        case tombstones
        case seenEventIDs
        case nextCursor
    }

    public init(
        devicesByPubkey: [String: [DeviceRegistration]] = [:],
        tombstones: [String: Date] = [:],
        seenEventIDs: [String: Date] = [:],
        nextCursor: ClusterSyncCursor? = nil
    ) {
        self.devicesByPubkey = devicesByPubkey
        self.tombstones = tombstones
        self.seenEventIDs = seenEventIDs
        self.nextCursor = nextCursor
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.devicesByPubkey = try container.decode([String: [DeviceRegistration]].self, forKey: .devicesByPubkey)
        self.tombstones = try container.decode([String: Date].self, forKey: .tombstones)
        self.seenEventIDs = try container.decodeIfPresent([String: Date].self, forKey: .seenEventIDs) ?? [:]
        self.nextCursor = try container.decodeIfPresent(ClusterSyncCursor.self, forKey: .nextCursor)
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
    /// Retain hashed unregistration tombstones only across the multi-region anti-entropy
    /// convergence window (default 1 hour) rather than the 30-day registration TTL.
    public static let defaultTombstoneTTL: TimeInterval = 60 * 60
    /// Retain seen kind-1059 event IDs for 72 hours (comfortably longer than
    /// `RelayWatcher.maxGiftWrapLookbackSeconds` of 54 hours) so restarts and
    /// multi-region failovers never re-push already delivered DMs.
    public static let defaultSeenEventTTL: TimeInterval = 3 * 24 * 60 * 60
    public static let defaultMaxPubkeys = 50_000
    public static let defaultMaxTombstones = 50_000
    public static let defaultPersistDebounceInterval: TimeInterval = 0.25
    public static let defaultSyncPageLimit = 1_000
    public static let maxSyncPageLimit = 2_000
    public static let defaultMaxSyncPageBytes = 1_500_000
    private static let readPruneMinIntervalSeconds: TimeInterval = 1.0
    private static let defaultDigestKeyMaterial = Data("bitchat-push-gateway-default-digest-key-v1".utf8)
    private static let digestHKDFSalt = Data("bitchat-push-gateway-store-keys-v1".utf8)
    private static let tombstoneKeyInfo = Data("bitchat-push-gateway-tombstone-hmac-v1".utf8)
    private static let deliveryKeyInfo = Data("bitchat-push-gateway-delivery-hmac-v1".utf8)

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.store-io")
    private let persistenceURL: URL?
    private let persistDebounceInterval: TimeInterval
    public let registrationTTL: TimeInterval
    public let tombstoneTTL: TimeInterval
    public let seenEventTTL: TimeInterval
    public let maxPubkeys: Int
    public let maxTombstones: Int
    public let recordTombstones: Bool
    private let tombstoneHMACKey: SymmetricKey
    private let deliveryHMACKey: SymmetricKey
    private let clock: @Sendable () -> Date
    private var devicesByPubkey: [String: [DeviceRegistration]] = [:]
    private var deviceIndexByTombstoneDigest: [String: (pubkey: String, tokenLower: String)] = [:]
    private var tombstones: [String: Date] = [:]
    private var seenEventTimestamps: [String: Date] = [:]
    private var seenKeysByEventID: [String: Set<String>] = [:]
    private var eventIDBySeenKey: [String: String] = [:]
    private var inFlightDeliveries: [String: Date] = [:]
    private var inFlightKeysByEventID: [String: Set<String>] = [:]
    private var eventIDByInFlightKey: [String: String] = [:]
    private var pubkeySetGeneration: UInt64 = 1
    private var lastPruneAt: Date?
    private var isDirty = false
    private var scheduledPersistWorkItem: DispatchWorkItem?
    private var completedDiskWrites = 0
    private static let maxSeenEvents = 8192
    private static let maxDevicesPerPubkey = 8
    private static let inFlightDeliveryTTL: TimeInterval = 60

    public init(
        persistenceURL: URL? = nil,
        registrationTTL: TimeInterval = defaultRegistrationTTL,
        tombstoneTTL: TimeInterval = defaultTombstoneTTL,
        seenEventTTL: TimeInterval = defaultSeenEventTTL,
        maxPubkeys: Int = defaultMaxPubkeys,
        maxTombstones: Int = defaultMaxTombstones,
        persistDebounceInterval: TimeInterval = defaultPersistDebounceInterval,
        recordTombstones: Bool = true,
        digestKeyMaterial: Data? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let resolvedKeyMaterial = (digestKeyMaterial?.isEmpty == false)
            ? digestKeyMaterial!
            : Self.defaultDigestKeyMaterial
        self.persistenceURL = persistenceURL
        self.persistDebounceInterval = max(0.01, persistDebounceInterval)
        self.registrationTTL = max(60, registrationTTL)
        self.tombstoneTTL = max(60, tombstoneTTL)
        self.seenEventTTL = max(60, seenEventTTL)
        self.maxPubkeys = max(1, maxPubkeys)
        self.maxTombstones = max(1, maxTombstones)
        self.recordTombstones = recordTombstones
        self.tombstoneHMACKey = Self.deriveTombstoneKey(fromKeyMaterial: resolvedKeyMaterial)
        self.deliveryHMACKey = Self.deriveDeliveryKey(fromKeyMaterial: resolvedKeyMaterial)
        self.clock = now
        load()
    }

    internal var diskWriteCount: Int {
        lock.withLock { completedDiskWrites }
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
            let pairKey = tombstoneKey(pubkeyHex: key, token: device.token)

            // Ensure a local re-registration always strictly beats any prior local tombstone.
            let effectiveUpdatedAt: Date
            if let deletedAt = tombstones[pairKey], deletedAt >= device.updatedAt {
                effectiveUpdatedAt = deletedAt.addingTimeInterval(0.001)
            } else {
                effectiveUpdatedAt = device.updatedAt
            }
            tombstones.removeValue(forKey: pairKey)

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
            let pairKey = tombstoneKey(pubkeyHex: key, token: token)
            var mutated = false
            if recordTombstones {
                if let existingTombstone = tombstones[pairKey] {
                    if current > existingTombstone {
                        tombstones[pairKey] = current
                        mutated = true
                    }
                } else {
                    tombstones[pairKey] = current
                    mutated = true
                }
                if trimTombstonesLocked() {
                    mutated = true
                }
            } else if tombstones.removeValue(forKey: pairKey) != nil {
                mutated = true
            }

            guard var list = devicesByPubkey[key] else {
                if mutated {
                    persistLocked()
                }
                return false
            }
            let before = list.count
            list.removeAll { $0.token.caseInsensitiveCompare(token) == .orderedSame }
            let removed = list.count != before
            if removed {
                deviceIndexByTombstoneDigest.removeValue(forKey: pairKey)
                mutated = true
            }
            if list.isEmpty {
                devicesByPubkey.removeValue(forKey: key)
                pubkeySetGeneration &+= 1
            } else {
                devicesByPubkey[key] = list
            }
            if mutated {
                persistLocked()
            }
            return removed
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
            let beforePubkeys = Set(devicesByPubkey.keys)
            var mutated = pruneLocked(at: current, persistIfChanged: false) > 0
            if mergeDeviceLocked(pubkeyHex: key, device: device, at: current) {
                mutated = true
            }
            if mutated {
                persistLocked()
            }
            let changed = Set(devicesByPubkey.keys) != beforePubkeys
            if changed {
                pubkeySetGeneration &+= 1
            }
            return changed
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
            let beforePubkeys = Set(devicesByPubkey.keys)
            var mutated = pruneLocked(at: current, persistIfChanged: false) > 0
            let pairKey = tombstoneKey(pubkeyHex: key, token: token)
            if mergeHashedTombstoneLocked(digestKey: pairKey, deletedAt: deletedAt, at: current) {
                mutated = true
            }
            if mutated {
                persistLocked()
            }
            let changed = Set(devicesByPubkey.keys) != beforePubkeys
            if changed {
                pubkeySetGeneration &+= 1
            }
            return changed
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
            let beforePubkeys = Set(devicesByPubkey.keys)
            var mutated = pruneLocked(at: current, persistIfChanged: false) > 0

            // Apply tombstones first so deletions win deterministically over older devices.
            // Accepts both modern 64-char HMAC digests and legacy plaintext `pubkey:token`
            // entries from rolling-upgrade peers, always normalizing to hashed digests locally.
            for (rawKey, deletedAt) in remote.tombstones {
                guard let digestKey = normalizeIncomingTombstoneKey(rawKey) else { continue }
                if mergeHashedTombstoneLocked(digestKey: digestKey, deletedAt: deletedAt, at: current) {
                    mutated = true
                }
            }

            for (rawPubkey, devices) in remote.devicesByPubkey {
                let pubkey = rawPubkey.lowercased()
                for device in devices {
                    if mergeDeviceLocked(pubkeyHex: pubkey, device: device, at: current) {
                        mutated = true
                    }
                }
            }

            for (rawSeenKey, seenAt) in remote.seenEventIDs {
                guard !rawSeenKey.isEmpty, !isSeenEventExpired(seenAt, at: current) else { continue }
                let (normalizedKey, eventID) = normalizeIncomingSeenKey(rawSeenKey)
                if let existing = seenEventTimestamps[normalizedKey] {
                    if seenAt > existing {
                        insertSeenKeyLocked(normalizedKey, eventID: eventID, at: seenAt)
                        mutated = true
                    }
                } else {
                    insertSeenKeyLocked(normalizedKey, eventID: eventID, at: seenAt)
                    mutated = true
                }
            }
            if trimSeenEventsLocked() {
                mutated = true
            }

            if mutated {
                persistLocked()
            }
            let changed = Set(devicesByPubkey.keys) != beforePubkeys
            if changed {
                pubkeySetGeneration &+= 1
            }
            return changed
        }
    }

    /// Builds a bounded, cursor-paginated `/internal/sync` response page safely below `maxEncodedBytes`,
    /// performing JSON serialization outside `lock`.
    public func snapshotPage(
        cursor: ClusterSyncCursor? = nil,
        limit: Int = defaultSyncPageLimit,
        maxEncodedBytes: Int = defaultMaxSyncPageBytes,
        now: Date? = nil
    ) -> (response: ClusterSyncResponse, encoded: Data) {
        let effectiveLimit = max(1, min(limit, Self.maxSyncPageLimit))
        let safeMaxBytes = max(4_096, maxEncodedBytes)
        let current = now ?? clock()

        let afterPub = cursor?.afterPubkey
        let pubExhausted = cursor?.pubkeysExhausted ?? false
        let afterTomb = cursor?.afterTombstone
        let tombExhausted = cursor?.tombstonesExhausted ?? false
        let afterSeen = cursor?.afterSeenEvent
        let seenExhausted = cursor?.seenEventsExhausted ?? false

        let (pubEntries, hasExtraPub, tombEntries, hasExtraTomb, seenEntries, hasExtraSeen): (
            [(String, [DeviceRegistration])],
            Bool,
            [(String, Date)],
            Bool,
            [(String, Date)],
            Bool
        ) = lock.withLock {
            pruneIfDueLocked(at: current, persistIfChanged: true)

            let pSlice: [(String, [DeviceRegistration])]
            let pMore: Bool
            if pubExhausted {
                pSlice = []
                pMore = false
            } else {
                let matchingKeys = devicesByPubkey.keys
                    .filter { key in afterPub.map { key > $0 } ?? true }
                    .sorted()
                pMore = matchingKeys.count > effectiveLimit
                pSlice = matchingKeys.prefix(effectiveLimit).compactMap { k in
                    devicesByPubkey[k].map { (k, $0) }
                }
            }

            let tSlice: [(String, Date)]
            let tMore: Bool
            if tombExhausted {
                tSlice = []
                tMore = false
            } else {
                let matchingKeys = tombstones.keys
                    .filter { key in afterTomb.map { key > $0 } ?? true }
                    .sorted()
                tMore = matchingKeys.count > effectiveLimit
                tSlice = matchingKeys.prefix(effectiveLimit).compactMap { k in
                    tombstones[k].map { (k, $0) }
                }
            }

            let sSlice: [(String, Date)]
            let sMore: Bool
            if seenExhausted {
                sSlice = []
                sMore = false
            } else {
                let matchingKeys = seenEventTimestamps.keys
                    .filter { key in afterSeen.map { key > $0 } ?? true }
                    .sorted()
                sMore = matchingKeys.count > effectiveLimit
                sSlice = matchingKeys.prefix(effectiveLimit).compactMap { k in
                    seenEventTimestamps[k].map { (k, $0) }
                }
            }

            return (pSlice, pMore, tSlice, tMore, sSlice, sMore)
        }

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
                nextCursor: nextCursor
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

        let pubKeys = full.devicesByPubkey.keys.sorted()
        let tombKeys = full.tombstones.keys.sorted()
        let seenKeys = full.seenEventIDs.keys.sorted()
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

    /// Removes all registrations whose timestamp has exceeded `registrationTTL`,
    /// tombstones past `tombstoneTTL`, and seen event entries past `seenEventTTL`.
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

    public static func deriveTombstoneKey(fromKeyMaterial keyMaterial: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: keyMaterial),
            salt: digestHKDFSalt,
            info: tombstoneKeyInfo,
            outputByteCount: 32
        )
    }

    public static func deriveDeliveryKey(fromKeyMaterial keyMaterial: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: keyMaterial),
            salt: digestHKDFSalt,
            info: deliveryKeyInfo,
            outputByteCount: 32
        )
    }

    private static func computeKeyedDigest(
        domain: String,
        first: String,
        second: String,
        using key: SymmetricKey
    ) -> String {
        let payload = Data("\(domain)\(first):\(second)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: payload, using: key)
        return NIP98Verifier.lowercaseHex(mac)
    }

    /// Canonical keyed per-device delivery dedup digest (64-char lowercase hex HMAC-SHA256).
    public static func deliveryKey(
        eventID: String,
        deviceToken: String,
        keyMaterial: Data? = nil
    ) -> String {
        let resolved = (keyMaterial?.isEmpty == false) ? keyMaterial! : defaultDigestKeyMaterial
        return computeKeyedDigest(
            domain: "delivery:",
            first: eventID.lowercased(),
            second: deviceToken.lowercased(),
            using: deriveDeliveryKey(fromKeyMaterial: resolved)
        )
    }

    /// Keyed per-device delivery dedup digest using this store's HKDF-derived delivery key.
    public func deliveryKey(eventID: String, deviceToken: String) -> String {
        Self.computeKeyedDigest(
            domain: "delivery:",
            first: eventID.lowercased(),
            second: deviceToken.lowercased(),
            using: deliveryHMACKey
        )
    }

    private static func parseLegacyDeliveryKey(_ key: String) -> (eventID: String, deviceToken: String)? {
        guard let colon = key.lastIndex(of: ":") else { return nil }
        let eventID = String(key[..<colon]).lowercased()
        let token = String(key[key.index(after: colon)...]).lowercased()
        guard !eventID.isEmpty, !token.isEmpty else { return nil }
        return (eventID, token)
    }

    private func normalizeIncomingSeenKey(_ rawKey: String) -> (key: String, eventID: String?) {
        if let (legacyEventID, legacyToken) = Self.parseLegacyDeliveryKey(rawKey) {
            return (deliveryKey(eventID: legacyEventID, deviceToken: legacyToken), legacyEventID)
        }
        return (rawKey, nil)
    }

    private func insertSeenKeyLocked(_ key: String, eventID: String? = nil, at timestamp: Date) {
        seenEventTimestamps[key] = timestamp
        let indexedBase = (eventID ?? key).lowercased()
        eventIDBySeenKey[key] = indexedBase
        seenKeysByEventID[indexedBase, default: []].insert(key)
    }

    private func removeSeenKeyLocked(_ key: String) {
        seenEventTimestamps.removeValue(forKey: key)
        let base = eventIDBySeenKey.removeValue(forKey: key) ?? key.lowercased()
        if var set = seenKeysByEventID[base] {
            set.remove(key)
            if set.isEmpty {
                seenKeysByEventID.removeValue(forKey: base)
            } else {
                seenKeysByEventID[base] = set
            }
        }
    }

    private func insertInFlightKeyLocked(_ key: String, eventID: String, at timestamp: Date) {
        let base = eventID.lowercased()
        inFlightDeliveries[key] = timestamp
        eventIDByInFlightKey[key] = base
        inFlightKeysByEventID[base, default: []].insert(key)
    }

    private func removeInFlightKeyLocked(_ key: String) {
        inFlightDeliveries.removeValue(forKey: key)
        let base = eventIDByInFlightKey.removeValue(forKey: key) ?? key.lowercased()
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
        for (pairKey, startedAt) in Array(inFlightDeliveries) where isInFlightExpired(startedAt, at: date) {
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
        let pairKey = deliveryKey(eventID: cleanEvent, deviceToken: cleanToken)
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
        let pairKey = deliveryKey(eventID: cleanEvent, deviceToken: cleanToken)
        return lock.withLock {
            pruneInFlightLocked(at: current)
            guard !hasUnexpiredDeliveredLocked(eventID: cleanEvent, deviceToken: cleanToken, at: current) else {
                return false
            }
            if let startedAt = inFlightDeliveries[pairKey], !isInFlightExpired(startedAt, at: current) {
                return false
            }
            insertInFlightKeyLocked(pairKey, eventID: cleanEvent, at: current)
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
        let pairKey = deliveryKey(eventID: cleanEvent, deviceToken: cleanToken)
        lock.withLock {
            removeInFlightKeyLocked(pairKey)
            _ = pruneSeenEventsLocked(at: current)
            insertSeenKeyLocked(pairKey, eventID: cleanEvent, at: current)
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
        let pairKey = deliveryKey(eventID: cleanEvent, deviceToken: cleanToken)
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
        let pairKey = deliveryKey(eventID: cleanEvent, deviceToken: cleanToken)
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
        let (normalizedKey, baseEventID) = normalizeIncomingSeenKey(eventID)
        return lock.withLock {
            _ = pruneSeenEventsLocked(at: current)
            guard seenEventTimestamps[normalizedKey] == nil else { return false }
            insertSeenKeyLocked(normalizedKey, eventID: baseEventID, at: current)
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

    /// Canonical keyed tombstone digest (64-char lowercase hex HMAC-SHA256).
    public static func tombstoneKey(
        pubkeyHex: String,
        token: String,
        keyMaterial: Data? = nil
    ) -> String {
        let resolved = (keyMaterial?.isEmpty == false) ? keyMaterial! : defaultDigestKeyMaterial
        return computeKeyedDigest(
            domain: "tombstone:",
            first: pubkeyHex.lowercased(),
            second: token.lowercased(),
            using: deriveTombstoneKey(fromKeyMaterial: resolved)
        )
    }

    /// Keyed tombstone digest using this store's HKDF-derived tombstone key.
    public func tombstoneKey(pubkeyHex: String, token: String) -> String {
        Self.computeKeyedDigest(
            domain: "tombstone:",
            first: pubkeyHex.lowercased(),
            second: token.lowercased(),
            using: tombstoneHMACKey
        )
    }

    private static func parseLegacyTombstoneKey(_ key: String) -> (String, String)? {
        guard let colon = key.firstIndex(of: ":") else { return nil }
        let pubkey = String(key[..<colon]).lowercased()
        let token = String(key[key.index(after: colon)...]).lowercased()
        guard !pubkey.isEmpty, !token.isEmpty else { return nil }
        return (pubkey, token)
    }

    private func normalizeIncomingTombstoneKey(_ rawKey: String) -> String? {
        if let (pubkey, token) = Self.parseLegacyTombstoneKey(rawKey) {
            return tombstoneKey(pubkeyHex: pubkey, token: token)
        }
        guard NIP98Verifier.isStrictLowercaseHex(rawKey, expectedLength: 64) else {
            return nil
        }
        return rawKey
    }

    private func isExpired(_ timestamp: Date, at date: Date) -> Bool {
        date.timeIntervalSince(timestamp) >= registrationTTL
    }

    private func isTombstoneExpired(_ timestamp: Date, at date: Date) -> Bool {
        date.timeIntervalSince(timestamp) >= tombstoneTTL
    }

    private func isSeenEventExpired(_ timestamp: Date, at date: Date) -> Bool {
        date.timeIntervalSince(timestamp) >= seenEventTTL
    }

    @discardableResult
    private func pruneSeenEventsLocked(at date: Date) -> Int {
        var removed = 0
        for (key, seenAt) in Array(seenEventTimestamps) where isSeenEventExpired(seenAt, at: date) {
            removeSeenKeyLocked(key)
            removed += 1
        }
        return removed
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
        return true
    }

    private func rebuildDeviceIndexLocked() {
        var rebuilt: [String: (pubkey: String, tokenLower: String)] = [:]
        for (pubkey, devices) in devicesByPubkey {
            let lowerPubkey = pubkey.lowercased()
            for device in devices {
                let digest = tombstoneKey(pubkeyHex: lowerPubkey, token: device.token)
                rebuilt[digest] = (pubkey: lowerPubkey, tokenLower: device.token.lowercased())
            }
        }
        deviceIndexByTombstoneDigest = rebuilt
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
            let overflow = list.count - Self.maxDevicesPerPubkey
            for evicted in list.prefix(overflow) {
                let evictedDigest = tombstoneKey(pubkeyHex: pubkeyHex, token: evicted.token)
                deviceIndexByTombstoneDigest.removeValue(forKey: evictedDigest)
            }
            list.removeFirst(overflow)
        }
        devicesByPubkey[pubkeyHex] = list
        let digest = tombstoneKey(pubkeyHex: pubkeyHex, token: device.token)
        deviceIndexByTombstoneDigest[digest] = (pubkey: pubkeyHex, tokenLower: device.token.lowercased())
    }

    private func mergeDeviceLocked(pubkeyHex: String, device: DeviceRegistration, at current: Date) -> Bool {
        guard !isExpired(device.updatedAt, at: current) else { return false }
        guard devicesByPubkey[pubkeyHex] != nil || devicesByPubkey.count < maxPubkeys else {
            return false
        }
        let pairKey = tombstoneKey(pubkeyHex: pubkeyHex, token: device.token)
        if let deletedAt = tombstones[pairKey],
           !isTombstoneExpired(deletedAt, at: current),
           deletedAt >= device.updatedAt {
            return false
        }
        if let existing = devicesByPubkey[pubkeyHex]?.first(where: {
            $0.token.caseInsensitiveCompare(device.token) == .orderedSame
        }), existing.updatedAt >= device.updatedAt {
            return false
        }
        tombstones.removeValue(forKey: pairKey)
        upsertDeviceLocked(pubkeyHex: pubkeyHex, device: device)
        return true
    }

    private func mergeHashedTombstoneLocked(
        digestKey: String,
        deletedAt: Date,
        at current: Date
    ) -> Bool {
        guard !isTombstoneExpired(deletedAt, at: current) else { return false }

        var mutated = false
        var newerDeviceExists = false

        if let location = deviceIndexByTombstoneDigest[digestKey],
           var list = devicesByPubkey[location.pubkey] {
            newerDeviceExists = list.contains {
                $0.token.lowercased() == location.tokenLower && $0.updatedAt > deletedAt
            }
            let before = list.count
            list.removeAll {
                $0.token.lowercased() == location.tokenLower && $0.updatedAt <= deletedAt
            }
            if list.count != before {
                mutated = true
                if !newerDeviceExists {
                    deviceIndexByTombstoneDigest.removeValue(forKey: digestKey)
                }
                if list.isEmpty {
                    devicesByPubkey.removeValue(forKey: location.pubkey)
                } else {
                    devicesByPubkey[location.pubkey] = list
                }
            }
        }

        if recordTombstones {
            if let existingTombstone = tombstones[digestKey] {
                if !newerDeviceExists && deletedAt > existingTombstone {
                    tombstones[digestKey] = deletedAt
                    mutated = true
                }
            } else if !newerDeviceExists {
                tombstones[digestKey] = deletedAt
                _ = trimTombstonesLocked()
                mutated = true
            }
        }

        return mutated
    }

    private func pruneIfDueLocked(at date: Date, persistIfChanged: Bool) {
        if let last = lastPruneAt, abs(date.timeIntervalSince(last)) < Self.readPruneMinIntervalSeconds {
            return
        }
        _ = pruneLocked(at: date, persistIfChanged: persistIfChanged)
    }

    private func pruneLocked(at date: Date, persistIfChanged: Bool) -> Int {
        lastPruneAt = date
        var removedDevices = 0
        var removedPubkeys = 0
        for key in Array(devicesByPubkey.keys) {
            guard var list = devicesByPubkey[key] else { continue }
            let before = list.count
            for device in list where isExpired(device.updatedAt, at: date) {
                let digest = tombstoneKey(pubkeyHex: key, token: device.token)
                deviceIndexByTombstoneDigest.removeValue(forKey: digest)
            }
            list.removeAll { isExpired($0.updatedAt, at: date) }
            removedDevices += before - list.count
            if list.isEmpty {
                devicesByPubkey.removeValue(forKey: key)
                removedPubkeys += 1
            } else if list.count != before {
                devicesByPubkey[key] = list
            }
        }
        if removedPubkeys > 0 {
            pubkeySetGeneration &+= 1
        }

        var removedTombstones = 0
        for (pairKey, deletedAt) in Array(tombstones) where !recordTombstones || isTombstoneExpired(deletedAt, at: date) {
            tombstones.removeValue(forKey: pairKey)
            removedTombstones += 1
        }

        let removedSeenEvents = pruneSeenEventsLocked(at: date)
        pruneInFlightLocked(at: date)

        if (removedDevices > 0 || removedTombstones > 0 || removedSeenEvents > 0) && persistIfChanged {
            persistLocked()
        }
        return removedDevices
    }

    private func load() {
        guard let url = persistenceURL,
              let data = try? Data(contentsOf: url) else {
            return
        }
        let current = clock()
        var scrubSnapshotToPersistImmediately: RegistrationSnapshot?

        if let decodedSnapshot = try? JSONDecoder().decode(RegistrationSnapshot.self, from: data) {
            lock.withLock {
                var normalizedDevices: [String: [DeviceRegistration]] = [:]
                for (rawPubkey, devices) in decodedSnapshot.devicesByPubkey {
                    normalizedDevices[rawPubkey.lowercased()] = devices
                }
                devicesByPubkey = normalizedDevices
                rebuildDeviceIndexLocked()

                // Migrate & scrub any legacy plaintext `pubkey:token` tombstones, expired
                // tombstones (>tombstoneTTL), or tombstones when clustering is disabled.
                var migratedTombstones: [String: Date] = [:]
                var scrubbedLegacyOrDisallowed = false
                for (rawKey, deletedAt) in decodedSnapshot.tombstones {
                    guard recordTombstones, !isTombstoneExpired(deletedAt, at: current) else {
                        scrubbedLegacyOrDisallowed = true
                        continue
                    }
                    if let (pubkey, token) = Self.parseLegacyTombstoneKey(rawKey) {
                        let digest = tombstoneKey(pubkeyHex: pubkey, token: token)
                        if let existing = migratedTombstones[digest] {
                            migratedTombstones[digest] = max(existing, deletedAt)
                        } else {
                            migratedTombstones[digest] = deletedAt
                        }
                        scrubbedLegacyOrDisallowed = true
                    } else if NIP98Verifier.isStrictLowercaseHex(rawKey, expectedLength: 64) {
                        if let existing = migratedTombstones[rawKey] {
                            migratedTombstones[rawKey] = max(existing, deletedAt)
                        } else {
                            migratedTombstones[rawKey] = deletedAt
                        }
                    } else {
                        scrubbedLegacyOrDisallowed = true
                    }
                }
                tombstones = migratedTombstones

                // Migrate & scrub any legacy plaintext `<eventID>:<deviceToken>` seenEventIDs.
                seenEventTimestamps = [:]
                seenKeysByEventID = [:]
                eventIDBySeenKey = [:]
                for (rawKey, seenAt) in decodedSnapshot.seenEventIDs {
                    guard !rawKey.isEmpty, !isSeenEventExpired(seenAt, at: current) else {
                        scrubbedLegacyOrDisallowed = true
                        continue
                    }
                    if let (legacyEventID, legacyToken) = Self.parseLegacyDeliveryKey(rawKey) {
                        let digest = deliveryKey(eventID: legacyEventID, deviceToken: legacyToken)
                        if let existing = seenEventTimestamps[digest] {
                            if seenAt > existing {
                                insertSeenKeyLocked(digest, eventID: legacyEventID, at: seenAt)
                            }
                        } else {
                            insertSeenKeyLocked(digest, eventID: legacyEventID, at: seenAt)
                        }
                        scrubbedLegacyOrDisallowed = true
                    } else {
                        if let existing = seenEventTimestamps[rawKey] {
                            if seenAt > existing {
                                insertSeenKeyLocked(rawKey, at: seenAt)
                            }
                        } else {
                            insertSeenKeyLocked(rawKey, at: seenAt)
                        }
                    }
                }

                pubkeySetGeneration &+= 1
                _ = trimSeenEventsLocked()
                _ = trimTombstonesLocked()
                let removedOnPrune = pruneLocked(at: current, persistIfChanged: !scrubbedLegacyOrDisallowed)
                if scrubbedLegacyOrDisallowed {
                    isDirty = false
                    scrubSnapshotToPersistImmediately = RegistrationSnapshot(
                        devicesByPubkey: devicesByPubkey,
                        tombstones: tombstones,
                        seenEventIDs: seenEventTimestamps
                    )
                } else if removedOnPrune > 0 {
                    // Already scheduled by pruneLocked above.
                }
            }
        } else if let legacy = try? JSONDecoder().decode([String: [DeviceRegistration]].self, from: data) {
            // Backwards-compatible migration from pre-cluster single-region volumes.
            lock.withLock {
                var normalizedDevices: [String: [DeviceRegistration]] = [:]
                for (rawPubkey, devices) in legacy {
                    normalizedDevices[rawPubkey.lowercased()] = devices
                }
                devicesByPubkey = normalizedDevices
                rebuildDeviceIndexLocked()
                tombstones = [:]
                seenEventTimestamps = [:]
                seenKeysByEventID = [:]
                eventIDBySeenKey = [:]
                pubkeySetGeneration &+= 1
                _ = pruneLocked(at: current, persistIfChanged: true)
            }
        }

        // Immediately rewrite `/data/registrations.json` on startup when legacy plaintext
        // tombstones or `<eventID>:<deviceToken>` entries were scrubbed so disk stays clean.
        if let scrubSnapshotToPersistImmediately {
            ioQueue.sync {
                _ = Self.writeSnapshot(scrubSnapshotToPersistImmediately, to: url)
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
        if Self.writeSnapshot(snapshot, to: url) {
            lock.withLock {
                completedDiskWrites += 1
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
