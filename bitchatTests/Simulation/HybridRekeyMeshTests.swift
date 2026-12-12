import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// End-to-end hybrid post-quantum upgrade over two real `BLEService`
/// engines: announce, Noise XX, authenticated peer state, the five-message
/// upgrade, and ordinary private messaging afterwards.
@Suite(.serialized)
struct HybridRekeyMeshTests {
    /// X-Wing where the OS has it; otherwise an X25519 stand-in padded to
    /// X-Wing's wire sizes, so packet-size fault injection works everywhere.
    private static func testKEM() -> NoiseHybridKEM {
        XWingNoiseHybridKEM.makeIfSupported() ?? X25519TestKEM.xWingSized
    }

    /// Inits and responses carry a 1.2 KB X-Wing key or ciphertext; nothing
    /// else in these exchanges is that large.
    private static func isUpgradeKeyPacket(_ packet: BitchatPacket) -> Bool {
        packet.type == MessageType.noiseEncrypted.rawValue && packet.payload.count > 1000
    }

    /// `hybridRekeyConfirm` ciphertext: type byte + confirm packet + nonce/tag.
    private static let confirmCiphertextSize = 1 + NoiseHybridRekeyConfirmPacket.length
        + NoiseSecurityConstants.transportCiphertextOverhead

    private static func isConfirmPacket(_ packet: BitchatPacket) -> Bool {
        packet.type == MessageType.noiseEncrypted.rawValue && packet.payload.count == confirmCiphertextSize
    }

    private func status(_ node: SimulatedMesh.Node, with peer: SimulatedMesh.Node) -> NoiseHybridRekeyStatus {
        node.service.noiseService.hybridRekeyStatus(for: peer.service.myPeerID)
    }

    private func role(_ node: SimulatedMesh.Node, with peer: SimulatedMesh.Node) -> NoiseRole? {
        let peerID = peer.service.myPeerID
        guard let generation = node.service.noiseService.sessionGeneration(for: peerID) else { return nil }
        return node.service.noiseService.sessionRole(for: peerID, sessionGeneration: generation)
    }

    private func establish(
        _ mesh: SimulatedMesh,
        _ a: SimulatedMesh.Node,
        _ b: SimulatedMesh.Node
    ) {
        mesh.connect(0, 1)
        mesh.announceAll()
        mesh.settleUntil {
            a.service.canDeliverSecurely(to: b.service.myPeerID)
                && b.service.canDeliverSecurely(to: a.service.myPeerID)
        }
    }

    private func sendPrivate(_ text: String, from sender: SimulatedMesh.Node, to recipient: SimulatedMesh.Node) {
        sender.service.sendPrivateMessage(
            text,
            to: recipient.service.myPeerID,
            recipientNickname: "peer",
            messageID: UUID().uuidString
        )
    }

    @Test
    func optedInPeersUpgradeAndKeepMessaging() async {
        let mesh = SimulatedMesh()
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        a.service.hybridRekeyKEMProvider = { Self.testKEM() }
        b.service.hybridRekeyKEMProvider = { Self.testKEM() }
        let aliceEvents = PrivatePayloadCapture()
        let bobEvents = PrivatePayloadCapture()
        a.service.eventDelegate = aliceEvents
        b.service.eventDelegate = bobEvents

        establish(mesh, a, b)
        mesh.settleUntil { status(a, with: b) == .hybrid && status(b, with: a) == .hybrid }
        #expect(status(a, with: b) == .hybrid)
        #expect(status(b, with: a) == .hybrid)

        sendPrivate("after upgrade", from: a, to: b)
        sendPrivate("reply after upgrade", from: b, to: a)
        mesh.pump()

        #expect(await bobEvents.drainedCount(content: "after upgrade") == 1)
        #expect(await aliceEvents.drainedCount(content: "reply after upgrade") == 1)
        // Upgrade control stays inside the transport.
        #expect(aliceEvents.hybridControlEventCount == 0)
        #expect(bobEvents.hybridControlEventCount == 0)
    }

