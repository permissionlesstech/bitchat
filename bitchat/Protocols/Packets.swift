import BitFoundation
import Foundation

// MARK: - Protocol TLV Packets

struct AnnouncementPacket {
    let nickname: String
    let noisePublicKey: Data            // Noise static public key (Curve25519.KeyAgreement)
    let signingPublicKey: Data          // Ed25519 public key for signing
    let directNeighbors: [Data]?        // 8-byte peer IDs
    let capabilities: PeerCapabilities? // advertised feature bits; nil when absent (old clients)
    /// Rendezvous geohash cell this peer bridges, when advertising `.bridge`.
    /// Coarse (cell-level) by design; lets mesh-only peers compose correctly
    /// tagged rendezvous events without their own location fix.
    let bridgeGeohash: String?

    init(
        nickname: String,
        noisePublicKey: Data,
        signingPublicKey: Data,
        directNeighbors: [Data]?,
        capabilities: PeerCapabilities? = nil,
        bridgeGeohash: String? = nil
    ) {
        self.nickname = nickname
        self.noisePublicKey = noisePublicKey
        self.signingPublicKey = signingPublicKey
        self.directNeighbors = directNeighbors
        self.capabilities = capabilities
        self.bridgeGeohash = bridgeGeohash
    }

    private enum TLVType: UInt8 {
        case nickname = 0x01
        case noisePublicKey = 0x02
        case signingPublicKey = 0x03
        case directNeighbors = 0x04
        case capabilities = 0x05
        case bridgeGeohash = 0x06
    }

    func encode() -> Data? {
        guard let nicknameData = nickname.data(using: .utf8), nicknameData.count <= 255,
              noisePublicKey.count <= 255,
              signingPublicKey.count <= 255 else { return nil }

        var writer = TLVWriter(
            lengthWidth: .oneByte,
            capacity: 2 + nicknameData.count + 2 + noisePublicKey.count + 2 + signingPublicKey.count
        )
        writer.append(TLVType.nickname.rawValue, nicknameData)
        writer.append(TLVType.noisePublicKey.rawValue, noisePublicKey)
        writer.append(TLVType.signingPublicKey.rawValue, signingPublicKey)

        // TLV for direct neighbors (optional)
        if let neighbors = directNeighbors, !neighbors.isEmpty {
            let prefixNeighbors = neighbors.prefix(10)
            var totalBytes = 0
            for n in prefixNeighbors { totalBytes += n.count }
            if totalBytes > 0 && totalBytes % 8 == 0 {
                var neighborsData = Data()
                neighborsData.reserveCapacity(totalBytes)
                for n in prefixNeighbors { neighborsData.append(n) }
                writer.append(TLVType.directNeighbors.rawValue, neighborsData)
            }
        }

        // TLV for capabilities (optional)
        if let capabilities {
            let capabilityBytes = capabilities.encoded()
            guard capabilityBytes.count <= 255 else { return nil }
            writer.append(TLVType.capabilities.rawValue, capabilityBytes)
        }

        // TLV for bridge rendezvous cell (optional; old clients skip it)
        if let bridgeGeohash,
           let cellData = bridgeGeohash.data(using: .utf8),
           !cellData.isEmpty, cellData.count <= 12 {
            writer.append(TLVType.bridgeGeohash.rawValue, cellData)
        }

        return writer.data
    }

