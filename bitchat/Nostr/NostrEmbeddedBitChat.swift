import Foundation
import BitFoundation

// MARK: - BitChat-over-Nostr Adapter

struct NostrEmbeddedBitChat {
    /// Build a `bitchat1:` base64url-encoded BitChat packet carrying a private message for Nostr DMs.
    static func encodePMForNostr(content: String, messageID: String, recipientPeerID: PeerID, senderPeerID: PeerID, timestamp: Date = Date()) -> String? {
        if recipientPeerID.isGeoDM {
            return encodePMForNostrNoRecipient(content: content, messageID: messageID, timestamp: timestamp)
        }
        // TLV-encode the private message. Extended `0x02` encoding is restricted
        // to Nostr encrypted remote media markers (`[bitchat-media:v1:...]`) so
        // regular text DMs keep the legacy 255-byte `0x01` limit until older
        // iOS/Android clients understand `0x02`.
        let pm = PrivateMessagePacket(messageID: messageID, content: content)
        let allowExtended = PrivateMessagePacket.allowsExtendedEncodingOverNostr(content)
        guard let tlv = pm.encode(allowExtendedContent: allowExtended),
              let milliseconds = UInt64(exactly: (timestamp.timeIntervalSince1970 * 1000).rounded(.down)) else { return nil }

        // Prefix with NoisePayloadType
        var payload = Data([NoisePayloadType.privateMessage.rawValue])
        payload.append(tlv)

        // Determine 8-byte recipient ID to embed
        let recipientID = normalizeRecipientPeerID(recipientPeerID)

        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(hexString: senderPeerID.id) ?? Data(),
            recipientID: Data(hexString: recipientID.id),
            timestamp: milliseconds,
            payload: payload,
            signature: nil,
            ttl: 7
        )

        guard let data = packet.toBinaryData() else { return nil }
        return "bitchat1:" + Base64URLCoding.encode(data)
    }

    /// Build a `bitchat1:` base64url-encoded BitChat packet carrying a delivery/read ack for Nostr DMs.
    static func encodeAckForNostr(type: NoisePayloadType, messageID: String, recipientPeerID: PeerID, senderPeerID: PeerID) -> String? {
        if recipientPeerID.isGeoDM {
            return encodeAckForNostrNoRecipient(type: type, messageID: messageID)
        }
        guard type == .delivered || type == .readReceipt else { return nil }

        var payload = Data([type.rawValue])
        payload.append(Data(messageID.utf8))

        let recipientID = normalizeRecipientPeerID(recipientPeerID)

        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(hexString: senderPeerID.id) ?? Data(),
            recipientID: Data(hexString: recipientID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 7
        )

        guard let data = packet.toBinaryData() else { return nil }
        return "bitchat1:" + Base64URLCoding.encode(data)
    }

    /// Build a `bitchat1:` ACK (delivered/read) without an embedded recipient peer ID (geohash DMs).
    /// The sender ID is random per envelope; see `unlinkableSenderID()`.
    static func encodeAckForNostrNoRecipient(type: NoisePayloadType, messageID: String) -> String? {
        guard type == .delivered || type == .readReceipt else { return nil }

        var payload = Data([type.rawValue])
        payload.append(Data(messageID.utf8))

        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: unlinkableSenderID(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 7
        )

        guard let data = packet.toBinaryData() else { return nil }
        return "bitchat1:" + Base64URLCoding.encode(data)
    }

    /// Build a `bitchat1:` payload without an embedded recipient peer ID (used for geohash DMs).
    /// The sender ID is random per envelope; see `unlinkableSenderID()`.
    static func encodePMForNostrNoRecipient(content: String, messageID: String, timestamp: Date = Date()) -> String? {
        let pm = PrivateMessagePacket(messageID: messageID, content: content)
        let allowExtended = PrivateMessagePacket.allowsExtendedEncodingOverNostr(content)
        guard let tlv = pm.encode(allowExtendedContent: allowExtended),
              let milliseconds = UInt64(exactly: (timestamp.timeIntervalSince1970 * 1000).rounded(.down)) else { return nil }

        var payload = Data([NoisePayloadType.privateMessage.rawValue])
        payload.append(tlv)

        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: unlinkableSenderID(),
            recipientID: nil,
            timestamp: milliseconds,
            payload: payload,
            signature: nil,
            ttl: 7
        )

        guard let data = packet.toBinaryData() else { return nil }
        return "bitchat1:" + Base64URLCoding.encode(data)
    }

    /// Build a `bitchat1:` base64url-encoded BitChat packet carrying a signed group
    /// invite or key-rotation state payload over Nostr DMs.
    static func encodeGroupStateForNostr(
        type: NoisePayloadType,
        payload rawPayload: Data,
        recipientPeerID: PeerID,
        senderPeerID: PeerID
    ) -> String? {
        guard type == .groupInvite || type == .groupKeyUpdate else { return nil }

        var payload = Data([type.rawValue])
        payload.append(rawPayload)

        let recipientID = normalizeRecipientPeerID(recipientPeerID)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(hexString: senderPeerID.id) ?? Data(),
            recipientID: Data(hexString: recipientID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 7
        )
        guard let data = packet.toBinaryData() else { return nil }
        return "bitchat1:" + Base64URLCoding.encode(data)
    }

    /// Build a `bitchat1:` base64url-encoded BitChat packet carrying an already-sealed
    /// ChaCha20-Poly1305 group message envelope (`MessageType.groupMessage`) over Nostr.
    static func encodeGroupMessageForNostr(
        payload: Data,
        recipientPeerID: PeerID,
        senderPeerID: PeerID
    ) -> String? {
        let recipientID = normalizeRecipientPeerID(recipientPeerID)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(hexString: senderPeerID.id) ?? Data(),
            recipientID: Data(hexString: recipientID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 7
        )
        guard let data = packet.toBinaryData() else { return nil }
        return "bitchat1:" + Base64URLCoding.encode(data)
    }

    /// Sender ID for the recipient-less envelopes above. They go out under a
    /// per-geohash identity (and as the acks for inbound account DMs), where
    /// no receiver reads this field: iOS and Android both key these
    /// conversations on the Nostr sender pubkey. The mesh peer ID must never
    /// go here: it is the stable Noise fingerprint prefix, so anyone who DMs
    /// a geohash identity (and gets the automatic DELIVERED ack back) could
    /// link that persona to the device and to its other geohash personas.
    /// Fresh random bytes per envelope keep even our own envelopes unlinkable.
    private static func unlinkableSenderID() -> Data {
        Data((0..<BinaryProtocol.senderIDSize).map { _ in UInt8.random(in: .min ... .max) })
    }

    private static func normalizeRecipientPeerID(_ recipientPeerID: PeerID) -> PeerID {
        if let maybeData = Data(hexString: recipientPeerID.id) {
            if maybeData.count == 32 {
                // Treat as Noise static public key; derive peerID from fingerprint
                return PeerID(publicKey: maybeData)
            } else if maybeData.count == 8 {
                // Already an 8-byte peer ID
                return recipientPeerID
            }
        }
        // Fallback: return as-is (expecting 16 hex chars) – caller should pass a valid peer ID
        return recipientPeerID
    }
}