    @Test
    func peerWithoutOptInNeverStartsAnUpgrade() async throws {
        // Only an opted-in Noise initiator could start, so build meshes until
        // the opted-in node holds that role and the capability gate matters.
        var built: (mesh: SimulatedMesh, a: SimulatedMesh.Node, b: SimulatedMesh.Node)?
        for _ in 0..<64 {
            let mesh = SimulatedMesh()
            let a = mesh.addNode(nickname: "alice")
            let b = mesh.addNode(nickname: "bob")
            a.service.hybridRekeyKEMProvider = { Self.testKEM() }
            establish(mesh, a, b)
            if role(a, with: b) == .initiator {
                built = (mesh, a, b)
                break
            }
        }
        let (mesh, a, b) = try #require(built)
        let bobEvents = PrivatePayloadCapture()
        b.service.eventDelegate = bobEvents
        mesh.advanceTime(by: TransportConfig.hybridRekeyInitRetryIntervalSeconds)

        // Bob never offered the upgrade, so no attempt began and no X-Wing
        // traffic crossed the mesh.
        #expect(a.service.hybridRekeyAttempts.attempt(for: b.service.myPeerID) == nil)
        #expect(b.service.hybridRekeyAttempts.attempt(for: a.service.myPeerID) == nil)
        #expect(mesh.emittedPackets(from: 0).filter(Self.isUpgradeKeyPacket).isEmpty)
        #expect(mesh.emittedPackets(from: 1).filter(Self.isUpgradeKeyPacket).isEmpty)
        #expect(status(a, with: b) == .classical)
        #expect(status(b, with: a) == .classical)

        sendPrivate("classical hello", from: a, to: b)
        mesh.pump()
        #expect(await bobEvents.drainedCount(content: "classical hello") == 1)
    }

    @Test(arguments: [NoiseRole.initiator, NoiseRole.responder])
    func enablingMidSessionUpgradesLiveSession(toggler: NoiseRole) throws {
        // Noise roles follow the random peer IDs, so build meshes until the
        // node that opts in mid-session holds the role under test.
        var built: (mesh: SimulatedMesh, a: SimulatedMesh.Node, b: SimulatedMesh.Node, enabled: LockedFlag)?
        for _ in 0..<64 {
            let mesh = SimulatedMesh()
            let a = mesh.addNode(nickname: "alice")
            let b = mesh.addNode(nickname: "bob")
            let enabled = LockedFlag()
            a.service.hybridRekeyKEMProvider = { Self.testKEM() }
            b.service.hybridRekeyKEMProvider = { enabled.value ? Self.testKEM() : nil }
            establish(mesh, a, b)
            if role(b, with: a) == toggler {
                built = (mesh, a, b, enabled)
                break
            }
        }
        let (mesh, a, b, enabled) = try #require(built)
        mesh.pump()
        #expect(status(a, with: b) == .classical)
        #expect(status(b, with: a) == .classical)

        // Only the device whose user flipped the toggle refreshes.
        enabled.value = true
        b.service.refreshHybridRekeyPreference()
        mesh.settleUntil { status(a, with: b) == .hybrid && status(b, with: a) == .hybrid }
        #expect(status(a, with: b) == .hybrid)
        #expect(status(b, with: a) == .hybrid)
    }