    static func decode(from data: Data) -> AnnouncementPacket? {
        var reader = TLVReader(data, lengthWidth: .oneByte)
        var nickname: String?
        var noisePublicKey: Data?
        var signingPublicKey: Data?
        var directNeighbors: [Data]?
        var capabilities: PeerCapabilities?
        var bridgeGeohash: String?

        loop: while true {
            switch reader.next(allowTrailingHeaderRemainder: true) {
            case .end:
                break loop
            case .malformed:
                return nil
            case .entry(let typeRaw, let value):
                guard let type = TLVType(rawValue: typeRaw) else { continue }
                switch type {
                case .nickname:
                    nickname = String(data: value, encoding: .utf8)
                case .noisePublicKey:
                    noisePublicKey = Data(value)
                case .signingPublicKey:
                    signingPublicKey = Data(value)
                case .directNeighbors:
                    if !value.isEmpty && value.count % 8 == 0 {
                        var neighbors = [Data]()
                        let count = value.count / 8
                        for i in 0..<count {
                            let start = value.startIndex + i * 8
                            neighbors.append(Data(value[start..<(start + 8)]))
                        }
                        directNeighbors = neighbors
                    }
                case .capabilities:
                    capabilities = PeerCapabilities(encoded: Data(value))
                case .bridgeGeohash:
                    if value.count <= 12 {
                        bridgeGeohash = String(data: value, encoding: .utf8)
                    }
                }
            }
        }

        guard let nickname, let noisePublicKey, let signingPublicKey else { return nil }
        return AnnouncementPacket(
            nickname: nickname,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            directNeighbors: directNeighbors,
            capabilities: capabilities,
            bridgeGeohash: bridgeGeohash
        )
    }
}

/// State that is authoritative only because it is carried inside an
/// established Noise session. The public announce remains useful for
/// discovery, but its self-signature cannot prove possession of the copied
/// Noise public key it contains.
///
/// Wire format (v1):
/// `[version=0x01][type][length][value]...`
/// - TLV `0x01`: canonical minimal little-endian `PeerCapabilities`
/// - TLV `0x02`: 32-byte Ed25519 signing public key
///
/// Unknown TLVs are skipped for forward compatibility. Unknown versions,
/// duplicates, non-canonical capability fields, and malformed lengths are
/// rejected without changing authenticated state.
struct AuthenticatedPeerStatePacket: Equatable {
    static let currentVersion: UInt8 = 1
    static let signingPublicKeyLength = 32

    let capabilities: PeerCapabilities
    let signingPublicKey: Data

    private enum TLVType: UInt8 {
        case capabilities = 0x01
        case signingPublicKey = 0x02
    }

    func encode() -> Data? {
        guard signingPublicKey.count == Self.signingPublicKeyLength else { return nil }
        let capabilityBytes = capabilities.encoded()
        guard !capabilityBytes.isEmpty, capabilityBytes.count <= 8 else { return nil }

        var writer = TLVWriter(lengthWidth: .oneByte, prefix: Data([Self.currentVersion]))
        writer.append(TLVType.capabilities.rawValue, capabilityBytes)
        writer.append(TLVType.signingPublicKey.rawValue, signingPublicKey)
        return writer.data
    }

    static func decode(from data: Data) -> AuthenticatedPeerStatePacket? {
        guard data.first == Self.currentVersion else { return nil }

        var reader = TLVReader(data, lengthWidth: .oneByte, startOffset: 1)
        var capabilities: PeerCapabilities?
        var signingPublicKey: Data?

        loop: while true {
            switch reader.next() {
            case .end:
                break loop
            case .malformed:
                return nil
            case .entry(let typeRaw, let slice):
                guard let type = TLVType(rawValue: typeRaw) else { continue }
                let value = Data(slice)
                switch type {
                case .capabilities:
                    guard capabilities == nil,
                          !value.isEmpty,
                          value.count <= 8 else { return nil }
                    let decoded = PeerCapabilities(encoded: value)
                    guard decoded.encoded() == value else { return nil }
                    capabilities = decoded

                case .signingPublicKey:
                    guard signingPublicKey == nil,
                          value.count == Self.signingPublicKeyLength else { return nil }
                    signingPublicKey = value
                }
            }
        }

        guard let capabilities, let signingPublicKey else { return nil }
        return AuthenticatedPeerStatePacket(
            capabilities: capabilities,
            signingPublicKey: signingPublicKey
        )
    }
}

