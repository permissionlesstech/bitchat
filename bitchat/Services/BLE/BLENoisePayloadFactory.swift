import Foundation

enum BLENoisePayloadFactory {
    /// `composeTime` must stay nil unless the caller proved the peer's
    /// `privateMessageComposeTime` capability for the current session. Nil gives
    /// the original legacy bytes. Courier and Nostr callers always leave it nil.
    static func privateMessage(content: String, messageID: String, composeTime: Date? = nil) -> Data? {
        guard let payload = PrivateMessagePacket(
            messageID: messageID,
            content: content,
            composeTime: composeTime
        ).encode() else {
            return nil
        }

        return typedPayload(.privateMessage, payload: payload)
    }

    static func readReceipt(originalMessageID: String) -> Data {
        typedPayload(.readReceipt, payload: Data(originalMessageID.utf8))
    }

    static func delivered(messageID: String) -> Data {
        typedPayload(.delivered, payload: Data(messageID.utf8))
    }

    static func privateFile(_ filePacket: BitchatFilePacket) -> Data? {
        guard let payload = filePacket.encode() else { return nil }
        return typedPayload(.privateFile, payload: payload)
    }

    static func authenticatedPeerState(_ state: AuthenticatedPeerStatePacket) -> Data? {
        guard let payload = state.encode() else { return nil }
        return typedPayload(.authenticatedPeerState, payload: payload)
    }

    static func typedPayload(_ type: NoisePayloadType, payload: Data) -> Data {
        var typed = Data(capacity: 1 + payload.count)
        typed.append(type.rawValue)
        typed.append(payload)
        return typed
    }
}
