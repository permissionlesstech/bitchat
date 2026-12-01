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
        guard let originalType = Self.originalType(in: packet.payload) else { return nil }

        var senderU64: UInt64 = 0
        for byte in packet.senderID.prefix(8) {
            senderU64 = (senderU64 << 8) | UInt64(byte)
        }

        let start = packet.payload.startIndex
        var fragmentU64: UInt64 = 0
        for byte in packet.payload.prefix(8) {
            fragmentU64 = (fragmentU64 << 8) | UInt64(byte)
        }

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

        self.key = BLEFragmentKey(sender: senderU64, id: fragmentU64)
        self.index = index
        self.total = total
        self.originalType = originalType
        self.fragmentData = fragmentData
        self.isBroadcastFragment = isBroadcastFragment
        self.isRSR = packet.isRSR
        self.rsrResponder = packet.isRSR ? rsrResponder : nil
    }
}

struct BLEFragmentAssemblyBuffer {
    enum AppendResult: Equatable {
        case stored(header: BLEFragmentHeader, started: Bool)
        case complete(header: BLEFragmentHeader, reassembledData: Data, started: Bool)
        case oversized(header: BLEFragmentHeader, projectedSize: Int, limit: Int, started: Bool)
        case mismatched(header: BLEFragmentHeader, expectedTotal: Int, expectedOriginalType: UInt8)
    }

    /// Global memory cap across all concurrent in-flight fragment assemblies
    /// so many simultaneous media assemblies cannot exhaust iOS background jetsam limits.
    static let defaultMaxTotalBufferedBytes = 16 * 1024 * 1024

    private struct Assembly {
        let total: Int
        let originalType: UInt8
        let timestamp: Date
        let isBroadcast: Bool
        var lastFragmentAt: Date
        var lastResyncRequestAt: Date?
        var totalBytes: Int = 0
        var hasRSRFragment: Bool = false
        var rsrResponder: PeerID? = nil
        /// Sparse chunk storage prevents a single forged fragment with `total = 10_000`
        /// from pre-allocating a 160 KiB array on arrival.
        var chunks: [Int: Data]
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
            if entry.value.timestamp >= cutoff {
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
        let existingAssembly = assembliesByKey.removeValue(forKey: header.key)
        if let existing = existingAssembly {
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
            assembly = existing
        } else {
            // Reject a first fragment that can never fit before evicting
            // anyone else. Otherwise one oversized frame deletes the oldest
            // honest assembly and then is discarded itself.
            let limit = min(Self.assemblyLimit(for: header.originalType), maxTotalBufferedBytes)
            if header.fragmentData.count > limit {
                return .oversized(
                    header: header,
                    projectedSize: header.fragmentData.count,
                    limit: limit,
                    started: false
                )
            }
            if assembliesByKey.count >= maxInFlightAssemblies,
               let oldest = assembliesByKey.min(by: { $0.value.timestamp < $1.value.timestamp })?.key,
               let evicted = assembliesByKey.removeValue(forKey: oldest) {
                totalBufferedBytes = max(0, totalBufferedBytes - evicted.totalBytes)
            }
            assembly = Assembly(
                total: header.total,
                originalType: header.originalType,
                timestamp: now,
                isBroadcast: header.isBroadcastFragment,
                lastFragmentAt: now,
                hasRSRFragment: header.isRSR,
                rsrResponder: header.rsrResponder,
                chunks: [:],
                receivedCount: 0
            )
            started = true
        }

        let limit = min(Self.assemblyLimit(for: assembly.originalType), maxTotalBufferedBytes)
        // True first-wins chunk storage: never overwrite an already-received
        // chunk index, preserve `existingAssembly` if a duplicate or
        // subsequent frame exceeds the type's frame limit, and do not attach a
        // bound RSR responder to conflicting attacker bytes.
        let acceptedRSRChunk: Bool
        if let existingChunk = assembly.chunks[header.index] {
            if header.fragmentData.count > limit {
                if let existing = existingAssembly {
                    assembliesByKey[header.key] = existing
                    totalBufferedBytes += existing.totalBytes
                }
                return .oversized(
                    header: header,
                    projectedSize: header.fragmentData.count,
                    limit: limit,
                    started: false
                )
            }
            acceptedRSRChunk = existingChunk == header.fragmentData
        } else {
            let projectedSize = assembly.totalBytes + header.fragmentData.count
            guard projectedSize <= limit else {
                if let existing = existingAssembly {
                    assembliesByKey[header.key] = existing
                    totalBufferedBytes += existing.totalBytes
                }
                return .oversized(header: header, projectedSize: projectedSize, limit: limit, started: started)
            }
            assembly.receivedCount &+= 1
            assembly.lastFragmentAt = now
            assembly.chunks[header.index] = header.fragmentData
            assembly.totalBytes = projectedSize
            acceptedRSRChunk = true
        }
        if header.isRSR && acceptedRSRChunk {
            assembly.hasRSRFragment = true
            if let responder = header.rsrResponder {
                assembly.rsrResponder = responder
            }
        }

        guard assembly.receivedCount == assembly.total else {
            // Enforce global byte cap by evicting oldest assemblies before storing.
            while totalBufferedBytes + assembly.totalBytes > maxTotalBufferedBytes,
                  let oldest = assembliesByKey.min(by: { $0.value.timestamp < $1.value.timestamp })?.key,
                  let evicted = assembliesByKey.removeValue(forKey: oldest) {
                totalBufferedBytes = max(0, totalBufferedBytes - evicted.totalBytes)
            }
            assembliesByKey[header.key] = assembly
            totalBufferedBytes += assembly.totalBytes
            return .stored(header: header, started: started)
        }

        var reassembled = Data()
        reassembled.reserveCapacity(assembly.totalBytes)
        for index in 0..<assembly.total {
            guard let fragment = assembly.chunks[index] else {
                assembliesByKey[header.key] = assembly
                totalBufferedBytes += assembly.totalBytes
                return .stored(header: header, started: started)
            }
            reassembled.append(fragment)
        }

        let completedHeader = BLEFragmentHeader(
            key: header.key,
            index: header.index,
            total: header.total,
            originalType: header.originalType,
            fragmentData: header.fragmentData,
            isBroadcastFragment: header.isBroadcastFragment,
            isRSR: assembly.hasRSRFragment,
            rsrResponder: assembly.rsrResponder
        )

        return .complete(header: completedHeader, reassembledData: reassembled, started: started)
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
                  assembly.originalType != MessageType.requestSync.rawValue,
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
