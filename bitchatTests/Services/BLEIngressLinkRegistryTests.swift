import Foundation
import Testing
import BitFoundation
@testable import bitchat

struct BLEIngressLinkRegistryTests {
    @Test
    func recordIfNewSuppressesDuplicateWithinLifetime() {
        var registry = BLEIngressLinkRegistry()
        let packet = makePacket(sender: PeerID(str: "1122334455667788"), timestamp: 1)
        let peer = PeerID(str: "1122334455667788")
        let now = ContinuousClock.now

        let firstRecord = registry.recordIfNew(packet, link: .central("central-a"), peerID: peer, now: now, lifetime: 3.0)
        let duplicateRecord = registry.recordIfNew(packet, link: .peripheral("peripheral-b"), peerID: peer, now: now.advanced(by: .seconds(1)), lifetime: 3.0)

        #expect(firstRecord)
        #expect(!duplicateRecord)
        #expect(registry.link(for: packet) == .central("central-a"))
        #expect(registry.peerID(for: packet) == peer)
    }

    @Test
    func recordIfNewAllowsExpiredDuplicateAndUpdatesLink() {
        var registry = BLEIngressLinkRegistry()
        let packet = makePacket(sender: PeerID(str: "1122334455667788"), timestamp: 1)
        let peer = PeerID(str: "1122334455667788")
        let now = ContinuousClock.now

        let firstRecord = registry.recordIfNew(packet, link: .central("central-a"), peerID: peer, now: now, lifetime: 3.0)
        let expiredRecord = registry.recordIfNew(packet, link: .peripheral("peripheral-b"), peerID: peer, now: now.advanced(by: .seconds(4)), lifetime: 3.0)

        #expect(firstRecord)
        #expect(expiredRecord)
        #expect(registry.link(for: packet) == .peripheral("peripheral-b"))
        #expect(registry.peerID(for: packet) == peer)
    }

    @Test
    func pruneRemovesExpiredIngressLinks() {
        var registry = BLEIngressLinkRegistry()
        let packet = makePacket(sender: PeerID(str: "1122334455667788"), timestamp: 1)
        let peer = PeerID(str: "1122334455667788")
        let now = ContinuousClock.now

        let firstRecord = registry.recordIfNew(packet, link: .central("central-a"), peerID: peer, now: now, lifetime: 3.0)
        #expect(firstRecord)
        registry.prune(now: now.advanced(by: .seconds(4)), lifetime: 3.0)

        #expect(registry.isEmpty)
        #expect(registry.link(for: packet) == nil)
        #expect(registry.peerID(for: packet) == nil)
    }

    @Test
    func packetContextRejectsSelfLoopback() {
        let localPeer = PeerID(str: "1122334455667788")
        let packet = makePacket(sender: localPeer, timestamp: 1)

        let result = BLEIngressLinkRegistry.packetContext(
            for: packet,
            claimedSenderID: localPeer,
            boundPeerID: nil,
            localPeerID: localPeer,
            directAnnounceTTL: 7
        )

        #expect(result == .failure(.selfLoopback(packetType: MessageType.message.rawValue)))
    }

