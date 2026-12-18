import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// Deterministic multi-node mesh tests over the real engine (no
/// CoreBluetooth, no wall-clock waits): announces bind simulated links,
/// signatures verify, Noise sessions establish, and rotation rebinds run
/// the same engine slots a radio would drive. See SimulatedMesh for the
/// fidelity boundary.
@Suite(.serialized)
struct SimulatedMeshTests {
    @Test
    func announceExchangeBindsLinksAndConnectsPeers() {
        let mesh = SimulatedMesh()
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        mesh.connect(0, 1)

        mesh.announceAll()

        // Verified direct announces bind each directed edge to the sender.
        #expect(b.service._test_centralBinding(mesh.linkUUID(from: 0, at: 1)) == a.service.myPeerID)
        #expect(a.service._test_centralBinding(mesh.linkUUID(from: 1, at: 0)) == b.service.myPeerID)
        // Verified announces register connected peers on both sides.
        #expect(a.service.getConnectedPeers().contains(b.service.myPeerID))
        #expect(b.service.getConnectedPeers().contains(a.service.myPeerID))
    }

    @Test
    func unverifiedDirectAnnounceNeverBindsUnboundLink() {
        let mesh = SimulatedMesh()
        let alice = mesh.addNode(nickname: "alice")
        let bob = mesh.addNode(nickname: "bob")
        mesh.connect(0, 1)
        mesh.announceAll()

        let bobPeerID = bob.service.myPeerID
        let bobLink = BLEIngressLinkID.central(mesh.linkUUID(from: 1, at: 0))
        #expect(alice.service._test_linkBinding(bobLink) == bobPeerID)

        // An unannounced attacker opens a fresh unbound link and sends an
        // unsigned / bad-signature TTL=7 announce claiming Bob's senderID.
        let attackerLinkUUID = "SIM-ATTACKER-UNBOUND"
        let attackerLink = BLEIngressLinkID.central(attackerLinkUUID)
        let unsignedSpoof = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: Data(hexString: bobPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data("not-a-valid-announce".utf8),
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )
        alice.service._test_ingestFrame(unsignedSpoof, link: attackerLink)
        mesh.pump()
        #expect(alice.service._test_linkBinding(attackerLink) == nil)

        // Even a well-formed AnnouncementPacket claiming Bob's Noise key but
        // signed with an attacker's Ed25519 key must be rejected and leave the
        // attacker's link unbound (cannot hijack Bob's traffic).
        let attackerNoise = NoiseEncryptionService(keychain: MockKeychain())
        let forgedAnnouncement = AnnouncementPacket(
            nickname: "bob",
            noisePublicKey: bob.service.noiseStaticPublicKeyData(),
            signingPublicKey: attackerNoise.getSigningPublicKeyData(),
            directNeighbors: nil
        )
        if let encoded = forgedAnnouncement.encode() {
            let forgedUnsigned = BitchatPacket(
                type: MessageType.announce.rawValue,
                senderID: Data(hexString: bobPeerID.id) ?? Data(),
                recipientID: nil,
                timestamp: UInt64(Date().timeIntervalSince1970 * 1000) + 1,
                payload: encoded,
                signature: nil,
                ttl: TransportConfig.messageTTLDefault
            )
            if let forgedSigned = attackerNoise.signPacket(forgedUnsigned) {
                alice.service._test_ingestFrame(forgedSigned, link: attackerLink)
                mesh.pump()
            }
        }
        #expect(alice.service._test_linkBinding(attackerLink) == nil)
        #expect(alice.service._test_linkBinding(bobLink) == bobPeerID)
    }

    @Test
    func noiseSessionEstablishesEndToEnd() {
        let mesh = SimulatedMesh()
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        mesh.connect(0, 1)

        mesh.announceAll()
        // Handshake initiation and any deferred retries ride engine
        // timers; settle until both directions hold (normally 1 round).
        mesh.settleUntil {
            a.service.canDeliverSecurely(to: b.service.myPeerID)
                && b.service.canDeliverSecurely(to: a.service.myPeerID)
        }

        #expect(a.service.canDeliverSecurely(to: b.service.myPeerID))
        #expect(b.service.canDeliverSecurely(to: a.service.myPeerID))
    }

    @Test
    func publicMessageRelaysAcrossLineTopologyWithinTTLBudget() async {
        let mesh = SimulatedMesh()
        let a = mesh.addNode(nickname: "alice")
        _ = mesh.addNode(nickname: "bob")
        let c = mesh.addNode(nickname: "carol")
        mesh.connect(0, 1)
        mesh.connect(1, 2)

        mesh.announceAll()
        // Discovery is not quiet after one advance: every first-seen peer
        // schedules an afterglow re-announce at a RANDOM 0.3–0.6s delay
        // (BLEAnnounceHandler), and each of those can cascade another relay
        // round. Whether that traffic lands before or after a one-shot
        // baseline snapshot depends on the draw — the budget assertion below
        // flaked on CI at 14 and 18 frames for exactly that reason. Advance
        // until the mesh goes a full window with no new frames, so the
        // baseline only ever measures the message under test.
        var settled = mesh.deliveredFrameCount
        for _ in 0..<20 {
            mesh.advanceTime(by: 2)
            let now = mesh.deliveredFrameCount
            if now == settled { break }
            settled = now
        }
        let baselineMessageFrames = mesh.deliveredFrameCount(ofType: .message)

        let capture = TransportEventCapture()
        c.service.eventDelegate = capture
        a.service.sendMessage("hello line", mentions: [])
        mesh.pump()
        // Relay jitter defers B's forward; release it (twice: the relay's
        // own broadcast may schedule follow-on work).
        mesh.advanceTime(by: 2)
        mesh.advanceTime(by: 2)

        let arrived = await capture.drainedPublicMessageCount(content: "hello line") == 1
        #expect(arrived)
        // Storm bound: a single public message across one relay hop must
        // not multiply into more than a handful of message frames. Measuring
        // `.message` frames specifically prevents unrelated periodic announce
        // or sync timers from flaking the bound on slow runners.
        #expect(mesh.deliveredFrameCount(ofType: .message) - baselineMessageFrames <= 12)
    }

