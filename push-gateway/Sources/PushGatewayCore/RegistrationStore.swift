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
/// and retained for at least `registrationTTL` (default 30 days) so an offline peer
/// rejoining before a stale registration expires cannot resurrect an unregistered token,
/// without persisting plaintext identifiers on disk.
/// `seenEventIDs` records recently seen kind-1059 event IDs (or HMAC-SHA256 digests of
/// `(eventID, deviceToken)`) with their arrival timestamp so restarts and cluster
/// failovers never re-push already delivered DMs without persisting device tokens.
public struct RegistrationSnapshot: Codable, Equatable, Sendable {
    public let devicesByPubkey: [String: [DeviceRegistration]]
    public let tombstones: [String: Date]
    public let seenEventIDs: [String: Date]
    /// Optional alias groups linking dual-written tombstone digests that represent the same
    /// logical deletion during key rotation. Omitted (`nil`) in steady state.
    public let tombstoneAliasGroups: [[String]]?
    /// Optional alias groups linking dual-written delivery dedup digests that represent the same
    /// logical delivery during key rotation. Omitted (`nil`) in steady state.
    public let seenEventAliasGroups: [[String]]?

    enum CodingKeys: String, CodingKey {
        case devicesByPubkey
        case tombstones
        case seenEventIDs
        case tombstoneAliasGroups
        case seenEventAliasGroups
    }

    public init(
        devicesByPubkey: [String: [DeviceRegistration]] = [:],
        tombstones: [String: Date] = [:],
        seenEventIDs: [String: Date] = [:],
        tombstoneAliasGroups: [[String]]? = nil,
        seenEventAliasGroups: [[String]]? = nil
    ) {
        self.devicesByPubkey = devicesByPubkey
        self.tombstones = tombstones
        self.seenEventIDs = seenEventIDs
        self.tombstoneAliasGroups = (tombstoneAliasGroups?.isEmpty == false) ? tombstoneAliasGroups : nil
        self.seenEventAliasGroups = (seenEventAliasGroups?.isEmpty == false) ? seenEventAliasGroups : nil
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.devicesByPubkey = try container.decode([String: [DeviceRegistration]].self, forKey: .devicesByPubkey)
        self.tombstones = try container.decode([String: Date].self, forKey: .tombstones)
        self.seenEventIDs = try container.decodeIfPresent([String: Date].self, forKey: .seenEventIDs) ?? [:]
        let decodedTombstoneGroups = try container.decodeIfPresent([[String]].self, forKey: .tombstoneAliasGroups)
        let decodedSeenGroups = try container.decodeIfPresent([[String]].self, forKey: .seenEventAliasGroups)
        self.tombstoneAliasGroups = (decodedTombstoneGroups?.isEmpty == false) ? decodedTombstoneGroups : nil
        self.seenEventAliasGroups = (decodedSeenGroups?.isEmpty == false) ? decodedSeenGroups : nil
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
    public let tombstoneAliasGroups: [[String]]?
    public let seenEventAliasGroups: [[String]]?
    public let nextCursor: ClusterSyncCursor?

    enum CodingKeys: String, CodingKey {
        case devicesByPubkey
        case tombstones
        case seenEventIDs
        case tombstoneAliasGroups
        case seenEventAliasGroups
        case nextCursor
    }

    public init(
        devicesByPubkey: [String: [DeviceRegistration]] = [:],
        tombstones: [String: Date] = [:],
        seenEventIDs: [String: Date] = [:],
        tombstoneAliasGroups: [[String]]? = nil,
        seenEventAliasGroups: [[String]]? = nil,
        nextCursor: ClusterSyncCursor? = nil
    ) {
        self.devicesByPubkey = devicesByPubkey
        self.tombstones = tombstones
        self.seenEventIDs = seenEventIDs
        self.tombstoneAliasGroups = (tombstoneAliasGroups?.isEmpty == false) ? tombstoneAliasGroups : nil
        self.seenEventAliasGroups = (seenEventAliasGroups?.isEmpty == false) ? seenEventAliasGroups : nil
        self.nextCursor = nextCursor
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.devicesByPubkey = try container.decode([String: [DeviceRegistration]].self, forKey: .devicesByPubkey)
        self.tombstones = try container.decode([String: Date].self, forKey: .tombstones)
        self.seenEventIDs = try container.decodeIfPresent([String: Date].self, forKey: .seenEventIDs) ?? [:]
        let decodedTombstoneGroups = try container.decodeIfPresent([[String]].self, forKey: .tombstoneAliasGroups)
        let decodedSeenGroups = try container.decodeIfPresent([[String]].self, forKey: .seenEventAliasGroups)
        self.tombstoneAliasGroups = (decodedTombstoneGroups?.isEmpty == false) ? decodedTombstoneGroups : nil
        self.seenEventAliasGroups = (decodedSeenGroups?.isEmpty == false) ? decodedSeenGroups : nil
        self.nextCursor = try container.decodeIfPresent(ClusterSyncCursor.self, forKey: .nextCursor)
    }

    public var asSnapshot: RegistrationSnapshot {
        RegistrationSnapshot(
            devicesByPubkey: devicesByPubkey,
            tombstones: tombstones,
            seenEventIDs: seenEventIDs,
            tombstoneAliasGroups: tombstoneAliasGroups,
            seenEventAliasGroups: seenEventAliasGroups
        )
    }
}

public final class RegistrationStore: @unchecked Sendable {
    /// Resolved primary and fallback input key materials for `RegistrationStore` HMAC digests.
    public struct ResolvedDigestKeys: Equatable, Sendable {
        public let primary: SymmetricKey
        /// Additional keys verified on reads (tombstone fencing and delivery dedup).
        public let fallbacks: [SymmetricKey]
        /// Subset of `fallbacks` also dual-written alongside `primary` during an active cluster
        /// key rotation so un-upgraded peers still recognize new tombstones and delivery markers.
        public let dualWriteFallbacks: [SymmetricKey]
        public let sourceDescription: String
        /// Operator-facing warnings to log at startup (e.g. node-local `.digest-key` present when clustering).
        public let warnings: [String]

        public init(
            primary: SymmetricKey,
            fallbacks: [SymmetricKey] = [],
            dualWriteFallbacks: [SymmetricKey] = [],
            sourceDescription: String = "explicit",
            warnings: [String] = []
        ) {
            self.primary = primary
            self.fallbacks = fallbacks
            self.dualWriteFallbacks = dualWriteFallbacks
            self.sourceDescription = sourceDescription
            self.warnings = warnings
        }
    }

