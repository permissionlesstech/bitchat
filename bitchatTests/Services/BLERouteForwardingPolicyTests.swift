import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("BLE route forwarding policy tests")
struct BLERouteForwardingPolicyTests {
    @Test("local recipient suppresses flood relay")
    func localRecipientSuppressesFloodRelay() {
        let local = peer("1111111111111111")
        let remote = peer("2222222222222222")
        let packet = makePacket(sender: remote, recipient: local)

        let plan = forwardingPlan(packet, local: local)

        #expect(plan.shouldSuppressFloodRelay)
        #expect(plan.forwardPacket == nil)
        #expect(plan.nextHop == nil)
    }

    @Test("unrouted packets are left for flood relay")
    func unroutedPacketAllowsFloodRelay() {
        let local = peer("1111111111111111")
        let remote = peer("2222222222222222")
        let packet = makePacket(sender: remote, recipient: peer("3333333333333333"), route: nil)

        let plan = forwardingPlan(packet, local: local)

        #expect(!plan.shouldSuppressFloodRelay)
        #expect(plan.forwardPacket == nil)
        #expect(plan.nextHop == nil)
    }

    @Test("origin forwards routed packet to first hop")
    func originForwardsToFirstHop() {
        let local = peer("1111111111111111")
        let firstHop = peer("2222222222222222")
        let destination = peer("3333333333333333")
        let packet = makePacket(sender: local, recipient: destination, ttl: 6, route: [routeData(firstHop)])

        let plan = forwardingPlan(packet, local: local, connected: [firstHop])

        #expect(plan.shouldSuppressFloodRelay)
        #expect(plan.nextHop == firstHop)
        #expect(plan.forwardPacket?.ttl == 5)
    }

    @Test("origin leaves packet for flood relay when first hop is unavailable")
    func originAllowsFloodWhenFirstHopUnavailable() {
        let local = peer("1111111111111111")
        let firstHop = peer("2222222222222222")
        let destination = peer("3333333333333333")
        let packet = makePacket(sender: local, recipient: destination, route: [routeData(firstHop)])

        let plan = forwardingPlan(packet, local: local, connected: [])

        #expect(!plan.shouldSuppressFloodRelay)
        #expect(plan.forwardPacket == nil)
        #expect(plan.nextHop == nil)
    }

    @Test("intermediate forwards routed packet to next route hop")
    func intermediateForwardsToNextHop() {
        let previous = peer("1111111111111111")
        let local = peer("2222222222222222")
        let nextHop = peer("3333333333333333")
        let destination = peer("4444444444444444")
        let packet = makePacket(
            sender: previous,
            recipient: destination,
            ttl: 4,
            route: [routeData(local), routeData(nextHop)]
        )

        let plan = forwardingPlan(packet, local: local, connected: [nextHop])

        #expect(plan.shouldSuppressFloodRelay)
        #expect(plan.nextHop == nextHop)
        #expect(plan.forwardPacket?.ttl == 3)
    }

    @Test("last intermediate forwards routed packet to destination")
    func lastIntermediateForwardsToDestination() {
        let previous = peer("1111111111111111")
        let local = peer("2222222222222222")
        let destination = peer("3333333333333333")
        let packet = makePacket(
            sender: previous,
            recipient: destination,
            ttl: 4,
            route: [routeData(local)]
        )

        let plan = forwardingPlan(packet, local: local, connected: [destination])

        #expect(plan.shouldSuppressFloodRelay)
        #expect(plan.nextHop == destination)
        #expect(plan.forwardPacket?.ttl == 3)
    }

    @Test("expired routed packets suppress further relay")
    func expiredRoutedPacketSuppressesRelay() {
        let local = peer("1111111111111111")
        let firstHop = peer("2222222222222222")
        let destination = peer("3333333333333333")
        let packet = makePacket(sender: local, recipient: destination, ttl: 1, route: [routeData(firstHop)])

        let plan = forwardingPlan(packet, local: local, connected: [firstHop])

        #expect(plan.shouldSuppressFloodRelay)
        #expect(plan.forwardPacket == nil)
        #expect(plan.nextHop == nil)
    }

