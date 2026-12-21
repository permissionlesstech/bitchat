import Testing
import Foundation
import BitFoundation
@testable import bitchat

struct NotificationStreamAssemblerTests {
    private func makePacket(timestamp: UInt64 = 0x0102030405) -> BitchatPacket {
        let sender = Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77])
        return BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: timestamp,
            payload: Data([0xDE, 0xAD, 0xBE, 0xEF]),
            signature: nil,
            ttl: 3
        )
    }

    @Test func assemblesSingleFrameAcrossChunks() throws {
        var assembler = NotificationStreamAssembler()
        let packet = makePacket()
        let frame = try #require(packet.toBinaryData(padding: false), "Failed to encode packet")

        #expect(BinaryProtocol.decode(frame) != nil)
        let payloadLen = (Int(frame[12]) << 8) | Int(frame[13])
        #expect(payloadLen == packet.payload.count)

        let splitIndex = min(20, max(1, frame.count / 2))
        let first = frame.prefix(splitIndex)
        let second = frame.suffix(from: splitIndex)
        #expect(first.count + second.count == frame.count)

        var result = assembler.append(first)
        #expect(result.frames.isEmpty)
        #expect(result.droppedPrefixes.isEmpty)
        #expect(!result.reset)

        result = assembler.append(second)
        #expect(result.frames.count == 1)
        #expect(result.droppedPrefixes.isEmpty)
        #expect(!result.reset)

        let frameData = try #require(result.frames.first, "Missing frame data")
        #expect(frameData.count == frame.count)
        
        let decoded = try #require(BinaryProtocol.decode(frameData), "Failed to decode frame")
        #expect(decoded.type == packet.type)
        #expect(decoded.payload == packet.payload)
        #expect(decoded.senderID == packet.senderID)
        #expect(decoded.timestamp == packet.timestamp)

        var directAssembler = NotificationStreamAssembler()
        let directResult = directAssembler.append(frame)
        #expect(directResult.frames.first?.count == frame.count)
    }

    @Test func assemblesMultipleFramesSequentially() throws {
        var assembler = NotificationStreamAssembler()
        let packet1 = makePacket(timestamp: 0xABC)
        let packet2 = makePacket(timestamp: 0xDEF)

        let frame1 = try #require(packet1.toBinaryData(padding: false), "Failed to encode packet")
        let frame2 = try #require(packet2.toBinaryData(padding: false), "Failed to encode packet")

        var combined = Data()
        combined.append(frame1)
        combined.append(frame2)
        let firstChunk = combined.prefix(20)
        let secondChunk = combined.suffix(from: 20)

        var result = assembler.append(firstChunk)
        #expect(result.frames.isEmpty)

        result = assembler.append(secondChunk)
        #expect(result.frames.count == 2)
        
        let decoded1 = try #require(BinaryProtocol.decode(result.frames[0]), "Failed to decode frame")
        let decoded2 = try #require(BinaryProtocol.decode(result.frames[1]), "Failed to decode frame")
        #expect(decoded1.timestamp == packet1.timestamp)
        #expect(decoded2.timestamp == packet2.timestamp)
    }

    @Test func dropsInvalidPrefixByte() throws {
        var assembler = NotificationStreamAssembler()
        let packet = makePacket(timestamp: 0xF00)
        let frame = try #require(packet.toBinaryData(padding: false), "Failed to encode packet")
        var noisyFrame = Data([0x00])
        noisyFrame.append(frame)

        let result = assembler.append(noisyFrame)
        #expect(result.droppedPrefixes == [0x00])
        #expect(result.frames.count == 1)
        #expect(result.reset == false)

        let decoded = try #require(BinaryProtocol.decode(result.frames[0]), "Failed to decode frame after drop")
        #expect(decoded.timestamp == packet.timestamp)
    }

    @Test func discardsPKCSPaddingBetweenNotificationFrames() throws {
        var assembler = NotificationStreamAssembler()
        let packet1 = makePacket(timestamp: 0x111)
        let packet2 = makePacket(timestamp: 0x222)
        let paddedFrame1 = try #require(packet1.toBinaryData(padding: true), "Failed to encode first padded packet")
        let paddedFrame2 = try #require(packet2.toBinaryData(padding: true), "Failed to encode second padded packet")

        var result = assembler.append(paddedFrame1)
        #expect(result.frames.count == 1)
        #expect(result.droppedPrefixes.isEmpty)
        #expect(result.reset == false)

        result = assembler.append(paddedFrame2)
        #expect(result.frames.count == 1)
        #expect(result.droppedPrefixes.isEmpty)
        #expect(result.reset == false)

        let decoded = try #require(BinaryProtocol.decode(result.frames[0]), "Failed to decode second frame")
        #expect(decoded.timestamp == packet2.timestamp)
    }

    @Test
    func testAssemblesCompressedLargeFrame() throws {
        var assembler = NotificationStreamAssembler()

        // Keep the fixture below FileTransferLimits.maxPayloadBytes with realistic
        // compressibility (bounded byte alphabet, ~2-4x ratio) so it compresses
        // without tripping the media decompression-bomb ratio cap.
        var rng: UInt64 = 0x5EED_CAFE_1234_5678
        let largeContent = Data((0..<600_000).map { i in
            if i % 4 == 0 {
                rng = rng &* 6364136223846793005 &+ 1442695040888963407
                return UInt8((rng >> 33) & 0x3F)
            }
            return 0x41
        })
        let filePacket = BitchatFilePacket(
            fileName: "large.bin",
            fileSize: UInt64(largeContent.count),
            mimeType: "application/octet-stream",
            content: largeContent
        )
        let tlvPayload = try #require(filePacket.encode(), "Failed to encode file packet")

        let senderID = Data(repeating: 0xAA, count: BinaryProtocol.senderIDSize)
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: senderID,
            recipientID: nil,
            timestamp: 0x010203040506,
            payload: tlvPayload,
            signature: nil,
            ttl: 3,
            version: 2
        )

        let frame = try #require(packet.toBinaryData(padding: false), "Failed to encode packet frame")

        #expect(BinaryProtocol.Offsets.flags < frame.count)
        let flags = frame[frame.startIndex + BinaryProtocol.Offsets.flags]
        #expect((flags & BinaryProtocol.Flags.isCompressed) != 0, "Frame should be compressed for large payloads")

        let splitIndex = min(4096, frame.count / 2)
        var result = assembler.append(frame.prefix(splitIndex))
        #expect(result.frames.isEmpty)

        result = assembler.append(frame.suffix(from: splitIndex))
        #expect(result.frames.count == 1)
        #expect(result.droppedPrefixes.isEmpty)
        #expect(result.reset == false)

        let assembled = try #require(result.frames.first, "Missing assembled frame")
        #expect(assembled.count == frame.count)

        let decodedPacket = try #require(BinaryProtocol.decode(assembled), "Failed to decode compressed frame")
        #expect(decodedPacket.payload.count == tlvPayload.count)

        let decodedFile = try #require(BitchatFilePacket.decode(decodedPacket.payload), "Failed to decode TLV payload")
        #expect(decodedFile.fileName == filePacket.fileName)
        #expect(decodedFile.mimeType == filePacket.mimeType)
        #expect(decodedFile.content.count == largeContent.count)
        #expect(decodedFile.content.prefix(32) == largeContent.prefix(32))
    }

    // MARK: - Undecodable frames (#2659)
    // The assembler cuts these like any other frame, and `decode` rejects them.

    /// A v1 public message whose header is whole but whose compressed payload
    /// (1 byte) is shorter than its 2-byte original-size field, so it can
    /// never decode. Its header still gives its length: 23 bytes.
    private func undecodableV1Frame() -> Data {
        var bad = Data([0x01, MessageType.message.rawValue, 0x03])
        bad.append(Data(repeating: 0, count: 7)); bad.append(0x01)
        bad.append(BinaryProtocol.Flags.isCompressed)
        bad.append(contentsOf: [0x00, 0x01])
        bad.append(Data(repeating: 0x11, count: 8))
        bad.append(0x42)
        return bad
    }

    @Test func undecodableFrameDoesNotDropTheFrameBehindIt() throws {
        let bad = undecodableV1Frame()
        #expect(bad.count == 23)
        #expect(BinaryProtocol.decode(bad) == nil)
        let good = try #require(makePacket().toBinaryData(padding: false))

        var assembler = NotificationStreamAssembler()
        let result = assembler.append(bad + good)
        #expect(result.frames == [bad, good])
        #expect(result.droppedPrefixes.isEmpty)
        #expect(!result.reset)
    }

    @Test func undecodableFrameIsCutOutWhereverTheStreamIsSplit() throws {
        let bad = undecodableV1Frame()
        let good = try #require(makePacket().toBinaryData(padding: false))
        let stream = bad + good

        for split in 1..<stream.count {
            var assembler = NotificationStreamAssembler()
            let first = assembler.append(stream.prefix(split))
            let second = assembler.append(stream.suffix(from: split))
            #expect(first.frames + second.frames == [bad, good], "split at \(split)")
            #expect(!first.reset && !second.reset, "split at \(split)")
        }
    }

    @Test func goodFramesSurviveUndecodableFramesAtBLENotificationSizes() throws {
        let goods = try (1...4).map { index in
            try #require(makePacket(timestamp: UInt64(index)).toBinaryData(padding: index.isMultiple(of: 2)))
        }
        let bad = undecodableV1Frame()
        let stream = goods[0] + bad + goods[1] + bad + bad + goods[2] + goods[3] + bad

        // Notification payload sizes for common ATT MTUs (23, 185, 247, 515).
        for size in [20, 182, 244, 512] {
            var assembler = NotificationStreamAssembler()
            var timestamps: [UInt64] = []
            var offset = 0
            while offset < stream.count {
                let result = assembler.append(stream.subdata(in: offset..<min(offset + size, stream.count)))
                #expect(!result.reset, "chunk size \(size)")
                timestamps += result.frames.compactMap { BinaryProtocol.decode($0)?.timestamp }
                offset += size
            }
            #expect(timestamps == [1, 2, 3, 4], "chunk size \(size)")
        }
    }

    @Test func undecodableV2FrameWithRecipientRouteAndSignatureIsCutOut() throws {
        // A real v2 frame with a 1-byte payload, then flagged as compressed:
        // too short for the 4-byte original-size field, same length as before.
        var packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 0x0102030405,
            payload: Data([0x42]),
            signature: Data(repeating: 0x33, count: BinaryProtocol.signatureSize),
            ttl: 3,
            version: 2
        )
        packet.route = [Data(repeating: 0x44, count: 8), Data(repeating: 0x55, count: 8)]
        var bad = try #require(packet.toBinaryData(padding: false))
        bad[bad.startIndex + BinaryProtocol.Offsets.flags] |= BinaryProtocol.Flags.isCompressed
        #expect(BinaryProtocol.decode(bad) == nil)

        let good = try #require(makePacket(timestamp: 0x333).toBinaryData(padding: true))

        var assembler = NotificationStreamAssembler()
        let result = assembler.append(bad + good)
        #expect(result.frames.count == 2)
        #expect(result.frames.first == bad)
        #expect(!result.reset)
        let decoded = try #require(result.frames.last.flatMap { BinaryProtocol.decode($0) })
        #expect(decoded.timestamp == 0x333)
    }
}
