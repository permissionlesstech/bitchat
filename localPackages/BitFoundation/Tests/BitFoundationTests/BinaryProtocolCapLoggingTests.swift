//
// BinaryProtocolCapLoggingTests.swift
// BitFoundationTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import BitFoundation
import BitLogger

#if DEBUG
@Suite(.serialized)
struct BinaryProtocolCapLoggingTests {

    private static let senderID = Data(repeating: 0x42, count: BinaryProtocol.senderIDSize)
    private static let fixedTimestamp: UInt64 = 1_740_000_000_000

    @Test("Truncated or trailing-garbage frames with oversized headers stay silent")
    func truncatedOrTrailingGarbageOversizedHeadersDoNotLogWarnings() {
        SecureLogger.minimumLevel = .info
        let baselineID = SecureLogger.recentEntries().last?.id ?? 0

        // 1. 24-byte header-only v2 frame claiming > maxFramedFileBytes.
        let truncated24 = Self.makeHeaderOnlyV2Frame(
            type: 0xFD,
            declaredPayloadLength: UInt32(FileTransferLimits.maxFramedFileBytes + 17),
            trailingBytes: Data()
        )
        #expect(truncated24.count == 24)
        #expect(BinaryProtocol.decode(truncated24) == nil)

        // 2. 25-byte v2 frame ending in 0x01 (valid 1-byte PKCS#7 tail, so
        // `decode` also attempts the unpadded pass with validCount == 24).
        let truncated25WithPadByte = Self.makeHeaderOnlyV2Frame(
            type: 0xFD,
            declaredPayloadLength: UInt32(FileTransferLimits.maxFramedFileBytes + 19),
            trailingBytes: Data([0x01])
        )
        #expect(truncated25WithPadByte.count == 25)
        #expect(BinaryProtocol.decode(truncated25WithPadByte) == nil)

        // 3. 25-byte v1 frame claiming > per-type cap with 1-byte PKCS#7 tail.
        var truncatedV1 = Data()
        truncatedV1.append(1) // version 1
        truncatedV1.append(MessageType.ping.rawValue)
        truncatedV1.append(3) // ttl
        Self.appendBigEndian(Self.fixedTimestamp, to: &truncatedV1)
        truncatedV1.append(0) // flags
        Self.appendBigEndian(UInt16(50_001), to: &truncatedV1)
        truncatedV1.append(Self.senderID)
        truncatedV1.append(0x01)
        #expect(BinaryProtocol.decode(truncatedV1) == nil)

        // 4. Complete compressed payload followed by invalid non-PKCS#7 trailing garbage (0x00).
        var withTrailingZero = Self.makeCompleteCompressedFrame(
            type: 0xFD,
            declaredOriginalSize: UInt32(PacketPayloadLimits.maxPayloadBytes(forType: 0xFD) + 31),
            compressedBytes: Data([0x03, 0x00]),
            padding: false
        )
        withTrailingZero.append(0x00)
        #expect(BinaryProtocol.decode(withTrailingZero) == nil)

        let markers = ["for type 253", "for type \(MessageType.ping.rawValue)", "1179777", "1179779", "50001", "131103"]
        let warnings = Self.securityWarnings(after: baselineID).filter { message in
            markers.contains(where: { message.contains($0) })
        }
        #expect(warnings.isEmpty, "Incomplete or malformed-length frames must not emit security cap warnings; got: \(warnings)")
    }

