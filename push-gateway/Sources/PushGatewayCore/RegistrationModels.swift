//
// RegistrationModels.swift
// PushGatewayCore
//
// Wire/storage models and cluster-sync pagination types for RegistrationStore.
//
// This is free and unencumbered software released into the public domain.
//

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

