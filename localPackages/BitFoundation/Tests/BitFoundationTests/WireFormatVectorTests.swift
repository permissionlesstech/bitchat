//
// WireFormatVectorTests.swift
// BitFoundationTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CryptoKit
import Foundation
import Testing
@testable import BitFoundation

/// Replays the shared cross-platform wire-format golden vectors published in
/// `docs/wire-format-test-vectors.json` against `BitFoundation`'s codecs.
///
/// Every byte asserted below is read directly from `docs/wire-format-test-vectors.json`
/// (the same single file replayed by `WireFormatAppVectorTests` and external clients),
/// so any wire-format regression fails unit tests immediately.
struct WireFormatVectorTests {

    private static let vectorFileURL: URL = {
        if let override = ProcessInfo.processInfo.environment["BITCHAT_WIRE_VECTORS_PATH"],
           !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // BitFoundationTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // BitFoundation
            .deletingLastPathComponent() // localPackages
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("docs/wire-format-test-vectors.json")
    }()

    private struct Vectors: Decodable {
        struct Inputs: Decodable {
            let noisePublicKey: String
            let recipientID: String
            let routeHops: [String]
            let senderID: String
            let signingPublicKey: String
            let signingSeed: String
            let timestampMillis: UInt64
        }
        struct BinaryProtocolSection: Decodable {
            struct FrameCase: Decodable {
                let name: String
                let version: UInt8
                let type: UInt8
                let ttl: UInt8
                let timestampMillis: UInt64
                let senderID: String
                let recipientID: String?
                let route: [String]?
                let isRSR: Bool
                let payloadHex: String
                let signatureHex: String?
                let signingPreimageHex: String?
                let strideSigningPreimageHex: String?
                let strideSignatureHex: String?
                let unpaddedHex: String
                let paddedHex: String
            }
            let frames: [FrameCase]
            let signingDeterministic: Bool
        }
        struct PaddingSection: Decodable {
            struct WireSizeEntry: Decodable {
                let inputLength: Int
                let targetLength: Int
            }
            struct SigningSizeEntry: Decodable {
                let inputLength: Int
                let targetLength: Int
                let preimageLength: Int
            }
            struct PKCS7Sample: Decodable {
                let inputHex: String
                let targetLength: Int
                let paddedHex: String
            }
            let pkcs7MaxPaddingBytes: Int
            let wireBlockSizes: [WireSizeEntry]
            let signingBlockSizes: [SigningSizeEntry]
            let pkcs7Samples: [PKCS7Sample]
        }
        struct WirePayloadInteropSection: Decodable {
            struct Case: Decodable {
                let name: String
                let version: UInt8
                let type: UInt8
                let ttl: UInt8
                let relayTTL: UInt8
                let relayIsRSR: Bool
                let timestampMillis: UInt64
                let senderID: String
                let recipientID: String?
                let route: [String]?
                let isCompressedOnWire: Bool
                let payloadUTF8: String
                let wireFrameHex: String
                let signingPreimageHex: String
                let signatureHex: String
                let relayedWireFrameHex: String
            }
            let cases: [Case]
        }
        struct PeerIDSection: Decodable {
            let publicKeyHex: String
            let fingerprintHex: String
            let shortPeerID: String
            let routingDataHex: String
        }
        struct PeerCapabilitiesSection: Decodable {
            struct Case: Decodable {
                let name: String
                let rawValue: UInt64
                let encodedHex: String
            }
            let cases: [Case]
        }

        let schemaVersion: Int
        let inputs: Inputs
        let binaryProtocol: BinaryProtocolSection
        let padding: PaddingSection
        let wirePayloadInterop: WirePayloadInteropSection
        let peerID: PeerIDSection
        let peerCapabilities: PeerCapabilitiesSection
    }

    private let vectors: Vectors

    init() throws {
        self.vectors = try JSONDecoder().decode(
            Vectors.self,
            from: try Data(contentsOf: Self.vectorFileURL)
        )
    }

    private static func hex(_ value: String, label: Comment? = nil) throws -> Data {
        if let label {
            return try #require(Data(hexString: value), label)
        }
        return try #require(Data(hexString: value))
    }

    @Test func vectorFileInputsAndSigningKeyMatchContract() throws {
        #expect(vectors.schemaVersion == 1)
        let inputs = vectors.inputs
        #expect(inputs.noisePublicKey == vectors.peerID.publicKeyHex)
        #expect(try Self.hex(inputs.senderID).count == 8)
        #expect(try Self.hex(inputs.recipientID).count == 8)
        #expect(inputs.routeHops.count == 2)
        for hop in inputs.routeHops {
            #expect(try Self.hex(hop).count == 8)
        }
        #expect(inputs.timestampMillis > 0)

        let seed = try Self.hex(inputs.signingSeed)
        let expectedPub = try Self.hex(inputs.signingPublicKey)
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        #expect(key.publicKey.rawRepresentation == expectedPub)

        // CryptoKit Ed25519 signing uses randomized nonces rather than
        // deterministic RFC 8032; external clients must verify signatureHex
        // against signingPublicKey rather than comparing re-signed bytes.
        #expect(vectors.binaryProtocol.signingDeterministic == false)
        let probe = Data("bitchat-ed25519-nondeterminism".utf8)
        #expect(try key.signature(for: probe) != (try key.signature(for: probe)))
    }

