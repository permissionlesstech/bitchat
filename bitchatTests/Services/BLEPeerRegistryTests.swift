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

    private static let orderedPeer = PeerID(str: "1122334455667788")

    /// One announce from `orderedPeer`, sent at `timestamp` by its own clock.
    private func announce(
        _ registry: inout BLEPeerRegistry,
        nickname: String,
        timestamp: UInt64,
        capabilities: PeerCapabilities = [],
        bridgeGeohash: String? = nil,
        signingKey: UInt8 = 0x42,
        isConnected: Bool = true,
        now: TimeInterval
    ) -> BLEPeerAnnounceUpdate? {
        registry.upsertVerifiedAnnounce(
            peerID: Self.orderedPeer,
            nickname: nickname,
            noisePublicKey: Data(repeating: 0x11, count: 32),
            signingPublicKey: Data(repeating: signingKey, count: 32),
            isConnected: isConnected,
            now: Date(timeIntervalSince1970: now),
            capabilities: capabilities,
            bridgeGeohash: bridgeGeohash,
            announceTimestamp: timestamp
        )
    }

    @Test("an older announce updates presence but not the peer's details")
    func olderAnnounceKeepsNewerDetails() throws {
        var registry = BLEPeerRegistry()
        _ = announce(&registry, nickname: "bobby", timestamp: 2_000, capabilities: .bridge, bridgeGeohash: "u4pru", now: 100)

        let older = try #require(announce(&registry, nickname: "bob", timestamp: 1_000, now: 105))
        #expect(older.isOutdated)
        #expect(!older.didChangeObservableState)
        var info = try #require(registry.info(for: Self.orderedPeer))
        #expect(info.nickname == "bobby")
        #expect(info.capabilities == .bridge)
        #expect(info.bridgeGeohash == "u4pru")
        #expect(info.lastSeen == Date(timeIntervalSince1970: 105))

        // Still older than the applied one, although newer than the last seen.
        #expect(try #require(announce(&registry, nickname: "bob", timestamp: 1_500, now: 106)).isOutdated)

        let newer = try #require(announce(&registry, nickname: "rob", timestamp: 2_001, now: 107))
        #expect(!newer.isOutdated)
        info = try #require(registry.info(for: Self.orderedPeer))
        #expect(info.nickname == "rob")
        #expect(info.capabilities.isEmpty)
        #expect(info.bridgeGeohash == nil)
    }

    @Test("an older announce still reports a reconnect and keeps the connected count")
    func olderAnnounceReportsReconnect() throws {
        var registry = BLEPeerRegistry()
        _ = announce(&registry, nickname: "bobby", timestamp: 2_000, isConnected: false, now: 100)
        #expect(registry.connectedCount == 0)

        let older = try #require(announce(&registry, nickname: "bob", timestamp: 1_000, now: 105))
        #expect(older.isOutdated)
        #expect(older.wasDisconnected)
        #expect(older.didChangeObservableState)
        #expect(registry.connectedCount == 1)
        #expect(registry.nickname(for: Self.orderedPeer, connectedOnly: true) == "bobby")
    }

    @Test("an older announce with another signing key is refused before its age is checked")
    func olderAnnounceWithAnotherSigningKeyIsRefused() throws {
        var registry = BLEPeerRegistry()
        _ = announce(&registry, nickname: "bobby", timestamp: 2_000, isConnected: false, now: 100)
        let before = try #require(registry.info(for: Self.orderedPeer))

        #expect(announce(&registry, nickname: "mallory", timestamp: 1_000, signingKey: 0x66, now: 105) == nil)

        #expect(registry.info(for: Self.orderedPeer) == before)
        #expect(registry.connectedCount == 0)
    }

    @Test("a newly authenticated signing key starts a new order")
    func newAuthenticatedKeyStartsANewOrder() throws {
        var registry = BLEPeerRegistry()
        _ = announce(&registry, nickname: "bobby", timestamp: 2_000, now: 100)
        registry.bindAuthenticatedSigningPublicKey(Data(repeating: 0x66, count: 32), for: Self.orderedPeer)

        let first = try #require(announce(&registry, nickname: "rob", timestamp: 1_500, signingKey: 0x66, now: 105))
        #expect(!first.isOutdated)
        #expect(registry.info(for: Self.orderedPeer)?.nickname == "rob")

        // The new key's own announces are ordered from there.
        let older = try #require(announce(&registry, nickname: "bob", timestamp: 1_400, signingKey: 0x66, now: 106))
        #expect(older.isOutdated)
        #expect(registry.info(for: Self.orderedPeer)?.nickname == "rob")
    }

    @Test("authenticating the same signing key again keeps the order")
    func sameAuthenticatedKeyKeepsTheOrder() throws {
        var registry = BLEPeerRegistry()
        _ = announce(&registry, nickname: "bobby", timestamp: 2_000, now: 100)
        registry.bindAuthenticatedSigningPublicKey(Data(repeating: 0x42, count: 32), for: Self.orderedPeer)

        let older = try #require(announce(&registry, nickname: "bob", timestamp: 1_500, now: 105))
        #expect(older.isOutdated)
        #expect(registry.info(for: Self.orderedPeer)?.nickname == "bobby")
    }

    @Test("the applied timestamp is forgotten with the peer")
    func removedPeerCanAnnounceWithAnEarlierClock() throws {
        var registry = BLEPeerRegistry()
        _ = announce(&registry, nickname: "bobby", timestamp: 2_000, now: 100)
        registry.remove(Self.orderedPeer)

        let returning = try #require(announce(&registry, nickname: "bob", timestamp: 1_000, now: 200))
        #expect(returning.isNewPeer)
        #expect(!returning.isOutdated)
        #expect(registry.info(for: Self.orderedPeer)?.nickname == "bob")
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