    @Test("REQUEST_SYNC is never route-forwarded even with a route and TTL headroom")
    func requestSyncNeverRouteForwarded() {
        let previous = peer("1111111111111111")
        let local = peer("2222222222222222")
        let nextHop = peer("3333333333333333")
        let destination = peer("4444444444444444")
        var packet = makePacket(
            sender: previous,
            recipient: destination,
            ttl: 7,
            route: [routeData(local), routeData(nextHop)]
        )
        packet = BitchatPacket(
            type: MessageType.requestSync.rawValue,
            senderID: packet.senderID,
            recipientID: packet.recipientID,
            timestamp: packet.timestamp,
            payload: packet.payload,
            signature: nil,
            ttl: packet.ttl,
            route: packet.route
        )

        let plan = forwardingPlan(packet, local: local, connected: [nextHop])

        #expect(plan.shouldSuppressFloodRelay)
        #expect(plan.forwardPacket == nil)
        #expect(plan.nextHop == nil)
    }

    @Test("cyclic, endpoint-in-route, and non-directed routed packets suppress relay")
    func malformedAndCyclicRoutesSuppressRelay() {
        let sender = peer("1111111111111111")
        let local = peer("2222222222222222")
        let other = peer("3333333333333333")
        let offRoute = peer("4444444444444444")
        let destination = peer("5555555555555555")
        let broadcast = Data(repeating: 0xFF, count: BinaryProtocol.recipientIDSize)

        let pingPong = makePacket(
            sender: sender,
            recipient: destination,
            route: [routeData(local), routeData(other), routeData(local), routeData(other)]
        )
        assertSuppressed(forwardingPlan(pingPong, local: local, connected: [other]))
        assertSuppressed(forwardingPlan(pingPong, local: offRoute, connected: [local, other]))

        let invalidPackets: [BitchatPacket] = [
            makePacket(sender: sender, recipient: destination, route: [routeData(local), routeData(local)]),
            makePacket(sender: sender, recipient: destination, route: [routeData(local), routeData(sender)]),
            makePacket(sender: sender, recipient: destination, route: [routeData(local), routeData(destination), routeData(other)]),
            makePacket(sender: sender, recipient: destination, route: [routeData(local), broadcast]),
            makePacket(sender: sender, recipient: sender, route: [routeData(local)]),
            makePacket(sender: sender, recipient: nil, route: [routeData(local)]),
            makePacket(sender: sender, recipient: PeerID(hexData: broadcast), route: [routeData(local)])
        ]
        for packet in invalidPackets {
            assertSuppressed(forwardingPlan(packet, local: local, connected: [sender, local, other, destination]))
        }
    }

