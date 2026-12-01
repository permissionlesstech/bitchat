//
// BinaryProtocolWirePayloadTests.swift
// BitFoundationTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CryptoKit
import Foundation
import Testing
@testable import BitFoundation

/// Verifies that decoded packets preserve their received wire payload encoding
/// (compressed bytes or uncompressed flag) across signature verification and
/// relay re-encoding, while bounding retained compressed bytes per packet type.
struct BinaryProtocolWirePayloadTests {

    private static let senderID = Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])
    private static let fixedTimestamp: UInt64 = 1_764_460_800_000

    private static func makeSigningKey() throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x42, count: 32))
    }

    /// A realistic UTF-8 message > 100 bytes that Apple's CompressionUtil will
    /// always compress, so a foreign DEFLATE stream or uncompressed frame
    /// would diverge if re-encoded from the decoded payload alone.
    private static let compressiblePayload = Data(
        String(
            repeating: "the mesh is up near the north gate; relay running all evening. ",
            count: 4
        ).utf8
    )

    // MARK: - Foreign DEFLATE compressed payloads

    @Test(arguments: [UInt8(1), UInt8(2)])
    func foreignCompressedPayloadPreservesWireBytesAndSignatureOnVerifyAndRelay(version: UInt8) throws {
        let signingKey = try Self.makeSigningKey()
        let payload = Self.compressiblePayload
        #expect(CompressionUtil.shouldCompress(payload))
        let appleCompressed = try #require(CompressionUtil.compress(payload))

        // Wrap payload in a raw-DEFLATE stored block (BFINAL=1, BTYPE=00):
        // valid DEFLATE that inflates to `payload` but never matches Apple's encoder.
        let foreignCompressed = Self.rawDeflateStoredBlocks(payload)
        #expect(foreignCompressed != appleCompressed)

        let unsignedForeign = Self.buildWireFrame(
            version: version,
            type: MessageType.message.rawValue,
            ttl: 0,
            timestamp: Self.fixedTimestamp,
            flags: BinaryProtocol.Flags.isCompressed,
            senderID: Self.senderID,
            payloadField: Self.lengthPrefixed(originalSize: payload.count, version: version) + foreignCompressed,
            signature: nil
        )

        // Sign using the 1.x/Android signing padding rule over the foreign preimage.
        var preimage = unsignedForeign
        MessagePadding.padInPlace(&preimage, toSize: MessagePadding.signingBlockSize(for: preimage.count))
        let signature = try signingKey.signature(for: preimage)

        let wireFrame = Self.buildWireFrame(
            version: version,
            type: MessageType.message.rawValue,
            ttl: 5,
            timestamp: Self.fixedTimestamp,
            flags: BinaryProtocol.Flags.isCompressed | BinaryProtocol.Flags.hasSignature,
            senderID: Self.senderID,
            payloadField: Self.lengthPrefixed(originalSize: payload.count, version: version) + foreignCompressed,
            signature: signature
        )

        let decoded = try #require(BinaryProtocol.decode(wireFrame))
        #expect(decoded.payload == payload)
        #expect(decoded.retainedPayloadBytes == payload.count + foreignCompressed.count)

        // Re-encoding reproduces the originator's exact wire bytes.
        let reEncoded = try #require(BinaryProtocol.encode(decoded, padding: false))
        #expect(reEncoded == wireFrame)

        // Signature verification succeeds against the foreign encoder's bytes.
        #expect(decoded.signingPreimagesForVerification().contains {
            signingKey.publicKey.isValidSignature(signature, for: $0)
        })

        // Relaying (decrementing TTL and marking RSR) preserves the foreign
        // compressed stream so downstream peers still verify the signature.
        var relayed = decoded
        relayed.ttl = 4
        relayed.isRSR = true
        let relayedBytes = try #require(relayed.toBinaryData(padding: true))
        let nextHop = try #require(BinaryProtocol.decode(relayedBytes))
        #expect(nextHop.payload == payload)
        #expect(nextHop.ttl == 4)
        #expect(nextHop.isRSR)
        #expect(nextHop.signingPreimagesForVerification().contains {
            signingKey.publicKey.isValidSignature(signature, for: $0)
        })

        // Without wire-payload retention (a freshly built packet with the same
        // fields), re-compression produces Apple's stream and fails verification.
        let rebuilt = BitchatPacket(
            type: decoded.type,
            senderID: decoded.senderID,
            recipientID: decoded.recipientID,
            timestamp: decoded.timestamp,
            payload: decoded.payload,
            signature: decoded.signature,
            ttl: decoded.ttl,
            version: decoded.version,
            route: decoded.route,
            isRSR: decoded.isRSR
        )
        #expect(!rebuilt.signingPreimagesForVerification().contains {
            signingKey.publicKey.isValidSignature(signature, for: $0)
        })
    }

    // MARK: - Uncompressed-on-the-wire compressible payloads

    @Test(arguments: [UInt8(1), UInt8(2)])
    func uncompressedCompressiblePayloadStaysUncompressedOnVerifyAndRelay(version: UInt8) throws {
        let signingKey = try Self.makeSigningKey()
        let payload = Self.compressiblePayload
        #expect(CompressionUtil.shouldCompress(payload))
        #expect(CompressionUtil.compress(payload) != nil)

        let unsignedUncompressed = Self.buildWireFrame(
            version: version,
            type: MessageType.message.rawValue,
            ttl: 0,
            timestamp: Self.fixedTimestamp,
            flags: 0,
            senderID: Self.senderID,
            payloadField: payload,
            signature: nil
        )

        var preimage = unsignedUncompressed
        MessagePadding.padInPlace(&preimage, toSize: MessagePadding.signingBlockSize(for: preimage.count))
        let signature = try signingKey.signature(for: preimage)

        let wireFrame = Self.buildWireFrame(
            version: version,
            type: MessageType.message.rawValue,
            ttl: 7,
            timestamp: Self.fixedTimestamp,
            flags: BinaryProtocol.Flags.hasSignature,
            senderID: Self.senderID,
            payloadField: payload,
            signature: signature
        )

        let decoded = try #require(BinaryProtocol.decode(wireFrame))
        #expect(decoded.payload == payload)
        #expect(decoded.retainedPayloadBytes == payload.count)

        let reEncoded = try #require(BinaryProtocol.encode(decoded, padding: false))
        #expect(reEncoded == wireFrame)
        #expect(reEncoded[BinaryProtocol.Offsets.flags] & BinaryProtocol.Flags.isCompressed == 0)

        #expect(decoded.signingPreimagesForVerification().contains {
            signingKey.publicKey.isValidSignature(signature, for: $0)
        })

        // Relay preserves uncompressed encoding for the next hop.
        var relayed = decoded
        relayed.ttl = 6
        let relayedBytes = try #require(relayed.toBinaryData(padding: false))
        #expect(relayedBytes[BinaryProtocol.Offsets.flags] & BinaryProtocol.Flags.isCompressed == 0)
        let nextHop = try #require(BinaryProtocol.decode(relayedBytes))
        #expect(nextHop.signingPreimagesForVerification().contains {
            signingKey.publicKey.isValidSignature(signature, for: $0)
        })
    }

    // MARK: - Locally constructed packets & Codable

    @Test func newlyConstructedPacketStillCompressesNormally() throws {
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Self.senderID,
            recipientID: nil,
            timestamp: Self.fixedTimestamp,
            payload: Self.compressiblePayload,
            signature: nil,
            ttl: 7,
            version: 1
        )
        #expect(packet.retainedPayloadBytes == Self.compressiblePayload.count)

        let encoded = try #require(BinaryProtocol.encode(packet, padding: false))
        #expect(encoded[BinaryProtocol.Offsets.flags] & BinaryProtocol.Flags.isCompressed != 0)
    }

    @Test func codableRoundTripExcludesTransientWirePayload() throws {
        let foreignCompressed = Self.rawDeflateStoredBlocks(Self.compressiblePayload)
        let wireFrame = Self.buildWireFrame(
            version: 1,
            type: MessageType.message.rawValue,
            ttl: 5,
            timestamp: Self.fixedTimestamp,
            flags: BinaryProtocol.Flags.isCompressed,
            senderID: Self.senderID,
            payloadField: Self.lengthPrefixed(originalSize: Self.compressiblePayload.count, version: 1) + foreignCompressed,
            signature: nil
        )
        let decoded = try #require(BinaryProtocol.decode(wireFrame))
        #expect(decoded.retainedPayloadBytes == Self.compressiblePayload.count + foreignCompressed.count)

        let json = try JSONEncoder().encode(decoded)
        let fromJSON = try JSONDecoder().decode(BitchatPacket.self, from: json)
        #expect(fromJSON.payload == decoded.payload)
        #expect(fromJSON.type == decoded.type)
        #expect(fromJSON.version == decoded.version)
        #expect(fromJSON.ttl == decoded.ttl)
        #expect(fromJSON.retainedPayloadBytes == decoded.payload.count)
    }

    // MARK: - Per-type compressed wire payload cap

    @Test func compressedWirePayloadSizeIsCappedPerPacketType() throws {
        // Control packets (announce, boardPost) are capped at 4,096 bytes.
        // 818 empty stored blocks (5B each = 4,090B) + a 1-byte final block (6B)
        // produces a valid 4,096-byte DEFLATE stream inflating to 1 byte.
        let controlCap = PacketPayloadLimits.maxPayloadBytes(forType: MessageType.announce.rawValue)
        #expect(controlCap == 4096)

        let emptyBlock = Data([0x00, 0x00, 0x00, 0xFF, 0xFF])
        var prefix = Data()
        prefix.reserveCapacity(818 * emptyBlock.count)
        for _ in 0..<818 {
            prefix.append(emptyBlock)
        }

        let atCapPayload = Data([0x41])
        let atCapStream = prefix + Self.rawDeflateStoredBlocks(atCapPayload)
        #expect(atCapStream.count == controlCap)

        let overCapPayload = Data([0x41, 0x42])
        let overCapStream = prefix + Self.rawDeflateStoredBlocks(overCapPayload)
        #expect(overCapStream.count == controlCap + 1)

        for type in [MessageType.announce.rawValue, MessageType.boardPost.rawValue] {
            let atCapFrame = Self.buildWireFrame(
                version: 2,
                type: type,
                ttl: 3,
                timestamp: Self.fixedTimestamp,
                flags: BinaryProtocol.Flags.isCompressed,
                senderID: Self.senderID,
                payloadField: Self.lengthPrefixed(originalSize: atCapPayload.count, version: 2) + atCapStream,
                signature: nil
            )
            let decoded = try #require(BinaryProtocol.decode(atCapFrame))
            #expect(decoded.payload == atCapPayload)
            #expect(decoded.retainedPayloadBytes == atCapPayload.count + atCapStream.count)

            let overCapFrame = Self.buildWireFrame(
                version: 2,
                type: type,
                ttl: 3,
                timestamp: Self.fixedTimestamp,
                flags: BinaryProtocol.Flags.isCompressed,
                senderID: Self.senderID,
                payloadField: Self.lengthPrefixed(originalSize: overCapPayload.count, version: 2) + overCapStream,
                signature: nil
            )
            #expect(BinaryProtocol.decode(overCapFrame) == nil)
        }
    }

    // MARK: - Helpers

    /// Encodes `input` as one or more raw DEFLATE stored blocks (BTYPE=00).
    static func rawDeflateStoredBlocks(_ input: Data) -> Data {
        var out = Data()
        let maxBlock = Int(UInt16.max)
        if input.isEmpty {
            out.append(contentsOf: [0x01, 0x00, 0x00, 0xFF, 0xFF])
            return out
        }
        var offset = 0
        while offset < input.count {
            let chunkLen = min(maxBlock, input.count - offset)
            let isFinal = (offset + chunkLen) == input.count
            let len = UInt16(chunkLen)
            let nlen = ~len
            out.append(isFinal ? 0x01 : 0x00)
            out.append(UInt8(len & 0xFF))
            out.append(UInt8(len >> 8))
            out.append(UInt8(nlen & 0xFF))
            out.append(UInt8(nlen >> 8))
            let start = input.index(input.startIndex, offsetBy: offset)
            let end = input.index(start, offsetBy: chunkLen)
            out.append(input[start..<end])
            offset += chunkLen
        }
        return out
    }

    private static func lengthPrefixed(originalSize: Int, version: UInt8) -> Data {
        var out = Data()
        if version == 2 {
            var valueBE = UInt32(originalSize).bigEndian
            withUnsafeBytes(of: &valueBE) { out.append($0.bindMemory(to: UInt8.self)) }
        } else {
            var valueBE = UInt16(originalSize).bigEndian
            withUnsafeBytes(of: &valueBE) { out.append($0.bindMemory(to: UInt8.self)) }
        }
        return out
    }

    private static func buildWireFrame(
        version: UInt8,
        type: UInt8,
        ttl: UInt8,
        timestamp: UInt64,
        flags: UInt8,
        senderID: Data,
        payloadField: Data,
        signature: Data?
    ) -> Data {
        var frame = Data()
        frame.append(version)
        frame.append(type)
        frame.append(ttl)
        var tsBE = timestamp.bigEndian
        withUnsafeBytes(of: &tsBE) { frame.append($0.bindMemory(to: UInt8.self)) }
        frame.append(flags)
        if version == 2 {
            var lenBE = UInt32(payloadField.count).bigEndian
            withUnsafeBytes(of: &lenBE) { frame.append($0.bindMemory(to: UInt8.self)) }
        } else {
            var lenBE = UInt16(payloadField.count).bigEndian
            withUnsafeBytes(of: &lenBE) { frame.append($0.bindMemory(to: UInt8.self)) }
        }
        frame.append(senderID)
        frame.append(payloadField)
        if let signature {
            frame.append(signature)
        }
        return frame
    }
}
