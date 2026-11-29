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
    let rsrResponder: PeerID?

    var idLogString: String {
        String(format: "%016llx", key.id)
    }

    init(
        key: BLEFragmentKey,
        index: Int,
        total: Int,
        originalType: UInt8,
        fragmentData: Data,
        isBroadcastFragment: Bool,
        isRSR: Bool = false,
        rsrResponder: PeerID? = nil
    ) {
        self.key = key
        self.index = index
        self.total = total
        self.originalType = originalType
        self.fragmentData = fragmentData
        self.isBroadcastFragment = isBroadcastFragment
        self.isRSR = isRSR
        self.rsrResponder = isRSR ? rsrResponder : nil
    }

    init?(packet: BitchatPacket, rsrResponder: PeerID? = nil) {
        // Minimum header: 8 bytes ID + 2 index + 2 total + 1 type.
        guard packet.payload.count >= 13 else { return nil }

        var senderU64: UInt64 = 0
        for byte in packet.senderID.prefix(8) {
            senderU64 = (senderU64 << 8) | UInt64(byte)
        }

        var fragmentU64: UInt64 = 0
        for byte in packet.payload.prefix(8) {
            fragmentU64 = (fragmentU64 << 8) | UInt64(byte)
        }

        let index = Int((UInt16(packet.payload[8]) << 8) | UInt16(packet.payload[9]))
        let total = Int((UInt16(packet.payload[10]) << 8) | UInt16(packet.payload[11]))

        guard total > 0 && total <= BLEFragmentAssemblyBuffer.maxReassemblyFragments
                && index >= 0 && index < total else {
            return nil
        }

        let isBroadcastFragment: Bool = {
            guard let recipient = packet.recipientID else { return true }
            return recipient.count == 8 && recipient.allSatisfy { $0 == 0xFF }
        }()

        self.key = BLEFragmentKey(sender: senderU64, id: fragmentU64)
        self.index = index
        self.total = total
        self.originalType = packet.payload[12]
        self.fragmentData = Data(packet.payload.suffix(from: 13))
        self.isBroadcastFragment = isBroadcastFragment
        self.isRSR = packet.isRSR
        self.rsrResponder = packet.isRSR ? rsrResponder : nil
    }
}

struct BLEFragmentAssemblyBuffer {
    /// Header sanity bound, independent of the per-type byte budget below.
    /// This is not an advertised capacity: 10,000 large fragments would exceed
    /// that byte budget long before reaching the count limit.
    static let maxReassemblyFragments = 10_000

    enum AppendResult: Equatable {
        case stored(header: BLEFragmentHeader, started: Bool)
        case complete(header: BLEFragmentHeader, reassembledData: Data, started: Bool)
        case oversized(header: BLEFragmentHeader, projectedSize: Int, limit: Int, started: Bool)
        case mismatched(header: BLEFragmentHeader, expectedTotal: Int, expectedOriginalType: UInt8)
    }

    private struct Metadata {
        let total: Int
        let originalType: UInt8
        let timestamp: Date
        let isBroadcast: Bool
        var lastFragmentAt: Date
        var lastResyncRequestAt: Date?
        var totalBytes: Int = 0
        var hasRSRFragment: Bool = false
        var rsrResponder: PeerID? = nil
    }

    private var fragmentsByKey: [BLEFragmentKey: [Int: Data]] = [:]
    private var metadataByKey: [BLEFragmentKey: Metadata] = [:]

    var isEmpty: Bool {
        metadataByKey.isEmpty
    }

    mutating func removeAll() {
        fragmentsByKey.removeAll()
        metadataByKey.removeAll()
    }

    @discardableResult
    mutating func removeExpired(before cutoff: Date) -> Int {
        guard !metadataByKey.isEmpty else { return 0 }
        let expiredKeys = metadataByKey
            .filter { $0.value.timestamp < cutoff }
            .map(\.key)

        for key in expiredKeys {
            fragmentsByKey.removeValue(forKey: key)
            metadataByKey.removeValue(forKey: key)
        }

        return expiredKeys.count
    }

