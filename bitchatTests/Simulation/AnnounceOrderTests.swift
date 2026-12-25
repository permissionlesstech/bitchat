import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// A peer's newer announce must stay in force when an older one arrives after
/// it, for example in a sync reply (#1834). Based on the reproduction there.
@Suite(.serialized)
struct AnnounceOrderTests {
    private struct Scenario {
        let bobID: PeerID
        let daveID: PeerID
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
            let edge = MeshTopologyEdge(bobID.toShort(), daveID.toShort())
            return xavier.service.currentMeshTopology()?.edges.contains(edge) ?? false
        }
    }

    /// Advances simulated time until a round brings no new frames.
    private static func settle(_ mesh: SimulatedMesh) {
        var settled = mesh.deliveredFrameCount
        for _ in 0..<20 {
            mesh.advanceTime(by: 2)
            let now = mesh.deliveredFrameCount
            if now == settled { break }
            settled = now
        }
    }

    private static func lastAnnounce(from index: Int, in mesh: SimulatedMesh, nickname: String, neighbors: Int) -> BitchatPacket? {
        mesh.emittedPackets(from: index).last {
            guard $0.type == MessageType.announce.rawValue, !$0.isRSR,
                  let announce = AnnouncementPacket.decode(from: $0.payload) else { return false }
            return announce.nickname == nickname && (announce.directNeighbors ?? []).count == neighbors
        }
    }

    /// bob announces as "bob" with one neighbor, then as "bobby" with a second
    /// neighbor, dave. xavier has no link yet, so it has seen neither.
    private static func makeScenario() throws -> Scenario {
        let mesh = SimulatedMesh()
        let bob = mesh.addNode(nickname: "bob")
        mesh.addNode(nickname: "carol")
        let dave = mesh.addNode(nickname: "dave")
        let xavier = mesh.addNode(nickname: "xavier")

        mesh.connect(0, 1)
        mesh.announceAll()
        settle(mesh)
        bob.service._test_resetAnnounceThrottle()
        mesh.forceAnnounce(from: 0)
        settle(mesh)
        let older = try #require(lastAnnounce(from: 0, in: mesh, nickname: "bob", neighbors: 1))

        mesh.connect(0, 2)
        mesh.announceAll()
        settle(mesh)
        Thread.sleep(forTimeInterval: 0.01) // distinct millisecond timestamps
        bob.service._test_resetAnnounceThrottle()
        bob.service.setNickname("bobby")
        mesh.pump()
        settle(mesh)
        let newer = try #require(lastAnnounce(from: 0, in: mesh, nickname: "bobby", neighbors: 2))
        try #require(older.timestamp < newer.timestamp)

        return Scenario(
            bobID: bob.service.myPeerID,
            daveID: dave.service.myPeerID,
            xavier: xavier,
            older: older,
            newer: newer,
            link: .central(mesh.linkUUID(from: 0, at: 3))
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
