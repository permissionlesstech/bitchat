import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("BLE peer registry tests")
struct BLEPeerRegistryTests {
    @Test("upserted announces track new, reconnect, and rename transitions")
    func upsertVerifiedAnnounceTracksTransitions() throws {
        var registry = BLEPeerRegistry()
        let peerID = PeerID(str: "1122334455667788")
        let firstSeen = Date(timeIntervalSince1970: 100)

        let firstResult = registry.upsertVerifiedAnnounce(
            peerID: peerID,
            nickname: "alice",
            noisePublicKey: Data([1, 2, 3]),
            signingPublicKey: Data([4, 5, 6]),
            isConnected: true,
            now: firstSeen
        )
        let first = try #require(firstResult)

        #expect(first.isNewPeer)
        #expect(!first.wasDisconnected)
        #expect(first.previousNickname == nil)
        #expect(registry.connectedPeerIDs == [peerID])
        #expect(registry.nickname(for: peerID, connectedOnly: true) == "alice")

        registry.markDisconnected(peerID)
        let reconnectResult = registry.upsertVerifiedAnnounce(
            peerID: peerID,
            nickname: "alice-renamed",
            noisePublicKey: Data([1, 2, 3]),
            signingPublicKey: Data([4, 5, 6]),
            isConnected: true,
            now: firstSeen.addingTimeInterval(1)
        )
        let reconnect = try #require(reconnectResult)

        #expect(!reconnect.isNewPeer)
        #expect(reconnect.wasDisconnected)
        #expect(reconnect.previousNickname == "alice")
        #expect(registry.info(for: peerID)?.nickname == "alice-renamed")
    }

    @Test("pinned signing key cannot be silently replaced by a later announce")
    func upsertVerifiedAnnounceRefusesToReplacePinnedSigningKey() throws {
        var registry = BLEPeerRegistry()
        let peerID = PeerID(str: "1122334455667788")
        let noiseKey = Data(repeating: 0x11, count: 32)
        let victimSigningKey = Data(repeating: 0x42, count: 32)
        let attackerSigningKey = Data(repeating: 0x66, count: 32)
        let firstSeen = Date(timeIntervalSince1970: 100)

        let pinResult = registry.upsertVerifiedAnnounce(
            peerID: peerID,
            nickname: "victim",
            noisePublicKey: noiseKey,
            signingPublicKey: victimSigningKey,
            isConnected: true,
            now: firstSeen
        )
        #expect(pinResult != nil)

        // Attacker replays the victim's noiseKey/peerID with their own
        // signing key and nickname; the upsert must be refused wholesale.
        let attack = registry.upsertVerifiedAnnounce(
            peerID: peerID,
            nickname: "attacker",
            noisePublicKey: noiseKey,
            signingPublicKey: attackerSigningKey,
            isConnected: true,
            now: firstSeen.addingTimeInterval(1)
        )

        #expect(attack == nil)
        let info = try #require(registry.info(for: peerID))
        #expect(info.nickname == "victim")
        #expect(info.signingPublicKey == victimSigningKey)

        // A legitimate re-announce with the pinned key is still accepted.
        let legit = registry.upsertVerifiedAnnounce(
            peerID: peerID,
            nickname: "victim-renamed",
            noisePublicKey: noiseKey,
            signingPublicKey: victimSigningKey,
            isConnected: true,
            now: firstSeen.addingTimeInterval(2)
        )
        #expect(legit != nil)
        #expect(registry.info(for: peerID)?.nickname == "victim-renamed")
    }

    @Test("announce without a signing key keeps the pinned key")
    func upsertVerifiedAnnounceKeepsPinnedSigningKeyWhenAnnounceOmitsIt() throws {
        var registry = BLEPeerRegistry()
        let peerID = PeerID(str: "1122334455667788")
        let noiseKey = Data(repeating: 0x11, count: 32)
        let signingKey = Data(repeating: 0x42, count: 32)
        let firstSeen = Date(timeIntervalSince1970: 100)

        let initialResult = registry.upsertVerifiedAnnounce(
            peerID: peerID,
            nickname: "alice",
            noisePublicKey: noiseKey,
            signingPublicKey: signingKey,
            isConnected: true,
            now: firstSeen
        )
        #expect(initialResult != nil)

        let update = registry.upsertVerifiedAnnounce(
            peerID: peerID,
            nickname: "alice",
            noisePublicKey: noiseKey,
            signingPublicKey: nil,
            isConnected: true,
            now: firstSeen.addingTimeInterval(1)
        )

        #expect(update != nil)
        #expect(registry.info(for: peerID)?.signingPublicKey == signingKey)
    }