/// Wire format: `[type][length][value]...` with one-byte lengths.
/// - TLV `0x00`: message ID (UTF-8)
/// - TLV `0x01`: content (UTF-8, at most 255 bytes)
/// - TLV `0x02`: Nostr extended content (two-byte length)
/// - TLV `0x03`: optional compose time, exactly 8 bytes, big-endian
///   milliseconds since the Unix epoch
///
/// Decoders that predate `0x03` reject the whole packet on an unknown TLV, so
/// an encoder must leave `composeTime` nil unless the peer proved
/// `PeerCapabilities.privateMessageComposeTime` for the current session. With
/// `composeTime == nil` the bytes are identical to the original two-field form.
/// Nostr and courier encoders never set it.
struct PrivateMessagePacket {
    /// Legacy 1-byte content TLV limit (`TLVType.content = 0x01`). Enforced on
    /// BLE mesh and standard text DMs for full backward compatibility with older
    /// BitChat iOS and Android decoders that reject unknown TLV tags.
    static let maxContentUTF8Bytes = 255
    /// Compose-time value width. Any other length makes the packet invalid.
    static let composeTimeFieldLength = MemoryLayout<UInt64>.size

    /// Maximum UTF-8 byte length supported by `TLVType.extendedContent` (`0x02`),
    /// used on decode and for Nostr (`bitchat1:`) encrypted remote media markers
    /// (`[bitchat-media:v1:...]`). Sized to fit inside
    /// `CourierEnvelope.maxCiphertextBytes` and
    /// `NotificationServiceProcessor.maxPlaintextBytes`.
    static let maxExtendedContentUTF8Bytes = 16_000

    /// Returns `true` when `content` fits inside the legacy 1-byte `0x01` TLV
    /// supported by every BitChat iOS and Android client (including BLE mesh).
    static func contentFitsOnWire(_ content: String) -> Bool {
        content.utf8.count <= maxContentUTF8Bytes
    }

    /// Wire milliseconds for `date`, or nil when it is before the epoch,
    /// not finite, or does not fit in 64 bits.
    static func wireMilliseconds(for date: Date) -> UInt64? {
        let milliseconds = (date.timeIntervalSince1970 * 1000).rounded(.down)
        guard milliseconds.isFinite,
              milliseconds >= 0,
              milliseconds < Double(UInt64.max) else { return nil }
        return UInt64(milliseconds)
    }

    /// Returns `true` when `content` is a structured Nostr-only payload eligible
    /// for `0x02` extended TLV encoding over Nostr (`bitchat1:`):
    /// - standalone `[bitchat-media:v1:...]` encrypted remote media markers, or
    /// - cryptographically verified Ed25519-co-signed `[FAVORITED]:...:ed25519=...`
    ///   invite acceptance payloads (which exceed 255 bytes by ~90 bytes).
    /// Plain text DMs stay on legacy `0x01` (255 bytes) so older clients never
    /// silently drop long text messages.
    static func allowsExtendedEncodingOverNostr(_ content: String) -> Bool {
        if EncryptedRemoteMedia.parseMarker(from: content) != nil {
            return true
        }
        return content.hasPrefix("[FAVORITED]:")
            && content.contains(":ed25519=")
            && FriendInvite.parseFavoriteAcceptancePayload(
                content,
                expectedSenderPubkeyHex: nil,
                nickname: ""
            ) != nil
    }

    /// Returns `true` when `content` can be encoded for Nostr (`bitchat1:`):
    /// either within the legacy 255-byte `0x01` limit or as a valid encrypted
    /// remote media marker within `maxExtendedContentUTF8Bytes`.
    static func contentFitsOnNostrWire(_ content: String) -> Bool {
        let byteCount = content.utf8.count
        if byteCount <= maxContentUTF8Bytes {
            return true
        }
        return allowsExtendedEncodingOverNostr(content)
            && byteCount <= maxExtendedContentUTF8Bytes
    }

    let messageID: String
    let content: String
    /// When the sender composed the message. Nil on every legacy packet.
    let composeTime: Date?

    init(messageID: String, content: String, composeTime: Date? = nil) {
        self.messageID = messageID
        self.content = content
        self.composeTime = composeTime
    }

    private enum TLVType: UInt8 {
        case messageID = 0x00
        case content = 0x01
        case extendedContent = 0x02
        case composeTime = 0x03
    }

