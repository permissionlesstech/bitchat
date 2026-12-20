//
// MessageRouterTests.swift
// bitchatTests
//
// Tests for MessageRouter transport selection and outbox behavior.
//

import Combine
import Testing
import Foundation
import BitFoundation
@testable import bitchat

struct MessageRouterTests {

    @Test @MainActor
    func sendPrivate_usesReachableTransport() async {
        let peerID = PeerID(str: "0000000000000001")
        let transportA = MockTransport()
        let transportB = MockTransport()
        transportB.reachablePeers.insert(peerID)

        let router = MessageRouter(transports: [transportA, transportB])
        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "m1")

        #expect(transportA.sentPrivateMessages.isEmpty)
        #expect(transportB.sentPrivateMessages.count == 1)
    }

    @Test @MainActor
    func sendPrivate_queuesThenFlushesWhenReachable() async {
        let peerID = PeerID(str: "0000000000000002")
        let transport = MockTransport()

        let router = MessageRouter(transports: [transport])
        router.sendPrivate("Queued", to: peerID, recipientNickname: "Peer", messageID: "m2")

        #expect(transport.sentPrivateMessages.isEmpty)

        transport.reachablePeers.insert(peerID)
        router.flushOutbox(for: peerID)

        #expect(transport.sentPrivateMessages.count == 1)
    }

    @Test @MainActor
    func sendPrivate_prefersConnectedTransportOverEarlierReachableOne() async {
        let peerID = PeerID(str: "0000000000000005")
        let reachableOnly = MockTransport()
        reachableOnly.reachablePeers.insert(peerID)
        let connected = MockTransport()
        connected.connectedPeers.insert(peerID)
        connected.reachablePeers.insert(peerID)

        let router = MessageRouter(transports: [reachableOnly, connected])
        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "m5")

        #expect(reachableOnly.sentPrivateMessages.isEmpty)
        #expect(connected.sentPrivateMessages.count == 1)
    }

    @Test @MainActor
    func sendPrivate_reachableOnlySendRetainsUntilDeliveryAck() async {
        let peerID = PeerID(str: "0000000000000006")
        let transport = MockTransport()
        transport.reachablePeers.insert(peerID)

        let router = MessageRouter(transports: [transport])
        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "m6")
        #expect(transport.sentPrivateMessages.count == 1)

        // No ack yet: a flush retries over the weak signal.
        router.flushOutbox(for: peerID)
        #expect(transport.sentPrivateMessages.count == 2)

        // Ack clears the retained copy; later flushes stop resending.
        router.markDelivered("m6")
        router.flushOutbox(for: peerID)
        #expect(transport.sentPrivateMessages.count == 2)
    }

    @Test @MainActor
    func peerBoundDeliveryAckCannotClearAnotherPeersRetainedMessage() async {
        let intendedPeer = PeerID(str: "0000000000000023")
        let otherPeer = PeerID(str: "0000000000000024")
        let transport = MockTransport()
        transport.reachablePeers = [intendedPeer, otherPeer]

        let router = MessageRouter(transports: [transport])
        router.sendPrivate(
            "Secret",
            to: intendedPeer,
            recipientNickname: "Intended",
            messageID: "peer-bound-ack"
        )
        #expect(transport.sentPrivateMessages.count == 1)

        // Even a receipt arriving over another authenticated conversation
        // must not terminalize the intended peer's retained retry.
        router.markDelivered("peer-bound-ack", from: [otherPeer])
        router.flushOutbox(for: intendedPeer)
        #expect(transport.sentPrivateMessages.count == 2)

        router.markDelivered("peer-bound-ack", from: [intendedPeer])
        router.flushOutbox(for: intendedPeer)
        #expect(transport.sentPrivateMessages.count == 2)
    }

    @Test @MainActor
    func sendPrivate_connectedSecureSendRetainsUntilDeliveryAck() async {
        let peerID = PeerID(str: "0000000000000007")
        let transport = MockTransport()
        transport.connectedPeers.insert(peerID)
        transport.reachablePeers.insert(peerID)
        transport.securePeers = [peerID]

        let router = MessageRouter(transports: [transport])
        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "m7")
        #expect(transport.sentPrivateMessages.count == 1)

        // A newly authenticated/replacement session retries the retained
        // message instead of losing the first ciphertext to a stale session.
        router.retrySecurePrivateMessagesAfterAuthentication(for: [peerID])
        #expect(transport.sentPrivateMessages.count == 2)

        router.markDelivered("m7")
        router.retrySecurePrivateMessagesAfterAuthentication(for: [peerID])
        #expect(transport.sentPrivateMessages.count == 2)
    }

    @Test @MainActor
    func authenticationRetry_matchesStableOutboxAliasWithoutDoubleSending() async {
        let shortPeerID = PeerID(str: "0000000000000019")
        let stablePeerID = PeerID(hexData: Data(repeating: 0x19, count: 32))
        let transport = MockTransport()
        transport.connectedPeers.insert(stablePeerID)
        transport.securePeers = [stablePeerID]

        let router = MessageRouter(transports: [transport])
        router.sendPrivate("Hello", to: stablePeerID, recipientNickname: "Peer", messageID: "alias-retry")

        router.retrySecurePrivateMessagesAfterAuthentication(for: [shortPeerID, stablePeerID, stablePeerID])

        #expect(transport.sentPrivateMessages.map(\.messageID) == ["alias-retry", "alias-retry"])
        #expect(transport.sentPrivateMessages.allSatisfy { $0.peerID == stablePeerID })
    }

    @Test @MainActor
    func authenticationRetry_preservesFIFOAcrossSplitAliases() async {
        let shortPeerID = PeerID(str: "0000000000000022")
        let stablePeerID = PeerID(hexData: Data(repeating: 0x22, count: 32))
        let transport = MockTransport()
        transport.connectedPeers = [shortPeerID, stablePeerID]
        transport.securePeers = [shortPeerID, stablePeerID]
        let clock = MutableTestClock()
        let router = MessageRouter(transports: [transport], now: { clock.now })

        // The older message lives under the stable key, even though the auth
        // callback supplies the ephemeral alias first.
        router.sendPrivate("Older", to: stablePeerID, recipientNickname: "Peer", messageID: "fifo-old")
        clock.now = clock.now.addingTimeInterval(1)
        router.sendPrivate("Newer", to: shortPeerID, recipientNickname: "Peer", messageID: "fifo-new")
        transport.resetRecordings()

        router.retrySecurePrivateMessagesAfterAuthentication(for: [shortPeerID, stablePeerID])

        #expect(transport.sentPrivateMessages.map(\.messageID) == ["fifo-old", "fifo-new"])
        #expect(transport.sentPrivateMessages.map(\.peerID) == [stablePeerID, shortPeerID])
    }

    @Test @MainActor
    func authenticationRetry_doesNotDuplicateNormalPendingHandshakeSend() async {
        let peerID = PeerID(str: "0000000000000020")
        let transport = MockTransport()
        transport.connectedPeers.insert(peerID)
        transport.securePeers = []

        let router = MessageRouter(transports: [transport])
        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "normal-handshake")
        #expect(transport.sentPrivateMessages.count == 1)

        // BLE owns this pending send and drains it after authentication. Once
        // the session becomes secure, the router's targeted auth retry must
        // stay silent instead of producing a second copy.
        transport.securePeers = [peerID]
        router.retrySecurePrivateMessagesAfterAuthentication(for: [peerID])
        #expect(transport.sentPrivateMessages.count == 1)

        router.markDelivered("normal-handshake")
    }

    @Test @MainActor
    func authenticationRetry_scopesCollidingMessageIDsByPeer() async {
        let securePeer = PeerID(str: "0000000000000025")
        let pendingPeer = PeerID(str: "0000000000000026")
        let transport = MockTransport()
        transport.connectedPeers = [securePeer, pendingPeer]
        transport.securePeers = [securePeer]

        let router = MessageRouter(transports: [transport])
        let promotedID = "collision-promoted"
        let clearedID = "collision-cleared"

        // Pending B then secure A: an ID-global marker falsely promotes B.
        router.sendPrivate(
            "pending promoted",
            to: pendingPeer,
            recipientNickname: "Pending",
            messageID: promotedID
        )
        router.sendPrivate(
            "secure promoted",
            to: securePeer,
            recipientNickname: "Secure",
            messageID: promotedID
        )

        // Secure A then pending B: an ID-global removal falsely clears A.
        router.sendPrivate(
            "secure cleared",
            to: securePeer,
            recipientNickname: "Secure",
            messageID: clearedID
        )
        router.sendPrivate(
            "pending cleared",
            to: pendingPeer,
            recipientNickname: "Pending",
            messageID: clearedID
        )

        transport.resetRecordings()
        transport.securePeers = [securePeer, pendingPeer]

        router.retrySecurePrivateMessagesAfterAuthentication(for: [pendingPeer])
        #expect(transport.sentPrivateMessages.isEmpty)

        router.retrySecurePrivateMessagesAfterAuthentication(for: [securePeer])
        #expect(transport.sentPrivateMessages.count == 2)
        #expect(Set(transport.sentPrivateMessages.map(\.messageID)) == [promotedID, clearedID])
        #expect(transport.sentPrivateMessages.allSatisfy { $0.peerID == securePeer })
    }

    @Test(arguments: [true, false]) @MainActor
    func authenticationRetry_doesNotDuplicateMessageRequeuedByBLEForHandshake(stillConnected: Bool) async {
        let peerID = PeerID(str: "0000000000000021")
        let transport = MockTransport()
        transport.connectedPeers.insert(peerID)
        transport.securePeers = [peerID]

        let router = MessageRouter(transports: [transport])
        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "session-lost")
        #expect(transport.sentPrivateMessages.count == 1)

        // The session disappears before a normal outbox flush. That send is
        // now owned by BLE's pending-handshake queue, so it clears the
        // router's secure-auth retry marker. It may still be reachable
        // through a mesh hop even when the direct link has dropped.
        transport.securePeers = []
        if !stillConnected {
            transport.connectedPeers.remove(peerID)
            transport.reachablePeers.insert(peerID)
        }
        router.flushOutbox(for: peerID)
        #expect(transport.sentPrivateMessages.count == 2)

        transport.connectedPeers.insert(peerID)
        transport.securePeers = [peerID]
        router.retrySecurePrivateMessagesAfterAuthentication(for: [peerID])
        #expect(transport.sentPrivateMessages.count == 2)

        router.markDelivered("session-lost")
    }

    @Test @MainActor
    func sendPrivate_fastDeliveryAckCannotRaceAheadOfRetention() async {
        let peerID = PeerID(str: "0000000000000017")
        let transport = MockTransport()
        transport.connectedPeers.insert(peerID)
        transport.securePeers = [peerID]

        let router = MessageRouter(transports: [transport])
        transport.onSendPrivateMessage = { messageID in
            router.markDelivered(messageID)
        }

        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "fast-ack")
        #expect(transport.sentPrivateMessages.map(\.messageID) == ["fast-ack"])

        transport.onSendPrivateMessage = nil
        router.flushOutbox(for: peerID)
        #expect(transport.sentPrivateMessages.map(\.messageID) == ["fast-ack"])
    }

    @Test @MainActor
    func flushOutbox_synchronousAckDoesNotResurrectSnapshotEntry() async {
        let peerID = PeerID(str: "0000000000000018")
        let transport = MockTransport()
        transport.connectedPeers.insert(peerID)
        transport.securePeers = [peerID]

        let router = MessageRouter(transports: [transport])
        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "flush-fast-ack")
        transport.onSendPrivateMessage = { messageID in
            router.markDelivered(messageID)
        }

        router.flushOutbox(for: peerID)
        #expect(transport.sentPrivateMessages.count == 2)

        transport.onSendPrivateMessage = nil
        router.flushOutbox(for: peerID)
        #expect(transport.sentPrivateMessages.count == 2)
    }

    @Test @MainActor
    func flushOutbox_dropsUnackedMessageAfterAttemptCap() async {
        let peerID = PeerID(str: "0000000000000008")
        let transport = MockTransport()
        transport.reachablePeers.insert(peerID)

        let router = MessageRouter(transports: [transport])
        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "m8")

        for _ in 0..<10 {
            router.flushOutbox(for: peerID)
        }

        // Initial send plus capped resends; never unbounded.
        #expect(transport.sentPrivateMessages.count == 8)
    }

    // MARK: - Drop visibility (onMessageDropped)

    @Test @MainActor
    func flushOutbox_attemptCapDropInvokesOnMessageDropped() async {
        let peerID = PeerID(str: "0000000000000009")
        let transport = MockTransport()
        transport.reachablePeers.insert(peerID)

        let router = MessageRouter(transports: [transport])
        var dropped: [(messageID: String, peerID: PeerID)] = []
        router.onMessageDropped = { dropped.append(($0, $1)) }

        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "m9")
        for _ in 0..<10 {
            router.flushOutbox(for: peerID)
        }

        #expect(dropped.count == 1)
        #expect(dropped.first?.messageID == "m9")
        #expect(dropped.first?.peerID == peerID)
    }

    @Test @MainActor
    func flushOutbox_ttlExpiryInvokesOnMessageDroppedAndDoesNotResend() async {
        let peerID = PeerID(str: "000000000000000a")
        let transport = MockTransport()
        let clock = MutableTestClock()

        let router = MessageRouter(transports: [transport], now: { clock.now })
        var dropped: [String] = []
        router.onMessageDropped = { messageID, _ in dropped.append(messageID) }

        // No reachable transport: the message is queued, never sent.
        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "m10")
        #expect(transport.sentPrivateMessages.isEmpty)

        // Past the 24h TTL the flush must drop it (visibly), not send it.
        clock.now = clock.now.addingTimeInterval(24 * 60 * 60 + 1)
        transport.reachablePeers.insert(peerID)
        router.flushOutbox(for: peerID)

        #expect(dropped == ["m10"])
        #expect(transport.sentPrivateMessages.isEmpty)

        // The drop is final: nothing is retained for later flushes.
        router.flushOutbox(for: peerID)
        #expect(dropped == ["m10"])
    }

    @Test @MainActor
    func cleanupExpiredMessages_invokesOnMessageDroppedForExpiredOnly() async {
        let peerID = PeerID(str: "000000000000000b")
        let transport = MockTransport()
        let clock = MutableTestClock()

        let router = MessageRouter(transports: [transport], now: { clock.now })
        var dropped: [String] = []
        router.onMessageDropped = { messageID, _ in dropped.append(messageID) }

        router.sendPrivate("Old", to: peerID, recipientNickname: "Peer", messageID: "m11-old")
        clock.now = clock.now.addingTimeInterval(24 * 60 * 60 - 60)
        router.sendPrivate("Fresh", to: peerID, recipientNickname: "Peer", messageID: "m11-fresh")
        clock.now = clock.now.addingTimeInterval(120)

        router.cleanupExpiredMessages()

        #expect(dropped == ["m11-old"])

        // The fresh message survived and still flushes once reachable.
        transport.reachablePeers.insert(peerID)
        router.flushOutbox(for: peerID)
        #expect(transport.sentPrivateMessages.map(\.messageID) == ["m11-fresh"])
    }

    @Test @MainActor
    func cleanupExpiredMessages_preservesRetryStartedByDropCallback() {
        let peer = PeerID(str: "000000000000000b")
        let transport = MockTransport()
        let clock = MutableTestClock()
        let router = MessageRouter(transports: [transport], now: { clock.now })
        for id in ["first", "second"] {
            router.sendPrivate("Old", to: peer, recipientNickname: "Peer", messageID: id)
        }
        clock.now = clock.now.addingTimeInterval(PrivateMessageRetention.lifetime + 1)
        transport.connectedPeers = [peer]
        transport.securePeers = [peer]
        var dropped: [String] = []
        router.onMessageDropped = { [weak router] id, recipient in
            dropped.append(id)
            if id == "first" {
                router?.sendPrivate("Retry", to: recipient, recipientNickname: "Peer", messageID: "second")
            }
        }

        router.cleanupExpiredMessages()
        #expect(dropped == ["first"])
        router.retrySecurePrivateMessagesAfterAuthentication(for: [peer])
        #expect(transport.sentPrivateMessages.map(\.messageID) == ["second", "second"])
    }

    @Test @MainActor
    func enqueue_perPeerOverflowEvictionInvokesOnMessageDropped() async {
        let peerID = PeerID(str: "000000000000000c")
        let transport = MockTransport()

        let router = MessageRouter(transports: [transport])
        var dropped: [String] = []
        router.onMessageDropped = { messageID, _ in dropped.append(messageID) }

        // No reachable transport: everything queues. The cap is 100 per peer,
        // so the 101st enqueue evicts the oldest.
        for i in 0...100 {
            router.sendPrivate("Hello \(i)", to: peerID, recipientNickname: "Peer", messageID: "q\(i)")
        }

        #expect(dropped == ["q0"])
    }

    @Test @MainActor
    func sendReadReceipt_usesReachableTransport() async {
        let peerID = PeerID(str: "0000000000000003")
        let transport = MockTransport()
        transport.reachablePeers.insert(peerID)

        let router = MessageRouter(transports: [transport])
        let receipt = ReadReceipt(originalMessageID: "m3", readerID: transport.myPeerID, readerNickname: "Me")
        router.sendReadReceipt(receipt, to: peerID)

        #expect(transport.sentReadReceipts.count == 1)
    }

    @Test @MainActor
    func sendReadReceipt_prefersSecurelyDeliverableTransportOverStaleReachable() async {
        let peerID = PeerID(str: "0000000000000003")
        let staleBLE = MockTransport()
        staleBLE.reachablePeers.insert(peerID)
        staleBLE.securePeers = [] // e.g. 60s stale BLE retention window, no active session

        let liveNostr = MockTransport()
        liveNostr.reachablePeers.insert(peerID)
        liveNostr.securePeers = [peerID] // relay connected and ready

        let router = MessageRouter(transports: [staleBLE, liveNostr])
        let receipt = ReadReceipt(originalMessageID: "m-prefer-live", readerID: staleBLE.myPeerID, readerNickname: "Me")
        let routed = router.sendReadReceipt(receipt, to: peerID)

        #expect(routed)
        #expect(staleBLE.sentReadReceipts.isEmpty)
        #expect(liveNostr.sentReadReceipts.map(\.receipt.originalMessageID) == ["m-prefer-live"])
    }

    @Test @MainActor
    func sendFavoriteNotification_usesConnectedOrReachable() async {
        let peerID = PeerID(str: "0000000000000004")
        let transport = MockTransport()
        transport.reachablePeers.insert(peerID)

        let router = MessageRouter(transports: [transport])
        router.sendFavoriteNotification(to: peerID, isFavorite: true)

        #expect(transport.sentFavoriteNotifications.count == 1)
    }

    // MARK: - Courier deposits

    private static func snapshot(_ peerID: PeerID, key: Data, verified: Bool) -> TransportPeerSnapshot {
        TransportPeerSnapshot(
            peerID: peerID,
            nickname: "peer",
            isConnected: true,
            noisePublicKey: key,
            lastSeen: Date(),
            isVerified: verified
        )
    }

    /// Directory that resolves one offline recipient and treats a fixed key
    /// set as mutual favorites.
    private static func directory(recipient: PeerID, recipientKey: Data, favoriteKeys: Set<Data> = []) -> CourierDirectory {
        CourierDirectory(
            noiseKey: { peerID in peerID == recipient ? recipientKey : nil },
            isTrustedCourier: { favoriteKeys.contains($0) }
        )
    }

    @Test @MainActor
    func sendPrivate_depositsWithVerifiedStrangerWhenNoFavoriteAround() async {
        let recipient = PeerID(str: "00000000000000aa")
        let recipientKey = Data(repeating: 0xBB, count: 32)
        let courier = PeerID(str: "00000000000000cc")
        let courierKey = Data(repeating: 0xCC, count: 32)

        let transport = MockTransport()
        transport.connectedPeers.insert(courier)
        transport.updatePeerSnapshots([Self.snapshot(courier, key: courierKey, verified: true)])

        let router = MessageRouter(
            transports: [transport],
            courierDirectory: Self.directory(recipient: recipient, recipientKey: recipientKey)
        )
        router.sendPrivate("Hello", to: recipient, recipientNickname: "Peer", messageID: "cv1")

        #expect(transport.sentCourierMessages.count == 1)
        #expect(transport.sentCourierMessages.first?.couriers == [courier])
    }

    @Test @MainActor
    func sendPrivate_neverDepositsWithUnverifiedStranger() async {
        let recipient = PeerID(str: "00000000000000aa")
        let courier = PeerID(str: "00000000000000cc")

        let transport = MockTransport()
        transport.connectedPeers.insert(courier)
        transport.updatePeerSnapshots([Self.snapshot(courier, key: Data(repeating: 0xCC, count: 32), verified: false)])

        let router = MessageRouter(
            transports: [transport],
            courierDirectory: Self.directory(recipient: recipient, recipientKey: Data(repeating: 0xBB, count: 32))
        )
        router.sendPrivate("Hello", to: recipient, recipientNickname: "Peer", messageID: "cv2")

        #expect(transport.sentCourierMessages.isEmpty)
    }

    @Test @MainActor
    func sendPrivate_prefersFavoriteCouriersOverVerifiedOnes() async {
        let recipient = PeerID(str: "00000000000000aa")
        let recipientKey = Data(repeating: 0xBB, count: 32)
        let favorite = PeerID(str: "00000000000000f0")
        let favoriteKey = Data(repeating: 0xF0, count: 32)
        var snapshots = [Self.snapshot(favorite, key: favoriteKey, verified: false)]
        let transport = MockTransport()
        transport.connectedPeers.insert(favorite)
        // Three verified strangers compete for the three courier slots.
        for byte: UInt8 in [0xC1, 0xC2, 0xC3] {
            let peer = PeerID(str: String(format: "00000000000000%02x", byte))
            transport.connectedPeers.insert(peer)
            snapshots.append(Self.snapshot(peer, key: Data(repeating: byte, count: 32), verified: true))
        }
        transport.updatePeerSnapshots(snapshots)

        let router = MessageRouter(
            transports: [transport],
            courierDirectory: Self.directory(recipient: recipient, recipientKey: recipientKey, favoriteKeys: [favoriteKey])
        )
        router.sendPrivate("Hello", to: recipient, recipientNickname: "Peer", messageID: "cv3")

        let couriers = transport.sentCourierMessages.first?.couriers ?? []
        #expect(couriers.count == 3)
        #expect(couriers.contains(favorite))
    }

    /// Residual gap after the rotation-heal containment: a replayed "direct"
    /// announce (TTL is unsigned) can bind an absent victim's peer ID to the
    /// replayer's link, leaving the victim "connected" on a link whose Noise
    /// handshake can never complete. The connected fast-path must not trust
    /// that outright: the send still goes out (a genuine link finishes the
    /// handshake), but a copy is retained and a sealed copy goes to couriers
    /// so nothing is silently lost.
    @Test @MainActor
    func sendPrivate_connectedWithoutSecureSessionRetainsAndDepositsWithCourier() async {
        let victim = PeerID(str: "00000000000000aa")
        let victimKey = Data(repeating: 0xBB, count: 32)
        let courier = PeerID(str: "00000000000000cc")
        let courierKey = Data(repeating: 0xCC, count: 32)

        let transport = MockTransport()
        transport.connectedPeers.insert(victim)
        transport.connectedPeers.insert(courier)
        transport.securePeers = [] // no established Noise session with anyone
        transport.updatePeerSnapshots([Self.snapshot(courier, key: courierKey, verified: true)])

        let router = MessageRouter(
            transports: [transport],
            courierDirectory: Self.directory(recipient: victim, recipientKey: victimKey)
        )
        router.sendPrivate("Hello", to: victim, recipientNickname: "Peer", messageID: "cs1")

        // The send is still attempted (it kicks the handshake on a genuine
        // link) but not trusted outright: a courier gets a sealed copy now …
        #expect(transport.sentPrivateMessages.map(\.messageID) == ["cs1"])
        #expect(transport.sentCourierMessages.count == 1)
        #expect(transport.sentCourierMessages.first?.messageID == "cs1")
        #expect(transport.sentCourierMessages.first?.recipientNoiseKey == victimKey)
        #expect(transport.sentCourierMessages.first?.couriers == [courier])

        // … and the retained copy keeps flushing until a delivery ack — a
        // flush over the insecure link must resend without dropping it.
        router.flushOutbox(for: victim)
        router.flushOutbox(for: victim)
        #expect(transport.sentPrivateMessages.count == 3)
        router.markDelivered("cs1")
        router.flushOutbox(for: victim)
        #expect(transport.sentPrivateMessages.count == 3)
    }

    /// Flushes over a connected-but-insecure link never count toward the
    /// attempt-cap drop: the message was actually transmitted over a live
    /// link, so a peer whose Noise handshake stalls across reconnect flapping
    /// must not burn through the cap and lose the store-and-forward copy the
    /// secure-session gate exists to preserve. Retention stays bounded by
    /// the 24h outbox TTL and the per-peer FIFO cap; an ack clears it.
    @Test @MainActor
    func flushOutbox_connectedInsecureFlushesNeverDropTheRetainedCopy() async {
        let peerID = PeerID(str: "00000000000000ac")
        let transport = MockTransport()
        transport.connectedPeers.insert(peerID)
        transport.securePeers = [] // handshake never completes

        let router = MessageRouter(transports: [transport])
        var dropped: [String] = []
        router.onMessageDropped = { messageID, _ in dropped.append(messageID) }

        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "ci1")

        // Well past maxSendAttempts (8): every flush resends, none drops.
        for _ in 0..<10 {
            router.flushOutbox(for: peerID)
        }
        #expect(dropped.isEmpty)
        #expect(transport.sentPrivateMessages.count == 11)

        // The copy is still retained and an ack still clears it.
        router.markDelivered("ci1")
        router.flushOutbox(for: peerID)
        #expect(transport.sentPrivateMessages.count == 11)
    }

    @Test @MainActor
    func authenticationRetry_capsActualSecureTransmissions() async {
        let peerID = PeerID(str: "00000000000000ad")
        let transport = MockTransport()
        transport.connectedPeers.insert(peerID)
        transport.securePeers = [peerID]

        let router = MessageRouter(transports: [transport])
        var dropped: [String] = []
        router.onMessageDropped = { messageID, _ in dropped.append(messageID) }

        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "secure-retry")
        for _ in 0..<10 {
            router.retrySecurePrivateMessagesAfterAuthentication(for: [peerID])
        }

        #expect(dropped == ["secure-retry"])
        #expect(transport.sentPrivateMessages.count == 8)
    }

    /// With an established secure session the connected fast-path sends
    /// immediately and never leaks to couriers, but retains a local encrypted
    /// outbox copy until the peer confirms receipt.
    @Test @MainActor
    func sendPrivate_connectedWithSecureSessionRetainsLocallyWithoutCourier() async {
        let peerID = PeerID(str: "00000000000000ab")
        let peerKey = Data(repeating: 0xAB, count: 32)
        let courier = PeerID(str: "00000000000000cc")

        let transport = MockTransport()
        transport.connectedPeers.insert(peerID)
        transport.connectedPeers.insert(courier)
        transport.securePeers = [peerID]
        transport.updatePeerSnapshots([Self.snapshot(courier, key: Data(repeating: 0xCC, count: 32), verified: true)])

        let router = MessageRouter(
            transports: [transport],
            courierDirectory: Self.directory(recipient: peerID, recipientKey: peerKey)
        )
        router.sendPrivate("Hello", to: peerID, recipientNickname: "Peer", messageID: "cs2")

        #expect(transport.sentPrivateMessages.map(\.messageID) == ["cs2"])
        #expect(transport.sentCourierMessages.isEmpty)
        router.flushOutbox(for: peerID)
        #expect(transport.sentPrivateMessages.count == 2)
        #expect(transport.sentCourierMessages.isEmpty)
        router.markDelivered("cs2")
        router.flushOutbox(for: peerID)
        #expect(transport.sentPrivateMessages.count == 2)
    }

    @Test @MainActor
    func courierBecameAvailable_retriesDepositOnceWithoutDoubleBurn() async {
        let recipient = PeerID(str: "00000000000000aa")
        let recipientKey = Data(repeating: 0xBB, count: 32)
        let courier = PeerID(str: "00000000000000cc")
        let courierKey = Data(repeating: 0xCC, count: 32)

        let transport = MockTransport()
        let router = MessageRouter(
            transports: [transport],
            courierDirectory: Self.directory(recipient: recipient, recipientKey: recipientKey)
        )
        // Nobody around at send time: the message just queues.
        router.sendPrivate("Hello", to: recipient, recipientNickname: "Peer", messageID: "cr1")
        #expect(transport.sentCourierMessages.isEmpty)

        // A verified courier appears later: the deposit retries.
        transport.connectedPeers.insert(courier)
        transport.updatePeerSnapshots([Self.snapshot(courier, key: courierKey, verified: true)])
        router.courierBecameAvailable(courier)
        #expect(transport.sentCourierMessages.count == 1)
        #expect(transport.sentCourierMessages.first?.couriers == [courier])

        // The same courier reconnecting does not receive the same mail twice.
        router.courierBecameAvailable(courier)
        #expect(transport.sentCourierMessages.count == 1)
    }

    @Test @MainActor
    func enqueueReplacementCarriesOverDepositedCourierKeys() async {
        // Re-sending a queued message ID replaces the outbox entry; the
        // replacement must inherit which couriers already carry the message,
        // or the deposit retry re-burns the same courier slots (duplicate
        // sealed copies to the same peer).
        let recipient = PeerID(str: "00000000000000aa")
        let recipientKey = Data(repeating: 0xBB, count: 32)
        let courier = PeerID(str: "00000000000000cc")
        let courierKey = Data(repeating: 0xCC, count: 32)

        let transport = MockTransport()
        transport.connectedPeers.insert(courier)
        transport.updatePeerSnapshots([Self.snapshot(courier, key: courierKey, verified: true)])

        let router = MessageRouter(
            transports: [transport],
            courierDirectory: Self.directory(recipient: recipient, recipientKey: recipientKey)
        )
        router.sendPrivate("Hello", to: recipient, recipientNickname: "Peer", messageID: "ck1")
        #expect(transport.sentCourierMessages.count == 1)

        // Same message ID re-sent (e.g. a resend while still queued): the
        // courier already carrying it must not receive a second copy.
        router.sendPrivate("Hello", to: recipient, recipientNickname: "Peer", messageID: "ck1")
        #expect(transport.sentCourierMessages.count == 1)
    }

    @Test @MainActor
    func courierBecameAvailable_ignoresTheRecipientThemselves() async {
        let recipient = PeerID(str: "00000000000000aa")
        let recipientKey = Data(repeating: 0xBB, count: 32)

        let transport = MockTransport()
        let router = MessageRouter(
            transports: [transport],
            courierDirectory: Self.directory(recipient: recipient, recipientKey: recipientKey)
        )
        router.sendPrivate("Hello", to: recipient, recipientNickname: "Peer", messageID: "cr2")

        // The recipient connecting is a flush, not a courier opportunity.
        transport.connectedPeers.insert(recipient)
        transport.updatePeerSnapshots([Self.snapshot(recipient, key: recipientKey, verified: true)])
        router.courierBecameAvailable(recipient)
        #expect(transport.sentCourierMessages.isEmpty)
    }

    @Test @MainActor
    func bridgeDepositMarksSentOnlyAfterConfirmedSendAndRetriesFailure() async {
        let recipient = PeerID(str: "00000000000000ba")
        let recipientKey = Data(repeating: 0xBA, count: 32)
        let transport = MockTransport()
        let router = MessageRouter(
            transports: [transport],
            courierDirectory: Self.directory(recipient: recipient, recipientKey: recipientKey)
        )
        var completions: [@MainActor (Bool) -> Void] = []
        router.bridgeCourierDeposit = { _, _, _, completion in
            completions.append(completion)
        }
        var carried: [String] = []
        var sent: [String] = []
        router.onMessageCarried = { messageID, _ in carried.append(messageID) }
        router.onMessageSent = { messageID, _ in sent.append(messageID) }

        router.sendPrivate("Hello", to: recipient, recipientNickname: "Peer", messageID: "bridge-ack")
        #expect(completions.count == 1)
        #expect(carried.isEmpty)
        #expect(sent.isEmpty)

        // Sweeps while the WebSocket write is pending must not duplicate it.
        router.retryBridgeCourierDeposits()
        #expect(completions.count == 1)

        completions.removeFirst()(false)
        #expect(carried.isEmpty)
        #expect(sent.isEmpty)

        // A failed socket write releases the in-flight slot for a real retry.
        // Confirmed relay acceptance marks `.sent` (never physical-friend `.carried`).
        router.retryBridgeCourierDeposits()
        #expect(completions.count == 1)
        completions.removeFirst()(true)
        #expect(sent == ["bridge-ack"])
        #expect(carried.isEmpty)
    }

    @Test @MainActor
    func bridgeDepositsScopeCollidingMessageIDsByRecipient() async {
        let firstRecipient = PeerID(str: "00000000000000b1")
        let secondRecipient = PeerID(str: "00000000000000b2")
        let firstKey = Data(repeating: 0xB1, count: 32)
        let secondKey = Data(repeating: 0xB2, count: 32)
        let recipientKeys = [
            firstRecipient: firstKey,
            secondRecipient: secondKey
        ]
        let router = MessageRouter(
            transports: [MockTransport()],
            courierDirectory: CourierDirectory(
                noiseKey: { recipientKeys[$0] },
                isTrustedCourier: { _ in false }
            )
        )
        var requestedKeys: [Data] = []
        var completions: [@MainActor (Bool) -> Void] = []
        router.bridgeCourierDeposit = { _, _, recipientKey, completion in
            requestedKeys.append(recipientKey)
            completions.append(completion)
        }
        var carriedPeers: [PeerID] = []
        var sentPeers: [PeerID] = []
        router.onMessageCarried = { _, peerID in carriedPeers.append(peerID) }
        router.onMessageSent = { _, peerID in sentPeers.append(peerID) }

        router.sendPrivate(
            "First",
            to: firstRecipient,
            recipientNickname: "First",
            messageID: "bridge-collision"
        )
        router.sendPrivate(
            "Second",
            to: secondRecipient,
            recipientNickname: "Second",
            messageID: "bridge-collision"
        )

        #expect(completions.count == 2)
        #expect(Set(requestedKeys) == [firstKey, secondKey])

        completions.forEach { $0(true) }
        #expect(Set(sentPeers) == [firstRecipient, secondRecipient])
        #expect(carriedPeers.isEmpty)
    }

    @Test("Disabling isNostrDeliveryAllowed blocks bridgeCourierDeposit while permitting physical BLE couriers, then deposits once Nostr reopens")
    @MainActor
    func bridgeCourierDepositRespectsIsNostrDeliveryAllowed() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let recipientKey = Data(repeating: 0xD1, count: 32)
        let recipientID = PeerID(hexData: recipientKey)
        let courierKey = Data(repeating: 0xD2, count: 32)
        let courierID = PeerID(publicKey: courierKey)
        let relaySubject = CurrentValueSubject<Bool, Never>(true)

        let relationship = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: recipientKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Alice",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(),
            lastUpdated: Date()
        )

        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [recipientKey: relationship] },
                favoriteStatusForNoiseKey: { key in key == recipientKey ? relationship : nil },
                favoriteStatusForPeerID: { id in
                    (id == recipientID || id == recipientID.toShort()) ? relationship : nil
                },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in completion(false) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        #expect(await TestHelpers.waitUntil({ nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))

        let ble = MockTransport()
        ble.connectedPeers.insert(courierID)
        ble.updatePeerSnapshots([
            Self.snapshot(courierID, key: courierKey, verified: true)
        ])

        let router = MessageRouter(
            transports: [ble, nostr],
            courierDirectory: Self.directory(recipient: recipientID, recipientKey: recipientKey)
        )
        var bridgeDeposits = 0
        router.bridgeCourierDeposit = { _, _, _, completion in
            bridgeDeposits += 1
            completion(true)
        }
        var allowNostr = false
        router.isNostrDeliveryAllowed = { allowNostr }

        // While Nostr delivery is disallowed, sendPrivate and retryBridgeCourierDeposits
        // must never publish internet bridge courier drops, while physical BLE couriers remain active.
        router.sendPrivate("offline mesh courier only", to: recipientID, recipientNickname: "Alice", messageID: "gated-bridge-1")
        router.retryBridgeCourierDeposits()
        #expect(bridgeDeposits == 0)
        #expect(ble.sentCourierMessages.count == 1)

        // When Nostr policy reopens while direct DM relays are temporarily offline, bridge deposit proceeds.
        relaySubject.send(false)
        #expect(await TestHelpers.waitUntil({ !nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))
        allowNostr = true
        router.retryBridgeCourierDeposits()
        #expect(bridgeDeposits == 1)
    }

    // MARK: - Outbox persistence

    @Test @MainActor
    func queuedMessagesSurviveRouterRestart() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-outbox-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "00000000000000dd")

        let transport = MockTransport()
        let router = MessageRouter(
            transports: [transport],
            outboxStore: MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        )
        router.sendPrivate("Survive", to: peerID, recipientNickname: "Peer", messageID: "p1")
        #expect(transport.sentPrivateMessages.isEmpty)

        // "App restart": a fresh router over the same store, peer now around.
        let transport2 = MockTransport()
        transport2.reachablePeers.insert(peerID)
        let router2 = MessageRouter(
            transports: [transport2],
            outboxStore: MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        )
        router2.flushOutbox(for: peerID)
        #expect(transport2.sentPrivateMessages.map(\.messageID) == ["p1"])
    }

    @Test @MainActor
    func deliveredMessagesDoNotResurrectAfterRestart() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-outbox-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "00000000000000de")

        let transport = MockTransport()
        let router = MessageRouter(
            transports: [transport],
            outboxStore: MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        )
        router.sendPrivate("Once", to: peerID, recipientNickname: "Peer", messageID: "p2")
        router.markDelivered("p2")

        let transport2 = MockTransport()
        transport2.reachablePeers.insert(peerID)
        let router2 = MessageRouter(
            transports: [transport2],
            outboxStore: MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        )
        router2.flushOutbox(for: peerID)
        #expect(transport2.sentPrivateMessages.isEmpty)
    }

    @Test @MainActor
    func scopedDeliveryAckClearsOnlySelectedPeerWhenMessageIDsCollide() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-outbox-scoped-ack-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let acknowledgedPeer = PeerID(str: "00000000000000d1")
        let otherPeer = PeerID(str: "00000000000000d2")
        let transport = MockTransport()
        let router = MessageRouter(
            transports: [transport],
            outboxStore: MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        )
        router.sendPrivate("For acknowledged peer", to: acknowledgedPeer, recipientNickname: "One", messageID: "shared-id")
        router.sendPrivate("For other peer", to: otherPeer, recipientNickname: "Two", messageID: "shared-id")

        #expect(router.markDelivered("shared-id", for: [acknowledgedPeer]))
        transport.reachablePeers.formUnion([acknowledgedPeer, otherPeer])
        router.flushOutbox(for: acknowledgedPeer)
        router.flushOutbox(for: otherPeer)

        #expect(transport.sentPrivateMessages.map(\.peerID) == [otherPeer])
        let persisted = MessageOutboxStore(keychain: keychain, fileURL: fileURL).load()
        #expect(persisted[acknowledgedPeer] == nil)
        #expect(persisted[otherPeer]?.map(\.messageID) == ["shared-id"])
    }

    @Test @MainActor
    func scopedAckWhileColdLoadIsLockedPreventsOnlyTargetPeerResurrection() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-locked-scoped-ack-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let acknowledgedPeer = PeerID(str: "00000000000000d3")
        let otherPeer = PeerID(str: "00000000000000d4")
        let durable = MessageOutboxStore.QueuedMessage(
            content: "Queued before reboot",
            nickname: "Peer",
            messageID: "shared-locked-id",
            timestamp: Date()
        )
        MessageOutboxStore(keychain: keychain, fileURL: fileURL).save([
            acknowledgedPeer: [durable],
            otherPeer: [durable]
        ])

        var protectedDataUnavailable = true
        let restoredStore = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )
        let transport = MockTransport()
        transport.reachablePeers.formUnion([acknowledgedPeer, otherPeer])
        let router = MessageRouter(transports: [transport], outboxStore: restoredStore)

        router.markDelivered(
            "shared-locked-id",
            from: [acknowledgedPeer]
        )
        protectedDataUnavailable = false
        restoredStore.retryDeferredLoad()
        await Task.yield()
        await Task.yield()

        #expect(transport.sentPrivateMessages.map(\.peerID) == [otherPeer])
        let persisted = MessageOutboxStore(keychain: keychain, fileURL: fileURL).load()
        #expect(persisted[acknowledgedPeer] == nil)
        #expect(persisted[otherPeer]?.map(\.messageID) == ["shared-locked-id"])
    }

    @Test @MainActor
    func protectedDataRecoveryMergesDurableAndLockedWakeMessagesIntoRouter() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-protected-data-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "00000000000000df")

        let durable = MessageOutboxStore.QueuedMessage(
            content: "Before reboot",
            nickname: "Peer",
            messageID: "durable",
            timestamp: Date()
        )
        MessageOutboxStore(keychain: keychain, fileURL: fileURL).save([peerID: [durable]])

        var protectedDataUnavailable = true
        let restoredStore = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )
        let transport = MockTransport()
        let router = MessageRouter(transports: [transport], outboxStore: restoredStore)
        router.sendPrivate("During wake", to: peerID, recipientNickname: "Peer", messageID: "wake")

        transport.reachablePeers.insert(peerID)
        protectedDataUnavailable = false
        restoredStore.retryDeferredLoad()
        // Recovery is delivered to the main actor without blocking the
        // protected-data notification callback.
        await Task.yield()
        await Task.yield()

        #expect(Set(transport.sentPrivateMessages.map(\.messageID)) == ["durable", "wake"])
    }

    @Test @MainActor
    func ackWhileColdLoadIsLockedDoesNotResurrectUnseenDurableMessage() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-locked-ack-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "00000000000000e0")
        let durable = MessageOutboxStore.QueuedMessage(
            content: "Already delivered",
            nickname: "Peer",
            messageID: "acked-while-locked",
            timestamp: Date()
        )
        MessageOutboxStore(keychain: keychain, fileURL: fileURL).save([peerID: [durable]])

        var protectedDataUnavailable = true
        let restoredStore = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )
        let transport = MockTransport()
        transport.reachablePeers.insert(peerID)
        let router = MessageRouter(transports: [transport], outboxStore: restoredStore)

        // The router's locked cold-load view is empty, but the ack still has
        // to suppress the durable message hidden on disk.
        router.markDelivered("acked-while-locked")
        protectedDataUnavailable = false
        restoredStore.retryDeferredLoad()
        await Task.yield()
        await Task.yield()

        #expect(transport.sentPrivateMessages.isEmpty)
        #expect(MessageOutboxStore(keychain: keychain, fileURL: fileURL).load().isEmpty)
    }

    @Test @MainActor
    func ackAfterRecoveryCaptureBeforeMainActorMergeCannotResurrectMessage() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-recovery-gap-ack-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "00000000000000e1")
        let durable = MessageOutboxStore.QueuedMessage(
            content: "Captured then acked",
            nickname: "Peer",
            messageID: "recovery-gap-ack",
            timestamp: Date()
        )
        MessageOutboxStore(keychain: keychain, fileURL: fileURL).save([peerID: [durable]])

        var protectedDataUnavailable = true
        let restoredStore = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )
        let transport = MockTransport()
        transport.reachablePeers.insert(peerID)
        let router = MessageRouter(transports: [transport], outboxStore: restoredStore)

        protectedDataUnavailable = false
        restoredStore.retryDeferredLoad() // captures recovery and queues MainActor merge
        router.markDelivered("recovery-gap-ack") // runs before that queued Task
        await Task.yield()
        await Task.yield()

        #expect(transport.sentPrivateMessages.isEmpty)
        #expect(MessageOutboxStore(keychain: keychain, fileURL: fileURL).load().isEmpty)
    }

    @Test @MainActor
    func enqueueAfterRecoveryCapturePreservesUnseenDurableAndNewMessages() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-recovery-gap-enqueue-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "00000000000000e2")
        let durable = MessageOutboxStore.QueuedMessage(
            content: "Before unlock",
            nickname: "Peer",
            messageID: "recovery-gap-durable",
            timestamp: Date()
        )
        MessageOutboxStore(keychain: keychain, fileURL: fileURL).save([peerID: [durable]])

        var protectedDataUnavailable = true
        let restoredStore = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )
        let transport = MockTransport()
        let router = MessageRouter(transports: [transport], outboxStore: restoredStore)

        protectedDataUnavailable = false
        restoredStore.retryDeferredLoad() // queues merge of the durable message
        router.sendPrivate("During gap", to: peerID, recipientNickname: "Peer", messageID: "recovery-gap-new")
        transport.reachablePeers.insert(peerID)
        await Task.yield()
        await Task.yield()

        #expect(Set(transport.sentPrivateMessages.map(\.messageID)) == ["recovery-gap-durable", "recovery-gap-new"])
        let relaunched = MessageOutboxStore(keychain: keychain, fileURL: fileURL).load()
        #expect(Set(relaunched[peerID]?.map(\.messageID) ?? []) == ["recovery-gap-durable", "recovery-gap-new"])
    }

    @Test @MainActor
    func removingKnownWakeMessageInRecoveryGapPreservesOnlyUnseenDurableState() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-recovery-gap-known-removal-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "00000000000000e3")
        let durable = MessageOutboxStore.QueuedMessage(
            content: "Unseen durable",
            nickname: "Peer",
            messageID: "recovery-gap-unseen",
            timestamp: Date()
        )
        MessageOutboxStore(keychain: keychain, fileURL: fileURL).save([peerID: [durable]])

        var protectedDataUnavailable = true
        let restoredStore = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            }
        )
        let transport = MockTransport()
        let router = MessageRouter(transports: [transport], outboxStore: restoredStore)
        router.sendPrivate("Known wake", to: peerID, recipientNickname: "Peer", messageID: "recovery-gap-known")

        protectedDataUnavailable = false
        restoredStore.retryDeferredLoad() // captures unseen durable + known wake

        // A secure direct retry followed by its delivery ack removes the wake
        // message before recovery's MainActor merge. It must remain removed,
        // while the unseen durable message still arrives through the pending
        // recovery claim.
        transport.connectedPeers.insert(peerID)
        transport.securePeers = [peerID]
        router.flushOutbox(for: peerID)
        router.markDelivered("recovery-gap-known")
        await Task.yield()
        await Task.yield()

        let sentIDs = transport.sentPrivateMessages.map(\.messageID)
        #expect(sentIDs.filter { $0 == "recovery-gap-known" }.count == 1)
        #expect(sentIDs.filter { $0 == "recovery-gap-unseen" }.count == 1)
    }

    @Test @MainActor
    func failedRecoveryWriteStillPreservesUnseenDurableStateAcrossGapRemoval() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-recovery-write-failure-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "00000000000000e4")
        let durable = MessageOutboxStore.QueuedMessage(
            content: "Unseen before unlock",
            nickname: "Peer",
            messageID: "recovery-write-failure-unseen",
            timestamp: Date()
        )
        MessageOutboxStore(keychain: keychain, fileURL: fileURL).save([peerID: [durable]])

        var protectedDataUnavailable = true
        var failWrites = false
        var injectedFailureCount = 0
        let restoredStore = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            },
            writeData: { data, url, options in
                if failWrites {
                    injectedFailureCount += 1
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
                }
                try data.write(to: url, options: options)
            }
        )
        let transport = MockTransport()
        let router = MessageRouter(transports: [transport], outboxStore: restoredStore)
        router.sendPrivate(
            "Known wake",
            to: peerID,
            recipientNickname: "Peer",
            messageID: "recovery-write-failure-known"
        )

        // The first post-unlock save reads durable D and knows router state W,
        // but its D+W write fails. A later retry must retain the original
        // unseen-D classification instead of mistaking the cached union for
        // a fully router-known snapshot.
        protectedDataUnavailable = false
        failWrites = true
        router.sendPrivate(
            "Known wake",
            to: peerID,
            recipientNickname: "Peer",
            messageID: "recovery-write-failure-known"
        )
        failWrites = false
        #expect(injectedFailureCount == 1)

        restoredStore.retryDeferredLoad() // persists D+W and queues recovery
        transport.connectedPeers.insert(peerID)
        transport.securePeers = [peerID]
        router.flushOutbox(for: peerID)
        router.markDelivered("recovery-write-failure-known") // removes W before queued callback

        // The gap save may remove W, but it must leave unseen D durable until
        // MessageRouter receives the pending recovery callback.
        let gapSnapshot = MessageOutboxStore(keychain: keychain, fileURL: fileURL).load()
        #expect(gapSnapshot[peerID]?.map(\.messageID) == ["recovery-write-failure-unseen"])

        await Task.yield()
        await Task.yield()

        let sentIDs = transport.sentPrivateMessages.map(\.messageID)
        #expect(sentIDs.filter { $0 == "recovery-write-failure-known" }.count == 1)
        #expect(sentIDs.filter { $0 == "recovery-write-failure-unseen" }.count == 1)
    }

    @Test @MainActor
    func duplicateAckSkipsOutboxDiskWriteWhenLoaded() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-skip-noop-ack-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        var writeCount = 0
        let store = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            writeData: { data, url, options in
                writeCount += 1
                try data.write(to: url, options: options)
            }
        )
        let transport = MockTransport()
        let peerA = PeerID(str: "00000000000000e5")
        let peerB = PeerID(str: "00000000000000e6")
        let router = MessageRouter(transports: [transport], outboxStore: store)

        router.sendPrivate("keep-a", to: peerA, recipientNickname: "A", messageID: "keep-a")
        router.sendPrivate("keep-b", to: peerB, recipientNickname: "B", messageID: "keep-b")
        let writesAfterEnqueue = writeCount
        #expect(writesAfterEnqueue == 2)

        // Duplicate / unknown acks when the durable baseline is loaded must not rewrite disk.
        router.markDelivered("already-gone")
        router.markDelivered("already-gone", from: [peerA])
        #expect(writeCount == writesAfterEnqueue)

        // flushAllOutbox across multiple reachable peers persists once, not once per peer.
        transport.reachablePeers.formUnion([peerA, peerB])
        router.flushAllOutbox()
        #expect(writeCount == writesAfterEnqueue + 1)
    }

    @Test @MainActor
    func unknownAckDuringFailedRecoveryWriteStillSuppressesUnseenDurableMessage() async {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("router-unseen-recovery-ack-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "00000000000000e7")
        let durable = MessageOutboxStore.QueuedMessage(
            content: "Unseen before unlock",
            nickname: "Peer",
            messageID: "unseen-recovery-ack-target",
            timestamp: Date()
        )
        MessageOutboxStore(keychain: keychain, fileURL: fileURL).save([peerID: [durable]])

        var protectedDataUnavailable = true
        var failWrites = false
        let restoredStore = MessageOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            readData: { url in
                if protectedDataUnavailable {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            },
            writeData: { data, url, options in
                if failWrites {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
                }
                try data.write(to: url, options: options)
            }
        )
        let transport = MockTransport()
        let router = MessageRouter(transports: [transport], outboxStore: restoredStore)
        router.sendPrivate(
            "Known wake",
            to: peerID,
            recipientNickname: "Peer",
            messageID: "unseen-recovery-ack-known"
        )

        // Trigger post-unlock read with failing disk write so the store enters
        // `unseenRecoveryPendingPersistence == true`.
        protectedDataUnavailable = false
        failWrites = true
        router.sendPrivate(
            "Known wake",
            to: peerID,
            recipientNickname: "Peer",
            messageID: "unseen-recovery-ack-known"
        )
        #expect(restoredStore.hasDeferredDiskState)

        // Ack the unseen durable message while `cleared == false`: the router
        // must still record the removal tombstone so recovery does not resend it.
        failWrites = false
        router.markDelivered("unseen-recovery-ack-target")

        transport.connectedPeers.insert(peerID)
        transport.securePeers = [peerID]
        restoredStore.retryDeferredLoad()
        await Task.yield()
        await Task.yield()

        let sentIDs = transport.sentPrivateMessages.map(\.messageID)
        #expect(!sentIDs.contains("unseen-recovery-ack-target"))
        let remaining = MessageOutboxStore(keychain: keychain, fileURL: fileURL).load()[peerID]?.map(\.messageID) ?? []
        #expect(!remaining.contains("unseen-recovery-ack-target"))
    }

    @Test @MainActor
    func flushOutboxForShortIDDeliversMessagesQueuedUnderStableNoiseKeyID() {
        let noiseKey = Data(repeating: 0x5A, count: 32)
        let stableID = PeerID(hexData: noiseKey)
        let shortID = PeerID(publicKey: noiseKey)
        #expect(stableID != shortID)
        #expect(stableID.toShort() == shortID)

        let transport = MockTransport()
        let router = MessageRouter(
            transports: [transport],
            courierDirectory: CourierDirectory(noiseKey: { _ in nil }, isTrustedCourier: { _ in false })
        )

        // Queued offline under the 64-hex stable ID (e.g. after disconnect migration).
        router.sendPrivate("Offline message", to: stableID, recipientNickname: "Bob", messageID: "stable-1")
        #expect(transport.sentPrivateMessages.isEmpty)

        // Peer returns over BLE under its 16-hex short routing ID.
        transport.connectedPeers.insert(shortID)
        transport.securePeers = [shortID]
        router.flushOutbox(for: shortID)

        #expect(transport.sentPrivateMessages.map(\.messageID) == ["stable-1"])
        #expect(transport.sentPrivateMessages.first?.peerID == shortID)
    }

    @Test @MainActor
    func authRetryDeliversOfflineMessagesQueuedUnderStableNoiseKeyIDInChronologicalOrder() {
        let clock = MutableTestClock()
        let noiseKey = Data(repeating: 0x6B, count: 32)
        let stableID = PeerID(hexData: noiseKey)
        let shortID = PeerID(publicKey: noiseKey)

        let transport = MockTransport()
        let router = MessageRouter(
            transports: [transport],
            now: { clock.now },
            courierDirectory: CourierDirectory(noiseKey: { _ in nil }, isTrustedCourier: { _ in false })
        )

        // Message 1 queued offline under the 64-hex stable ID.
        router.sendPrivate("First offline", to: stableID, recipientNickname: "Bob", messageID: "m1")
        clock.now = clock.now.addingTimeInterval(5)
        // Message 2 queued offline under the 16-hex short ID.
        router.sendPrivate("Second offline", to: shortID, recipientNickname: "Bob", messageID: "m2")
        #expect(transport.sentPrivateMessages.isEmpty)

        // Noise authentication completes for the short ID.
        transport.connectedPeers.insert(shortID)
        transport.securePeers = [shortID]
        router.retrySecurePrivateMessagesAfterAuthentication(for: [shortID])

        #expect(transport.sentPrivateMessages.map(\.messageID) == ["m1", "m2"])
    }

    @Test @MainActor
    func sendPrivate_offlineNostrDoesNotBurnAttemptsAndFlushesOnReconnect() {
        let peerID = PeerID(str: "00000000000000f1")
        let ble = MockTransport()
        let nostr = MockTransport()
        nostr.reachablePeers.insert(peerID)
        nostr.promptDelivery = false // relays offline

        let router = MessageRouter(transports: [ble, nostr])
        var dropped: [String] = []
        var sentNotifications: [String] = []
        router.onMessageDropped = { id, _ in dropped.append(id) }
        router.onMessageSent = { id, _ in sentNotifications.append(id) }

        router.sendPrivate("Offline hello", to: peerID, recipientNickname: "Alice", messageID: "off-1")
        nostr.resetRecordings()

        // Repeated flushes while offline must NOT send or burn attempts to failure.
        for _ in 0..<12 {
            router.flushAllOutbox()
        }
        #expect(nostr.sentPrivateMessages.isEmpty)
        #expect(dropped.isEmpty)
        #expect(sentNotifications.isEmpty)

        // Relays come online: flushing delivers immediately and notifies `.sent`.
        nostr.promptDelivery = true
        router.flushAllOutbox()
        #expect(nostr.sentPrivateMessages.map(\.messageID) == ["off-1"])
        #expect(sentNotifications == ["off-1"])
        #expect(dropped.isEmpty)
    }

    @Test @MainActor
    func sendPrivate_staleBLERetentionStillDeliversOverLiveNostr() async {
        let peerID = PeerID(str: "00000000000000f2")
        let ble = MockTransport()
        ble.reachablePeers.insert(peerID) // in 60s retention window, NOT connected
        let nostr = MockTransport()
        nostr.reachablePeers.insert(peerID)
        nostr.promptDelivery = true // DM relay connected

        let router = MessageRouter(
            transports: [ble, nostr],
            connectedTransportFailoverDelaySeconds: 0.05
        )
        router.sendPrivate("Crossing boundary", to: peerID, recipientNickname: "Alice", messageID: "edge-1")

        // Mesh first: relays get the DM only when no delivery ack arrives in time.
        #expect(ble.sentPrivateMessages.map(\.messageID) == ["edge-1"])
        #expect(nostr.sentPrivateMessages.isEmpty)
        let failedOver = await TestHelpers.waitUntil(
            { nostr.sentPrivateMessages.map(\.messageID) == ["edge-1"] },
            timeout: TestConstants.settleTimeout
        )
        #expect(failedOver)
        #expect(ble.sentPrivateMessages.count == 1)
    }

    @Test @MainActor
    func sendPrivate_reachableMeshPeerAckedInTimeNeverReachesNostr() async throws {
        let peerID = PeerID(str: "00000000000000f9")
        let ble = MockTransport()
        ble.reachablePeers.insert(peerID) // live multi-hop peer, NOT directly connected
        let nostr = MockTransport()
        nostr.reachablePeers.insert(peerID)
        nostr.promptDelivery = true // DM relay connected

        let router = MessageRouter(
            transports: [ble, nostr],
            connectedTransportFailoverDelaySeconds: 0.05
        )
        router.sendPrivate("Over the mesh", to: peerID, recipientNickname: "Alice", messageID: "mesh-acked-1")
        #expect(ble.sentPrivateMessages.map(\.messageID) == ["mesh-acked-1"])
        #expect(nostr.sentPrivateMessages.isEmpty)

        router.markDelivered("mesh-acked-1", from: [peerID])
        try await Task.sleep(nanoseconds: 120_000_000)
        #expect(nostr.sentPrivateMessages.isEmpty)
    }

    @Test @MainActor
    func flushOutbox_reachableMeshPeerSendsMeshFirstThenFailsOverWithoutAck() async {
        let peerID = PeerID(str: "00000000000000fa")
        let ble = MockTransport()
        let nostr = MockTransport()
        let router = MessageRouter(
            transports: [ble, nostr],
            connectedTransportFailoverDelaySeconds: 0.05
        )
        // Queued while no transport could reach the peer.
        router.sendPrivate("Queued", to: peerID, recipientNickname: "Alice", messageID: "queued-mesh-1")
        #expect(ble.sentPrivateMessages.isEmpty)
        #expect(nostr.sentPrivateMessages.isEmpty)

        ble.reachablePeers.insert(peerID)
        nostr.reachablePeers.insert(peerID)
        router.flushOutbox(for: peerID)

        #expect(ble.sentPrivateMessages.map(\.messageID) == ["queued-mesh-1"])
        #expect(nostr.sentPrivateMessages.isEmpty)
        let failedOver = await TestHelpers.waitUntil(
            { nostr.sentPrivateMessages.map(\.messageID) == ["queued-mesh-1"] },
            timeout: TestConstants.settleTimeout
        )
        #expect(failedOver)
        #expect(ble.sentPrivateMessages.count == 1)
    }

    @Test @MainActor
    func failOverOutboxAfterMeshDisconnect_deliversUnackedBLEMessageOverLiveNostr() {
        let noiseKey = Data(repeating: 0xF3, count: 32)
        let stableID = PeerID(hexData: noiseKey)
        let shortID = PeerID(publicKey: noiseKey)
        let ble = MockTransport()
        ble.connectedPeers.insert(shortID)
        ble.securePeers = [shortID]
        let nostr = MockTransport()
        nostr.reachablePeers.formUnion([shortID, stableID])
        nostr.promptDelivery = true

        let router = MessageRouter(transports: [ble, nostr])
        var sentNotifications: [String] = []
        router.onMessageSent = { id, _ in sentNotifications.append(id) }

        // Sent while directly BLE-connected -> BLE only.
        router.sendPrivate("Before drop", to: shortID, recipientNickname: "Alice", messageID: "ble-drop-1")
        #expect(ble.sentPrivateMessages.map(\.messageID) == ["ble-drop-1"])
        #expect(nostr.sentPrivateMessages.isEmpty)

        // BLE disconnects (even if BLE still reports stale reachability retention).
        ble.connectedPeers.remove(shortID)
        ble.reachablePeers.insert(shortID)
        router.failOverOutbox(for: [shortID, stableID], excluding: ble)

        // Must immediately fail over to live Nostr without resending on BLE.
        #expect(ble.sentPrivateMessages.count == 1)
        #expect(nostr.sentPrivateMessages.map(\.messageID) == ["ble-drop-1"])
        #expect(sentNotifications == ["ble-drop-1"])
    }

    @Test @MainActor
    func flushOutbox_offlineMessageHandedToPreHandshakeBLEDoesNotDuplicateOnAuth() {
        let noiseKey = Data(repeating: 0xF4, count: 32)
        let stableID = PeerID(hexData: noiseKey)
        let shortID = PeerID(publicKey: noiseKey)
        let ble = MockTransport()

        let router = MessageRouter(
            transports: [ble],
            courierDirectory: CourierDirectory(noiseKey: { _ in nil }, isTrustedCourier: { _ in false })
        )

        // Queued while completely offline (sendAttempts == 0).
        router.sendPrivate("Wait for BLE", to: stableID, recipientNickname: "Bob", messageID: "pre-hs-1")
        #expect(ble.sentPrivateMessages.isEmpty)

        // Peer reconnects over BLE (not yet Noise-authenticated); outbox flushes
        // into BLE's pre-handshake queue.
        ble.connectedPeers.insert(shortID)
        ble.securePeers = []
        router.flushOutbox(for: shortID)
        #expect(ble.sentPrivateMessages.map(\.messageID) == ["pre-hs-1"])

        // Noise authentication completes: BLE drains its own queue, so the
        // router's auth retry must NOT emit a duplicate copy.
        ble.securePeers = [shortID]
        router.retrySecurePrivateMessagesAfterAuthentication(for: [shortID, stableID])
        #expect(ble.sentPrivateMessages.map(\.messageID) == ["pre-hs-1"])
    }

    @Test @MainActor
    func sendReadReceipt_returnsFalseWhenOnlyOfflineNostrIsReachable() {
        let peerID = PeerID(str: "00000000000000f5")
        let ble = MockTransport()
        let nostr = MockTransport()
        nostr.reachablePeers.insert(peerID)
        nostr.promptDelivery = false // relays offline

        let router = MessageRouter(transports: [ble, nostr])
        let receipt = ReadReceipt(originalMessageID: "rr-offline", readerID: ble.myPeerID, readerNickname: "Me")

        #expect(router.sendReadReceipt(receipt, to: peerID) == false)
        #expect(nostr.sentReadReceipts.isEmpty)

        // Once relays come back online, the retry succeeds.
        nostr.promptDelivery = true
        #expect(router.sendReadReceipt(receipt, to: peerID) == true)
        #expect(nostr.sentReadReceipts.map(\.receipt.originalMessageID) == ["rr-offline"])
    }

    @Test @MainActor
    func sendFavoriteNotification_queuesOfflineAndFlushesOnReconnect() {
        let peerID = PeerID(str: "00000000000000f6")
        let ble = MockTransport()
        let router = MessageRouter(transports: [ble])

        // Offline: notification is queued instead of silently dropped.
        router.sendFavoriteNotification(to: peerID, isFavorite: true)
        #expect(ble.sentFavoriteNotifications.isEmpty)

        // Peer connects on BLE -> flush delivers the queued [FAVORITED] marker.
        ble.connectedPeers.insert(peerID)
        router.flushOutbox(for: peerID)
        #expect(ble.sentFavoriteNotifications.count == 1)
        #expect(ble.sentFavoriteNotifications.first?.peerID == peerID)
        #expect(ble.sentFavoriteNotifications.first?.isFavorite == true)

        // Subsequent flush does not re-send.
        router.flushOutbox(for: peerID)
        #expect(ble.sentFavoriteNotifications.count == 1)
    }

    private static func decodeFavoriteNotificationPacket(
        from event: NostrEvent,
        recipient: NostrIdentity
    ) throws -> PrivateMessagePacket {
        let (content, _, _) = try NostrProtocol.decryptPrivateMessage(
            giftWrap: event,
            recipientIdentity: recipient
        )
        #expect(content.hasPrefix("bitchat1:"))
        let encoded = String(content.dropFirst("bitchat1:".count))
        let packetData = try #require(Base64URLCoding.decode(encoded))
        let packet = try #require(BitchatPacket.from(packetData))
        let payload = try #require(NoisePayload.decode(packet.payload))
        #expect(payload.type == .privateMessage)
        return try #require(PrivateMessagePacket.decode(from: payload.data))
    }

    private static func decodeFavoriteNotificationContent(
        from event: NostrEvent,
        recipient: NostrIdentity
    ) throws -> String {
        try decodeFavoriteNotificationPacket(from: event, recipient: recipient).content
    }

    @Test @MainActor
    func sendFavoriteNotification_offlineOneSidedUnfavoriteThenRemoveDeliversOnRelayReconnect() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xC1, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let notificationCenter = NotificationCenter()
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        var favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
            noiseKey: FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "OneSided",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]
        var sentEvents: [NostrEvent] = []
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { sentEvents.append($0) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let ble = MockTransport()
        let router = MessageRouter(transports: [ble, nostr])
        nostr.onRelayConnectivityChanged = { [weak router] connected in
            if connected {
                router?.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            }
        }
        defer { nostr.onRelayConnectivityChanged = nil }

        #expect(!nostr.isPeerReachable(fullPeerID))
        #expect(nostr.canSendFavoriteNotification(to: fullPeerID))
        #expect(!nostr.hasConnectedDMRelay)

        // Queue [UNFAVORITED] while offline, then delete the one-sided favorite
        // record immediately afterward (matching toggleFavorite / inbox delete).
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        favorites.removeAll()
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)

        #expect(!nostr.canSendFavoriteNotification(to: fullPeerID))
        #expect(sentEvents.isEmpty)

        // DM relays reconnect -> snapshotted npub delivers [UNFAVORITED] and clears the entry.
        relaySubject.send(true)
        let delivered = await TestHelpers.waitUntil(
            { sentEvents.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(delivered)
        let sentEvent = try #require(sentEvents.first)
        let decodedContent = try Self.decodeFavoriteNotificationContent(from: sentEvent, recipient: recipient)
        #expect(decodedContent == "[UNFAVORITED]:\(sender.npub)")

        // Entry is cleared after delivery: subsequent reconnects/flushes do not re-send.
        router.retryUnconfirmedNostrMessages(onRelayReconnect: true)
        router.flushAllOutbox()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(sentEvents.count == 1)
        withExtendedLifetime((router, nostr)) {}
    }

    @Test @MainActor
    func sendFavoriteNotification_offlineInboxDeleteWithRealFavoritesStoreDeliversOnRelayReconnect() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let sender = try NostrIdentity.generate()
            let recipient = try NostrIdentity.generate()
            let noiseKey = Data(repeating: 0xC2, count: 32)
            let fullPeerID = PeerID(hexData: noiseKey)
            let shortPeerID = PeerID(publicKey: noiseKey)
            let relaySubject = CurrentValueSubject<Bool, Never>(false)
            let favoritesService = FavoritesPersistenceService(keychain: MockKeychain())
            #expect(favoritesService.addFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "InboxPeer"
            ))

            var sentEvents: [NostrEvent] = []
            let nostr = NostrTransport(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychain()),
                dependencies: NostrTransport.Dependencies(
                    notificationCenter: .default,
                    loadFavorites: { favoritesService.favorites },
                    favoriteStatusForNoiseKey: { favoritesService.getFavoriteStatus(for: $0) },
                    favoriteStatusForPeerID: { favoritesService.getFavoriteStatus(forPeerID: $0) },
                    currentIdentity: { sender },
                    registerPendingGiftWrap: { _ in },
                    sendEvent: { sentEvents.append($0) },
                    scheduleAfter: { _, _ in },
                    relayConnectivity: { relaySubject.eraseToAnyPublisher() }
                )
            )
            let ble = MockTransport()
            let router = MessageRouter(transports: [ble, nostr])
            nostr.onRelayConnectivityChanged = { [weak router] connected in
                if connected {
                    router?.retryUnconfirmedNostrMessages(onRelayReconnect: true)
                }
            }
            defer { nostr.onRelayConnectivityChanged = nil }

            // Queue [UNFAVORITED] while offline, then remove favorite via real
            // FavoritesPersistenceService (which posts .favoriteStatusChanged with
            // userInfo["peerPublicKey"] -> triggers MessageRouter's observer).
            router.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
            favoritesService.removeFavorite(peerNoisePublicKey: noiseKey)
            #expect(favoritesService.getFavoriteStatus(for: noiseKey) == nil)
            #expect(!nostr.canSendFavoriteNotification(to: fullPeerID))

            // Let MessageRouter's MainActor favoritesObserver flush attempt run while offline.
            await Task.yield()
            router.flushOutbox(for: shortPeerID)
            #expect(sentEvents.isEmpty)

            // Reconnect DM relays -> queued [UNFAVORITED] still delivers once and clears.
            relaySubject.send(true)
            let delivered = await TestHelpers.waitUntil(
                { sentEvents.count == 1 },
                timeout: TestConstants.settleTimeout
            )
            try #require(delivered)
            let sentEvent = try #require(sentEvents.first)
            let decodedContent = try Self.decodeFavoriteNotificationContent(from: sentEvent, recipient: recipient)
            #expect(decodedContent == "[UNFAVORITED]:\(sender.npub)")

            router.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            try await Task.sleep(nanoseconds: 50_000_000)
            #expect(sentEvents.count == 1)
            withExtendedLifetime((router, nostr)) {}
        }
    }

    @Test @MainActor
    func sendFavoriteNotification_offlineSupplementalRouteClearedStillDeliversOnRelayReconnect() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xC3, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        var sentEvents: [NostrEvent] = []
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
                sendEvent: { sentEvents.append($0) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        nostr.updateAdditionalNostrRoutes([fullPeerID: recipient.publicKeyHex])
        let ble = MockTransport()
        let router = MessageRouter(transports: [ble, nostr])
        nostr.onRelayConnectivityChanged = { [weak router] connected in
            if connected {
                router?.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            }
        }
        defer { nostr.onRelayConnectivityChanged = nil }

        // Queue while offline, then wipe supplemental route (mirroring inbox deletion).
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        nostr.updateAdditionalNostrRoutes([:])
        #expect(!nostr.isPeerReachable(fullPeerID))
        #expect(!nostr.canSendFavoriteNotification(to: fullPeerID))

        relaySubject.send(true)
        let delivered = await TestHelpers.waitUntil(
            { sentEvents.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(delivered)
        let sentEvent = try #require(sentEvents.first)
        let decodedContent = try Self.decodeFavoriteNotificationContent(from: sentEvent, recipient: recipient)
        #expect(decodedContent == "[UNFAVORITED]:\(sender.npub)")
        withExtendedLifetime((router, nostr)) {}
    }

    @Test @MainActor
    func sendFavoriteNotification_offlineUnfavoriteThenRefavoriteReplacesPendingAndDeliversLatest() async throws {
        let sender = try NostrIdentity.generate()
        let firstRecipient = try NostrIdentity.generate()
        let rotatedRecipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xC4, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let shortPeerID = PeerID(publicKey: noiseKey)
        let notificationCenter = NotificationCenter()
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        var favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
            noiseKey: FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: firstRecipient.npub,
                peerNickname: "Flip",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]
        var sentEvents: [NostrEvent] = []
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { sentEvents.append($0) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let ble = MockTransport()
        let router = MessageRouter(transports: [ble, nostr])
        nostr.onRelayConnectivityChanged = { [weak router] connected in
            if connected {
                router?.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            }
        }
        defer { nostr.onRelayConnectivityChanged = nil }

        // Unfavorite offline -> delete record.
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        favorites.removeAll()
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)

        // Re-favorite offline via short peer ID with rotated npub before relay reconnect.
        favorites[noiseKey] = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: rotatedRecipient.npub,
            peerNickname: "Flip",
            isFavorite: true,
            theyFavoritedUs: false,
            favoritedAt: Date(timeIntervalSince1970: 3),
            lastUpdated: Date(timeIntervalSince1970: 4)
        )
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)
        router.sendFavoriteNotification(to: shortPeerID, isFavorite: true)

        relaySubject.send(true)
        let delivered = await TestHelpers.waitUntil(
            { sentEvents.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(delivered)
        let sentEvent = try #require(sentEvents.first)
        let decodedContent = try Self.decodeFavoriteNotificationContent(from: sentEvent, recipient: rotatedRecipient)
        #expect(decodedContent == "[FAVORITED]:\(sender.npub)")
        withExtendedLifetime((router, nostr)) {}
    }

    @Test @MainActor
    func sendFavoriteNotification_offlineUnfavoriteDeliveredViaBLEReconnectDoesNotDoubleSendOnRelayReconnect() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xC5, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let shortPeerID = PeerID(publicKey: noiseKey)
        let notificationCenter = NotificationCenter()
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        var favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
            noiseKey: FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "MeshFirst",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]
        var sentEvents: [NostrEvent] = []
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { sentEvents.append($0) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let ble = MockTransport()
        let router = MessageRouter(transports: [ble, nostr])
        nostr.onRelayConnectivityChanged = { [weak router] connected in
            if connected {
                router?.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            }
        }
        defer { nostr.onRelayConnectivityChanged = nil }

        router.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        favorites.removeAll()
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)

        // Peer reconnects on BLE first -> delivered over BLE and cleared.
        ble.connectedPeers.insert(shortPeerID)
        router.flushOutbox(for: shortPeerID)
        #expect(ble.sentFavoriteNotifications.count == 1)
        #expect(ble.sentFavoriteNotifications.first?.peerID == shortPeerID)
        #expect(ble.sentFavoriteNotifications.first?.isFavorite == false)

        // Later DM relays reconnect -> nothing left to send over Nostr.
        relaySubject.send(true)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(sentEvents.isEmpty)
        withExtendedLifetime((router, nostr)) {}
    }

    @Test @MainActor
    func sendFavoriteNotification_wipeOutboxClearsSnapshottedPendingNotification() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xC6, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let notificationCenter = NotificationCenter()
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        var favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
            noiseKey: FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "Wiped",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]
        var sentEvents: [NostrEvent] = []
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { sentEvents.append($0) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let router = MessageRouter(transports: [MockTransport(), nostr])
        nostr.onRelayConnectivityChanged = { [weak router] connected in
            if connected {
                router?.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            }
        }
        defer { nostr.onRelayConnectivityChanged = nil }

        router.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        favorites.removeAll()
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)
        router.wipeOutbox()

        relaySubject.send(true)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(sentEvents.isEmpty)
        withExtendedLifetime((router, nostr)) {}
    }

    @Test @MainActor
    func sendFavoriteNotification_blockedRecipientDropsPendingNotificationOnRelayReconnect() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xC7, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let notificationCenter = NotificationCenter()
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        var favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
            noiseKey: FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "BlockedPeer",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]
        var isBlocked = false
        var sentEvents: [NostrEvent] = []
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { sentEvents.append($0) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let router = MessageRouter(transports: [MockTransport(), nostr])
        router.isFavoriteRecipientBlocked = { _, nostrNpub in
            isBlocked && nostrNpub == recipient.npub
        }
        nostr.onRelayConnectivityChanged = { [weak router] connected in
            if connected {
                router?.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            }
        }
        defer { nostr.onRelayConnectivityChanged = nil }

        // Queue [FAVORITED] while offline, then block the peer and remove its favorite record.
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: true)
        isBlocked = true
        favorites.removeAll()
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)

        // Relay reconnect must drop the pending control without sending to the blocked npub.
        relaySubject.send(true)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(sentEvents.isEmpty)

        // Even after unblocking later, the dropped pre-block control must stay gone.
        isBlocked = false
        router.retryUnconfirmedNostrMessages(onRelayReconnect: true)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(sentEvents.isEmpty)
        withExtendedLifetime((router, nostr)) {}
    }

    @Test @MainActor
    func sendFavoriteNotification_identityChangeDropsPendingNotificationOnRelayReconnect() async throws {
        let oldSender = try NostrIdentity.generate()
        let restoredSender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xC8, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let notificationCenter = NotificationCenter()
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        var activeSender = oldSender
        var favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
            noiseKey: FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "OldContact",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]
        var sentEvents: [NostrEvent] = []
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { activeSender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { sentEvents.append($0) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let router = MessageRouter(transports: [MockTransport(), nostr])
        nostr.onRelayConnectivityChanged = { [weak router] connected in
            if connected {
                router?.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            }
        }
        defer { nostr.onRelayConnectivityChanged = nil }

        // Queue [FAVORITED] under the old identity, then simulate identity restore
        // replacing the active Nostr identity and clearing old favorites.
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: true)
        favorites.removeAll()
        activeSender = restoredSender
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)

        // Relay reconnect must drop the old persona's queued control instead of
        // signing it with the restored identity.
        relaySubject.send(true)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(sentEvents.isEmpty)
        withExtendedLifetime((router, nostr)) {}
    }

    @Test @MainActor
    func sendFavoriteNotification_nilQueueTimeIdentityDropsFailClosedWhenIdentityAppears() async throws {
        let restoredSender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xC9, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let notificationCenter = NotificationCenter()
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        var activeSender: NostrIdentity?
        var favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
            noiseKey: FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "LockedQueuePeer",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]
        var sentEvents: [NostrEvent] = []
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { activeSender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { sentEvents.append($0) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let router = MessageRouter(transports: [MockTransport(), nostr])
        nostr.onRelayConnectivityChanged = { [weak router] connected in
            if connected {
                router?.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            }
        }
        defer { nostr.onRelayConnectivityChanged = nil }

        // Queue while Nostr identity is unreadable (nil), then install a new persona.
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: true)
        favorites.removeAll()
        activeSender = restoredSender
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)

        relaySubject.send(true)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(sentEvents.isEmpty)
        withExtendedLifetime((router, nostr)) {}
    }

    @Test @MainActor
    func sendFavoriteNotification_relayRejectRetainsSnapshottedNpubAndRetriesUntilConfirmed() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xCA, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let notificationCenter = NotificationCenter()
        let relaySubject = CurrentValueSubject<Bool, Never>(true)

        var favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
            noiseKey: FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "HalfDeadRelayPeer",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]
        var relayAccepts = false
        var publishAttempts = 0
        var allDispatchedEvents: [NostrEvent] = []
        var acceptedEvents: [NostrEvent] = []
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { event, completion in
                    publishAttempts += 1
                    allDispatchedEvents.append(event)
                    if relayAccepts {
                        acceptedEvents.append(event)
                    }
                    completion(relayAccepts)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let router = MessageRouter(transports: [MockTransport(), nostr])
        #expect(nostr.hasConnectedDMRelay)

        // First live Nostr attempt hits a rejecting/half-dead relay right before
        // the one-sided favorite record is deleted from persistence.
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        favorites.removeAll()
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)
        #expect(!nostr.canSendFavoriteNotification(to: fullPeerID))

        let firstTried = await TestHelpers.waitUntil(
            { publishAttempts == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(firstTried)
        #expect(acceptedEvents.isEmpty)

        // Relay recovers: periodic retryUnconfirmedNostrMessages() must retry
        // using the retained npub snapshot and clear once NIP-01 OK succeeds.
        relayAccepts = true
        router.retryUnconfirmedNostrMessages()
        let confirmed = await TestHelpers.waitUntil(
            { acceptedEvents.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(confirmed)
        #expect(publishAttempts == 2)
        let firstPacket = try Self.decodeFavoriteNotificationPacket(from: allDispatchedEvents[0], recipient: recipient)
        let secondPacket = try Self.decodeFavoriteNotificationPacket(from: acceptedEvents[0], recipient: recipient)
        #expect(firstPacket.messageID == secondPacket.messageID)
        #expect(secondPacket.content == "[UNFAVORITED]:\(sender.npub)")

        // A new subsequent toggle mints a distinct messageID so recipient-side
        // PM deduplication applies the newer state transition.
        favorites[noiseKey] = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "HalfDeadRelayPeer",
            isFavorite: true,
            theyFavoritedUs: false,
            favoritedAt: Date(timeIntervalSince1970: 3),
            lastUpdated: Date(timeIntervalSince1970: 4)
        )
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: true)
        let refavorited = await TestHelpers.waitUntil(
            { acceptedEvents.count == 2 },
            timeout: TestConstants.settleTimeout
        )
        try #require(refavorited)
        let thirdPacket = try Self.decodeFavoriteNotificationPacket(from: acceptedEvents[1], recipient: recipient)
        #expect(thirdPacket.messageID != firstPacket.messageID)
        #expect(thirdPacket.content == "[FAVORITED]:\(sender.npub)")

        // Already confirmed: subsequent sweeps/reconnects must not re-send.
        router.retryUnconfirmedNostrMessages(onRelayReconnect: true)
        router.flushAllOutbox()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(publishAttempts == 3)
        withExtendedLifetime((router, nostr)) {}
    }

    @Test @MainActor
    func sendFavoriteNotification_staleUnconnectedBLEReachabilityStillDeliversOverNostrAfterRemoval() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xCB, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let shortPeerID = PeerID(publicKey: noiseKey)
        let notificationCenter = NotificationCenter()
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        var favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
            noiseKey: FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "RecentBLEGhost",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]
        var sentEvents: [NostrEvent] = []
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: notificationCenter,
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { sentEvents.append($0) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let ble = MockTransport()
        // Simulate BLE's 60-second post-disconnect reachability retention window
        // (reachable, NOT connected).
        ble.reachablePeers.formUnion([fullPeerID, shortPeerID])
        let router = MessageRouter(transports: [ble, nostr])
        nostr.onRelayConnectivityChanged = { [weak router] connected in
            if connected {
                router?.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            }
        }
        defer { nostr.onRelayConnectivityChanged = nil }

        router.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        favorites.removeAll()
        notificationCenter.post(name: .favoriteStatusChanged, object: nil)

        // Mesh gets one prompt attempt without repeating on offline flushes.
        #expect(ble.sentFavoriteNotifications.count == 1)
        let meshMessageID = try #require(ble.sentFavoriteNotificationMessageIDs.first?.messageID)
        router.flushOutbox(for: shortPeerID)
        #expect(ble.sentFavoriteNotifications.count == 1)

        // Because BLE was not directly connected, the Nostr snapshot must stay
        // queued so relay reconnect still delivers [UNFAVORITED] carrying the
        // exact same control messageID as the prompt mesh attempt.
        relaySubject.send(true)
        let delivered = await TestHelpers.waitUntil(
            { sentEvents.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(delivered)
        let packet = try Self.decodeFavoriteNotificationPacket(from: sentEvents[0], recipient: recipient)
        #expect(packet.messageID == meshMessageID)
        #expect(packet.content == "[UNFAVORITED]:\(sender.npub)")
        withExtendedLifetime((router, nostr)) {}
    }

    @Test @MainActor
    func sendFavoriteNotification_intermediateMeshToggleInvalidatesInFlightCoalescing() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xCE, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let relaySubject = CurrentValueSubject<Bool, Never>(true)

        let favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
            noiseKey: FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "CoalescePeer",
                isFavorite: true,
                theyFavoritedUs: false,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]
        var dispatched: [(event: NostrEvent, completion: @MainActor (Bool) -> Void)] = []
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { event, completion in
                    dispatched.append((event, completion))
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let ble = MockTransport()
        let router = MessageRouter(transports: [ble, nostr])

        // 1. Start Nostr [FAVORITED] publish M1 whose relay OK is delayed in flight.
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: true)
        let firstDispatched = await TestHelpers.waitUntil(
            { dispatched.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(firstDispatched)
        let firstPacket = try Self.decodeFavoriteNotificationPacket(from: dispatched[0].event, recipient: recipient)
        #expect(firstPacket.content == "[FAVORITED]:\(sender.npub)")

        // 2. While M1's OK is still pending, an unconnected mesh route briefly
        //    delivers [UNFAVORITED] (M2), then disappears before the user re-favorites.
        ble.reachablePeers.insert(fullPeerID)
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        #expect(ble.sentFavoriteNotificationMessageIDs.count == 1)
        let meshUnfavoriteID = try #require(ble.sentFavoriteNotificationMessageIDs.first?.messageID)
        #expect(meshUnfavoriteID != firstPacket.messageID)

        ble.reachablePeers.removeAll()
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: true)

        // 3. Delayed OK for M1 arrives: it must NOT confirm or reuse M1 across the
        //    intervening [UNFAVORITED], and must immediately publish a fresh M3.
        dispatched[0].completion(true)
        let secondDispatched = await TestHelpers.waitUntil(
            { dispatched.count == 2 },
            timeout: TestConstants.settleTimeout
        )
        try #require(secondDispatched)
        let finalPacket = try Self.decodeFavoriteNotificationPacket(from: dispatched[1].event, recipient: recipient)
        #expect(finalPacket.content == "[FAVORITED]:\(sender.npub)")
        #expect(finalPacket.messageID != firstPacket.messageID)
        #expect(finalPacket.messageID != meshUnfavoriteID)

        dispatched[1].completion(true)
        #expect(!router.hasPendingNostrFavoriteNotifications)
        withExtendedLifetime((router, nostr)) {}
    }

    @Test @MainActor
    func sendFavoriteNotification_backwardClockCorrectionMaintainsMonotonicControlOrdering() async throws {
        let clock = MutableTestClock()
        let peerID = PeerID(str: "00000000000000cf")
        let sharedKeychain = MockKeychain()
        let ble = MockTransport()
        ble.connectedPeers.insert(peerID)
        let router = MessageRouter(
            transports: [ble],
            now: { clock.now },
            controlClockKeychain: sharedKeychain
        )

        router.sendFavoriteNotification(to: peerID, isFavorite: true)
        // Simulate a 5-second backward NTP wall-clock correction between toggles.
        clock.now = clock.now.addingTimeInterval(-5)
        router.sendFavoriteNotification(to: peerID, isFavorite: false)

        try #require(ble.sentFavoriteNotificationMessageIDs.count == 2)
        let firstParsed = try #require(
            FavoriteControlID.parse(ble.sentFavoriteNotificationMessageIDs[0].messageID)
        )
        let secondParsed = try #require(
            FavoriteControlID.parse(ble.sentFavoriteNotificationMessageIDs[1].messageID)
        )
        #expect(firstParsed.writerID == secondParsed.writerID)
        #expect(firstParsed.order < secondParsed.order)

        // Simulate a sender app restart while the corrected clock is still 4s behind
        // the original pre-correction timestamp and the same sender identity remains active.
        clock.now = clock.now.addingTimeInterval(1)
        let restartedRouter = MessageRouter(
            transports: [ble],
            now: { clock.now },
            controlClockKeychain: sharedKeychain
        )
        restartedRouter.sendFavoriteNotification(to: peerID, isFavorite: true)

        try #require(ble.sentFavoriteNotificationMessageIDs.count == 3)
        let postRestartParsed = try #require(
            FavoriteControlID.parse(ble.sentFavoriteNotificationMessageIDs[2].messageID)
        )
        #expect(postRestartParsed.writerID == firstParsed.writerID)
        #expect(secondParsed.order < postRestartParsed.order)

        // Same-identity queue clearing (`clearPendingFavoriteNotifications()`, called
        // by `reloadIdentityAfterRestore`) must NOT erase the persisted logical clock.
        restartedRouter.clearPendingFavoriteNotifications()
        restartedRouter.sendFavoriteNotification(to: peerID, isFavorite: false)
        try #require(ble.sentFavoriteNotificationMessageIDs.count == 4)
        let postSameIdentityClearParsed = try #require(
            FavoriteControlID.parse(ble.sentFavoriteNotificationMessageIDs[3].messageID)
        )
        #expect(postSameIdentityClearParsed.writerID == firstParsed.writerID)
        #expect(postRestartParsed.order < postSameIdentityClearParsed.order)

        // Panic wipe resets the persisted logical clock and rotates the writerID cleanly.
        restartedRouter.wipeOutbox()
        restartedRouter.sendFavoriteNotification(to: peerID, isFavorite: false)
        try #require(ble.sentFavoriteNotificationMessageIDs.count == 5)
        let postWipeParsed = try #require(
            FavoriteControlID.parse(ble.sentFavoriteNotificationMessageIDs[4].messageID)
        )
        #expect(postWipeParsed.writerID != firstParsed.writerID)
        #expect(postWipeParsed.order < secondParsed.order)

        // Queued offline control retains its original creation order even if a
        // linked sibling's newer self-sync arrives before the queued toggle flushes,
        // so it cannot promote itself past a sibling's superseding watermark.
        ble.connectedPeers.removeAll()
        ble.reachablePeers.removeAll()
        let deviceAKeychain = MockKeychain()
        let deviceBKeychain = MockKeychain()
        clock.now = Date(timeIntervalSince1970: 1_750_000_100)
        let offlineRouterA = MessageRouter(
            transports: [ble],
            now: { clock.now },
            controlClockKeychain: deviceAKeychain
        )
        offlineRouterA.sendFavoriteNotification(to: peerID, isFavorite: true)
        #expect(ble.sentFavoriteNotificationMessageIDs.count == 5)

        let snapA = FavoriteControlID.live.exportCausalSnapshot(
            keychain: deviceAKeychain,
            senderNostrPubkeyHex: nil,
            senderNoiseFingerprint: ble.noiseIdentityFingerprint()
        )
        FavoriteControlID.live.importCausalSnapshot(
            snapA,
            keychain: deviceBKeychain,
            senderNostrPubkeyHex: nil,
            senderNoiseFingerprint: ble.noiseIdentityFingerprint()
        )
        let siblingUnfavoriteID = FavoriteControlID.live.nextID(
            at: clock.now.addingTimeInterval(10),
            keychain: deviceBKeychain,
            senderNostrPubkeyHex: nil,
            senderNoiseFingerprint: ble.noiseIdentityFingerprint()
        )
        let siblingParsed = try #require(FavoriteControlID.parse(siblingUnfavoriteID))
        let coveredA = try #require(siblingParsed.causalPeers.first)

        // Sibling self-sync arrives on Device A while Device A's older [FAVORITED] is still queued.
        FavoriteControlID.live.observeControlID(
            siblingUnfavoriteID,
            keychain: deviceAKeychain,
            senderNostrPubkeyHex: nil,
            senderNoiseFingerprint: ble.noiseIdentityFingerprint()
        )

        // Device A reconnects and flushes the queued [FAVORITED]: its creation order must
        // stay <= `coveredA` rather than advancing past Device B's causal watermark.
        ble.connectedPeers.insert(peerID)
        offlineRouterA.flushOutbox(for: peerID)
        try #require(ble.sentFavoriteNotificationMessageIDs.count == 6)
        let flushedAParsed = try #require(
            FavoriteControlID.parse(ble.sentFavoriteNotificationMessageIDs[5].messageID)
        )
        #expect(flushedAParsed.writerID == coveredA.writerID)
        #expect(flushedAParsed.order == FavoriteControlID.OrderKey(millis: coveredA.millis, seq: coveredA.seq))

        // If `keychain.save` silently fails while the logical clock remains ahead
        // of corrected wall time, the generator must retain the emitted `(millis, seq)`
        // in memory instead of re-emitting a duplicate `(T, 2)` under the same writerID.
        let saveFailKeychain = MockKeychain()
        clock.now = Date(timeIntervalSince1970: 1_750_000_500)
        let saveFailRouter = MessageRouter(
            transports: [ble],
            now: { clock.now },
            controlClockKeychain: saveFailKeychain
        )
        saveFailRouter.sendFavoriteNotification(to: peerID, isFavorite: true) // persists (T, 1)
        clock.now = clock.now.addingTimeInterval(-30) // backward clock step while Keychain holds T
        saveFailKeychain.simulatedGenericSaveFailure = true
        saveFailRouter.sendFavoriteNotification(to: peerID, isFavorite: false) // emits (T, 2), save fails
        saveFailRouter.sendFavoriteNotification(to: peerID, isFavorite: true)  // must emit (T, 3) > (T, 2)

        try #require(ble.sentFavoriteNotificationMessageIDs.count == 9)
        let sf1 = try #require(FavoriteControlID.parse(ble.sentFavoriteNotificationMessageIDs[6].messageID))
        let sf2 = try #require(FavoriteControlID.parse(ble.sentFavoriteNotificationMessageIDs[7].messageID))
        let sf3 = try #require(FavoriteControlID.parse(ble.sentFavoriteNotificationMessageIDs[8].messageID))
        #expect(sf1.writerID == sf2.writerID)
        #expect(sf2.writerID == sf3.writerID)
        #expect(sf1.order < sf2.order)
        #expect(sf2.order < sf3.order)
    }

    @Test @MainActor
    func sendFavoriteNotification_inviteAcceptanceInvalidatesQueuedUnfavoriteAndClockCorrectionRefreshesRumorTimestamp() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xCD, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        let baseNow = Date()
        let clock = MutableTestClock()
        // Start +20 minutes fast (> 900s Nostr rumor skew window) while relays are offline.
        clock.now = baseNow.addingTimeInterval(20 * 60)

        var dispatchedEvents: [NostrEvent] = []
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let relationship = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "InvitePeer",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: baseNow,
            lastUpdated: baseNow
        )
        let nostr = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [noiseKey: relationship] },
                favoriteStatusForNoiseKey: { $0 == noiseKey ? relationship : nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { event in
                    dispatchedEvents.append(event)
                },
                sendEventImmediately: { event, completion in
                    dispatchedEvents.append(event)
                    completion(true)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        nostr.senderPeerID = PeerID(str: "0123456789abcdef")

        let router = MessageRouter(
            transports: [nostr],
            now: { clock.now },
            controlClockKeychain: keychain
        )

        // 1. Offline unfavorite queues an entry while clock is +20m fast.
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        #expect(router.hasPendingNostrFavoriteNotifications)

        // 2. Direct `sendFriendInviteAcceptance` while still offline must invalidate
        //    the queued unfavorite and advance the shared control clock.
        nostr.sendFriendInviteAcceptance(to: fullPeerID, payload: "[FAVORITED]:\(sender.npub)")
        #expect(!router.hasPendingNostrFavoriteNotifications)
        let acceptanceQueued = await TestHelpers.waitUntil(
            { dispatchedEvents.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(acceptanceQueued)
        let acceptancePacket = try Self.decodeFavoriteNotificationPacket(from: dispatchedEvents[0], recipient: recipient)
        let acceptanceParsed = try #require(FavoriteControlID.parse(acceptancePacket.messageID))

        // 3. Second offline unfavorite must NOT coalesce with the pre-acceptance unfavorite;
        //    then sender's wall clock corrects backwards 20 minutes to `baseNow + 5s`
        //    before relays reconnect.
        router.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        #expect(router.hasPendingNostrFavoriteNotifications)
        clock.now = baseNow.addingTimeInterval(5)

        relaySubject.send(true)
        router.retryUnconfirmedNostrMessages(onRelayReconnect: true)
        let unfavoriteFlushed = await TestHelpers.waitUntil(
            { dispatchedEvents.count == 2 && !router.hasPendingNostrFavoriteNotifications },
            timeout: TestConstants.settleTimeout
        )
        try #require(unfavoriteFlushed)

        let decryptedUnfav = try NostrProtocol.decryptPrivateMessageDetailed(
            giftWrap: dispatchedEvents[1],
            recipientIdentity: recipient
        )
        // Rumor timestamp uses the corrected publication wall time, passing the 900s skew check!
        #expect(NostrInboundPipeline.isPlausibleRumorTimestamp(
            decryptedUnfav.timestamp,
            now: baseNow.addingTimeInterval(5)
        ))

        let unfavPacket = try Self.decodeFavoriteNotificationPacket(from: dispatchedEvents[1], recipient: recipient)
        let unfavParsed = try #require(FavoriteControlID.parse(unfavPacket.messageID))
        #expect(unfavParsed.writerID == acceptanceParsed.writerID)
        #expect(acceptanceParsed.order < unfavParsed.order)
        withExtendedLifetime((router, nostr)) {}
    }

    @Test @MainActor
    func shouldActivateHybridNostr_staysTrueWhileDrainingLastDeletedContactOfflineUntilRelayOK() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xCC, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let meshOnlyPeerID = PeerID(str: "00000000000000cc")
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        var pendingCompletion: (@MainActor (Bool) -> Void)?
        var publishedEvents: [NostrEvent] = []
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let nostr = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { event, completion in
                    publishedEvents.append(event)
                    pendingCompletion = completion
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let suiteName = "router-drain-gate-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: SecureIdentityStateManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            nostrTransport: nostr,
            nostrActivationAllowed: { true },
            panicMediaWipe: {}
        )

        // Mesh-only offline favorite toggles without an npub must NEVER activate Nostr/Tor.
        vm.messageRouter.sendFavoriteNotification(to: meshOnlyPeerID, isFavorite: true)
        #expect(!vm.messageRouter.hasPendingNostrFavoriteNotifications)
        #expect(!vm.shouldActivateHybridNostr(forRoutes: vm.computedDirectNostrRoutes()))
        vm.messageRouter.cancelPendingFavoriteNotification(for: meshOnlyPeerID)

        // Seed the sole verified 1:1 Nostr contact route, then queue [UNFAVORITED]
        // and delete the route while offline (leaving zero stored routes/favorites/groups).
        vm.nostrPeerRouteStore.upsert(
            noisePublicKey: noiseKey,
            nostrPubkey: recipient.publicKeyHex,
            nickname: "LastNostrContact"
        )
        vm.syncDirectNostrRoutes()
        #expect(vm.shouldActivateHybridNostr(forRoutes: vm.computedDirectNostrRoutes()))

        vm.messageRouter.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        vm.nostrPeerRouteStore.removeRoute(forFingerprint: noiseKey.sha256Fingerprint())
        vm.syncDirectNostrRoutes()

        #expect(vm.computedDirectNostrRoutes().isEmpty)
        #expect(vm.messageRouter.hasPendingNostrFavoriteNotifications)
        #expect(vm.shouldActivateHybridNostr(forRoutes: vm.computedDirectNostrRoutes()))

        // Relays connect: drain gate stays active across an initial OK-false rejection
        // and only drops to false once NIP-01 OK confirms delivery.
        relaySubject.send(true)
        let firstDispatched = await TestHelpers.waitUntil(
            { pendingCompletion != nil },
            timeout: TestConstants.settleTimeout
        )
        try #require(firstDispatched)
        #expect(vm.shouldActivateHybridNostr(forRoutes: vm.computedDirectNostrRoutes()))

        let rejectFirst = pendingCompletion
        pendingCompletion = nil
        rejectFirst?(false)
        #expect(vm.messageRouter.hasPendingNostrFavoriteNotifications)
        #expect(vm.shouldActivateHybridNostr(forRoutes: vm.computedDirectNostrRoutes()))

        vm.messageRouter.retryUnconfirmedNostrMessages()
        let secondDispatched = await TestHelpers.waitUntil(
            { pendingCompletion != nil && publishedEvents.count == 2 },
            timeout: TestConstants.settleTimeout
        )
        try #require(secondDispatched)

        let acceptSecond = pendingCompletion
        pendingCompletion = nil
        acceptSecond?(true)
        #expect(!vm.messageRouter.hasPendingNostrFavoriteNotifications)
        #expect(!vm.shouldActivateHybridNostr(forRoutes: vm.computedDirectNostrRoutes()))
        let decoded = try Self.decodeFavoriteNotificationContent(from: publishedEvents[1], recipient: recipient)
        #expect(decoded == "[UNFAVORITED]:\(sender.npub)")

        // Linked multi-device drain gate: when `shouldPublishMultiDeviceSelfCopies`
        // is active and the last contact is removed, the drain gate must stay open
        // past the recipient event's `OK` until the sibling control self-sync is also
        // confirmed by the relay.
        nostr.shouldPublishMultiDeviceSelfCopies = { _ in true }
        vm.nostrPeerRouteStore.upsert(
            noisePublicKey: noiseKey,
            nostrPubkey: recipient.publicKeyHex,
            nickname: "LastNostrContact"
        )
        vm.syncDirectNostrRoutes()
        vm.messageRouter.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        vm.nostrPeerRouteStore.removeRoute(forFingerprint: noiseKey.sha256Fingerprint())
        vm.syncDirectNostrRoutes()
        #expect(vm.computedDirectNostrRoutes().isEmpty)
        #expect(vm.messageRouter.hasPendingNostrFavoriteNotifications)
        #expect(vm.shouldActivateHybridNostr(forRoutes: vm.computedDirectNostrRoutes()))

        let recipientSendDispatched = await TestHelpers.waitUntil(
            { pendingCompletion != nil && publishedEvents.count == 3 },
            timeout: TestConstants.settleTimeout
        )
        try #require(recipientSendDispatched)
        let acceptRecipient = pendingCompletion
        pendingCompletion = nil
        acceptRecipient?(true)

        // Recipient gift wrap is confirmed, but sibling self-sync has not received OK yet:
        // drain gate MUST remain active so NostrRelayManager does not drop the self-sync.
        #expect(vm.messageRouter.hasPendingNostrFavoriteNotifications)
        #expect(vm.shouldActivateHybridNostr(forRoutes: vm.computedDirectNostrRoutes()))

        let selfSyncDispatched = await TestHelpers.waitUntil(
            { pendingCompletion != nil && publishedEvents.count == 4 },
            timeout: TestConstants.settleTimeout
        )
        try #require(selfSyncDispatched)
        let selfSyncContent = try Self.decodeFavoriteNotificationContent(from: publishedEvents[3], recipient: sender)
        #expect(selfSyncContent == "[UNFAVORITED]")

        let acceptSelfSync = pendingCompletion
        pendingCompletion = nil
        acceptSelfSync?(true)
        #expect(!vm.messageRouter.hasPendingNostrFavoriteNotifications)
        #expect(!vm.shouldActivateHybridNostr(forRoutes: vm.computedDirectNostrRoutes()))
    }

    @Test @MainActor
    func nostrUnconfirmedPrivateMessage_retriesUntilRelayOKAndDoesNotSpamAfterOK() async throws {
        let peerNoiseKey = Data(repeating: 0xAA, count: 32)
        let peerID = PeerID(hexData: peerNoiseKey)
        let peerShortID = PeerID(publicKey: peerNoiseKey)
        let peerIdentity = try NostrIdentity.generate()
        let senderIdentity = try NostrIdentity.generate()
        let relaySubject = CurrentValueSubject<Bool, Never>(true)

        var relayAccepts = false
        var sendAttempts = 0
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { senderIdentity },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in
                    sendAttempts += 1
                    completion(relayAccepts)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        // Supplemental route (e.g. learned from mutual DM or shared group, no favorite required).
        nostr.updateAdditionalNostrRoutes([peerID: peerIdentity.publicKeyHex])
        #expect(nostr.isPeerReachable(peerID))
        #expect(nostr.isPeerReachable(peerShortID))

        let router = MessageRouter(transports: [nostr])
        var sentMessageIDs: [String] = []
        router.onMessageSent = { id, _ in sentMessageIDs.append(id) }

        // First send: relay rejects -> does NOT fire onMessageSent.
        router.sendPrivate("hey there", to: peerID, recipientNickname: "Bob", messageID: "nostr-confirm-1")
        let firstAttempted = await TestHelpers.waitUntil({ sendAttempts == 1 }, timeout: TestConstants.settleTimeout)
        #expect(firstAttempted)
        #expect(sentMessageIDs.isEmpty)

        // Relay comes healthy -> retryUnconfirmedNostrMessages retries and confirms OK -> fires onMessageSent.
        relayAccepts = true
        router.retryUnconfirmedNostrMessages()
        let secondAttempted = await TestHelpers.waitUntil({ sentMessageIDs == ["nostr-confirm-1"] }, timeout: TestConstants.settleTimeout)
        #expect(secondAttempted)
        #expect(sendAttempts == 2)

        // Already confirmed by relay: subsequent retry sweeps must NOT re-spam relays.
        router.retryUnconfirmedNostrMessages()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(sendAttempts == 2)
    }

    @Test(arguments: [NostrPeerWireMode.bitchatNIP44v2, .standardNIP17Plaintext])
    @MainActor
    func relayHandoffKeepsOnePublicationAndResumesMeshAfterRestart(wireMode: NostrPeerWireMode) async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let stableID = PeerID(hexData: Data(repeating: 0xA7, count: 32))
        let shortID = stableID.toShort()
        let keychain = MockKeychain()
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        let interop = NostrPeerInteropStore()
        interop.recordMode(wireMode, forPubkeyHex: recipient.publicKeyHex)
        var events: [NostrEvent] = []
        var accept: (@MainActor (Bool) -> Void)?
        let nostr = NostrTransport(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            dependencies: .init(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { event, completion in
                    events.append(event)
                    accept = completion
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: interop
            )
        )
        nostr.updateAdditionalNostrRoutes([stableID: recipient.publicKeyHex])
        nostr.senderPeerID = PeerID(str: "1122334455667788")
        let mesh = MockTransport()
        mesh.connectedPeers.insert(stableID)
        mesh.securePeers = [stableID]
        let composedAt = Date().addingTimeInterval(-600)
        let router = MessageRouter(transports: [mesh, nostr], now: { composedAt }, outboxStore: store)
        var dropped: [String] = []
        router.onMessageDropped = { id, _ in dropped.append(id) }
        let messageID = "mesh-nostr-mesh"
        router.sendPrivate("Hello", to: stableID, recipientNickname: "Peer", messageID: messageID)
        #expect(mesh.sentPrivateMessages.map(\.messageID) == [messageID])

        // Relay churn alone must leave the live mesh send its ACK window.
        for _ in 0..<10 { router.retryUnconfirmedNostrMessages(onRelayReconnect: true) }
        #expect(store.load()[stableID]?.first?.sendAttempts == 1)

        mesh.connectedPeers.remove(stableID)
        router.failOverOutbox(for: [shortID, stableID], excluding: mesh)
        try #require(await TestHelpers.waitUntil({ accept != nil }, timeout: TestConstants.settleTimeout))
        let envelope = try NostrProtocol.decryptPrivateMessageDetailed(giftWrap: events[0], recipientIdentity: recipient)
        #expect(envelope.format == .nip44v2)
        #expect(envelope.timestamp == Int(composedAt.timeIntervalSince1970))
        if wireMode == .standardNIP17Plaintext {
            #expect(envelope.content == "Hello")
            #expect(envelope.originalMessageID == messageID)
        } else {
            #expect(envelope.content.hasPrefix("bitchat1:"))
        }

        // These are independent real entry points, all racing one relay OK.
        for _ in 0..<10 {
            router.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            router.flushOutbox(for: shortID)
            router.failOverOutbox(for: [shortID, stableID], excluding: mesh)
        }
        #expect(store.load()[stableID]?.first?.sendAttempts == 2)
        #expect(dropped.isEmpty)
        accept?(true)

        let reopened = MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        let restarted = MessageRouter(transports: [nostr, mesh], outboxStore: reopened)
        restarted.flushAllOutbox()
        restarted.retryUnconfirmedNostrMessages(onRelayReconnect: true)
        if wireMode == .standardNIP17Plaintext {
            #expect(reopened.load()[stableID] == nil)
        } else {
            #expect(reopened.load()[stableID]?.first?.acceptedNostrRecipientNpub == recipient.npub)
            #expect(reopened.load()[stableID]?.first?.sendAttempts == 2)
            // A relay-first transport list still finds the returning multi-hop
            // mesh route, even though the relay copy was already accepted.
            mesh.reachablePeers.insert(shortID)
            restarted.flushOutbox(for: shortID)
            #expect(mesh.sentPrivateMessages.map(\.messageID) == [messageID, messageID])
            restarted.markDelivered(messageID, from: [shortID, stableID])
            #expect(reopened.load()[stableID] == nil)
        }
        #expect(events.count == 1)
    }

    @Test @MainActor
    func retiringAcceptedRelayCopyPreservesSentStatus() {
        let clock = MutableTestClock()
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = MessageOutboxStore(keychain: MockKeychain(), fileURL: fileURL)
        let peer = PeerID(str: "0011223344556677")
        var message = MessageRouter.QueuedMessage(content: "Hello", nickname: "Peer", messageID: "published", timestamp: clock.now)
        message.acceptedNostrRecipientNpub = "published-recipient"
        store.save([peer: [message]])
        let router = MessageRouter(transports: [], now: { clock.now }, outboxStore: store)
        var failures: [String] = []
        router.onMessageDropped = { id, _ in failures.append(id) }
        clock.now = clock.now.addingTimeInterval(25 * 3600)
        router.cleanupExpiredMessages()
        #expect(store.load()[peer] == nil)
        #expect(failures.isEmpty)
    }

    @Test @MainActor
    func acceptedRelayCopyChecksResolvedAliasAndIgnoresMissingNpub() async throws {
        let sender = try NostrIdentity.generate()
        let firstRecipient = try NostrIdentity.generate()
        let rotatedRecipient = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0xB4, count: 32)
        let stableID = PeerID(hexData: noiseKey)
        let shortID = stableID.toShort()
        let keychain = MockKeychain()
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        var queued = MessageRouter.QueuedMessage(
            content: "already on relay",
            nickname: "Peer",
            messageID: "alias-accepted-1",
            timestamp: Date(),
            sendAttempts: 1
        )
        queued.acceptedNostrRecipientNpub = firstRecipient.npub
        store.save([shortID: [queued]])

        var currentNpub: String? = firstRecipient.npub
        let makeFavorite: @Sendable (String) -> FavoritesPersistenceService.FavoriteRelationship = { npub in
            FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: npub,
                peerNickname: "Peer",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: Date(),
                lastUpdated: Date()
            )
        }
        var events: [NostrEvent] = []
        let nostr = NostrTransport(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            dependencies: .init(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [noiseKey: makeFavorite(firstRecipient.npub)] },
                favoriteStatusForNoiseKey: { key in
                    guard key == noiseKey, let npub = currentNpub else { return nil }
                    return makeFavorite(npub)
                },
                favoriteStatusForPeerID: { id in
                    guard id == shortID, let npub = currentNpub else { return nil }
                    return makeFavorite(npub)
                },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { event, completion in
                    events.append(event)
                    completion(true)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                peerInteropStore: NostrPeerInteropStore()
            )
        )
        nostr.senderPeerID = PeerID(str: "1122334455667788")
        let mesh = MockTransport()
        let router = MessageRouter(transports: [mesh, nostr], outboxStore: store)

        // Matching accepted npub must not republish or burn send attempts.
        router.flushOutbox(for: stableID)
        router.failOverOutbox(for: [shortID, stableID], excluding: mesh)
        router.retryUnconfirmedNostrMessages(onRelayReconnect: true)
        #expect(events.isEmpty)
        #expect(store.load()[shortID]?.first?.sendAttempts == 1)

        // When the recipient npub becomes temporarily unresolvable (`nil`),
        // `canTransmit` must NOT treat `nil != acceptedNpub` as a route rotation.
        currentNpub = nil
        router.flushOutbox(for: stableID)
        router.failOverOutbox(for: [shortID, stableID], excluding: mesh)
        router.retryUnconfirmedNostrMessages(onRelayReconnect: true)
        #expect(events.isEmpty)
        #expect(store.load()[shortID]?.first?.sendAttempts == 1)

        // When the peer's Nostr npub actually rotates, flushing against `stableID` publishes once.
        currentNpub = rotatedRecipient.npub
        router.flushOutbox(for: stableID)
        try #require(await TestHelpers.waitUntil({ events.count == 1 }, timeout: TestConstants.settleTimeout))
        #expect(store.load()[shortID]?.first?.acceptedNostrRecipientNpub == rotatedRecipient.npub)
    }

    @Test @MainActor
    func flushOverNostr_cancelsEarlierMeshFailoverTimer() async throws {
        let peerID = PeerID(hexData: Data(repeating: 0xAB, count: 32))
        let peerIdentity = try NostrIdentity.generate()
        let senderIdentity = try NostrIdentity.generate()
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        var sendAttempts = 0
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { senderIdentity },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in
                    sendAttempts += 1
                    completion(true)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        nostr.updateAdditionalNostrRoutes([peerID: peerIdentity.publicKeyHex])
        let ble = MockTransport()
        ble.reachablePeers.insert(peerID)
        let router = MessageRouter(
            transports: [ble, nostr],
            connectedTransportFailoverDelaySeconds: 0
        )

        // Relays down: mesh first, and the failover timer is armed.
        router.sendPrivate("hey there", to: peerID, recipientNickname: "Bob", messageID: "mesh-then-nostr-1")
        #expect(ble.sentPrivateMessages.map(\.messageID) == ["mesh-then-nostr-1"])

        // The BLE entry expires and a relay connects before the timer fires:
        // the flush sends over Nostr, so the old timer must not send again.
        ble.reachablePeers.remove(peerID)
        relaySubject.send(true)
        router.flushOutbox(for: peerID)

        #expect(await TestHelpers.waitUntil({ sendAttempts >= 1 }, timeout: TestConstants.settleTimeout))
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(sendAttempts == 1)
    }

    @Test @MainActor
    func nostrRetry_doesNotResendWhileRetryAwaitsRelayOK() async throws {
        let peerID = PeerID(hexData: Data(repeating: 0xAA, count: 32))
        let peerIdentity = try NostrIdentity.generate()
        let senderIdentity = try NostrIdentity.generate()
        let relaySubject = CurrentValueSubject<Bool, Never>(true)

        var sendAttempts = 0
        var pendingCompletions: [@MainActor (Bool) -> Void] = []
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { senderIdentity },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in
                    sendAttempts += 1
                    pendingCompletions.append(completion)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        nostr.updateAdditionalNostrRoutes([peerID: peerIdentity.publicKeyHex])
        let router = MessageRouter(transports: [nostr])
        var sentMessageIDs: [String] = []
        router.onMessageSent = { id, _ in sentMessageIDs.append(id) }

        router.sendPrivate("hey there", to: peerID, recipientNickname: "Bob", messageID: "nostr-in-flight-1")
        #expect(await TestHelpers.waitUntil({ sendAttempts == 1 }, timeout: TestConstants.settleTimeout))
        pendingCompletions.removeFirst()(false)

        router.retryUnconfirmedNostrMessages()
        #expect(await TestHelpers.waitUntil({ sendAttempts == 2 }, timeout: TestConstants.settleTimeout))

        // The 15 s retry timer runs this same sweep. While send 2 still waits
        // for its relay OK, the sweep must not send the message again.
        router.retryUnconfirmedNostrMessages()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(sendAttempts == 2)

        // If send 2 is rejected, the message is retried again.
        pendingCompletions.removeFirst()(false)
        router.retryUnconfirmedNostrMessages()
        #expect(await TestHelpers.waitUntil({ sendAttempts == 3 }, timeout: TestConstants.settleTimeout))
        pendingCompletions.removeFirst()(true)
        #expect(sentMessageIDs == ["nostr-in-flight-1"])
    }

    @Test @MainActor
    func sendPrivate_silentConnectedBLEAutomaticallyFailsOverUnackedMessageToLiveNostr() async {
        let noiseKey = Data(repeating: 0xF7, count: 32)
        let stableID = PeerID(hexData: noiseKey)
        let shortID = PeerID(publicKey: noiseKey)
        let ble = MockTransport()
        ble.connectedPeers.insert(shortID)
        ble.securePeers = [shortID]
        let nostr = MockTransport()
        nostr.reachablePeers.formUnion([shortID, stableID])
        nostr.promptDelivery = true

        let router = MessageRouter(
            transports: [ble, nostr],
            connectedTransportFailoverDelaySeconds: 0.05
        )
        var sentNotifications: [String] = []
        router.onMessageSent = { id, _ in sentNotifications.append(id) }

        // Sent while BLE still reports connected (e.g. macOS↔iOS ACL kept alive
        // after iOS Control Center Bluetooth toggle) -> initially BLE only.
        router.sendPrivate("Are you there?", to: shortID, recipientNickname: "Alice", messageID: "silent-ble-1")
        #expect(ble.sentPrivateMessages.map(\.messageID) == ["silent-ble-1"])
        #expect(nostr.sentPrivateMessages.isEmpty)

        // BLE stays silently connected and never delivers an ACK -> router
        // automatically fails the same messageID over to live Nostr.
        let failedOver = await TestHelpers.waitUntil(
            { nostr.sentPrivateMessages.map(\.messageID) == ["silent-ble-1"] },
            timeout: TestConstants.settleTimeout
        )
        #expect(failedOver)
        #expect(ble.sentPrivateMessages.count == 1)
        #expect(sentNotifications == ["silent-ble-1"])
    }

    @Test @MainActor
    func sendPrivate_ackedBLEMessageDoesNotFailOverToNostr() async throws {
        let noiseKey = Data(repeating: 0xF8, count: 32)
        let stableID = PeerID(hexData: noiseKey)
        let shortID = PeerID(publicKey: noiseKey)
        let ble = MockTransport()
        ble.connectedPeers.insert(shortID)
        ble.securePeers = [shortID]
        let nostr = MockTransport()
        nostr.reachablePeers.formUnion([shortID, stableID])
        nostr.promptDelivery = true

        let router = MessageRouter(
            transports: [ble, nostr],
            connectedTransportFailoverDelaySeconds: 0.05
        )

        router.sendPrivate("Quick ack", to: shortID, recipientNickname: "Alice", messageID: "acked-ble-1")
        #expect(ble.sentPrivateMessages.map(\.messageID) == ["acked-ble-1"])
        router.markDelivered("acked-ble-1", from: [shortID])

        try await Task.sleep(nanoseconds: 120_000_000)
        #expect(nostr.sentPrivateMessages.isEmpty)
    }

    @Test @MainActor
    func nostrAcceptedMessageNeverFallsBackToCouriersOrBridgeDropsOnRelayFlap() async throws {
        let recipientKey = Data(repeating: 0xE1, count: 32)
        let recipientID = PeerID(hexData: recipientKey)
        let courierKey = Data(repeating: 0xE2, count: 32)
        let courierID = PeerID(publicKey: courierKey)
        let peerIdentity = try NostrIdentity.generate()
        let senderIdentity = try NostrIdentity.generate()
        let relaySubject = CurrentValueSubject<Bool, Never>(true)

        var nostrSends = 0
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { senderIdentity },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in
                    nostrSends += 1
                    completion(true)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        nostr.updateAdditionalNostrRoutes([recipientID: peerIdentity.publicKeyHex])

        let ble = MockTransport()
        ble.connectedPeers.insert(courierID)
        ble.updatePeerSnapshots([Self.snapshot(courierID, key: courierKey, verified: true)])

        let router = MessageRouter(
            transports: [ble, nostr],
            courierDirectory: Self.directory(recipient: recipientID, recipientKey: recipientKey)
        )
        var bridgeDeposits = 0
        router.bridgeCourierDeposit = { _, _, _, completion in
            bridgeDeposits += 1
            completion(true)
        }
        var carried: [String] = []
        var sent: [String] = []
        router.onMessageCarried = { id, _ in carried.append(id) }
        router.onMessageSent = { id, _ in sent.append(id) }

        // 1. Send while Nostr relays are connected -> relay OK marks acceptedNostrRecipientNpub.
        router.sendPrivate("still", to: recipientID, recipientNickname: "lulu", messageID: "nostr-ok-1")
        #expect(await TestHelpers.waitUntil({ nostrSends == 1 && sent == ["nostr-ok-1"] }, timeout: TestConstants.settleTimeout))
        #expect(ble.sentCourierMessages.isEmpty)
        #expect(bridgeDeposits == 0)
        #expect(carried.isEmpty)

        // 2. While Nostr is still live, a nearby BLE peer connecting must NOT pick up the DM.
        router.courierBecameAvailable(courierID)
        #expect(ble.sentCourierMessages.isEmpty)
        #expect(carried.isEmpty)

        // 3. Relays later disconnect (e.g. phone waking up -> "Queued for Nostr relay"):
        //    neither the bridge/courier sweep nor a BLE peer connect may hand an already
        //    relay-accepted DM to couriers or flip its status to `.carried`.
        relaySubject.send(false)
        #expect(await TestHelpers.waitUntil({ !nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))

        router.retryBridgeCourierDeposits()
        router.courierBecameAvailable(courierID)
        #expect(ble.sentCourierMessages.isEmpty)
        #expect(bridgeDeposits == 0)
        #expect(carried.isEmpty)
    }

    @Test @MainActor
    func courierBecameAvailable_skipsMessagesWithLivePromptRoute() async {
        let recipientKey = Data(repeating: 0xE3, count: 32)
        let recipientID = PeerID(publicKey: recipientKey)
        let courierKey = Data(repeating: 0xE4, count: 32)
        let courierID = PeerID(publicKey: courierKey)

        let ble = MockTransport()
        ble.connectedPeers.insert(courierID)
        ble.updatePeerSnapshots([Self.snapshot(courierID, key: courierKey, verified: true)])

        let nostr = MockTransport()
        nostr.reachablePeers.insert(recipientID)
        nostr.promptDelivery = true

        let router = MessageRouter(
            transports: [ble, nostr],
            courierDirectory: Self.directory(recipient: recipientID, recipientKey: recipientKey)
        )
        var carried: [String] = []
        router.onMessageCarried = { id, _ in carried.append(id) }

        router.sendPrivate("hello", to: recipientID, recipientNickname: "lulu", messageID: "live-route-1")
        router.courierBecameAvailable(courierID)

        #expect(ble.sentCourierMessages.isEmpty)
        #expect(carried.isEmpty)
    }

    @Test @MainActor
    func sendPrivate_extendedRemoteMediaMarkerRoutesOnlyViaNostrAndSkipsBLEAndCouriers() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let recipientKey = Data(repeating: 0xF1, count: 32)
        let recipientID = PeerID(hexData: recipientKey)
        let courierKey = Data(repeating: 0xF2, count: 32)
        let courierID = PeerID(publicKey: courierKey)
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        let favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
            recipientKey: FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: recipientKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "lulu",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: Date(timeIntervalSince1970: 1),
                lastUpdated: Date(timeIntervalSince1970: 2)
            )
        ]

        var nostrSentEvents: [NostrEvent] = []
        let nostr = NostrTransport(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychain()),
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { favorites },
                favoriteStatusForNoiseKey: { favorites[$0] },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { event, completion in
                    guard relaySubject.value else {
                        completion(false)
                        return
                    }
                    nostrSentEvents.append(event)
                    completion(true)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )

        let ble = MockTransport()
        ble.connectedPeers.insert(recipientID)
        ble.connectedPeers.insert(courierID)
        ble.updatePeerSnapshots([
            Self.snapshot(recipientID, key: recipientKey, verified: true),
            Self.snapshot(courierID, key: courierKey, verified: true)
        ])

        let router = MessageRouter(
            transports: [ble, nostr],
            courierDirectory: Self.directory(recipient: recipientID, recipientKey: recipientKey)
        )
        var bridgeDeposits = 0
        router.bridgeCourierDeposit = { _, _, _, completion in
            bridgeDeposits += 1
            completion(true)
        }

        let sealed = try EncryptedRemoteMedia.seal(plaintext: Data(repeating: 0x42, count: 1024))
        let descriptor = EncryptedRemoteMediaDescriptor(
            v: EncryptedRemoteMediaDescriptor.currentVersion,
            u: "https://blossom.primal.net/\(sealed.cipherSha256Hex)",
            k: Base64URLCoding.encode(sealed.keyData),
            h: sealed.cipherSha256Hex,
            p: sealed.plainSha256Hex,
            m: "image/jpeg",
            n: "photo.jpg",
            s: 1024
        )
        let marker = try EncryptedRemoteMedia.encodeMarker(descriptor)
        #expect(marker.utf8.count > PrivateMessagePacket.maxContentUTF8Bytes)

        // Even while BLE is connected and Nostr relays are offline, the >255-byte
        // media marker must NEVER go over BLE or BLE/bridge couriers.
        router.sendPrivate(marker, to: recipientID, recipientNickname: "lulu", messageID: "media-nostr-only-1")
        router.flushOutbox(for: recipientID)
        router.retryBridgeCourierDeposits()
        router.courierBecameAvailable(courierID)

        #expect(ble.sentPrivateMessages.isEmpty)
        #expect(ble.sentCourierMessages.isEmpty)
        #expect(bridgeDeposits == 0)
        #expect(nostrSentEvents.isEmpty)

        // Once Nostr relays come online, the queued marker delivers over Nostr.
        relaySubject.send(true)
        #expect(await TestHelpers.waitUntil({ nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))
        router.retryUnconfirmedNostrMessages(onRelayReconnect: true)
        #expect(await TestHelpers.waitUntil({ nostrSentEvents.count == 1 }, timeout: TestConstants.settleTimeout))
        #expect(ble.sentPrivateMessages.isEmpty)
        let delivered = try Self.decodeFavoriteNotificationContent(from: nostrSentEvents[0], recipient: recipient)
        #expect(EncryptedRemoteMedia.parseMarker(from: delivered) == descriptor)
    }
}

/// Mutable wall clock injected into `MessageRouter` so TTL expiry is testable
/// without real waiting.
private final class MutableTestClock {
    var now = Date(timeIntervalSince1970: 1_700_000_000)
}
