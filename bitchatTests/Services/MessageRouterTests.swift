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

    @Test("A block during an open bridge deposit keeps the relay's answer and stops every retry", arguments: [true, false])
    @MainActor
    func blockDuringBridgeDeposit_keepsTheAnswerAndStopsRetries(relayAccepts: Bool) throws {
        let recipient = PeerID(str: "00000000000000bb")
        let router = MessageRouter(
            transports: [MockTransport()],
            courierDirectory: Self.directory(recipient: recipient, recipientKey: Data(repeating: 0xBB, count: 32))
        )
        var completions: [@MainActor (Bool) -> Void] = []
        router.bridgeCourierDeposit = { _, _, _, completion in completions.append(completion) }
        router.cancelQueuedBridgeDeposit = { _, _ in false }
        var isBlocked = false
        router.isRecipientBlocked = { _ in isBlocked }
        var sent: [String] = []
        var dropped: [String] = []
        router.onMessageSent = { messageID, _ in sent.append(messageID) }
        router.onMessageDropped = { messageID, _ in dropped.append(messageID) }

        router.sendPrivate("Hello", to: recipient, recipientNickname: "Peer", messageID: "open-deposit")
        let answer = try #require(completions.first)
        isBlocked = true
        router.dropMessagesToBlockedPeers()
        #expect(dropped.isEmpty)

        answer(relayAccepts)
        #expect(sent == (relayAccepts ? ["open-deposit"] : []))
        #expect(dropped == (relayAccepts ? [] : ["open-deposit"]))

        isBlocked = false
        router.retryBridgeCourierDeposits()
        #expect(completions.count == 1)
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
        let recipientKey = Data(repeating: 0xD1, count: 32)
        let recipientID = PeerID(hexData: recipientKey)
        let courierKey = Data(repeating: 0xD2, count: 32)
        let courierID = PeerID(publicKey: courierKey)
        let relaySubject = CurrentValueSubject<Bool, Never>(true)

        // Mesh-only favorite (known Noise key, no direct Nostr route): bridge
        // courier drops provide internet delivery when Nostr policy allows it.
        let relationship = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: recipientKey,
            peerNostrPublicKey: nil,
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

        // When Nostr policy reopens for a mesh-only offline peer, bridge deposit proceeds.
        relaySubject.send(false)
        #expect(await TestHelpers.waitUntil({ !nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))
        allowNostr = true
        router.retryBridgeCourierDeposits()
        #expect(bridgeDeposits == 1)
    }

    @Test("Nostr-queued DM during relay wakeup defers physical BLE couriers, skips redundant bridge drops, and sends cleanly on reconnect")
    @MainActor
    func nostrQueuedSendDefersPhysicalCourierAndSkipsRedundantBridgeDrop() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let recipientKey = Data(repeating: 0xD3, count: 32)
        let recipientID = PeerID(hexData: recipientKey)
        let courierKey = Data(repeating: 0xD4, count: 32)
        let courierID = PeerID(publicKey: courierKey)
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

        var nostrSends = 0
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
                sendEventImmediately: { _, completion in
                    guard relaySubject.value else {
                        completion(false)
                        return
                    }
                    nostrSends += 1
                    completion(true)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        nostr.updateAdditionalNostrRoutes([recipientID: recipient.publicKeyHex])

        let ble = MockTransport()
        ble.connectedPeers.insert(courierID)
        ble.updatePeerSnapshots([Self.snapshot(courierID, key: courierKey, verified: true)])

        let router = MessageRouter(
            transports: [ble, nostr],
            courierDirectory: Self.directory(recipient: recipientID, recipientKey: recipientKey),
            nostrCourierFallbackDelaySeconds: 0.2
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

        // 1. Send while Nostr relays are waking up ("Queued for Nostr relay") with a BLE peer nearby.
        router.sendPrivate("Like bad man", to: recipientID, recipientNickname: "lulu", messageID: "queued-nostr-1")
        router.courierBecameAvailable(courierID)
        router.retryBridgeCourierDeposits()

        #expect(ble.sentCourierMessages.isEmpty)
        #expect(bridgeDeposits == 0)
        #expect(carried.isEmpty)
        #expect(sent.isEmpty)

        // 2. Relays finish connecting before the grace window expires -> direct NIP-17 OK marks `.sent`,
        //    cancels the deferred courier fallback, and never flashes `.carried`.
        relaySubject.send(true)
        #expect(await TestHelpers.waitUntil({ nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))
        router.retryUnconfirmedNostrMessages(onRelayReconnect: true)
        #expect(await TestHelpers.waitUntil({ nostrSends == 1 && sent == ["queued-nostr-1"] }, timeout: TestConstants.settleTimeout))

        // Wait past the original grace delay to prove the deferred courier timer was cancelled.
        try await Task.sleep(nanoseconds: 250_000_000)
        #expect(ble.sentCourierMessages.isEmpty)
        #expect(bridgeDeposits == 0)
        #expect(carried.isEmpty)
    }

    @Test("Nostr-queued DM falls back to physical BLE couriers after grace window or immediately when Nostr goes offline")
    @MainActor
    func nostrQueuedSendFallsBackAfterGraceWindowOrWhenOffline() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let recipientKey = Data(repeating: 0xD5, count: 32)
        let recipientID = PeerID(hexData: recipientKey)
        let courierKey = Data(repeating: 0xD6, count: 32)
        let courierID = PeerID(publicKey: courierKey)
        let relaySubject = CurrentValueSubject<Bool, Never>(false)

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
                sendEventImmediately: { _, completion in completion(false) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        nostr.updateAdditionalNostrRoutes([recipientID: recipient.publicKeyHex])

        let ble = MockTransport()
        ble.connectedPeers.insert(courierID)
        ble.updatePeerSnapshots([Self.snapshot(courierID, key: courierKey, verified: true)])

        // Part A: prolonged relay outage falls back to physical BLE courier after grace window,
        // still skipping redundant kind-1401 bridge drops.
        let shortGraceRouter = MessageRouter(
            transports: [ble, nostr],
            courierDirectory: Self.directory(recipient: recipientID, recipientKey: recipientKey),
            nostrCourierFallbackDelaySeconds: 0.05
        )
        var bridgeDeposits = 0
        shortGraceRouter.bridgeCourierDeposit = { _, _, _, completion in
            bridgeDeposits += 1
            completion(true)
        }
        var carried: [String] = []
        shortGraceRouter.onMessageCarried = { id, _ in carried.append(id) }

        shortGraceRouter.sendPrivate("prolonged outage", to: recipientID, recipientNickname: "lulu", messageID: "outage-1")
        #expect(ble.sentCourierMessages.isEmpty)
        #expect(carried.isEmpty)

        let didFallback = await TestHelpers.waitUntil({
            ble.sentCourierMessages.count == 1 && carried == ["outage-1"]
        }, timeout: TestConstants.settleTimeout)
        #expect(didFallback)
        #expect(bridgeDeposits == 0)

        // Part B: truly offline (`isNostrDeliveryAllowed == false`) deposits immediately with zero delay.
        let offlineBLE = MockTransport()
        offlineBLE.connectedPeers.insert(courierID)
        offlineBLE.updatePeerSnapshots([Self.snapshot(courierID, key: courierKey, verified: true)])
        carried.removeAll()
        var allowNostr = false
        let offlineRouter = MessageRouter(
            transports: [offlineBLE, nostr],
            courierDirectory: Self.directory(recipient: recipientID, recipientKey: recipientKey),
            nostrCourierFallbackDelaySeconds: 60.0
        )
        offlineRouter.isNostrDeliveryAllowed = { allowNostr }
        offlineRouter.onMessageCarried = { id, _ in carried.append(id) }

        offlineRouter.sendPrivate("airplane mode", to: recipientID, recipientNickname: "lulu", messageID: "offline-1")
        #expect(offlineBLE.sentCourierMessages.map(\.messageID) == ["offline-1"])
        #expect(carried == ["offline-1"])

        // Part C: transitioning from online-queued to offline lets retryBridgeCourierDeposits immediately hand off.
        carried.removeAll()
        allowNostr = true
        offlineRouter.sendPrivate("lost signal mid-queue", to: recipientID, recipientNickname: "lulu", messageID: "offline-2")
        #expect(offlineBLE.sentCourierMessages.map(\.messageID) == ["offline-1"])
        allowNostr = false
        offlineRouter.retryBridgeCourierDeposits()
        #expect(offlineBLE.sentCourierMessages.map(\.messageID) == ["offline-1", "offline-2"])
        #expect(carried == ["offline-2"])
    }

    @Test("sendDeliveryAck prefers connected BLE, falls back to live Nostr when off-mesh, and returns false when offline")
    @MainActor
    func sendDeliveryAckRoutesViaLiveNostrWhenOffMesh() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let recipientKey = Data(repeating: 0xD7, count: 32)
        let recipientID = PeerID(hexData: recipientKey)
        let relaySubject = CurrentValueSubject<Bool, Never>(true)
        var nostrAckCount = 0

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
                sendEventImmediately: { _, completion in
                    nostrAckCount += 1
                    completion(true)
                },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        nostr.updateAdditionalNostrRoutes([recipientID: recipient.publicKeyHex])
        #expect(await TestHelpers.waitUntil({ nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))

        let ble = MockTransport()
        let router = MessageRouter(transports: [ble, nostr])

        // 1. Peer off-mesh (courier/bridge delivery) with live Nostr -> routes DELIVERED over Nostr.
        #expect(router.sendDeliveryAck(for: "courier-msg-1", to: recipientID))
        #expect(await TestHelpers.waitUntil({ nostrAckCount == 1 }, timeout: TestConstants.settleTimeout))
        #expect(ble.sentDeliveryAcks.isEmpty)

        // 2. Peer directly connected & secure on BLE -> BLE wins over Nostr.
        ble.connectedPeers.insert(recipientID)
        ble.securePeers = [recipientID]
        #expect(router.sendDeliveryAck(for: "ble-msg-1", to: recipientID))
        #expect(ble.sentDeliveryAcks.count == 1)
        #expect(ble.sentDeliveryAcks.first?.messageID == "ble-msg-1")

        // 3. Peer offline on both BLE and Nostr -> returns false.
        ble.connectedPeers.removeAll()
        ble.securePeers = []
        relaySubject.send(false)
        #expect(await TestHelpers.waitUntil({ !nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))
        #expect(!router.sendDeliveryAck(for: "offline-msg-1", to: recipientID))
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

    private static func decodeFavoriteNotificationContent(
        from event: NostrEvent,
        recipient: NostrIdentity
    ) throws -> String {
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
        let privateMessage = try #require(PrivateMessagePacket.decode(from: payload.data))
        return privateMessage.content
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

    @Test("A block during an open relay publish keeps the relay's answer and stops every retry", arguments: [true, false])
    @MainActor
    func blockDuringRelayPublish_keepsTheAnswerAndStopsRetries(relayAccepts: Bool) async throws {
        let peerID = PeerID(hexData: Data(repeating: 0xAB, count: 32))
        let peerIdentity = try NostrIdentity.generate()
        let senderIdentity = try NostrIdentity.generate()
        var completions: [(Bool) -> Void] = []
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
                sendEventImmediately: { _, completion in completions.append(completion) },
                scheduleAfter: { _, _ in },
                relayConnectivity: { Just(true).eraseToAnyPublisher() }
            )
        )
        nostr.updateAdditionalNostrRoutes([peerID: peerIdentity.publicKeyHex])
        let mesh = MockTransport()
        let router = MessageRouter(transports: [mesh, nostr])
        var blocked = false
        router.isRecipientBlocked = { _ in blocked }
        var sent: [String] = []
        var dropped: [String] = []
        router.onMessageSent = { id, _ in sent.append(id) }
        router.onMessageDropped = { id, _ in dropped.append(id) }

        router.sendPrivate("hi", to: peerID, recipientNickname: "Bob", messageID: "open-publish")
        #expect(await TestHelpers.waitUntil({ completions.count == 1 }, timeout: TestConstants.settleTimeout))
        blocked = true
        router.dropMessagesToBlockedPeers()
        #expect(dropped.isEmpty)
        // A mesh link that returns now must not carry the message.
        mesh.connectedPeers.insert(peerID.toShort())
        router.flushOutbox(for: peerID.toShort())
        #expect(mesh.sentPrivateMessages.isEmpty)

        completions[0](relayAccepts)
        #expect(sent == (relayAccepts ? ["open-publish"] : []))
        #expect(dropped == (relayAccepts ? [] : ["open-publish"]))

        blocked = false
        router.flushOutbox(for: peerID.toShort())
        router.retryUnconfirmedNostrMessages()
        #expect(mesh.sentPrivateMessages.isEmpty)
        #expect(completions.count == 1)
    }

    @Test("Mail saved before a block is not sent after a restart")
    @MainActor
    func flushAllOutbox_dropsStoredMessagesToBlockedPeers() {
        let blockedPeer = PeerID(str: "00000000000000e1")
        let otherPeer = PeerID(str: "00000000000000e2")
        let mesh = MockTransport()
        let router = MessageRouter(transports: [mesh])
        router.sendPrivate("old", to: blockedPeer, recipientNickname: "Mallory", messageID: "blocked-1")
        router.sendPrivate("ok", to: otherPeer, recipientNickname: "Bob", messageID: "other-1")
        var isBlocked = true
        router.isRecipientBlocked = { isBlocked && $0 == blockedPeer }
        router.flushAllOutbox()

        isBlocked = false
        mesh.connectedPeers = [blockedPeer, otherPeer]
        router.flushAllOutbox()
        #expect(mesh.sentPrivateMessages.map(\.messageID) == ["other-1"])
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

    @Test @MainActor
    func flushAllOutbox_merges16HexAnd64HexAliasesInChronologicalOrder() {
        let clock = MutableTestClock()
        let transport = MockTransport()
        let router = MessageRouter(transports: [transport], now: { clock.now })

        let noiseKey = Data(repeating: 0x5A, count: 32)
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()

        // Queue interleaved messages across the 64-hex stable key and 16-hex short key while offline.
        router.sendPrivate("first", to: stablePeerID, recipientNickname: "Peer", messageID: "m1")
        clock.now = clock.now.addingTimeInterval(1)
        router.sendPrivate("second", to: shortPeerID, recipientNickname: "Peer", messageID: "m2")
        clock.now = clock.now.addingTimeInterval(1)
        router.sendPrivate("third", to: stablePeerID, recipientNickname: "Peer", messageID: "m3")
        clock.now = clock.now.addingTimeInterval(1)
        router.sendPrivate("fourth", to: shortPeerID, recipientNickname: "Peer", messageID: "m4")
        #expect(transport.sentPrivateMessages.isEmpty)

        // When the peer becomes reachable, flushAllOutbox must flush all aliases for the
        // peer once in strict chronological order (never split by dictionary key hash order).
        transport.connectedPeers = [shortPeerID, stablePeerID]
        transport.securePeers = [shortPeerID, stablePeerID]
        router.flushAllOutbox()

        #expect(transport.sentPrivateMessages.map(\.messageID) == ["m1", "m2", "m3", "m4"])
        #expect(transport.sentPrivateMessages.map(\.peerID) == [stablePeerID, shortPeerID, stablePeerID, shortPeerID])

        // Also verify fallback when only the 16-hex short ID is connected on BLE.
        transport.resetRecordings()
        transport.connectedPeers = [shortPeerID]
        transport.securePeers = [shortPeerID]
        router.flushAllOutbox()

        #expect(transport.sentPrivateMessages.map(\.messageID) == ["m1", "m2", "m3", "m4"])
        #expect(transport.sentPrivateMessages.allSatisfy { $0.peerID == shortPeerID })
    }

    @Test("Reconnect-grade retry rescues a BLE-sent DM whose failover timer expired while Nostr delivery was disallowed")
    @MainActor
    func retryWithOnRelayReconnectRescuesBLEFailoverDMQueuedWhileNostrDisallowed() async throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let recipientKey = Data(repeating: 0x91, count: 32)
        let recipientID = PeerID(hexData: recipientKey)
        let relationship = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: recipientKey,
            peerNostrPublicKey: recipient.npub,
            peerNickname: "Alice",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(),
            lastUpdated: Date()
        )

        var nostrSentEvents: [NostrEvent] = []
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
                sendEvent: { nostrSentEvents.append($0) },
                sendEventImmediately: { event, completion in
                    nostrSentEvents.append(event)
                    completion(true)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { Just(true).eraseToAnyPublisher() }
            )
        )
        #expect(await TestHelpers.waitUntil({ nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))

        let ble = MockTransport()
        ble.connectedPeers.insert(recipientID)
        let router = MessageRouter(
            transports: [ble, nostr],
            connectedTransportFailoverDelaySeconds: 0.02
        )
        var allowNostr = false
        router.isNostrDeliveryAllowed = { allowNostr }

        router.sendPrivate("ble silent link", to: recipientID, recipientNickname: "Alice", messageID: "ble-failover-1")
        #expect(ble.sentPrivateMessages.count == 1)

        // Let the 20ms connected-transport failover timer expire while Nostr is disallowed.
        try? await Task.sleep(for: .milliseconds(50))
        ble.connectedPeers.remove(recipientID)
        #expect(nostrSentEvents.isEmpty)

        // Once Nostr delivery is allowed again, `onRelayReconnect: false` leaves the BLE-sent DM stranded,
        // whereas `onRelayReconnect: true` (used by foreground/focus flush) rescues it over Nostr.
        allowNostr = true
        router.retryUnconfirmedNostrMessages(onRelayReconnect: false)
        try? await Task.sleep(for: .milliseconds(40))
        #expect(nostrSentEvents.isEmpty)

        router.retryUnconfirmedNostrMessages(onRelayReconnect: true)
        #expect(await TestHelpers.waitUntil({ nostrSentEvents.count == 1 }, timeout: TestConstants.settleTimeout))
    }
}

/// Mutable wall clock injected into `MessageRouter` so TTL expiry is testable
/// without real waiting.
private final class MutableTestClock {
    var now = Date(timeIntervalSince1970: 1_700_000_000)
}