    /// The time a live mesh receiver shows. The retained compose time is used
    /// only when present, and never later than the time of the envelope that
    /// carried it, so a sender cannot place a message in the future.
    func displayTime(envelopeTime: Date) -> Date {
        guard let composeTime else { return envelopeTime }
        return min(composeTime, envelopeTime)
    }

    func encode(allowExtendedContent: Bool = false) -> Data? {
        let contentLimit = allowExtendedContent ? Self.maxExtendedContentUTF8Bytes : Self.maxContentUTF8Bytes
        guard !messageID.isEmpty,
              let messageIDData = messageID.data(using: .utf8),
              messageIDData.count <= Self.maxContentUTF8Bytes,
              let contentData = content.data(using: .utf8),
              contentData.count <= contentLimit else {
            return nil
        }
        let usesExtendedContent = contentData.count > Self.maxContentUTF8Bytes
        // Extended content is Nostr-only; compose time is a negotiated mesh hint.
        let composeMilliseconds = allowExtendedContent ? nil : composeTime.flatMap(Self.wireMilliseconds(for:))
        let contentHeaderBytes = usesExtendedContent ? 3 : 2
        var data = Data()
        data.reserveCapacity(2 + messageIDData.count + contentHeaderBytes + contentData.count
            + (composeMilliseconds == nil ? 0 : 2 + Self.composeTimeFieldLength))
        data.append(TLVType.messageID.rawValue)
        data.append(UInt8(messageIDData.count))
        data.append(messageIDData)
        if usesExtendedContent {
            data.append(TLVType.extendedContent.rawValue)
            data.appendBigEndian(UInt16(contentData.count))
        } else {
            data.append(TLVType.content.rawValue)
            data.append(UInt8(contentData.count))
        }
        data.append(contentData)
        if let composeMilliseconds {
            data.append(TLVType.composeTime.rawValue)
            data.append(UInt8(Self.composeTimeFieldLength))
            data.appendBigEndian(composeMilliseconds)
        }
        return data
    }

    static func decode(from data: Data) -> PrivateMessagePacket? {
        var cursor = data.startIndex
        var messageID: String?
        var content: String?
        var composeTime: Date?

        while cursor < data.endIndex {
            let remaining = data.distance(from: cursor, to: data.endIndex)
            // Preserve legacy behavior: a lone trailing byte after the last TLV
            // is shorter than a TLV header and terminates iteration cleanly.
            guard remaining >= 2 else { break }

            let typeRaw = data[cursor]
            cursor = data.index(after: cursor)
            guard let type = TLVType(rawValue: typeRaw) else { return nil }

            let length: Int
            switch type {
            case .messageID, .content, .composeTime:
                length = Int(data[cursor])
                cursor = data.index(after: cursor)
            case .extendedContent:
                guard data.distance(from: cursor, to: data.endIndex) >= 2 else { return nil }
                let hi = Int(data[cursor])
                let lo = Int(data[data.index(after: cursor)])
                length = (hi << 8) | lo
                cursor = data.index(cursor, offsetBy: 2)
                guard length <= Self.maxExtendedContentUTF8Bytes else { return nil }
            }

            guard data.distance(from: cursor, to: data.endIndex) >= length else { return nil }
            let valueEnd = data.index(cursor, offsetBy: length)
            let value = data[cursor..<valueEnd]
            cursor = valueEnd

            switch type {
            case .messageID:
                // A private-media ID is derived by each device from the file
                // it received. No client sends one as a text message's ID.
                guard messageID == nil,
                      let decoded = String(data: value, encoding: .utf8),
                      !decoded.isEmpty,
                      !PrivateMediaMessageIdentity.isStableID(decoded) else { return nil }
                messageID = decoded
            case .content, .extendedContent:
                guard content == nil,
                      let decoded = String(data: value, encoding: .utf8) else { return nil }
                content = decoded
            case .composeTime:
                guard composeTime == nil,
                      length == Self.composeTimeFieldLength,
                      let milliseconds = value.readBigEndian(UInt64.self) else { return nil }
                composeTime = Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
            }
        }

        guard let messageID, let content else { return nil }
        return PrivateMessagePacket(messageID: messageID, content: content, composeTime: composeTime)
    }
}