    @Test
    func withdrawnOfferIsNeverAnsweredOrRestarted() throws {
        // Hold every init back so the responder can withdraw first.
        let holdUpgradeTraffic = LockedFlag()
        holdUpgradeTraffic.value = true
        let mesh = SimulatedMesh(packetTransform: { packet in
            holdUpgradeTraffic.value && Self.isUpgradeKeyPacket(packet) ? nil : packet
        })
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        let aliceOffers = LockedFlag()
        let bobOffers = LockedFlag()
        aliceOffers.value = true
        bobOffers.value = true
        a.service.hybridRekeyKEMProvider = { aliceOffers.value ? Self.testKEM() : nil }
        b.service.hybridRekeyKEMProvider = { bobOffers.value ? Self.testKEM() : nil }

        establish(mesh, a, b)
        let aIsInitiator = role(a, with: b) == .initiator
        let initiator = aIsInitiator ? a : b
        let responder = aIsInitiator ? b : a
        let responderIndex = aIsInitiator ? 1 : 0
        #expect(initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID) != nil)

        // The responder's user turns the feature off.
        (aIsInitiator ? bobOffers : aliceOffers).value = false
        responder.service.refreshHybridRekeyPreference()
        mesh.pump()
        holdUpgradeTraffic.value = false

        for _ in 0...TransportConfig.hybridRekeyMaxInitAttempts {
            mesh.advanceTime(by: TransportConfig.hybridRekeyInitRetryIntervalSeconds)
        }
        mesh.advanceTime(by: TransportConfig.hybridRekeyRestartBackoffSeconds)
        mesh.advanceTime(by: TransportConfig.hybridRekeyInitRetryIntervalSeconds)

        // The responder never answered, and the initiator learned the offer
        // was withdrawn, so its back-off restart did not fire either.
        #expect(mesh.emittedPackets(from: responderIndex).filter(Self.isUpgradeKeyPacket).isEmpty)
        let attempt = try #require(initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID))
        #expect(attempt.abandoned)
        #expect(attempt.restarts == 0)
        #expect(status(initiator, with: responder) == .classical)
        #expect(status(responder, with: initiator) == .classical)
    }

    @Test
    func lostInitsAbandonThenRestartAfterBackoff() {
        let dropUpgradeTraffic = LockedFlag()
        dropUpgradeTraffic.value = true
        let mesh = SimulatedMesh(packetTransform: { packet in
            dropUpgradeTraffic.value && Self.isUpgradeKeyPacket(packet) ? nil : packet
        })
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        a.service.hybridRekeyKEMProvider = { Self.testKEM() }
        b.service.hybridRekeyKEMProvider = { Self.testKEM() }

        establish(mesh, a, b)
        for _ in 0...TransportConfig.hybridRekeyMaxInitAttempts {
            mesh.advanceTime(by: TransportConfig.hybridRekeyInitRetryIntervalSeconds)
        }
        // Every init was lost: the attempt is abandoned, not stuck.
        let aIsInitiator = role(a, with: b) == .initiator
        let initiator = aIsInitiator ? a : b
        let responder = aIsInitiator ? b : a
        #expect(initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID)?.abandoned == true)
        #expect(status(a, with: b) == .classical)
        #expect(status(b, with: a) == .classical)

        dropUpgradeTraffic.value = false
        mesh.advanceTime(by: TransportConfig.hybridRekeyRestartBackoffSeconds)
        mesh.settleUntil { status(a, with: b) == .hybrid && status(b, with: a) == .hybrid }
        #expect(status(a, with: b) == .hybrid)
        #expect(status(b, with: a) == .hybrid)
    }

    @Test
    func lostFirstConfirmationIsRetransmitted() {
        // The first confirm-sized packet on the wire is the initiator's
        // `keysReady`; the responder's `switched` only follows it.
        let droppedOne = LockedFlag()
        let mesh = SimulatedMesh(packetTransform: { packet in
            guard Self.isConfirmPacket(packet), !droppedOne.value else { return packet }
            droppedOne.value = true
            return nil
        })
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        a.service.hybridRekeyKEMProvider = { Self.testKEM() }
        b.service.hybridRekeyKEMProvider = { Self.testKEM() }

        establish(mesh, a, b)
        mesh.pump()
        #expect(droppedOne.value)
        #expect(status(a, with: b) == .upgrading)
        #expect(status(b, with: a) == .upgrading)

        mesh.advanceTime(by: TransportConfig.hybridRekeyConfirmRetryIntervalSeconds)
        mesh.settleUntil { status(a, with: b) == .hybrid && status(b, with: a) == .hybrid }
        #expect(status(a, with: b) == .hybrid)
        #expect(status(b, with: a) == .hybrid)
    }