    public static let defaultRegistrationTTL: TimeInterval = 30 * 24 * 60 * 60
    /// Retain hashed unregistration tombstones for at least `registrationTTL` (default 30 days)
    /// so a peer offline longer than the sync interval cannot resurrect an unregistered token
    /// before its stale registration expires.
    public static let defaultTombstoneTTL: TimeInterval = defaultRegistrationTTL
    /// Retain seen kind-1059 event IDs for 72 hours (comfortably longer than
    /// `RelayWatcher.maxGiftWrapLookbackSeconds` of 54 hours) so restarts and
    /// multi-region failovers never re-push already delivered DMs.
    public static let defaultSeenEventTTL: TimeInterval = 3 * 24 * 60 * 60
    public static let defaultMaxPubkeys = 50_000
    public static let defaultMaxTombstones = 50_000
    public static let defaultMaxSeenEvents = 8192
    public static let defaultPersistDebounceInterval: TimeInterval = 0.25
    public static let defaultFailedPersistRetryInterval: TimeInterval = 5.0
    public static let defaultSyncPageLimit = 1_000
    public static let maxSyncPageLimit = 2_000
    public static let defaultMaxSyncPageBytes = 1_500_000
    public static let standaloneDigestKeyFilename = ".digest-key"
    private static let maxAliasesPerGroup = 8
    private static let maxAliasExpansionFactor = 4
    private static let readPruneMinIntervalSeconds: TimeInterval = 1.0
    private static let defaultDigestKeyMaterial = Data("bitchat-push-gateway-default-digest-key-v1".utf8)
    private static let digestHKDFSalt = Data("bitchat-push-gateway-store-keys-v1".utf8)
    private static let tombstoneKeyInfo = Data("bitchat-push-gateway-tombstone-hmac-v1".utf8)
    private static let deliveryKeyInfo = Data("bitchat-push-gateway-delivery-hmac-v1".utf8)

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.store-io")
    private let persistenceURL: URL?
    private let persistDebounceInterval: TimeInterval
    private let failedPersistRetryInterval: TimeInterval
    private let snapshotWriter: @Sendable (RegistrationSnapshot, URL) -> Bool
    public let registrationTTL: TimeInterval
    public let tombstoneTTL: TimeInterval
    public let seenEventTTL: TimeInterval
    public let maxPubkeys: Int
    public let maxTombstones: Int
    public let maxSeenEvents: Int
    public let recordTombstones: Bool
    private let tombstoneHMACKey: SymmetricKey
    private let deliveryHMACKey: SymmetricKey
    private let fallbackTombstoneHMACKeys: [SymmetricKey]
    private let fallbackDeliveryHMACKeys: [SymmetricKey]
    private let dualWriteTombstoneHMACKeys: [SymmetricKey]
    private let dualWriteDeliveryHMACKeys: [SymmetricKey]
    private let clock: @Sendable () -> Date
    private var devicesByPubkey: [String: [DeviceRegistration]] = [:]
    private var deviceIndexByTombstoneDigest: [String: (pubkey: String, tokenLower: String)] = [:]
    private var tombstones: [String: Date] = [:]
    private var nextAliasGroupID: UInt64 = 1
    private var tombstoneAliasGroupIDByKey: [String: UInt64] = [:]
    private var tombstoneKeysByGroupID: [UInt64: Set<String>] = [:]
    private var seenEventTimestamps: [String: Date] = [:]
    private var seenAliasGroupIDByKey: [String: UInt64] = [:]
    private var seenKeysByGroupID: [UInt64: Set<String>] = [:]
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
    private static let maxDevicesPerPubkey = 8
    private static let inFlightDeliveryTTL: TimeInterval = 60

    public convenience init(
        persistenceURL: URL? = nil,
        registrationTTL: TimeInterval = defaultRegistrationTTL,
        tombstoneTTL: TimeInterval? = nil,
        seenEventTTL: TimeInterval = defaultSeenEventTTL,
        maxPubkeys: Int = defaultMaxPubkeys,
        maxTombstones: Int = defaultMaxTombstones,
        maxSeenEvents: Int = defaultMaxSeenEvents,
        persistDebounceInterval: TimeInterval = defaultPersistDebounceInterval,
        recordTombstones: Bool = true,
        digestKey: SymmetricKey? = nil,
        digestKeyMaterial: Data? = nil,
        fallbackDigestKeys: [SymmetricKey] = [],
        dualWriteFallbackKeys: [SymmetricKey]? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            persistenceURL: persistenceURL,
            registrationTTL: registrationTTL,
            tombstoneTTL: tombstoneTTL,
            seenEventTTL: seenEventTTL,
            maxPubkeys: maxPubkeys,
            maxTombstones: maxTombstones,
            maxSeenEvents: maxSeenEvents,
            persistDebounceInterval: persistDebounceInterval,
            failedPersistRetryInterval: Self.defaultFailedPersistRetryInterval,
            recordTombstones: recordTombstones,
            digestKey: digestKey,
            digestKeyMaterial: digestKeyMaterial,
            fallbackDigestKeys: fallbackDigestKeys,
            dualWriteFallbackKeys: dualWriteFallbackKeys,
            snapshotWriter: { RegistrationStore.writeSnapshot($0, to: $1) },
            now: now
        )
    }

