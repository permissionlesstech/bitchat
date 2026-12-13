import BitFoundation
import Foundation
import Testing
@testable import bitchat

@MainActor
struct MessageRoutesTests {
    private let peer = PeerID(hexData: Data(repeating: 0x11, count: 32))
    private let other = PeerID(hexData: Data(repeating: 0x22, count: 32))

    @Test
    func connectedRouteRespectsIdentityBeforeFallingBackToSecureAlias() {
        let link = MockTransport()
        link.connectedPeers = [peer, other, peer.toShort()]
        link.securePeers = [other, peer.toShort()]
        let routes = MessageRoutes(transports: [link])
        let aliases = [other, peer.toShort()]
        #expect(routes.connectedTarget(for: peer, fallbackAliases: aliases, content: "a", requireSecure: false)?.peerID == peer)
        #expect(routes.connectedTarget(for: peer, fallbackAliases: aliases, content: "a", requireSecure: true)?.peerID == peer.toShort())

        link.connectedPeers = [other]
        #expect(routes.connectedTarget(for: peer, fallbackAliases: aliases, content: "a", requireSecure: true) == nil)
    }

    @Test
    func receiptRouteReevaluatesAvailabilityWithEachLookup() {
        let mesh = MockTransport()
        mesh.connectedPeers = [peer]
        mesh.securePeers = []
        let alternate = MockTransport()
        alternate.reachablePeers = [peer]
        alternate.securePeers = [peer]
        let routes = MessageRoutes(transports: [mesh, alternate])
        #expect(routes.receiptTransport(for: peer) === alternate)
        alternate.securePeers = []
        #expect(routes.receiptTransport(for: peer) === mesh)
        mesh.connectedPeers = []
        #expect(routes.receiptTransport(for: peer) === alternate)
        alternate.promptDelivery = false
        #expect(routes.receiptTransport(for: peer) == nil)
    }
}
