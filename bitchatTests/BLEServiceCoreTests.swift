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
        ble._test_onOutboundPacket = outbound.record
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

    /// The convergence retry sets the restored session aside instead of
    /// deleting it: nothing authenticated says that the peer gave those keys
    /// up, and a peer in its own rollback cooldown answers no message 1. The
    /// engine must keep reading the peer while the retry waits, and put the
    /// session back into service in both directions when the retry runs into
    /// its deadline without an answer.
    @Test
    func unansweredConvergenceRetryPutsTheKeptSessionBackIntoService() async throws {
        // Unlosable deadlines and an injected engine clock, for the reasons
        // given in `timeoutRestoredSessionDefersQueueDrainUntilConvergence`.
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

        let received = NoisePayloadCaptureDelegate()
        ble.eventDelegate = received
        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record
        // An unanswered retry is repeated after the rollback cooldown. Park
        // that repeat before it reaches the engine, so that no stall of this
        // test lets it set the session aside again under the checks below.
        let recoveries = SessionReconcileCounter()
        let repeatGate = HandshakeRecoveryEnqueueGate()
        defer { repeatGate.release() }
        ble._test_beforeHandshakeRecoveryEnqueued = { peerID in
            recoveries.record(peerID)
            if recoveries.count(for: peerID) > 1 { repeatGate.pause() }
        }

        func packet(
            _ type: MessageType,
            _ payload: Data,
            offset: UInt64
        ) -> BitchatPacket {
            BitchatPacket(
                type: type.rawValue,
                senderID: Data(hexString: alicePeerID.id) ?? Data(),
                recipientID: Data(hexString: ble.myPeerID.id),
                timestamp: UInt64(Date().timeIntervalSince1970 * 1_000) + offset,
                payload: payload,
                signature: nil,
                ttl: 7
            )
        }
        func ciphertextFromAlice(_ marker: Data, offset: UInt64) throws -> BitchatPacket {
            packet(
                .noiseEncrypted,
                try alice.encrypt(
                    NoisePayload(type: .groupInvite, data: marker).encode(),
                    for: ble.myPeerID
                ),
                offset: offset
            )
        }

        // An unauthenticated message 1 quarantines the established
        // transport, and nobody completes the handshake it starts.
        let forgedMessage1 = try mallory.initiateHandshake(with: ble.myPeerID)
        ble._test_handlePacket(
            packet(.noiseHandshake, forgedMessage1, offset: 0),
            fromPeerID: alicePeerID
        )
        let responderReady = await TestHelpers.waitUntil(
            { outbound.count(ofType: .noiseHandshake) >= 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(responderReady)

        // The responder timeout restores the session and starts the
        // convergence retry. Its message 1 is the only one this service
        // sends here, and Alice never answers it.
        #expect(ble._test_fireNoiseResponderTimeout(for: alicePeerID))
        let retryStarted = await TestHelpers.waitUntil(
            {
                outbound.snapshot().contains {
                    $0.type == MessageType.noiseHandshake.rawValue
                        && $0.payload.count
                            == NoiseSecurityConstants.xxInitialMessageSize
                }
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(retryStarted)
        #expect(!ble.canDeliverSecurely(to: alicePeerID))

        // Alice still holds the keys, and the engine reads what she sends
        // on them while the retry waits for her.
        let duringRetry = Data("sent while the retry waits".utf8)
        let duringRetryPacket = try ciphertextFromAlice(duringRetry, offset: 1)
        ble._test_handlePacket(duringRetryPacket, fromPeerID: alicePeerID)
        let readDuringRetry = await TestHelpers.waitUntil(
            { received.contains(duringRetry) },
            timeout: TestConstants.settleTimeout
        )
        #expect(readDuringRetry)

        // The retry runs into its deadline. The session it kept is the
        // established one again, and the retry stays on record for the time
        // after the cooldown.
        #expect(ble.noiseService._test_fireOrdinaryInitiatorTimeout(for: alicePeerID))
        #expect(ble.canDeliverSecurely(to: alicePeerID))
        #expect(ble.noiseService._test_hasPendingHandshakeRecovery(for: alicePeerID))

        let afterRetry = Data("sent after the retry expired".utf8)
        let afterRetryPacket = try ciphertextFromAlice(afterRetry, offset: 2)
        ble._test_handlePacket(afterRetryPacket, fromPeerID: alicePeerID)
        let readAfterRetry = await TestHelpers.waitUntil(
            { received.contains(afterRetry) },
            timeout: TestConstants.settleTimeout
        )
        #expect(readAfterRetry)

        // Outbound traffic leaves under the keys Alice still holds.
        ble.sendDeliveryAck(for: "kept-session-ack", to: alicePeerID)
        let ackSent = await TestHelpers.waitUntil(
            { outbound.count(ofType: .noiseEncrypted) >= 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(ackSent)
        let plaintexts = outbound.snapshot()
            .filter { $0.type == MessageType.noiseEncrypted.rawValue }
            .compactMap { try? alice.decrypt($0.payload, from: ble.myPeerID) }
        #expect(
            plaintexts.contains(
                BLENoisePayloadFactory.delivered(messageID: "kept-session-ack")
            )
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
    func panicReset_clearsRequestSyncMediaAdmissionsLogLimiterAndDiscoveryRetries() {
        let prePanicPeer = PeerID(str: "1122334455667788")
        let broadcastOnlyPeer = PeerID(str: "8877665544332211")
        let now = Date()
        let clockInstant = ContinuousClock.now

        func assertClearsAllEphemeralStores(
            _ performReset: (BLEService) -> Void,
            cleanup: (BLEService) -> Void = { _ in }
        ) {
            let ble = makeService()
            defer { cleanup(ble) }
            ble.requestSyncManager.registerRequest(to: prePanicPeer)
            ble.requestSyncManager.registerBroadcastRequest()
            #expect(ble.requestSyncManager.debugPendingRequestCount == 1)
            #expect(ble.requestSyncManager.isValidResponse(from: prePanicPeer, isRSR: true))
            #expect(ble.requestSyncManager.isValidResponse(from: broadcastOnlyPeer, isRSR: true))

            #expect(ble._test_beginPrivateMediaAdmission("active-pre-panic", now: now))
            ble.engine.privateMediaTransferAdmissions.cancel("cancelled-pre-panic", now: now)
            #expect(ble._test_privateMediaAdmissionEntryCount() == 2)

            #expect(ble.engine.logRateLimiter.shouldLog(key: "valid-rsr:\(prePanicPeer.id)", now: now))
            #expect(!ble.engine.logRateLimiter.shouldLog(key: "valid-rsr:\(prePanicPeer.id)", now: now))

            let escalatedDelay = ble.bleQueue.sync { () -> TimeInterval? in
                _ = ble.engine.linkLayer.pendingPeripheralWrites.enqueue(
                    data: Data([0x01, 0x02]),
                    for: "periph-pre-panic",
                    priority: .high,
                    capBytes: 1024
                )
                _ = ble.engine.linkLayer.subscriptionAnnounceLimiter.decision(
                    for: "central-pre-panic",
                    now: clockInstant
                )
                ble.engine.linkLayer.postSubscribeAnnouncePendingPeripherals.insert("periph-pre-panic")
                _ = ble.nextServiceDiscoveryRetryDelay(forPeripheralID: "periph-pre-panic")
                return ble.nextServiceDiscoveryRetryDelay(forPeripheralID: "periph-pre-panic")
            }
            #expect(escalatedDelay == 1.0)

            performReset(ble)

            #expect(ble.requestSyncManager.debugPendingRequestCount == 0)
            #expect(!ble.requestSyncManager.isValidResponse(from: prePanicPeer, isRSR: true))
            #expect(!ble.requestSyncManager.isValidResponse(from: broadcastOnlyPeer, isRSR: true))
            #expect(ble._test_privateMediaAdmissionEntryCount() == 0)
            #expect(ble._test_beginPrivateMediaAdmission("cancelled-pre-panic", now: now))
            ble._test_finishPrivateMediaAdmission("cancelled-pre-panic")
            #expect(ble.engine.logRateLimiter.shouldLog(key: "valid-rsr:\(prePanicPeer.id)", now: now))

            let postResetDelay = ble.bleQueue.sync { () -> TimeInterval? in
                #expect(ble.engine.linkLayer.pendingPeripheralWrites.isEmpty)
                #expect(ble.engine.linkLayer.subscriptionAnnounceLimiter.trackedCentralCount == 0)
                #expect(ble.engine.linkLayer.postSubscribeAnnouncePendingPeripherals.isEmpty)
                return ble.nextServiceDiscoveryRetryDelay(forPeripheralID: "periph-pre-panic")
            }
            #expect(postResetDelay == 0.5)
        }

        assertClearsAllEphemeralStores { ble in
            ble.resetIdentityForPanic(currentNickname: "anon", restartServices: false)
        }

        // Emergency suspension before a full panic reset clears the same state immediately.
        assertClearsAllEphemeralStores(
            { $0.suspendForPanicReset() },
            cleanup: { $0.completePanicReset(restartServices: false) }
        )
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
        ble.engine.sendPacket(packet)
        #expect(outbound.count(ofType: .message) == 0)

        ble.completePanicReset(restartServices: false)
        ble.engine.sendPacket(packet)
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
            properties: BLELinkLayer.peripheralCharacteristicProperties,
            value: nil,
            permissions: BLELinkLayer.peripheralCharacteristicPermissions
        )
        let service = CBMutableService(type: BLEService.serviceUUID, primary: true)
        service.characteristics = [characteristic]

        let restored = BLELinkLayer.restoredBitChatCharacteristic(from: [service])
        #expect(restored === characteristic)
    }

    @Test
    func restoredPeripheralService_rejectsMismatchedSecondaryOrExtraServices() {
        let validCharacteristic = CBMutableCharacteristic(
            type: BLEService.characteristicUUID,
            properties: BLELinkLayer.peripheralCharacteristicProperties,
            value: nil,
            permissions: BLELinkLayer.peripheralCharacteristicPermissions
        )

        // Secondary service instead of primary
        let secondaryService = CBMutableService(type: BLEService.serviceUUID, primary: false)
        secondaryService.characteristics = [validCharacteristic]
        #expect(BLELinkLayer.restoredBitChatCharacteristic(from: [secondaryService]) == nil)

        // Missing required characteristic properties
        let notifyOnly = CBMutableCharacteristic(
            type: BLEService.characteristicUUID,
            properties: [.notify],
            value: nil,
            permissions: BLELinkLayer.peripheralCharacteristicPermissions
        )
        let partialPropsService = CBMutableService(type: BLEService.serviceUUID, primary: true)
        partialPropsService.characteristics = [notifyOnly]
        #expect(BLELinkLayer.restoredBitChatCharacteristic(from: [partialPropsService]) == nil)

        // Missing writeable permission
        let readOnly = CBMutableCharacteristic(
            type: BLEService.characteristicUUID,
            properties: BLELinkLayer.peripheralCharacteristicProperties,
            value: nil,
            permissions: [.readable]
        )
        let readOnlyService = CBMutableService(type: BLEService.serviceUUID, primary: true)
        readOnlyService.characteristics = [readOnly]
        #expect(BLELinkLayer.restoredBitChatCharacteristic(from: [readOnlyService]) == nil)

        // Extra stale service alongside the BitChat service
        let validService = CBMutableService(type: BLEService.serviceUUID, primary: true)
        validService.characteristics = [validCharacteristic]
        let extraService = CBMutableService(
            type: CBUUID(string: "0000180F-0000-1000-8000-00805F9B34FB"),
            primary: true
        )
        #expect(BLELinkLayer.restoredBitChatCharacteristic(from: [validService, extraService]) == nil)
    }

    @Test
    func peripheralPoweredOnAction_reusesRestoredServiceOrRebuildsWhenMissing() {
        #expect(BLELinkLayer.peripheralPoweredOnAction(
            hasPublishedCharacteristic: false,
            isAdvertising: false,
            subscribedCentralCount: 0
        ) == .rebuildAndAddService)

        #expect(BLELinkLayer.peripheralPoweredOnAction(
            hasPublishedCharacteristic: true,
            isAdvertising: true,
            subscribedCentralCount: 0
        ) == .reusePublishedService(
            shouldStartAdvertising: false,
            shouldAnnounceToSubscribedCentrals: false
        ))

        #expect(BLELinkLayer.peripheralPoweredOnAction(
            hasPublishedCharacteristic: true,
            isAdvertising: false,
            subscribedCentralCount: 2
        ) == .reusePublishedService(
            shouldStartAdvertising: true,
            shouldAnnounceToSubscribedCentrals: true
        ))
    }

    @Test
    func restoredAdvertisementMatchesBitChat_acceptsCBUUIDStringUUIDAndDataAndRejectsLocalNameOrForeignUUIDs() throws {
        let uuidString = BLEService.serviceUUID.uuidString
        let foundationUUID = try #require(UUID(uuidString: uuidString))

        #expect(BLELinkLayer.restoredAdvertisementMatchesBitChat([
            CBAdvertisementDataServiceUUIDsKey: [BLEService.serviceUUID]
        ]))
        #expect(BLELinkLayer.restoredAdvertisementMatchesBitChat([
            CBAdvertisementDataServiceUUIDsKey: [uuidString]
        ]))
        #expect(BLELinkLayer.restoredAdvertisementMatchesBitChat([
            CBAdvertisementDataServiceUUIDsKey: [uuidString.lowercased()]
        ]))
        #expect(BLELinkLayer.restoredAdvertisementMatchesBitChat([
            CBAdvertisementDataServiceUUIDsKey: [foundationUUID]
        ]))
        #expect(BLELinkLayer.restoredAdvertisementMatchesBitChat([
            CBAdvertisementDataServiceUUIDsKey: [BLEService.serviceUUID.data]
        ]))

        // Privacy rule: restored adverts carrying a Local Name must be restarted.
        #expect(!BLELinkLayer.restoredAdvertisementMatchesBitChat([
            CBAdvertisementDataServiceUUIDsKey: [BLEService.serviceUUID],
            CBAdvertisementDataLocalNameKey: "leaked-name"
        ]))
        // Empty, malformed, or foreign UUIDs must trigger a restart.
        #expect(!BLELinkLayer.restoredAdvertisementMatchesBitChat([:]))
        #expect(!BLELinkLayer.restoredAdvertisementMatchesBitChat([
            CBAdvertisementDataServiceUUIDsKey: []
        ]))
        #expect(!BLELinkLayer.restoredAdvertisementMatchesBitChat([
            CBAdvertisementDataServiceUUIDsKey: ["not-a-valid-uuid"]
        ]))
        #expect(!BLELinkLayer.restoredAdvertisementMatchesBitChat([
            CBAdvertisementDataServiceUUIDsKey: [
                BLEService.serviceUUID,
                CBUUID(string: "0000180F-0000-1000-8000-00805F9B34FB")
            ]
        ]))
    }

    @Test(arguments: [false, true])
    func noiseHandshakeCompletingViaRelayBeforeDirectCopyKeepsSessionUntilAFreshMessageProvesLink(
        copyArrivesBeforeHandshakeStep: Bool
    ) async throws {
        let ble = makeService()
        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record
        let relayPeerID = PeerID(str: "1122334455667788")
        let relayLink = "central-relay"
        let directLink = "central-direct-peer"
        let lateDirectLink = "central-direct-peer-late"

        let remoteNoise = makeNoiseService()
        let announcement = AnnouncementPacket(
            nickname: "peer",
            noisePublicKey: remoteNoise.getStaticPublicKeyData(),
            signingPublicKey: remoteNoise.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let remotePeerID = PeerID(publicKey: announcement.noisePublicKey)

        ble._test_seedConnectedPeer(relayPeerID, nickname: "relay")
        ble._test_bindCentral(relayLink, to: relayPeerID)
        ble._test_seedConnectedPeer(remotePeerID, nickname: "peer")
        ble._test_bindCentral(directLink, to: remotePeerID)
        ble._test_bindCentral(lateDirectLink, to: remotePeerID)

        // Start Noise XX from `ble` toward `remotePeerID`; `remoteNoise` replies with msg 2.
        let message1 = try ble._test_noiseInitiateHandshake(with: remotePeerID)
        let message2 = try #require(
            try remoteNoise.processHandshakeMessage(from: ble.myPeerID, message: message1)
        )
        let tsMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let senderData = try #require(Data(hexString: remotePeerID.id))
        let recipientData = try #require(Data(hexString: ble.myPeerID.id))

        let relayedMsg2 = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: senderData,
            recipientID: recipientData,
            timestamp: tsMs,
            payload: message2,
            signature: nil,
            ttl: 6
        )
        let directMsg2 = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: senderData,
            recipientID: recipientData,
            timestamp: tsMs,
            payload: message2,
            signature: nil,
            ttl: 7
        )

        // Relayed copy wins the race first and completes the Noise session;
        // direct copy on `remotePeerID`'s bound link arrives right afterward,
        // or while the engine still has to process the relayed one.
        ble.onEngine {
            ble._test_ingestFrame(relayedMsg2, link: .central(relayLink))
            if copyArrivesBeforeHandshakeStep {
                ble._test_ingestFrame(directMsg2, link: .central(directLink))
            }
        }
        ble._test_fenceEngine()
        let established = await TestHelpers.waitUntil(
            { ble.canDeliverSecurely(to: remotePeerID) },
            timeout: TestConstants.settleTimeout
        )
        try #require(established)
        ble._test_fenceEngine()
        // Relay link must never be marked Noise-authenticated for remotePeerID.
        #expect(!ble._test_isNoiseAuthenticatedCentral(relayLink, for: remotePeerID))
        #expect(!ble._test_isNoiseAuthenticatedCentral(directLink, for: remotePeerID))
        #expect(!ble._test_isNoiseAuthenticatedCentral(lateDirectLink, for: remotePeerID))

        let message3 = try #require(
            outbound.snapshot().last { $0.type == MessageType.noiseHandshake.rawValue }
        )
        _ = try remoteNoise.processHandshakeMessage(from: ble.myPeerID, message: message3.payload)

        // A direct duplicate of the exact completing handshake packet is no
        // proof, within the short 3s ingress dedup window or after it: any
        // device can repeat the packet.
        if !copyArrivesBeforeHandshakeStep {
            ble._test_ingestFrame(directMsg2, link: .central(directLink))
        }
        ble._test_fenceEngine()
        ble.onEngine { ble.engine.ingressLinks.removeAll() }
        ble._test_ingestFrame(directMsg2, link: .central(lateDirectLink))
        ble._test_fenceEngine()
        #expect(!ble._test_isNoiseAuthenticatedCentral(directLink, for: remotePeerID))
        #expect(!ble._test_isNoiseAuthenticatedCentral(lateDirectLink, for: remotePeerID))

        // A follow-up verified direct announce on `directLink` must NOT tear down
        // the freshly established session.
        let handshakesBeforeAnnounce = outbound.count(ofType: .noiseHandshake)
        let payload = try #require(announcement.encode())
        let unsignedAnnounce = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: tsMs + 72,
            payload: payload,
            signature: nil,
            ttl: 7
        )
        let signedAnnounce = try #require(remoteNoise.signPacket(unsignedAnnounce))
        ble._test_ingestFrame(signedAnnounce, link: .central(directLink))
        ble._test_fenceEngine()

        let toreDown = await TestHelpers.waitUntil(
            { !ble.canDeliverSecurely(to: remotePeerID) },
            timeout: TestConstants.negativeWaitWindow
        )
        #expect(!toreDown)
        #expect(ble.canDeliverSecurely(to: remotePeerID))
        #expect(outbound.count(ofType: .noiseHandshake) == handshakesBeforeAnnounce)

        // The first message that decrypts proves the link that delivered it.
        // A repeat of that message proves no other link.
        let freshMessage = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: senderData,
            recipientID: recipientData,
            timestamp: tsMs + 73,
            payload: try remoteNoise.encrypt(
                try #require(BLENoisePayloadFactory.privateMessage(content: "hi", messageID: "fresh")),
                for: ble.myPeerID
            ),
            signature: nil,
            ttl: 7
        )
        ble._test_ingestFrame(freshMessage, link: .central(directLink))
        ble._test_fenceEngine()
        ble.onEngine { ble.engine.ingressLinks.removeAll() }
        ble._test_ingestFrame(freshMessage, link: .central(lateDirectLink))
        ble._test_fenceEngine()
        #expect(ble._test_isNoiseAuthenticatedCentral(directLink, for: remotePeerID))
        #expect(!ble._test_isNoiseAuthenticatedCentral(lateDirectLink, for: remotePeerID))
    }

    /// A message can overtake handshake message 3. It is decrypted later, and
    /// it must then prove the link that delivered it.
    @Test
    func earlyMessageProvesItsLinkAfterARelayedHandshake() async throws {
        let ble = makeService()
        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record
        let relayPeerID = PeerID(str: "1122334455667788")
        let relayLink = "central-relay"
        let directLink = "central-direct-peer"

        let remoteNoise = makeNoiseService()
        let remotePeerID = PeerID(publicKey: remoteNoise.getStaticPublicKeyData())
        let senderData = try #require(Data(hexString: remotePeerID.id))
        let recipientData = try #require(Data(hexString: ble.myPeerID.id))
        let tsMs = UInt64(Date().timeIntervalSince1970 * 1000)
        func packet(_ type: MessageType, _ payload: Data, offset: UInt64, ttl: UInt8 = 7) -> BitchatPacket {
            BitchatPacket(
                type: type.rawValue,
                senderID: senderData,
                recipientID: recipientData,
                timestamp: tsMs + offset,
                payload: payload,
                signature: nil,
                ttl: ttl
            )
        }

        ble._test_seedConnectedPeer(relayPeerID, nickname: "relay")
        ble._test_bindCentral(relayLink, to: relayPeerID)
        ble._test_seedConnectedPeer(remotePeerID, nickname: "peer")
        ble._test_bindCentral(directLink, to: remotePeerID)

        let message1 = try remoteNoise.initiateHandshake(with: ble.myPeerID)
        ble._test_ingestFrame(packet(.noiseHandshake, message1, offset: 0), link: .central(directLink))
        await ble._test_drainNoiseMessagePipeline()
        let message2 = try #require(
            outbound.snapshot().last { $0.type == MessageType.noiseHandshake.rawValue }
        )
        let message3 = try #require(
            try remoteNoise.processHandshakeMessage(from: ble.myPeerID, message: message2.payload)
        )

        let earlyMessage = try remoteNoise.encrypt(
            try #require(BLENoisePayloadFactory.privateMessage(content: "hi", messageID: "early")),
            for: ble.myPeerID
        )
        ble._test_ingestFrame(packet(.noiseEncrypted, earlyMessage, offset: 2), link: .central(directLink))
        await ble._test_drainNoiseMessagePipeline()
        #expect(!ble._test_isNoiseAuthenticatedCentral(directLink, for: remotePeerID))

        ble.onEngine {
            ble._test_ingestFrame(
                packet(.noiseHandshake, message3, offset: 1, ttl: 6),
                link: .central(relayLink)
            )
            ble._test_ingestFrame(packet(.noiseHandshake, message3, offset: 1), link: .central(directLink))
        }
        #expect(await TestHelpers.waitUntil(
            { ble._test_isNoiseAuthenticatedCentral(directLink, for: remotePeerID) },
            timeout: TestConstants.settleTimeout
        ))
        #expect(!ble._test_isNoiseAuthenticatedCentral(relayLink, for: remotePeerID))
    }

    @Test
    func repeatedHandshakeDoesNotProveAForeignLink() async throws {
        let ble = makeService()
        let outbound = OutboundPacketTap()
        ble._test_onOutboundPacket = outbound.record
        let peerLink = "central-peer"
        let foreignLink = "central-foreign"

        let remoteNoise = makeNoiseService()
        let announcement = AnnouncementPacket(
            nickname: "peer",
            noisePublicKey: remoteNoise.getStaticPublicKeyData(),
            signingPublicKey: remoteNoise.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let remotePeerID = PeerID(publicKey: announcement.noisePublicKey)
        let senderData = try #require(Data(hexString: remotePeerID.id))
        let tsMs = UInt64(Date().timeIntervalSince1970 * 1000)

        // The foreign link repeats the peer's announce, which binds it.
        let announcePayload = try #require(announcement.encode())
        let announce = try #require(remoteNoise.signPacket(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: tsMs,
            payload: announcePayload,
            signature: nil,
            ttl: 7
        )))
        for link in [peerLink, foreignLink] {
            ble._test_ingestFrame(announce, link: .central(link))
            ble._test_fenceEngine()
            try #require(ble._test_centralBinding(link) == remotePeerID)
        }

        // The peer completes the handshake on its own link.
        let message1 = try ble._test_noiseInitiateHandshake(with: remotePeerID)
        let message2 = try #require(
            try remoteNoise.processHandshakeMessage(from: ble.myPeerID, message: message1)
        )
        let handshake = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: senderData,
            recipientID: try #require(Data(hexString: ble.myPeerID.id)),
            timestamp: tsMs + 5,
            payload: message2,
            signature: nil,
            ttl: 7
        )
        ble._test_ingestFrame(handshake, link: .central(peerLink))
        ble._test_fenceEngine()
        #expect(ble._test_isNoiseAuthenticatedCentral(peerLink, for: remotePeerID))

        ble._test_ingestFrame(handshake, link: .central(foreignLink))
        ble._test_fenceEngine()
        #expect(!ble._test_isNoiseAuthenticatedCentral(foreignLink, for: remotePeerID))

        // Once the peer leaves, no mail for it may go to the foreign link.
        ble.emitLinkEvent(.centralLinkEnded(centralUUID: peerLink))
        ble._test_fenceEngine()
        let envelope = CourierEnvelope(
            recipientTag: CourierEnvelope.recipientTag(
                noiseStaticKey: announcement.noisePublicKey,
                epochDay: CourierEnvelope.epochDay(for: Date())
            ),
            expiry: UInt64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000),
            ciphertext: Data(repeating: 0xA5, count: 128)
        )
        #expect(!ble.deliverBridgedEnvelope(envelope, to: remotePeerID))
        #expect(outbound.count(ofType: .courierEnvelope) == 0)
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

    @Test
    func full64HexNoiseSessionQueriesAndTriggerReuseEstablished16HexSession() async throws {
        let alice = makeService()
        let bob = makeService()
        let bobShortID = bob.myPeerID
        let bobFull64Hex = PeerID(hexData: bob.noiseStaticPublicKeyData())
        let expectedShortRecipientData = Data(hexString: bobShortID.id)

        // Establish a Noise session under the 16-hex wire ID (as BLE discovery does).
        let msg1 = try alice._test_noiseInitiateHandshake(with: bobShortID)
        let msg2 = try #require(
            try bob._test_noiseProcessHandshakeMessage(from: alice.myPeerID, message: msg1)
        )
        let msg3 = try #require(
            try alice._test_noiseProcessHandshakeMessage(from: bobShortID, message: msg2)
        )
        _ = try bob._test_noiseProcessHandshakeMessage(from: alice.myPeerID, message: msg3)
        await alice._test_drainAllPipelines()

        let outbound = OutboundPacketTap()
        alice._test_onOutboundPacket = outbound.record

        // Opening a 64-hex private chat queries state/key and triggers handshake if not established.
        let initialFullState = alice.getNoiseSessionState(for: bobFull64Hex)
        if case .established = initialFullState {
            // Expected
        } else {
            Issue.record("Expected established state for 64-hex alias, got \(initialFullState)")
        }
        #expect(alice.noiseSessionPublicKeyData(for: bobFull64Hex) == bob.noiseStaticPublicKeyData())

        alice.triggerHandshake(with: bobFull64Hex)
        alice.engine.initiateNoiseHandshake(with: bobFull64Hex)
        await alice._test_drainAllPipelines()

        // Must NOT fire a duplicate Message 1 or disturb the established session.
        #expect(outbound.count(ofType: .noiseHandshake) == 0)
        if case .established = alice.getNoiseSessionState(for: bobShortID) {
            // Expected
        } else {
            Issue.record("Expected established state for 16-hex short ID after 64-hex trigger")
        }
        if case .established = alice.getNoiseSessionState(for: bobFull64Hex) {
            // Expected
        } else {
            Issue.record("Expected established state for 64-hex alias after 64-hex trigger")
        }

        // Live PTT voice frames addressed by 64-hex must reuse the 16-hex session
        // and emit an 8-byte short wire recipient ID.
        alice.sendVoiceFrame(Data("ptt-burst".utf8), to: bobFull64Hex)
        await alice._test_drainAllPipelines()
        let encryptedPackets = outbound.snapshot().filter { $0.type == MessageType.noiseEncrypted.rawValue }
        #expect(encryptedPackets.count == 1)
        #expect(encryptedPackets.first?.recipientID == expectedShortRecipientData)

        // When no session exists, triggering a handshake via 64-hex still emits an
        // 8-byte short wire recipient ID (not a 32-byte key).
        let carol = makeService()
        let carolFull64Hex = PeerID(hexData: carol.noiseStaticPublicKeyData())
        alice.triggerHandshake(with: carolFull64Hex)
        await alice._test_drainAllPipelines()
        let handshakePackets = outbound.snapshot().filter { $0.type == MessageType.noiseHandshake.rawValue }
        #expect(handshakePackets.count == 1)
        #expect(handshakePackets.first?.recipientID == Data(hexString: carol.myPeerID.id))
    }

    @Test
    func noiseAuthenticationRepairsPreferredPeripheralStolenByPreHandshakeDuplicate() async throws {
        let ble = makeService()
        let now = Date()
        ble._test_connectedPeripheralSnapshot = { uuid in
            switch uuid {
            case "periph-1":
                return (isWritable: true, lastConnectedAt: now.addingTimeInterval(-20))
            case "periph-2":
                return (isWritable: true, lastConnectedAt: now)
            default:
                return nil
            }
        }

        let remoteNoise = makeNoiseService()
        let announcement = AnnouncementPacket(
            nickname: "peer",
            noisePublicKey: remoteNoise.getStaticPublicKeyData(),
            signingPublicKey: remoteNoise.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let remotePeerID = PeerID(publicKey: announcement.noisePublicKey)
        let senderData = try #require(Data(hexString: remotePeerID.id))
        let recipientData = try #require(Data(hexString: ble.myPeerID.id))
        let tsMs = UInt64(now.timeIntervalSince1970 * 1000)
        let announcePayload = try #require(announcement.encode())
        let directAnnounce = try #require(remoteNoise.signPacket(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: tsMs,
            payload: announcePayload,
            signature: nil,
            ttl: 7
        )))

        // Both peripheral links deliver the same pre-handshake direct announce:
        // copy 2 binds via the duplicate-announce shortcut and steals `preferredPeripheral`.
        ble._test_ingestFrame(directAnnounce, link: .peripheral("periph-1"))
        ble._test_ingestFrame(directAnnounce, link: .peripheral("periph-2"))
        ble._test_fenceEngine()
        #expect(ble.onEngine { ble.engine.linkBindings.preferredPeripheralUUID(for: remotePeerID) } == "periph-2")

        // Noise XX completes on `periph-1` alone; `preferredPeripheral` must
        // move back onto `periph-1` immediately without waiting for a later announce.
        let message1 = try ble._test_noiseInitiateHandshake(with: remotePeerID)
        let message2 = try #require(
            try remoteNoise.processHandshakeMessage(from: ble.myPeerID, message: message1)
        )
        let handshakeMsg2 = BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: senderData,
            recipientID: recipientData,
            timestamp: tsMs + 10,
            payload: message2,
            signature: nil,
            ttl: 7
        )
        ble._test_ingestFrame(handshakeMsg2, link: .peripheral("periph-1"))
        await ble._test_drainAllPipelines()

        #expect(ble.onEngine { ble.engine.linkAuth.isAuthenticated(.peripheral("periph-1"), for: remotePeerID) })
        #expect(!ble.onEngine { ble.engine.linkAuth.isAuthenticated(.peripheral("periph-2"), for: remotePeerID) })
        #expect(ble.onEngine { ble.engine.linkBindings.preferredPeripheralUUID(for: remotePeerID) } == "periph-1")
    }

    @Test
    func rejectedUnboundPeripheralDuplicateCancelsWithCooldownAndLiftsWhenSurvivorDrops() async throws {
        let ble = makeService()
        let now = Date()
        let connectedPeripherals = ConnectedPeripheralSet([
            "periph-auth",
            "periph-dup-cached",
            "periph-dup-fresh",
            "periph-honest-relay",
            "periph-bad-sig"
        ])
        ble._test_connectedPeripheralSnapshot = { uuid in
            connectedPeripherals.contains(uuid) ? (isWritable: true, lastConnectedAt: now) : nil
        }

        // Keep a second unrelated mesh peer connected so global `connectedCount` stays >= 1.
        let otherPeerID = PeerID(str: "1122334455667788")
        ble._test_seedConnectedPeer(otherPeerID, nickname: "neighbor")
        ble._test_bindCentral("central-neighbor", to: otherPeerID)

        let remoteNoise = makeNoiseService()
        let announcement = AnnouncementPacket(
            nickname: "peer",
            noisePublicKey: remoteNoise.getStaticPublicKeyData(),
            signingPublicKey: remoteNoise.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let remotePeerID = PeerID(publicKey: announcement.noisePublicKey)
        let senderData = try #require(Data(hexString: remotePeerID.id))
        let recipientData = try #require(Data(hexString: ble.myPeerID.id))
        let tsMs = UInt64(now.timeIntervalSince1970 * 1000)
        let announcePayload = try #require(announcement.encode())

        let initialAnnounce = try #require(remoteNoise.signPacket(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: tsMs,
            payload: announcePayload,
            signature: nil,
            ttl: 7
        )))
        ble._test_ingestFrame(initialAnnounce, link: .peripheral("periph-auth"))
        ble._test_fenceEngine()

        let message1 = try ble._test_noiseInitiateHandshake(with: remotePeerID)
        let message2 = try #require(
            try remoteNoise.processHandshakeMessage(from: ble.myPeerID, message: message1)
        )
        ble._test_ingestFrame(BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: senderData,
            recipientID: recipientData,
            timestamp: tsMs + 10,
            payload: message2,
            signature: nil,
            ttl: 7
        ), link: .peripheral("periph-auth"))
        await ble._test_drainAllPipelines()
        try #require(ble.onEngine { ble.engine.linkAuth.isAuthenticated(.peripheral("periph-auth"), for: remotePeerID) })

        // 1. Back-to-back duplicate copy of a fresh post-auth direct announce on an
        // unbound duplicate peripheral (avoids crossing the 3s ingress TTL under heavy CI load):
        // refused bind AND retired into redundant-link cooldown.
        let postAuthAnnounce = try #require(remoteNoise.signPacket(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: tsMs + 100,
            payload: announcePayload,
            signature: nil,
            ttl: 7
        )))
        ble._test_ingestFrame(postAuthAnnounce, link: .peripheral("periph-auth"))
        ble._test_ingestFrame(postAuthAnnounce, link: .peripheral("periph-dup-cached"))
        await ble._test_drainAllPipelines()
        #expect(ble.onEngine { ble.engine.linkBindings.peer(forPeripheralID: "periph-dup-cached") } == nil)
        #expect(ble.bleQueue.sync { ble.linkLayer.radio.isInRedundantLinkCooldown(peripheralID: "periph-dup-cached") })

        // 2. Fresh verified direct announce (e.g. reconnected rotated BLE address or replay):
        // refused bind AND retired into redundant-link cooldown.
        let freshDirectAnnounce = try #require(remoteNoise.signPacket(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: tsMs + 200,
            payload: announcePayload,
            signature: nil,
            ttl: 7
        )))
        ble._test_ingestFrame(freshDirectAnnounce, link: .peripheral("periph-dup-fresh"))
        await ble._test_drainAllPipelines()
        #expect(ble.onEngine { ble.engine.linkBindings.peer(forPeripheralID: "periph-dup-fresh") } == nil)
        #expect(ble.onEngine { ble.engine.linkBindings.preferredPeripheralUUID(for: remotePeerID) } == "periph-auth")
        #expect(ble.bleQueue.sync { ble.linkLayer.radio.isInRedundantLinkCooldown(peripheralID: "periph-dup-fresh") })

        // 3. Relayed announce (TTL < messageTTL) and unverified direct announce on
        // honest unbound neighbors must never retire those connections.
        var relayedAnnounce = try #require(remoteNoise.signPacket(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: tsMs + 400,
            payload: announcePayload,
            signature: nil,
            ttl: 7
        )))
        relayedAnnounce.ttl = 6
        let unverifiedDirectAnnounce = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: tsMs + 500,
            payload: announcePayload,
            signature: Data(repeating: 0xAA, count: 64),
            ttl: 7
        )
        ble._test_ingestFrame(relayedAnnounce, link: .peripheral("periph-honest-relay"))
        ble._test_ingestFrame(unverifiedDirectAnnounce, link: .peripheral("periph-bad-sig"))
        await ble._test_drainAllPipelines()
        #expect(!ble.bleQueue.sync { ble.linkLayer.radio.isInRedundantLinkCooldown(peripheralID: "periph-honest-relay") })
        #expect(!ble.bleQueue.sync { ble.linkLayer.radio.isInRedundantLinkCooldown(peripheralID: "periph-bad-sig") })

        // 4. When `periph-auth` finally disconnects (e.g. BLE supervision timeout) while
        // other mesh peers remain connected, `remotePeerID`'s retired duplicate cooldowns lift immediately.
        connectedPeripherals.remove("periph-auth")
        ble.emitLinkEvent(.peripheralLinkEnded(peripheralID: "periph-auth", runPeerBookkeeping: true))
        await ble._test_drainAllPipelines()
        #expect(!ble.bleQueue.sync { ble.linkLayer.radio.isInRedundantLinkCooldown(peripheralID: "periph-dup-cached") })
        #expect(!ble.bleQueue.sync { ble.linkLayer.radio.isInRedundantLinkCooldown(peripheralID: "periph-dup-fresh") })
    }

    @Test
    func unboundPeripheralAnnounceBindsWhenAuthenticatedSurvivorAlreadyPhysicallyDisconnected() async throws {
        let ble = makeService()
        let now = Date()
        let connectedPeripherals = ConnectedPeripheralSet(["periph-old", "periph-replacement"])
        ble._test_connectedPeripheralSnapshot = { uuid in
            connectedPeripherals.contains(uuid) ? (isWritable: true, lastConnectedAt: now) : nil
        }

        let remoteNoise = makeNoiseService()
        let announcement = AnnouncementPacket(
            nickname: "peer",
            noisePublicKey: remoteNoise.getStaticPublicKeyData(),
            signingPublicKey: remoteNoise.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let remotePeerID = PeerID(publicKey: announcement.noisePublicKey)
        let senderData = try #require(Data(hexString: remotePeerID.id))
        let recipientData = try #require(Data(hexString: ble.myPeerID.id))
        let tsMs = UInt64(now.timeIntervalSince1970 * 1000)
        let announcePayload = try #require(announcement.encode())

        let firstAnnounce = try #require(remoteNoise.signPacket(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: tsMs,
            payload: announcePayload,
            signature: nil,
            ttl: 7
        )))
        ble._test_ingestFrame(firstAnnounce, link: .peripheral("periph-old"))
        ble._test_fenceEngine()

        let message1 = try ble._test_noiseInitiateHandshake(with: remotePeerID)
        let message2 = try #require(
            try remoteNoise.processHandshakeMessage(from: ble.myPeerID, message: message1)
        )
        ble._test_ingestFrame(BitchatPacket(
            type: MessageType.noiseHandshake.rawValue,
            senderID: senderData,
            recipientID: recipientData,
            timestamp: tsMs + 10,
            payload: message2,
            signature: nil,
            ttl: 7
        ), link: .peripheral("periph-old"))
        await ble._test_drainAllPipelines()
        try #require(ble.onEngine { ble.engine.linkAuth.isAuthenticated(.peripheral("periph-old"), for: remotePeerID) })

        // `didDisconnectPeripheral` removes `periph-old` from the physical store on `bleQueue`
        // before `.peripheralLinkEnded` runs on `engine`, while `periph-replacement`'s announce arrives first.
        connectedPeripherals.remove("periph-old")
        let replacementAnnounce = try #require(remoteNoise.signPacket(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: tsMs + 100,
            payload: announcePayload,
            signature: nil,
            ttl: 7
        )))
        ble._test_ingestFrame(replacementAnnounce, link: .peripheral("periph-replacement"))
        ble.emitLinkEvent(.peripheralLinkEnded(peripheralID: "periph-old", runPeerBookkeeping: true))
        await ble._test_drainAllPipelines()

        #expect(ble.onEngine { ble.engine.linkBindings.peer(forPeripheralID: "periph-replacement") } == remotePeerID)
        #expect(ble.onEngine { ble.engine.linkBindings.preferredPeripheralUUID(for: remotePeerID) } == "periph-replacement")
        #expect(!ble.bleQueue.sync { ble.linkLayer.radio.isInRedundantLinkCooldown(peripheralID: "periph-replacement") })
    }

    /// The survivor can drop after the engine refuses the duplicate and before
    /// the link layer cancels it. The duplicate is then the only link left.
    @Test(arguments: [true, false])
    func refusedDuplicateIsCancelledOnlyWhileTheSurvivorIsStillConnected(survivorStays: Bool) throws {
        let ble = makeService()
        let now = Date()
        let connectedPeripherals = ConnectedPeripheralSet(["periph-old", "periph-replacement"])
        ble._test_connectedPeripheralSnapshot = { uuid in
            connectedPeripherals.contains(uuid) ? (isWritable: true, lastConnectedAt: now) : nil
        }

        let remoteNoise = makeNoiseService()
        let announcement = AnnouncementPacket(
            nickname: "peer",
            noisePublicKey: remoteNoise.getStaticPublicKeyData(),
            signingPublicKey: remoteNoise.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        let remotePeerID = PeerID(publicKey: announcement.noisePublicKey)
        let senderData = try #require(Data(hexString: remotePeerID.id))
        let announcePayload = try #require(announcement.encode())
        let announce = try #require(remoteNoise.signPacket(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: UInt64(now.timeIntervalSince1970 * 1000),
            payload: announcePayload,
            signature: nil,
            ttl: 7
        )))

        let effects = ble.onEngine {
            ble.engine.linkBindings.bindPeripheral("periph-old", to: remotePeerID)
            ble.engine.linkAuth.markAuthenticated(.peripheral("periph-old"), owner: remotePeerID)
            return ble.handleLinkEvent(.frameDecoded(
                announce,
                link: .peripheral("periph-replacement"),
                linkDescription: "test"
            ))
        }
        #expect(ble._test_linkBinding(.peripheral("periph-replacement")) == nil)

        if !survivorStays {
            connectedPeripherals.remove("periph-old")
        }
        ble.linkLayer.apply(effects)

        let isCancelled = ble.bleQueue.sync {
            ble.linkLayer.radio.isInRedundantLinkCooldown(peripheralID: "periph-replacement")
        }
        #expect(isCancelled == survivorStays)
    }
}

private final class ConnectedPeripheralSet: @unchecked Sendable {
    private let lock = NSLock()
    private var uuids: Set<String>

    init(_ uuids: Set<String>) {
        self.uuids = uuids
    }

    func contains(_ uuid: String) -> Bool {
        lock.withLock { uuids.contains(uuid) }
    }

    func remove(_ uuid: String) {
        _ = lock.withLock { uuids.remove(uuid) }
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

/// Collects the decrypted Noise payloads the service hands to its delegate.
private final class NoisePayloadCaptureDelegate: TransportEventDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var payloads: [Data] = []

    @MainActor
    func didReceiveTransportEvent(_ event: TransportEvent) {
        guard case let .noisePayloadReceived(_, _, payload, _) = event else { return }
        lock.withLock { payloads.append(payload) }
    }

    func contains(_ payload: Data) -> Bool {
        lock.withLock { payloads.contains(payload) }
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
