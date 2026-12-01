import Foundation
import Testing
import BitFoundation

struct PacketCodecMatrixTests {
    @Test func v1_announce_n0_ttl1_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1003,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1003)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_announce_n0_ttl1_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1004,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1004)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_announce_n0_ttl7_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1009,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1009)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_announce_n0_ttl7_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1010,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1010)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_announce_n8_ttl1_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1011,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1011)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_announce_n8_ttl1_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1012,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1012)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_announce_n8_ttl7_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1017,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1017)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_announce_n8_ttl7_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1018,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1018)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_announce_n100_ttl1_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1103,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1103)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_announce_n100_ttl1_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1104,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1104)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_announce_n100_ttl7_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1109,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1109)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_announce_n100_ttl7_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1110,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1110)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_message_n0_ttl1_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1004,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1004)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_message_n0_ttl1_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1005,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1005)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_message_n0_ttl7_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1010,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1010)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_message_n0_ttl7_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1011,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1011)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_message_n8_ttl1_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1012,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1012)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_message_n8_ttl1_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1013,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1013)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_message_n8_ttl7_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1018,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1018)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_message_n8_ttl7_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1019,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1019)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_message_n100_ttl1_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1104,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1104)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_message_n100_ttl1_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1105,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1105)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_message_n100_ttl7_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1110,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1110)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_message_n100_ttl7_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1111,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1111)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_noiseEncrypted_n0_ttl1_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1019,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1019)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_noiseEncrypted_n0_ttl1_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1020,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1020)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_noiseEncrypted_n0_ttl7_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1025,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1025)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_noiseEncrypted_n0_ttl7_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1026,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1026)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_noiseEncrypted_n8_ttl1_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1027,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1027)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_noiseEncrypted_n8_ttl1_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1028,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1028)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_noiseEncrypted_n8_ttl7_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1033,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1033)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_noiseEncrypted_n8_ttl7_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1034,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1034)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_noiseEncrypted_n100_ttl1_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1119,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1119)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_noiseEncrypted_n100_ttl1_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1120,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1120)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_noiseEncrypted_n100_ttl7_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1125,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1125)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_noiseEncrypted_n100_ttl7_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1126,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1126)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_fileTransfer_n0_ttl1_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1036,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1036)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_fileTransfer_n0_ttl1_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1037,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1037)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_fileTransfer_n0_ttl7_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1042,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1042)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_fileTransfer_n0_ttl7_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1043,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1043)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_fileTransfer_n8_ttl1_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1044,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1044)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_fileTransfer_n8_ttl1_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1045,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1045)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_fileTransfer_n8_ttl7_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1050,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1050)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_fileTransfer_n8_ttl7_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1051,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1051)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_fileTransfer_n100_ttl1_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1136,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1136)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_fileTransfer_n100_ttl1_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1137,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1137)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_fileTransfer_n100_ttl7_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1142,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1142)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_fileTransfer_n100_ttl7_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1143,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1143)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_groupMessage_n0_ttl1_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1039,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1039)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_groupMessage_n0_ttl1_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1040,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1040)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_groupMessage_n0_ttl7_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1045,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1045)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_groupMessage_n0_ttl7_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1046,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1046)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_groupMessage_n8_ttl1_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1047,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1047)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_groupMessage_n8_ttl1_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1048,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1048)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_groupMessage_n8_ttl7_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1053,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1053)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_groupMessage_n8_ttl7_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1054,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1054)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_groupMessage_n100_ttl1_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1139,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1139)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_groupMessage_n100_ttl1_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1140,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1140)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v1_groupMessage_n100_ttl7_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1145,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1145)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v1_groupMessage_n100_ttl7_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1146,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 1)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1146)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_announce_n0_ttl1_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1004,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1004)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_announce_n0_ttl1_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1005,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1005)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_announce_n0_ttl7_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1010,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1010)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_announce_n0_ttl7_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1011,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1011)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_announce_n8_ttl1_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1012,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1012)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_announce_n8_ttl1_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1013,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1013)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_announce_n8_ttl7_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1018,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1018)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_announce_n8_ttl7_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1019,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1019)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_announce_n100_ttl1_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1104,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1104)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_announce_n100_ttl1_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1105,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1105)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_announce_n100_ttl7_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1110,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1110)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_announce_n100_ttl7_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1111,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.announce.rawValue)
        #expect(decoded?.timestamp == 1111)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_message_n0_ttl1_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1005,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1005)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_message_n0_ttl1_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1006,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1006)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_message_n0_ttl7_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1011,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1011)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_message_n0_ttl7_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1012,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1012)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_message_n8_ttl1_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1013,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1013)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_message_n8_ttl1_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1014,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1014)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_message_n8_ttl7_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1019,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1019)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_message_n8_ttl7_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1020,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1020)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_message_n100_ttl1_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1105,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1105)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_message_n100_ttl1_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1106,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1106)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_message_n100_ttl7_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1111,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1111)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_message_n100_ttl7_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1112,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.message.rawValue)
        #expect(decoded?.timestamp == 1112)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_noiseEncrypted_n0_ttl1_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1020,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1020)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_noiseEncrypted_n0_ttl1_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1021,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1021)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_noiseEncrypted_n0_ttl7_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1026,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1026)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_noiseEncrypted_n0_ttl7_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1027,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1027)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_noiseEncrypted_n8_ttl1_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1028,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1028)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_noiseEncrypted_n8_ttl1_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1029,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1029)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_noiseEncrypted_n8_ttl7_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1034,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1034)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_noiseEncrypted_n8_ttl7_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1035,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1035)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_noiseEncrypted_n100_ttl1_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1120,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1120)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_noiseEncrypted_n100_ttl1_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1121,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1121)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_noiseEncrypted_n100_ttl7_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1126,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1126)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_noiseEncrypted_n100_ttl7_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1127,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.noiseEncrypted.rawValue)
        #expect(decoded?.timestamp == 1127)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_fileTransfer_n0_ttl1_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1037,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1037)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_fileTransfer_n0_ttl1_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1038,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1038)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_fileTransfer_n0_ttl7_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1043,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1043)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_fileTransfer_n0_ttl7_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1044,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1044)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_fileTransfer_n8_ttl1_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1045,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1045)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_fileTransfer_n8_ttl1_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1046,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1046)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_fileTransfer_n8_ttl7_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1051,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1051)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_fileTransfer_n8_ttl7_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1052,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1052)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_fileTransfer_n100_ttl1_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1137,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1137)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_fileTransfer_n100_ttl1_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1138,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1138)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_fileTransfer_n100_ttl7_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1143,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1143)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_fileTransfer_n100_ttl7_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1144,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.fileTransfer.rawValue)
        #expect(decoded?.timestamp == 1144)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_groupMessage_n0_ttl1_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1040,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1040)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_groupMessage_n0_ttl1_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1041,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1041)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_groupMessage_n0_ttl7_open() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1046,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1046)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_groupMessage_n0_ttl7_directed() {
        let payload = Data(repeating: 0, count: 0)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1047,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1047)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_groupMessage_n8_ttl1_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1048,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1048)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_groupMessage_n8_ttl1_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1049,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1049)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_groupMessage_n8_ttl7_open() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1054,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1054)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_groupMessage_n8_ttl7_directed() {
        let payload = Data(repeating: 8, count: 8)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1055,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1055)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_groupMessage_n100_ttl1_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1140,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1140)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_groupMessage_n100_ttl1_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1141,
            payload: payload,
            signature: nil,
            ttl: 1,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 1)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1141)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

    @Test func v2_groupMessage_n100_ttl7_open() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: nil,
            timestamp: 1146,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1146)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == nil)
    }

    @Test func v2_groupMessage_n100_ttl7_directed() {
        let payload = Data(repeating: 100, count: 100)
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1147,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let decoded = packet.toBinaryData(padding: false).flatMap(BinaryProtocol.decode)
        #expect(decoded?.payload == payload)
        #expect(decoded?.ttl == 7)
        #expect(decoded?.version == 2)
        #expect(decoded?.type == MessageType.groupMessage.rawValue)
        #expect(decoded?.timestamp == 1147)
        #expect(decoded?.senderID == Data(repeating: 0x11, count: 8))
        #expect(decoded?.recipientID == Data(repeating: 0x22, count: 8))
    }

}