    @Test
    func allConfirmationsLostKeepsMessagingThenRecoversOnPeerTraffic() async {
        let dropConfirms = LockedFlag()
        dropConfirms.value = true
        let mesh = SimulatedMesh(packetTransform: { packet in
            dropConfirms.value && Self.isConfirmPacket(packet) ? nil : packet
        })
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        a.service.hybridRekeyKEMProvider = { Self.testKEM() }
        b.service.hybridRekeyKEMProvider = { Self.testKEM() }
        let aliceEvents = PrivatePayloadCapture()
        let bobEvents = PrivatePayloadCapture()
        a.service.eventDelegate = aliceEvents
        b.service.eventDelegate = bobEvents

        establish(mesh, a, b)
        // Spend the whole timed retransmit budget and its nudge cooldown.
        for _ in 0..<TransportConfig.hybridRekeyMaxConfirmTransmissions {
            mesh.advanceTime(by: TransportConfig.hybridRekeyConfirmRetryIntervalSeconds)
        }
        mesh.advanceTime(by: TransportConfig.hybridRekeyConfirmNudgeIntervalSeconds)
        #expect(status(a, with: b) == .upgrading)
        #expect(status(b, with: a) == .upgrading)

        // Neither side switched, so ordinary traffic still flows both ways.
        sendPrivate("still classical", from: a, to: b)
        sendPrivate("still classical back", from: b, to: a)
        mesh.pump()
        #expect(await bobEvents.drainedCount(content: "still classical") == 1)
        #expect(await aliceEvents.drainedCount(content: "still classical back") == 1)

        // Once the link carries confirmations again, the next peer traffic
        // nudges a re-send and the upgrade completes.
        dropConfirms.value = false
        mesh.advanceTime(by: TransportConfig.hybridRekeyConfirmNudgeIntervalSeconds)
        sendPrivate("link is back", from: a, to: b)
        sendPrivate("link is back too", from: b, to: a)
        mesh.pump()
        mesh.settleUntil { status(a, with: b) == .hybrid && status(b, with: a) == .hybrid }
        #expect(status(a, with: b) == .hybrid)
        #expect(status(b, with: a) == .hybrid)
    }
}

extension HybridRekeyMeshTests {
    @Test
    func delayedResponseAfterPauseCompletesInsteadOfBeingReplaced() throws {
        // Hold the responder's answer: the second X-Wing-sized packet.
        let holder = PacketHolder()
        let mesh = SimulatedMesh(packetTransform: { packet in
            Self.isUpgradeKeyPacket(packet) ? holder.passFirstHoldSecond(packet) : packet
        })
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        a.service.hybridRekeyKEMProvider = { Self.testKEM() }
        b.service.hybridRekeyKEMProvider = { Self.testKEM() }

        establish(mesh, a, b)
        let response = try #require(holder.held)
        let aIsInitiator = role(a, with: b) == .initiator
        let initiator = aIsInitiator ? a : b
        let responder = aIsInitiator ? b : a
        let initiatorIndex = aIsInitiator ? 0 : 1
        let responderIndex = aIsInitiator ? 1 : 0

        // The retry timers fired while the responder was out of reach and
        // spent the whole init budget, so the attempt is paused at its limit.
        let paused = initiator.service.hybridRekeyAttempts.update(
            for: responder.service.myPeerID,
            generation: try #require(initiator.service.noiseService.sessionGeneration(for: responder.service.myPeerID))
        ) { attempt in
            // A real pause leaves no live timer chain behind.
            attempt.initsSent = TransportConfig.hybridRekeyMaxInitAttempts
            attempt.paused = true
            attempt.timerToken = UUID()
            return true
        }
        #expect(paused)

        // The delayed response is the first traffic after the pause. It must
        // complete the upgrade, not be clobbered by resumed retry work.
        initiator.service._test_ingestFrame(
            response,
            link: .central(mesh.linkUUID(from: responderIndex, at: initiatorIndex))
        )
        mesh.pump()
        mesh.settleUntil { status(a, with: b) == .hybrid && status(b, with: a) == .hybrid }
        #expect(status(a, with: b) == .hybrid)
        #expect(status(b, with: a) == .hybrid)
        let attempt = try #require(initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID))
        #expect(!attempt.abandoned)
        #expect(attempt.initsSent == TransportConfig.hybridRekeyMaxInitAttempts)
    }

