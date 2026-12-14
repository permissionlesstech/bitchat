import BitFoundation
import Foundation

struct BLEOutboundFragmentPlan {
    let fragmentPackets: [BitchatPacket]
    let fragmentVersion: UInt8
    let chunkSize: Int
    let spacingMs: Int

    var totalFragments: Int {
        fragmentPackets.count
    }

    var shouldPauseScanning: Bool {
        totalFragments > 4
    }
}

enum BLEOutboundFragmentPlanner {
    /// Current Android receivers reject fragment sets above 256. Private
    /// media v1 treats that deployed ceiling as a cross-platform contract.
    static let privateMediaV1MaxFragments = 256
    private static let minimumChunkSize = 64
    private static let fragmentIDLength = 8

    static func makePlan(
        for request: BLEOutboundFragmentTransferRequest,
        defaultChunkSize: Int,
        bleMaxMTU: Int,
        fragmentID: Data = randomFragmentID()
    ) -> BLEOutboundFragmentPlan? {
        makePlan(
            packet: request.packet,
            pad: request.pad,
            maxChunk: request.maxChunk,
            directedPeer: request.directedPeer,
            defaultChunkSize: defaultChunkSize,
            bleMaxMTU: bleMaxMTU,
            fragmentID: fragmentID,
            preEncodedData: request.preEncodedData
        )
    }

    static func makePlan(
        packet: BitchatPacket,
        pad: Bool,
        maxChunk: Int?,
        directedPeer: PeerID?,
        defaultChunkSize: Int,
        bleMaxMTU: Int,
        fragmentID: Data = randomFragmentID(),
        preEncodedData: Data? = nil
    ) -> BLEOutboundFragmentPlan? {
        guard fragmentID.count == fragmentIDLength,
              let fullData = preEncodedData ?? packet.toBinaryData(padding: pad) else {
            return nil
        }

        let sizing = sizingPolicy(
            for: packet,
            requestedMaxChunk: maxChunk,
            defaultChunkSize: defaultChunkSize,
            bleMaxMTU: bleMaxMTU
        )

        let fullCount = fullData.count
        let chunkSize = sizing.chunkSize
        guard fullCount > 0 else { return nil }
        let totalFragments = (fullCount + chunkSize - 1) / chunkSize
        guard totalFragments <= Int(UInt16.max) else { return nil }

        // Source-routed packets must preserve their final recipientID on every
        // fragment (SOURCE_ROUTING.md §5) even when `directedPeer` names an
        // intermediate next-hop relay; overwriting it with the relay's ID would
        // cause the relay to reassemble and drop the packet with TTL 0.
        let hasRoute = !(packet.route?.isEmpty ?? true)
        let fragmentRecipient: Data? = {
            if hasRoute, let originalRecipient = packet.recipientID {
                return originalRecipient
            }
            if let directedPeer {
                return Data(hexString: directedPeer.id)
            }
            return packet.recipientID
        }()

        var fragmentPackets: [BitchatPacket] = []
        fragmentPackets.reserveCapacity(totalFragments)
        fullData.withUnsafeBytes { raw in
            let fullBase = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            var offset = 0
            var index = 0
            while offset < fullCount {
                let end = min(offset + chunkSize, fullCount)
                let sliceCount = end - offset
                fragmentPackets.append(
                    makeFragmentPacket(
                        original: packet,
                        fragmentID: fragmentID,
                        index: index,
                        total: totalFragments,
                        fragmentBytes: fullBase?.advanced(by: offset),
                        sliceCount: sliceCount,
                        fragmentRecipient: fragmentRecipient,
                        fragmentVersion: sizing.fragmentVersion
                    )
                )
                offset = end
                index += 1
            }
        }

        return BLEOutboundFragmentPlan(
            fragmentPackets: fragmentPackets,
            fragmentVersion: sizing.fragmentVersion,
            chunkSize: chunkSize,
            spacingMs: spacingMs(directedPeer: directedPeer, recipientID: packet.recipientID)
        )
    }

    static func isPrivateMediaV1Compatible(_ plan: BLEOutboundFragmentPlan) -> Bool {
        plan.totalFragments <= privateMediaV1MaxFragments
    }

