//
// SigningPreimageTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
//

import Testing
import Foundation
import CryptoKit
@testable import BitFoundation

/// The signing preimage keeps the padding rule that iOS 1.x and Android
/// verify with, even though the wire padding uses a 256-byte stride.
struct SigningPreimageTests {
    /// A public message with an incompressible payload; `size` is the unsigned frame length.
    static func packet(unsignedSize size: Int) -> BitchatPacket {
        var payload = Data()
        var block = Data("bitchat-f1".utf8)
        while payload.count < size - 22 {
            let digest = Data(SHA256.hash(data: block))
            payload.append(digest)
            block = digest
        }
        return BitchatPacket(type: 0x02, senderID: Data(repeating: 0xAB, count: 8), recipientID: nil,
                             timestamp: 1_764_460_800_000, payload: payload.prefix(size - 22),
                             signature: nil, ttl: 7)
    }

    /// Test key (seed 0x42…) and its signatures over `packet(unsignedSize: 600)`,
    /// made by the 1.8.1 rule (`94e81e8b`) and by the 2.0.0–2.1.0 rule (`e25b02b0`).
    static let publicKey: Curve25519.Signing.PublicKey = {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x42, count: 32)).publicKey else {
            preconditionFailure("Valid 32-byte Ed25519 seed failed to construct")
        }
        return key
    }()
    static let signedByOldRule = Data(base64Encoded: "KWktSMU5TUSvAQOM1tOcWXR5Piu3X2DuAHIiAN6gmykpAfMYG9XyPwcQhcvTp4wiYvIA0k7jWoouYYZ1zqRYAA==")!
    static let signedByStrideRule = Data(base64Encoded: "0sI07qzyyMakZIQCgvlYNUvVQwmbqEXp7goAg6FbH3vmVb6Stah3I9TRjwkcS3crLOfT5nFWJK8nhVqs8v/1BA==")!

    @Test func preimageKeepsTheOldBlocks() {
        let sizes: [(unsigned: Int, preimage: Int)] = [
            (200, 256), (240, 256), (241, 241), (255, 255), (256, 256), (300, 512),
            (497, 497), (600, 600), (768, 768), (900, 1024), (1009, 1009), (1100, 1100),
            (1500, 1500), (1800, 2048), (2040, 2040), (2100, 2100)
        ]
        for size in sizes {
            let packet = Self.packet(unsignedSize: size.unsigned)
            #expect(packet.toBinaryData(padding: false)?.count == size.unsigned)
            #expect(packet.toBinaryDataForSigning()?.count == size.preimage, "unsigned \(size.unsigned)")
        }
    }

    @Test func signatureFromOldRuleVerifies() throws {
        let preimage = try #require(Self.packet(unsignedSize: 600).toBinaryDataForSigning())
        #expect(Self.publicKey.isValidSignature(Self.signedByOldRule, for: preimage))
        #expect(!Self.publicKey.isValidSignature(Self.signedByStrideRule, for: preimage))
    }

    @Test func verifierAlsoAcceptsTheStridePreimage() {
        let preimages = Self.packet(unsignedSize: 600).signingPreimagesForVerification()
        #expect(preimages.count == 2)
        for signature in [Self.signedByOldRule, Self.signedByStrideRule] {
            #expect(preimages.contains { Self.publicKey.isValidSignature(signature, for: $0) })
        }
    }

    @Test func onePreimageWhereBothRulesAgree() {
        for size in [200, 256, 300, 768, 900, 1800, 2100] {
            #expect(Self.packet(unsignedSize: size).signingPreimagesForVerification().count == 1, "unsigned \(size)")
        }
    }
}
