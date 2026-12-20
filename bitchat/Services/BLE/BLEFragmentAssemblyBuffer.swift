import BitFoundation
import Foundation

struct BLEFragmentKey: Hashable, Equatable {
    let sender: UInt64
    let id: UInt64
}

struct BLEFragmentHeader: Equatable {
    let key: BLEFragmentKey
    let index: Int
    let total: Int
    let originalType: UInt8
    let fragmentData: Data
    let isBroadcastFragment: Bool
    let isRSR: Bool
    let rsrResponders: [PeerID]
    let rsrResponderAuthorized: Bool
    let prevalidatedRSRResponders: [PeerID: Date]
    let assemblyStartedAt: Date?

    var rsrResponder: PeerID? {
        rsrResponders.first
    }

    var idLogString: String {
        String(format: "%016llx", key.id)
    }

    static func streamID(in payload: Data) -> UInt64? {
        guard payload.count >= 13 else { return nil }
        var id: UInt64 = 0
        for byte in payload.prefix(8) {
            id = (id << 8) | UInt64(byte)
        }
        return id
    }

    static func fragmentKey(for packet: BitchatPacket) -> BLEFragmentKey? {
        guard let fragmentU64 = streamID(in: packet.payload) else { return nil }
        var senderU64: UInt64 = 0
        for byte in packet.senderID.prefix(8) {
            senderU64 = (senderU64 << 8) | UInt64(byte)
        }
        return BLEFragmentKey(sender: senderU64, id: fragmentU64)
    }

    static func originalType(in payload: Data) -> UInt8? {
        guard payload.count >= 13 else { return nil }
        return payload[payload.startIndex + 12]
    }

    init(
        key: BLEFragmentKey,
        index: Int,
        total: Int,
        originalType: UInt8,
        fragmentData: Data,
        isBroadcastFragment: Bool,
        isRSR: Bool = false,
        rsrResponders: [PeerID] = [],
        rsrResponderAuthorized: Bool = false,
        prevalidatedRSRResponders: [PeerID: Date] = [:],
        assemblyStartedAt: Date? = nil
    ) {
        self.key = key
        self.index = index
        self.total = total
        self.originalType = originalType
        self.fragmentData = fragmentData
        self.isBroadcastFragment = isBroadcastFragment
        self.isRSR = isRSR
        if isRSR {
            self.rsrResponders = rsrResponders
            self.rsrResponderAuthorized = !rsrResponders.isEmpty && rsrResponderAuthorized
            self.prevalidatedRSRResponders = prevalidatedRSRResponders
        } else {
            self.rsrResponders = []
            self.rsrResponderAuthorized = false
            self.prevalidatedRSRResponders = [:]
        }
        self.assemblyStartedAt = assemblyStartedAt
    }

    init?(
        packet: BitchatPacket,
        rsrResponder: PeerID? = nil,
        rsrResponderAuthorized: Bool = false
    ) {
        // Minimum header: 8 bytes ID + 2 index + 2 total + 1 type.
        guard let key = Self.fragmentKey(for: packet),
              let originalType = Self.originalType(in: packet.payload) else { return nil }

        let start = packet.payload.startIndex

        let index = Int((UInt16(packet.payload[start + 8]) << 8) | UInt16(packet.payload[start + 9]))
        let total = Int((UInt16(packet.payload[start + 10]) << 8) | UInt16(packet.payload[start + 11]))

        guard total > 0 && total <= 10_000 && index >= 0 && index < total else {
            return nil
        }

        let isBroadcastFragment: Bool = {
            guard let recipient = packet.recipientID else { return true }
            return recipient.count == 8 && recipient.allSatisfy { $0 == 0xFF }
        }()

        let fragmentData = Data(packet.payload[(start + 13)...])
        // Valid fragments always carry at least 1 byte; rejecting zero-byte fragments
        // prevents sparse-dictionary DoS that would otherwise bypass `maxTotalBufferedBytes`.
        guard !fragmentData.isEmpty else {
            return nil
        }

        self.key = key
        self.index = index
        self.total = total
        self.originalType = originalType
        self.fragmentData = fragmentData
        self.isBroadcastFragment = isBroadcastFragment
        self.isRSR = packet.isRSR
        let boundResponder = packet.isRSR ? rsrResponder : nil
        self.rsrResponders = boundResponder.map { [$0] } ?? []
        self.rsrResponderAuthorized = boundResponder != nil && rsrResponderAuthorized
        self.prevalidatedRSRResponders = [:]
        self.assemblyStartedAt = nil
    }
}

