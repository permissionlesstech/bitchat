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
        struct TriBandRadioSection: Decodable {
            struct UWBHandshakeVector: Decodable {
                let version: UInt8
                let purposeByte: UInt8
                let discoveryTokenHex: String
                let challengeNonceHex: String
                let groupIDHex: String
                let timestampMillis: UInt64
                let encodedHex: String
            }
            struct WiFiBulkOfferVector: Decodable {
                let version: UInt8
                let transferID: String
                let serviceToken: String
                let port: UInt16
                let transportKindByte: UInt8
                let payloadSize: UInt32
                let payloadSHA256Hex: String
                let transferKeyHex: String
                let filenameHint: String
                let encodedHex: String
            }
            struct WiFiBulkAcceptVector: Decodable {
                let name: String
                let version: UInt8
                let transferID: String
                let accepted: Bool
                let selectedTransportKindByte: UInt8?
                let declineReasonByte: UInt8?
                let encodedHex: String
            }
            struct LoRaChunkFrameVector: Decodable {
                let isCompressed: Bool
                let packetID: UInt32
                let chunkIndex: UInt8
                let chunkTotal: UInt8
                let crc16: UInt16
                let payloadHex: String
                let encodedHex: String
            }

            let uwbHandshake: UWBHandshakeVector
            let wifiBulkOffer: WiFiBulkOfferVector
            let wifiBulkAcceptCases: [WiFiBulkAcceptVector]
            let loraChunkFrame: LoRaChunkFrameVector
        }

        let announcementPacket: AnnouncementSection
        let authenticatedPeerStatePacket: AuthenticatedPeerStateSection
        let privateMessagePacket: PrivateMessageSection
        let noisePayload: NoisePayloadSection
        let filePacket: FilePacketSection
        let fragmentation: FragmentationSection
        let triBandRadio: TriBandRadioSection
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

    @Test func triBandRadioPayloadsAndLoRaChunkFrameMatchVectors() throws {
        let vectors = try Self.loadVectors().triBandRadio

        // 1. UWBHandshakePayload (0x23)
        let uwbVec = vectors.uwbHandshake
        let uwbPurpose = try #require(UWBRangingPurpose(rawValue: uwbVec.purposeByte))
        let uwbToken = try #require(Data(hexString: uwbVec.discoveryTokenHex))
        let uwbNonce = try #require(Data(hexString: uwbVec.challengeNonceHex))
        let uwbGroup = try #require(Data(hexString: uwbVec.groupIDHex))
        let uwbExpected = try #require(Data(hexString: uwbVec.encodedHex))
        let uwbPayload = try #require(UWBHandshakePayload(
            version: uwbVec.version,
            purpose: uwbPurpose,
            discoveryTokenData: uwbToken,
            challengeNonce: uwbNonce,
            groupID: uwbGroup,
            timestampMs: uwbVec.timestampMillis
        ))
        #expect(uwbPayload.encode() == uwbExpected)
        #expect(UWBHandshakePayload.decode(uwbExpected) == uwbPayload)

        // 2. WiFiBulkOfferPayload (0x24)
        let offerVec = vectors.wifiBulkOffer
        let offerKind = try #require(WiFiBulkTransportKind(rawValue: offerVec.transportKindByte))
        let offerSHA = try #require(Data(hexString: offerVec.payloadSHA256Hex))
        let offerKey = try #require(Data(hexString: offerVec.transferKeyHex))
        let offerExpected = try #require(Data(hexString: offerVec.encodedHex))
        let offerPayload = try #require(WiFiBulkOfferPayload(
            version: offerVec.version,
            transferID: offerVec.transferID,
            serviceToken: offerVec.serviceToken,
            port: offerVec.port,
            transportKind: offerKind,
            payloadSize: offerVec.payloadSize,
            payloadSHA256: offerSHA,
            transferKey: offerKey,
            filenameHint: offerVec.filenameHint
        ))
        #expect(offerPayload.encode() == offerExpected)
        #expect(WiFiBulkOfferPayload.decode(offerExpected) == offerPayload)

        // 3. WiFiBulkAcceptPayload (0x25)
        for acceptVec in vectors.wifiBulkAcceptCases {
            let selectedKind = try acceptVec.selectedTransportKindByte.map {
                try #require(WiFiBulkTransportKind(rawValue: $0))
            }
            let declineReason = try acceptVec.declineReasonByte.map {
                try #require(WiFiBulkDeclineReason(rawValue: $0))
            }
            let acceptExpected = try #require(Data(hexString: acceptVec.encodedHex))
            let acceptPayload = try #require(WiFiBulkAcceptPayload(
                version: acceptVec.version,
                transferID: acceptVec.transferID,
                accepted: acceptVec.accepted,
                selectedTransportKind: selectedKind,
                declineReason: declineReason
            ))
            #expect(acceptPayload.encode() == acceptExpected, "encode \(acceptVec.name)")
            #expect(WiFiBulkAcceptPayload.decode(acceptExpected) == acceptPayload, "decode \(acceptVec.name)")
        }

        // 4. LoRaChunkFrame ("BC" v1 envelope + CRC-16/CCITT-FALSE)
        let loraVec = vectors.loraChunkFrame
        let loraPayload = try #require(Data(hexString: loraVec.payloadHex))
        let loraExpected = try #require(Data(hexString: loraVec.encodedHex))
        let loraFrame = LoRaChunkFrame(
            isCompressed: loraVec.isCompressed,
            packetID: loraVec.packetID,
            chunkIndex: loraVec.chunkIndex,
            chunkTotal: loraVec.chunkTotal,
            payload: loraPayload
        )
        #expect(loraFrame.encode() == loraExpected)
        let decodedLoRa = try #require(LoRaChunkFrame.decode(loraExpected))
        #expect(decodedLoRa == loraFrame)
        let crcSlice = loraExpected[loraExpected.index(loraExpected.startIndex, offsetBy: 9)..<loraExpected.index(loraExpected.startIndex, offsetBy: 11)]
        #expect(crcSlice.readBigEndian(UInt16.self) == loraVec.crc16)
    }
}
