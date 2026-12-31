import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// A peer's newer announce must stay in force when an older one arrives after
/// it, for example in a sync reply (#1834). Based on the reproduction there.
@Suite(.serialized)
struct AnnounceOrderTests {
    private static let carol = PeerID(str: "ca401ca401ca401c")
    private static let dave = PeerID(str: "da4eda4eda4eda4e")

    private struct Scenario {
        let bobID: PeerID
        let xavier: SimulatedMesh.Node
        let older: BitchatPacket
        let newer: BitchatPacket
        let link: BLEIngressLinkID

        func ingest(_ packet: BitchatPacket) {
            xavier.service._test_ingestFrame(packet, link: link)
            xavier.service._test_fenceEngine()
        }

        var nickname: String? {
            xavier.service.currentPeerSnapshots().first { $0.peerID == bobID }?.nickname
        }

        var hasDaveEdge: Bool {
            let edge = MeshTopologyEdge(bobID.toShort(), AnnounceOrderTests.dave)
            return xavier.service.currentMeshTopology()?.edges.contains(edge) ?? false
        }
    }

    /// An announce signed by `node`, as its own engine would send it.
    private static func announce(
        from node: SimulatedMesh.Node,
        nickname: String,
        neighbors: [PeerID],
        timestamp: UInt64
    ) throws -> BitchatPacket {
        let payload = try #require(AnnouncementPacket(
            nickname: nickname,
            noisePublicKey: node.service.noiseStaticPublicKeyData(),
            signingPublicKey: node.service.noiseSigningPublicKeyData(),
            directNeighbors: neighbors.compactMap(\.routingData)
        ).encode())
        let packet = node.service.signPacketForBroadcast(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: node.service.myPeerIDData,
            recipientID: nil,
            timestamp: timestamp,
            payload: payload,
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        ))
        try #require(packet.signature != nil)
        return packet
    }

    /// bob announces as "bob" with one neighbor, then a millisecond later as
    /// "bobby" with a second neighbor, dave. xavier has seen neither.
    private static func makeScenario() throws -> Scenario {
        let mesh = SimulatedMesh()
        let bob = mesh.addNode(nickname: "bob")
        let xavier = mesh.addNode(nickname: "xavier")
        let now = UInt64(Date().timeIntervalSince1970 * 1000)

        return Scenario(
            bobID: bob.service.myPeerID,
            xavier: xavier,
            older: try announce(from: bob, nickname: "bob", neighbors: [carol], timestamp: now - 1),
            newer: try announce(from: bob, nickname: "bobby", neighbors: [carol, dave], timestamp: now),
            link: .central(mesh.linkUUID(from: 0, at: 1))
        )
    }

    @Test func olderAnnounceKeepsTheNewerNicknameAndNeighbors() throws {
        let scenario = try Self.makeScenario()
        scenario.ingest(scenario.newer)
        try #require(scenario.nickname == "bobby")
        try #require(scenario.hasDaveEdge)

        scenario.ingest(scenario.older)

        #expect(scenario.nickname == "bobby")
        #expect(scenario.hasDaveEdge)
    }

    @Test func newerAnnounceStillReplacesTheOlderOne() throws {
        let scenario = try Self.makeScenario()
        scenario.ingest(scenario.older)
        try #require(scenario.nickname == "bob")
        try #require(!scenario.hasDaveEdge)

        scenario.ingest(scenario.newer)

        #expect(scenario.nickname == "bobby")
        #expect(scenario.hasDaveEdge)
    }
}
