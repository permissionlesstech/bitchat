import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct MeshDeliverySimTests {
    private func text(_ string: String) -> Data { Data(string.utf8) }

    private func packet(from sender: UInt8, ttl: UInt8, body: String, timestamp: UInt64 = 1) -> BitchatPacket {
        MeshDeliverySim.packet(from: sender, ttl: ttl, payload: text(body), timestamp: timestamp)
    }

    @Test func aSingleNodeKeepsItsOwnBroadcast() {
        var sim = MeshDeliverySim(links: [("solo", "solo")])
        // A self-link is ignored, so the node is absent until a real edge exists.
        sim = MeshDeliverySim(links: [("solo", "peer")])
        let message = packet(from: 1, ttl: 1, body: "hello")
        sim.broadcast(message, from: "solo")
        let local = sim.delivered(to: "solo")
        #expect(local.count == 1)
        #expect(local[0].hops == 0)
        #expect(local[0].packet.ttl == 1)
        #expect(local[0].packet.payload == text("hello"))
    }

    @Test func aDirectNeighborReceivesTheOriginTtl() {
        var sim = MeshDeliverySim(links: [("a", "b")])
        sim.broadcast(packet(from: 1, ttl: 4, body: "ping"), from: "a")
        let far = sim.delivered(to: "b")
        #expect(far.count == 1)
        #expect(far[0].hops == 1)
        #expect(far[0].packet.ttl == 4)
        #expect(far[0].packet.payload == text("ping"))
        #expect(sim.forwarded == 1)
        #expect(sim.duplicateDrops == 0)
    }

    @Test func ttlZeroStaysOnTheOrigin() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 4))
        sim.broadcast(packet(from: 2, ttl: 0, body: "local"), from: "n0")
        #expect(sim.delivered(to: "n0").count == 1)
        #expect(sim.delivered(to: "n1").isEmpty)
        #expect(sim.delivered(to: "n2").isEmpty)
        #expect(sim.delivered(to: "n3").isEmpty)
        #expect(sim.ttlDrops == 1)
        #expect(sim.forwarded == 0)
    }

    @Test func ttlOneReachesOnlyTheNextHop() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 5))
        sim.broadcast(packet(from: 3, ttl: 1, body: "one"), from: "n0")
        #expect(sim.delivered(to: "n1").count == 1)
        #expect(sim.delivered(to: "n1")[0].packet.ttl == 1)
        #expect(sim.delivered(to: "n2").isEmpty)
        #expect(sim.ttlDrops == 1)
    }

    @Test func aLinePreservesHopCounts() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 6))
        sim.broadcast(packet(from: 4, ttl: 8, body: "line"), from: "n0")
        for index in 0..<6 {
            let delivery = sim.delivered(to: "n\(index)")
            #expect(delivery.count == 1)
            #expect(delivery[0].hops == index)
            #expect(delivery[0].packet.ttl == (index == 0 ? 8 : 8 - UInt8(index - 1)))
            #expect(delivery[0].packet.payload == text("line"))
        }
        #expect(sim.duplicateDrops == 0)
    }

    @Test func aDiamondDeliversOnceOnTheShortestPath() {
        var sim = MeshDeliverySim(links: [
            ("a", "b"), ("a", "c"), ("b", "d"), ("c", "d")
        ])
        sim.broadcast(packet(from: 5, ttl: 6, body: "diamond"), from: "a")
        let atD = sim.delivered(to: "d")
        #expect(atD.count == 1)
        #expect(atD[0].hops == 2)
        #expect(atD[0].packet.ttl == 5)
        #expect(sim.duplicateDrops == 1)
        #expect(sim.delivered(to: "b").count == 1)
        #expect(sim.delivered(to: "c").count == 1)
    }

    @Test func blockingOneArmStillUsesTheOther() {
        var sim = MeshDeliverySim(links: [
            ("a", "b"), ("a", "c"), ("b", "d"), ("c", "d")
        ])
        sim.block("b", "d")
        sim.broadcast(packet(from: 6, ttl: 6, body: "detour"), from: "a")
        let atD = sim.delivered(to: "d")
        #expect(atD.count == 1)
        #expect(atD[0].hops == 2)
        #expect(sim.duplicateDrops == 0)
    }

    @Test func blockingBothArmsIsolatesTheFarNode() {
        var sim = MeshDeliverySim(links: [
            ("a", "b"), ("a", "c"), ("b", "d"), ("c", "d")
        ])
        sim.block("b", "d")
        sim.block("c", "d")
        sim.broadcast(packet(from: 7, ttl: 6, body: "cut"), from: "a")
        #expect(sim.delivered(to: "d").isEmpty)
        #expect(sim.delivered(to: "b").count == 1)
        sim.unblock("c", "d")
        sim.broadcast(packet(from: 7, ttl: 6, body: "cut", timestamp: 2), from: "a")
        #expect(sim.delivered(to: "d").count == 1)
        #expect(sim.delivered(to: "d")[0].packet.timestamp == 2)
    }

    @Test func theSamePacketBroadcastTwiceIsDeduped() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let message = packet(from: 8, ttl: 4, body: "once")
        sim.broadcast(message, from: "n0")
        sim.broadcast(message, from: "n0")
        #expect(sim.delivered(to: "n2").count == 1)
        #expect(sim.duplicateDrops >= 1)
    }

    @Test func aDifferentTimestampIsADifferentPacket() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        sim.broadcast(packet(from: 8, ttl: 4, body: "once", timestamp: 1), from: "n0")
        sim.broadcast(packet(from: 8, ttl: 4, body: "once", timestamp: 2), from: "n0")
        #expect(sim.delivered(to: "n2").count == 2)
    }

    @Test func aRingReachesTheFarSideInTheShorterDirection() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.ring(length: 6))
        sim.broadcast(packet(from: 9, ttl: 5, body: "ring"), from: "r0")
        let opposite = sim.delivered(to: "r3")
        #expect(opposite.count == 1)
        #expect(opposite[0].hops == 3)
        #expect(sim.duplicateDrops >= 1)
    }

    @Test func aGridReachesTheOppositeCorner() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.grid(width: 3, height: 3))
        sim.broadcast(packet(from: 10, ttl: 8, body: "grid"), from: "g0x0")
        let corner = sim.delivered(to: "g2x2")
        #expect(corner.count == 1)
        #expect(corner[0].hops == 4)
        for node in sim.nodes {
            #expect(sim.delivered(to: node).count == 1, node)
        }
    }

    @Test func versionRouteAndSignatureSurviveTheCodecOnEachHop() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let route = [Data(repeating: 0x22, count: 8), Data(repeating: 0x33, count: 8)]
        let signature = Data(repeating: 0xAB, count: 64)
        let message = MeshDeliverySim.packet(
            from: 11,
            ttl: 4,
            payload: text("signed"),
            version: 2,
            route: route,
            signature: signature,
            isRSR: true
        )
        sim.broadcast(message, from: "n0")
        let far = sim.delivered(to: "n2")[0].packet
        #expect(far.version == 2)
        #expect(far.route == route)
        #expect(far.signature == signature)
        #expect(far.isRSR)
        #expect(far.ttl == 3)
    }

    @Test func aDirectedRecipientIsPreserved() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let recipient = Data(repeating: 0x44, count: 8)
        let message = MeshDeliverySim.packet(from: 12, ttl: 3, payload: text("dm"), recipient: recipient)
        sim.broadcast(message, from: "n0")
        #expect(sim.delivered(to: "n2")[0].packet.recipientID == recipient)
    }

    @Test func anUndecodableFrameIsDropped() {
        var sim = MeshDeliverySim(links: [("a", "b")])
        sim.inject(Data([0x00, 0x01, 0x02]), at: "a")
        #expect(sim.decodeDrops == 1)
        #expect(sim.delivered(to: "a").isEmpty)
        #expect(sim.delivered(to: "b").isEmpty)
    }

    @Test func aRealFrameInjectedAtTheEdgeStillFloods() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        let message = packet(from: 13, ttl: 2, body: "injected")
        let frame = message.toBinaryData(padding: false)!
        sim.inject(frame, at: "n0")
        #expect(sim.delivered(to: "n1").count == 1)
        #expect(sim.delivered(to: "n1")[0].packet.payload == text("injected"))
        #expect(sim.delivered(to: "n2").isEmpty)
    }

    @Test func payloadsOfManyLengthsRoundTripAcrossTwoHops() {
        var sim = MeshDeliverySim(links: MeshDeliverySim.line(length: 3))
        for size in [0, 1, 2, 15, 16, 31, 32, 64, 200, 500] {
            let body = Data(repeating: UInt8(size & 0xFF), count: size)
            let message = MeshDeliverySim.packet(from: 14, ttl: 3, payload: body, timestamp: UInt64(size + 1))
            sim.broadcast(message, from: "n0")
        }
        let delivered = sim.delivered(to: "n2")
        #expect(delivered.count == 10)
        #expect(delivered.map(\.packet.payload.count) == [0, 1, 2, 15, 16, 31, 32, 64, 200, 500])
    }

    @Test func aStarReachesEveryLeafInOneHop() {
        let leaves = ["b", "c", "d", "e", "f"]
        var sim = MeshDeliverySim(links: leaves.map { ("hub", $0) })
        sim.broadcast(packet(from: 15, ttl: 2, body: "hub"), from: "hub")
        for leaf in leaves {
            let delivery = sim.delivered(to: leaf)
            #expect(delivery.count == 1)
            #expect(delivery[0].hops == 1)
            #expect(delivery[0].packet.ttl == 2)
        }
        #expect(sim.duplicateDrops == 0)
    }

    @Test func leavesDoNotForwardBackIntoEachOtherWithoutEdges() {
        let leaves = ["b", "c", "d"]
        var sim = MeshDeliverySim(links: leaves.map { ("hub", $0) })
        sim.broadcast(packet(from: 16, ttl: 1, body: "edge"), from: "b")
        #expect(sim.delivered(to: "hub").count == 1)
        #expect(sim.delivered(to: "c").isEmpty)
        #expect(sim.delivered(to: "d").isEmpty)
    }

}