struct BLEFragmentAssemblyBuffer {
    enum AppendResult: Equatable {
        case stored(header: BLEFragmentHeader, started: Bool)
        case complete(header: BLEFragmentHeader, reassembledData: Data, started: Bool)
        case oversized(header: BLEFragmentHeader, projectedSize: Int, limit: Int)
        case mismatched(header: BLEFragmentHeader, expectedTotal: Int, expectedOriginalType: UInt8)
    }

    /// Global memory cap across all concurrent in-flight fragment assemblies
    /// so many simultaneous media assemblies cannot exhaust iOS background jetsam limits.
    static let defaultMaxTotalBufferedBytes = 16 * 1024 * 1024

    private struct Chunk {
        let data: Data
        var isRSR: Bool
        var rsrResponder: PeerID?
        var rsrPrevalidatedAt: Date?
    }

    private struct Assembly {
        let total: Int
        let originalType: UInt8
        let timestamp: Date
        let isBroadcast: Bool
        var lastFragmentAt: Date
        var lastResyncRequestAt: Date?
        var totalBytes: Int = 0
        /// Sparse chunk storage prevents a single forged fragment with `total = 10_000`
        /// from pre-allocating a 160 KiB array on arrival.
        var chunks: [Int: Chunk]
        var receivedCount: Int = 0
    }

    private var assembliesByKey: [BLEFragmentKey: Assembly] = [:]
    private(set) var totalBufferedBytes: Int = 0

    var isEmpty: Bool {
        assembliesByKey.isEmpty
    }

    mutating func removeAll() {
        assembliesByKey.removeAll()
        totalBufferedBytes = 0
    }

    @discardableResult
    mutating func removeExpired(before cutoff: Date) -> Int {
        guard !assembliesByKey.isEmpty else { return 0 }
        let beforeCount = assembliesByKey.count
        var expiredBytes = 0
        assembliesByKey = assembliesByKey.filter { entry in
            // `timestamp` is the first fragment. A transfer still receiving
            // new indexes stays alive via `lastFragmentAt`; a 1 MiB file needs
            // longer than 30s from the first byte just to finish.
            if entry.value.lastFragmentAt >= cutoff {
                return true
            }
            expiredBytes += entry.value.totalBytes
            return false
        }
        totalBufferedBytes = max(0, totalBufferedBytes - expiredBytes)
        return beforeCount - assembliesByKey.count
    }