    @Test("registry preserves absent versus explicit empty capabilities")
    func capabilitiesPresenceIsPreserved() {
        var registry = BLEPeerRegistry()
        let oldPeer = PeerID(str: "1122334455667788")
        let modernPeer = PeerID(str: "8877665544332211")

        _ = registry.upsertVerifiedAnnounce(
            peerID: oldPeer,
            nickname: "old",
            noisePublicKey: Data(repeating: 0x11, count: 32),
            signingPublicKey: Data(repeating: 0x12, count: 32),
            isConnected: true,
            now: Date(),
            capabilities: nil
        )
        _ = registry.upsertVerifiedAnnounce(
            peerID: modernPeer,
            nickname: "modern",
            noisePublicKey: Data(repeating: 0x21, count: 32),
            signingPublicKey: Data(repeating: 0x22, count: 32),
            isConnected: true,
            now: Date(),
            capabilities: []
        )

        #expect(registry.capabilities(for: oldPeer).isEmpty)
        #expect(registry.capabilities(for: modernPeer).isEmpty)
    }

    @Test("reachability keeps recent verified offline peers only when mesh is attached")
    func reachabilityRequiresMeshAttachmentForOfflinePeers() {
        let offlinePeer = PeerID(str: "1122334455667788")
        let connectedPeer = PeerID(str: "8877665544332211")
        let now = Date()

        var isolatedRegistry = BLEPeerRegistry()
        isolatedRegistry.upsert(BLEPeerInfo(
            peerID: offlinePeer,
            nickname: "offline",
            isConnected: false,
            noisePublicKey: nil,
            signingPublicKey: nil,
            isVerifiedNickname: true,
            lastSeen: now
        ))

        #expect(!isolatedRegistry.isReachable(offlinePeer, now: now))

        var attachedRegistry = isolatedRegistry
        attachedRegistry.upsert(BLEPeerInfo(
            peerID: connectedPeer,
            nickname: "connected",
            isConnected: true,
            noisePublicKey: nil,
            signingPublicKey: nil,
            isVerifiedNickname: true,
            lastSeen: now
        ))

        #expect(attachedRegistry.isReachable(offlinePeer, now: now))
    }

    @Test("a retained peer has a live route only when they proved themselves after the direct link ended")
    func liveRouteNeedsEvidenceNewerThanTheLastDirectLink() {
        let peer = PeerID(str: "1122334455667788")
        let neighbor = PeerID(str: "8877665544332211")
        let start = Date(timeIntervalSince1970: 1_000)
        var registry = BLEPeerRegistry()

        func announce(_ peerID: PeerID, direct: Bool, at date: Date) {
            _ = registry.upsertVerifiedAnnounce(
                peerID: peerID,
                nickname: "peer",
                noisePublicKey: Data([1, 2, 3]),
                signingPublicKey: Data([4, 5, 6]),
                isConnected: direct,
                now: date
            )
        }

        announce(neighbor, direct: true, at: start)
        #expect(!registry.hasLiveRoute(to: peer, now: start))

        // Only ever heard through the neighbor: a normal multi-hop peer.
        announce(peer, direct: false, at: start)
        #expect(registry.hasLiveRoute(to: peer, now: start))

        announce(peer, direct: true, at: start.addingTimeInterval(1))
        #expect(registry.hasLiveRoute(to: peer, now: start.addingTimeInterval(1)))

        // The direct link ends: retention keeps the peer reachable, not live.
        registry.markDisconnected(peer, now: start.addingTimeInterval(2))
        #expect(registry.isReachable(peer, now: start.addingTimeInterval(3)))
        #expect(!registry.hasLiveRoute(to: peer, now: start.addingTimeInterval(3)))

        // Anyone can send a frame in the peer's name: it proves no route.
        registry.updateLastSeen(peer, at: start.addingTimeInterval(4))
        #expect(!registry.hasLiveRoute(to: peer, now: start.addingTimeInterval(4)))

        // A message that decrypted does. A second end event for the same
        // link must not move the time.
        registry.markAuthenticated(peer, at: start.addingTimeInterval(5))
        registry.markDisconnected(peer, now: start.addingTimeInterval(6))
        #expect(registry.hasLiveRoute(to: peer, now: start.addingTimeInterval(6)))

        // One relayed announce ends the connected state and proves the route.
        announce(peer, direct: true, at: start.addingTimeInterval(7))
        announce(peer, direct: false, at: start.addingTimeInterval(8))
        #expect(registry.hasLiveRoute(to: peer, now: start.addingTimeInterval(8)))
    }

