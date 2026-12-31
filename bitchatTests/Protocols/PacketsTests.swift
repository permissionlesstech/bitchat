import BitFoundation
import Foundation
import Testing

@testable import bitchat

struct PacketsTests {
    @Test
    func announcementPacketRoundTripsNeighborsAndSkipsUnknownTLVs() throws {
        let neighbors = (0..<12).map { index in
            Data(repeating: UInt8(index), count: 8)
        }
        let packet = AnnouncementPacket(
            nickname: "alice",
            noisePublicKey: Data(repeating: 0x11, count: 32),
            signingPublicKey: Data(repeating: 0x22, count: 32),
            directNeighbors: neighbors
        )

        var encoded = try #require(packet.encode())
        encoded.append(makeTLV(type: 0xFF, value: Data([0xAB])))

        let decoded = try #require(AnnouncementPacket.decode(from: encoded))
        #expect(decoded.nickname == "alice")
        #expect(decoded.noisePublicKey == Data(repeating: 0x11, count: 32))
        #expect(decoded.signingPublicKey == Data(repeating: 0x22, count: 32))
        #expect(decoded.directNeighbors?.count == 10)
        #expect(decoded.directNeighbors?.first == neighbors.first)
        #expect(decoded.directNeighbors?.last == neighbors[9])
    }

    @Test
    func announcementPacketEncodeRejectsOversizedFieldsAndInvalidNeighborGroups() {
        let oversizedNickname = String(repeating: "a", count: 256)
        let validKey = Data(repeating: 0x44, count: 32)

        #expect(
            AnnouncementPacket(
                nickname: oversizedNickname,
                noisePublicKey: validKey,
                signingPublicKey: validKey,
                directNeighbors: nil
            ).encode() == nil
        )