    @Test
    func packetContextAllowsRelayedSenderOnBoundLink() throws {
        let localPeer = PeerID(str: "0011223344556677")
        let boundPeer = PeerID(str: "1122334455667788")
        let relayedSender = PeerID(str: "8899aabbccddeeff")
        let packet = makePacket(sender: relayedSender, timestamp: 1)

        let context = try #require(trySuccess(BLEIngressLinkRegistry.packetContext(
            for: packet,
            claimedSenderID: relayedSender,
            boundPeerID: boundPeer,
            localPeerID: localPeer,
            directAnnounceTTL: 7
        )))

        #expect(context.receivedFromPeerID == boundPeer)
        #expect(context.validationPeerID == relayedSender)
    }

    @Test
    func packetContextAttributesDirectAnnounceMismatchToClaimedSender() throws {
        // A rotated peer re-announces its new ID on a link still bound to the
        // old one. The announce must flow through (attributed to the claimed
        // sender) so signature verification can decide whether to rebind.
        let localPeer = PeerID(str: "0011223344556677")
        let boundPeer = PeerID(str: "1122334455667788")
        let claimedPeer = PeerID(str: "8899aabbccddeeff")
        let packet = makeAnnouncePacket(sender: claimedPeer, ttl: 7)

        let context = try #require(trySuccess(BLEIngressLinkRegistry.packetContext(
            for: packet,
            claimedSenderID: claimedPeer,
            boundPeerID: boundPeer,
            localPeerID: localPeer,
            directAnnounceTTL: 7
        )))

        #expect(context.receivedFromPeerID == claimedPeer)
        #expect(context.validationPeerID == claimedPeer)
    }

    @Test
    func packetContextAttributesRelayedAnnounceMismatchToBoundPeer() throws {
        // Relayed announces (ttl below direct) keep relayed attribution: the
        // link peer forwarded someone else's announce.
        let localPeer = PeerID(str: "0011223344556677")
        let boundPeer = PeerID(str: "1122334455667788")
        let claimedPeer = PeerID(str: "8899aabbccddeeff")
        let packet = makeAnnouncePacket(sender: claimedPeer, ttl: 6)

        let context = try #require(trySuccess(BLEIngressLinkRegistry.packetContext(
            for: packet,
            claimedSenderID: claimedPeer,
            boundPeerID: boundPeer,
            localPeerID: localPeer,
            directAnnounceTTL: 7
        )))

        #expect(context.receivedFromPeerID == boundPeer)
        #expect(context.validationPeerID == claimedPeer)
    }

    @Test
    func packetContextRejectsRequestSyncSenderMismatchOnBoundLink() {
        let localPeer = PeerID(str: "0011223344556677")
        let boundPeer = PeerID(str: "1122334455667788")
        let claimedPeer = PeerID(str: "8899aabbccddeeff")
        let packet = makeRequestSyncPacket(sender: claimedPeer)

        let result = BLEIngressLinkRegistry.packetContext(
            for: packet,
            claimedSenderID: claimedPeer,
            boundPeerID: boundPeer,
            localPeerID: localPeer,
            directAnnounceTTL: 7
        )

        #expect(result == .failure(.directSenderMismatch(boundPeerID: boundPeer, claimedSenderID: claimedPeer)))
    }

    @Test
    func packetContextAllowsRequestSyncFromBoundPeer() throws {
        let localPeer = PeerID(str: "0011223344556677")
        let boundPeer = PeerID(str: "1122334455667788")
        let packet = makeRequestSyncPacket(sender: boundPeer)

        let context = try #require(trySuccess(BLEIngressLinkRegistry.packetContext(
            for: packet,
            claimedSenderID: boundPeer,
            boundPeerID: boundPeer,
            localPeerID: localPeer,
            directAnnounceTTL: 7
        )))

        #expect(context.receivedFromPeerID == boundPeer)
    }

    @Test
    func packetContextUsesBoundPeerForRSRValidation() throws {
        let localPeer = PeerID(str: "0011223344556677")
        let boundPeer = PeerID(str: "1122334455667788")
        let relayedSender = PeerID(str: "8899aabbccddeeff")
        var packet = makePacket(sender: relayedSender, timestamp: 1)
        packet.isRSR = true

        let context = try #require(trySuccess(BLEIngressLinkRegistry.packetContext(
            for: packet,
            claimedSenderID: relayedSender,
            boundPeerID: boundPeer,
            localPeerID: localPeer,
            directAnnounceTTL: 7
        )))

        #expect(context.receivedFromPeerID == boundPeer)
        #expect(context.validationPeerID == boundPeer)
    }

    @Test
    func packetContextAllowsSelfAuthoredRSRWithTTLZeroFromBoundPeer() throws {
        let localPeer = PeerID(str: "0011223344556677")
        let boundPeer = PeerID(str: "1122334455667788")
        var packet = makePacket(sender: localPeer, timestamp: 1)
        packet.isRSR = true
        packet.ttl = 0

        let context = try #require(trySuccess(BLEIngressLinkRegistry.packetContext(
            for: packet,
            claimedSenderID: localPeer,
            boundPeerID: boundPeer,
            localPeerID: localPeer,
            directAnnounceTTL: 7
        )))

        #expect(context.receivedFromPeerID == boundPeer)
        #expect(context.validationPeerID == boundPeer)
    }

    @Test
    func recordIfNewAccumulatesSecondaryLinksAndPeersWhilePreservingPrimary() {
        var registry = BLEIngressLinkRegistry()
        let packet = makePacket(sender: PeerID(str: "1122334455667788"), timestamp: 42)
        let firstPeer = PeerID(str: "1122334455667788")
        let secondPeer = PeerID(str: "8899aabbccddeeff")
        let now = ContinuousClock.now

        let first = registry.recordIfNew(packet, link: .central("c1"), peerID: firstPeer, now: now, lifetime: 3.0)
        let second = registry.recordIfNew(packet, link: .peripheral("p2"), peerID: secondPeer, now: now.advanced(by: .milliseconds(500)), lifetime: 3.0)
        #expect(first)
        #expect(!second)

        #expect(registry.link(for: packet) == .central("c1"))
        #expect(registry.peerID(for: packet) == firstPeer)
        #expect(registry.allLinks(for: packet) == Set([.central("c1"), .peripheral("p2")]))
        #expect(registry.allPeerIDs(for: packet) == Set([firstPeer, secondPeer]))

        registry.prune(now: now.advanced(by: .seconds(4)), lifetime: 3.0)
        #expect(registry.allLinks(for: packet).isEmpty)
        #expect(registry.allPeerIDs(for: packet).isEmpty)
    }

    @Test
    func recordIfNewClampsBackwardClockStepsAndSupportsInfiniteLifetime() {
        var registry = BLEIngressLinkRegistry()
        let peer = PeerID(str: "1122334455667788")
        let packetA = makePacket(sender: peer, timestamp: 10)
        let packetB = makePacket(sender: peer, timestamp: 11)
        let t0 = ContinuousClock.now

        let insertedA = registry.recordIfNew(packetA, link: .central("c1"), peerID: peer, now: t0.advanced(by: .seconds(10)), lifetime: 3.0)
        // Synthetic backward clock input clamps `packetB` to `t0 + 10s` rather than `t0 + 5s`,
        // so `packetB` remains inside its 3s window at `t0 + 13s`.
        let insertedB = registry.recordIfNew(packetB, link: .central("c1"), peerID: peer, now: t0.advanced(by: .seconds(5)), lifetime: 3.0)
        let duplicateAtBoundary = registry.recordIfNew(packetB, link: .peripheral("p2"), peerID: peer, now: t0.advanced(by: .seconds(13)), lifetime: 3.0)
        let expiredAfterWindow = registry.recordIfNew(packetB, link: .peripheral("p2"), peerID: peer, now: t0.advanced(by: .seconds(14)), lifetime: 3.0)
        let infiniteDuplicate = registry.recordIfNew(packetB, link: .central("c1"), peerID: peer, now: t0.advanced(by: .seconds(1_000)), lifetime: .infinity)

        #expect(insertedA)
        #expect(insertedB)
        #expect(!duplicateAtBoundary)
        #expect(expiredAfterWindow)
        #expect(!infiniteDuplicate)
    }

    @Test
    func verifiedDirectAnnounceCacheHonorsMonotonicTTLAndPrunesStorage() {
        let t0 = ContinuousClock.now
        let peerA = PeerID(str: "1122334455667788")
        let peerB = PeerID(str: "8899aabbccddeeff")
        var owners = BLEVerifiedDirectAnnounceCache(capacity: 2, ttl: 60, origin: t0)

        owners.record(messageID: "msg-a", owner: peerA, now: t0.advanced(by: .seconds(10)))
        let liveAtBoundary = owners.owner(for: "msg-a", now: t0.advanced(by: .seconds(70)))
        let expiredPastBoundary = owners.owner(for: "msg-a", now: t0.advanced(by: .milliseconds(70_001)))
        // Once observed expired, a synthetic backward read cannot resurrect the entry.
        let afterBackwardRead = owners.owner(for: "msg-a", now: t0.advanced(by: .seconds(50)))
        #expect(liveAtBoundary == peerA)
        #expect(expiredPastBoundary == nil)
        #expect(afterBackwardRead == nil)
        #expect(owners.countForTesting == 1)

        owners.pruneExpired(now: t0.advanced(by: .seconds(71)))
        #expect(owners.countForTesting == 0)

        // Synthetic backward clock input clamps `"msg-a"` to `t0 + 100s` (not `t0 + 80s`),
        // keeping `"msg-a"` live at `t0 + 160s` and expiring it at `t0 + 161s`.
        owners.record(messageID: "msg-b", owner: peerB, now: t0.advanced(by: .seconds(100)))
        owners.record(messageID: "msg-a", owner: peerA, now: t0.advanced(by: .seconds(80)))
        let clampedLiveA = owners.owner(for: "msg-a", now: t0.advanced(by: .seconds(160)))
        let liveB = owners.owner(for: "msg-b", now: t0.advanced(by: .seconds(160)))
        let clampedExpiredA = owners.owner(for: "msg-a", now: t0.advanced(by: .seconds(161)))
        #expect(clampedLiveA == peerA)
        #expect(liveB == peerB)
        #expect(clampedExpiredA == nil)

        owners.removeAll()
        #expect(owners.countForTesting == 0)
    }
}

private func makePacket(sender: PeerID, timestamp: UInt64) -> BitchatPacket {
    BitchatPacket(
        type: MessageType.message.rawValue,
        senderID: Data(hexString: sender.id) ?? Data(),
        recipientID: nil,
        timestamp: timestamp,
        payload: Data("hello".utf8),
        signature: nil,
        ttl: 3
    )
}

private func makeRequestSyncPacket(sender: PeerID) -> BitchatPacket {
    BitchatPacket(
        type: MessageType.requestSync.rawValue,
        senderID: Data(hexString: sender.id) ?? Data(),
        recipientID: nil,
        timestamp: 1,
        payload: Data(),
        signature: nil,
        ttl: 0
    )
}

private func makeAnnouncePacket(sender: PeerID, ttl: UInt8) -> BitchatPacket {
    BitchatPacket(
        type: MessageType.announce.rawValue,
        senderID: Data(hexString: sender.id) ?? Data(),
        recipientID: nil,
        timestamp: 1,
        payload: Data(),
        signature: nil,
        ttl: ttl
    )
}

private func trySuccess(_ result: Result<BLEIngressPacketContext, BLEIngressRejection>) -> BLEIngressPacketContext? {
    guard case .success(let context) = result else {
        return nil
    }
    return context
}
