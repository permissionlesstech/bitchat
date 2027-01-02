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
        let shortBroadcast = Data(repeating: 0xFF, count: 4)
        let shortRecipient = PeerID(hexData: shortBroadcast)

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
            makePacket(sender: sender, recipient: destination, route: [routeData(local), shortBroadcast]),
            makePacket(sender: sender, recipient: sender, route: [routeData(local)]),
            makePacket(sender: sender, recipient: nil, route: [routeData(local)]),
            makePacket(sender: sender, recipient: PeerID(hexData: broadcast), route: [routeData(local)]),
            makePacket(sender: sender, recipient: shortRecipient, route: [routeData(local)])
        ]
        for packet in invalidPackets {
            assertSuppressed(forwardingPlan(packet, local: local, connected: [sender, local, other, destination, shortRecipient]))
        }
    }

    @Test("oversized routes suppress relay while valid max-hop routes forward")
    func oversizedRouteSuppressesRelayAndMaxValidRouteForwards() {
        let origin = peer("1111111111111111")
        let hops = (2...8).map { peer(String(repeating: "\($0)", count: 16)) }
        let destination = peer("9999999999999999")
        let offRoute = peer("aaaaaaaaaaaaaaaa")
        let maxHops = Int(TransportConfig.messageTTLDefault)

        // Boundary: 8-hop route exceeds maxForwardingIntermediateHops (7).
        let eightHops = hops.map { routeData($0) } + [routeData(offRoute)]
        #expect(eightHops.count == maxHops + 1)
        assertSuppressed(forwardingPlan(
            makePacket(sender: origin, recipient: destination, route: eightHops),
            local: hops[0],
            connected: [hops[1]]
        ))

        // Valid 7-hop route forwards at hop 1 (ttl 7 -> 6), hop 6 (ttl 2 -> 1), and last hop when TTL > 1.
        let sevenHopRoute = hops.map { routeData($0) }
        let firstHopPlan = forwardingPlan(
            makePacket(sender: origin, recipient: destination, ttl: TransportConfig.messageTTLDefault, route: sevenHopRoute),
            local: hops[0],
            connected: [hops[1]]
        )
        #expect(firstHopPlan.shouldSuppressFloodRelay)
        #expect(firstHopPlan.nextHop == hops[1])
        #expect(firstHopPlan.forwardPacket?.ttl == TransportConfig.messageTTLDefault - 1)

        let sixthHopPlan = forwardingPlan(
            makePacket(sender: origin, recipient: destination, ttl: 2, route: sevenHopRoute),
            local: hops[5],
            connected: [hops[6]]
        )
        #expect(sixthHopPlan.shouldSuppressFloodRelay)
        #expect(sixthHopPlan.nextHop == hops[6])
        #expect(sixthHopPlan.forwardPacket?.ttl == 1)

        let lastHopPlan = forwardingPlan(
            makePacket(sender: origin, recipient: destination, ttl: 2, route: sevenHopRoute),
            local: hops[6],
            connected: [destination]
        )
        #expect(lastHopPlan.shouldSuppressFloodRelay)
        #expect(lastHopPlan.nextHop == destination)
        #expect(lastHopPlan.forwardPacket?.ttl == 1)

        let fallback = forwardingPlan(
            makePacket(sender: origin, recipient: destination, ttl: 4, route: sevenHopRoute),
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

    private func assertSuppressed(
        _ plan: BLERouteForwardingPlan,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(plan.shouldSuppressFloodRelay, sourceLocation: sourceLocation)
        #expect(plan.forwardPacket == nil, sourceLocation: sourceLocation)
        #expect(plan.nextHop == nil, sourceLocation: sourceLocation)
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
            version: route?.isEmpty == false ? 2 : 1,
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