    @Test
    func duplicateFloodIsDeliveredOnce() async {
        let mesh = SimulatedMesh()
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        mesh.connect(0, 1)
        mesh.announceAll()

        let capture = TransportEventCapture()
        b.service.eventDelegate = capture

        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: a.service.myPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data("flooded".utf8),
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )
        let signed = a.service.signPacketForBroadcast(packet)
        let link = BLEIngressLinkID.central(mesh.linkUUID(from: 0, at: 1))
        for _ in 0..<8 {
            b.service._test_ingestFrame(signed, link: link)
        }
        mesh.pump()
        mesh.advanceTime(by: 2)

        let deliveredOnce = await capture.drainedPublicMessageCount(content: "flooded") == 1
        #expect(deliveredOnce)
    }

    @Test
    func linkDropEventRetiresBindingAndReconnectHeals() {
        let mesh = SimulatedMesh()
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        mesh.connect(0, 1)
        mesh.announceAll()

        let bobLinkOnAlice = mesh.linkUUID(from: 1, at: 0)
        #expect(a.service._test_centralBinding(bobLinkOnAlice) == b.service.myPeerID)
        #expect(a.service.getConnectedPeers().contains(b.service.myPeerID))

        // The link layer reports the drop through the same port
        // CoreBluetooth's didUnsubscribe uses: identity retirement and
        // last-link peer bookkeeping are engine work.
        a.service.emitLinkEvent(.centralLinkEnded(centralUUID: bobLinkOnAlice))
        a.service._test_fenceEngine()

        #expect(a.service._test_centralBinding(bobLinkOnAlice) == nil)
        #expect(!a.service.getConnectedPeers().contains(b.service.myPeerID))

        // A fresh announce over the (re-established) link binds and
        // reconnects — the same heal path a real reconnection drives.
        // (The announce throttle runs on wall clock; model elapsed time.)
        b.service._test_resetAnnounceThrottle()
        mesh.forceAnnounce(from: 1)
        mesh.settleUntil {
            a.service.getConnectedPeers().contains(b.service.myPeerID)
        }
        #expect(a.service._test_centralBinding(bobLinkOnAlice) == b.service.myPeerID)
        #expect(a.service.getConnectedPeers().contains(b.service.myPeerID))
    }

    /// Issue #1538: with two live links to the same phone, a panic
    /// rotation used to heal only the link the verified announce arrived
    /// on. The second link kept its binding to
    /// the retired identity, which therefore stayed in the peer list as a
    /// ghost — and, worse, kept being refreshed by the *new* identity's
    /// traffic (a bound link attributes non-announce frames to its bound
    /// peer, so the dead ID looked alive for as long as the link lived).
    @Test
    func duplicateLinkPanicRotationLeavesNoGhostAndHealsBothLinks() {
        let mesh = SimulatedMesh()
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        mesh.connectDuplicateLinks(0, 1)
        mesh.announceAll()

        let centralLink = BLEIngressLinkID.central(mesh.linkUUID(from: 1, at: 0))
        let duplicateLink = BLEIngressLinkID.central(mesh.duplicateLinkUUID(from: 1, at: 0))
        let oldBobID = b.service.myPeerID
        // Both links bind to bob: the verified announce binds the link it
        // came in on, and its duplicate copy on the second link binds that
        // link through `verifiedDirectAnnounceOwners`.
        #expect(a.service._test_linkBinding(centralLink) == oldBobID)
        #expect(a.service._test_linkBinding(duplicateLink) == oldBobID)

        b.service.suspendForPanicReset()
        b.service.resetIdentityForPanic(currentNickname: "anon", restartServices: false)
        b.service.completePanicReset(restartServices: false)
        mesh.pump()
        let newBobID = b.service.myPeerID
        #expect(newBobID != oldBobID)

        // One verified direct announce must retire the old identity
        // outright — no ghost survives on the link it did not arrive on.
        mesh.forceAnnounce(from: 1)
        mesh.settleUntil { !a.service._test_knownPeerIDs().contains(oldBobID) }
        #expect(!a.service._test_knownPeerIDs().contains(oldBobID))
        #expect(a.service._test_linkBinding(centralLink) != oldBobID)
        #expect(a.service._test_linkBinding(duplicateLink) != oldBobID)

        // Both links converge onto the new identity as its announces land
        // (the released link binds through the ordinary unbound-link path,
        // so no containment rule has to be relaxed).
        for _ in 0..<4 {
            b.service._test_resetAnnounceThrottle()
            mesh.forceAnnounce(from: 1)
            mesh.advanceTime(by: 1)
        }
        #expect(a.service._test_linkBinding(centralLink) == newBobID)
        #expect(a.service._test_linkBinding(duplicateLink) == newBobID)
        #expect(a.service.getConnectedPeers() == [newBobID])
    }

    /// The #1401 containment rule, pinned against the attack the #1538 fix
    /// had to avoid re-opening: a captured verified direct announce replayed
    /// onto a link the attacker controls must NOT bind that link to the
    /// victim while the victim holds a live link of its own — and must not
    /// evict the victim either (the rotation release only runs after a
    /// rebind the containment actually permitted).
    @Test
    func replayedVerifiedAnnounceCannotStealALinkOrEvictTheVictim() {
        let mesh = SimulatedMesh()
        let alice = mesh.addNode(nickname: "alice")
        let bob = mesh.addNode(nickname: "bob")
        let mallory = mesh.addNode(nickname: "mallory")
        mesh.connect(0, 1)
        mesh.connect(0, 2)
        mesh.announceAll()

        let bobLink = BLEIngressLinkID.central(mesh.linkUUID(from: 1, at: 0))
        let malloryLink = BLEIngressLinkID.central(mesh.linkUUID(from: 2, at: 0))
        #expect(alice.service._test_linkBinding(bobLink) == bob.service.myPeerID)
        #expect(alice.service._test_linkBinding(malloryLink) == mallory.service.myPeerID)

        // Mallory captures a signed direct announce alice has NOT seen, so
        // duplicate suppression cannot mask the containment check: bob
        // announces while out of alice's range, and mallory replays it on
        // her own link. Directness is forgeable; the signature is real.
        mesh.silence(0, 1)
        bob.service._test_resetAnnounceThrottle()
        mesh.forceAnnounce(from: 1)
        let replay = mesh.emittedPackets(from: 1).last {
            $0.type == MessageType.announce.rawValue && $0.ttl == TransportConfig.messageTTLDefault
        }
        guard let replay else {
            Issue.record("bob emitted no direct announce to capture")
            return
        }
        alice.service._test_ingestFrame(replay, link: malloryLink)
        mesh.pump()
        mesh.advanceTime(by: 1)

        // The link is not stolen, and bob keeps both his binding and his
        // place in the peer list.
        #expect(alice.service._test_linkBinding(malloryLink) == mallory.service.myPeerID)
        #expect(alice.service._test_linkBinding(bobLink) == bob.service.myPeerID)
        #expect(alice.service._test_knownPeerIDs().contains(bob.service.myPeerID))
        #expect(alice.service.getConnectedPeers().contains(bob.service.myPeerID))

        // Positive control — proves the refusal above was the containment
        // rule and not duplicate suppression: once bob holds no live link,
        // the very same replayed announce on the very same link does take
        // effect. (Long-standing accepted residual: a stolen link carries
        // only Noise ciphertext, and the rebind retires the link's proof.)
        alice.service.emitLinkEvent(.centralLinkEnded(centralUUID: mesh.linkUUID(from: 1, at: 0)))
        alice.service._test_fenceEngine()
        bob.service._test_resetAnnounceThrottle()
        // Packet timestamps have 1 ms resolution; ensure the wall clock has
        // ticked past `replay.timestamp` so parallel CPU runs never emit a
        // duplicate-timestamp announce.
        while UInt64(Date().timeIntervalSince1970 * 1000) <= replay.timestamp {
            Thread.sleep(forTimeInterval: 0.001)
        }
        mesh.forceAnnounce(from: 1)
        let secondReplay = mesh.emittedPackets(from: 1).last {
            $0.type == MessageType.announce.rawValue && $0.ttl == TransportConfig.messageTTLDefault
        }
        #expect(secondReplay?.timestamp != replay.timestamp)
        if let secondReplay {
            alice.service._test_ingestFrame(secondReplay, link: malloryLink)
            mesh.pump()
            mesh.advanceTime(by: 1)
        }
        #expect(alice.service._test_linkBinding(malloryLink) == bob.service.myPeerID)
    }

    @Test
    func panicRotationRebindsSurvivorExactlyOnceAndStays() {
        let mesh = SimulatedMesh()
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        mesh.connect(0, 1)
        mesh.announceAll()
        mesh.advanceTime(by: 2)

        let oldBobID = b.service.myPeerID
        let bobLinkOnAlice = mesh.linkUUID(from: 1, at: 0)
        #expect(a.service._test_centralBinding(bobLinkOnAlice) == oldBobID)

        // Bob panics: the production sequence — suspend, rotate the whole
        // identity, commit — over the same simulated link.
        b.service.suspendForPanicReset()
        b.service.resetIdentityForPanic(currentNickname: "anon", restartServices: false)
        b.service.completePanicReset(restartServices: false)
        mesh.pump()
        let newBobID = b.service.myPeerID
        #expect(newBobID != oldBobID)

        // His first verified direct announce heals the stale binding in
        // one engine slot on the survivor.
        mesh.forceAnnounce(from: 1)
        mesh.advanceTime(by: 2)
        #expect(a.service._test_centralBinding(bobLinkOnAlice) == newBobID)

        // Containment: further announces (and the rebind cooldown) leave
        // the healed binding alone — no flip-flop back to the dead ID.
        // (Reset the wall-clock announce throttles so these actually send.)
        b.service._test_resetAnnounceThrottle()
        mesh.forceAnnounce(from: 1)
        a.service._test_resetAnnounceThrottle()
        mesh.forceAnnounce(from: 0)
        mesh.advanceTime(by: 2)
        #expect(a.service._test_centralBinding(bobLinkOnAlice) == newBobID)
        #expect(a.service.getConnectedPeers().contains(newBobID))
    }

    @Test
    func sourceRoutingActivatesFromVerifiedAnnouncesAndTraceComputesPath() throws {
        let mesh = SimulatedMesh()
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        let c = mesh.addNode(nickname: "carol")
        mesh.connect(0, 1)
        mesh.connect(1, 2)

        mesh.announceAll()
        mesh.advanceTime(by: 2)
        // Force a second announce round after every node has learned its direct
        // neighbors so both sides of each edge (A<->B and B<->C) advertise
        // mutual directNeighbors and capabilities TLVs.
        for node in [a, b, c] {
            node.service._test_resetAnnounceThrottle()
        }
        mesh.announceAll()
        mesh.advanceTime(by: 2)

        let tracePath = a.service.computeMeshPath(to: c.service.myPeerID)
        #expect(tracePath == [b.service.myPeerID])

        let sourceRoute = a.service.computeRoute(to: c.service.myPeerID)
        let bobRoutingData = try #require(b.service.myPeerID.routingData)
        #expect(sourceRoute == [bobRoutingData])
    }

    @Test
    func denseGraphBroadcastDuplicateFromDistinctPeerCancelsScheduledRelay() {
        let mesh = SimulatedMesh()
        let hub = mesh.addNode(nickname: "hub")
        let alice = mesh.addNode(nickname: "alice")
        let carol = mesh.addNode(nickname: "carol")
        _ = mesh.addNode(nickname: "dave")
        mesh.connect(0, 1)
        mesh.connect(0, 2)
        mesh.connect(0, 3)

        mesh.announceAll()
        mesh.advanceTime(by: 2)
        #expect(hub.service.getConnectedPeers().count == 3)

        // Silence hub's outbound forwarding during injection so we can deliver
        // a controlled pair of frames on Alice's and Carol's links before hub's
        // relay jitter timer fires.
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let msg1 = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: alice.service.myPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: nowMs,
            payload: Data("cancel-me".utf8),
            signature: nil,
            ttl: 5
        )
        let signedMsg1 = alice.service.signPacketForBroadcast(msg1)

        let aliceLinkOnHub = BLEIngressLinkID.central(mesh.linkUUID(from: 1, at: 0))
        let carolLinkOnHub = BLEIngressLinkID.central(mesh.linkUUID(from: 2, at: 0))

        hub.service._test_ingestFrame(signedMsg1, link: aliceLinkOnHub)
        mesh.pump()
        // Before hub's jitter timer expires, Carol delivers the same broadcast.
        hub.service._test_ingestFrame(signedMsg1, link: carolLinkOnHub)
        mesh.pump()
        mesh.advanceTime(by: 2)

        let afterDistinctDup = mesh.emittedPackets(from: 0).filter {
            $0.type == MessageType.message.rawValue && $0.payload == signedMsg1.payload
        }
        #expect(afterDistinctDup.count == 0)

        // Control: a duplicate arriving from the SAME peer (Alice) does not
        // cancel hub's scheduled relay.
        let msg2 = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: alice.service.myPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: nowMs + 1,
            payload: Data("keep-relaying".utf8),
            signature: nil,
            ttl: 5
        )
        let signedMsg2 = alice.service.signPacketForBroadcast(msg2)
        hub.service._test_ingestFrame(signedMsg2, link: aliceLinkOnHub)
        mesh.pump()
        hub.service._test_ingestFrame(signedMsg2, link: aliceLinkOnHub)
        mesh.pump()
        mesh.advanceTime(by: 2)

        let afterSamePeerDup = mesh.emittedPackets(from: 0).filter {
            $0.type == MessageType.message.rawValue && $0.payload == signedMsg2.payload
        }
        #expect(afterSamePeerDup.count == 1)
        _ = carol
    }

    @Test
    func fragmentedSyncReplyFromAnAuthorTwoHopsAwayIsDeliveredOnTheServingPeersLink() async throws {
        // Alice is two hops from Carol: Carol learns her key from a relayed
        // announce and holds a sync request only to Bob (her direct neighbor).
        // Bob serves Alice's older message as fragments on his bound link —
        // covering both directed sync replies (inner isRSR = true) and
        // gossip-replayed broadcast fragments (inner isRSR = false, outer isRSR = true).
        for (index, innerIsRSR) in [true, false].enumerated() {
            let mesh = SimulatedMesh()
            let alice = mesh.addNode(nickname: "alice")
            let bob = mesh.addNode(nickname: "bob")
            let carol = mesh.addNode(nickname: "carol")
            mesh.connect(0, 1)
            mesh.connect(1, 2)
            try Self.settleTwoHopDiscovery(mesh, author: alice, requester: carol)
            let bobLink = mesh.linkUUID(from: 1, at: 2)
            #expect(carol.service._test_centralBinding(bobLink) == bob.service.myPeerID)

            let capture = TransportEventCapture()
            carol.service.eventDelegate = capture
            let content = Self.longIncompressibleText(count: 1_200, seed: 0x9E37_79B9 &+ UInt32(index))
            let plan = try Self.syncReplyPlan(from: alice, content: content, servedTo: carol, innerIsRSR: innerIsRSR)

            carol.service._test_registerSyncRequest(to: bob.service.myPeerID)
            for var fragment in plan.fragmentPackets {
                fragment.ttl = 0
                fragment.isRSR = true
                carol.service._test_ingestFrame(fragment, link: .central(bobLink))
            }
            mesh.pump()
            await carol.service._test_drainFragmentPipeline()

            let delivered = await capture.drainedPublicMessageCount(content: content) == 1
            #expect(delivered)
        }
    }

    @Test
    func fragmentedTrainOnAnUnboundLinkIsJudgedByItsOwnSenderEvenWhenItNamesAnAskedPeer() async throws {
        // Same two-hop mesh, but the fragments arrive on an unbound link that
        // never announced, claiming Bob (whom Carol asked) as outer senderID
        // while carrying Alice's stale message inside. Both directed sync
        // replies (inner isRSR = true) and gossip-replayed broadcast fragments
        // (inner isRSR = false, outer isRSR = true) must be judged on Alice
        // (never asked) and dropped on the unbound link, while the exact same
        // crafted format succeeds when arriving over Bob's bound link.
        for (index, innerIsRSR) in [true, false].enumerated() {
            let mesh = SimulatedMesh()
            let alice = mesh.addNode(nickname: "alice")
            let bob = mesh.addNode(nickname: "bob")
            let carol = mesh.addNode(nickname: "carol")
            mesh.connect(0, 1)
            mesh.connect(1, 2)
            try Self.settleTwoHopDiscovery(mesh, author: alice, requester: carol)
            let bobLink = mesh.linkUUID(from: 1, at: 2)
            #expect(carol.service._test_centralBinding(bobLink) == bob.service.myPeerID)

            let capture = TransportEventCapture()
            carol.service.eventDelegate = capture
            let bobID = Data(hexString: bob.service.myPeerID.id) ?? Data()

            let unboundContent = Self.longIncompressibleText(count: 1_200, seed: 0x2545_F491 &+ UInt32(index))
            let unboundPlan = try Self.syncReplyPlan(from: alice, content: unboundContent, servedTo: carol, innerIsRSR: innerIsRSR)
            let craftedUnbound = unboundPlan.fragmentPackets.map { fragment in
                BitchatPacket(
                    type: fragment.type,
                    senderID: bobID,
                    recipientID: fragment.recipientID,
                    timestamp: fragment.timestamp,
                    payload: fragment.payload,
                    signature: nil,
                    ttl: 0,
                    version: fragment.version,
                    route: fragment.route,
                    isRSR: true
                )
            }

            carol.service._test_registerSyncRequest(to: bob.service.myPeerID)
            let silentLink = "SIM-NEVER-ANNOUNCED-LINK"
            #expect(carol.service._test_centralBinding(silentLink) == nil)
            for fragment in craftedUnbound {
                carol.service._test_ingestFrame(fragment, link: .central(silentLink))
            }
            mesh.pump()
            await carol.service._test_drainFragmentPipeline()

            let unboundDelivered = await capture.drainedPublicMessageCount(content: unboundContent)
            #expect(unboundDelivered == 0)

            // Positive control: the exact same crafted outer-bobID train format
            // passes ingress and delivers when arriving on Bob's bound link.
            let boundContent = Self.longIncompressibleText(count: 1_200, seed: 0x517C_C1B7 &+ UInt32(index))
            let boundPlan = try Self.syncReplyPlan(from: alice, content: boundContent, servedTo: carol, innerIsRSR: innerIsRSR)
            let craftedBound = boundPlan.fragmentPackets.map { fragment in
                BitchatPacket(
                    type: fragment.type,
                    senderID: bobID,
                    recipientID: fragment.recipientID,
                    timestamp: fragment.timestamp,
                    payload: fragment.payload,
                    signature: nil,
                    ttl: 0,
                    version: fragment.version,
                    route: fragment.route,
                    isRSR: true
                )
            }
            for fragment in craftedBound {
                carol.service._test_ingestFrame(fragment, link: .central(bobLink))
            }
            mesh.pump()
            await carol.service._test_drainFragmentPipeline()

            let boundDelivered = await capture.drainedPublicMessageCount(content: boundContent)
            #expect(boundDelivered == 1)
        }
    }

    @Test
    func nestedFragmentsOnABoundLinkAreDroppedAndSingleLayerFragmentedPingsStayPerLink() async throws {
        // Wrapping an unsigned directed ping in two fragment layers on a bound
        // link must be dropped before assembly (0 pongs), and single-layer
        // fragmented pings rotating their inner senderID must stay charged to
        // the bound physical link's response budget.
        let mesh = SimulatedMesh()
        let bob = mesh.addNode(nickname: "bob")
        let carol = mesh.addNode(nickname: "carol")
        mesh.connect(0, 1)
        mesh.announceAll()
        let bobLink = mesh.linkUUID(from: 0, at: 1)
        #expect(carol.service._test_centralBinding(bobLink) == bob.service.myPeerID)

        let bobID = try #require(Data(hexString: bob.service.myPeerID.id))
        let carolID = try #require(Data(hexString: carol.service.myPeerID.id))
        let budget = TransportConfig.meshPingInboundMaxPerLink
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        for i in 0..<(budget * 2) {
            let forgedSender = PeerID(str: String(format: "%016x", 0xA0_0000 + i))
            let forgedSenderID = try #require(Data(hexString: forgedSender.id))
            var nonce = Data(repeating: 0, count: MeshPingPayload.nonceLength)
            nonce[0] = UInt8(i)
            let pingPayload = try #require(MeshPingPayload(nonce: nonce, originTTL: 7))
            let ping = BitchatPacket(
                type: MessageType.ping.rawValue,
                senderID: forgedSenderID,
                recipientID: carolID,
                timestamp: nowMs,
                payload: pingPayload.encode(),
                signature: nil,
                ttl: 7
            )
            let innerFragment = try Self.singleFragment(
                wrapping: ping,
                fragmentID: Data([0x10, 0, 0, 0, 0, 0, 0, UInt8(i)]),
                senderID: forgedSenderID,
                recipientID: carolID,
                timestamp: nowMs
            )
            let outerFragment = try Self.singleFragment(
                wrapping: innerFragment,
                fragmentID: Data([0x20, 0, 0, 0, 0, 0, 0, UInt8(i)]),
                senderID: bobID,
                recipientID: carolID,
                timestamp: nowMs
            )
            carol.service._test_ingestFrame(outerFragment, link: .central(bobLink))
        }

        mesh.pump()
        await carol.service._test_drainAllPipelines()
        mesh.pump()

        let nestedPongCount = mesh.emittedPackets(from: 1).filter { $0.type == MessageType.pong.rawValue }.count
        #expect(nestedPongCount == 0)

        // Single-layer fragmented pings with rotated forged senders on the same
        // bound link must still share Bob's single per-link response budget.
        for i in 0..<(budget * 2) {
            let forgedSender = PeerID(str: String(format: "%016x", 0xB0_0000 + i))
            let forgedSenderID = try #require(Data(hexString: forgedSender.id))
            var nonce = Data(repeating: 0, count: MeshPingPayload.nonceLength)
            nonce[0] = UInt8(0x80 + i)
            let pingPayload = try #require(MeshPingPayload(nonce: nonce, originTTL: 7))
            let ping = BitchatPacket(
                type: MessageType.ping.rawValue,
                senderID: forgedSenderID,
                recipientID: carolID,
                timestamp: nowMs,
                payload: pingPayload.encode(),
                signature: nil,
                ttl: 7
            )
            let fragment = try Self.singleFragment(
                wrapping: ping,
                fragmentID: Data([0x30, 0, 0, 0, 0, 0, 0, UInt8(i)]),
                senderID: forgedSenderID,
                recipientID: carolID,
                timestamp: nowMs
            )
            carol.service._test_ingestFrame(fragment, link: .central(bobLink))
        }

        mesh.pump()
        await carol.service._test_drainAllPipelines()
        mesh.pump()

        let singleLayerPongCount = mesh.emittedPackets(from: 1).filter { $0.type == MessageType.pong.rawValue }.count
        #expect(singleLayerPongCount == budget)
    }

    @Test
    func prePlantedUnboundChunkZeroCannotBorrowBoundRSRFromHonestChunkOne() async throws {
        // Carol holds a sync request only to Bob, not Alice. Whether an
        // attacker on an unbound link pre-plants chunk 0 (carrying the first
        // half of Alice's stale signed message with a fresh outer timestamp,
        // isRSR = false) before Bob replays honest RSR chunk 0 + chunk 1, or
        // delivers chunk 0 after Bob's RSR chunk 1 arrives first out of order,
        // chunk 1 must not promote the unbound chunk 0 to Bob's RSR.
        for reverseOrder in [false, true] {
            let mesh = SimulatedMesh()
            let alice = mesh.addNode(nickname: "alice")
            let bob = mesh.addNode(nickname: "bob")
            let carol = mesh.addNode(nickname: "carol")
            mesh.connect(0, 1)
            mesh.connect(1, 2)
            try Self.settleTwoHopDiscovery(mesh, author: alice, requester: carol)
            let bobLink = mesh.linkUUID(from: 1, at: 2)
            #expect(carol.service._test_centralBinding(bobLink) == bob.service.myPeerID)

            let capture = TransportEventCapture()
            carol.service.eventDelegate = capture
            carol.service._test_registerSyncRequest(to: bob.service.myPeerID)

            let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
            let staleContent = reverseOrder ? "stale-smuggled-reverse-order" : "stale-smuggled-via-chunk-0"
            let staleOriginal = BitchatPacket(
                type: MessageType.message.rawValue,
                senderID: try #require(Data(hexString: alice.service.myPeerID.id)),
                recipientID: nil,
                timestamp: nowMs - 30 * 60 * 1000,
                payload: Data(staleContent.utf8),
                signature: nil,
                ttl: TransportConfig.messageTTLDefault
            )
            let staleSigned = alice.service.signPacketForBroadcast(staleOriginal)
            let staleBytes = try #require(staleSigned.toBinaryData(padding: false))
            let splitIndex = staleBytes.count / 2
            let staleChunk0 = Data(staleBytes.prefix(splitIndex))
            let staleChunk1 = Data(staleBytes.dropFirst(splitIndex))
            #expect(!staleChunk0.isEmpty && !staleChunk1.isEmpty)
            #expect(staleChunk0.count + staleChunk1.count == staleBytes.count)
            #expect(staleChunk0 + staleChunk1 == staleBytes)

            let streamSenderID = Data([0xDD, 0xAA, 0x00, 0x00, 0x00, 0x00, 0x00, reverseOrder ? 0x02 : 0x01])
            let fragmentID = Data([0x42, 0x42, 0x42, 0x42, 0x00, 0x00, 0x00, reverseOrder ? 0x02 : 0x01])
            func makeStreamFragment(index: UInt16, chunk: Data, timestamp: UInt64, isRSR: Bool) -> BitchatPacket {
                var payload = Data()
                payload.append(fragmentID)
                payload.append(contentsOf: [UInt8(index >> 8), UInt8(index & 0xFF), 0, 2, MessageType.message.rawValue])
                payload.append(chunk)
                return BitchatPacket(
                    type: MessageType.fragment.rawValue,
                    senderID: streamSenderID,
                    recipientID: nil,
                    timestamp: timestamp,
                    payload: payload,
                    signature: nil,
                    ttl: isRSR ? 0 : TransportConfig.messageTTLDefault,
                    isRSR: isRSR
                )
            }

            let silentLink = "SIM-UNBOUND-EVE-LINK"
            #expect(carol.service._test_centralBinding(silentLink) == nil)
            let forgedChunk0 = makeStreamFragment(index: 0, chunk: staleChunk0, timestamp: nowMs - 1_000, isRSR: false)
            let honestChunk0 = makeStreamFragment(index: 0, chunk: Data(repeating: 0xAA, count: 32), timestamp: nowMs - 30 * 60 * 1000, isRSR: true)
            let honestChunk1 = makeStreamFragment(index: 1, chunk: staleChunk1, timestamp: nowMs - 30 * 60 * 1000, isRSR: true)

            if reverseOrder {
                carol.service._test_ingestFrame(honestChunk1, link: .central(bobLink))
                carol.service._test_ingestFrame(forgedChunk0, link: .central(silentLink))
            } else {
                carol.service._test_ingestFrame(forgedChunk0, link: .central(silentLink))
                carol.service._test_ingestFrame(honestChunk0, link: .central(bobLink))
                carol.service._test_ingestFrame(honestChunk1, link: .central(bobLink))
            }

            mesh.pump()
            await carol.service._test_drainFragmentPipeline()

            let delivered = await capture.drainedPublicMessageCount(content: staleContent)
            #expect(delivered == 0)

            // Positive control: the exact same split staleBytes chunks
            // deliver when both chunks arrive bound-RSR over Bob's link.
            let controlFragmentID = Data([0x43, 0x43, 0x43, 0x43, 0x00, 0x00, 0x00, reverseOrder ? 0x02 : 0x01])
            func makeControlFragment(index: UInt16, chunk: Data) -> BitchatPacket {
                var payload = Data()
                payload.append(controlFragmentID)
                payload.append(contentsOf: [UInt8(index >> 8), UInt8(index & 0xFF), 0, 2, MessageType.message.rawValue])
                payload.append(chunk)
                return BitchatPacket(
                    type: MessageType.fragment.rawValue,
                    senderID: streamSenderID,
                    recipientID: nil,
                    timestamp: nowMs - 30 * 60 * 1000,
                    payload: payload,
                    signature: nil,
                    ttl: 0,
                    isRSR: true
                )
            }
            let controlChunk0 = makeControlFragment(index: 0, chunk: staleChunk0)
            let controlChunk1 = makeControlFragment(index: 1, chunk: staleChunk1)
            if reverseOrder {
                carol.service._test_ingestFrame(controlChunk1, link: .central(bobLink))
                carol.service._test_ingestFrame(controlChunk0, link: .central(bobLink))
            } else {
                carol.service._test_ingestFrame(controlChunk0, link: .central(bobLink))
                carol.service._test_ingestFrame(controlChunk1, link: .central(bobLink))
            }
            mesh.pump()
            await carol.service._test_drainFragmentPipeline()

            let controlDelivered = await capture.drainedPublicMessageCount(content: staleContent)
            #expect(controlDelivered == 1)
        }
    }

    @Test
    func oneByteBoundRSRChunkZeroCannotPromoteUnboundChunkOneSplice() async throws {
        // Carol holds a sync request only to Bob, not Alice. Even if Bob
        // delivers a 1-byte bound-RSR chunk 0 (`[0x01]`, the v1 version byte),
        // an attacker on an unbound link supplying chunk 1 (`staleBytes.dropFirst(1)`,
        // either non-RSR with a fresh outer timestamp or unbound RSR claiming
        // Bob as outer sender) in either arrival order must not borrow Bob's
        // RSR authorization.
        for (caseIndex, chunk1IsRSR) in [false, true].enumerated() {
            for reverseOrder in [false, true] {
                let mesh = SimulatedMesh()
                let alice = mesh.addNode(nickname: "alice")
                let bob = mesh.addNode(nickname: "bob")
                let carol = mesh.addNode(nickname: "carol")
                mesh.connect(0, 1)
                mesh.connect(1, 2)
                try Self.settleTwoHopDiscovery(mesh, author: alice, requester: carol)
                let bobLink = mesh.linkUUID(from: 1, at: 2)
                #expect(carol.service._test_centralBinding(bobLink) == bob.service.myPeerID)

                let capture = TransportEventCapture()
                carol.service.eventDelegate = capture
                carol.service._test_registerSyncRequest(to: bob.service.myPeerID)

                let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                let staleContent = "stale-one-byte-splice-\(caseIndex)-\(reverseOrder ? 1 : 0)"
                let staleOriginal = BitchatPacket(
                    type: MessageType.message.rawValue,
                    senderID: try #require(Data(hexString: alice.service.myPeerID.id)),
                    recipientID: nil,
                    timestamp: nowMs - 30 * 60 * 1000,
                    payload: Data(staleContent.utf8),
                    signature: nil,
                    ttl: TransportConfig.messageTTLDefault
                )
                let staleSigned = alice.service.signPacketForBroadcast(staleOriginal)
                let staleBytes = try #require(staleSigned.toBinaryData(padding: false))
                #expect(staleBytes.first == 0x01)

                let bobID = try #require(Data(hexString: bob.service.myPeerID.id))
                let idByte = UInt8(0x50 + caseIndex * 2 + (reverseOrder ? 1 : 0))
                let fragmentID = Data([0x51, 0x51, 0x51, 0x51, 0x00, 0x00, 0x00, idByte])
                func makeSpliceFragment(
                    fragmentID: Data,
                    index: UInt16,
                    chunk: Data,
                    timestamp: UInt64,
                    isRSR: Bool
                ) -> BitchatPacket {
                    var payload = Data()
                    payload.append(fragmentID)
                    payload.append(contentsOf: [UInt8(index >> 8), UInt8(index & 0xFF), 0, 2, MessageType.message.rawValue])
                    payload.append(chunk)
                    return BitchatPacket(
                        type: MessageType.fragment.rawValue,
                        senderID: bobID,
                        recipientID: nil,
                        timestamp: timestamp,
                        payload: payload,
                        signature: nil,
                        ttl: isRSR ? 0 : TransportConfig.messageTTLDefault,
                        isRSR: isRSR
                    )
                }

                let silentLink = "SIM-UNBOUND-SPLICE-LINK"
                #expect(carol.service._test_centralBinding(silentLink) == nil)
                let boundChunk0 = makeSpliceFragment(
                    fragmentID: fragmentID,
                    index: 0,
                    chunk: Data(staleBytes.prefix(1)),
                    timestamp: nowMs - 30 * 60 * 1000,
                    isRSR: true
                )
                let unboundChunk1 = makeSpliceFragment(
                    fragmentID: fragmentID,
                    index: 1,
                    chunk: Data(staleBytes.dropFirst(1)),
                    timestamp: chunk1IsRSR ? (nowMs - 30 * 60 * 1000) : (nowMs - 1_000),
                    isRSR: chunk1IsRSR
                )

                if reverseOrder {
                    carol.service._test_ingestFrame(unboundChunk1, link: .central(silentLink))
                    carol.service._test_ingestFrame(boundChunk0, link: .central(bobLink))
                } else {
                    carol.service._test_ingestFrame(boundChunk0, link: .central(bobLink))
                    carol.service._test_ingestFrame(unboundChunk1, link: .central(silentLink))
                }

                mesh.pump()
                await carol.service._test_drainFragmentPipeline()

                let delivered = await capture.drainedPublicMessageCount(content: staleContent)
                #expect(delivered == 0)

                // Positive control: the exact same 1-byte chunk 0 + tail delivers
                // when both chunks arrive bound-RSR on Bob's link.
                let controlID = Data([0x52, 0x52, 0x52, 0x52, 0x00, 0x00, 0x00, idByte])
                let controlChunk0 = makeSpliceFragment(
                    fragmentID: controlID,
                    index: 0,
                    chunk: Data(staleBytes.prefix(1)),
                    timestamp: nowMs - 30 * 60 * 1000,
                    isRSR: true
                )
                let controlChunk1 = makeSpliceFragment(
                    fragmentID: controlID,
                    index: 1,
                    chunk: Data(staleBytes.dropFirst(1)),
                    timestamp: nowMs - 30 * 60 * 1000,
                    isRSR: true
                )
                carol.service._test_ingestFrame(controlChunk0, link: .central(bobLink))
                carol.service._test_ingestFrame(controlChunk1, link: .central(bobLink))
                mesh.pump()
                await carol.service._test_drainFragmentPipeline()

                let controlDelivered = await capture.drainedPublicMessageCount(content: staleContent)
                #expect(controlDelivered == 1)
            }
        }
    }

    private static func singleFragment(
        wrapping inner: BitchatPacket,
        fragmentID: Data,
        senderID: Data,
        recipientID: Data,
        timestamp: UInt64
    ) throws -> BitchatPacket {
        let innerBytes = try #require(inner.toBinaryData(padding: false))
        var payload = Data()
        payload.append(fragmentID)
        payload.append(contentsOf: [0, 0, 0, 1, inner.type])
        payload.append(innerBytes)
        return BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: senderID,
            recipientID: recipientID,
            timestamp: timestamp,
            payload: payload,
            signature: nil,
            ttl: 0
        )
    }

    private static func settleTwoHopDiscovery(_ mesh: SimulatedMesh, author: SimulatedMesh.Node, requester: SimulatedMesh.Node) throws {
        mesh.announceAll()
        var settled = mesh.deliveredFrameCount
        for _ in 0..<20 {
            mesh.advanceTime(by: 2)
            let now = mesh.deliveredFrameCount
            if now == settled { break }
            settled = now
        }
        try #require(requester.service._test_knownPeerIDs().contains(author.service.myPeerID))
        #expect(!requester.service.getConnectedPeers().contains(author.service.myPeerID))
    }

    private static func syncReplyPlan(
        from author: SimulatedMesh.Node,
        content: String,
        servedTo requester: SimulatedMesh.Node,
        innerIsRSR: Bool
    ) throws -> BLEOutboundFragmentPlan {
        let original = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: author.service.myPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000) - 30 * 60 * 1000,
            payload: Data(content.utf8),
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )
        var reply = author.service.signPacketForBroadcast(original)
        // Directed sync replies (`innerIsRSR == true`) are marked ttl=0, isRSR=true
        // before directed fragmentation; gossip-replayed broadcast fragments
        // (`innerIsRSR == false`) were originally broadcast with default TTL and
        // `directedPeer: nil`, then replayed with outer ttl=0, isRSR=true.
        if innerIsRSR {
            reply.ttl = 0
            reply.isRSR = true
        }
        let plan = try #require(BLEOutboundFragmentPlanner.makePlan(
            for: BLEOutboundFragmentTransferRequest(
                packet: reply,
                pad: false,
                maxChunk: nil,
                directedPeer: innerIsRSR ? requester.service.myPeerID : nil,
                transferId: nil
            ),
            defaultChunkSize: TransportConfig.bleDefaultFragmentSize,
            bleMaxMTU: 512
        ))
        #expect(plan.totalFragments > 1)
        return plan
    }

    private static func longIncompressibleText(count: Int, seed: UInt32) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789 ")
        var state: UInt32 = seed
        return String((0..<count).map { _ -> Character in
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return alphabet[Int(state % UInt32(alphabet.count))]
        })
    }

    /// Gossip sync never stores voice frames or gateway/bridge carriers, so
    /// a cancelled relay would leave dave (whose only link is the hub)
    /// without them for good. A distinct-peer duplicate must not cancel.
    @Test(arguments: [MessageType.voiceFrame.rawValue, MessageType.nostrCarrier.rawValue])
    func denseGraphDistinctDuplicateKeepsRelayForUnsyncedLiveTypes(packetType: UInt8) throws {
        let payload = packetType == MessageType.nostrCarrier.rawValue
            ? try BLECarrierRelayGateTests.payload(BLECarrierRelayGateTests.event())
            : Data("live-keep".utf8)
        #expect(hubRelayCount(type: packetType, payload: payload) == 1)
    }

    @Test
    func junkBroadcastCarrierIsNotRelayed() {
        let type = MessageType.nostrCarrier.rawValue
        #expect(hubRelayCount(type: type, payload: Data("junk".utf8)) == 0)
    }

    @Test
    func reservedWeakLinkSlotBridgesDenseClusterToDistantSegmentInSimulation() async {
        // Dense local cluster (6 close peers at -55...-65 dBm) plus 1 distant
        // bridge peer (-89 dBm) reaching a remote node `carol` in a second segment.
        // Without weak-link reservation (0 reserved slots), `hub` fills all 6
        // central slots with close peers and never bridges to `carol`.
        // With weak-link reservation (1 reserved slot), `hub` holds 5 close peers
        // + `bridge`, delivering public messages across the gap to `carol`.
        func runScenario(reservedWeakLinks: Int) async -> (connectedToBridge: Bool, carolReceivedCount: Int) {
            let scheduler = BLEConnectionScheduler<Int>(
                maxCentralLinks: 6,
                reservedWeakLinks: reservedWeakLinks
            )
            let baseTime = Date(timeIntervalSince1970: 1_765_000_000)

            // Node indices: 0 = hub, 1...6 = close cluster peers, 7 = distant bridge, 8 = remote carol
            let discoveries: [(nodeIndex: Int, rssi: Int)] = [
                (1, -55), (2, -57), (3, -59), (4, -61), (5, -63), (6, -65),
                (7, -89)
            ]

            var connectedNodes: [(nodeIndex: Int, rssi: Int)] = []
            for (step, entry) in discoveries.enumerated() {
                let now = baseTime.addingTimeInterval(Double(step) * 1.0)
                let weakCount = connectedNodes.filter {
                    scheduler.isWeakLinkCandidate(rssi: $0.rssi)
                }.count
                let decision = scheduler.handleDiscovery(
                    BLEConnectionCandidate(
                        peripheral: entry.nodeIndex,
                        peripheralID: "node-\(entry.nodeIndex)",
                        rssi: entry.rssi,
                        name: "node-\(entry.nodeIndex)",
                        isConnectable: true,
                        discoveredAt: now
                    ),
                    connectedOrConnectingCount: connectedNodes.count,
                    weakLinkCount: weakCount,
                    existingState: nil,
                    peripheralState: .disconnected,
                    now: now
                )
                if decision == .connectNow {
                    connectedNodes.append(entry)
                    scheduler.recordConnectionAttempt(at: now)
                }
            }

            let mesh = SimulatedMesh()
            let hub = mesh.addNode(nickname: "hub")
            for i in 1...6 {
                _ = mesh.addNode(nickname: "close-\(i)")
            }
            _ = mesh.addNode(nickname: "bridge")
            let carol = mesh.addNode(nickname: "carol")

            let capture = TransportEventCapture()
            carol.service.eventDelegate = capture

            // Wire the central connections chosen by the scheduler from `hub`,
            // plus the far-side hop `bridge (7) <-> carol (8)`.
            for entry in connectedNodes {
                mesh.connect(0, entry.nodeIndex)
            }
            mesh.connect(7, 8)

            mesh.announceAll()
            mesh.advanceTime(by: 2)

            let text = "bridge-test-\(reservedWeakLinks)"
            hub.service.sendMessage(text, mentions: [])
            mesh.pump()
            mesh.advanceTime(by: 2)

            let received = await capture.drainedPublicMessageCount(content: text)
            let bridged = connectedNodes.contains { $0.nodeIndex == 7 }
            return (bridged, received)
        }

        let withoutReserve = await runScenario(reservedWeakLinks: 0)
        #expect(!withoutReserve.connectedToBridge)
        #expect(withoutReserve.carolReceivedCount == 0)

        let withReserve = await runScenario(reservedWeakLinks: 1)
        #expect(withReserve.connectedToBridge)
        #expect(withReserve.carolReceivedCount == 1)
    }

    /// The hub has three peers. It gets one broadcast from alice, then the
    /// same packet from carol. Returns how often the hub relayed it.
    private func hubRelayCount(type: UInt8, payload: Data) -> Int {
        let mesh = SimulatedMesh()
        let hub = mesh.addNode(nickname: "hub")
        let alice = mesh.addNode(nickname: "alice")
        mesh.addNode(nickname: "carol")
        mesh.addNode(nickname: "dave")
        mesh.connect(0, 1)
        mesh.connect(0, 2)
        mesh.connect(0, 3)

        mesh.announceAll()
        mesh.advanceTime(by: 2)
        #expect(hub.service.getConnectedPeers().count == 3)

        let packet = alice.service.signPacketForBroadcast(BitchatPacket(
            type: type,
            senderID: Data(hexString: alice.service.myPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 5
        ))
        hub.service._test_ingestFrame(packet, link: .central(mesh.linkUUID(from: 1, at: 0)))
        mesh.pump()
        hub.service._test_ingestFrame(packet, link: .central(mesh.linkUUID(from: 2, at: 0)))
        mesh.pump()
        mesh.advanceTime(by: 2)

        return mesh.emittedPackets(from: 0).filter {
            $0.type == type && $0.payload == packet.payload
        }.count
    }
}

/// Captures `.publicMessageReceived` transport events. Delivery crosses the main
/// actor (`notifyUI`), so counting first drains that hop — a bounded number
/// of main-actor round-trips, never a wall-clock wait (the mesh is already
/// quiescent when this is called; only the queued MainActor task remains).
private final class TransportEventCapture: TransportEventDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var publicMessages: [String] = []

    func didReceiveTransportEvent(_ event: TransportEvent) {
        guard case let .publicMessageReceived(_, _, content, _, _) = event else { return }
        lock.lock()
        publicMessages.append(content)
        lock.unlock()
    }

    private func count(content: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return publicMessages.filter { $0 == content }.count
    }

    func drainedPublicMessageCount(content: String, drains: Int = 50) async -> Int {
        for _ in 0..<drains {
            if count(content: content) > 0 { break }
            await MainActor.run {}
        }
        return count(content: content)
    }
}