    @Test func binaryProtocolFramesEncodeDecodeAndVerifySignatures() throws {
        let publicKeyData = try Self.hex(vectors.inputs.signingPublicKey)
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)

        for entry in vectors.binaryProtocol.frames {
            let senderID = try Self.hex(entry.senderID, label: "senderID for \(entry.name)")
            let recipientID = try entry.recipientID.map { try Self.hex($0) }
            let route: [Data]? = try entry.route.map { hops in
                try hops.map { try Self.hex($0) }
            }
            let payload = try Self.hex(entry.payloadHex, label: "payload for \(entry.name)")
            let signature = try entry.signatureHex.map { try Self.hex($0) }
            let expectedUnpadded = try Self.hex(entry.unpaddedHex)
            let expectedPadded = try Self.hex(entry.paddedHex)

            #expect(senderID == (try Self.hex(vectors.inputs.senderID)))
            #expect(entry.timestampMillis == vectors.inputs.timestampMillis)
            if let recipientID {
                #expect(recipientID == (try Self.hex(vectors.inputs.recipientID)))
            }
            if let entryRoute = entry.route {
                #expect(entryRoute == vectors.inputs.routeHops)
            }

            let packet = BitchatPacket(
                type: entry.type,
                senderID: senderID,
                recipientID: recipientID,
                timestamp: entry.timestampMillis,
                payload: payload,
                signature: signature,
                ttl: entry.ttl,
                version: entry.version,
                route: route,
                isRSR: entry.isRSR
            )

            #expect(BinaryProtocol.encode(packet, padding: false) == expectedUnpadded, "unpadded encode \(entry.name)")
            #expect(BinaryProtocol.encode(packet, padding: true) == expectedPadded, "padded encode \(entry.name)")

            for (label, wire) in [("unpadded", expectedUnpadded), ("padded", expectedPadded)] {
                let decoded = try #require(BinaryProtocol.decode(wire), "decode \(label) \(entry.name)")
                #expect(decoded.version == entry.version)
                #expect(decoded.type == entry.type)
                #expect(decoded.ttl == entry.ttl)
                #expect(decoded.timestamp == entry.timestampMillis)
                #expect(decoded.senderID == senderID)
                #expect(decoded.recipientID == recipientID)
                #expect(decoded.route == route)
                #expect(decoded.isRSR == entry.isRSR)
                #expect(decoded.payload == payload)
                #expect(decoded.signature == signature)

                if let signature {
                    let expectedPreimageHex = try #require(entry.signingPreimageHex, "missing preimage \(entry.name)")
                    let expectedPreimage = try Self.hex(expectedPreimageHex)
                    #expect(decoded.toBinaryDataForSigning() == expectedPreimage, "signing preimage \(entry.name)")
                    #expect(publicKey.isValidSignature(signature, for: expectedPreimage), "verify signature \(entry.name)")

                    let verificationPreimages = decoded.signingPreimagesForVerification()
                    if let stridePreimageHex = entry.strideSigningPreimageHex,
                       let strideSignatureHex = entry.strideSignatureHex {
                        let expectedStridePreimage = try Self.hex(stridePreimageHex)
                        let strideSignature = try Self.hex(strideSignatureHex)
                        #expect(verificationPreimages == [expectedPreimage, expectedStridePreimage])
                        #expect(!publicKey.isValidSignature(strideSignature, for: expectedPreimage))
                        #expect(verificationPreimages.contains { publicKey.isValidSignature(strideSignature, for: $0) })
                    } else {
                        #expect(verificationPreimages == [expectedPreimage])
                    }
                }
            }
        }
    }

    @Test func paddingBlockRulesAndPKCS7MatchVectors() throws {
        #expect(vectors.padding.pkcs7MaxPaddingBytes == 255)
        for entry in vectors.padding.wireBlockSizes {
            #expect(
                MessagePadding.optimalBlockSize(for: entry.inputLength) == entry.targetLength,
                "wireBlockSize(\(entry.inputLength))"
            )
            let sample = Data(repeating: 0xAA, count: entry.inputLength)
            #expect(MessagePadding.pad(sample, toSize: entry.targetLength).count == entry.targetLength)
        }
        for entry in vectors.padding.signingBlockSizes {
            #expect(
                MessagePadding.signingBlockSize(for: entry.inputLength) == entry.targetLength,
                "signingBlockSize(\(entry.inputLength))"
            )
            // Single-byte PKCS#7 caps padding at 255 bytes; shortfalls > 255 leave the preimage unpadded.
            let expectedPreimageLength = (entry.targetLength - entry.inputLength) <= vectors.padding.pkcs7MaxPaddingBytes
                ? entry.targetLength
                : entry.inputLength
            #expect(entry.preimageLength == expectedPreimageLength, "preimageLength(\(entry.inputLength))")
            let sample = Data(repeating: 0xBB, count: entry.inputLength)
            #expect(
                MessagePadding.pad(sample, toSize: entry.targetLength).count == entry.preimageLength,
                "postPadSigningLength(\(entry.inputLength))"
            )
        }
        for sample in vectors.padding.pkcs7Samples {
            let input = try Self.hex(sample.inputHex)
            let expected = try Self.hex(sample.paddedHex)
            let padded = MessagePadding.pad(input, toSize: sample.targetLength)
            #expect(padded == expected)
            #expect(MessagePadding.unpad(padded) == input)
        }
    }

    @Test func wirePayloadInteropPreservesForeignEncodingAcrossVerifyAndRelay() throws {
        let publicKeyData = try Self.hex(vectors.inputs.signingPublicKey)
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)

        for entry in vectors.wirePayloadInterop.cases {
            let wireFrame = try Self.hex(entry.wireFrameHex, label: "wireFrame \(entry.name)")
            let expectedPreimage = try Self.hex(entry.signingPreimageHex, label: "preimage \(entry.name)")
            let expectedSignature = try Self.hex(entry.signatureHex, label: "signature \(entry.name)")
            let expectedRelayed = try Self.hex(entry.relayedWireFrameHex, label: "relayed \(entry.name)")
            let expectedPayload = Data(entry.payloadUTF8.utf8)
            let expectedSenderID = try Self.hex(entry.senderID)
            let expectedRecipientID = try entry.recipientID.map { try Self.hex($0) }
            let expectedRoute: [Data]? = try entry.route.map { hops in
                try hops.map { try Self.hex($0) }
            }

            let decoded = try #require(BinaryProtocol.decode(wireFrame), "decode \(entry.name)")
            #expect(decoded.version == entry.version)
            #expect(decoded.type == entry.type)
            #expect(decoded.ttl == entry.ttl)
            #expect(decoded.timestamp == entry.timestampMillis)
            #expect(decoded.senderID == expectedSenderID)
            #expect(decoded.recipientID == expectedRecipientID)
            #expect(decoded.route == expectedRoute)
            #expect(decoded.payload == expectedPayload)
            #expect(decoded.signature == expectedSignature)

            // Re-encoding reproduces the received wire frame byte-for-byte.
            let reEncoded = try #require(BinaryProtocol.encode(decoded, padding: false), "re-encode \(entry.name)")
            #expect(reEncoded == wireFrame, "byte-exact re-encode \(entry.name)")
            let compressedFlagSet = (reEncoded[BinaryProtocol.Offsets.flags] & BinaryProtocol.Flags.isCompressed) != 0
            #expect(compressedFlagSet == entry.isCompressedOnWire, "isCompressed flag \(entry.name)")

            // Signing preimage and Ed25519 verification match the vector.
            #expect(decoded.toBinaryDataForSigning() == expectedPreimage, "preimage \(entry.name)")
            #expect(decoded.signingPreimagesForVerification().contains(expectedPreimage))
            #expect(publicKey.isValidSignature(expectedSignature, for: expectedPreimage))

            // Relaying with updated TTL/isRSR reproduces the exact relayed frame and stays verifiable.
            var relayed = decoded
            relayed.ttl = entry.relayTTL
            relayed.isRSR = entry.relayIsRSR
            let relayedBytes = try #require(BinaryProtocol.encode(relayed, padding: false), "relay encode \(entry.name)")
            #expect(relayedBytes == expectedRelayed, "byte-exact relay \(entry.name)")

            let nextHop = try #require(BinaryProtocol.decode(relayedBytes), "nextHop decode \(entry.name)")
            #expect(nextHop.payload == expectedPayload)
            #expect(nextHop.signingPreimagesForVerification().contains {
                publicKey.isValidSignature(expectedSignature, for: $0)
            })
        }
    }

    @Test func peerIDAndCapabilitiesMatchVectors() throws {
        let pubKey = try Self.hex(vectors.peerID.publicKeyHex)
        let expectedRouting = try Self.hex(vectors.peerID.routingDataHex)
        let peerID = PeerID(publicKey: pubKey)
        #expect(peerID.id == vectors.peerID.shortPeerID)
        #expect(peerID.routingData == expectedRouting)
        #expect(pubKey.sha256Fingerprint() == vectors.peerID.fingerprintHex)

        for entry in vectors.peerCapabilities.cases {
            let expected = try Self.hex(entry.encodedHex, label: "caps \(entry.name)")
            let caps = PeerCapabilities(rawValue: entry.rawValue)
            #expect(caps.encoded() == expected, "encode caps \(entry.name)")
            #expect(PeerCapabilities(encoded: expected) == caps, "decode caps \(entry.name)")
        }
    }
}