    mutating func append(
        _ header: BLEFragmentHeader,
        maxInFlightAssemblies: Int,
        maxTotalBufferedBytes: Int = defaultMaxTotalBufferedBytes,
        now: Date = Date()
    ) -> AppendResult {
        var started = false
        var assembly: Assembly
        if let existing = assembliesByKey.removeValue(forKey: header.key) {
            totalBufferedBytes = max(0, totalBufferedBytes - existing.totalBytes)
            guard header.total == existing.total,
                  header.originalType == existing.originalType,
                  header.isBroadcastFragment == existing.isBroadcast,
                  header.index >= 0,
                  header.index < existing.total else {
                assembliesByKey[header.key] = existing
                totalBufferedBytes += existing.totalBytes
                return .mismatched(
                    header: header,
                    expectedTotal: existing.total,
                    expectedOriginalType: existing.originalType
                )
            }
            assembly = consume existing
        } else {
            assembly = Assembly(
                total: header.total,
                originalType: header.originalType,
                timestamp: now,
                isBroadcast: header.isBroadcastFragment,
                lastFragmentAt: now,
                chunks: [:],
                receivedCount: 0
            )
            started = true
        }

        let limit = min(Self.assemblyLimit(for: assembly.originalType), maxTotalBufferedBytes)

        // True first-wins chunk storage: never overwrite already-received
        // bytes, preserve the existing assembly if a duplicate frame exceeds the
        // type's frame limit, and only compare bytes when an RSR redelivery
        // can actually upgrade this chunk's RSR state.
        if var existingChunk = assembly.chunks[header.index] {
            if header.fragmentData.count > limit {
                if !started {
                    assembliesByKey[header.key] = assembly
                    totalBufferedBytes += assembly.totalBytes
                }
                return .oversized(
                    header: header,
                    projectedSize: header.fragmentData.count,
                    limit: limit
                )
            }
            let canReplaceResponder = header.rsrResponder != nil
                && existingChunk.rsrResponder != header.rsrResponder
                && (existingChunk.rsrPrevalidatedAt == nil || header.rsrResponderAuthorized)
            let canPrevalidateExistingResponder = existingChunk.rsrPrevalidatedAt == nil
                && header.rsrResponderAuthorized
                && existingChunk.rsrResponder == header.rsrResponder
            let canUpgradeRSR = header.isRSR && (
                !existingChunk.isRSR
                    || canReplaceResponder
                    || canPrevalidateExistingResponder
            )
            if canUpgradeRSR, existingChunk.data == header.fragmentData {
                existingChunk.isRSR = true
                if let responder = header.rsrResponder {
                    if existingChunk.rsrResponder != responder {
                        existingChunk.rsrResponder = responder
                        existingChunk.rsrPrevalidatedAt = header.rsrResponderAuthorized ? now : nil
                    } else if existingChunk.rsrPrevalidatedAt == nil, header.rsrResponderAuthorized {
                        existingChunk.rsrPrevalidatedAt = now
                    }
                }
                assembly.chunks[header.index] = existingChunk
                if now > assembly.lastFragmentAt {
                    assembly.lastFragmentAt = now
                }
            }
            assembliesByKey[header.key] = assembly
            totalBufferedBytes += assembly.totalBytes
            return .stored(header: header, started: false)
        }

        let projectedSize = assembly.totalBytes + header.fragmentData.count
        guard projectedSize <= limit else {
            if !started {
                assembliesByKey[header.key] = assembly
                totalBufferedBytes += assembly.totalBytes
            }
            return .oversized(header: header, projectedSize: projectedSize, limit: limit)
        }

        assembly.receivedCount &+= 1
        assembly.lastFragmentAt = now
        assembly.chunks[header.index] = Chunk(
            data: header.fragmentData,
            isRSR: header.isRSR,
            rsrResponder: header.rsrResponder,
            rsrPrevalidatedAt: (header.isRSR && header.rsrResponder != nil && header.rsrResponderAuthorized) ? now : nil
        )
        assembly.totalBytes = projectedSize

        guard assembly.receivedCount == assembly.total else {
            storeIncomplete(
                assembly,
                for: header.key,
                started: started,
                maxInFlightAssemblies: maxInFlightAssemblies,
                maxTotalBufferedBytes: maxTotalBufferedBytes
            )
            return .stored(header: header, started: started)
        }

        // Require every chunk in the completed assembly to carry outer `isRSR`
        // before marking the reassembled packet as RSR, and require every chunk
        // to carry a bound responder before attributing the assembly to bound
        // sync responders. Mixing an unbound or non-RSR chunk (at chunk 0 or at
        // a later index, including after a 1-byte bound-RSR chunk 0) therefore
        // cannot borrow a bound responder.
        var reassembled = Data()
        reassembled.reserveCapacity(assembly.totalBytes)
        var allChunksRSR = true
        var allChunksBoundRSR = true
        var boundRSRResponders: [PeerID] = []
        var seenBoundResponders: Set<PeerID> = []
        var earliestPrevalidatedByResponder: [PeerID: Date] = [:]
        var unprevalidatedResponders: Set<PeerID> = []
        for index in 0..<assembly.total {
            guard let chunk = assembly.chunks[index] else {
                storeIncomplete(
                    assembly,
                    for: header.key,
                    started: started,
                    maxInFlightAssemblies: maxInFlightAssemblies,
                    maxTotalBufferedBytes: maxTotalBufferedBytes
                )
                return .stored(header: header, started: started)
            }
            reassembled.append(chunk.data)
            if !chunk.isRSR {
                allChunksRSR = false
                allChunksBoundRSR = false
            } else if let responder = chunk.rsrResponder {
                if allChunksBoundRSR {
                    if seenBoundResponders.insert(responder).inserted {
                        boundRSRResponders.append(responder)
                    }
                    if let prevalidatedAt = chunk.rsrPrevalidatedAt {
                        if let existingEarliest = earliestPrevalidatedByResponder[responder] {
                            if prevalidatedAt < existingEarliest {
                                earliestPrevalidatedByResponder[responder] = prevalidatedAt
                            }
                        } else {
                            earliestPrevalidatedByResponder[responder] = prevalidatedAt
                        }
                    } else {
                        unprevalidatedResponders.insert(responder)
                    }
                }
            } else {
                allChunksBoundRSR = false
            }
        }
        if allChunksBoundRSR {
            for responder in unprevalidatedResponders {
                earliestPrevalidatedByResponder.removeValue(forKey: responder)
            }
        }

        let completedResponders = allChunksBoundRSR ? boundRSRResponders : []
        let completedPrevalidated = allChunksBoundRSR ? earliestPrevalidatedByResponder : [:]
        let completedHeader = BLEFragmentHeader(
            key: header.key,
            index: header.index,
            total: header.total,
            originalType: header.originalType,
            fragmentData: header.fragmentData,
            isBroadcastFragment: header.isBroadcastFragment,
            isRSR: allChunksRSR,
            rsrResponders: completedResponders,
            prevalidatedRSRResponders: completedPrevalidated,
            assemblyStartedAt: assembly.timestamp
        )

        return .complete(header: completedHeader, reassembledData: reassembled, started: started)
    }