    internal init(
        persistenceURL: URL? = nil,
        registrationTTL: TimeInterval = defaultRegistrationTTL,
        tombstoneTTL: TimeInterval? = nil,
        seenEventTTL: TimeInterval = defaultSeenEventTTL,
        maxPubkeys: Int = defaultMaxPubkeys,
        maxTombstones: Int = defaultMaxTombstones,
        maxSeenEvents: Int = defaultMaxSeenEvents,
        persistDebounceInterval: TimeInterval = defaultPersistDebounceInterval,
        failedPersistRetryInterval: TimeInterval = defaultFailedPersistRetryInterval,
        recordTombstones: Bool = true,
        digestKey: SymmetricKey? = nil,
        digestKeyMaterial: Data? = nil,
        fallbackDigestKeys: [SymmetricKey] = [],
        dualWriteFallbackKeys: [SymmetricKey]? = nil,
        snapshotWriter: @escaping @Sendable (RegistrationSnapshot, URL) -> Bool = { RegistrationStore.writeSnapshot($0, to: $1) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let resolvedPrimaryKey: SymmetricKey
        if let digestKey, digestKey.bitCount > 0 {
            resolvedPrimaryKey = digestKey
        } else if let digestKeyMaterial, !digestKeyMaterial.isEmpty {
            resolvedPrimaryKey = SymmetricKey(data: digestKeyMaterial)
        } else {
            resolvedPrimaryKey = SymmetricKey(data: Self.defaultDigestKeyMaterial)
        }

        var uniqueFallbacks: [SymmetricKey] = []
        for candidate in fallbackDigestKeys {
            guard candidate.bitCount > 0, candidate != resolvedPrimaryKey else { continue }
            if !uniqueFallbacks.contains(candidate) {
                uniqueFallbacks.append(candidate)
            }
        }

        // When `dualWriteFallbackKeys` is omitted, dual-write all `fallbackDigestKeys`
        // (empty in steady state -> single primary digest written; non-empty during rotation
        // -> dual-written so un-upgraded peers still recognize tombstones and delivery markers).
        var uniqueDualWrites: [SymmetricKey] = []
        for candidate in (dualWriteFallbackKeys ?? uniqueFallbacks) {
            guard candidate.bitCount > 0, candidate != resolvedPrimaryKey else { continue }
            if !uniqueDualWrites.contains(candidate) {
                uniqueDualWrites.append(candidate)
            }
            if !uniqueFallbacks.contains(candidate) {
                uniqueFallbacks.append(candidate)
            }
        }

        let resolvedRegistrationTTL = max(60, registrationTTL)
        self.persistenceURL = persistenceURL
        self.persistDebounceInterval = max(0.01, persistDebounceInterval)
        self.failedPersistRetryInterval = max(0.01, failedPersistRetryInterval)
        self.snapshotWriter = snapshotWriter
        self.registrationTTL = resolvedRegistrationTTL
        self.tombstoneTTL = max(resolvedRegistrationTTL, tombstoneTTL ?? resolvedRegistrationTTL)
        self.seenEventTTL = max(60, seenEventTTL)
        self.maxPubkeys = max(1, maxPubkeys)
        self.maxTombstones = max(1, maxTombstones)
        self.maxSeenEvents = max(1, maxSeenEvents)
        self.recordTombstones = recordTombstones
        self.tombstoneHMACKey = Self.deriveTombstoneKey(from: resolvedPrimaryKey)
        self.deliveryHMACKey = Self.deriveDeliveryKey(from: resolvedPrimaryKey)
        self.fallbackTombstoneHMACKeys = uniqueFallbacks.map { Self.deriveTombstoneKey(from: $0) }
        self.fallbackDeliveryHMACKeys = uniqueFallbacks.map { Self.deriveDeliveryKey(from: $0) }
        self.dualWriteTombstoneHMACKeys = uniqueDualWrites.map { Self.deriveTombstoneKey(from: $0) }
        self.dualWriteDeliveryHMACKeys = uniqueDualWrites.map { Self.deriveDeliveryKey(from: $0) }
        self.clock = now
        load()
    }

    deinit {
        scheduledPersistWorkItem?.cancel()
    }

    internal var diskWriteCount: Int {
        lock.withLock { completedDiskWrites }
    }

    internal var hasPendingPersist: Bool {
        lock.withLock { isDirty }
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
            self.writeSnapshotToDiskIfDirty(scheduleRetryOnFailure: false)
        }
        // If disk was still unavailable during flush, keep retrying asynchronously so an idle
        // gateway eventually persists pending state (including startup plaintext scrubs).
        lock.withLock {
            if isDirty {
                schedulePersistLocked(delay: failedPersistRetryInterval)
            }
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
            let allPairKeys = allTombstoneDigests(pubkeyHex: key, token: device.token)

            // Ensure a local re-registration always strictly beats any prior local tombstone
            // (including tombstones recorded under a fallback key prior to key rotation).
            var newestDeletedAt: Date?
            for candidateKey in allPairKeys {
                if let deletedAt = tombstones[candidateKey] {
                    if let existing = newestDeletedAt {
                        newestDeletedAt = max(existing, deletedAt)
                    } else {
                        newestDeletedAt = deletedAt
                    }
                }
                _ = removeTombstoneKeyLocked(candidateKey)
            }
            let effectiveUpdatedAt: Date
            if let deletedAt = newestDeletedAt, deletedAt >= device.updatedAt {
                effectiveUpdatedAt = deletedAt.addingTimeInterval(0.001)
            } else {
                effectiveUpdatedAt = device.updatedAt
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
            let allPairKeys = allTombstoneDigests(pubkeyHex: key, token: token)
            let writePairKeys = writeTombstoneDigests(pubkeyHex: key, token: token)
            let writePairKeySet = Set(writePairKeys)
            var mutated = false
            if recordTombstones {
                var effectiveDeletedAt = current
                for candidateKey in allPairKeys {
                    if let existing = tombstones[candidateKey] {
                        effectiveDeletedAt = max(effectiveDeletedAt, existing)
                    }
                    if !writePairKeySet.contains(candidateKey),
                       removeTombstoneKeyLocked(candidateKey) {
                        mutated = true
                    }
                }
                for writeKey in writePairKeys {
                    if let existingTombstone = tombstones[writeKey] {
                        if effectiveDeletedAt > existingTombstone {
                            tombstones[writeKey] = effectiveDeletedAt
                            mutated = true
                        }
                    } else {
                        tombstones[writeKey] = effectiveDeletedAt
                        mutated = true
                    }
                }
                if writePairKeys.count > 1 {
                    registerTombstoneAliasGroupLocked(writePairKeys)
                }
                if trimTombstonesLocked() {
                    mutated = true
                }
            } else {
                for candidateKey in allPairKeys where removeTombstoneKeyLocked(candidateKey) {
                    mutated = true
                }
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
                for digest in allPairKeys {
                    deviceIndexByTombstoneDigest.removeValue(forKey: digest)
                }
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
            let writePairKeys = writeTombstoneDigests(pubkeyHex: key, token: token)
            if mergeHashedTombstoneLocked(
                digestKey: writePairKeys[0],
                extraWriteDigests: Array(writePairKeys.dropFirst()),
                deletedAt: deletedAt,
                at: current
            ) {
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
            return makeSnapshotLocked()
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
            // Defer tombstone trimming until incoming alias groups are registered so a receiver
            // without local dual-write keys counts each remote alias group as one logical deletion.
            for (rawKey, deletedAt) in remote.tombstones {
                let normalizedDigests = normalizeIncomingTombstoneKeys(rawKey)
                guard let firstDigest = normalizedDigests.first else { continue }
                if mergeHashedTombstoneLocked(
                    digestKey: firstDigest,
                    extraWriteDigests: Array(normalizedDigests.dropFirst()),
                    deletedAt: deletedAt,
                    at: current,
                    deferTrim: true
                ) {
                    mutated = true
                }
            }
            if registerIncomingTombstoneAliasGroupsLocked(remote.tombstoneAliasGroups) {
                mutated = true
            }
            if trimTombstonesLocked() {
                mutated = true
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
                let (normalizedKeys, eventID) = normalizeIncomingSeenKeys(rawSeenKey)
                for normalizedKey in normalizedKeys {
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
                if normalizedKeys.count > 1 {
                    registerSeenAliasGroupLocked(normalizedKeys)
                }
            }
            if registerIncomingSeenAliasGroupsLocked(remote.seenEventAliasGroups) {
                mutated = true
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

    private static func aliasGroups(
        forKeys keys: [String],
        inMap groupByKey: [String: [String]]
    ) -> [[String]]? {
        guard !groupByKey.isEmpty, !keys.isEmpty else { return nil }
        var seen: Set<[String]> = []
        var result: [[String]] = []
        for key in keys {
            if let group = groupByKey[key], group.count >= 2, seen.insert(group).inserted {
                result.append(group)
            }
        }
        guard !result.isEmpty else { return nil }
        result.sort { lhs, rhs in
            lhs.lexicographicallyPrecedes(rhs)
        }
        return result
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

        let (
            pubEntries, hasExtraPub,
            tombEntries, hasExtraTomb, tombGroupByKey,
            seenEntries, hasExtraSeen, seenGroupByKey
        ): (
            [(String, [DeviceRegistration])], Bool,
            [(String, Date)], Bool, [String: [String]],
            [(String, Date)], Bool, [String: [String]]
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
            var tGroups: [String: [String]] = [:]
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
                if !tombstoneKeysByGroupID.isEmpty {
                    for (k, _) in tSlice {
                        if let gid = tombstoneAliasGroupIDByKey[k],
                           let members = tombstoneKeysByGroupID[gid],
                           members.count >= 2 {
                            tGroups[k] = members.sorted()
                        }
                    }
                }
            }

            let sSlice: [(String, Date)]
            let sMore: Bool
            var sGroups: [String: [String]] = [:]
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
                if !seenKeysByGroupID.isEmpty {
                    for (k, _) in sSlice {
                        if let gid = seenAliasGroupIDByKey[k],
                           let members = seenKeysByGroupID[gid],
                           members.count >= 2 {
                            sGroups[k] = members.sorted()
                        }
                    }
                }
            }

            return (pSlice, pMore, tSlice, tMore, tGroups, sSlice, sMore, sGroups)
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

            let pageTombGroups = Self.aliasGroups(forKeys: tTake.map(\.0), inMap: tombGroupByKey)
            let pageSeenGroups = Self.aliasGroups(forKeys: sTake.map(\.0), inMap: seenGroupByKey)
            let response = ClusterSyncResponse(
                devicesByPubkey: Dictionary(uniqueKeysWithValues: pTake),
                tombstones: Dictionary(uniqueKeysWithValues: tTake),
                seenEventIDs: Dictionary(uniqueKeysWithValues: sTake),
                tombstoneAliasGroups: pageTombGroups,
                seenEventAliasGroups: pageSeenGroups,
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

        var tombGroupByKey: [String: [String]] = [:]
        if let groups = full.tombstoneAliasGroups {
            for group in groups where group.count >= 2 {
                let sortedGroup = group.sorted()
                for key in sortedGroup {
                    tombGroupByKey[key] = sortedGroup
                }
            }
        }
        var seenGroupByKey: [String: [String]] = [:]
        if let groups = full.seenEventAliasGroups {
            for group in groups where group.count >= 2 {
                let sortedGroup = group.sorted()
                for key in sortedGroup {
                    seenGroupByKey[key] = sortedGroup
                }
            }
        }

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
                let pageTombKeySlice = Array(tombKeys[tIdx..<tEnd])
                for k in pageTombKeySlice {
                    if let v = full.tombstones[k] { tDict[k] = v }
                }

                var sDict: [String: Date] = [:]
                sDict.reserveCapacity(sEnd - sIdx)
                let pageSeenKeySlice = Array(seenKeys[sIdx..<sEnd])
                for k in pageSeenKeySlice {
                    if let v = full.seenEventIDs[k] { sDict[k] = v }
                }

                let candidate = RegistrationSnapshot(
                    devicesByPubkey: pDict,
                    tombstones: tDict,
                    seenEventIDs: sDict,
                    tombstoneAliasGroups: Self.aliasGroups(forKeys: pageTombKeySlice, inMap: tombGroupByKey),
                    seenEventAliasGroups: Self.aliasGroups(forKeys: pageSeenKeySlice, inMap: seenGroupByKey)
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

    /// Resolves primary and rotation-fallback digest keys for `RegistrationStore`.
    ///
    /// - When `STORE_DIGEST_KEY` is configured, it is always used as the primary key so
    ///   persisted digests stay decoupled from `CLUSTER_SECRET` and APNs `.p8` rotations.
    /// - In standalone mode without `STORE_DIGEST_KEY`, a 256-bit random key is persisted at
    ///   `<stateDir>/.digest-key` (`0600`) so rotating `.p8` or enabling clustering later does
    ///   not invalidate persisted delivery dedup keys.
    /// - In clustered mode without `STORE_DIGEST_KEY`, the cluster secret (or `.p8`-derived
    ///   cluster token) is used as primary so all regions derive identical digests.
    /// - `fallbacks` always includes `STORE_DIGEST_KEY_PREVIOUS`, any existing `.digest-key`,
    ///   `clusterAuthToken`, and the `.p8`-derived fallback token (deduplicated, excluding primary)
    ///   so adding `CLUSTER_SECRET`, adopting `STORE_DIGEST_KEY`, or rotating keys preserves
    ///   existing tombstones and `seenEventIDs` with zero duplicate pushes or resurrections.
    public static func resolveDigestKeys(
        explicitDigestKey: String?,
        previousDigestKey: String? = nil,
        clusterAuthToken: String? = nil,
        privateKeyPEM: String,
        clusterEnabled: Bool,
        stateDirectoryURL: URL? = nil
    ) -> ResolvedDigestKeys {
        let cleanExplicit = explicitDigestKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicit = (cleanExplicit?.isEmpty == false) ? cleanExplicit : nil

        // Check emptiness on trimmed text, but preserve raw bytes when an operator passes an
        // APNs `.p8` PEM in `STORE_DIGEST_KEY_PREVIOUS` so a trailing newline matches the
        // untrimmed `privateKeyPEM` bytes previously hashed by `ClusterAuth.deriveToken`.
        let rawPrevious: String?
        let trimmedPrevious: String?
        if let rawPrev = previousDigestKey {
            let trimmed = rawPrev.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                rawPrevious = rawPrev
                trimmedPrevious = trimmed
            } else {
                rawPrevious = nil
                trimmedPrevious = nil
            }
        } else {
            rawPrevious = nil
            trimmedPrevious = nil
        }

        let cleanClusterToken = clusterAuthToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let clusterToken = (cleanClusterToken?.isEmpty == false) ? cleanClusterToken : nil

        let apnsDerivedToken = ClusterAuth.deriveToken(fromPrivateKeyPEM: privateKeyPEM)
        let keyFileURL = stateDirectoryURL?.appendingPathComponent(standaloneDigestKeyFilename)
        let existingPersistedKey = keyFileURL.flatMap { loadPersistedDigestKey(from: $0) }
        var warnings: [String] = []

        let primary: SymmetricKey
        let sourceDescription: String
        if let explicit {
            primary = SymmetricKey(data: Data(explicit.utf8))
            sourceDescription = "explicit STORE_DIGEST_KEY"
        } else if !clusterEnabled {
            if let existingPersistedKey {
                primary = existingPersistedKey
                sourceDescription = "persisted \(standaloneDigestKeyFilename)"
            } else if let keyFileURL, let created = createPersistedDigestKey(at: keyFileURL) {
                primary = created
                sourceDescription = "persisted \(standaloneDigestKeyFilename)"
            } else {
                primary = SymmetricKey(data: Data(privateKeyPEM.utf8))
                sourceDescription = "APNs .p8 fallback (local key file unavailable)"
            }
        } else if let clusterToken {
            primary = SymmetricKey(data: Data(clusterToken.utf8))
            sourceDescription = (clusterToken == apnsDerivedToken)
                ? "APNs .p8-derived cluster fallback"
                : "CLUSTER_SECRET"
        } else {
            primary = SymmetricKey(data: Data(apnsDerivedToken.utf8))
            sourceDescription = "APNs .p8-derived cluster fallback"
        }

        if clusterEnabled, explicit == nil, existingPersistedKey != nil {
            warnings.append(
                "Found standalone \(standaloneDigestKeyFilename) while clustering is enabled without STORE_DIGEST_KEY; delivery markers written under that node-local key remain readable only on this node until you promote \(standaloneDigestKeyFilename) to a shared STORE_DIGEST_KEY (or STORE_DIGEST_KEY_PREVIOUS) across all cluster peers."
            )
        }

        var previousPEMVariants: [String] = []
        if let rawPrevious, let trimmedPrevious, rawPrevious.contains("-----BEGIN") {
            previousPEMVariants.append(rawPrevious)
            if trimmedPrevious != rawPrevious {
                previousPEMVariants.append(trimmedPrevious)
            }
            let trimmedWithNewline = trimmedPrevious + "\n"
            if !previousPEMVariants.contains(trimmedWithNewline) {
                previousPEMVariants.append(trimmedWithNewline)
            }
        }

        var dualWriteCandidates: [SymmetricKey] = []
        if clusterEnabled, let trimmedPrevious {
            if !previousPEMVariants.isEmpty {
                for pemVariant in previousPEMVariants {
                    let derived = ClusterAuth.deriveToken(fromPrivateKeyPEM: pemVariant)
                    dualWriteCandidates.append(SymmetricKey(data: Data(derived.utf8)))
                }
            } else {
                dualWriteCandidates.append(SymmetricKey(data: Data(trimmedPrevious.utf8)))
            }
        }
        var dualWriteFallbacks: [SymmetricKey] = []
        for candidate in dualWriteCandidates {
            guard candidate.bitCount > 0, candidate != primary else { continue }
            if !dualWriteFallbacks.contains(candidate) {
                dualWriteFallbacks.append(candidate)
            }
        }

        var readCandidates: [SymmetricKey] = dualWriteFallbacks
        if let rawPrevious, let trimmedPrevious {
            if !previousPEMVariants.isEmpty {
                for pemVariant in previousPEMVariants {
                    let derived = ClusterAuth.deriveToken(fromPrivateKeyPEM: pemVariant)
                    readCandidates.append(SymmetricKey(data: Data(derived.utf8)))
                    readCandidates.append(SymmetricKey(data: Data(pemVariant.utf8)))
                }
            } else {
                readCandidates.append(SymmetricKey(data: Data(trimmedPrevious.utf8)))
                if rawPrevious != trimmedPrevious {
                    readCandidates.append(SymmetricKey(data: Data(rawPrevious.utf8)))
                }
            }
        }
        if let existingPersistedKey {
            readCandidates.append(existingPersistedKey)
        }
        if let clusterToken {
            readCandidates.append(SymmetricKey(data: Data(clusterToken.utf8)))
        }
        readCandidates.append(SymmetricKey(data: Data(apnsDerivedToken.utf8)))
        if !clusterEnabled, !privateKeyPEM.isEmpty {
            readCandidates.append(SymmetricKey(data: Data(privateKeyPEM.utf8)))
        }

        var fallbacks: [SymmetricKey] = []
        for candidate in readCandidates {
            guard candidate.bitCount > 0, candidate != primary else { continue }
            if !fallbacks.contains(candidate) {
                fallbacks.append(candidate)
            }
        }

        return ResolvedDigestKeys(
            primary: primary,
            fallbacks: fallbacks,
            dualWriteFallbacks: dualWriteFallbacks,
            sourceDescription: sourceDescription,
            warnings: warnings
        )
    }

    private static func loadPersistedDigestKey(from fileURL: URL) -> SymmetricKey? {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            return nil
        }
        if let text = String(data: data, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return SymmetricKey(data: Data(trimmed.utf8))
        }
        return SymmetricKey(data: data)
    }

    private static func createPersistedDigestKey(at fileURL: URL) -> SymmetricKey? {
        let dir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let randomBytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let hexKey = NIP98Verifier.lowercaseHex(randomBytes)
        let payload = Data("\(hexKey)\n".utf8)
        let tmpURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).tmp.\(UUID().uuidString)")
        defer {
            if FileManager.default.fileExists(atPath: tmpURL.path) {
                try? FileManager.default.removeItem(at: tmpURL)
            }
        }

        guard FileManager.default.createFile(
            atPath: tmpURL.path,
            contents: payload,
            attributes: [.posixPermissions: NSNumber(value: 0o600)]
        ) else {
            return nil
        }

        #if canImport(Darwin) || canImport(Glibc)
        _ = tmpURL.path.withCString { chmod($0, mode_t(0o600)) }
        let linkResult = tmpURL.path.withCString { src in
            fileURL.path.withCString { dst in
                link(src, dst)
            }
        }
        if linkResult != 0 {
            if errno == EEXIST, let existing = loadPersistedDigestKey(from: fileURL) {
                return existing
            }
            let renameResult = tmpURL.path.withCString { src in
                fileURL.path.withCString { dst in
                    rename(src, dst)
                }
            }
            guard renameResult == 0 else { return nil }
        }
        _ = fileURL.path.withCString { chmod($0, mode_t(0o600)) }
        #else
        do {
            try payload.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: fileURL.path
            )
        } catch {
            return nil
        }
        #endif

        return SymmetricKey(data: Data(hexKey.utf8))
    }

    public static func deriveTombstoneKey(from inputKeyMaterial: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKeyMaterial,
            salt: digestHKDFSalt,
            info: tombstoneKeyInfo,
            outputByteCount: 32
        )
    }

    public static func deriveTombstoneKey(fromKeyMaterial keyMaterial: Data) -> SymmetricKey {
        deriveTombstoneKey(from: SymmetricKey(data: keyMaterial))
    }

    public static func deriveDeliveryKey(from inputKeyMaterial: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKeyMaterial,
            salt: digestHKDFSalt,
            info: deliveryKeyInfo,
            outputByteCount: 32
        )
    }

    public static func deriveDeliveryKey(fromKeyMaterial keyMaterial: Data) -> SymmetricKey {
        deriveDeliveryKey(from: SymmetricKey(data: keyMaterial))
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

    /// Keyed per-device delivery dedup digest using this store's primary HKDF-derived delivery key.
    public func deliveryKey(eventID: String, deviceToken: String) -> String {
        Self.computeKeyedDigest(
            domain: "delivery:",
            first: eventID.lowercased(),
            second: deviceToken.lowercased(),
            using: deliveryHMACKey
        )
    }

    private func allDeliveryDigests(eventID: String, deviceToken: String) -> [String] {
        let lowerEvent = eventID.lowercased()
        let lowerToken = deviceToken.lowercased()
        var digests: [String] = []
        digests.reserveCapacity(1 + fallbackDeliveryHMACKeys.count)
        digests.append(
            Self.computeKeyedDigest(
                domain: "delivery:",
                first: lowerEvent,
                second: lowerToken,
                using: deliveryHMACKey
            )
        )
        for fallbackKey in fallbackDeliveryHMACKeys {
            digests.append(
                Self.computeKeyedDigest(
                    domain: "delivery:",
                    first: lowerEvent,
                    second: lowerToken,
                    using: fallbackKey
                )
            )
        }
        return digests
    }

    private func writeDeliveryDigests(eventID: String, deviceToken: String) -> [String] {
        let lowerEvent = eventID.lowercased()
        let lowerToken = deviceToken.lowercased()
        var digests: [String] = []
        digests.reserveCapacity(1 + dualWriteDeliveryHMACKeys.count)
        digests.append(
            Self.computeKeyedDigest(
                domain: "delivery:",
                first: lowerEvent,
                second: lowerToken,
                using: deliveryHMACKey
            )
        )
        for fallbackKey in dualWriteDeliveryHMACKeys {
            digests.append(
                Self.computeKeyedDigest(
                    domain: "delivery:",
                    first: lowerEvent,
                    second: lowerToken,
                    using: fallbackKey
                )
            )
        }
        return digests
    }

    private func allTombstoneDigests(pubkeyHex: String, token: String) -> [String] {
        let lowerPubkey = pubkeyHex.lowercased()
        let lowerToken = token.lowercased()
        var digests: [String] = []
        digests.reserveCapacity(1 + fallbackTombstoneHMACKeys.count)
        digests.append(
            Self.computeKeyedDigest(
                domain: "tombstone:",
                first: lowerPubkey,
                second: lowerToken,
                using: tombstoneHMACKey
            )
        )
        for fallbackKey in fallbackTombstoneHMACKeys {
            digests.append(
                Self.computeKeyedDigest(
                    domain: "tombstone:",
                    first: lowerPubkey,
                    second: lowerToken,
                    using: fallbackKey
                )
            )
        }
        return digests
    }

    private func writeTombstoneDigests(pubkeyHex: String, token: String) -> [String] {
        let lowerPubkey = pubkeyHex.lowercased()
        let lowerToken = token.lowercased()
        var digests: [String] = []
        digests.reserveCapacity(1 + dualWriteTombstoneHMACKeys.count)
        digests.append(
            Self.computeKeyedDigest(
                domain: "tombstone:",
                first: lowerPubkey,
                second: lowerToken,
                using: tombstoneHMACKey
            )
        )
        for fallbackKey in dualWriteTombstoneHMACKeys {
            digests.append(
                Self.computeKeyedDigest(
                    domain: "tombstone:",
                    first: lowerPubkey,
                    second: lowerToken,
                    using: fallbackKey
                )
            )
        }
        return digests
    }

    private static func parseLegacyDeliveryKey(_ key: String) -> (eventID: String, deviceToken: String)? {
        guard let colon = key.lastIndex(of: ":") else { return nil }
        let eventID = String(key[..<colon]).lowercased()
        let token = String(key[key.index(after: colon)...]).lowercased()
        guard !eventID.isEmpty, !token.isEmpty else { return nil }
        return (eventID, token)
    }

    private func normalizeIncomingSeenKeys(_ rawKey: String) -> (keys: [String], eventID: String?) {
        if let (legacyEventID, legacyToken) = Self.parseLegacyDeliveryKey(rawKey) {
            return (writeDeliveryDigests(eventID: legacyEventID, deviceToken: legacyToken), legacyEventID)
        }
        return ([rawKey], nil)
    }

    private func insertSeenKeyLocked(_ key: String, eventID: String? = nil, at timestamp: Date) {
        seenEventTimestamps[key] = timestamp
        let indexedBase = (eventID ?? key).lowercased()
        eventIDBySeenKey[key] = indexedBase
        seenKeysByEventID[indexedBase, default: []].insert(key)
    }

    private func makeSnapshotLocked() -> RegistrationSnapshot {
        let exportedTombstoneGroups: [[String]]?
        if tombstoneKeysByGroupID.isEmpty {
            exportedTombstoneGroups = nil
        } else {
            let groups = tombstoneKeysByGroupID.values
                .filter { $0.count >= 2 }
                .map { $0.sorted() }
                .sorted { $0.lexicographicallyPrecedes($1) }
            exportedTombstoneGroups = groups.isEmpty ? nil : groups
        }
        let exportedSeenGroups: [[String]]?
        if seenKeysByGroupID.isEmpty {
            exportedSeenGroups = nil
        } else {
            let groups = seenKeysByGroupID.values
                .filter { $0.count >= 2 }
                .map { $0.sorted() }
                .sorted { $0.lexicographicallyPrecedes($1) }
            exportedSeenGroups = groups.isEmpty ? nil : groups
        }
        return RegistrationSnapshot(
            devicesByPubkey: devicesByPubkey,
            tombstones: tombstones,
            seenEventIDs: seenEventTimestamps,
            tombstoneAliasGroups: exportedTombstoneGroups,
            seenEventAliasGroups: exportedSeenGroups
        )
    }

    private func removeSeenKeyLocked(_ key: String) {
        seenEventTimestamps.removeValue(forKey: key)
        if let groupID = seenAliasGroupIDByKey.removeValue(forKey: key),
           var group = seenKeysByGroupID[groupID] {
            group.remove(key)
            if group.count < 2 {
                seenKeysByGroupID.removeValue(forKey: groupID)
                for remaining in group {
                    seenAliasGroupIDByKey.removeValue(forKey: remaining)
                }
            } else {
                seenKeysByGroupID[groupID] = group
            }
        }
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

    @discardableResult
    private func registerSeenAliasGroupLocked(_ keys: [String]) -> Bool {
        guard keys.count >= 2, keys.count <= Self.maxAliasesPerGroup else { return false }
        let uniqueKeys = Set(keys)
        guard uniqueKeys.count >= 2, uniqueKeys.count <= Self.maxAliasesPerGroup else { return false }
        if let first = uniqueKeys.first,
           let existingID = seenAliasGroupIDByKey[first],
           seenKeysByGroupID[existingID] == uniqueKeys {
            return false
        }
        for key in uniqueKeys {
            if let oldGroupID = seenAliasGroupIDByKey.removeValue(forKey: key),
               var oldGroup = seenKeysByGroupID[oldGroupID] {
                oldGroup.remove(key)
                if oldGroup.count < 2 {
                    seenKeysByGroupID.removeValue(forKey: oldGroupID)
                    for remaining in oldGroup {
                        seenAliasGroupIDByKey.removeValue(forKey: remaining)
                    }
                } else {
                    seenKeysByGroupID[oldGroupID] = oldGroup
                }
            }
        }
        let groupID = nextAliasGroupID
        nextAliasGroupID &+= 1
        seenKeysByGroupID[groupID] = uniqueKeys
        for key in uniqueKeys {
            seenAliasGroupIDByKey[key] = groupID
        }
        return true
    }

    @discardableResult
    private func registerIncomingSeenAliasGroupsLocked(_ groups: [[String]]?) -> Bool {
        guard let groups, !groups.isEmpty else { return false }
        var mutated = false
        for rawGroup in groups {
            guard rawGroup.count >= 2, rawGroup.count <= Self.maxAliasesPerGroup else { continue }
            var presentKeys: [String] = []
            presentKeys.reserveCapacity(rawGroup.count)
            for key in rawGroup {
                if seenEventTimestamps[key] != nil, !presentKeys.contains(key) {
                    presentKeys.append(key)
                }
            }
            if presentKeys.count >= 2, registerSeenAliasGroupLocked(presentKeys) {
                mutated = true
            }
        }
        return mutated
    }

    @discardableResult
    private func removeTombstoneKeyLocked(_ key: String) -> Bool {
        let removed = tombstones.removeValue(forKey: key) != nil
        if let groupID = tombstoneAliasGroupIDByKey.removeValue(forKey: key),
           var group = tombstoneKeysByGroupID[groupID] {
            group.remove(key)
            if group.count < 2 {
                tombstoneKeysByGroupID.removeValue(forKey: groupID)
                for remaining in group {
                    tombstoneAliasGroupIDByKey.removeValue(forKey: remaining)
                }
            } else {
                tombstoneKeysByGroupID[groupID] = group
            }
        }
        return removed
    }

    @discardableResult
    private func registerTombstoneAliasGroupLocked(_ keys: [String]) -> Bool {
        guard keys.count >= 2, keys.count <= Self.maxAliasesPerGroup else { return false }
        let uniqueKeys = Set(keys)
        guard uniqueKeys.count >= 2, uniqueKeys.count <= Self.maxAliasesPerGroup else { return false }
        if let first = uniqueKeys.first,
           let existingID = tombstoneAliasGroupIDByKey[first],
           tombstoneKeysByGroupID[existingID] == uniqueKeys {
            return false
        }
        for key in uniqueKeys {
            if let oldGroupID = tombstoneAliasGroupIDByKey.removeValue(forKey: key),
               var oldGroup = tombstoneKeysByGroupID[oldGroupID] {
                oldGroup.remove(key)
                if oldGroup.count < 2 {
                    tombstoneKeysByGroupID.removeValue(forKey: oldGroupID)
                    for remaining in oldGroup {
                        tombstoneAliasGroupIDByKey.removeValue(forKey: remaining)
                    }
                } else {
                    tombstoneKeysByGroupID[oldGroupID] = oldGroup
                }
            }
        }
        let groupID = nextAliasGroupID
        nextAliasGroupID &+= 1
        tombstoneKeysByGroupID[groupID] = uniqueKeys
        for key in uniqueKeys {
            tombstoneAliasGroupIDByKey[key] = groupID
        }
        return true
    }

    @discardableResult
    private func registerIncomingTombstoneAliasGroupsLocked(_ groups: [[String]]?) -> Bool {
        guard recordTombstones, let groups, !groups.isEmpty else { return false }
        var mutated = false
        for rawGroup in groups {
            guard rawGroup.count >= 2, rawGroup.count <= Self.maxAliasesPerGroup else { continue }
            var presentKeys: [String] = []
            presentKeys.reserveCapacity(rawGroup.count)
            for key in rawGroup {
                if tombstones[key] != nil, !presentKeys.contains(key) {
                    presentKeys.append(key)
                }
            }
            if presentKeys.count >= 2, registerTombstoneAliasGroupLocked(presentKeys) {
                mutated = true
            }
        }
        return mutated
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
        if inFlightDeliveries.count > maxSeenEvents {
            let overflow = inFlightDeliveries.count - maxSeenEvents
            let oldest = inFlightDeliveries
                .sorted { $0.value < $1.value }
                .prefix(overflow)
            for (pairKey, _) in oldest {
                removeInFlightKeyLocked(pairKey)
            }
        }
    }

    private func hasUnexpiredDeliveredLocked(eventID cleanEvent: String, deviceToken cleanToken: String, at current: Date) -> Bool {
        for pairKey in allDeliveryDigests(eventID: cleanEvent, deviceToken: cleanToken) {
            if let deliveredAt = seenEventTimestamps[pairKey] {
                if !isSeenEventExpired(deliveredAt, at: current) {
                    return true
                }
                removeSeenKeyLocked(pairKey)
            }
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
        let writePairKeys = writeDeliveryDigests(eventID: cleanEvent, deviceToken: cleanToken)
        let primaryPairKey = writePairKeys[0]
        lock.withLock {
            removeInFlightKeyLocked(primaryPairKey)
            _ = pruneSeenEventsLocked(at: current)
            for pairKey in writePairKeys {
                insertSeenKeyLocked(pairKey, eventID: cleanEvent, at: current)
            }
            if writePairKeys.count > 1 {
                registerSeenAliasGroupLocked(writePairKeys)
            }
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
        let legacyPair = Self.parseLegacyDeliveryKey(eventID)
        let readKeys: [String]
        let writeKeys: [String]
        let baseEventID: String?
        if let (legacyEventID, legacyToken) = legacyPair {
            readKeys = allDeliveryDigests(eventID: legacyEventID, deviceToken: legacyToken)
            writeKeys = writeDeliveryDigests(eventID: legacyEventID, deviceToken: legacyToken)
            baseEventID = legacyEventID
        } else {
            readKeys = [eventID]
            writeKeys = [eventID]
            baseEventID = nil
        }
        return lock.withLock {
            _ = pruneSeenEventsLocked(at: current)
            if readKeys.contains(where: { seenEventTimestamps[$0] != nil }) {
                return false
            }
            for key in writeKeys {
                insertSeenKeyLocked(key, eventID: baseEventID, at: current)
            }
            if writeKeys.count > 1 {
                registerSeenAliasGroupLocked(writeKeys)
            }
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

    private func normalizeIncomingTombstoneKeys(_ rawKey: String) -> [String] {
        if let (pubkey, token) = Self.parseLegacyTombstoneKey(rawKey) {
            return writeTombstoneDigests(pubkeyHex: pubkey, token: token)
        }
        guard NIP98Verifier.isStrictLowercaseHex(rawKey, expectedLength: 64) else {
            return []
        }
        return [rawKey]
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

    private var logicalSeenEventCountLocked: Int {
        seenKeysByGroupID.count + (seenEventTimestamps.count - seenAliasGroupIDByKey.count)
    }

    private var logicalTombstoneCountLocked: Int {
        tombstoneKeysByGroupID.count + (tombstones.count - tombstoneAliasGroupIDByKey.count)
    }

    @discardableResult
    private func trimSeenEventsLocked() -> Bool {
        let rawFactor = max(Self.maxAliasExpansionFactor, 1 + dualWriteDeliveryHMACKeys.count)
        let (hardRawCap, overflow) = maxSeenEvents.multipliedReportingOverflow(by: rawFactor)
        let effectiveHardRawCap = overflow ? Int.max : hardRawCap
        guard logicalSeenEventCountLocked > maxSeenEvents || seenEventTimestamps.count > effectiveHardRawCap else {
            return false
        }

        let sortedOldest = seenEventTimestamps.sorted { lhs, rhs in
            if lhs.value != rhs.value {
                return lhs.value < rhs.value
            }
            return lhs.key < rhs.key
        }
        var trimmed = false
        for (key, _) in sortedOldest {
            guard logicalSeenEventCountLocked > maxSeenEvents || seenEventTimestamps.count > effectiveHardRawCap else {
                break
            }
            guard seenEventTimestamps[key] != nil else { continue }
            if let groupID = seenAliasGroupIDByKey[key],
               let siblings = seenKeysByGroupID[groupID] {
                for siblingKey in Array(siblings) {
                    removeSeenKeyLocked(siblingKey)
                }
            } else {
                removeSeenKeyLocked(key)
            }
            trimmed = true
        }
        return trimmed
    }

    @discardableResult
    private func trimTombstonesLocked() -> Bool {
        let rawFactor = max(Self.maxAliasExpansionFactor, 1 + dualWriteTombstoneHMACKeys.count)
        let (hardRawCap, overflow) = maxTombstones.multipliedReportingOverflow(by: rawFactor)
        let effectiveHardRawCap = overflow ? Int.max : hardRawCap
        guard logicalTombstoneCountLocked > maxTombstones || tombstones.count > effectiveHardRawCap else {
            return false
        }

        let sortedOldest = tombstones.sorted { lhs, rhs in
            if lhs.value != rhs.value {
                return lhs.value < rhs.value
            }
            return lhs.key < rhs.key
        }
        var trimmed = false
        for (pairKey, _) in sortedOldest {
            guard logicalTombstoneCountLocked > maxTombstones || tombstones.count > effectiveHardRawCap else {
                break
            }
            guard tombstones[pairKey] != nil else { continue }
            if let groupID = tombstoneAliasGroupIDByKey[pairKey],
               let siblings = tombstoneKeysByGroupID[groupID] {
                for siblingKey in Array(siblings) {
                    _ = removeTombstoneKeyLocked(siblingKey)
                }
            } else {
                _ = removeTombstoneKeyLocked(pairKey)
            }
            trimmed = true
        }
        return trimmed
    }

    private func rebuildDeviceIndexLocked() {
        var rebuilt: [String: (pubkey: String, tokenLower: String)] = [:]
        for (pubkey, devices) in devicesByPubkey {
            let lowerPubkey = pubkey.lowercased()
            for device in devices {
                let entry = (pubkey: lowerPubkey, tokenLower: device.token.lowercased())
                for digest in allTombstoneDigests(pubkeyHex: lowerPubkey, token: device.token) {
                    rebuilt[digest] = entry
                }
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
                for evictedDigest in allTombstoneDigests(pubkeyHex: pubkeyHex, token: evicted.token) {
                    deviceIndexByTombstoneDigest.removeValue(forKey: evictedDigest)
                }
            }
            list.removeFirst(overflow)
        }
        devicesByPubkey[pubkeyHex] = list
        let entry = (pubkey: pubkeyHex, tokenLower: device.token.lowercased())
        for digest in allTombstoneDigests(pubkeyHex: pubkeyHex, token: device.token) {
            deviceIndexByTombstoneDigest[digest] = entry
        }
    }

    private func mergeDeviceLocked(pubkeyHex: String, device: DeviceRegistration, at current: Date) -> Bool {
        guard !isExpired(device.updatedAt, at: current) else { return false }
        guard devicesByPubkey[pubkeyHex] != nil || devicesByPubkey.count < maxPubkeys else {
            return false
        }
        let allPairKeys = allTombstoneDigests(pubkeyHex: pubkeyHex, token: device.token)
        for pairKey in allPairKeys {
            if let deletedAt = tombstones[pairKey],
               !isTombstoneExpired(deletedAt, at: current),
               deletedAt >= device.updatedAt {
                return false
            }
        }
        if let existing = devicesByPubkey[pubkeyHex]?.first(where: {
            $0.token.caseInsensitiveCompare(device.token) == .orderedSame
        }), existing.updatedAt >= device.updatedAt {
            return false
        }
        for pairKey in allPairKeys {
            _ = removeTombstoneKeyLocked(pairKey)
        }
        upsertDeviceLocked(pubkeyHex: pubkeyHex, device: device)
        return true
    }

    private func mergeHashedTombstoneLocked(
        digestKey: String,
        extraWriteDigests: [String] = [],
        deletedAt: Date,
        at current: Date,
        deferTrim: Bool = false
    ) -> Bool {
        guard !isTombstoneExpired(deletedAt, at: current) else { return false }

        var mutated = false
        var newerDeviceExists = false
        var keysToRecord: [String] = [digestKey] + extraWriteDigests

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
                    for digest in allTombstoneDigests(pubkeyHex: location.pubkey, token: location.tokenLower) {
                        deviceIndexByTombstoneDigest.removeValue(forKey: digest)
                    }
                    for writeDigest in writeTombstoneDigests(pubkeyHex: location.pubkey, token: location.tokenLower) where !keysToRecord.contains(writeDigest) {
                        keysToRecord.append(writeDigest)
                    }
                }
                if list.isEmpty {
                    devicesByPubkey.removeValue(forKey: location.pubkey)
                } else {
                    devicesByPubkey[location.pubkey] = list
                }
            }
        }

        if recordTombstones && !newerDeviceExists {
            var insertedNew = false
            for keyToRecord in keysToRecord {
                if let existingTombstone = tombstones[keyToRecord] {
                    if deletedAt > existingTombstone {
                        tombstones[keyToRecord] = deletedAt
                        mutated = true
                    }
                } else {
                    tombstones[keyToRecord] = deletedAt
                    insertedNew = true
                    mutated = true
                }
            }
            if keysToRecord.count > 1 {
                registerTombstoneAliasGroupLocked(keysToRecord)
            }
            if insertedNew && !deferTrim {
                _ = trimTombstonesLocked()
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
                for digest in allTombstoneDigests(pubkeyHex: key, token: device.token) {
                    deviceIndexByTombstoneDigest.removeValue(forKey: digest)
                }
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
            if removeTombstoneKeyLocked(pairKey) {
                removedTombstones += 1
            }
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
                var migratedTombstoneGroups: [[String]] = []
                var scrubbedLegacyOrDisallowed = false
                for (rawKey, deletedAt) in decodedSnapshot.tombstones {
                    guard recordTombstones, !isTombstoneExpired(deletedAt, at: current) else {
                        scrubbedLegacyOrDisallowed = true
                        continue
                    }
                    if let (pubkey, token) = Self.parseLegacyTombstoneKey(rawKey) {
                        let digests = writeTombstoneDigests(pubkeyHex: pubkey, token: token)
                        for digest in digests {
                            if let existing = migratedTombstones[digest] {
                                migratedTombstones[digest] = max(existing, deletedAt)
                            } else {
                                migratedTombstones[digest] = deletedAt
                            }
                        }
                        if digests.count > 1 {
                            migratedTombstoneGroups.append(digests)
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
                tombstoneAliasGroupIDByKey = [:]
                tombstoneKeysByGroupID = [:]
                for group in migratedTombstoneGroups {
                    registerTombstoneAliasGroupLocked(group)
                }
                _ = registerIncomingTombstoneAliasGroupsLocked(decodedSnapshot.tombstoneAliasGroups)

                // Migrate & scrub any legacy plaintext `<eventID>:<deviceToken>` seenEventIDs.
                seenEventTimestamps = [:]
                seenAliasGroupIDByKey = [:]
                seenKeysByGroupID = [:]
                seenKeysByEventID = [:]
                eventIDBySeenKey = [:]
                for (rawKey, seenAt) in decodedSnapshot.seenEventIDs {
                    guard !rawKey.isEmpty, !isSeenEventExpired(seenAt, at: current) else {
                        scrubbedLegacyOrDisallowed = true
                        continue
                    }
                    if let (legacyEventID, legacyToken) = Self.parseLegacyDeliveryKey(rawKey) {
                        let digests = writeDeliveryDigests(eventID: legacyEventID, deviceToken: legacyToken)
                        for digest in digests {
                            if let existing = seenEventTimestamps[digest] {
                                if seenAt > existing {
                                    insertSeenKeyLocked(digest, eventID: legacyEventID, at: seenAt)
                                }
                            } else {
                                insertSeenKeyLocked(digest, eventID: legacyEventID, at: seenAt)
                            }
                        }
                        if digests.count > 1 {
                            registerSeenAliasGroupLocked(digests)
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
                _ = registerIncomingSeenAliasGroupsLocked(decodedSnapshot.seenEventAliasGroups)

                pubkeySetGeneration &+= 1
                _ = trimSeenEventsLocked()
                _ = trimTombstonesLocked()
                let removedOnPrune = pruneLocked(at: current, persistIfChanged: !scrubbedLegacyOrDisallowed)
                if scrubbedLegacyOrDisallowed {
                    isDirty = true
                    scrubSnapshotToPersistImmediately = makeSnapshotLocked()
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
                tombstoneAliasGroupIDByKey = [:]
                tombstoneKeysByGroupID = [:]
                seenEventTimestamps = [:]
                seenAliasGroupIDByKey = [:]
                seenKeysByGroupID = [:]
                seenKeysByEventID = [:]
                eventIDBySeenKey = [:]
                pubkeySetGeneration &+= 1
                _ = pruneLocked(at: current, persistIfChanged: true)
            }
        }

        // Immediately rewrite `/data/registrations.json` on startup when legacy plaintext
        // tombstones or `<eventID>:<deviceToken>` entries were scrubbed so disk stays clean.
        // If disk is temporarily unwritable, keep `isDirty = true` and schedule a retry so an
        // idle gateway does not leave legacy plaintext on disk indefinitely.
        if let scrubSnapshotToPersistImmediately {
            var persisted = false
            ioQueue.sync {
                persisted = self.snapshotWriter(scrubSnapshotToPersistImmediately, url)
            }
            if persisted {
                lock.withLock {
                    isDirty = false
                    completedDiskWrites += 1
                }
            } else {
                fputs(
                    "WARNING: failed to persist scrubbed registration snapshot to \(url.path) during startup; keeping store dirty and scheduling retry.\n",
                    stderr
                )
                lock.withLock {
                    isDirty = true
                    schedulePersistLocked(delay: failedPersistRetryInterval)
                }
            }
        }
    }

    private func persistLocked() {
        guard persistenceURL != nil else { return }
        isDirty = true
        schedulePersistLocked(delay: persistDebounceInterval)
    }

    private func schedulePersistLocked(delay: TimeInterval) {
        guard persistenceURL != nil else { return }
        guard scheduledPersistWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            self?.writeSnapshotToDiskIfDirty(scheduleRetryOnFailure: true)
        }
        scheduledPersistWorkItem = workItem
        ioQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func writeSnapshotToDiskIfDirty(scheduleRetryOnFailure: Bool) {
        guard let url = persistenceURL else { return }
        let snapshotToWrite: RegistrationSnapshot? = lock.withLock {
            scheduledPersistWorkItem = nil
            guard isDirty else { return nil }
            isDirty = false
            return makeSnapshotLocked()
        }
        guard let snapshot = snapshotToWrite else { return }
        if snapshotWriter(snapshot, url) {
            lock.withLock {
                completedDiskWrites += 1
            }
        } else {
            fputs(
                "WARNING: failed to persist registration snapshot to \(url.path); keeping store dirty for retry.\n",
                stderr
            )
            lock.withLock {
                isDirty = true
                if scheduleRetryOnFailure {
                    schedulePersistLocked(delay: failedPersistRetryInterval)
                }
            }
        }
    }

    internal static func writeSnapshot(_ snapshot: RegistrationSnapshot, to url: URL) -> Bool {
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
