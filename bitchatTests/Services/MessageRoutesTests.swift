import BitFoundation
import Combine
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

    @Test("receiptTransport prefers a live mesh route over Nostr, and live Nostr over a retained mesh peer")
    func receiptTransportPrefersLiveMeshThenLiveNostrThenRetainedMesh() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let relaySubject = CurrentValueSubject<Bool, Never>(true)
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in completion(true) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        nostr.updateAdditionalNostrRoutes([peer: recipient.publicKeyHex])
        #expect(await TestHelpers.waitUntil({ nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))

        let ble = MockTransport()
        let routes = MessageRoutes(transports: [ble, nostr])

        // 1. Directly connected & secure BLE wins over live Nostr.
        ble.connectedPeers = [peer]
        ble.reachablePeers = [peer]
        ble.securePeers = [peer]
        #expect(routes.receiptTransport(for: peer) === ble)

        // 2. A live multi-hop peer: the mesh still wins, so a sender without
        //    internet gets the receipt.
        ble.connectedPeers = []
        #expect(routes.receiptTransport(for: peer) === ble)

        // 3. Peer walks out of BLE range (60s reachability retention + lingering Noise session):
        //    live Nostr MUST beat stale disconnected BLE.
        ble.retainedPeers = [peer]
        #expect(routes.receiptTransport(for: peer) === nostr)

        // 4. If Nostr relays disconnect, the retained mesh route is the only one left.
        relaySubject.send(false)
        #expect(await TestHelpers.waitUntil({ !nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))
        #expect(routes.receiptTransport(for: peer) === ble)
    }
}
