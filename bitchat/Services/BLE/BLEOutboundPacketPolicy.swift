import BitFoundation
import Foundation

enum BLEOutboundPacketPolicy {
    static func messageID(for packet: BitchatPacket) -> String {
        BLEIngressLinkRegistry.messageID(for: packet)
    }

    static func padsBLEFrame(for packetType: UInt8) -> Bool {
        switch MessageType(rawValue: packetType) {
        case .noiseEncrypted, .noiseHandshake:
            return true
        // voiceFrame is deliberately unpadded: padding to the 512 block would
        // push every ~490-byte signed voice packet over the MTU into the
        // fragment path.
        //
        // announceV2 is unpadded too, but for a different reason and it is worth
        // revisiting: it is ~75 bytes, so the smallest bucket would triple the
        // airtime of the most frequently sent packet in the protocol. Its length
        // is already near-constant by construction (the tag block is fixed
        // width); the residual variation is the capability width and whether a
        // bridge geohash is present. Making those fixed-width would be cheaper
        // than padding. See docs/PEER-ID-ROTATION.md.
        case .none, .announce, .announceV2, .message, .leave, .requestSync, .fragment, .fileTransfer, .courierEnvelope, .boardPost, .ping, .pong, .nostrCarrier, .prekeyBundle, .groupMessage, .voiceFrame:
            return false
        }
    }

    static func priority(for packet: BitchatPacket, data _: Data) -> BLEOutboundWritePriority {
        guard let messageType = MessageType(rawValue: packet.type) else { return .low }
        switch messageType {
        case .fragment:
            return .fragment(totalFragments: fragmentTotalCount(from: packet.payload))
        case .fileTransfer:
            return .fileTransfer
        case .announceV2:
            // Stated rather than inherited from `default`. Presence is small,
            // time-bounded to its epoch, and useless once stale, so it belongs
            // with the other control traffic at high priority — but that should
            // be a decision on the record, not a fall-through, since this type
            // is not emitted yet and nobody would notice the choice being made.
            return .high
        default:
            return .high
        }
    }

    /// Budget for a directed frame even when broadcasting. A v2 source
    /// route adds a hop count and the full list of intermediate peer IDs.
    /// Compression can save just one byte before the original-length field
    /// is added (2 bytes in v1, 4 in v2). Reserve that possible expansion.
    static func fragmentFrameOverhead(routeCount: Int) -> Int {
        let routed = routeCount > 0
        let headerSize = routed ? BinaryProtocol.v1HeaderSize + 2 : BinaryProtocol.v1HeaderSize
        let routeSize = routed ? 1 + routeCount * BinaryProtocol.senderIDSize : 0
        return headerSize + BinaryProtocol.senderIDSize + BinaryProtocol.recipientIDSize
            + routeSize + 13 + (routed ? 3 : 1)
    }

    static func fragmentChunkSize(forLinkLimit limit: Int, routeCount: Int = 0) -> Int {
        let overhead = fragmentFrameOverhead(routeCount: routeCount)
        return limit > overhead ? limit - overhead : 0
    }

    private static func fragmentTotalCount(from payload: Data) -> Int {
        guard payload.count >= 12 else { return Int(UInt16.max) }
        let totalHigh = Int(payload[10])
        let totalLow = Int(payload[11])
        let total = (totalHigh << 8) | totalLow
        return max(total, 1)
    }
}
