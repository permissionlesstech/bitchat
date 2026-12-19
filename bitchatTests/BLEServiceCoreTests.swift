//
// BLEServiceCoreTests.swift
// bitchatTests
//
// Focused BLEService tests for packet handling behavior.
//

import Testing
import Foundation
import os
import CoreBluetooth
import BitFoundation
@testable import bitchat

struct BLEServiceCoreTests {

    /// Records ping completions (delivered on the main actor) so the
    /// injected-clock test can assert from its own thread.
    private final class MeshPingResultCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [MeshPingResult?] = []
        var results: [MeshPingResult?] { lock.withLock { recorded } }
        func record(_ result: MeshPingResult?) {
            lock.withLock { recorded.append(result) }
        }
    }

    /// The ping deadline asserted on an injected clock: the real 10s
    /// product constant, no wall-clock in the loop. This is the pattern
    /// for every engine deadline — the timeout must not fire early, must
    /// fire exactly once at the deadline, and must stay consumed after.
    @Test
    func meshPingTimesOutOnTheInjectedClockExactlyOnce() async throws {
        let scheduler = BLEEngineManualScheduler()
        let ble = makeService(engineScheduler: scheduler)
        let peer = PeerID(str: "aabbccdd00112233")
        ble._test_seedConnectedPeer(peer, nickname: "Alice")

        let collector = MeshPingResultCollector()
        ble.sendMeshPing(to: peer) { result in
            collector.record(result)
        }
        // The probe registers and its deadline schedules on the engine;
        // fence that submission before touching the clock.
        await ble._test_drainNoiseMessagePipeline()
        #expect(scheduler.pendingCount == 1)

        // A hair before the deadline nothing may fire.
        scheduler.advance(by: TransportConfig.meshPingTimeoutSeconds - 0.01)
        await ble._test_drainNoiseMessagePipeline()
        #expect(collector.results.isEmpty)

        // Crossing the deadline expires the probe: nil, exactly once, on
        // the main actor.
        scheduler.advance(by: 0.02)
        let completed = await TestHelpers.waitUntil(
            { collector.results.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(completed)
        #expect(collector.results == [nil])

        // The deadline is consumed — more time cannot re-fire it.
        scheduler.advance(by: TransportConfig.meshPingTimeoutSeconds * 2)
        await ble._test_drainNoiseMessagePipeline()
        #expect(collector.results.count == 1)
    }

    @Test
    func duplicatePacket_isDeduped() async throws {
        let ble = makeService()
        let delegate = PublicCaptureDelegate()
        ble.eventDelegate = delegate

        // Public messages must carry a valid signature from the claimed sender;
        // sign the packet and preseed the sender's signing key so the receiver
        // can verify it (production `sendMessage` signs public broadcasts too).
        let signer = makeNoiseService()
        let sender = PeerID(str: "1122334455667788")
        let timestamp = UInt64(Date().timeIntervalSince1970 * 1000)
        let unsigned = makePublicPacket(content: "Hello", sender: sender, timestamp: timestamp)
        let packet = try #require(signer.signPacket(unsigned), "Failed to sign public message")
        let signingKey = signer.getSigningPublicKeyData()

        ble._test_handlePacket(packet, fromPeerID: sender, signingPublicKey: signingKey)
        let receivedFirst = await TestHelpers.waitUntil(
            { delegate.publicMessagesSnapshot().count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(receivedFirst)

        ble._test_handlePacket(packet, fromPeerID: sender, signingPublicKey: signingKey)
        await ble._test_drainAllPipelines()

        let messages = delegate.publicMessagesSnapshot()
        #expect(messages.count == 1)
        #expect(messages.first?.content == "Hello")
    }

    @Test
    func staleBroadcast_isIgnored() async {
        let ble = makeService()
        let delegate = PublicCaptureDelegate()
        ble.eventDelegate = delegate

        let sender = PeerID(str: "A1B2C3D4E5F60708")
        let oldTimestamp = UInt64(Date().addingTimeInterval(-901).timeIntervalSince1970 * 1000)
        let packet = makePublicPacket(content: "Old", sender: sender, timestamp: oldTimestamp)

        ble._test_handlePacket(packet, fromPeerID: sender)

        let didReceive = await TestHelpers.waitUntil({ !delegate.publicMessagesSnapshot().isEmpty }, timeout: TestConstants.negativeWaitWindow)
        #expect(!didReceive)
        #expect(delegate.publicMessagesSnapshot().isEmpty)
    }

    @Test
    func announceSenderMismatch_isRejected() async throws {
        let ble = makeService()

        let signer = makeNoiseService()
        let announcement = AnnouncementPacket(
            nickname: "Spoof",
            noisePublicKey: signer.getStaticPublicKeyData(),
            signingPublicKey: signer.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let payload = try #require(announcement.encode(), "Failed to encode announcement")

        let derivedPeerID = PeerID(publicKey: announcement.noisePublicKey)
        let wrongFirst = derivedPeerID.bare.first == "0" ? "1" : "0"
        let wrongBare = String(wrongFirst) + String(derivedPeerID.bare.dropFirst())
        let wrongPeerID = PeerID(str: wrongBare)
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(hexString: wrongPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 7
        )
        let signed = try #require(signer.signPacket(packet), "Failed to sign announce packet")

        ble._test_handlePacket(signed, fromPeerID: wrongPeerID, preseedPeer: false)

        _ = await TestHelpers.waitUntil({ !ble.currentPeerSnapshots().isEmpty }, timeout: TestConstants.negativeWaitWindow)
        #expect(ble.currentPeerSnapshots().isEmpty)
    }

    @Test
    func unsignedAndBadSignatureLeaveDoNotEvictOrRelayClaimedPeer() async throws {
        // A relay waits 10-220 ms on the engine clock, and the drain does not
        // wait for it. The test owns that clock and moves it past the wait
        // before each relay check.
        let scheduler = BLEEngineManualScheduler()
        let ble = makeService(engineScheduler: scheduler)
        let alice = makeNoiseService()
        let mallory = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record

        let unsigned = makeLeavePacket(sender: alicePeerID, marker: "unsigned")
        ble._test_handlePacket(
            unsigned,
            fromPeerID: alicePeerID,
            signingPublicKey: alice.getSigningPublicKeyData()
        )

        await ble._test_drainAllPipelines()
        scheduler.advance(by: 1)
        #expect(outbound.count(ofType: .leave) == 0)
        #expect(ble.currentPeerSnapshots().contains { $0.peerID == alicePeerID })

        let badSignature = try #require(
            mallory.signPacket(makeLeavePacket(sender: alicePeerID, marker: "bad-signature"))
        )
        ble._test_handlePacket(
            badSignature,
            fromPeerID: alicePeerID,
            signingPublicKey: alice.getSigningPublicKeyData()
        )

        await ble._test_drainAllPipelines()
        scheduler.advance(by: 1)
        #expect(outbound.count(ofType: .leave) == 0)
        #expect(ble.currentPeerSnapshots().contains { $0.peerID == alicePeerID })
    }

    @Test
    func validSignedLeaveEvictsSessionAndRelays() async throws {
        let ble = makeService()
        let alice = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())

        // Establish a real session so the leave regression also verifies that
        // stale secure-delivery state is retired, not just the peer-list row.
        let message1 = try ble._test_noiseInitiateHandshake(with: alicePeerID)
        let message2 = try #require(
            try alice.processHandshakeMessage(from: ble.myPeerID, message: message1)
        )
        let message3 = try #require(
            try ble._test_noiseProcessHandshakeMessage(from: alicePeerID, message: message2)
        )
        _ = try alice.processHandshakeMessage(from: ble.myPeerID, message: message3)
        #expect(ble.canDeliverSecurely(to: alicePeerID))
        let centralUUID = "central-valid-leave"
        ble._test_bindCentral(centralUUID, to: alicePeerID)
        ble._test_markNoiseAuthenticatedCentral(centralUUID, to: alicePeerID)
        #expect(ble._test_isNoiseAuthenticatedCentral(centralUUID, for: alicePeerID))

        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record
        let signedLeave = try #require(
            alice.signPacket(makeLeavePacket(sender: alicePeerID, marker: "valid"))
        )
        ble._test_handlePacket(
            signedLeave,
            fromPeerID: alicePeerID,
            signingPublicKey: alice.getSigningPublicKeyData()
        )

        let evicted = await TestHelpers.waitUntil(
            {
                !ble.currentPeerSnapshots().contains { $0.peerID == alicePeerID }
                    && !ble.canDeliverSecurely(to: alicePeerID)
                    && !ble._test_isNoiseAuthenticatedCentral(centralUUID, for: alicePeerID)
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(evicted)
        let relayed = await TestHelpers.waitUntil(
            { outbound.count(ofType: .leave) == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(relayed)
    }

    @Test
    func oldSignedLeaveMarkedRSRDoesNotEvictSessionOrPassIngress() async throws {
        // Follow-up to #2105: `isRSR` is excluded from Ed25519 signing, and gossip sync
        // never stores or serves LEAVE packets. A connected sync neighbor must
        // not be able to attach `isRSR = true` to an old captured LEAVE to tear
        // down an active Noise session or retire authenticated links.
        let scheduler = BLEEngineManualScheduler()
        let ble = makeService(engineScheduler: scheduler)
        let alice = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let responderPeerID = PeerID(str: "9988776655443322")

        let message1 = try ble._test_noiseInitiateHandshake(with: alicePeerID)
        let message2 = try #require(
            try alice.processHandshakeMessage(from: ble.myPeerID, message: message1)
        )
        let message3 = try #require(
            try ble._test_noiseProcessHandshakeMessage(from: alicePeerID, message: message2)
        )
        _ = try alice.processHandshakeMessage(from: ble.myPeerID, message: message3)
        #expect(ble.canDeliverSecurely(to: alicePeerID))

        let aliceLink = "central-alice-live"
        ble._test_bindCentral(aliceLink, to: alicePeerID)
        ble._test_markNoiseAuthenticatedCentral(aliceLink, to: alicePeerID)

        let responderLink = "central-sync-responder"
        ble._test_bindCentral(responderLink, to: responderPeerID)
        ble.requestSyncManager.registerRequest(to: responderPeerID)

        let oldLeave = BitchatPacket(
            type: MessageType.leave.rawValue,
            senderID: alicePeerID.routingData ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000) - 3_600_000,
            payload: Data("old-leave".utf8),
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )
        var rsrLeave = try #require(alice.signPacket(oldLeave))
        rsrLeave.ttl = 0
        rsrLeave.isRSR = true

        // 1. Full ingress path over a solicited bound sync neighbor's link.
        ble._test_ingestFrame(rsrLeave, link: .central(responderLink))
        // 2. Direct handler defense-in-depth path.
        ble._test_handlePacket(
            rsrLeave,
            fromPeerID: alicePeerID,
            signingPublicKey: alice.getSigningPublicKeyData()
        )
        await ble._test_drainAllPipelines()
        scheduler.advance(by: 1)

        #expect(ble.canDeliverSecurely(to: alicePeerID))
        #expect(ble._test_isNoiseAuthenticatedCentral(aliceLink, for: alicePeerID))
        #expect(ble.currentPeerSnapshots().contains { $0.peerID == alicePeerID })
    }

    @Test
    func ingressAllowsRelayedSenderOnBoundLink() async throws {
        let ble = makeService()
        let boundPeer = PeerID(str: "1122334455667788")
        let relayedSender = PeerID(str: "8899aabbccddeeff")
        let packet = makePublicPacket(
            content: "Relayed",
            sender: relayedSender,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000)
        )

        #expect(ble._test_acceptsIngress(packet: packet, boundPeerID: boundPeer))
    }

    @Test
    func ingressAllowsDirectAnnounceThatConflictsWithBoundLink() async throws {
        // Peer-ID rotation heal: the announce must reach signature
        // verification, which decides whether the link rebinds.
        let ble = makeService()
        let boundPeer = PeerID(str: "1122334455667788")
        let claimedPeer = PeerID(str: "8899aabbccddeeff")
        let packet = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(hexString: claimedPeer.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data(),
            signature: nil,
            ttl: 7
        )

        #expect(ble._test_acceptsIngress(packet: packet, boundPeerID: boundPeer))
    }

    @Test
    func ingressRejectsRequestSyncThatConflictsWithBoundLink() async throws {
        let ble = makeService()
        let boundPeer = PeerID(str: "1122334455667788")
        let claimedPeer = PeerID(str: "8899aabbccddeeff")
        let packet = BitchatPacket(
            type: MessageType.requestSync.rawValue,
            senderID: Data(hexString: claimedPeer.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data(),
            signature: nil,
            ttl: 0
        )

        #expect(!ble._test_acceptsIngress(packet: packet, boundPeerID: boundPeer))
    }

    /// A directed REQUEST_SYNC is for its recipient only. One periodic round
    /// sends a copy to each connected peer, and the copies can share a packet
    /// ID, because the ID has no recipient. A copy for another peer must get
    /// no reply, and it must not make our own copy look like a duplicate.
    @Test
    func requestSyncIsAnsweredOnlyByItsRecipient() async throws {
        let ble = makeService()
        // Our own announce goes into the gossip store, so a request with an
        // empty filter has something to receive.
        ble.setNickname("tester")
        ble._test_fenceEngine()

        let requester = makeNoiseService()
        let requesterID = PeerID(publicKey: requester.getStaticPublicKeyData())
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        func signed(_ type: MessageType, to recipient: PeerID?, payload: Data, ttl: UInt8) throws -> BitchatPacket {
            let unsigned = BitchatPacket(
                type: type.rawValue,
                senderID: Data(hexString: requesterID.id) ?? Data(),
                recipientID: recipient?.routingData,
                timestamp: now,
                payload: payload,
                signature: nil,
                ttl: ttl
            )
            return try #require(requester.signPacket(unsigned), "Failed to sign \(type)")
        }

        // The requester announces on the link first, so its requests verify.
        let link = BLEIngressLinkID.central("central-requester")
        let announcement = AnnouncementPacket(
            nickname: "requester",
            noisePublicKey: requester.getStaticPublicKeyData(),
            signingPublicKey: requester.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let announcePayload = try #require(announcement.encode(), "Failed to encode announcement")
        ble._test_ingestFrame(try signed(.announce, to: nil, payload: announcePayload, ttl: 7), link: link)
        ble._test_fenceEngine()

        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record
        let sentSyncReply: @MainActor () -> Bool = { outbound.snapshot().contains { $0.isRSR } }
        let request = RequestSyncPacket(p: 4, m: 1, data: Data(), types: .publicMessages).encode()

        ble._test_ingestFrame(
            try signed(.requestSync, to: PeerID(str: "8899aabbccddeeff"), payload: request, ttl: 0),
            link: link
        )
        let answeredForAnotherPeer = await TestHelpers.waitUntil(
            sentSyncReply,
            timeout: TestConstants.negativeWaitWindow
        )
        #expect(!answeredForAnotherPeer)

        // The same packet ID, addressed to us.
        ble._test_ingestFrame(try signed(.requestSync, to: ble.myPeerID, payload: request, ttl: 0), link: link)
        let answeredForUs = await TestHelpers.waitUntil(sentSyncReply, timeout: TestConstants.settleTimeout)
        #expect(answeredForUs)
    }

    @Test
    func verifiedDirectAnnounceRebindsRotatedLinkAndRetiresOldPeer() async throws {
        let ble = makeService()
        let oldPeerID = PeerID(str: "1122334455667788")
        let centralUUID = "central-rotation"

        // A connected peer whose link binding predates its relaunch.
        ble._test_seedConnectedPeer(oldPeerID, nickname: "alice")
        ble._test_bindCentral(centralUUID, to: oldPeerID)

        // The relaunched device re-announces its rotated identity over the
        // still-open link.
        let signer = makeNoiseService()
        let announcement = AnnouncementPacket(
            nickname: "alice",
            noisePublicKey: signer.getStaticPublicKeyData(),
            signingPublicKey: signer.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let payload = try #require(announcement.encode(), "Failed to encode announcement")
        let newPeerID = PeerID(publicKey: announcement.noisePublicKey)
        let unsigned = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(hexString: newPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 7
        )
        let packet = try #require(signer.signPacket(unsigned), "Failed to sign announce packet")

        #expect(ble._test_recordIngressIfNew(packet: packet, linkID: centralUUID))
        ble._test_handlePacket(packet, fromPeerID: newPeerID, preseedPeer: false)

        let rebound = await TestHelpers.waitUntil(
            { ble._test_centralBinding(centralUUID) == newPeerID },
            timeout: TestConstants.settleTimeout
        )
        #expect(rebound)

        let retired = await TestHelpers.waitUntil(
            {
                let peerIDs = ble.currentPeerSnapshots().map(\.peerID)
                return peerIDs.contains(newPeerID) && !peerIDs.contains(oldPeerID)
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(retired)
    }

    @Test
    func replayedDirectAnnounceCannotStealBoundIdentity() async throws {
        let ble = makeService()
        let attackerPeerID = PeerID(str: "1122334455667788")
        let victimLink = "central-victim"
        let attackerLink = "central-attacker"

        // The victim's identity, genuinely bound on its own link.
        let victimSigner = makeNoiseService()
        let announcement = AnnouncementPacket(
            nickname: "victim",
            noisePublicKey: victimSigner.getStaticPublicKeyData(),
            signingPublicKey: victimSigner.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let payload = try #require(announcement.encode(), "Failed to encode announcement")
        let victimPeerID = PeerID(publicKey: announcement.noisePublicKey)
        let courierStore = CourierStore(persistsToDisk: false)
        ble.courierStore = courierStore
        let carriedEnvelope = CourierEnvelope(
            recipientTag: CourierEnvelope.recipientTag(
                noiseStaticKey: announcement.noisePublicKey,
                epochDay: CourierEnvelope.epochDay(for: Date())
            ),
            expiry: UInt64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000),
            ciphertext: Data(repeating: 0xA5, count: 128)
        )
        #expect(courierStore.deposit(
            carriedEnvelope,
            from: Data(repeating: 0xC0, count: 32),
            tier: .favorite
        ))
        let sprayRecipientKey = Data(repeating: 0xB4, count: 32)
        let sprayEnvelope = CourierEnvelope(
            recipientTag: CourierEnvelope.recipientTag(
                noiseStaticKey: sprayRecipientKey,
                epochDay: CourierEnvelope.epochDay(for: Date())
            ),
            expiry: UInt64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000),
            ciphertext: Data(repeating: 0xB5, count: 128),
            copies: 4
        )
        #expect(courierStore.deposit(
            sprayEnvelope,
            from: Data(repeating: 0xC0, count: 32),
            tier: .favorite
        ))
        ble._test_seedConnectedPeer(victimPeerID, nickname: "victim")
        ble._test_bindCentral(victimLink, to: victimPeerID)
        ble._test_seedConnectedPeer(attackerPeerID, nickname: "attacker")
        ble._test_bindCentral(attackerLink, to: attackerPeerID)

        // Preserve the hard case: a valid victim session still exists on the
        // victim's own physical link when the announce is replayed elsewhere.
        let message1 = try ble._test_noiseInitiateHandshake(with: victimPeerID)
        let message2 = try #require(
            try victimSigner.processHandshakeMessage(from: ble.myPeerID, message: message1)
        )
        let message3 = try #require(
            try ble._test_noiseProcessHandshakeMessage(from: victimPeerID, message: message2)
        )
        _ = try victimSigner.processHandshakeMessage(from: ble.myPeerID, message: message3)
        #expect(ble.canDeliverSecurely(to: victimPeerID))
        ble._test_markNoiseAuthenticatedCentral(victimLink, to: victimPeerID)

        // The victim's fresh signed announce replayed on the attacker's bound
        // link with its direct TTL restored (TTL is excluded from signing, so
        // the signature still verifies).
        let unsigned = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(hexString: victimPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 7
        )
        let packet = try #require(victimSigner.signPacket(unsigned), "Failed to sign announce packet")

        #expect(ble._test_recordIngressIfNew(packet: packet, linkID: attackerLink))
        ble._test_handlePacket(packet, fromPeerID: victimPeerID, preseedPeer: false)

        // The rebind must be refused: the identity already owns a live link.
        let stolen = await TestHelpers.waitUntil(
            { ble._test_centralBinding(attackerLink) == victimPeerID },
            timeout: TestConstants.negativeWaitWindow
        )
        #expect(!stolen)
        #expect(ble._test_centralBinding(attackerLink) == attackerPeerID)
        #expect(ble._test_centralBinding(victimLink) == victimPeerID)
        // A valid signature authenticates the announce contents, not the
        // unsigned direct TTL. Without a Noise-authenticated session on the
        // ingress link, the replay must not retire mail or consume spray state.
        #expect(!courierStore.isEmpty)
        await Task.yield()
        await Task.yield()
        let stillEligibleForSpray = courierStore.takeSprayCopies(for: announcement.noisePublicKey)
        #expect(stillEligibleForSpray.map(\.copies) == [2])
        #expect(courierStore.takeEnvelopes(for: announcement.noisePublicKey) == [carriedEnvelope])
        #expect(ble.canDeliverSecurely(to: victimPeerID))
        // And the replay must not retire the link's real bound peer.
        #expect(ble.currentPeerSnapshots().map(\.peerID).contains(attackerPeerID))
    }

    @Test
    func replayedDirectAnnounceForAbsentPeerNeverYieldsSecureDelivery() async throws {
        // Residual heal-path gap: the victim has NO live link, so the
        // identity-owns-a-link containment cannot refuse the rebind. The
        // replay steals the link binding, and because a successful rebind
        // promotes its new owner to connected (a legitimate rotation heal
        // requires that), the absent victim may read as connected. That
        // forged presence is display-only and accepted — the invariant that
        // holds is that the stolen link can never produce an established
        // Noise session, so MessageRouter's canDeliverSecurely gate routes
        // DMs through retain + courier instead of trusting it outright.
        let ble = makeService()
        let attackerPeerID = PeerID(str: "1122334455667788")
        let attackerLink = "central-attacker-absent-victim"
        ble._test_seedConnectedPeer(attackerPeerID, nickname: "attacker")
        ble._test_bindCentral(attackerLink, to: attackerPeerID)

        // The absent victim's fresh signed announce, replayed on the
        // attacker's bound link with its direct TTL restored.
        let victimSigner = makeNoiseService()
        let announcement = AnnouncementPacket(
            nickname: "victim",
            noisePublicKey: victimSigner.getStaticPublicKeyData(),
            signingPublicKey: victimSigner.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let payload = try #require(announcement.encode(), "Failed to encode announcement")
        let victimPeerID = PeerID(publicKey: announcement.noisePublicKey)
        let unsigned = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(hexString: victimPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 7
        )
        let packet = try #require(victimSigner.signPacket(unsigned), "Failed to sign announce packet")

        #expect(ble._test_recordIngressIfNew(packet: packet, linkID: attackerLink))
        ble._test_handlePacket(packet, fromPeerID: victimPeerID, preseedPeer: false)

        // The rebind steals the link (no live link owns the victim's
        // identity, so containment cannot refuse) …
        let rebound = await TestHelpers.waitUntil(
            { ble._test_centralBinding(attackerLink) == victimPeerID },
            timeout: TestConstants.settleTimeout
        )
        #expect(rebound)
        // … and the promote marks the absent victim connected: the accepted,
        // display-only forged-presence residue (documented at
        // BLEAnnounceHandler's linkBoundToOtherPeer check) …
        let forgedPresence = await TestHelpers.waitUntil(
            { ble.isPeerConnected(victimPeerID) },
            timeout: TestConstants.settleTimeout
        )
        #expect(forgedPresence)
        // … but secure delivery stays impossible — the DM gate holds, and
        // MessageRouter retains + couriers instead of trusting the link.
        #expect(!ble.canDeliverSecurely(to: victimPeerID))
    }

    @Test
    func replayedDirectAnnounceWithStaleVictimSessionCannotBridgeThroughForeignLink() async throws {
        let ble = makeService()
        // Keep announce handling out of the carried-mail path: the regression
        // is specifically BridgeCourierService's direct delivery preflight.
        ble.courierStore = CourierStore(persistsToDisk: false)
        let attackerPeerID = PeerID(str: "1122334455667788")
        let attackerLink = "central-attacker-stale-victim-session"
        ble._test_seedConnectedPeer(attackerPeerID, nickname: "attacker")
        ble._test_bindCentral(attackerLink, to: attackerPeerID)

        let victim = makeNoiseService()
        let announcement = AnnouncementPacket(
            nickname: "victim",
            noisePublicKey: victim.getStaticPublicKeyData(),
            signingPublicKey: victim.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let victimPeerID = PeerID(publicKey: announcement.noisePublicKey)

        // Establish a real peer-level victim session without associating it
        // with the attacker's physical link. This is the stale-session case
        // that a plain `canDeliverSecurely` check cannot distinguish.
        let message1 = try ble._test_noiseInitiateHandshake(with: victimPeerID)
        let message2 = try #require(
            try victim.processHandshakeMessage(from: ble.myPeerID, message: message1)
        )
        let message3 = try #require(
            try ble._test_noiseProcessHandshakeMessage(from: victimPeerID, message: message2)
        )
        _ = try victim.processHandshakeMessage(from: ble.myPeerID, message: message3)
        #expect(ble.canDeliverSecurely(to: victimPeerID))

        let payload = try #require(announcement.encode(), "Failed to encode announcement")
        let unsigned = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(hexString: victimPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 7
        )
        let replay = try #require(victim.signPacket(unsigned), "Failed to sign replayed announce")
        #expect(ble._test_recordIngressIfNew(packet: replay, linkID: attackerLink))
        ble._test_handlePacket(replay, fromPeerID: victimPeerID, preseedPeer: false)

        // The rebind, its Noise-proof retirement, and the ordinary
        // reconnect preparation are one engine slot: no observer can see
        // the new binding while the victim's stale sending keys are still
        // available. Once the binding is visible, the keys must already be
        // gone.
        let rebound = await TestHelpers.waitUntil(
            { ble._test_centralBinding(attackerLink) == victimPeerID },
            timeout: TestConstants.settleTimeout
        )
        try #require(rebound)
        #expect(!ble.canDeliverSecurely(to: victimPeerID))

        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = { outbound.record($0) }
        let envelope = CourierEnvelope(
            recipientTag: CourierEnvelope.recipientTag(
                noiseStaticKey: announcement.noisePublicKey,
                epochDay: CourierEnvelope.epochDay(for: Date())
            ),
            expiry: UInt64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000),
            ciphertext: Data(repeating: 0xA5, count: 128)
        )

        #expect(!ble.deliverBridgedEnvelope(envelope, to: victimPeerID))
        // Reject before even entering the outbound pipeline: otherwise a
        // real attacker CBCentral could accept the opaque courier packet and
        // cause the relay drop's persisted seen ID to be consumed forever.
        #expect(outbound.count(ofType: .courierEnvelope) == 0)
    }

    @Test
    func replacementXXMessageOneWithPayloadCannotAuthenticateIngressLink() async throws {
        let ble = makeService()
        let victim = makeNoiseService()
        let victimPeerID = PeerID(publicKey: victim.getStaticPublicKeyData())

        // Preserve a working victim session while an unauthenticated
        // replacement candidate arrives on a newly bound physical link.
        // Establish BLE as responder so the replacement candidate below is
        // not coalesced by the initiator-completion grace path.
        let message1 = try victim.initiateHandshake(with: ble.myPeerID)
        let message2 = try #require(
            try ble._test_noiseProcessHandshakeMessage(
                from: victimPeerID,
                message: message1
            )
        )
        let message3 = try #require(
            try victim.processHandshakeMessage(
                from: ble.myPeerID,
                message: message2
            )
        )
        _ = try ble._test_noiseProcessHandshakeMessage(
            from: victimPeerID,
            message: message3
        )
        await ble._test_drainNoiseMessagePipeline()
        #expect(ble.canDeliverSecurely(to: victimPeerID))

        let centralUUID = "central-replacement-xx-message-one"
        ble._test_bindCentral(centralUUID, to: victimPeerID)
        #expect(
            !ble._test_isNoiseAuthenticatedCentral(
                centralUUID,
                for: victimPeerID
            )
        )

        // XX message one may legally carry a payload, so its length is not a
        // reliable signal that the replacement handshake completed.
        let unauthenticatedInitiator = NoiseHandshakeState(
            role: .initiator,
            pattern: .XX,
            keychain: MockKeychain()
        )
        let replacementMessage1 = try unauthenticatedInitiator.writeMessage(
            payload: Data([0xA5])
        )
        #expect(
            replacementMessage1.count
                > NoiseSecurityConstants.xxInitialMessageSize
        )

        let packet = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: Data(hexString: victimPeerID.id) ?? Data(),
            recipientID: Data(hexString: ble.myPeerID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: replacementMessage1,
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )
        #expect(
            ble._test_recordIngressIfNew(
                packet: packet,
                linkID: centralUUID
            )
        )

        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record
        ble._test_handlePacket(
            packet,
            fromPeerID: victimPeerID,
            preseedPeer: false
        )

        // Non-initial (> 32-byte) handshake frames arriving for an already-established
        // session must hit the ingress drop guard without emitting a handshake response,
        // authenticating the link, or quarantining/freezing outbound encryption.
        await ble._test_drainNoiseMessagePipeline()
        #expect(outbound.count(ofType: .noiseHandshake) == 0)
        #expect(
            !ble._test_isNoiseAuthenticatedCentral(
                centralUUID,
                for: victimPeerID
            )
        )
        #expect(ble.canDeliverSecurely(to: victimPeerID))
    }

    @Test
    func failedInboundReconnectRestoresAndDrainsWaitingWorkOnce() async throws {
        // Manual engine clock prevents the real 5s capability-proof watchdog
        // armed at setup authentication from firing mid-quarantine on a slow
        // runner and dropping queued payloads.
        let ble = makeService(engineScheduler: BLEEngineManualScheduler())
        let alice = makeNoiseService()
        let mallory = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())

        // Establish BLE as responder so the following inbound reconnect is
        // not intentionally coalesced by the initiator-completion grace path.
        let message1 = try alice.initiateHandshake(with: ble.myPeerID)
        let message2 = try #require(
            try ble._test_noiseProcessHandshakeMessage(
                from: alicePeerID,
                message: message1
            )
        )
        let message3 = try #require(
            try alice.processHandshakeMessage(
                from: ble.myPeerID,
                message: message2
            )
        )
        _ = try ble._test_noiseProcessHandshakeMessage(
            from: alicePeerID,
            message: message3
        )
        await ble._test_drainNoiseMessagePipeline()
        #expect(ble.canDeliverSecurely(to: alicePeerID))
        // The establishment transition enqueues its forced announce as a
        // separate serialized phase; drain again so it lands before the tap
        // and cannot masquerade as restore-driven announce traffic below.
        await ble._test_drainNoiseMessagePipeline()

        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record
        let forgedMessage1 = try mallory.initiateHandshake(with: ble.myPeerID)
        let firstPacket = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: Data(hexString: alicePeerID.id) ?? Data(),
            recipientID: Data(hexString: ble.myPeerID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1_000),
            payload: forgedMessage1,
            signature: nil,
            ttl: 7
        )
        ble._test_handlePacket(firstPacket, fromPeerID: alicePeerID)

        let responseReady = await TestHelpers.waitUntil(
            {
                outbound.snapshot().contains {
                    $0.type == MessageType.noiseHandshake.rawValue
                        && PeerID(hexData: $0.senderID) == ble.myPeerID
                        && $0.payload.count
                            != NoiseSecurityConstants.xxInitialMessageSize
                }
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(responseReady)
        let forgedMessage2 = try #require(
            outbound.snapshot().first {
                $0.type == MessageType.noiseHandshake.rawValue
                    && PeerID(hexData: $0.senderID) == ble.myPeerID
                    && $0.payload.count
                        != NoiseSecurityConstants.xxInitialMessageSize
            }?.payload
        )
        #expect(!ble.canDeliverSecurely(to: alicePeerID))

        // Typed control traffic must queue behind the ordinary responder,
        // rather than attempting encryption and disappearing.
        let privateMessageID = "quarantine-pm-\(UUID().uuidString)"
        ble.sendPrivateMessage(
            "queued private message",
            to: alicePeerID,
            recipientNickname: "Alice",
            messageID: privateMessageID
        )
        ble.sendGroupInvite(Data("queued-during-quarantine".utf8), to: alicePeerID)
        await ble._test_drainNoiseMessagePipeline()
        #expect(outbound.count(ofType: .noiseEncrypted) == 0)

        let forgedMessage3 = try #require(
            try mallory.processHandshakeMessage(
                from: ble.myPeerID,
                message: forgedMessage2
            )
        )
        let forgedEarlyPayload = try #require(
            BLENoisePayloadFactory.privateMessage(
                content: "forged early message",
                messageID: "forged-early"
            )
        )
        try #require(
            mallory.hasEstablishedSession(with: ble.myPeerID),
            "forged initiator did not establish after producing message three"
        )
        let forgedEarlyCiphertext = try mallory.encrypt(
            forgedEarlyPayload,
            for: ble.myPeerID
        )
        let earlyPacket = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(hexString: alicePeerID.id) ?? Data(),
            recipientID: Data(hexString: ble.myPeerID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1_000) + 1,
            payload: forgedEarlyCiphertext,
            signature: nil,
            ttl: 7
        )
        ble._test_handlePacket(earlyPacket, fromPeerID: alicePeerID)
        await ble._test_drainNoiseMessagePipeline()

        let thirdPacket = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: Data(hexString: alicePeerID.id) ?? Data(),
            recipientID: Data(hexString: ble.myPeerID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1_000) + 2,
            payload: forgedMessage3,
            signature: nil,
            ttl: 7
        )
        ble._test_handlePacket(thirdPacket, fromPeerID: alicePeerID)

        // Rollback restores the same generation. It retries the bounded early
        // ciphertext and drains both outbound queues, but must not repeat a
        // new-generation capability proof or forced announce.
        let drained = await TestHelpers.waitUntil(
            { outbound.count(ofType: .noiseEncrypted) >= 2 },
            timeout: TestConstants.settleTimeout
        )
        try #require(drained)
        await ble._test_drainNoiseMessagePipeline()
        let plaintexts = try outbound.snapshot()
            .filter { $0.type == MessageType.noiseEncrypted.rawValue }
            .map { try alice.decrypt($0.payload, from: ble.myPeerID) }
        #expect(plaintexts.count == 2)
        #expect(
            plaintexts.filter {
                $0.first == NoisePayloadType.authenticatedPeerState.rawValue
            }.isEmpty
        )
        #expect(
            plaintexts.filter {
                $0.first == NoisePayloadType.privateMessage.rawValue
            }.count == 1
        )
        #expect(
            plaintexts.filter {
                $0.first == NoisePayloadType.groupInvite.rawValue
            }.count == 1
        )
        #expect(outbound.count(ofType: .announce) == 0)

        // A duplicate ready callback cannot replay either buffer.
        ble._test_reconcileCurrentNoiseSession(for: alicePeerID)
        await ble._test_drainNoiseMessagePipeline()
        #expect(outbound.count(ofType: .noiseEncrypted) == 2)
        #expect(outbound.count(ofType: .announce) == 0)
    }

    /// The message-loss interleaving behind a legitimate peer restart: the
    /// remote completes a replacement handshake (discarding the old keys)
    /// but its completion never arrives, so the local responder timeout
    /// restores the quarantined OLD generation and requests one convergence
    /// retry — both dispatched unordered. When the restore handler wins the
    /// race, it must NOT drain the pending private-message/typed-payload
    /// queues under the restored keys the remote no longer holds; the drain
    /// has to wait for the convergence handshake and use its new session.
    @Test
    func timeoutRestoredSessionDefersQueueDrainUntilConvergence() async throws {
        // The responder deadline also arms during the setup handshake below,
        // where a stalled runner would let a short one tear the half-open
        // responder down. It is unlosable here and fired explicitly.
        //
        // The engine clock is injected for the same reason. With an unlosable
        // deadline the quarantine lasts until this test fires it, and on a
        // slow runner the real 5s capability-proof watchdog armed at the
        // setup authentication can expire inside it. Its drain cannot
        // encrypt under a quarantined session and drops the parked payload,
        // so the final drain comes up one packet short.
        let ble = makeService(
            engineScheduler: BLEEngineManualScheduler()
        )
        let alice = makeNoiseService()
        let mallory = makeNoiseService()
        let alicePeerID = PeerID(publicKey: alice.getStaticPublicKeyData())

        // Establish BLE as responder so the inbound reconnect below is not
        // coalesced by the initiator-completion grace path.
        let message1 = try alice.initiateHandshake(with: ble.myPeerID)
        let message2 = try #require(
            try ble._test_noiseProcessHandshakeMessage(
                from: alicePeerID,
                message: message1
            )
        )
        let message3 = try #require(
            try alice.processHandshakeMessage(
                from: ble.myPeerID,
                message: message2
            )
        )
        _ = try ble._test_noiseProcessHandshakeMessage(
            from: alicePeerID,
            message: message3
        )
        await ble._test_drainNoiseMessagePipeline()
        #expect(ble.canDeliverSecurely(to: alicePeerID))

        // The convergence retry only prepares for reachable peers.
        ble._test_seedConnectedPeer(alicePeerID, nickname: "Alice")

        let reconciled = SessionReconcileCounter()
        ble._test_onPrivateMediaSessionReconciled = reconciled.record
        // Park the convergence-recovery callback on its global-queue thread
        // before it can enqueue onto messageQueue: the restore handler
        // deterministically wins the dispatch race this test exercises.
        let recoveryGate = HandshakeRecoveryEnqueueGate()
        defer { recoveryGate.release() }
        ble._test_beforeHandshakeRecoveryEnqueued = { _ in recoveryGate.pause() }
        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record

        // Park the traffic the race would lose directly in the pending
        // queues — the same place live sends land during quarantine — so no
        // assertion below depends on outrunning the responder deadline under
        // parallel test load. Nothing drains these queues while the current
        // session stays untouched.
        ble._test_enqueuePendingPrivateMessage(
            content: "deferred private message",
            messageID: "deferred-pm-\(UUID().uuidString)",
            for: alicePeerID
        )
        ble._test_enqueuePendingNoisePayload(
            NoisePayload(
                type: .groupInvite,
                data: Data("queued-during-quarantine".utf8)
            ).encode(),
            transferId: "deferred-invite-\(UUID().uuidString)",
            for: alicePeerID
        )

        // An unauthenticated message 1 quarantines the established transport.
        // Its message 3 never arrives, modeling the restarted peer whose
        // completion was lost after it already discarded the old keys.
        let reconnectMessage1 = try mallory.initiateHandshake(with: ble.myPeerID)
        let reconnectPacket = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: Data(hexString: alicePeerID.id) ?? Data(),
            recipientID: Data(hexString: ble.myPeerID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1_000),
            payload: reconnectMessage1,
            signature: nil,
            ttl: 7
        )
        ble._test_handlePacket(reconnectPacket, fromPeerID: alicePeerID)
        // The responder's message 2 signals that the quarantine is in place
        // and its deadline armed. (The recovery gate keeps the convergence
        // retry's message 1 out of the tap until released.)
        let responderReady = await TestHelpers.waitUntil(
            { outbound.count(ofType: .noiseHandshake) >= 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(responderReady)
        #expect(outbound.count(ofType: .noiseEncrypted) == 0)

        // The responder timeout restores the quarantined generation; the
        // gate guarantees its handler runs before the convergence retry.
        #expect(ble._test_fireNoiseResponderTimeout(for: alicePeerID))
        let restoreRan = await TestHelpers.waitUntil(
            { reconciled.count(for: alicePeerID) == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(restoreRan)
        #expect(ble.canDeliverSecurely(to: alicePeerID))
        await ble._test_drainNoiseMessagePipeline()
        // The parked queues must not have been encrypted under the restored
        // old generation the remote may no longer be able to read.
        #expect(outbound.count(ofType: .noiseEncrypted) == 0)

        // The capability-proof watchdog armed at the original authentication
        // is still live, and on the injected clock it expires only when
        // fired. Fire it here, while the restore is current: its drain must
        // respect the deferred-until-convergence state instead of encrypting
        // the parked queues under the restored keys (the exact silent loss
        // the defer path exists to prevent). The retry below then still
        // finds the queues parked.
        ble._test_forcePrivateMediaProofTimeout(for: alicePeerID)
        await ble._test_drainNoiseMessagePipeline()
        #expect(outbound.count(ofType: .noiseEncrypted) == 0)

        // Release the mandatory convergence retry: it retires the restored
        // session and starts a fresh XX exchange with the live peer.
        recoveryGate.release()
        let retryStarted = await TestHelpers.waitUntil(
            {
                outbound.snapshot().contains {
                    $0.type == MessageType.noiseHandshake.rawValue
                        && PeerID(hexData: $0.senderID) == ble.myPeerID
                        && $0.payload.count
                            == NoiseSecurityConstants.xxInitialMessageSize
                }
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(retryStarted)
        #expect(outbound.count(ofType: .noiseEncrypted) == 0)
        let retryMessage1 = try #require(
            outbound.snapshot().last {
                $0.type == MessageType.noiseHandshake.rawValue
                    && PeerID(hexData: $0.senderID) == ble.myPeerID
                    && $0.payload.count
                        == NoiseSecurityConstants.xxInitialMessageSize
            }?.payload
        )

        // Alice answers the retry as the restarted peer she models: her old
        // session is gone, so the retry is a fresh responder exchange (and
        // never the initiator-completion grace deferral, whose lower-peerID
        // arm would otherwise coalesce the retry for random key orderings).
        alice.clearSession(for: ble.myPeerID)
        let retryMessage2 = try #require(
            try alice.processHandshakeMessage(
                from: ble.myPeerID,
                message: retryMessage1
            )
        )
        let retryPacket = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: Data(hexString: alicePeerID.id) ?? Data(),
            recipientID: Data(hexString: ble.myPeerID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1_000) + 1,
            payload: retryMessage2,
            signature: nil,
            ttl: 7
        )
        ble._test_handlePacket(retryPacket, fromPeerID: alicePeerID)
        let drained = await TestHelpers.waitUntil(
            { outbound.count(ofType: .noiseEncrypted) >= 3 },
            timeout: TestConstants.settleTimeout
        )
        try #require(drained)
        await ble._test_drainNoiseMessagePipeline()

        // Alice completes with message 3, then must be able to decrypt every
        // drained payload — proving nothing left under the old generation.
        let retryMessage3 = try #require(
            outbound.snapshot().last {
                $0.type == MessageType.noiseHandshake.rawValue
                    && PeerID(hexData: $0.senderID) == ble.myPeerID
                    && $0.payload.count
                        != NoiseSecurityConstants.xxInitialMessageSize
            }?.payload
        )
        _ = try alice.processHandshakeMessage(
            from: ble.myPeerID,
            message: retryMessage3
        )
        let plaintexts = try outbound.snapshot()
            .filter { $0.type == MessageType.noiseEncrypted.rawValue }
            .map { try alice.decrypt($0.payload, from: ble.myPeerID) }
        #expect(plaintexts.count == 3)
        #expect(
            plaintexts.filter {
                $0.first == NoisePayloadType.authenticatedPeerState.rawValue
            }.count == 1
        )
        #expect(
            plaintexts.filter {
                $0.first == NoisePayloadType.privateMessage.rawValue
            }.count == 1
        )
        #expect(
            plaintexts.filter {
                $0.first == NoisePayloadType.groupInvite.rawValue
            }.count == 1
        )
    }

    /// A legitimate rotation announce necessarily arrives on a link still
    /// bound to the OLD ID, so its registry upsert stores the new peer
    /// disconnected. The successful rebind must promote it: a healed
    /// rotation with a live link has to read as connected again for routing
    /// and outbox flushes.
    @Test
    func rotationHealPromotesRotatedPeerToConnected() async throws {
        let ble = makeService()
        let oldPeerID = PeerID(str: "1122334455667788")
        let centralUUID = "central-rotation-promote"

        ble._test_seedConnectedPeer(oldPeerID, nickname: "alice")
        ble._test_bindCentral(centralUUID, to: oldPeerID)

        let signer = makeNoiseService()
        let announcement = AnnouncementPacket(
            nickname: "alice",
            noisePublicKey: signer.getStaticPublicKeyData(),
            signingPublicKey: signer.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let payload = try #require(announcement.encode(), "Failed to encode announcement")
        let newPeerID = PeerID(publicKey: announcement.noisePublicKey)
        let unsigned = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(hexString: newPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 7
        )
        let packet = try #require(signer.signPacket(unsigned), "Failed to sign announce packet")

        #expect(ble._test_recordIngressIfNew(packet: packet, linkID: centralUUID))
        ble._test_handlePacket(packet, fromPeerID: newPeerID, preseedPeer: false)

        let rebound = await TestHelpers.waitUntil(
            { ble._test_centralBinding(centralUUID) == newPeerID },
            timeout: TestConstants.settleTimeout
        )
        #expect(rebound)

        let connected = await TestHelpers.waitUntil(
            { ble.isPeerConnected(newPeerID) },
            timeout: TestConstants.settleTimeout
        )
        #expect(connected)
    }

    /// Noise sessions are keyed by the short wire ID, but routers may key
    /// sends by the full 64-hex Noise key (favorites resolution does). The
    /// secure-delivery gate must normalize like isPeerConnected, or an
    /// established session is misread as insecure and every DM needlessly
    /// retains + couriers until an ack.
    @Test
    func canDeliverSecurelyNormalizesFullNoiseKeyPeerIDs() async throws {
        let ble = makeService()
        let remote = makeNoiseService()
        let remoteKey = remote.getStaticPublicKeyData()
        let shortID = PeerID(publicKey: remoteKey)
        let fullKeyID = PeerID(hexData: remoteKey)
        #expect(fullKeyID.toShort() == shortID)
        #expect(!ble.canDeliverSecurely(to: shortID))

        // Full XX handshake; the local side keys the session by the short
        // wire ID, exactly as packets present it in production.
        let m1 = try ble._test_noiseInitiateHandshake(with: shortID)
        let m2 = try #require(try remote.processHandshakeMessage(from: ble.myPeerID, message: m1))
        let m3 = try #require(try ble._test_noiseProcessHandshakeMessage(from: shortID, message: m2))
        _ = try remote.processHandshakeMessage(from: ble.myPeerID, message: m3)

        #expect(ble.canDeliverSecurely(to: shortID))
        #expect(ble.canDeliverSecurely(to: fullKeyID))
    }

    @Test
    func ingressRejectsSelfLoopbackBeforeSpoofChecks() async throws {
        let ble = makeService()
        let packet = makePublicPacket(
            content: "Loopback",
            sender: ble.myPeerID,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000)
        )

        #expect(!ble._test_acceptsIngress(packet: packet, boundPeerID: PeerID(str: "1122334455667788")))
    }

    @Test
    func ingressAllowsSelfAuthoredRSRWithTTLZeroFromBoundPeer() async throws {
        let ble = makeService()
        var packet = makePublicPacket(
            content: "Recovered by sync",
            sender: ble.myPeerID,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000)
        )
        packet.isRSR = true
        packet.ttl = 0

        #expect(ble._test_acceptsIngress(packet: packet, boundPeerID: PeerID(str: "1122334455667788")))
    }

    @Test
    func ingressRecordSuppressesSecondLinkDuplicate() async throws {
        let ble = makeService()
        let packet = makePublicPacket(
            content: "Duplicate link copy",
            sender: PeerID(str: "1122334455667788"),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000)
        )

        #expect(ble._test_recordIngressIfNew(packet: packet, linkID: "central-a"))
        #expect(!ble._test_recordIngressIfNew(packet: packet, linkID: "central-b"))
    }

    @Test
    func panicReset_rotatesPeerIDDerivedFromNewNoiseFingerprint() async throws {
        let ble = makeService()
        let originalPeerID = ble.myPeerID
        let originalFingerprint = ble.noiseIdentityFingerprint()
        #expect(originalPeerID == PeerID(str: originalFingerprint.prefix(16)))

        ble.resetIdentityForPanic(currentNickname: "anon")

        // The Noise identity is regenerated and the peer ID swaps with it
        // (atomically, behind a messageQueue barrier).
        let newFingerprint = ble.noiseIdentityFingerprint()
        #expect(newFingerprint != originalFingerprint)
        #expect(ble.myPeerID != originalPeerID)
        #expect(ble.myPeerID == PeerID(str: newFingerprint.prefix(16)))
    }

    @Test
    func panicSuspension_dropsLateOutboundWorkUntilCommit() async {
        let ble = makeService()
        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record
        let packet = makePublicPacket(
            content: "late callback",
            sender: ble.myPeerID,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000)
        )

        ble.suspendForPanicReset()
        ble.sendPacket(packet)
        #expect(outbound.count(ofType: .message) == 0)

        ble.completePanicReset(restartServices: false)
        ble.sendPacket(packet)
        #expect(outbound.count(ofType: .message) == 1)
    }

    @Test @MainActor
    func panicSuspension_invalidatesQueuedMainActorIngress() async {
        let ble = makeService()
        let delegate = TransportEventCaptureDelegate()
        ble.eventDelegate = delegate
        let message = BitchatMessage(
            id: "pre-panic-ingress",
            sender: "Peer",
            content: "must not survive panic",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Me",
            senderPeerID: PeerID(str: "1122334455667788")
        )

        // The test already owns MainActor, so this task cannot run until the
        // synchronous panic boundary below has invalidated its generation.
        ble._test_emitTransportEvent(.messageReceived(message))
        ble.suspendForPanicReset()
        await Task.yield()
        #expect(delegate.messageIDs.isEmpty)

        ble.completePanicReset(restartServices: false)
        ble._test_emitTransportEvent(.messageReceived(message))
        await Task.yield()
        #expect(delegate.messageIDs == [message.id])
    }

    @Test @MainActor
    func panicSuspension_rejectsPausedBLEReceiveBeforeMessageQueueHandoff() async {
        let ble = makeService()
        let gate = ReceivePacketHandoffGate()
        ble._test_beforeReceivePacketHandoff = gate.pause
        ble._test_onReceivePacketHandoff = gate.recordHandoff
        defer {
            gate.release()
            ble._test_beforeReceivePacketHandoff = nil
            ble._test_onReceivePacketHandoff = nil
        }

        let sender = PeerID(str: "1122334455667788")
        let packet = makePublicPacket(
            content: "must not cross panic",
            sender: sender,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000)
        )
        ble._test_handlePacketFromBLEQueue(packet, fromPeerID: sender)
        #expect(await TestHelpers.waitUntil(
            { gate.hasPaused },
            timeout: TestConstants.settleTimeout
        ))

        // Panic closes the lifecycle before waiting for the paused bleQueue
        // callback. Releasing it afterward lets the callback enqueue its
        // messageQueue handoff, where the captured generation must be rejected
        // before packet processing starts.
        let panicIngressObserver = PanicIngressObserver(service: ble)
        let didObservePanicClosure = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let didObserveClosure = panicIngressObserver.waitUntilClosed(
                    timeout: TestConstants.settleTimeout
                )
                gate.release()
                continuation.resume(returning: didObserveClosure)
            }
            ble.suspendForPanicReset()
        }

        #expect(didObservePanicClosure)
        #expect(gate.handoffCount == 0)

        // A packet captured under the reopened lifecycle still crosses the
        // same handoff, proving the test did not merely disable the hook.
        ble.completePanicReset(restartServices: false)
        ble._test_handlePacketFromBLEQueue(packet, fromPeerID: sender)
        #expect(await TestHelpers.waitUntil(
            { gate.handoffCount == 1 },
            timeout: TestConstants.settleTimeout
        ))
    }

    @Test @MainActor
    func panicSuspension_finalizesStaleTransportEventsAsRejected() async {
        let ble = makeService()
        let delegate = TransportEventCaptureDelegate()
        ble.eventDelegate = delegate
        let message = BitchatMessage(
            id: "pre-panic-finalization",
            sender: "Peer",
            content: "must be rejected",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Me",
            senderPeerID: PeerID(str: "1122334455667788")
        )
        let state = OSAllocatedUnfairLock(initialState: (completions: 0, outcomes: [TransportEventDeliveryOutcome]()))

        ble._test_emitTransportEvent(
            .messageReceived(message),
            completion: { state.withLock { $0.completions += 1 } },
            finalization: { outcome in state.withLock { $0.outcomes.append(outcome) } }
        )
        ble.suspendForPanicReset()
        ble._test_emitTransportEvent(
            .messageReceived(message),
            completion: { state.withLock { $0.completions += 1 } },
            finalization: { outcome in state.withLock { $0.outcomes.append(outcome) } }
        )
        for _ in 0..<4 {
            await Task.yield()
        }

        let (completions, outcomes) = state.withLock { $0 }
        #expect(delegate.messageIDs.isEmpty)
        #expect(completions == 0)
        #expect(outcomes == [.rejected, .rejected])
    }

    /// The pre-handshake queue keeps at most `maxTypedPayloadsPerPeer`
    /// entries. When it drops a READ, the view model must hear about it so it
    /// can unmark and retry that receipt. Other dropped payloads stay silent.
    @Test
    func pendingQueueEviction_reportsOnlyTheEvictedReadReceipt() async {
        let ble = makeService()
        let delegate = ReadReceiptEvictionCaptureDelegate()
        ble.eventDelegate = delegate
        // No Noise session and not reachable: every send waits in the
        // pending queue, and no handshake starts.
        let peerID = PeerID(str: "aabbccdd00112233")

        // The oldest entry is a DELIVERED ack. The last READ below fills the
        // queue past the cap, so the ack is evicted first.
        ble.sendDeliveryAck(for: "delivered-0", to: peerID)
        for index in 0..<BLENoiseSessionQueues.maxTypedPayloadsPerPeer {
            ble.sendReadReceipt(
                ReadReceipt(originalMessageID: "read-\(index)", readerID: ble.myPeerID, readerNickname: "Me"),
                to: peerID
            )
        }
        // One more READ evicts the oldest READ.
        ble.sendReadReceipt(
            ReadReceipt(originalMessageID: "read-overflow", readerID: ble.myPeerID, readerNickname: "Me"),
            to: peerID
        )
        // Reading the count waits for every send above on the engine queue.
        #expect(ble._test_pendingTypedPayloadCount(for: peerID) == BLENoiseSessionQueues.maxTypedPayloadsPerPeer)

        let reported = await TestHelpers.waitUntil(
            { !delegate.evictedMessageIDsSnapshot().isEmpty },
            timeout: TestConstants.longTimeout
        )
        #expect(reported)
        #expect(delegate.evictedMessageIDsSnapshot() == ["read-0"])
    }

    @Test
    func modifiedServices_rediscoverWhenBitChatServiceIsInvalidated() async throws {
        let otherService = CBUUID(string: "0000180F-0000-1000-8000-00805F9B34FB")

        #expect(BLEService._test_shouldRediscoverBitChatService(
            invalidatedServiceUUIDs: [BLEService.serviceUUID],
            cachedServiceUUIDs: [otherService]
        ))
    }

    @Test
    func modifiedServices_rediscoverWhenCachedServicesNoLongerIncludeBitChat() async throws {
        let otherService = CBUUID(string: "0000180F-0000-1000-8000-00805F9B34FB")

        #expect(BLEService._test_shouldRediscoverBitChatService(
            invalidatedServiceUUIDs: [otherService],
            cachedServiceUUIDs: [otherService]
        ))
    }

    @Test
    func modifiedServices_ignoreUnrelatedInvalidationWhenBitChatIsStillCached() async throws {
        let otherService = CBUUID(string: "0000180F-0000-1000-8000-00805F9B34FB")

        #expect(!BLEService._test_shouldRediscoverBitChatService(
            invalidatedServiceUUIDs: [otherService],
            cachedServiceUUIDs: [BLEService.serviceUUID, otherService]
        ))
    }

    @Test
    func restoredPeripheralService_reusesExactBitChatServiceAndCharacteristic() {
        let characteristic = CBMutableCharacteristic(
            type: BLEService.characteristicUUID,
            properties: BLEService.peripheralCharacteristicProperties,
            value: nil,
            permissions: BLEService.peripheralCharacteristicPermissions
        )
        let service = CBMutableService(type: BLEService.serviceUUID, primary: true)
        service.characteristics = [characteristic]

        let restored = BLEService.restoredBitChatCharacteristic(from: [service])
        #expect(restored === characteristic)
    }

    @Test
    func restoredPeripheralService_rejectsMismatchedSecondaryOrExtraServices() {
        let validCharacteristic = CBMutableCharacteristic(
            type: BLEService.characteristicUUID,
            properties: BLEService.peripheralCharacteristicProperties,
            value: nil,
            permissions: BLEService.peripheralCharacteristicPermissions
        )

        // Secondary service instead of primary
        let secondaryService = CBMutableService(type: BLEService.serviceUUID, primary: false)
        secondaryService.characteristics = [validCharacteristic]
        #expect(BLEService.restoredBitChatCharacteristic(from: [secondaryService]) == nil)

        // Missing required characteristic properties
        let notifyOnly = CBMutableCharacteristic(
            type: BLEService.characteristicUUID,
            properties: [.notify],
            value: nil,
            permissions: BLEService.peripheralCharacteristicPermissions
        )
        let partialPropsService = CBMutableService(type: BLEService.serviceUUID, primary: true)
        partialPropsService.characteristics = [notifyOnly]
        #expect(BLEService.restoredBitChatCharacteristic(from: [partialPropsService]) == nil)

        // Missing writeable permission
        let readOnly = CBMutableCharacteristic(
            type: BLEService.characteristicUUID,
            properties: BLEService.peripheralCharacteristicProperties,
            value: nil,
            permissions: [.readable]
        )
        let readOnlyService = CBMutableService(type: BLEService.serviceUUID, primary: true)
        readOnlyService.characteristics = [readOnly]
        #expect(BLEService.restoredBitChatCharacteristic(from: [readOnlyService]) == nil)

        // Extra stale service alongside the BitChat service
        let validService = CBMutableService(type: BLEService.serviceUUID, primary: true)
        validService.characteristics = [validCharacteristic]
        let extraService = CBMutableService(
            type: CBUUID(string: "0000180F-0000-1000-8000-00805F9B34FB"),
            primary: true
        )
        #expect(BLEService.restoredBitChatCharacteristic(from: [validService, extraService]) == nil)
    }

    @Test
    func peripheralPoweredOnAction_reusesRestoredServiceOrRebuildsWhenMissing() {
        #expect(BLEService.peripheralPoweredOnAction(
            hasPublishedCharacteristic: false,
            isAdvertising: false,
            subscribedCentralCount: 0
        ) == .rebuildAndAddService)

        #expect(BLEService.peripheralPoweredOnAction(
            hasPublishedCharacteristic: true,
            isAdvertising: true,
            subscribedCentralCount: 0
        ) == .reusePublishedService(
            shouldStartAdvertising: false,
            shouldAnnounceToSubscribedCentrals: false
        ))

        #expect(BLEService.peripheralPoweredOnAction(
            hasPublishedCharacteristic: true,
            isAdvertising: false,
            subscribedCentralCount: 2
        ) == .reusePublishedService(
            shouldStartAdvertising: true,
            shouldAnnounceToSubscribedCentrals: true
        ))
    }

    /// Pings are unsigned, so their claimed sender is attacker-controlled.
    /// Even on an unbound BLE link (where no verified announce has bound a
    /// `PeerID` yet), rotating forged outer/inner sender IDs across single-frame
    /// and 1-chunk fragmented pings must share one physical `BLEIngressLinkID`
    /// budget and must never consume an honest bound neighbor's budget.
    @Test
    func meshPingResponseBudget_isPerIngressLinkNotClaimedSender() async throws {
        let ble = makeService()
        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record

        let unboundLink = "central-unbound-attacker"
        let bobLink = "central-bound-bob"
        let bobPeerID = PeerID(str: "1122334455667788")
        let victimTarget = PeerID(str: "99aabbccddeeff00")
        ble._test_bindCentral(bobLink, to: bobPeerID)

        let budget = TransportConfig.meshPingInboundMaxPerLink
        let myRecipientData = try #require(Data(hexString: ble.myPeerID.id))
        let victimData = try #require(Data(hexString: victimTarget.id))
        let bobData = try #require(Data(hexString: bobPeerID.id))
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        func makePing(senderData: Data, nonceByte: UInt8) throws -> BitchatPacket {
            var nonce = Data(repeating: 0, count: MeshPingPayload.nonceLength)
            nonce[0] = nonceByte
            let payload = try #require(MeshPingPayload(nonce: nonce, originTTL: 7))
            return BitchatPacket(
                type: MessageType.ping.rawValue,
                senderID: senderData,
                recipientID: myRecipientData,
                timestamp: nowMs,
                payload: payload.encode(),
                signature: nil,
                ttl: 7
            )
        }

        // 1. Single-frame pings on an unbound link rotating forged senderIDs
        //    (including spoofing Bob's PeerID) and fragmented pings rotating
        //    outer.senderID while focusing inner.senderID on `victimTarget`
        //    must all share `unboundLink`'s single per-link budget.
        for i in 0..<budget {
            let spoofedOuter = i == 0
                ? bobData
                : (try #require(Data(hexString: String(format: "%016x", 0xA0_0000 + i))))
            let directPing = try makePing(senderData: spoofedOuter, nonceByte: UInt8(i))
            ble._test_ingestFrame(directPing, link: .central(unboundLink))

            let innerPing = try makePing(senderData: victimData, nonceByte: UInt8(0x40 + i))
            let innerBytes = try #require(innerPing.toBinaryData(padding: false))
            var fragPayload = Data([0x77, 0, 0, 0, 0, 0, 0, UInt8(i)])
            fragPayload.append(contentsOf: [0, 0, 0, 1, MessageType.ping.rawValue])
            fragPayload.append(innerBytes)
            let outerSender = try #require(Data(hexString: String(format: "%016x", 0xB0_0000 + i)))
            let fragment = BitchatPacket(
                type: MessageType.fragment.rawValue,
                senderID: outerSender,
                recipientID: myRecipientData,
                timestamp: nowMs,
                payload: fragPayload,
                signature: nil,
                ttl: 0
            )
            ble._test_ingestFrame(fragment, link: .central(unboundLink))
        }

        let reachedBudget = await TestHelpers.waitUntil(
            { outbound.count(ofType: .pong) >= budget },
            timeout: TestConstants.settleTimeout
        )
        #expect(reachedBudget)
        await ble._test_drainAllPipelines()
        #expect(outbound.count(ofType: .pong) == budget)

        // 2. Spoofing Bob's PeerID on `unboundLink` must not have consumed Bob's
        //    own physical link budget.
        for i in 0..<budget {
            let bobPing = try makePing(senderData: bobData, nonceByte: UInt8(0x80 + i))
            ble._test_ingestFrame(bobPing, link: .central(bobLink))
        }
        let bobReachedBudget = await TestHelpers.waitUntil(
            { outbound.count(ofType: .pong) >= budget * 2 },
            timeout: TestConstants.settleTimeout
        )
        #expect(bobReachedBudget)
        await ble._test_drainAllPipelines()
        #expect(outbound.count(ofType: .pong) == budget * 2)
    }

    private func makeSignedAnnounce(
        signer: NoiseEncryptionService,
        nickname: String,
        ttl: UInt8 = TransportConfig.messageTTLDefault,
        timestamp: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)
    ) throws -> (peerID: PeerID, packet: BitchatPacket) {
        let announcement = AnnouncementPacket(
            nickname: nickname,
            noisePublicKey: signer.getStaticPublicKeyData(),
            signingPublicKey: signer.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let payload = try #require(announcement.encode(), "Failed to encode announcement")
        let peerID = PeerID(publicKey: announcement.noisePublicKey)
        let unsigned = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(hexString: peerID.id) ?? Data(),
            recipientID: nil,
            timestamp: timestamp,
            payload: payload,
            signature: nil,
            ttl: ttl
        )
        let signed = try #require(signer.signPacket(unsigned), "Failed to sign announce packet")
        return (peerID, signed)
    }

    private func makeEstablishedPeer(
        on ble: BLEService,
        nickname: String,
        authenticatedCentral: String,
        unauthenticatedDuplicateCentral: String? = nil
    ) throws -> (signer: NoiseEncryptionService, peerID: PeerID) {
        let signer = makeNoiseService()
        let peerID = PeerID(publicKey: signer.getStaticPublicKeyData())
        let m1 = try ble._test_noiseInitiateHandshake(with: peerID)
        let m2 = try #require(try signer.processHandshakeMessage(from: ble.myPeerID, message: m1))
        let m3 = try #require(try ble._test_noiseProcessHandshakeMessage(from: peerID, message: m2))
        _ = try signer.processHandshakeMessage(from: ble.myPeerID, message: m3)
        ble._test_seedConnectedPeer(
            peerID,
            nickname: nickname,
            noisePublicKey: signer.getStaticPublicKeyData()
        )
        ble._test_bindCentral(authenticatedCentral, to: peerID)
        ble._test_markNoiseAuthenticatedCentral(authenticatedCentral, to: peerID)
        if let unauthenticatedDuplicateCentral {
            ble._test_bindCentral(unauthenticatedDuplicateCentral, to: peerID)
        }
        return (signer, peerID)
    }

    @Test
    func unauthenticatedDuplicateCentralCannotEvictAuthenticatedPeerOrPoisonDedup() async throws {
        let ble = makeService()
        let authLink = "central-auth-primary"
        let dupLink = "central-dup-unauth"
        let (_, peer1) = try makeEstablishedPeer(
            on: ble,
            nickname: "alice",
            authenticatedCentral: authLink,
            unauthenticatedDuplicateCentral: dupLink
        )
        let rotatedSigner = makeNoiseService()
        let (peer2, rotationAnnounce) = try makeSignedAnnounce(signer: rotatedSigner, nickname: "alice-rotated")
        let messageID = BLEIngressLinkRegistry.messageID(for: rotationAnnounce)

        // Arrival on the unauthenticated duplicate must be refused before
        // ingressLinks or messageDeduplicator record the packet.
        ble._test_ingestFrame(rotationAnnounce, link: .central(dupLink))
        await ble._test_drainAllPipelines()

        #expect(ble._test_centralBinding(dupLink) == peer1)
        #expect(ble._test_centralBinding(authLink) == peer1)
        #expect(ble._test_isNoiseAuthenticatedCentral(authLink, for: peer1))
        #expect(ble.isPeerConnected(peer1))
        #expect(!ble._test_knownPeerIDs().contains(peer2))
        #expect(ble.onEngine { ble.ingressLinks.record(forMessageID: messageID) == nil })
        #expect(!ble.messageDeduplicator.contains(messageID))

        // The identical messageID arriving on the authenticated sibling link
        // must still be accepted, rotate authLink, release dupLink, and retire peer1.
        ble._test_ingestFrame(rotationAnnounce, link: .central(authLink))
        let rotated = await TestHelpers.waitUntil(
            {
                ble._test_centralBinding(authLink) == peer2
                    && ble.isPeerConnected(peer2)
                    && ble._test_centralBinding(dupLink) == nil
                    && !ble._test_knownPeerIDs().contains(peer1)
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(rotated)
        #expect(!ble._test_isNoiseAuthenticatedCentral(authLink, for: peer1))

        // Once dupLink is released, the next verified direct announce from the
        // rotated peer binds dupLink to peer2.
        let (_, followUpAnnounce) = try makeSignedAnnounce(
            signer: rotatedSigner,
            nickname: "alice-rotated",
            timestamp: rotationAnnounce.timestamp + 1
        )
        ble._test_ingestFrame(followUpAnnounce, link: .central(dupLink))
        let reboundDup = await TestHelpers.waitUntil(
            { ble._test_centralBinding(dupLink) == peer2 },
            timeout: TestConstants.settleTimeout
        )
        #expect(reboundDup)
    }

    @Test
    func unauthenticatedDuplicateCentralDoesNotConsumeCooldownAndHealsAfterDisconnect() async throws {
        let ble = makeService()
        let authLink = "central-auth-drop"
        let dupLink = "central-dup-survive"
        let (_, peer1) = try makeEstablishedPeer(
            on: ble,
            nickname: "alice",
            authenticatedCentral: authLink,
            unauthenticatedDuplicateCentral: dupLink
        )
        let rotatedSigner = makeNoiseService()
        let (peer2, rotationAnnounce) = try makeSignedAnnounce(signer: rotatedSigner, nickname: "alice-new")

        ble._test_ingestFrame(rotationAnnounce, link: .central(dupLink))
        await ble._test_drainAllPipelines()
        #expect(ble._test_centralBinding(dupLink) == peer1)

        // Once the authenticated link ends, the exact same announce on dupLink
        // succeeds immediately because neither dedup nor cooldown was consumed.
        ble.emitLinkEvent(.centralLinkEnded(centralUUID: authLink))
        await ble._test_drainAllPipelines()
        ble._test_ingestFrame(rotationAnnounce, link: .central(dupLink))
        let healed = await TestHelpers.waitUntil(
            { ble._test_centralBinding(dupLink) == peer2 && ble.isPeerConnected(peer2) },
            timeout: TestConstants.settleTimeout
        )
        #expect(healed)
    }

    @Test
    func duplicateCentralStaysBoundForFanoutCollapseAndRSRAttribution() async throws {
        let ble = makeService()
        let authLink = "central-auth-fanout"
        let dupLink = "central-dup-fanout"
        let (peer1Signer, peer1) = try makeEstablishedPeer(
            on: ble,
            nickname: "alice",
            authenticatedCentral: authLink
        )
        let (_, directAnnounce) = try makeSignedAnnounce(signer: peer1Signer, nickname: "alice")
        ble._test_ingestFrame(directAnnounce, link: .central(authLink))
        ble._test_ingestFrame(directAnnounce, link: .central(dupLink))
        let boundDup = await TestHelpers.waitUntil(
            { ble._test_centralBinding(dupLink) == peer1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(boundDup)
        #expect(ble._test_isNoiseAuthenticatedCentral(authLink, for: peer1))
        #expect(!ble._test_isNoiseAuthenticatedCentral(dupLink, for: peer1))

        // Non-subsetted voiceFrame traffic still collapses onto a single link.
        let centralBindings = ble.onEngine { ble.linkBindings.centralPeersByUUID }
        let selection = BLEFanoutSelector.selectLinks(
            peripheralIDs: [],
            centralIDs: [authLink, dupLink],
            ingressLink: nil,
            centralPeerBindings: centralBindings,
            directedPeerHint: nil,
            packetType: MessageType.voiceFrame.rawValue,
            messageID: "voice-1"
        )
        #expect(selection.centralIDs.count == 1)

        // Third-party cached gossip arriving as RSR on the bound duplicate
        // validates against neighbor peer1 instead of the original author.
        let thirdParty = PeerID(str: "9988776655443322")
        let rsrPacket = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: thirdParty.routingData ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000) - 60_000,
            payload: Data("cached".utf8),
            signature: nil,
            ttl: 0,
            isRSR: true
        )
        ble.requestSyncManager.registerRequest(to: peer1)
        let acceptedBound = ble.acceptedIngressContext(
            for: rsrPacket,
            claimedSenderID: thirdParty,
            boundPeerID: ble._test_centralBinding(dupLink),
            linkDescription: dupLink
        )
        #expect(acceptedBound?.validationPeerID == peer1)
        let rejectedUnbound = ble.acceptedIngressContext(
            for: rsrPacket,
            claimedSenderID: thirdParty,
            boundPeerID: nil,
            linkDescription: dupLink
        )
        #expect(rejectedUnbound == nil)
    }

    @Test
    func dualAuthenticatedLinksCanStillRotateWithoutDeadlock() async throws {
        let ble = makeService()
        let linkA = "central-dual-auth-a"
        let linkB = "central-dual-auth-b"
        let (_, peer1) = try makeEstablishedPeer(
            on: ble,
            nickname: "alice",
            authenticatedCentral: linkA,
            unauthenticatedDuplicateCentral: linkB
        )
        ble._test_markNoiseAuthenticatedCentral(linkB, to: peer1)
        #expect(ble._test_isNoiseAuthenticatedCentral(linkB, for: peer1))

        let rotatedSigner = makeNoiseService()
        let (peer2, rotationAnnounce) = try makeSignedAnnounce(signer: rotatedSigner, nickname: "alice-v2")
        ble._test_ingestFrame(rotationAnnounce, link: .central(linkA))
        let rotated = await TestHelpers.waitUntil(
            {
                ble._test_centralBinding(linkA) == peer2
                    && ble.isPeerConnected(peer2)
                    && ble._test_centralBinding(linkB) == nil
                    && !ble._test_knownPeerIDs().contains(peer1)
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(rotated)
    }

    @Test
    func directHandlerRefusesUnauthenticatedRebindWhileRelayedAnnouncePasses() async throws {
        let ble = makeService()
        let authLink = "central-auth-defense"
        let dupLink = "central-dup-defense"
        let periphLink = "periph-dup-defense"
        let (_, peer1) = try makeEstablishedPeer(
            on: ble,
            nickname: "alice",
            authenticatedCentral: authLink,
            unauthenticatedDuplicateCentral: dupLink
        )
        ble.onEngine { ble.linkBindings.bindPeripheral(periphLink, to: peer1) }

        let otherSigner = makeNoiseService()
        let (peer2, directAnnounce) = try makeSignedAnnounce(signer: otherSigner, nickname: "bob")
        #expect(ble._test_recordIngressIfNew(packet: directAnnounce, linkID: dupLink))
        ble._test_handlePacket(directAnnounce, fromPeerID: peer2, preseedPeer: false)
        await ble._test_drainAllPipelines()

        #expect(ble._test_centralBinding(dupLink) == peer1)
        #expect(ble._test_centralBinding(authLink) == peer1)
        #expect(ble._test_isNoiseAuthenticatedCentral(authLink, for: peer1))
        #expect(ble.isPeerConnected(peer1))

        // Cross-role: a fresh direct announce on an unauthenticated peripheral
        // bound to peer1 is refused before ingress/dedup while peer1 holds an
        // authenticated central link.
        let crossRoleSigner = makeNoiseService()
        let (crossRolePeer, crossRoleAnnounce) = try makeSignedAnnounce(signer: crossRoleSigner, nickname: "dave")
        let crossRoleMessageID = BLEIngressLinkRegistry.messageID(for: crossRoleAnnounce)
        ble._test_ingestFrame(crossRoleAnnounce, link: .peripheral(periphLink))
        await ble._test_drainAllPipelines()
        #expect(ble._test_linkBinding(.peripheral(periphLink)) == peer1)
        #expect(ble._test_isNoiseAuthenticatedCentral(authLink, for: peer1))
        #expect(ble.isPeerConnected(peer1))
        #expect(!ble._test_knownPeerIDs().contains(crossRolePeer))
        #expect(ble.onEngine { ble.ingressLinks.record(forMessageID: crossRoleMessageID) == nil })
        #expect(!ble.messageDeduplicator.contains(crossRoleMessageID))

        // Relayed announces (ttl < messageTTL) still pass through unchanged.
        let relayedSigner = makeNoiseService()
        let (peer3, relayedAnnounce) = try makeSignedAnnounce(
            signer: relayedSigner,
            nickname: "carol",
            ttl: TransportConfig.messageTTLDefault - 1
        )
        ble._test_ingestFrame(relayedAnnounce, link: .central(dupLink))
        let sawRelayed = await TestHelpers.waitUntil(
            { ble._test_knownPeerIDs().contains(peer3) },
            timeout: TestConstants.settleTimeout
        )
        #expect(sawRelayed)
        #expect(ble._test_centralBinding(dupLink) == peer1)
        #expect(ble._test_isNoiseAuthenticatedCentral(authLink, for: peer1))
    }

    @Test
    func redundantPeripheralDecisionProtectsAuthenticatedLinksAndRepairsPreferred() {
        let peer = PeerID(str: "1122334455667788")
        let t0 = Date(timeIntervalSince1970: 100)
        let t1 = Date(timeIntervalSince1970: 200)
        let t2 = Date(timeIntervalSince1970: 300)
        func link(
            _ uuid: String,
            writable: Bool = true,
            connectedAt: Date? = nil
        ) -> BLERedundantLinkPolicy.PeripheralLink {
            BLERedundantLinkPolicy.PeripheralLink(
                uuid: uuid, peerID: peer, isConnected: true,
                hasCharacteristic: writable, lastConnectedAt: connectedAt
            )
        }
        func decide(
            ingress: String?,
            preferred: String?,
            links: [BLERedundantLinkPolicy.PeripheralLink],
            auth: Set<String>
        ) -> BLERedundantPeripheralDecision {
            BLEService.redundantPeripheralDecision(
                ingressPeripheralUUID: ingress, preferredPeripheralUUID: preferred,
                links: links, authenticatedPeripheralUUIDs: auth, peerID: peer
            )
        }

        // Unauthenticated newer p2 cannot cancel or replace authenticated preferred p1.
        #expect(decide(ingress: "p2", preferred: "p1", links: [link("p1", connectedAt: t0), link("p2", connectedAt: t1)], auth: ["p1"]) == .none)
        // Drifted preferred p2 repairs back to authenticated p1 without cancelling either link.
        #expect(decide(ingress: "p2", preferred: "p2", links: [link("p1", connectedAt: t0), link("p2", connectedAt: t1)], auth: ["p1"]) == .repairPreferred("p1"))
        // Deferred keptPeripheralUUID (newest unauthenticated p2 mid-rediscovery) still repairs drifted preferred.
        #expect(decide(ingress: "p2", preferred: "p2", links: [link("p1", connectedAt: t0), link("p2", writable: false, connectedAt: t1)], auth: ["p1"]) == .repairPreferred("p1"))
        // Non-writable authenticated preferred p1 repairs to writable authenticated p2 when keptUUID defers or picks unauthenticated p3.
        #expect(decide(ingress: "p3", preferred: "p1", links: [link("p1", writable: false, connectedAt: t0), link("p2", connectedAt: t1), link("p3", writable: false, connectedAt: t2)], auth: ["p1", "p2"]) == .repairPreferred("p2"))
        #expect(decide(ingress: "p3", preferred: "p1", links: [link("p1", writable: false, connectedAt: t0), link("p2", connectedAt: t1), link("p3", connectedAt: t2)], auth: ["p1", "p2"]) == .repairPreferred("p2"))
        // Stays .none when no authenticated peripheral is writable.
        #expect(decide(ingress: "p2", preferred: "p1", links: [link("p1", writable: false, connectedAt: t0), link("p2", connectedAt: t1)], auth: ["p1"]) == .none)
        // Repair picks writable, then newest, then lexicographically smallest UUID.
        #expect(decide(
            ingress: "p-unauth",
            preferred: "p-unauth",
            links: [link("p-b", connectedAt: t1), link("p-a", connectedAt: t1), link("p-nw", writable: false, connectedAt: t2), link("p-unauth", connectedAt: t2)],
            auth: ["p-b", "p-a", "p-nw"]
        ) == .repairPreferred("p-a"))
        // Usable authenticated preferred does not repair during cooldown; drifted/non-writable preferred does.
        #expect(decide(ingress: "p1", preferred: "p1", links: [link("p1", connectedAt: t0), link("p2", connectedAt: t1)], auth: ["p1", "p2"]) == .retireOthers(keeping: "p2", repairPreferredIfCooldownActive: false))
        #expect(decide(ingress: "p2", preferred: "p-unauth", links: [link("p1", connectedAt: t0), link("p2", connectedAt: t1), link("p-unauth", connectedAt: t0)], auth: ["p1", "p2"]) == .retireOthers(keeping: "p2", repairPreferredIfCooldownActive: true))
        #expect(decide(ingress: "p2", preferred: "p1", links: [link("p1", writable: false, connectedAt: t0), link("p2", connectedAt: t1)], auth: ["p1", "p2"]) == .retireOthers(keeping: "p2", repairPreferredIfCooldownActive: true))
        // Authenticated newer p1 retires older unauthenticated p2.
        #expect(decide(ingress: "p2", preferred: "p1", links: [link("p1", connectedAt: t1), link("p2", connectedAt: t0)], auth: ["p1"]) == .retireOthers(keeping: "p1", repairPreferredIfCooldownActive: false))
        // No authenticated connected peripherals preserves existing policy and cooldown protection.
        #expect(decide(ingress: "p2", preferred: "p1", links: [link("p1", connectedAt: t0), link("p2", connectedAt: t1)], auth: []) == .retireOthers(keeping: "p2", repairPreferredIfCooldownActive: false))
        #expect(decide(ingress: "p1", preferred: "p1", links: [link("p1", connectedAt: t0)], auth: []) == .none)
    }

    @Test
    func authenticatedRotationStillCompletesAfterRelayedCopyWithinIngressWindow() async throws {
        let scheduler = BLEEngineManualScheduler()
        let ble = makeService(engineScheduler: scheduler)
        let authLink = "central-auth-relay-race"
        let dupLink = "central-dup-relay-race"
        let relayLink = "central-relay-intervening"
        let relayPeer = PeerID(str: "aabbccdd11223344")
        let (_, peer1) = try makeEstablishedPeer(
            on: ble, nickname: "alice",
            authenticatedCentral: authLink, unauthenticatedDuplicateCentral: dupLink
        )
        ble._test_seedConnectedPeer(relayPeer, nickname: "relay")
        ble._test_bindCentral(relayLink, to: relayPeer)

        let rotatedSigner = makeNoiseService()
        let (peer2, rotationAnnounce) = try makeSignedAnnounce(signer: rotatedSigner, nickname: "alice-v2")
        var relayedCopy = rotationAnnounce
        relayedCopy.ttl = TransportConfig.messageTTLDefault - 1
        let messageID = BLEIngressLinkRegistry.messageID(for: rotationAnnounce)
        #expect(BLEIngressLinkRegistry.messageID(for: relayedCopy) == messageID)

        // 1. Unauthenticated duplicate arrives first and is refused without poisoning dedup.
        ble._test_ingestFrame(rotationAnnounce, link: .central(dupLink))
        await ble._test_drainAllPipelines()
        #expect(ble._test_centralBinding(dupLink) == peer1)

        // 2. Relayed copy arrives next and populates both ingressLinks (relayLink) and dedup.
        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record
        ble._test_ingestFrame(relayedCopy, link: .central(relayLink))
        await ble._test_drainAllPipelines()
        #expect(ble.onEngine { ble.ingressLinks.record(forMessageID: messageID)?.link == .central(relayLink) })
        #expect(ble.messageDeduplicator.contains(messageID))
        #expect(ble.isPeerConnected(peer1))
        #expect(!ble.isPeerConnected(peer2))
        let pendingBeforeAuth = scheduler.pendingCount

        // 3. Delayed direct copy on the authenticated link still rotates authLink
        //    (never mistaking relayLink for authLink) and does not re-relay.
        ble._test_ingestFrame(rotationAnnounce, link: .central(authLink))
        await ble._test_drainAllPipelines()
        #expect(ble._test_centralBinding(authLink) == peer2)
        #expect(ble.isPeerConnected(peer2))
        #expect(ble._test_centralBinding(dupLink) == nil)
        #expect(ble._test_centralBinding(relayLink) == relayPeer)
        #expect(!ble._test_knownPeerIDs().contains(peer1))
        #expect(!ble._test_isNoiseAuthenticatedCentral(authLink, for: peer1))
        #expect(scheduler.pendingCount == pendingBeforeAuth)
        #expect(!outbound.snapshot().contains {
            $0.type == MessageType.announce.rawValue && $0.senderID == peer2.routingData
        })
    }

    @Test
    func authenticatedRotationStillCompletesWhenOnlyDedupRetainsRelayedMessageID() async throws {
        let ble = makeService()
        let authLink = "central-auth-dedup-only"
        let dupLink = "central-dup-dedup-only"
        let relayLink = "central-relay-dedup-only"
        let relayPeer = PeerID(str: "aabbccdd55667788")
        let (_, peer1) = try makeEstablishedPeer(
            on: ble, nickname: "alice",
            authenticatedCentral: authLink, unauthenticatedDuplicateCentral: dupLink
        )
        ble._test_seedConnectedPeer(relayPeer, nickname: "relay")
        ble._test_bindCentral(relayLink, to: relayPeer)

        let rotatedSigner = makeNoiseService()
        let (peer2, rotationAnnounce) = try makeSignedAnnounce(signer: rotatedSigner, nickname: "alice-v2")
        var relayedCopy = rotationAnnounce
        relayedCopy.ttl = TransportConfig.messageTTLDefault - 1
        let messageID = BLEIngressLinkRegistry.messageID(for: rotationAnnounce)

        ble._test_ingestFrame(rotationAnnounce, link: .central(dupLink))
        ble._test_ingestFrame(relayedCopy, link: .central(relayLink))
        await ble._test_drainAllPipelines()
        #expect(ble.messageDeduplicator.contains(messageID))

        // Simulate ingressLinks expiring at 3s while messageDeduplicator (300s) retains messageID.
        ble.onEngine { ble.ingressLinks.removeAll() }
        ble._test_ingestFrame(rotationAnnounce, link: .central(authLink))
        await ble._test_drainAllPipelines()
        #expect(ble._test_centralBinding(authLink) == peer2)
        #expect(ble.isPeerConnected(peer2))
        #expect(ble._test_centralBinding(dupLink) == nil)
        #expect(ble._test_centralBinding(relayLink) == relayPeer)
        #expect(!ble._test_knownPeerIDs().contains(peer1))
    }

    @Test
    func forgedDirectCopySharingRelayedMessageIDCannotRotateAuthenticatedLink() async throws {
        let ble = makeService()
        let authLink = "central-auth-forged-dup"
        let relayLink = "central-relay-forged-dup"
        let relayPeer = PeerID(str: "aabbccdd9900aabb")
        let (_, peer1) = try makeEstablishedPeer(
            on: ble, nickname: "alice", authenticatedCentral: authLink
        )
        ble._test_seedConnectedPeer(relayPeer, nickname: "relay")
        ble._test_bindCentral(relayLink, to: relayPeer)

        let rotatedSigner = makeNoiseService()
        let (peer2, rotationAnnounce) = try makeSignedAnnounce(signer: rotatedSigner, nickname: "alice-v2")
        var relayedCopy = rotationAnnounce
        relayedCopy.ttl = TransportConfig.messageTTLDefault - 1
        ble._test_ingestFrame(relayedCopy, link: .central(relayLink))
        await ble._test_drainAllPipelines()

        // Signature is excluded from messageID; tampering must still fail verification.
        var forged = rotationAnnounce
        var badSig = try #require(forged.signature)
        badSig[0] ^= 0xFF
        forged.signature = badSig
        #expect(BLEIngressLinkRegistry.messageID(for: forged) == BLEIngressLinkRegistry.messageID(for: rotationAnnounce))

        ble._test_ingestFrame(forged, link: .central(authLink))
        await ble._test_drainAllPipelines()
        #expect(ble._test_centralBinding(authLink) == peer1)
        #expect(ble._test_isNoiseAuthenticatedCentral(authLink, for: peer1))
        #expect(ble.isPeerConnected(peer1))
        #expect(!ble.isPeerConnected(peer2))

        // Positive control: the genuinely signed copy still completes rotation afterward.
        ble._test_ingestFrame(rotationAnnounce, link: .central(authLink))
        await ble._test_drainAllPipelines()
        #expect(ble._test_centralBinding(authLink) == peer2)
        #expect(ble.isPeerConnected(peer2))
        #expect(!ble._test_knownPeerIDs().contains(peer1))
    }

    @Test
    func externalMeshPacketCannotBorrowAuthenticatedBLELinkOnDuplicateRotation() async throws {
        let ble = makeService()
        let authLink = "central-auth-lora-spoof"
        let (_, peer1) = try makeEstablishedPeer(
            on: ble, nickname: "alice", authenticatedCentral: authLink
        )
        let externalSigner = makeNoiseService()
        let (peerX, externalDirect) = try makeSignedAnnounce(signer: externalSigner, nickname: "lora-peer")
        var relayedByPeer1 = externalDirect
        relayedByPeer1.ttl = TransportConfig.messageTTLDefault - 1
        let messageID = BLEIngressLinkRegistry.messageID(for: externalDirect)

        // authLink relays peerX's announce, so ingressLinks maps messageID -> authLink.
        ble._test_ingestFrame(relayedByPeer1, link: .central(authLink))
        await ble._test_drainAllPipelines()
        #expect(ble.onEngine { ble.ingressLinks.record(forMessageID: messageID)?.link == .central(authLink) })
        #expect(ble.messageDeduplicator.contains(messageID))

        // An external packet (ingressLink == nil) with direct TTL must never borrow authLink.
        ble.injectExternalMeshPacket(externalDirect)
        await ble._test_drainAllPipelines()
        #expect(ble._test_centralBinding(authLink) == peer1)
        #expect(ble._test_isNoiseAuthenticatedCentral(authLink, for: peer1))
        #expect(ble.isPeerConnected(peer1))
        #expect(!ble.isPeerConnected(peerX))
    }

    @Test
    func authenticatedDuplicateRotationDuringCooldownDoesNotReenterAnnounceHandler() async throws {
        final class PeerConnectedCounter: TransportEventDelegate, @unchecked Sendable {
            private let lock = NSLock()
            private var peers: [PeerID] = []
            @MainActor func didReceiveTransportEvent(_ event: TransportEvent) {
                guard case .peerConnected(let peerID) = event else { return }
                lock.withLock { peers.append(peerID) }
            }
            func count(for peerID: PeerID) -> Int {
                lock.withLock { peers.filter { $0 == peerID }.count }
            }
        }

        let ble = makeService()
        let counter = PeerConnectedCounter()
        ble.eventDelegate = counter
        let authLink = "central-auth-cooldown-dup"
        let (_, peer0) = try makeEstablishedPeer(
            on: ble, nickname: "alice-0", authenticatedCentral: authLink
        )
        let signer1 = makeNoiseService()
        let (peer1, rotateTo1) = try makeSignedAnnounce(signer: signer1, nickname: "alice-1")
        ble._test_ingestFrame(rotateTo1, link: .central(authLink))
        await ble._test_drainAllPipelines()
        #expect(ble._test_centralBinding(authLink) == peer1)
        #expect(!ble._test_knownPeerIDs().contains(peer0))
        ble._test_markNoiseAuthenticatedCentral(authLink, to: peer1)

        // First direct copy of peer2 verifies, records verifiedDirectAnnounceOwners, and hits cooldown.
        let signer2 = makeNoiseService()
        let (peer2, rotateTo2) = try makeSignedAnnounce(signer: signer2, nickname: "alice-2")
        let messageID = BLEIngressLinkRegistry.messageID(for: rotateTo2)
        ble._test_ingestFrame(rotateTo2, link: .central(authLink))
        await ble._test_drainAllPipelines()
        #expect(ble._test_centralBinding(authLink) == peer1)
        #expect(ble._test_isNoiseAuthenticatedCentral(authLink, for: peer1))
        #expect(ble.onEngine {
            !ble.isAuthenticatedLinkRotationAnnounce(
                rotateTo2, messageID: messageID, link: .central(authLink), claimedSenderID: peer2
            )
        })

        // Duplicate copy of the same messageID during cooldown must not re-enter handleAnnounce.
        let connectedBefore = counter.count(for: peer2)
        ble._test_ingestFrame(rotateTo2, link: .central(authLink))
        await ble._test_drainAllPipelines()
        #expect(counter.count(for: peer2) == connectedBefore)
        #expect(ble._test_centralBinding(authLink) == peer1)
        #expect(ble._test_isNoiseAuthenticatedCentral(authLink, for: peer1))
    }
}