        #expect(
            AnnouncementPacket(
                nickname: "alice",
                noisePublicKey: Data(repeating: 0x55, count: 256),
                signingPublicKey: validKey,
                directNeighbors: nil
            ).encode() == nil
        )

        #expect(
            AnnouncementPacket(
                nickname: "alice",
                noisePublicKey: validKey,
                signingPublicKey: Data(repeating: 0x66, count: 256),
                directNeighbors: nil
            ).encode() == nil
        )

        let invalidNeighborPacket = AnnouncementPacket(
            nickname: "alice",
            noisePublicKey: validKey,
            signingPublicKey: validKey,
            directNeighbors: [Data([0x01, 0x02, 0x03])]
        )
        let encodedWithoutNeighbors = AnnouncementPacket(
            nickname: "alice",
            noisePublicKey: validKey,
            signingPublicKey: validKey,
            directNeighbors: nil
        ).encode()
        #expect(invalidNeighborPacket.encode() == encodedWithoutNeighbors)
    }

    @Test
    func announcementPacketDecodeRejectsMissingFieldsAndTruncation() throws {
        let missingSigningKey = makeTLV(type: 0x01, value: Data("alice".utf8))
            + makeTLV(type: 0x02, value: Data(repeating: 0x11, count: 32))
        #expect(AnnouncementPacket.decode(from: missingSigningKey) == nil)

        let validPacket = try #require(
            AnnouncementPacket(
                nickname: "alice",
                noisePublicKey: Data(repeating: 0x11, count: 32),
                signingPublicKey: Data(repeating: 0x22, count: 32),
                directNeighbors: nil
            ).encode()
        )
        #expect(AnnouncementPacket.decode(from: validPacket.dropLast()) == nil)
    }

    @Test
    func announcementPacketDecodeIgnoresInvalidNeighborLengths() throws {
        var encoded = try #require(
            AnnouncementPacket(
                nickname: "alice",
                noisePublicKey: Data(repeating: 0x11, count: 32),
                signingPublicKey: Data(repeating: 0x22, count: 32),
                directNeighbors: nil
            ).encode()
        )
        encoded.append(makeTLV(type: 0x04, value: Data(repeating: 0x99, count: 7)))

        let decoded = try #require(AnnouncementPacket.decode(from: encoded))
        #expect(decoded.directNeighbors == nil)
    }

    @Test
    func announcementPacketRoundTripsCapabilities() throws {
        let capabilities: PeerCapabilities = [.prekeys, .board, .meshDiagnostics]
        let packet = AnnouncementPacket(
            nickname: "alice",
            noisePublicKey: Data(repeating: 0x11, count: 32),
            signingPublicKey: Data(repeating: 0x22, count: 32),
            directNeighbors: nil,
            capabilities: capabilities
        )

        let encoded = try #require(packet.encode())
        let decoded = try #require(AnnouncementPacket.decode(from: encoded))
        #expect(decoded.capabilities == capabilities)
    }

    @Test
    func announcementPacketWithoutCapabilitiesDecodesNilAndUnknownBitsSurvive() throws {
        let legacy = try #require(
            AnnouncementPacket(
                nickname: "alice",
                noisePublicKey: Data(repeating: 0x11, count: 32),
                signingPublicKey: Data(repeating: 0x22, count: 32),
                directNeighbors: nil
            ).encode()
        )
        // The TLV is emitted only when capabilities are set, so legacy peers
        // (and this packet) decode as nil rather than empty.
        #expect(try #require(AnnouncementPacket.decode(from: legacy)).capabilities == nil)

        var withFutureBits = legacy
        withFutureBits.append(makeTLV(type: 0x05, value: Data([0x80, 0x01])))
        let decoded = try #require(AnnouncementPacket.decode(from: withFutureBits))
        #expect(decoded.capabilities?.rawValue == 0x0180)
    }

    @Test
    func authenticatedPeerStateUsesVersionedCanonicalTLVs() throws {
        let signingKey = Data(repeating: 0xA5, count: 32)
        let packet = AuthenticatedPeerStatePacket(
            capabilities: [.privateMedia, .vouch],
            signingPublicKey: signingKey
        )

        var encoded = try #require(packet.encode())
        #expect(encoded.prefix(5) == Data([0x01, 0x01, 0x02, 0x20, 0x01]))
        // Unknown TLVs are forward-compatible and do not alter v1 state.
        encoded.append(makeTLV(type: 0x7F, value: Data([0xCA, 0xFE])))

        #expect(AuthenticatedPeerStatePacket.decode(from: encoded) == packet)
    }

    @Test
    func authenticatedPeerStateRejectsMalformedAmbiguousOrUnknownVersion() {
        let key = Data(repeating: 0x44, count: 32)
        let capabilities = makeTLV(type: 0x01, value: Data([0x00, 0x01]))
        let signing = makeTLV(type: 0x02, value: key)

        #expect(AuthenticatedPeerStatePacket.decode(from: Data([0x02]) + capabilities + signing) == nil)
        #expect(AuthenticatedPeerStatePacket.decode(from: Data([0x01]) + signing) == nil)
        #expect(AuthenticatedPeerStatePacket.decode(from: Data([0x01]) + capabilities + capabilities + signing) == nil)
        #expect(AuthenticatedPeerStatePacket.decode(from: Data([0x01, 0x01, 0x00]) + signing) == nil)
        // 0x0001 is non-minimal little endian; the canonical form is [0x01].
        #expect(AuthenticatedPeerStatePacket.decode(from: Data([0x01]) + makeTLV(type: 0x01, value: Data([0x01, 0x00])) + signing) == nil)
        #expect(AuthenticatedPeerStatePacket.decode(from: Data([0x01]) + capabilities + makeTLV(type: 0x02, value: Data(key.dropLast()))) == nil)
        #expect(AuthenticatedPeerStatePacket.decode(from: Data([0x01]) + capabilities + Data(signing.dropLast())) == nil)
        #expect(AuthenticatedPeerStatePacket.decode(from: Data([0x01]) + makeTLV(type: 0x01, value: Data(repeating: 0x01, count: 9)) + signing) == nil)
    }

    @Test
    func privateMessagePacketRejectsUnknownTypeAndTruncation() {
        let unknownTLV = Data([0x7F, 0x01, 0x41])
        #expect(PrivateMessagePacket.decode(from: unknownTLV) == nil)

        let truncated = Data([0x00, 0x05, 0x61])
        #expect(PrivateMessagePacket.decode(from: truncated) == nil)
    }

    @Test
    func privateMessagePacketRejectsEmptyOrMissingMessageID() {
        #expect(PrivateMessagePacket(messageID: "", content: "hi").encode() == nil)
        #expect(PrivateMessagePacket(messageID: "", content: "hi").encode(allowExtendedContent: true) == nil)

        let emptyID = makeTLV(type: 0x00, value: Data()) + makeTLV(type: 0x01, value: Data("hi".utf8))
        #expect(PrivateMessagePacket.decode(from: emptyID) == nil)

        let missingID = makeTLV(type: 0x01, value: Data("hi".utf8))
        #expect(PrivateMessagePacket.decode(from: missingID) == nil)
    }

    @Test
    func privateMessagePacketRejectsAReceivedMediaMessageID() throws {
        // Each device derives this ID itself from a file it received. It is
        // never read from the wire.
        let receivedMediaID = "media-00112233445566778899aabbccddeeff"
        let encoded = try #require(PrivateMessagePacket(messageID: receivedMediaID, content: "hi").encode())
        #expect(PrivateMessagePacket.decode(from: encoded) == nil)
    }

    /// The ID formats that deployed clients put on the wire, and near misses
    /// of the received-media shape, must keep decoding.
    @Test(arguments: [
        "6F9619FF-8B86-D011-B42D-00C04FC964FF",
        "6f9619ff-8b86-d011-b42d-00c04fc964ff",
        "9a3f0c1d5e7b2a4c6d8e0f1a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e",
        "910bd42c65060ab76bb6406f220c4516",
        "media-nostr-only-1",
        "media-00112233445566778899AABBCCDDEEFF",
        "media-00112233445566778899aabbccddeef",
        "MEDIA-00112233445566778899aabbccddeeff"
    ])
    func privateMessagePacketKeepsDecodingOtherMessageIDs(messageID: String) throws {
        let encoded = try #require(PrivateMessagePacket(messageID: messageID, content: "hi").encode())
        let decoded = try #require(PrivateMessagePacket.decode(from: encoded))
        #expect(decoded.messageID == messageID)
        #expect(decoded.content == "hi")
    }

    // A lone byte after the last TLV is shorter than a TLV header. The
    // announce and private-message decoders stop there; the versioned
    // peer-state decoder rejects the packet.

    @Test
    func announcementPacketIgnoresATrailingByte() throws {
        let encoded = try #require(
            AnnouncementPacket(
                nickname: "alice",
                noisePublicKey: Data(repeating: 0x11, count: 32),
                signingPublicKey: Data(repeating: 0x22, count: 32),
                directNeighbors: nil
            ).encode()
        )
        let decoded = try #require(AnnouncementPacket.decode(from: encoded + Data([0x7F])))
        #expect(decoded.nickname == "alice")
    }

    @Test
    func privateMessagePacketIgnoresATrailingByte() throws {
        let encoded = try #require(PrivateMessagePacket(messageID: "m-1", content: "hi").encode())
        let decoded = try #require(PrivateMessagePacket.decode(from: encoded + Data([0x7F])))
        #expect(decoded.messageID == "m-1")
        #expect(decoded.content == "hi")
    }

    @Test func privateMessageComposeTimeWireContract() throws {
        let legacy = Data([0, 1, 0x61, 1, 1, 0x62]) // ID "a", content "b"
        let date = Date(timeIntervalSince1970: 1.25)
        let field = Data([3, 8, 0, 0, 0, 0, 0, 0, 0x04, 0xe2]) // 1250 ms
        #expect(PrivateMessagePacket(messageID: "a", content: "b").encode() == legacy)
        #expect(PrivateMessagePacket(messageID: "a", content: "b", composeTime: date).encode() == legacy + field)
        let packet = try #require(PrivateMessagePacket.decode(from: legacy + field))
        #expect(packet.composeTime == date)
        #expect(packet.displayTime(envelopeTime: .distantFuture) == date)
        #expect(packet.displayTime(envelopeTime: .distantPast) == .distantPast)
        #expect(PrivateMessagePacket.decode(from: legacy + field + field) == nil)
        #expect(PrivateMessagePacket.decode(from: legacy + Data([3, 1, 0])) == nil)
        #expect(!PeerCapabilities.localSupported.contains(.privateMessageComposeTime)) // no public bit
    }

    @Test
    func privateMessagePacketExtendedTLVValidatesLengthAndDuplicates() throws {
        let longContent = String(repeating: "A", count: 500)
        // Default legacy encode refuses payloads above 255 bytes (BLE / regular text).
        #expect(PrivateMessagePacket(messageID: "m-ext", content: longContent).encode() == nil)
        #expect(BLENoisePayloadFactory.privateMessage(content: longContent, messageID: "m-ext") == nil)

        let encoded = try #require(
            PrivateMessagePacket(messageID: "m-ext", content: longContent)
                .encode(allowExtendedContent: true)
        )
        let decoded = try #require(PrivateMessagePacket.decode(from: encoded))
        #expect(decoded.messageID == "m-ext")
        #expect(decoded.content == longContent)

        // Lone trailing byte after an extended TLV is ignored just like legacy TLV.
        let withTrailing = try #require(PrivateMessagePacket.decode(from: encoded + Data([0x7F])))
        #expect(withTrailing.content == longContent)

        // Truncated 2-byte length header after type 0x02 must fail.
        let idTLV = makeTLV(type: 0x00, value: Data("m-1".utf8))
        #expect(PrivateMessagePacket.decode(from: idTLV + Data([0x02, 0x01])) == nil)

        // Truncated value bytes for type 0x02 must fail.
        #expect(PrivateMessagePacket.decode(from: idTLV + Data([0x02, 0x01, 0x00, 0x41])) == nil)

        // Declared extended length above maxExtendedContentUTF8Bytes must fail.
        let overCapLen = UInt16(PrivateMessagePacket.maxExtendedContentUTF8Bytes + 1)
        var overCapData = idTLV
        overCapData.append(0x02)
        overCapData.appendBigEndian(overCapLen)
        overCapData.append(Data(repeating: 0x41, count: Int(overCapLen)))
        #expect(PrivateMessagePacket.decode(from: overCapData) == nil)

        // Ambiguous packet carrying both legacy 0x01 and extended 0x02 content must fail.
        var duplicateContent = idTLV + makeTLV(type: 0x01, value: Data("short".utf8))
        duplicateContent.append(0x02)
        duplicateContent.appendBigEndian(UInt16(4))
        duplicateContent.append(Data("long".utf8))
        #expect(PrivateMessagePacket.decode(from: duplicateContent) == nil)
    }

    @Test
    func authenticatedPeerStateRejectsATrailingByte() throws {
        let packet = AuthenticatedPeerStatePacket(
            capabilities: [.privateMedia],
            signingPublicKey: Data(repeating: 0xA5, count: 32)
        )
        let encoded = try #require(packet.encode())
        #expect(AuthenticatedPeerStatePacket.decode(from: encoded) == packet)
        #expect(AuthenticatedPeerStatePacket.decode(from: encoded + Data([0x7F])) == nil)
    }

    private func makeTLV(type: UInt8, value: Data) -> Data {
        var data = Data([type, UInt8(value.count)])
        data.append(value)
        return data
    }
}
