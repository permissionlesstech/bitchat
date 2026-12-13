//
// WireFormatAppVectorTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// Replays the application-layer wire-format golden vectors published in
/// `docs/wire-format-test-vectors.json` (the same single source of truth
/// verified by `WireFormatVectorTests` in `BitFoundationTests`).
struct WireFormatAppVectorTests {

    static let vectorFileURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Protocols
        .deletingLastPathComponent() // bitchatTests
        .deletingLastPathComponent() // repo root
        .appendingPathComponent("docs/wire-format-test-vectors.json")

    private struct MissingVectorFile: Error, CustomStringConvertible {
        let path: String
        var description: String {
            "docs/wire-format-test-vectors.json not found at \(path)."
        }
    }

    private struct Vectors: Decodable {
        struct AnnouncementSection: Decodable {
            struct Case: Decodable {
                let name: String
                let nickname: String
                let noisePublicKey: String
                let signingPublicKey: String
                let directNeighbors: [String]?
                let capabilitiesRawValue: UInt64?
                let bridgeGeohash: String?
                let encodedHex: String
            }
            let cases: [Case]
        }
        struct AuthenticatedPeerStateSection: Decodable {
            let capabilitiesRawValue: UInt64
            let signingPublicKey: String
            let encodedHex: String
        }
        struct PrivateMessageSection: Decodable {
            struct ExtendedCase: Decodable {
                let messageID: String
                let content: String
                let encodedHex: String
            }
            let messageID: String
            let content: String
            let encodedHex: String
            let extendedContent: ExtendedCase
        }
        struct NoisePayloadSection: Decodable {
            struct Case: Decodable {
                let name: String
                let typeByte: UInt8
                let bodyHex: String
                let encodedHex: String
            }
            let cases: [Case]
            let legacyPrivateFileAliasHex: String
        }
        struct FilePacketSection: Decodable {
            let fileName: String
            let fileSize: UInt64
            let mimeType: String
            let contentHex: String
            let encodedHex: String
        }
        struct FragmentationSection: Decodable {
            let fragmentIDHex: String
            let chunkSize: Int
            let originalType: UInt8
            let ttl: UInt8
            let timestampMillis: UInt64
            let senderID: String
            let innerPayloadHex: String
            let innerFrameHex: String
            let fragmentPayloadsHex: [String]
        }

        let announcementPacket: AnnouncementSection
        let authenticatedPeerStatePacket: AuthenticatedPeerStateSection
        let privateMessagePacket: PrivateMessageSection
        let noisePayload: NoisePayloadSection
        let filePacket: FilePacketSection
        let fragmentation: FragmentationSection
    }

    private static func loadVectors() throws -> Vectors {
        guard FileManager.default.fileExists(atPath: vectorFileURL.path) else {
            throw MissingVectorFile(path: vectorFileURL.path)
        }
        return try JSONDecoder().decode(Vectors.self, from: try Data(contentsOf: vectorFileURL))
    }