    @Test("oversized wire routes suppress relay while valid max-hop routes forward")
    func oversizedWireRouteSuppressesRelayAndMaxValidRouteForwards() throws {
        let origin = peer("1111111111111111")
        let hops = (2...7).map { peer(String(repeating: "\($0)", count: 16)) }
        let offRoute = peer("8888888888888888")
        let destination = peer("9999999999999999")
        let maxHops = Int(TransportConfig.messageTTLDefault) - 1

        // Boundary: 7-hop route exceeds maxForwardingIntermediateHops (6).
        let sevenHops = hops.map { routeData($0) } + [routeData(offRoute)]
        #expect(sevenHops.count == maxHops + 1)
        assertSuppressed(forwardingPlan(
            makePacket(sender: origin, recipient: destination, route: sevenHops),
            local: hops[0],
            connected: [hops[1]]
        ))

        // Wire-decoded 255-hop frame with inflated TTL suppresses relay.
        let wireHops = (0..<255).map { idx in
            Data([0xAA, 0, 0, 0, 0, 0, 0, UInt8(idx)])
        }
        let wirePacket = makePacket(
            sender: origin,
            recipient: destination,
            ttl: UInt8.max,
            version: 2,
            route: wireHops
        )
        let encoded = try #require(wirePacket.toBinaryData(padding: false))
        let decoded = try #require(BinaryProtocol.decode(encoded))
        #expect(decoded.route?.count == 255)
        let hop0 = try #require(PeerID(routingData: wireHops[0]))
        let hop1 = try #require(PeerID(routingData: wireHops[1]))
        assertSuppressed(forwardingPlan(decoded, local: hop0, connected: [hop1]))

        // Valid 6-hop route forwards end-to-end and keeps off-route fallback intact.
        let sixHopRoute = hops.map { routeData($0) }
        var current = makePacket(sender: origin, recipient: destination, ttl: TransportConfig.messageTTLDefault, route: sixHopRoute)
        for (idx, hop) in hops.enumerated() {
            let expectedNext = idx == hops.count - 1 ? destination : hops[idx + 1]
            let plan = forwardingPlan(current, local: hop, connected: [expectedNext])
            #expect(plan.shouldSuppressFloodRelay)
            #expect(plan.nextHop == expectedNext)
            current = try #require(plan.forwardPacket)
            #expect(current.ttl == UInt8(maxHops - idx))
        }
        #expect(current.ttl == 1)

        let fallback = forwardingPlan(
            makePacket(sender: origin, recipient: destination, ttl: 4, route: sixHopRoute),
            local: offRoute,
            connected: [destination]
        )
        #expect(!fallback.shouldSuppressFloodRelay)
    }

    @Test("inflated wire TTL is clamped to default max before decrementing")
    func inflatedTTLIsClampedBeforeDecrement() {
        let origin = peer("1111111111111111")
        let h1 = peer("2222222222222222")
        let h2 = peer("3333333333333333")
        let destination = peer("4444444444444444")
        let expectedTTL = TransportConfig.messageTTLDefault - 1

        let intermediate = forwardingPlan(
            makePacket(sender: origin, recipient: destination, ttl: UInt8.max, route: [routeData(h1), routeData(h2)]),
            local: h1,
            connected: [h2]
        )
        #expect(intermediate.nextHop == h2)
        #expect(intermediate.forwardPacket?.ttl == expectedTTL)

        let lastHop = forwardingPlan(
            makePacket(sender: origin, recipient: destination, ttl: UInt8.max, route: [routeData(h1)]),
            local: h1,
            connected: [destination]
        )
        #expect(lastHop.nextHop == destination)
        #expect(lastHop.forwardPacket?.ttl == expectedTTL)
    }

    private func assertSuppressed(_ plan: BLERouteForwardingPlan) {
        #expect(plan.shouldSuppressFloodRelay)
        #expect(plan.forwardPacket == nil)
        #expect(plan.nextHop == nil)
    }

    private func forwardingPlan(
        _ packet: BitchatPacket,
        local: PeerID,
        connected: Set<PeerID> = []
    ) -> BLERouteForwardingPlan {
        BLERouteForwardingPolicy.plan(
            for: packet,
            localPeerID: local,
            localRoutingData: local.routingData,
            routingPeer: PeerID.init(routingData:),
            isPeerConnected: { connected.contains($0) }
        )
    }

    private func makePacket(
        sender: PeerID,
        recipient: PeerID?,
        ttl: UInt8 = 7,
        version: UInt8 = 1,
        route: [Data]? = []
    ) -> BitchatPacket {
        BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: routeData(sender),
            recipientID: recipient.map { routeData($0) },
            timestamp: 1,
            payload: Data([0x01, 0x02]),
            signature: nil,
            ttl: ttl,
            version: version,
            route: route
        )
    }

    private func peer(_ id: String) -> PeerID {
        PeerID(str: id)
    }

    private func routeData(_ peerID: PeerID) -> Data {
        peerID.routingData ?? Data()
    }
}
