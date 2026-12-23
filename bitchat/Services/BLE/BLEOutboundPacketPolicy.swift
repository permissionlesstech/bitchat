import BitFoundation
import Foundation

enum BLEOutboundPacketPolicy {
    /// The largest BLE attribute value. A link can report more room, for
    /// example 514 bytes with an MTU of 517, but Android 13 and later drops a
    /// longer notification and cuts a longer write.
    static let maxFrameBytes = 512

    /// Directed v1 frame: 14-byte header (`BinaryProtocol.v1HeaderSize`), 8-byte
    /// sender, 8-byte recipient, 13-byte fragment header. A 13-byte packet
    /// header leaves every full fragment one byte over the link limit.
    private static let fragmentFrameOverhead = BinaryProtocol.v1HeaderSize + BinaryProtocol.senderIDSize + BinaryProtocol.recipientIDSize + 13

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

    /// The largest frame to send on a link that reports `limit`.
    static func frameLimit(forLinkLimit limit: Int) -> Int {
        min(limit, maxFrameBytes)
    }

    static func fragmentChunkSize(forLinkLimit limit: Int) -> Int {
        max(64, frameLimit(forLinkLimit: limit) - fragmentFrameOverhead)
    }

    private static func fragmentTotalCount(from payload: Data) -> Int {
        guard payload.count >= 12 else { return Int(UInt16.max) }
        let totalHigh = Int(payload[10])
        let totalLow = Int(payload[11])
        let total = (totalHigh << 8) | totalLow
        return max(total, 1)
    }
}