    /// Preflights whether `packet` fits inside the v1 cross-platform fragment
    /// ceiling without allocating the full array of fragment packets.
    static func isPrivateMediaV1Compatible(
        packet: BitchatPacket,
        pad: Bool,
        maxChunk: Int?,
        defaultChunkSize: Int,
        bleMaxMTU: Int
    ) -> Bool {
        encodeIfPrivateMediaV1Compatible(
            packet: packet,
            pad: pad,
            maxChunk: maxChunk,
            defaultChunkSize: defaultChunkSize,
            bleMaxMTU: bleMaxMTU
        ) != nil
    }

    /// Encodes `packet` once and returns its wire bytes when it fits within
    /// `privateMediaV1MaxFragments`, allowing callers to reuse the encoded
    /// buffer directly when planning fragments instead of compressing twice.
    static func encodeIfPrivateMediaV1Compatible(
        packet: BitchatPacket,
        pad: Bool,
        maxChunk: Int?,
        defaultChunkSize: Int,
        bleMaxMTU: Int
    ) -> Data? {
        guard let fullData = packet.toBinaryData(padding: pad), !fullData.isEmpty else {
            return nil
        }
        let sizing = sizingPolicy(
            for: packet,
            requestedMaxChunk: maxChunk,
            defaultChunkSize: defaultChunkSize,
            bleMaxMTU: bleMaxMTU
        )
        let totalFragments = (fullData.count + sizing.chunkSize - 1) / sizing.chunkSize
        return totalFragments <= privateMediaV1MaxFragments ? fullData : nil
    }

    private static func sizingPolicy(
        for packet: BitchatPacket,
        requestedMaxChunk: Int?,
        defaultChunkSize: Int,
        bleMaxMTU: Int
    ) -> (fragmentVersion: UInt8, chunkSize: Int) {
        var fragmentVersion: UInt8 = 1
        var calculatedChunk = defaultChunkSize

        if let route = packet.route, !route.isEmpty {
            fragmentVersion = 2
            let routeSize = 1 + (route.count * 8)
            let overhead = 16 + 8 + 8 + routeSize + 13 + 16
            calculatedChunk = max(minimumChunkSize, bleMaxMTU - overhead)
        }

        return (
            fragmentVersion: fragmentVersion,
            chunkSize: max(minimumChunkSize, requestedMaxChunk ?? calculatedChunk)
        )
    }

    private static func makeFragmentPacket(
        original packet: BitchatPacket,
        fragmentID: Data,
        index: Int,
        total: Int,
        fragmentBytes: UnsafePointer<UInt8>?,
        sliceCount: Int,
        fragmentRecipient: Data?,
        fragmentVersion: UInt8
    ) -> BitchatPacket {
        var payload = Data()
        payload.reserveCapacity(fragmentIDLength + 5 + sliceCount)
        payload.append(fragmentID)
        let idx = UInt16(index)
        let tot = UInt16(total)
        var meta = (
            UInt8(idx >> 8),
            UInt8(idx & 0xFF),
            UInt8(tot >> 8),
            UInt8(tot & 0xFF),
            packet.type
        )
        withUnsafeBytes(of: &meta) { payload.append($0.bindMemory(to: UInt8.self)) }
        if let fragmentBytes, sliceCount > 0 {
            payload.append(fragmentBytes, count: sliceCount)
        }

        return BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: packet.senderID,
            recipientID: fragmentRecipient,
            timestamp: packet.timestamp,
            payload: payload,
            signature: nil,
            ttl: packet.ttl,
            version: fragmentVersion,
            route: packet.route,
            isRSR: packet.isRSR
        )
    }

    private static func spacingMs(directedPeer: PeerID?, recipientID: Data?) -> Int {
        if directedPeer != nil || recipientID != nil {
            return TransportConfig.bleFragmentSpacingDirectedMs
        }

        return TransportConfig.bleFragmentSpacingMs
    }

    private static func randomFragmentID() -> Data {
        var id = UInt64.random(in: UInt64.min...UInt64.max)
        return withUnsafeBytes(of: &id) { Data($0) }
    }
}