    @Test("Complete oversized uncompressed frames log once with packet type and applicable cap")
    func completeOversizedUncompressedFramesLogOnceWithTypeAndApplicableCap() throws {
        SecureLogger.minimumLevel = .info

        // 1. Media type exceeding maxFramedFileBytes whose last byte is 0x01
        // (exercises the second PKCS#7 pass if not gated on exact frame length).
        let mediaOverCap = FileTransferLimits.maxFramedFileBytes + 21
        var mediaPayload = Data(count: mediaOverCap)
        mediaPayload[mediaOverCap - 1] = 0x01
        let mediaFrame = Self.makeCompleteUncompressedV2Frame(
            type: MessageType.fileTransfer.rawValue,
            payload: mediaPayload
        )
        let baseline1 = SecureLogger.recentEntries().last?.id ?? 0
        #expect(BinaryProtocol.decode(mediaFrame) == nil)
        let mediaWarnings = Self.securityWarnings(after: baseline1).filter {
            $0.contains("\(mediaOverCap) bytes")
        }
        #expect(mediaWarnings.count == 1)
        #expect(mediaWarnings.first?.contains("for type \(MessageType.fileTransfer.rawValue)") == true)
        #expect(mediaWarnings.first?.contains("(cap \(FileTransferLimits.maxFramedFileBytes))") == true)

        // 2. Non-file v2 packet exceeding maxFramedFileBytes reports its own
        // per-type cap rather than the framed-file cap.
        let nonFileType: UInt8 = 0xFC
        let nonFileCap = PacketPayloadLimits.maxPayloadBytes(forType: nonFileType)
        let nonFileOverCap = FileTransferLimits.maxFramedFileBytes + 23
        let nonFileFrame = Self.makeCompleteUncompressedV2Frame(
            type: nonFileType,
            payload: Data(count: nonFileOverCap)
        )
        let baseline2 = SecureLogger.recentEntries().last?.id ?? 0
        #expect(BinaryProtocol.decode(nonFileFrame) == nil)
        let nonFileWarnings = Self.securityWarnings(after: baseline2).filter {
            $0.contains("\(nonFileOverCap) bytes")
        }
        #expect(nonFileWarnings.count == 1)
        #expect(nonFileWarnings.first?.contains("for type \(nonFileType)") == true)
        #expect(nonFileWarnings.first?.contains("(cap \(nonFileCap))") == true)

        // 3. PKCS#7-padded uncompressed frame exceeding a sub-2048 per-type cap
        // (`fragment` cap = 1,280 B < 2,048 B padding threshold) logs once at
        // `.warning` under the default `.info` Debug minimum.
        let fragmentCap = PacketPayloadLimits.maxPayloadBytes(forType: MessageType.fragment.rawValue)
        let fragmentOverCap = fragmentCap + 19 // 1,299 B -> padded to 2,048 B
        var diverse = Data((0...255).map { UInt8($0) })
        while diverse.count < fragmentOverCap {
            diverse.append(contentsOf: (0...255).map { UInt8($0) })
        }
        diverse = diverse.prefix(fragmentOverCap)
        let fragmentPacket = BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: Self.senderID,
            recipientID: nil,
            timestamp: Self.fixedTimestamp,
            payload: diverse,
            signature: nil,
            ttl: 1,
            version: 1
        )
        let paddedFragmentFrame = try #require(BinaryProtocol.encode(fragmentPacket, padding: true))
        #expect(paddedFragmentFrame.count == 1536)
        let baseline3 = SecureLogger.recentEntries().last?.id ?? 0
        #expect(BinaryProtocol.decode(paddedFragmentFrame) == nil)
        let fragmentWarnings = Self.securityWarnings(after: baseline3).filter {
            $0.contains("for type \(MessageType.fragment.rawValue)") && $0.contains("\(fragmentOverCap) bytes")
        }
        #expect(fragmentWarnings.count == 1)
        #expect(fragmentWarnings.first?.contains("(cap \(fragmentCap))") == true)
    }

    @Test("PKCS#7-padded and boundary-sized oversized compressed frames log once")
    func paddedAndBoundaryOversizedCompressedFramesLogOnce() throws {
        SecureLogger.minimumLevel = .info

        // 1. Padded compressed frame declaring originalSize > per-type cap (#1628/#2011).
        let customType: UInt8 = 0xFB
        let typeCap = PacketPayloadLimits.maxPayloadBytes(forType: customType)
        let declaredOrig = UInt32(typeCap + 37)
        let paddedOrigCapFrame = Self.makeCompleteCompressedFrame(
            type: customType,
            declaredOriginalSize: declaredOrig,
            compressedBytes: Data(repeating: 0x55, count: 64),
            padding: true
        )
        #expect(paddedOrigCapFrame.count == 256)
        let baseline1 = SecureLogger.recentEntries().last?.id ?? 0
        #expect(BinaryProtocol.decode(paddedOrigCapFrame) == nil)
        let origWarnings = Self.securityWarnings(after: baseline1).filter {
            $0.contains("for type \(customType)") && $0.contains("declares \(declaredOrig) bytes")
        }
        #expect(origWarnings.count == 1)

        // 2. Padded compressed media bomb exceeding 32x media deflate ratio (#1914/#2011).
        let compressedBomb = try #require(CompressionUtil.compress(Data(repeating: 0x41, count: 100_123)))
        let paddedRatioBomb = Self.makeCompleteCompressedFrame(
            type: MessageType.fileTransfer.rawValue,
            declaredOriginalSize: 100_123,
            compressedBytes: compressedBomb,
            padding: true
        )
        let baseline2 = SecureLogger.recentEntries().last?.id ?? 0
        #expect(BinaryProtocol.decode(paddedRatioBomb) == nil)
        let ratioWarnings = Self.securityWarnings(after: baseline2).filter {
            $0.contains("100123 bytes from \(compressedBomb.count)")
        }
        #expect(ratioWarnings.count == 1)

        // 3. Padded compressed `fragment` frame whose compressed wire payload exceeds 1,280 B (#2087).
        let fragmentCap = PacketPayloadLimits.maxPayloadBytes(forType: MessageType.fragment.rawValue)
        let overWireCount = fragmentCap + 29 // 1,309 B < 2,048 B -> PKCS#7 padded to 2,048 B
        let paddedWireCapFrame = Self.makeCompleteCompressedFrame(
            type: MessageType.fragment.rawValue,
            declaredOriginalSize: UInt32(fragmentCap),
            compressedBytes: Data(repeating: 0x77, count: overWireCount),
            padding: true
        )
        #expect(paddedWireCapFrame.count == 1536)
        let baseline3 = SecureLogger.recentEntries().last?.id ?? 0
        #expect(BinaryProtocol.decode(paddedWireCapFrame) == nil)
        let wireCapWarnings = Self.securityWarnings(after: baseline3).filter {
            $0.contains("for type \(MessageType.fragment.rawValue)") && $0.contains("\(overWireCount) bytes")
        }
        #expect(wireCapWarnings.count == 1)

        // 4. Complete compressed media frame in the 4-byte `payloadLength > maxFramedFileBytes`
        // boundary (`compressedSize == maxFramedFileBytes - 1`, `payloadLength == compressedSize + 4`),
        // ending in 0x01 to exercise PKCS#7 retry rejection.
        var boundaryCompressed = Data(count: FileTransferLimits.maxFramedFileBytes - 1)
        boundaryCompressed[boundaryCompressed.count - 1] = 0x01
        let boundaryFrame = Self.makeCompleteCompressedFrame(
            type: MessageType.fileTransfer.rawValue,
            declaredOriginalSize: UInt32(FileTransferLimits.maxFramedFileBytes),
            compressedBytes: boundaryCompressed,
            padding: false
        )
        let expectedWireLen = boundaryCompressed.count + 4
        let baseline4 = SecureLogger.recentEntries().last?.id ?? 0
        #expect(BinaryProtocol.decode(boundaryFrame) == nil)
        let boundaryWarnings = Self.securityWarnings(after: baseline4).filter {
            $0.contains("\(expectedWireLen) bytes")
        }
        #expect(boundaryWarnings.count == 1)
        #expect(boundaryWarnings.first?.contains("for type \(MessageType.fileTransfer.rawValue)") == true)
        #expect(boundaryWarnings.first?.contains("(cap \(FileTransferLimits.maxFramedFileBytes))") == true)
    }

    // MARK: - Helpers

    private static func securityWarnings(after baselineID: UInt64) -> [String] {
        SecureLogger.recentEntries(minLevel: .warning, category: "security")
            .filter { $0.id > baselineID }
            .map(\.message)
    }

    private static func makeHeaderOnlyV2Frame(
        type: UInt8,
        declaredPayloadLength: UInt32,
        trailingBytes: Data
    ) -> Data {
        var data = Data()
        data.append(2) // version 2
        data.append(type)
        data.append(1) // ttl
        appendBigEndian(fixedTimestamp, to: &data)
        data.append(0) // flags
        appendBigEndian(declaredPayloadLength, to: &data)
        data.append(senderID)
        data.append(trailingBytes)
        return data
    }

    private static func makeCompleteUncompressedV2Frame(type: UInt8, payload: Data) -> Data {
        var data = Data()
        data.reserveCapacity(16 + senderID.count + payload.count)
        data.append(2)
        data.append(type)
        data.append(1)
        appendBigEndian(fixedTimestamp, to: &data)
        data.append(0)
        appendBigEndian(UInt32(payload.count), to: &data)
        data.append(senderID)
        data.append(payload)
        return data
    }

    private static func makeCompleteCompressedFrame(
        type: UInt8,
        declaredOriginalSize: UInt32,
        compressedBytes: Data,
        padding: Bool
    ) -> Data {
        var data = Data()
        let payloadLength = UInt32(4 + compressedBytes.count)
        data.reserveCapacity(20 + senderID.count + compressedBytes.count + 256)
        data.append(2)
        data.append(type)
        data.append(1)
        appendBigEndian(fixedTimestamp, to: &data)
        data.append(BinaryProtocol.Flags.isCompressed)
        appendBigEndian(payloadLength, to: &data)
        data.append(senderID)
        appendBigEndian(declaredOriginalSize, to: &data)
        data.append(compressedBytes)
        if padding {
            let blockSize = MessagePadding.optimalBlockSize(for: data.count)
            MessagePadding.padInPlace(&data, toSize: blockSize)
        }
        return data
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append($0.bindMemory(to: UInt8.self)) }
    }
}
#endif