    @Test("a lost neighbor ends the live route of a multi-hop peer until the peer proves itself again")
    func liveRouteEndsWithAnyLostDirectLinkAndExpires() {
        let peer = PeerID(str: "1122334455667788")
        let relay = PeerID(str: "8877665544332211")
        let neighbor = PeerID(str: "99aabbccddeeff00")
        let start = Date(timeIntervalSince1970: 1_000)
        var registry = BLEPeerRegistry()

        func announce(_ peerID: PeerID, direct: Bool, at date: Date) {
            _ = registry.upsertVerifiedAnnounce(
                peerID: peerID,
                nickname: "peer",
                noisePublicKey: Data([1, 2, 3]),
                signingPublicKey: Data([4, 5, 6]),
                isConnected: direct,
                now: date
            )
        }

        announce(neighbor, direct: true, at: start)
        announce(relay, direct: true, at: start)
        announce(peer, direct: false, at: start.addingTimeInterval(1))
        #expect(registry.hasLiveRoute(to: peer, now: start.addingTimeInterval(1)))

        // The relay can have been the only way to the peer.
        registry.markDisconnected(relay, now: start.addingTimeInterval(2))
        #expect(registry.isReachable(peer, now: start.addingTimeInterval(3)))
        #expect(!registry.hasLiveRoute(to: peer, now: start.addingTimeInterval(3)))
        announce(peer, direct: false, at: start.addingTimeInterval(4))
        #expect(registry.hasLiveRoute(to: peer, now: start.addingTimeInterval(4)))

        // The same holds when the relay leaves and we remove it.
        announce(relay, direct: true, at: start.addingTimeInterval(5))
        registry.remove(relay, now: start.addingTimeInterval(6))
        #expect(!registry.hasLiveRoute(to: peer, now: start.addingTimeInterval(6)))
        announce(peer, direct: false, at: start.addingTimeInterval(7))
        #expect(registry.hasLiveRoute(to: peer, now: start.addingTimeInterval(7)))

        // Forged frames can keep the peer reachable, but the proof expires.
        let expired = start.addingTimeInterval(8 + TransportConfig.bleReachabilityRetentionVerifiedSeconds)
        registry.updateLastSeen(peer, at: expired)
        #expect(registry.isReachable(peer, now: expired))
        #expect(!registry.hasLiveRoute(to: peer, now: expired))
    }

    @Test("connectivity reconciliation disconnects inactive peers and prunes expired offline peers")
    func reconcileConnectivityUpdatesAndPrunesPeerState() {
        var registry = BLEPeerRegistry()
        let inactiveConnectedPeer = PeerID(str: "1122334455667788")
        let expiredOfflinePeer = PeerID(str: "8877665544332211")
        let now = Date()

        registry.upsert(BLEPeerInfo(
            peerID: inactiveConnectedPeer,
            nickname: "inactive",
            isConnected: true,
            noisePublicKey: nil,
            signingPublicKey: nil,
            isVerifiedNickname: true,
            lastSeen: now.addingTimeInterval(-TransportConfig.blePeerInactivityTimeoutSeconds - 1)
        ))
        registry.upsert(BLEPeerInfo(
            peerID: expiredOfflinePeer,
            nickname: "expired",
            isConnected: false,
            noisePublicKey: nil,
            signingPublicKey: nil,
            isVerifiedNickname: true,
            lastSeen: .distantPast
        ))

        let changes = registry.reconcileConnectivity(now: now, linkStates: [:])

        #expect(changes.disconnectedPeerIDs == [inactiveConnectedPeer])
        #expect(changes.removedPeers.map(\.peerID) == [expiredOfflinePeer])
        #expect(registry.info(for: inactiveConnectedPeer)?.isConnected == false)
        #expect(registry.lastDirectLinkEndedAt == now)
        #expect(registry.info(for: expiredOfflinePeer) == nil)
    }