    @Test func announcementPacketsMatchVectors() throws {
        let vectors = try Self.loadVectors()
        for entry in vectors.announcementPacket.cases {
            let noiseKey = try #require(Data(hexString: entry.noisePublicKey))
            let signingKey = try #require(Data(hexString: entry.signingPublicKey))
            let neighbors: [Data]? = try entry.directNeighbors.map { list in
                try list.map { try #require(Data(hexString: $0)) }
            }
            let caps = entry.capabilitiesRawValue.map { PeerCapabilities(rawValue: $0) }
            let expected = try #require(Data(hexString: entry.encodedHex))

            let packet = AnnouncementPacket(
                nickname: entry.nickname,
                noisePublicKey: noiseKey,
                signingPublicKey: signingKey,
                directNeighbors: neighbors,
                capabilities: caps,
                bridgeGeohash: entry.bridgeGeohash
            )
            #expect(packet.encode() == expected, "encode \(entry.name)")

            let decoded = try #require(AnnouncementPacket.decode(from: expected), "decode \(entry.name)")
            #expect(decoded.nickname == entry.nickname)
            #expect(decoded.noisePublicKey == noiseKey)
            #expect(decoded.signingPublicKey == signingKey)
            #expect(decoded.directNeighbors == neighbors)
            #expect(decoded.capabilities == caps)
            #expect(decoded.bridgeGeohash == entry.bridgeGeohash)
        }
    }

    @Test func authenticatedPeerStatePacketMatchesVector() throws {
        let vectors = try Self.loadVectors()
        let section = vectors.authenticatedPeerStatePacket
        let signingKey = try #require(Data(hexString: section.signingPublicKey))
        let expected = try #require(Data(hexString: section.encodedHex))
        let caps = PeerCapabilities(rawValue: section.capabilitiesRawValue)

        let packet = AuthenticatedPeerStatePacket(capabilities: caps, signingPublicKey: signingKey)
        #expect(packet.encode() == expected)
        #expect(AuthenticatedPeerStatePacket.decode(from: expected) == packet)
    }

    @Test func privateMessagePacketMatchesVector() throws {
        let vectors = try Self.loadVectors()
        let section = vectors.privateMessagePacket
        let expected = try #require(Data(hexString: section.encodedHex))

        let packet = PrivateMessagePacket(messageID: section.messageID, content: section.content)
        #expect(packet.encode() == expected)

        let decoded = try #require(PrivateMessagePacket.decode(from: expected))
        #expect(decoded.messageID == section.messageID)
        #expect(decoded.content == section.content)

        let ext = section.extendedContent
        let expectedExtended = try #require(Data(hexString: ext.encodedHex))
        #expect(!PrivateMessagePacket.contentFitsOnWire(ext.content))
        #expect(PrivateMessagePacket.allowsExtendedEncodingOverNostr(ext.content))
        #expect(PrivateMessagePacket.contentFitsOnNostrWire(ext.content))
        #expect(EncryptedRemoteMedia.parseMarker(from: ext.content) != nil)

        let extendedPacket = PrivateMessagePacket(messageID: ext.messageID, content: ext.content)
        #expect(extendedPacket.encode() == nil)
        #expect(extendedPacket.encode(allowExtendedContent: true) == expectedExtended)

        let decodedExtended = try #require(PrivateMessagePacket.decode(from: expectedExtended))
        #expect(decodedExtended.messageID == ext.messageID)
        #expect(decodedExtended.content == ext.content)
    }

    @Test func noisePayloadsMatchVectors() throws {
        let vectors = try Self.loadVectors()
        for entry in vectors.noisePayload.cases {
            let type = try #require(NoisePayloadType(rawValue: entry.typeByte), "type \(entry.name)")
            let body = try #require(Data(hexString: entry.bodyHex))
            let expected = try #require(Data(hexString: entry.encodedHex))

            let payload = NoisePayload(type: type, data: body)
            #expect(payload.encode() == expected, "encode \(entry.name)")

            let decoded = try #require(NoisePayload.decode(expected), "decode \(entry.name)")
            #expect(decoded.type == type)
            #expect(decoded.data == body)
        }

        let legacyAlias = try #require(Data(hexString: vectors.noisePayload.legacyPrivateFileAliasHex))
        let decodedAlias = try #require(NoisePayload.decode(legacyAlias))
        #expect(decodedAlias.type == .privateFile)
        #expect(decodedAlias.data == Data([0xDE, 0xAD, 0xBE, 0xEF]))
    }

    @Test func filePacketMatchesVector() throws {
        let vectors = try Self.loadVectors()
        let section = vectors.filePacket
        let content = try #require(Data(hexString: section.contentHex))
        let expected = try #require(Data(hexString: section.encodedHex))

        let packet = BitchatFilePacket(
            fileName: section.fileName,
            fileSize: section.fileSize,
            mimeType: section.mimeType,
            content: content
        )
        #expect(packet.encode() == expected)

        let decoded = try #require(BitchatFilePacket.decode(expected))
        #expect(decoded.fileName == section.fileName)
        #expect(decoded.fileSize == section.fileSize)
        #expect(decoded.mimeType == section.mimeType)
        #expect(decoded.content == content)
    }

    @Test func fragmentationPlanAndReassemblyMatchVectors() throws {
        let vectors = try Self.loadVectors()
        let section = vectors.fragmentation
        let senderID = try #require(Data(hexString: section.senderID))
        let innerPayload = try #require(Data(hexString: section.innerPayloadHex))
        let expectedInnerFrame = try #require(Data(hexString: section.innerFrameHex))
        let fragmentID = try #require(Data(hexString: section.fragmentIDHex))
        let expectedPayloads = try section.fragmentPayloadsHex.map { try #require(Data(hexString: $0)) }

        let innerPacket = BitchatPacket(
            type: section.originalType,
            senderID: senderID,
            recipientID: nil,
            timestamp: section.timestampMillis,
            payload: innerPayload,
            signature: nil,
            ttl: section.ttl,
            version: 1
        )
        #expect(innerPacket.toBinaryData(padding: false) == expectedInnerFrame)

        let plan = try #require(BLEOutboundFragmentPlanner.makePlan(
            packet: innerPacket,
            pad: false,
            maxChunk: section.chunkSize,
            directedPeer: nil,
            defaultChunkSize: section.chunkSize,
            bleMaxMTU: 512,
            fragmentID: fragmentID
        ))
        #expect(plan.fragmentPackets.map(\.payload) == expectedPayloads)

        var buffer = BLEFragmentAssemblyBuffer()
        var reassembled: Data?
        let now = Date(timeIntervalSince1970: 1_000)
        for fragment in plan.fragmentPackets {
            let header = try #require(BLEFragmentHeader(packet: fragment))
            switch buffer.append(header, maxInFlightAssemblies: 8, now: now) {
            case .stored:
                break
            case .complete(_, let data, _):
                reassembled = data
            case .oversized, .mismatched:
                Issue.record("Unexpected fragment assembly rejection")
            }
        }
        #expect(reassembled == expectedInnerFrame)
    }
}