/// Thread-safe capture of packets leaving the service under test.
private final class OutboundPacketTap: @unchecked Sendable {
    private let lock = NSLock()
    private var packets: [BitchatPacket] = []

    func record(_ packet: BitchatPacket) {
        lock.lock(); packets.append(packet); lock.unlock()
    }

    func count(ofType type: MessageType) -> Int {
        lock.lock(); defer { lock.unlock() }
        return packets.filter { $0.type == type.rawValue }.count
    }

    func snapshot() -> [BitchatPacket] {
        lock.lock(); defer { lock.unlock() }
        return packets
    }
}

/// Blocks the convergence-recovery callback on its global-queue thread so a
/// test can prove the quarantine-restore handler wins the messageQueue race.
private final class HandshakeRecoveryEnqueueGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var released = false

    func pause() {
        condition.lock()
        while !released {
            condition.wait()
        }
        condition.unlock()
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

/// Thread-safe counter for `_test_onPrivateMediaSessionReconciled` firings.
private final class SessionReconcileCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var reconciles: [PeerID] = []

    func record(_ peerID: PeerID) {
        lock.lock()
        reconciles.append(peerID)
        lock.unlock()
    }

    func count(for peerID: PeerID) -> Int {
        lock.lock(); defer { lock.unlock() }
        return reconciles.filter { $0 == peerID }.count
    }
}

