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

    private static let vectorFileURL: URL = {
        if let override = ProcessInfo.processInfo.environment["BITCHAT_WIRE_VECTORS_PATH"],
           !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Protocols
            .deletingLastPathComponent() // bitchatTests
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("docs/wire-format-test-vectors.json")
    }()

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
            let messageID: String
            let content: String
            let encodedHex: String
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
            let legacyPrivateFileBodyHex: String
            let legacyPrivateFileCanonicalHex: String
            let legacyPrivateFileCanonicalTypeByte: UInt8
        }
        struct FilePacketSection: Decodable {
            let fileName: String
            let fileSize: UInt64
            let mimeType: String
            let contentHex: String
            let encodedHex: String
        }
        struct FragmentationSection: Decodable {
            struct RoutedV2Case: Decodable {
                let fragmentIDHex: String
                let chunkSize: Int
                let originalType: UInt8
                let ttl: UInt8
                let timestampMillis: UInt64
                let senderID: String
                let recipientID: String
                let directedNextHopID: String
                let route: [String]
                let innerPayloadHex: String
                let innerFrameHex: String
                let fragmentPayloadsHex: [String]
                let fragmentFramesHex: [String]
            }
            let fragmentIDHex: String
            let chunkSize: Int
            let originalType: UInt8
            let ttl: UInt8
            let timestampMillis: UInt64
            let senderID: String
            let innerPayloadHex: String
            let innerFrameHex: String
            let fragmentPayloadsHex: [String]
            let fragmentFramesHex: [String]
            let routedV2: RoutedV2Case
        }

        let schemaVersion: Int
        let announcementPacket: AnnouncementSection
        let authenticatedPeerStatePacket: AuthenticatedPeerStateSection
        let privateMessagePacket: PrivateMessageSection
        let noisePayload: NoisePayloadSection
        let filePacket: FilePacketSection
        let fragmentation: FragmentationSection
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

    @Test func announcementPacketsMatchVectors() throws {
        #expect(vectors.schemaVersion == 1)
        for entry in vectors.announcementPacket.cases {
            let noiseKey = try Self.hex(entry.noisePublicKey)
            let signingKey = try Self.hex(entry.signingPublicKey)
            let neighbors: [Data]? = try entry.directNeighbors.map { list in
                try list.map { try Self.hex($0) }
            }
            let caps = entry.capabilitiesRawValue.map(PeerCapabilities.init(rawValue:))
            let expected = try Self.hex(entry.encodedHex)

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
        let section = vectors.authenticatedPeerStatePacket
        let signingKey = try Self.hex(section.signingPublicKey)
        let expected = try Self.hex(section.encodedHex)
        let caps = PeerCapabilities(rawValue: section.capabilitiesRawValue)

        let packet = AuthenticatedPeerStatePacket(capabilities: caps, signingPublicKey: signingKey)
        #expect(packet.encode() == expected)
        #expect(AuthenticatedPeerStatePacket.decode(from: expected) == packet)
    }

    @Test func privateMessagePacketMatchesVector() throws {
        let section = vectors.privateMessagePacket
        let expected = try Self.hex(section.encodedHex)

        let packet = PrivateMessagePacket(messageID: section.messageID, content: section.content)
        #expect(packet.encode() == expected)

        let decoded = try #require(PrivateMessagePacket.decode(from: expected))
        #expect(decoded.messageID == section.messageID)
        #expect(decoded.content == section.content)
    }

    @Test func noisePayloadsMatchVectors() throws {
        for entry in vectors.noisePayload.cases {
            let type = try #require(NoisePayloadType(rawValue: entry.typeByte), "type \(entry.name)")
            let body = try Self.hex(entry.bodyHex)
            let expected = try Self.hex(entry.encodedHex)

            let payload = NoisePayload(type: type, data: body)
            #expect(payload.encode() == expected, "encode \(entry.name)")

            let decoded = try #require(NoisePayload.decode(expected), "decode \(entry.name)")
            #expect(decoded.type == type)
            #expect(decoded.data == body)
        }

        #expect(NoisePayloadType(rawValue: 0x09) == nil)
        let legacyAlias = try Self.hex(vectors.noisePayload.legacyPrivateFileAliasHex)
        let expectedAliasBody = try Self.hex(vectors.noisePayload.legacyPrivateFileBodyHex)
        let expectedCanonical = try Self.hex(vectors.noisePayload.legacyPrivateFileCanonicalHex)
        let expectedCanonicalType = try #require(
            NoisePayloadType(rawValue: vectors.noisePayload.legacyPrivateFileCanonicalTypeByte)
        )
        let decodedAlias = try #require(NoisePayload.decode(legacyAlias))
        #expect(decodedAlias.type == .privateFile)
        #expect(decodedAlias.type == expectedCanonicalType)
        #expect(decodedAlias.data == expectedAliasBody)
        #expect(decodedAlias.encode() == expectedCanonical)
    }

    @Test func filePacketMatchesVector() throws {
        let section = vectors.filePacket
        let content = try Self.hex(section.contentHex)
        let expected = try Self.hex(section.encodedHex)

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
        let section = vectors.fragmentation
        try Self.verifyFragmentationCase(
            version: 1,
            originalType: section.originalType,
            ttl: section.ttl,
            timestampMillis: section.timestampMillis,
            senderID: try Self.hex(section.senderID),
            recipientID: nil,
            directedPeer: nil,
            route: nil,
            innerPayload: try Self.hex(section.innerPayloadHex),
            expectedInnerFrame: try Self.hex(section.innerFrameHex),
            fragmentID: try Self.hex(section.fragmentIDHex),
            chunkSize: section.chunkSize,
            expectedPayloads: try section.fragmentPayloadsHex.map { try Self.hex($0) },
            expectedOuterFrames: try section.fragmentFramesHex.map { try Self.hex($0) }
        )

        // SOURCE_ROUTING.md §5: source-routed packets fragment into v2 outer
        // frames carrying the parent route and final recipientID even when
        // directedPeer names an intermediate next-hop relay.
        let routed = section.routedV2
        try Self.verifyFragmentationCase(
            version: 2,
            originalType: routed.originalType,
            ttl: routed.ttl,
            timestampMillis: routed.timestampMillis,
            senderID: try Self.hex(routed.senderID),
            recipientID: try Self.hex(routed.recipientID),
            directedPeer: PeerID(str: routed.directedNextHopID),
            route: try routed.route.map { try Self.hex($0) },
            innerPayload: try Self.hex(routed.innerPayloadHex),
            expectedInnerFrame: try Self.hex(routed.innerFrameHex),
            fragmentID: try Self.hex(routed.fragmentIDHex),
            chunkSize: routed.chunkSize,
            expectedPayloads: try routed.fragmentPayloadsHex.map { try Self.hex($0) },
            expectedOuterFrames: try routed.fragmentFramesHex.map { try Self.hex($0) }
        )
    }

    private static func verifyFragmentationCase(
        version: UInt8,
        originalType: UInt8,
        ttl: UInt8,
        timestampMillis: UInt64,
        senderID: Data,
        recipientID: Data?,
        directedPeer: PeerID?,
        route: [Data]?,
        innerPayload: Data,
        expectedInnerFrame: Data,
        fragmentID: Data,
        chunkSize: Int,
        expectedPayloads: [Data],
        expectedOuterFrames: [Data]
    ) throws {
        let innerPacket = BitchatPacket(
            type: originalType,
            senderID: senderID,
            recipientID: recipientID,
            timestamp: timestampMillis,
            payload: innerPayload,
            signature: nil,
            ttl: ttl,
            version: version,
            route: route
        )
        #expect(innerPacket.toBinaryData(padding: false) == expectedInnerFrame)

        let plan = try #require(BLEOutboundFragmentPlanner.makePlan(
            packet: innerPacket,
            pad: false,
            maxChunk: chunkSize,
            directedPeer: directedPeer,
            defaultChunkSize: chunkSize,
            bleMaxMTU: 512,
            fragmentID: fragmentID
        ))
        #expect(plan.fragmentVersion == version)
        #expect(plan.fragmentPackets.map(\.payload) == expectedPayloads)
        #expect(plan.fragmentPackets.compactMap { $0.toBinaryData(padding: false) } == expectedOuterFrames)

        // Decode the golden outer wire frames directly (rather than passing the
        // local planner's in-memory structs) so MessageType.fragment (0x20),
        // version, TTL, recipientID, and route inheritance are pinned on decode.
        var buffer = BLEFragmentAssemblyBuffer()
        var reassembled: Data?
        let now = Date(timeIntervalSince1970: 1_000)
        for outerFrame in expectedOuterFrames {
            let decodedFragment = try #require(BinaryProtocol.decode(outerFrame))
            #expect(decodedFragment.version == version)
            #expect(decodedFragment.type == MessageType.fragment.rawValue)
            #expect(decodedFragment.ttl == ttl)
            #expect(decodedFragment.timestamp == timestampMillis)
            #expect(decodedFragment.senderID == senderID)
            #expect(decodedFragment.recipientID == recipientID)
            #expect(decodedFragment.route == route)
            #expect(decodedFragment.signature == nil)

            let header = try #require(BLEFragmentHeader(packet: decodedFragment))
            switch buffer.append(header, maxInFlightAssemblies: 8, now: now) {
            case .stored:
                break
            case .complete(_, let data, _):
                reassembled = data
            case .oversized, .mismatched:
                Issue.record("Unexpected fragment assembly rejection")
            }
        }
        let reassembledFrame = try #require(reassembled)
        #expect(reassembledFrame == expectedInnerFrame)
        let decodedInner = try #require(BinaryProtocol.decode(reassembledFrame))
        #expect(decodedInner.version == version)
        #expect(decodedInner.type == originalType)
        #expect(decodedInner.recipientID == recipientID)
        #expect(decodedInner.route == route)
        #expect(decodedInner.payload == innerPayload)
    }
}
