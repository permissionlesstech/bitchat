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
            fragmentID: fragmentID
        )
    }

    static func makePlan(
        packet: BitchatPacket,
        pad: Bool,
        maxChunk: Int?,
        directedPeer: PeerID?,
        defaultChunkSize: Int,
        bleMaxMTU: Int,
        fragmentID: Data = randomFragmentID()
    ) -> BLEOutboundFragmentPlan? {
        guard fragmentID.count == fragmentIDLength,
              let fullData = packet.toBinaryData(padding: pad) else {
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
        guard fullCount > 0, chunkSize > 0 else { return nil }
        let totalFragments = (fullCount + chunkSize - 1) / chunkSize
        guard totalFragments <= BLEFragmentHeader.maxTotalFragments else { return nil }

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
        var offset = 0
        var index = 0
        while offset < fullCount {
            let end = min(offset + chunkSize, fullCount)
            fragmentPackets.append(
                makeFragmentPacket(
                    original: packet,
                    fragmentID: fragmentID,
                    index: index,
                    total: totalFragments,
                    fragmentSlice: fullData[offset..<end],
                    fragmentRecipient: fragmentRecipient,
                    fragmentVersion: sizing.fragmentVersion
                )
            )
            offset = end
            index += 1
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
        guard let fullData = packet.toBinaryData(padding: pad), !fullData.isEmpty else {
            return false
        }
        let sizing = sizingPolicy(
            for: packet,
            requestedMaxChunk: maxChunk,
            defaultChunkSize: defaultChunkSize,
            bleMaxMTU: bleMaxMTU
        )
        guard sizing.chunkSize > 0 else { return false }
        let totalFragments = (fullData.count + sizing.chunkSize - 1) / sizing.chunkSize
        return totalFragments <= privateMediaV1MaxFragments
    }

    private static func sizingPolicy(
        for packet: BitchatPacket,
        requestedMaxChunk: Int?,
        defaultChunkSize: Int,
        bleMaxMTU: Int
    ) -> (fragmentVersion: UInt8, chunkSize: Int) {
        // Never raise a negotiated limit to a fixed minimum. On a narrow
        // link even a 64-byte chunk can exceed the write/notify budget.
        guard let route = packet.route, !route.isEmpty else {
            return (1, requestedMaxChunk ?? defaultChunkSize)
        }
        let routedLimit = BLEOutboundPacketPolicy.fragmentChunkSize(
            forLinkLimit: bleMaxMTU, routeCount: route.count
        )
        return (2, min(requestedMaxChunk ?? defaultChunkSize, routedLimit))
    }

    private static func makeFragmentPacket(
        original packet: BitchatPacket,
        fragmentID: Data,
        index: Int,
        total: Int,
        fragmentSlice: Data.SubSequence,
        fragmentRecipient: Data?,
        fragmentVersion: UInt8
    ) -> BitchatPacket {
        var payload = Data(capacity: fragmentIDLength + 5 + fragmentSlice.count)
        payload.append(fragmentID)
        let idx = UInt16(index)
        let tot = UInt16(total)
        payload.append(UInt8(idx >> 8))
        payload.append(UInt8(idx & 0xFF))
        payload.append(UInt8(tot >> 8))
        payload.append(UInt8(tot & 0xFF))
        payload.append(packet.type)
        payload.append(contentsOf: fragmentSlice)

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
        Data((0..<fragmentIDLength).map { _ in UInt8.random(in: 0...255) })
    }
}