private final class ReceivePacketHandoffGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var paused = false
    private var released = false
    private var recordedHandoffCount = 0

    var hasPaused: Bool {
        condition.lock()
        defer { condition.unlock() }
        return paused
    }

    var handoffCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return recordedHandoffCount
    }

    func pause() {
        condition.lock()
        paused = true
        condition.broadcast()
        while !released {
            condition.wait()
        }
        condition.unlock()
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }

    func recordHandoff() {
        condition.lock()
        recordedHandoffCount += 1
        condition.unlock()
    }
}

/// Lets a dedicated dispatch worker observe the lock-protected panic gate
/// without treating the full BLE service as generally Sendable.
private final class PanicIngressObserver: @unchecked Sendable {
    private let service: BLEService

    init(service: BLEService) {
        self.service = service
    }

    func waitUntilClosed(timeout: TimeInterval) -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds
            + UInt64(timeout * 1_000_000_000)
        while service._test_isPanicIngressOpen,
              DispatchTime.now().uptimeNanoseconds < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        return !service._test_isPanicIngressOpen
    }
}

private func makeNoiseService() -> NoiseEncryptionService {
    NoiseEncryptionService(
        keychain: MockKeychain(),
        ordinaryHandshakeTimeout: TestConstants.unlosableInterval,
        ordinaryResponderHandshakeTimeout: TestConstants.unlosableInterval
    )
}