    private mutating func storeIncomplete(
        _ assembly: Assembly,
        for key: BLEFragmentKey,
        started: Bool,
        maxInFlightAssemblies: Int,
        maxTotalBufferedBytes: Int
    ) {
        // Enforce assembly-count and global-byte caps only when storing an
        // incomplete assembly, so rejected or single-fragment (`total == 1`)
        // frames never evict an in-flight assembly.
        if started,
           assembliesByKey.count >= maxInFlightAssemblies,
           let oldest = assembliesByKey.min(by: { $0.value.timestamp < $1.value.timestamp })?.key,
           let evicted = assembliesByKey.removeValue(forKey: oldest) {
            totalBufferedBytes = max(0, totalBufferedBytes - evicted.totalBytes)
        }
        while totalBufferedBytes + assembly.totalBytes > maxTotalBufferedBytes,
              let oldest = assembliesByKey.min(by: { $0.value.timestamp < $1.value.timestamp })?.key,
              let evicted = assembliesByKey.removeValue(forKey: oldest) {
            totalBufferedBytes = max(0, totalBufferedBytes - evicted.totalBytes)
        }
        assembliesByKey[key] = assembly
        totalBufferedBytes += assembly.totalBytes
    }

    /// Fragment stream IDs (8-byte, big-endian) of incomplete broadcast
    /// reassemblies that have not seen a new fragment for `stalledAfter`
    /// seconds — candidates for a targeted REQUEST_SYNC. Each returned
    /// stream is marked so it is not re-requested within `retryAfter`.
    /// At most `RequestSyncPacket.maxFragmentIdFilterCount` streams are
    /// returned per pass — the wire filter cannot carry more — selected
    /// oldest-stall first; overflow streams stay unmarked and eligible for
    /// the next pass. Directed reassemblies are excluded: peers only archive
    /// broadcast fragments for gossip sync, so a targeted request cannot
    /// recover them.
    mutating func stalledBroadcastFragmentIDs(
        stalledAfter: TimeInterval,
        retryAfter: TimeInterval,
        now: Date = Date()
    ) -> [Data] {
        var candidates: [(key: BLEFragmentKey, lastFragmentAt: Date)] = []
        for (key, assembly) in assembliesByKey {
            guard assembly.isBroadcast,
                  SyncTypeFlags.isGossipServedPayloadType(assembly.originalType),
                  assembly.receivedCount < assembly.total,
                  now.timeIntervalSince(assembly.lastFragmentAt) >= stalledAfter else { continue }
            if let lastRequest = assembly.lastResyncRequestAt,
               now.timeIntervalSince(lastRequest) < retryAfter { continue }
            candidates.append((key: key, lastFragmentAt: assembly.lastFragmentAt))
        }

        // Mark only the streams that will actually go on the wire, so the
        // overflow is not silently suppressed for `retryAfter`.
        let selected = candidates
            .sorted {
                if $0.lastFragmentAt != $1.lastFragmentAt {
                    return $0.lastFragmentAt < $1.lastFragmentAt
                }
                return ($0.key.sender, $0.key.id) < ($1.key.sender, $1.key.id)
            }
            .prefix(RequestSyncPacket.maxFragmentIdFilterCount)

        return selected.map { candidate in
            assembliesByKey[candidate.key]?.lastResyncRequestAt = now
            return withUnsafeBytes(of: candidate.key.id.bigEndian) { Data($0) }
        }
    }

    /// The largest frame a packet of the claimed type could decode from:
    /// framed-file scale only for media (a large noiseEncrypted packet can be
    /// an E2E-encrypted private file, validated after decrypt), link or
    /// message scale for everything else. The handler drops a reassembled
    /// packet whose type differs from the claim.
    private static func assemblyLimit(for originalType: UInt8) -> Int {
        PacketPayloadLimits.maxFrameBytes(forType: originalType)
    }
}