    mutating func append(
        _ header: BLEFragmentHeader,
        maxInFlightAssemblies: Int,
        now: Date = Date()
    ) -> AppendResult {
        if let existingMetadata = metadataByKey[header.key] {
            guard header.total == existingMetadata.total,
                  header.originalType == existingMetadata.originalType,
                  header.isBroadcastFragment == existingMetadata.isBroadcast,
                  header.index >= 0,
                  header.index < existingMetadata.total else {
                // Reject conflicting header metadata without evicting the
                // in-flight assembly so a spoofed fragment cannot force early
                // completion or downgrade the assembly size limit.
                return .mismatched(
                    header: header,
                    expectedTotal: existingMetadata.total,
                    expectedOriginalType: existingMetadata.originalType
                )
            }
        }

        let started = startAssemblyIfNeeded(for: header, maxInFlightAssemblies: maxInFlightAssemblies, now: now)
        guard let metadata = metadataByKey[header.key] else {
            return .stored(header: header, started: started)
        }

        let currentSize = metadata.totalBytes
        let limit = Self.assemblyLimit(for: metadata.originalType)
        // A re-delivered index replaces what it held rather than adding to
        // it: fragments bypass dedup and sync re-serves held indexes, so a
        // duplicate near the cap must not tip a valid assembly over it.
        let replacedSize = fragmentsByKey[header.key]?[header.index]?.count ?? 0
        let projectedSize = currentSize - replacedSize + header.fragmentData.count

        guard projectedSize <= limit else {
            fragmentsByKey.removeValue(forKey: header.key)
            metadataByKey.removeValue(forKey: header.key)
            return .oversized(header: header, projectedSize: projectedSize, limit: limit, started: started)
        }

        // Only actual progress resets the stall clock: fragment packets
        // bypass the packet deduplicator, so relayed duplicates of an
        // already-held index must not keep suppressing the targeted
        // REQUEST_SYNC for a stalled stream.
        let isNewIndex = fragmentsByKey[header.key]?[header.index] == nil
        fragmentsByKey[header.key]?[header.index] = header.fragmentData
        metadataByKey[header.key]?.totalBytes = projectedSize
        if isNewIndex {
            metadataByKey[header.key]?.lastFragmentAt = now
        }
        if header.isRSR {
            metadataByKey[header.key]?.hasRSRFragment = true
            if let responder = header.rsrResponder {
                metadataByKey[header.key]?.rsrResponder = responder
            }
        }

        guard let fragments = fragmentsByKey[header.key],
              let updatedMetadata = metadataByKey[header.key],
              fragments.count == updatedMetadata.total else {
            return .stored(header: header, started: started)
        }

        var reassembled = Data()
        reassembled.reserveCapacity(projectedSize)
        for index in 0..<updatedMetadata.total {
            guard let fragment = fragments[index] else {
                return .stored(header: header, started: started)
            }
            reassembled.append(fragment)
        }

        fragmentsByKey.removeValue(forKey: header.key)
        metadataByKey.removeValue(forKey: header.key)

        let completedHeader = BLEFragmentHeader(
            key: header.key,
            index: header.index,
            total: header.total,
            originalType: header.originalType,
            fragmentData: header.fragmentData,
            isBroadcastFragment: header.isBroadcastFragment,
            isRSR: updatedMetadata.hasRSRFragment || header.isRSR,
            rsrResponder: header.rsrResponder ?? updatedMetadata.rsrResponder
        )

        return .complete(header: completedHeader, reassembledData: reassembled, started: started)
    }

    private mutating func startAssemblyIfNeeded(
        for header: BLEFragmentHeader,
        maxInFlightAssemblies: Int,
        now: Date
    ) -> Bool {
        guard fragmentsByKey[header.key] == nil else { return false }

        if fragmentsByKey.count >= maxInFlightAssemblies,
           let oldest = metadataByKey.min(by: { $0.value.timestamp < $1.value.timestamp })?.key {
            fragmentsByKey.removeValue(forKey: oldest)
            metadataByKey.removeValue(forKey: oldest)
        }

        fragmentsByKey[header.key] = [:]
        metadataByKey[header.key] = Metadata(
            total: header.total,
            originalType: header.originalType,
            timestamp: now,
            isBroadcast: header.isBroadcastFragment,
            lastFragmentAt: now,
            hasRSRFragment: header.isRSR,
            rsrResponder: header.rsrResponder
        )
        return true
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
        for (key, metadata) in metadataByKey {
            guard metadata.isBroadcast,
                  let fragments = fragmentsByKey[key],
                  fragments.count < metadata.total,
                  now.timeIntervalSince(metadata.lastFragmentAt) >= stalledAfter else { continue }
            if let lastRequest = metadata.lastResyncRequestAt,
               now.timeIntervalSince(lastRequest) < retryAfter { continue }
            candidates.append((key: key, lastFragmentAt: metadata.lastFragmentAt))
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
            metadataByKey[candidate.key]?.lastResyncRequestAt = now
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
