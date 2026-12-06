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

    static let vectorFileURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // BitFoundationTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // BitFoundation
        .deletingLastPathComponent() // localPackages
        .deletingLastPathComponent() // repo root
        .appendingPathComponent("docs/wire-format-test-vectors.json")

    private struct MissingVectorFile: Error, CustomStringConvertible {
        let path: String
        var description: String {
            "docs/wire-format-test-vectors.json not found at \(path)."
        }
    }

    private struct Vectors: Decodable {
        struct Inputs: Decodable {
            let signingSeed: String
            let signingPublicKey: String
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
                let unpaddedHex: String
                let paddedHex: String
            }
            let frames: [FrameCase]
        }
        struct PaddingSection: Decodable {
            struct SizeEntry: Decodable {
                let inputLength: Int
                let targetLength: Int
            }
            struct PKCS7Sample: Decodable {
                let inputHex: String
                let targetLength: Int
                let paddedHex: String
            }
            let wireBlockSizes: [SizeEntry]
            let signingBlockSizes: [SizeEntry]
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

    private static func loadVectors() throws -> Vectors {
        guard FileManager.default.fileExists(atPath: vectorFileURL.path) else {
            throw MissingVectorFile(path: vectorFileURL.path)
        }
        return try JSONDecoder().decode(Vectors.self, from: try Data(contentsOf: vectorFileURL))
    }

    @Test func vectorFileLoadsAndSigningKeyMatchesSeed() throws {
        let vectors = try Self.loadVectors()
        #expect(vectors.schemaVersion == 1)
        let seed = try #require(Data(hexString: vectors.inputs.signingSeed))
        let expectedPub = try #require(Data(hexString: vectors.inputs.signingPublicKey))
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        #expect(key.publicKey.rawRepresentation == expectedPub)
    }

    @Test func binaryProtocolFramesEncodeAndDecodeByteExactly() throws {
        let vectors = try Self.loadVectors()
        for entry in vectors.binaryProtocol.frames {
            let senderID = try #require(Data(hexString: entry.senderID), "senderID for \(entry.name)")
            let recipientID = try entry.recipientID.map { try #require(Data(hexString: $0)) }
            let route: [Data]? = try entry.route.map { hops in
                try hops.map { try #require(Data(hexString: $0)) }
            }
            let payload = try #require(Data(hexString: entry.payloadHex), "payload for \(entry.name)")
            let signature = try entry.signatureHex.map { try #require(Data(hexString: $0)) }
            let expectedUnpadded = try #require(Data(hexString: entry.unpaddedHex))
            let expectedPadded = try #require(Data(hexString: entry.paddedHex))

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
            }
        }
    }

    @Test func paddingBlockRulesAndPKCS7MatchVectors() throws {
        let vectors = try Self.loadVectors()
        for entry in vectors.padding.wireBlockSizes {
            #expect(
                MessagePadding.optimalBlockSize(for: entry.inputLength) == entry.targetLength,
                "wireBlockSize(\(entry.inputLength))"
            )
        }
        for entry in vectors.padding.signingBlockSizes {
            #expect(
                MessagePadding.signingBlockSize(for: entry.inputLength) == entry.targetLength,
                "signingBlockSize(\(entry.inputLength))"
            )
        }
        for sample in vectors.padding.pkcs7Samples {
            let input = try #require(Data(hexString: sample.inputHex))
            let expected = try #require(Data(hexString: sample.paddedHex))
            let padded = MessagePadding.pad(input, toSize: sample.targetLength)
            #expect(padded == expected)
            #expect(MessagePadding.unpad(padded) == input)
        }
    }

    @Test func wirePayloadInteropPreservesForeignEncodingAcrossVerifyAndRelay() throws {
        let vectors = try Self.loadVectors()
        let publicKeyData = try #require(Data(hexString: vectors.inputs.signingPublicKey))
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)

        for entry in vectors.wirePayloadInterop.cases {
            let wireFrame = try #require(Data(hexString: entry.wireFrameHex), "wireFrame \(entry.name)")
            let expectedPreimage = try #require(Data(hexString: entry.signingPreimageHex), "preimage \(entry.name)")
            let expectedSignature = try #require(Data(hexString: entry.signatureHex), "signature \(entry.name)")
            let expectedRelayed = try #require(Data(hexString: entry.relayedWireFrameHex), "relayed \(entry.name)")
            let expectedPayload = Data(entry.payloadUTF8.utf8)
            let expectedSenderID = try #require(Data(hexString: entry.senderID))
            let expectedRecipientID = try entry.recipientID.map { try #require(Data(hexString: $0)) }
            let expectedRoute: [Data]? = try entry.route.map { hops in
                try hops.map { try #require(Data(hexString: $0)) }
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

            // Rebuilding from decoded fields without wirePayload re-runs local
            // compression and must diverge from the foreign encoder's preimage.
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
            #expect(rebuilt.toBinaryDataForSigning() != expectedPreimage, "rebuilt must diverge \(entry.name)")
            #expect(!rebuilt.signingPreimagesForVerification().contains {
                publicKey.isValidSignature(expectedSignature, for: $0)
            })
        }
    }

    @Test func peerIDAndCapabilitiesMatchVectors() throws {
        let vectors = try Self.loadVectors()

        let pubKey = try #require(Data(hexString: vectors.peerID.publicKeyHex))
        let peerID = PeerID(publicKey: pubKey)
        #expect(peerID.id == vectors.peerID.shortPeerID)
        #expect(peerID.routingData == Data(hexString: vectors.peerID.routingDataHex))
        #expect(Data(SHA256.hash(data: pubKey)).hexEncodedString() == vectors.peerID.fingerprintHex)

        for entry in vectors.peerCapabilities.cases {
            let expected = try #require(Data(hexString: entry.encodedHex), "caps \(entry.name)")
            let caps = PeerCapabilities(rawValue: entry.rawValue)
            #expect(caps.encoded() == expected, "encode caps \(entry.name)")
            #expect(PeerCapabilities(encoded: expected) == caps, "decode caps \(entry.name)")
        }
    }
}