    @Test
    func reEnabledResponderWithStalePendingKeysLetsInitiatorRestart() {
        // Let the first init through, then drop every X-Wing-sized packet:
        // the responder keeps pending keys whose response never arrives.
        let holder = PacketHolder()
        let dropping = LockedFlag()
        dropping.value = true
        let mesh = SimulatedMesh(packetTransform: { packet in
            guard dropping.value, Self.isUpgradeKeyPacket(packet) else { return packet }
            return holder.passFirstDropRest(packet)
        })
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        let aliceOffers = LockedFlag()
        let bobOffers = LockedFlag()
        aliceOffers.value = true
        bobOffers.value = true
        a.service.hybridRekeyKEMProvider = { aliceOffers.value ? Self.testKEM() : nil }
        b.service.hybridRekeyKEMProvider = { bobOffers.value ? Self.testKEM() : nil }

        establish(mesh, a, b)
        let aIsInitiator = role(a, with: b) == .initiator
        let responder = aIsInitiator ? b : a
        let responderOffers = aIsInitiator ? bobOffers : aliceOffers
        #expect(status(responder, with: aIsInitiator ? a : b) == .upgrading)

        // The responder's user turns it off long enough for the initiator to
        // give up, then turns it back on.
        responderOffers.value = false
        responder.service.refreshHybridRekeyPreference()
        mesh.pump()
        for _ in 0...TransportConfig.hybridRekeyMaxInitAttempts {
            mesh.advanceTime(by: TransportConfig.hybridRekeyInitRetryIntervalSeconds)
        }
        responderOffers.value = true
        responder.service.refreshHybridRekeyPreference()
        mesh.pump()
        dropping.value = false

        // The renewed offer reaches the initiator, so its back-off restart
        // runs and both opted-in peers end up on hybrid keys.
        mesh.advanceTime(by: TransportConfig.hybridRekeyRestartBackoffSeconds)
        mesh.settleUntil { status(a, with: b) == .hybrid && status(b, with: a) == .hybrid }
        #expect(status(a, with: b) == .hybrid)
        #expect(status(b, with: a) == .hybrid)
    }
}

extension HybridRekeyMeshTests {
    @Test
    func offerReturningAfterBackoffRestartStillRestarts() throws {
        let holder = PacketHolder()
        let dropping = LockedFlag()
        dropping.value = true
        let mesh = SimulatedMesh(packetTransform: { packet in
            guard dropping.value, Self.isUpgradeKeyPacket(packet) else { return packet }
            return holder.passFirstDropRest(packet)
        })
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        let aliceOffers = LockedFlag()
        let bobOffers = LockedFlag()
        aliceOffers.value = true
        bobOffers.value = true
        a.service.hybridRekeyKEMProvider = { aliceOffers.value ? Self.testKEM() : nil }
        b.service.hybridRekeyKEMProvider = { bobOffers.value ? Self.testKEM() : nil }

        establish(mesh, a, b)
        let aIsInitiator = role(a, with: b) == .initiator
        let initiator = aIsInitiator ? a : b
        let responder = aIsInitiator ? b : a
        let responderOffers = aIsInitiator ? bobOffers : aliceOffers

        // The responder withdraws and stays off past the back-off restart.
        responderOffers.value = false
        responder.service.refreshHybridRekeyPreference()
        mesh.pump()
        for _ in 0...TransportConfig.hybridRekeyMaxInitAttempts {
            mesh.advanceTime(by: TransportConfig.hybridRekeyInitRetryIntervalSeconds)
        }
        mesh.advanceTime(by: TransportConfig.hybridRekeyRestartBackoffSeconds)
        let waiting = try #require(initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID))
        #expect(waiting.abandoned)
        #expect(waiting.restartAwaitingOffer)
        #expect(waiting.restarts == 0)

        // When the offer returns, the deferred restart runs and both peers
        // reach hybrid keys, spending exactly one restart.
        dropping.value = false
        responderOffers.value = true
        responder.service.refreshHybridRekeyPreference()
        mesh.pump()
        mesh.settleUntil { status(a, with: b) == .hybrid && status(b, with: a) == .hybrid }
        #expect(status(a, with: b) == .hybrid)
        #expect(status(b, with: a) == .hybrid)
        let restarted = try #require(initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID))
        #expect(restarted.restarts == 1)
        #expect(!restarted.restartAwaitingOffer)
    }
}