private func makeService(
    engineScheduler: BLEEngineScheduling = BLEEngineDispatchScheduler()
) -> BLEService {
    let keychain = MockKeychain()
    let identityManager = MockIdentityManager(keychain)
    let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
    return BLEService(
        keychain: keychain,
        idBridge: idBridge,
        identityManager: identityManager,
        initializeBluetoothManagers: false,
        noiseHandshakeTimeout: TestConstants.unlosableInterval,
        noiseResponderHandshakeTimeout: TestConstants.unlosableInterval,
        engineScheduler: engineScheduler
    )
}

private func makePublicPacket(content: String, sender: PeerID, timestamp: UInt64) -> BitchatPacket {
    BitchatPacket(
        type: MessageType.message.rawValue,
        senderID: Data(hexString: sender.id) ?? Data(),
        recipientID: nil,
        timestamp: timestamp,
        payload: Data(content.utf8),
        signature: nil,
        ttl: 3
    )
}

private func makeLeavePacket(sender: PeerID, marker: String) -> BitchatPacket {
    BitchatPacket(
        type: MessageType.leave.rawValue,
        senderID: Data(hexString: sender.id) ?? Data(),
        recipientID: nil,
        timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
        payload: Data(marker.utf8),
        signature: nil,
        ttl: TransportConfig.messageTTLDefault
    )
}

