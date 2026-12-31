//
// CompressionDecisionTests.swift
// BitFoundationTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import BitFoundation

/// The compress decision is part of the signed bytes for peers that verify by
/// re-encoding (iOS before 2.1, Android before wire-payload reuse). From 512
/// bytes up it must stay the pre-2.1 rule that Android also uses.
struct CompressionDecisionTests {

    private struct SeededBytes {
        var state: UInt64
        mutating func next() -> UInt8 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return UInt8(truncatingIfNeeded: state >> 24)
        }
    }

    /// The rule from #841: unique bytes over the whole payload < 90% of min(count, 256).
    private static func pre21Rule(_ data: Data) -> Bool {
        guard data.count >= CompressionUtil.compressionThreshold else { return false }
        return Double(Set(data).count) / Double(min(data.count, 256)) < 0.9
    }

    private static func encodedIsCompressed(_ payload: Data, type: MessageType) throws -> Bool {
        let packet = BitchatPacket(
            type: type.rawValue,
            senderID: Data(repeating: 0x5A, count: 8),
            recipientID: nil,
            timestamp: 1_764_460_800_000,
            payload: payload,
            signature: nil,
            ttl: 7,
            version: 2
        )
        let encoded = try #require(BinaryProtocol.encode(packet, padding: false))
        return encoded[BinaryProtocol.Offsets.flags] & BinaryProtocol.Flags.isCompressed != 0
    }

    @Test func largePayloadDecisionMatchesPre21Rule() {
        var rng = SeededBytes(state: 0x1987)
        var checked = 0
        for size in [512, 513, 600, 1000, 4096, 46_000] {
            for alphabet in [8, 64, 128, 200, 230, 231, 256] {
                let payload = Data((0..<size).map { _ in UInt8(Int(rng.next()) % alphabet) })
                #expect(
                    CompressionUtil.shouldCompress(payload) == Self.pre21Rule(payload),
                    "size \(size), alphabet \(alphabet)"
                )
                checked += 1
            }
        }
        #expect(checked == 42)
    }

    @Test func headerTablesBeforeHighEntropyBodyAreNotCompressed() {
        // Like a JPEG: low-entropy tables up front, then a body with all 256 byte values.
        var headerThenBody = Data(repeating: 0, count: 320)
        headerThenBody.append(Data((0...255).map { UInt8($0) }))
        #expect(!Self.pre21Rule(headerThenBody))
        #expect(!CompressionUtil.shouldCompress(headerThenBody))
    }

    @Test func largePayloadLimitIs231UniqueBytes() {
        let under = Data((0..<600).map { UInt8($0 % 230) })
        let at = Data((0..<600).map { UInt8($0 % 231) })
        #expect(CompressionUtil.shouldCompress(under))
        #expect(!CompressionUtil.shouldCompress(at))
    }

    @Test(arguments: [100, 128, 256, 400, 511])
    func smallCiphertextSkipsZlib(size: Int) {
        var rng = SeededBytes(state: UInt64(size) &* 0x9E37_79B9)
        let ciphertextLike = Data((0..<size).map { _ in rng.next() })
        #expect(!CompressionUtil.shouldCompress(ciphertextLike))
    }

    @Test(arguments: [128, 256, 400, 600, 1000])
    func ciphertextIsNeverSentCompressed(size: Int) throws {
        var rng = SeededBytes(state: UInt64(size) &* 0x2545_F491)
        let ciphertextLike = Data((0..<size).map { _ in rng.next() })
        #expect(try !Self.encodedIsCompressed(ciphertextLike, type: .message))
    }

    @Test func decompressRejectsStreamsExceedingClaimedOriginalSize() throws {
        let plaintext = Data(repeating: 0x41, count: 1024)
        let compressed = try #require(CompressionUtil.compress(plaintext))
        func decode(_ size: Int) -> Data? {
            compressed.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return CompressionUtil.decompress(base, sourceCount: compressed.count, originalSize: size)
            }
        }
        #expect(decode(1024) == plaintext)
        #expect(decode(512) == nil)
        #expect(decode(1023) == nil)
    }

    // MARK: - Announces use the pre-2.1 rule at every size

    /// Same layout as `AnnouncementPacket.encode()`: nickname, two 32-byte keys, 8-byte neighbour IDs.
    private static func announcePayload(nickname: String, neighbours: Int, seed: UInt64) -> Data {
        var rng = SeededBytes(state: seed)
        var payload = Data()
        func append(_ type: UInt8, _ value: Data) {
            payload.append(type)
            payload.append(UInt8(value.count))
            payload.append(value)
        }
        append(0x01, Data(nickname.utf8))
        append(0x02, Data((0..<32).map { _ in rng.next() }))
        append(0x03, Data((0..<32).map { _ in rng.next() }))
        if neighbours > 0 {
            append(0x04, Data((0..<(8 * neighbours)).map { _ in rng.next() }))
        }
        return payload
    }

    @Test(arguments: [99, 100, 101, 128, 255, 256, 257, 400, 511, 512, 600])
    func wholePayloadRuleMatchesPre21RuleAtEveryUniqueCount(size: Int) {
        for unique in 1...min(size, 256) {
            let payload = Data((0..<size).map { UInt8($0 % unique) })
            #expect(
                CompressionUtil.shouldCompress(payload, wholePayloadRule: true) == Self.pre21Rule(payload),
                "size \(size), \(unique) unique bytes"
            )
        }
    }

    @Test(arguments: ["alice", "satoshi_nakamoto", "aaaaaaaaaaaa", "JohnJohnJohnJohn", "🔥🔥🔥🔥"])
    func announceIsEncodedAsPre21PeersEncodeIt(nickname: String) throws {
        for neighbours in [0, 2, 6, 10] {
            for seed in 1...25 {
                let payload = Self.announcePayload(
                    nickname: nickname,
                    neighbours: neighbours,
                    seed: UInt64(seed) &* 0x9E37_79B9
                )
                let pre21Compresses = Self.pre21Rule(payload) && CompressionUtil.compress(payload) != nil
                #expect(
                    try Self.encodedIsCompressed(payload, type: .announce) == pre21Compresses,
                    "\(neighbours) neighbours, seed \(seed)"
                )
            }
        }
    }

    @Test func repeatingNicknameAnnounceIsCompressedWhereThe21ProbeSaysNo() throws {
        var checked = 0
        for seed in 1...25 {
            let payload = Self.announcePayload(
                nickname: "JohnJohnJohnJohn",
                neighbours: 6,
                seed: UInt64(seed) &* 0x9E37_79B9
            )
            guard !CompressionUtil.shouldCompress(payload), CompressionUtil.compress(payload) != nil else { continue }
            let packet = BitchatPacket(
                type: MessageType.announce.rawValue,
                senderID: Data(repeating: 0x5A, count: 8),
                recipientID: nil,
                timestamp: 1_764_460_800_000,
                payload: payload,
                signature: nil,
                ttl: 7,
                version: 2
            )
            let encoded = try #require(BinaryProtocol.encode(packet, padding: false))
            #expect(encoded[BinaryProtocol.Offsets.flags] & BinaryProtocol.Flags.isCompressed != 0)
            #expect(BinaryProtocol.decode(encoded)?.payload == payload)
            // Other types keep the 2.1 probe, so small ciphertext still skips zlib.
            #expect(try !Self.encodedIsCompressed(payload, type: .message))
            checked += 1
        }
        #expect(checked > 0)
    }
}