extension HybridRekeyMeshTests {
    @Test
    func pausedAttemptResumesWhenPeerAnnouncesWithoutTraffic() throws {
        let dropping = LockedFlag()
        dropping.value = true
        let mesh = SimulatedMesh(packetTransform: { packet in
            dropping.value && Self.isUpgradeKeyPacket(packet) ? nil : packet
        })
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        a.service.hybridRekeyKEMProvider = { Self.testKEM() }
        b.service.hybridRekeyKEMProvider = { Self.testKEM() }

        establish(mesh, a, b)
        let aIsInitiator = role(a, with: b) == .initiator
        let initiator = aIsInitiator ? a : b
        let responder = aIsInitiator ? b : a
        let responderIndex = aIsInitiator ? 1 : 0
        let generation = try #require(initiator.service.noiseService.sessionGeneration(for: responder.service.myPeerID))

        // The first init was lost and the retry timer then found the peer
        // out of reach, so the attempt paused.
        let paused = initiator.service.hybridRekeyAttempts.update(
            for: responder.service.myPeerID,
            generation: generation
        ) { attempt in
            // A real pause leaves no live timer chain behind.
            attempt.paused = true
            attempt.timerToken = UUID()
            return true
        }
        #expect(paused)
        dropping.value = false

        // The peer comes back and only announces; no encrypted traffic.
        responder.service._test_resetAnnounceThrottle()
        mesh.forceAnnounce(from: responderIndex)
        mesh.settleUntil { status(a, with: b) == .hybrid && status(b, with: a) == .hybrid }
        #expect(status(a, with: b) == .hybrid)
        #expect(status(b, with: a) == .hybrid)
        // The same session upgraded through the resumed attempt.
        #expect(initiator.service.noiseService.sessionGeneration(for: responder.service.myPeerID) == generation)
        #expect(initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID)?.initsSent == 2)
    }
}

/// Lets the first matching packet through and holds or drops later ones.
private final class PacketHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = 0
    private var _held: BitchatPacket?

    var held: BitchatPacket? {
        lock.withLock { _held }
    }

    func passFirstHoldSecond(_ packet: BitchatPacket) -> BitchatPacket? {
        lock.withLock {
            seen += 1
            if seen == 2 {
                _held = packet
                return nil
            }
            return packet
        }
    }

    func passFirstDropRest(_ packet: BitchatPacket) -> BitchatPacket? {
        lock.withLock {
            seen += 1
            return seen == 1 ? packet : nil
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// Captures decrypted private messages and any hybrid control payload that
/// (incorrectly) escapes to the UI layer.
private final class PrivatePayloadCapture: TransportEventDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var contents: [String] = []
    private var hybridControlEvents = 0

    func didReceiveTransportEvent(_ event: TransportEvent) {
        guard case let .noisePayloadReceived(_, type, payload, _) = event else { return }
        lock.lock()
        defer { lock.unlock() }
        if type.isHybridRekeyControl {
            hybridControlEvents += 1
        } else if type == .privateMessage,
                  let packet = PrivateMessagePacket.decode(from: payload) {
            contents.append(packet.content)
        }
    }

    var hybridControlEventCount: Int {
        lock.withLock { hybridControlEvents }
    }

    private func count(content: String) -> Int {
        lock.withLock { contents.filter { $0 == content }.count }
    }

    func drainedCount(content: String, drains: Int = 50) async -> Int {
        for _ in 0..<drains {
            if count(content: content) > 0 { break }
            await MainActor.run {}
        }
        return count(content: content)
    }
}