private final class PublicCaptureDelegate: TransportEventDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var publicMessages: [BitchatMessage] = []

    @MainActor
    func didReceiveTransportEvent(_ event: TransportEvent) {
        guard case let .publicMessageReceived(peerID, nickname, content, timestamp, messageID) = event else {
            return
        }
        let message = BitchatMessage(
            id: messageID,
            sender: nickname,
            content: content,
            timestamp: timestamp,
            isRelay: false,
            originalSender: nil,
            isPrivate: false,
            recipientNickname: nil,
            senderPeerID: peerID,
            mentions: nil
        )
        lock.lock()
        publicMessages.append(message)
        lock.unlock()
    }

    func publicMessagesSnapshot() -> [BitchatMessage] {
        lock.lock()
        defer { lock.unlock() }
        return publicMessages
    }

}

@MainActor
private final class TransportEventCaptureDelegate: TransportEventDelegate {
    private(set) var messageIDs: [String] = []

    func didReceiveTransportEvent(_ event: TransportEvent) {
        guard case .messageReceived(let message) = event else { return }
        messageIDs.append(message.id)
    }
}

private final class ReadReceiptEvictionCaptureDelegate: TransportEventDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var evictedMessageIDs: [String] = []

    @MainActor
    func didReceiveTransportEvent(_ event: TransportEvent) {
        guard case .readReceiptEvicted(let messageID) = event else { return }
        lock.withLock { evictedMessageIDs.append(messageID) }
    }

    func evictedMessageIDsSnapshot() -> [String] {
        lock.withLock { evictedMessageIDs }
    }
}
