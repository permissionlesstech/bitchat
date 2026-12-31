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
        // Dave has a second link, so he does not depend on the hub's relay.
        mesh.connect(2, 3)

        settleNeighborLists(mesh)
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
    func bridgeNodeRelaysToAPeerThatOnlyItCanReach() async {
        // Alice, Carol and the hub are one group. Dave is linked to the hub
        // only. Carol relays before the hub does, but her copy cannot reach
        // Dave, so the hub must still relay.
        let mesh = SimulatedMesh()
        let hub = mesh.addNode(nickname: "hub")
        let alice = mesh.addNode(nickname: "alice")
        let carol = mesh.addNode(nickname: "carol")
        let dave = mesh.addNode(nickname: "dave")
        mesh.connect(0, 1)
        mesh.connect(0, 2)
        mesh.connect(1, 2)
        mesh.connect(0, 3)

        settleNeighborLists(mesh)
        #expect(hub.service.getConnectedPeers().count == 3)
        let capture = TransportEventCapture()
        dave.service.eventDelegate = capture

        let content = "reach-the-other-side"
        func relays(from index: Int) -> Int {
            mesh.emittedPackets(from: index).filter {
                $0.type == MessageType.message.rawValue && !$0.isRSR
                    && $0.senderID == alice.service.myPeerIDData
            }.count
        }
        alice.service.sendMessage(content, mentions: [])
        mesh.pump()
        // Only Carol's relay timer fires, so the hub hears a duplicate first.
        carol.scheduler.advance(by: 1)
        mesh.pump()
        #expect(relays(from: 2) == 1)
        #expect(relays(from: 0) == 0)

        mesh.advanceTime(by: 1)
        #expect(relays(from: 0) == 1)
        #expect(await capture.drainedPublicMessageCount(content: content) == 1)
    }

    @Test
    func authorOfABroadcastNeedsNoCopyBack() {
        // Alice is linked to the hub only. Her message reaches the hub from
        // Carol and Dave, so nobody but its author is left without a copy.
        let mesh = SimulatedMesh()
        let hub = mesh.addNode(nickname: "hub")
        let alice = mesh.addNode(nickname: "alice")
        mesh.addNode(nickname: "carol")
        mesh.addNode(nickname: "dave")
        mesh.connect(0, 1)
        mesh.connect(0, 2)
        mesh.connect(0, 3)

        settleNeighborLists(mesh)
        #expect(hub.service.getConnectedPeers().count == 3)

        let message = alice.service.signPacketForBroadcast(BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: alice.service.myPeerIDData,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data("already-mine".utf8),
            signature: nil,
            ttl: 5
        ))
        for neighbor in [2, 3] {
            hub.service._test_ingestFrame(message, link: .central(mesh.linkUUID(from: neighbor, at: 0)))
            mesh.pump()
        }
        mesh.advanceTime(by: 2)

        #expect(!mesh.emittedPackets(from: 0).contains {
            $0.type == MessageType.message.rawValue && $0.payload == message.payload
        })
    }

    enum CopyOutsideTheLinkCheck: CaseIterable {
        case fragmentsAfterBluetooth
        case loRaAfterBluetooth
        case loRaBeforeBluetooth
    }

    /// The per-link check does not see a copy that comes in fragments or over
    /// LoRa. The later duplicate check sees it, and must follow the same rule:
    /// cancel the relay only when no peer depends on it.
    @Test(arguments: CopyOutsideTheLinkCheck.allCases, [true, false])
    func laterDuplicateCheckCancelsOnlyARelayNobodyDependsOn(
        copy: CopyOutsideTheLinkCheck,
        daveHasASecondLink: Bool
    ) async throws {
        let mesh = SimulatedMesh()
        let hub = mesh.addNode(nickname: "hub")
        let alice = mesh.addNode(nickname: "alice")
        mesh.addNode(nickname: "carol")
        mesh.addNode(nickname: "dave")
        mesh.connect(0, 1)
        mesh.connect(0, 2)
        mesh.connect(1, 2)
        mesh.connect(0, 3)
        if daveHasASecondLink {
            mesh.connect(1, 3)
        }

        settleNeighborLists(mesh)
        #expect(hub.service.getConnectedPeers().count == 3)

        let timestamp = UInt64(Date().timeIntervalSince1970 * 1000)
        let message = alice.service.signPacketForBroadcast(BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: alice.service.myPeerIDData,
            recipientID: nil,
            timestamp: timestamp,
            payload: Data("second-check".utf8),
            signature: nil,
            ttl: 5
        ))
        let aliceLinkOnHub = BLEIngressLinkID.central(mesh.linkUUID(from: 1, at: 0))
        let carolLinkOnHub = BLEIngressLinkID.central(mesh.linkUUID(from: 2, at: 0))

        switch copy {
        case .fragmentsAfterBluetooth:
            hub.service._test_ingestFrame(message, link: aliceLinkOnHub)
            mesh.pump()
            hub.service._test_ingestFrame(Self.makeRawFragment(
                fragmentID: Data(repeating: 0xA5, count: 8),
                index: 0,
                total: 1,
                originalType: message.type,
                chunk: try #require(message.toBinaryData(padding: false)),
                senderID: message.senderID,
                timestamp: timestamp,
                ttl: 0
            ), link: carolLinkOnHub)
        case .loRaAfterBluetooth:
            hub.service._test_ingestFrame(message, link: aliceLinkOnHub)
            mesh.pump()
            hub.service.injectExternalMeshPacket(message)
        case .loRaBeforeBluetooth:
            hub.service.injectExternalMeshPacket(message)
            mesh.pump()
            hub.service._test_ingestFrame(message, link: aliceLinkOnHub)
        }
        mesh.pump()
        await hub.service._test_drainAllPipelines()
        mesh.advanceTime(by: 2)

        let relayed = mesh.emittedPackets(from: 0).filter {
            $0.type == MessageType.message.rawValue && !$0.isRSR && $0.payload == message.payload
        }
        #expect(relayed.count == (daveHasASecondLink ? 0 : 1))
    }

    /// Two announce rounds: the first connects the peers, the second carries
    /// the neighbor lists that name them.
    private func settleNeighborLists(_ mesh: SimulatedMesh) {
        for _ in 0..<2 {
            mesh.announceAll()
            mesh.advanceTime(by: 2)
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
            let bobID = bob.service.myPeerID.routingData ?? Data()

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

            carol.service.requestSyncManager.registerRequest(to: bob.service.myPeerID)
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

        let bobID = try #require(bob.service.myPeerID.routingData)
        let carolID = try #require(carol.service.myPeerID.routingData)
        let budget = TransportConfig.meshPingInboundMaxPerLink
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        for i in 0..<(budget * 2) {
            let forgedSender = PeerID(str: String(format: "%016x", 0xA0_0000 + i))
            let forgedSenderID = try #require(forgedSender.routingData)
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
            let forgedSenderID = try #require(forgedSender.routingData)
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
            carol.service.requestSyncManager.registerRequest(to: bob.service.myPeerID)

            let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
            let staleContent = reverseOrder ? "stale-smuggled-reverse-order" : "stale-smuggled-via-chunk-0"
            let staleOriginal = BitchatPacket(
                type: MessageType.message.rawValue,
                senderID: try #require(alice.service.myPeerID.routingData),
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

            let streamSenderID = Data([0xDD, 0xAA, 0x00, 0x00, 0x00, 0x00, 0x00, reverseOrder ? 0x02 : 0x01])
            let fragmentID = Data([0x42, 0x42, 0x42, 0x42, 0x00, 0x00, 0x00, reverseOrder ? 0x02 : 0x01])

            let silentLink = "SIM-UNBOUND-EVE-LINK"
            #expect(carol.service._test_centralBinding(silentLink) == nil)
            let forgedChunk0 = Self.makeRawFragment(
                fragmentID: fragmentID,
                index: 0,
                total: 2,
                originalType: MessageType.message.rawValue,
                chunk: staleChunk0,
                senderID: streamSenderID,
                timestamp: nowMs - 1_000,
                isRSR: false
            )
            let honestChunk0 = Self.makeRawFragment(
                fragmentID: fragmentID,
                index: 0,
                total: 2,
                originalType: MessageType.message.rawValue,
                chunk: Data(repeating: 0xAA, count: 32),
                senderID: streamSenderID,
                timestamp: nowMs - 30 * 60 * 1000,
                isRSR: true
            )
            let honestChunk1 = Self.makeRawFragment(
                fragmentID: fragmentID,
                index: 1,
                total: 2,
                originalType: MessageType.message.rawValue,
                chunk: staleChunk1,
                senderID: streamSenderID,
                timestamp: nowMs - 30 * 60 * 1000,
                isRSR: true
            )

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
            let controlChunk0 = Self.makeRawFragment(
                fragmentID: controlFragmentID,
                index: 0,
                total: 2,
                originalType: MessageType.message.rawValue,
                chunk: staleChunk0,
                senderID: streamSenderID,
                timestamp: nowMs - 30 * 60 * 1000,
                isRSR: true
            )
            let controlChunk1 = Self.makeRawFragment(
                fragmentID: controlFragmentID,
                index: 1,
                total: 2,
                originalType: MessageType.message.rawValue,
                chunk: staleChunk1,
                senderID: streamSenderID,
                timestamp: nowMs - 30 * 60 * 1000,
                isRSR: true
            )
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
                carol.service.requestSyncManager.registerRequest(to: bob.service.myPeerID)

                let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                let staleContent = "stale-one-byte-splice-\(caseIndex)-\(reverseOrder ? 1 : 0)"
                let staleOriginal = BitchatPacket(
                    type: MessageType.message.rawValue,
                    senderID: try #require(alice.service.myPeerID.routingData),
                    recipientID: nil,
                    timestamp: nowMs - 30 * 60 * 1000,
                    payload: Data(staleContent.utf8),
                    signature: nil,
                    ttl: TransportConfig.messageTTLDefault
                )
                let staleSigned = alice.service.signPacketForBroadcast(staleOriginal)
                let staleBytes = try #require(staleSigned.toBinaryData(padding: false))
                #expect(staleBytes.first == 0x01)

                let bobID = try #require(bob.service.myPeerID.routingData)
                let idByte = UInt8(0x50 + caseIndex * 2 + (reverseOrder ? 1 : 0))
                let fragmentID = Data([0x51, 0x51, 0x51, 0x51, 0x00, 0x00, 0x00, idByte])

                let silentLink = "SIM-UNBOUND-SPLICE-LINK"
                #expect(carol.service._test_centralBinding(silentLink) == nil)
                let boundChunk0 = Self.makeRawFragment(
                    fragmentID: fragmentID,
                    index: 0,
                    total: 2,
                    originalType: MessageType.message.rawValue,
                    chunk: Data(staleBytes.prefix(1)),
                    senderID: bobID,
                    timestamp: nowMs - 30 * 60 * 1000,
                    isRSR: true
                )
                let unboundChunk1 = Self.makeRawFragment(
                    fragmentID: fragmentID,
                    index: 1,
                    total: 2,
                    originalType: MessageType.message.rawValue,
                    chunk: Data(staleBytes.dropFirst(1)),
                    senderID: bobID,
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
                let controlChunk0 = Self.makeRawFragment(
                    fragmentID: controlID,
                    index: 0,
                    total: 2,
                    originalType: MessageType.message.rawValue,
                    chunk: Data(staleBytes.prefix(1)),
                    senderID: bobID,
                    timestamp: nowMs - 30 * 60 * 1000,
                    isRSR: true
                )
                let controlChunk1 = Self.makeRawFragment(
                    fragmentID: controlID,
                    index: 1,
                    total: 2,
                    originalType: MessageType.message.rawValue,
                    chunk: Data(staleBytes.dropFirst(1)),
                    senderID: bobID,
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

    private static func makeRawFragment(
        fragmentID: Data,
        index: UInt16,
        total: UInt16,
        originalType: UInt8,
        chunk: Data,
        senderID: Data,
        recipientID: Data? = nil,
        timestamp: UInt64,
        ttl: UInt8? = nil,
        isRSR: Bool = false
    ) -> BitchatPacket {
        var payload = Data()
        payload.append(fragmentID)
        payload.append(contentsOf: [
            UInt8(index >> 8),
            UInt8(index & 0xFF),
            UInt8(total >> 8),
            UInt8(total & 0xFF),
            originalType
        ])
        payload.append(chunk)
        return BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: senderID,
            recipientID: recipientID,
            timestamp: timestamp,
            payload: payload,
            signature: nil,
            ttl: ttl ?? (isRSR ? 0 : TransportConfig.messageTTLDefault),
            isRSR: isRSR
        )
    }

    private static func singleFragment(
        wrapping inner: BitchatPacket,
        fragmentID: Data,
        senderID: Data,
        recipientID: Data,
        timestamp: UInt64
    ) throws -> BitchatPacket {
        let innerBytes = try #require(inner.toBinaryData(padding: false))
        return makeRawFragment(
            fragmentID: fragmentID,
            index: 0,
            total: 1,
            originalType: inner.type,
            chunk: innerBytes,
            senderID: senderID,
            recipientID: recipientID,
            timestamp: timestamp,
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
            senderID: author.service.myPeerID.routingData ?? Data(),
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
    func unvalidatedAnnounceV2IsNotRelayed() {
        let mesh = SimulatedMesh()
        let alice = mesh.addNode(nickname: "alice")
        let bob = mesh.addNode(nickname: "bob")
        _ = mesh.addNode(nickname: "carol")
        mesh.connect(0, 1)
        mesh.connect(1, 2)

        mesh.announceAll()
        mesh.advanceTime(by: 2)
        #expect(bob.service.getConnectedPeers().count == 2)

        let timestampMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let unsignedAnnounceV2 = BitchatPacket(
            type: MessageType.announceV2.rawValue,
            senderID: Data(hexString: alice.service.myPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: timestampMs,
            payload: Data("unvalidated-announce-v2".utf8),
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )
        let signedAnnounceV2 = alice.service.signPacketForBroadcast(BitchatPacket(
            type: MessageType.announceV2.rawValue,
            senderID: Data(hexString: alice.service.myPeerID.id) ?? Data(),
            recipientID: nil,
            timestamp: timestampMs + 1,
            payload: Data("signed-announce-v2".utf8),
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        ))

        let link = BLEIngressLinkID.central(mesh.linkUUID(from: 0, at: 1))
        bob.service._test_ingestFrame(unsignedAnnounceV2, link: link)
        bob.service._test_ingestFrame(signedAnnounceV2, link: link)
        mesh.pump()
        mesh.advanceTime(by: 2)

        let relayedAnnounceV2 = mesh.emittedPackets(from: 1).filter {
            $0.type == MessageType.announceV2.rawValue
        }
        #expect(relayedAnnounceV2.isEmpty)
    }

    @Test
    func reservedFringeSlotBridgesTwoDenseClusters() async {
        // Two adjacent dense clusters (each with a border hub surrounded by 6
        // close neighbors at -55...-65 dBm) separated by a fringe-RSSI gap
        // (-89 dBm between hubA and hubB). Running BLEConnectionScheduler on
        // BOTH hubs models dual-role GATT honestly: if either hub connects as
        // central across the gap, the clusters merge.
        let withoutReservation = await simulateTwoDenseClusters(reservedFringeLinks: 0)
        #expect(!withoutReservation.hubAConnectedToHubB)
        #expect(!withoutReservation.hubBConnectedToHubA)
        #expect(withoutReservation.deliveredAcrossClusters == 0)

        let withReservation = await simulateTwoDenseClusters(reservedFringeLinks: 1)
        #expect(withReservation.hubAConnectedToHubB)
        #expect(withReservation.hubBConnectedToHubA)
        #expect(withReservation.deliveredAcrossClusters == 1)
    }

    private func simulateTwoDenseClusters(
        reservedFringeLinks: Int
    ) async -> (hubAConnectedToHubB: Bool, hubBConnectedToHubA: Bool, deliveredAcrossClusters: Int) {
        let mesh = SimulatedMesh()
        let hubAIndex = 0
        _ = mesh.addNode(nickname: "hubA")
        let clusterAPeers = (1...6).map { index -> (index: Int, rssi: Int) in
            _ = mesh.addNode(nickname: "a\(index)")
            return (index: index, rssi: -53 - index * 2)
        }
        let hubBIndex = 7
        _ = mesh.addNode(nickname: "hubB")
        let clusterBPeers = (1...6).map { offset -> (index: Int, rssi: Int) in
            let nodeIndex = hubBIndex + offset
            _ = mesh.addNode(nickname: "b\(offset)")
            return (index: nodeIndex, rssi: -53 - offset * 2)
        }

        func runHubScheduler(
            localPeers: [(index: Int, rssi: Int)],
            remoteHubIndex: Int
        ) -> Set<Int> {
            let scheduler = BLEConnectionScheduler<Int>(
                maxCentralLinks: 6,
                reservedFringeLinks: reservedFringeLinks,
                fringeLinkRSSICeiling: -85,
                fringeLinkRSSIFloor: -95,
                dynamicRSSIThreshold: -85
            )
            let base = Date(timeIntervalSince1970: 1_700_000_000)
            var connected = Set<Int>()
            var fringeLinkCount = 0

            let discoveries = localPeers + [(index: remoteHubIndex, rssi: -89)]
            for (step, discovery) in discoveries.enumerated() {
                let now = base.addingTimeInterval(TimeInterval(step))
                let candidate = BLEConnectionCandidate(
                    peripheral: discovery.index,
                    peripheralID: "node-\(discovery.index)",
                    rssi: discovery.rssi,
                    name: "node-\(discovery.index)",
                    isConnectable: true,
                    discoveredAt: now
                )
                let decision = scheduler.handleDiscovery(
                    candidate,
                    connectedOrConnectingCount: connected.count,
                    fringeLinkCount: fringeLinkCount,
                    existingState: nil,
                    peripheralState: .disconnected,
                    now: now
                )
                if decision == .connectNow {
                    connected.insert(discovery.index)
                    if scheduler.isFringeCandidate(rssi: discovery.rssi) {
                        fringeLinkCount += 1
                    }
                    scheduler.recordConnectionAttempt(at: now)
                }
            }

            // Drain any remaining eligible queued candidates after discovery.
            let drainNow = base.addingTimeInterval(TimeInterval(discoveries.count + 1))
            if case .connect(let candidate) = scheduler.nextCandidate(
                connectedOrConnectingCount: connected.count,
                fringeLinkCount: fringeLinkCount,
                isAlreadyConnectingOrConnected: { id in
                    connected.contains { "node-\($0)" == id }
                },
                now: drainNow
            ) {
                connected.insert(candidate.peripheral)
                if scheduler.isFringeCandidate(rssi: candidate.rssi) {
                    fringeLinkCount += 1
                }
            }

            return connected
        }

        let hubAConnections = runHubScheduler(localPeers: clusterAPeers, remoteHubIndex: hubBIndex)
        let hubBConnections = runHubScheduler(localPeers: clusterBPeers, remoteHubIndex: hubAIndex)
        #expect(hubAConnections.contains(1))
        #expect(hubBConnections.contains(hubBIndex + 1))

        // Wire bidirectional links for every central connection initiated by
        // either hub so dual-role GATT is faithfully represented.
        for peerIndex in hubAConnections {
            mesh.connect(hubAIndex, peerIndex)
        }
        for peerIndex in hubBConnections {
            mesh.connect(hubBIndex, peerIndex)
        }

        mesh.announceAll()
        mesh.advanceTime(by: 2)
        mesh.advanceTime(by: 2)

        let senderInA = mesh.nodes[1]
        let receiverInB = mesh.nodes[hubBIndex + 1]
        let capture = TransportEventCapture()
        receiverInB.service.eventDelegate = capture

        let content = "cluster-bridge-\(reservedFringeLinks)"
        senderInA.service.sendMessage(content, mentions: [])
        mesh.pump()
        // Release relay jitter across up to 3 hops (a1 -> hubA -> hubB -> b1).
        for _ in 0..<4 {
            mesh.advanceTime(by: 2)
        }

        let delivered = await capture.drainedPublicMessageCount(content: content)
        return (
            hubAConnectedToHubB: hubAConnections.contains(hubBIndex),
            hubBConnectedToHubA: hubBConnections.contains(hubAIndex),
            deliveredAcrossClusters: delivered
        )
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