    @Test("advertisedBridgeGeohash ignores unreachable peers and prefers the freshest reachable peer")
    func advertisedBridgeGeohashRequiresReachablePeerAndPrefersFreshest() {
        let now = Date()
        let disconnectedPeer = PeerID(str: "1122334455667788")
        let expiredPeer = PeerID(str: "2233445566778899")
        let olderReachablePeer = PeerID(str: "3344556677889900")
        let fresherReachablePeer = PeerID(str: "4455667788990011")

        // Isolated mesh (no connected peer): offline bridge peer is unreachable.
        var registry = BLEPeerRegistry()
        registry.upsert(BLEPeerInfo(
            peerID: disconnectedPeer,
            nickname: "disconnected",
            isConnected: false,
            noisePublicKey: nil,
            signingPublicKey: nil,
            isVerifiedNickname: true,
            lastSeen: now,
            capabilities: [.bridge],
            bridgeGeohash: "u4prux"
        ))
        #expect(registry.advertisedBridgeGeohash(now: now) == nil)

        // Attach mesh with a non-bridge connected peer: recent verified offline
        // bridge peer becomes reachable, while an expired one stays ignored.
        registry.upsert(BLEPeerInfo(
            peerID: PeerID(str: "9988776655443322"),
            nickname: "relay",
            isConnected: true,
            noisePublicKey: nil,
            signingPublicKey: nil,
            isVerifiedNickname: true,
            lastSeen: now
        ))
        registry.upsert(BLEPeerInfo(
            peerID: expiredPeer,
            nickname: "expired",
            isConnected: false,
            noisePublicKey: nil,
            signingPublicKey: nil,
            isVerifiedNickname: true,
            lastSeen: now.addingTimeInterval(-TransportConfig.bleReachabilityRetentionVerifiedSeconds - 5),
            capabilities: [.bridge],
            bridgeGeohash: "9q8yyk"
        ))
        #expect(registry.advertisedBridgeGeohash(now: now) == "u4prux")

        // Expire the first peer too -> nothing left reachable with a bridge cell.
        let later = now.addingTimeInterval(TransportConfig.bleReachabilityRetentionVerifiedSeconds + 10)
        #expect(registry.advertisedBridgeGeohash(now: later) == nil)

        // Two connected bridge peers: pick the most recently seen cell deterministically.
        registry.upsert(BLEPeerInfo(
            peerID: olderReachablePeer,
            nickname: "older",
            isConnected: true,
            noisePublicKey: nil,
            signingPublicKey: nil,
            isVerifiedNickname: true,
            lastSeen: later.addingTimeInterval(-5),
            capabilities: [.bridge],
            bridgeGeohash: "u4pruy"
        ))
        registry.upsert(BLEPeerInfo(
            peerID: fresherReachablePeer,
            nickname: "fresher",
            isConnected: true,
            noisePublicKey: nil,
            signingPublicKey: nil,
            isVerifiedNickname: true,
            lastSeen: later,
            capabilities: [.bridge],
            bridgeGeohash: "u4pruz"
        ))
        #expect(registry.advertisedBridgeGeohash(now: later) == "u4pruz")
    }

    @Test
    func disconnectTransitionTimestampsAndCompletedEmptyIntervals() {
        var registry = BLEPeerRegistry()
        let peerA = PeerID(str: "0011223344556677")
        let peerB = PeerID(str: "8899aabbccddeeff")
        let t0 = Date(timeIntervalSince1970: 10_000)

        #expect(registry.lastAllPeersDisconnectedAt == nil)
        #expect(registry.lastCompletedEmptyInterval == nil)

        // First peer connects: 0 -> 1 has no prior disconnect.
        registry.upsert(BLEPeerInfo(
            peerID: peerA,
            nickname: "alice",
            isConnected: true,
            noisePublicKey: nil,
            signingPublicKey: nil,
            isVerifiedNickname: true,
            lastSeen: t0
        ))
        #expect(registry.lastAllPeersDisconnectedAt == nil)
        #expect(registry.lastCompletedEmptyInterval == nil)

        // Last peer disconnects: 1 -> 0 stamps lastAllPeersDisconnectedAt.
        let t1 = t0.addingTimeInterval(30)
        registry.markDisconnected(peerA, now: t1)
        #expect(registry.lastAllPeersDisconnectedAt == t1)
        #expect(registry.lastCompletedEmptyInterval == nil)

        // Peer reconnects 2 hours later: 0 -> 1 records completed empty interval
        // and clears lastAllPeersDisconnectedAt.
        let t2 = t1.addingTimeInterval(7_200)
        _ = registry.markConnected(peerA, now: t2)
        #expect(registry.lastAllPeersDisconnectedAt == nil)
        #expect(registry.lastCompletedEmptyInterval == MeshEmptyInterval(disconnectedAt: t1, reconnectedAt: t2))
        #expect(registry.lastCompletedEmptyInterval?.duration == 7_200)

        // Second peer joining while already connected (1 -> 2) does not alter interval.
        let t3 = t2.addingTimeInterval(15)
        registry.upsert(BLEPeerInfo(
            peerID: peerB,
            nickname: "bob",
            isConnected: true,
            noisePublicKey: nil,
            signingPublicKey: nil,
            isVerifiedNickname: true,
            lastSeen: t3
        ))
        #expect(registry.lastCompletedEmptyInterval == MeshEmptyInterval(disconnectedAt: t1, reconnectedAt: t2))

        // Panic removeAll clears completed interval and stamps disconnect time.
        let t4 = t3.addingTimeInterval(10)
        registry.removeAll(now: t4)
        #expect(registry.lastCompletedEmptyInterval == nil)
        #expect(registry.lastAllPeersDisconnectedAt == t4)
    }
}
