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

    /// `hybridRekeyResponse` ciphertext: type byte + response header +
    /// X-Wing ciphertext + nonce/tag (the stand-in KEM pads to this size).
    private static let responseCiphertextSize = 1 + NoiseHybridRekeyResponsePacket.headerLength
        + XWingNoiseHybridKEM.ciphertextByteCount + NoiseSecurityConstants.transportCiphertextOverhead

    private static func isResponsePacket(_ packet: BitchatPacket) -> Bool {
        packet.type == MessageType.noiseEncrypted.rawValue && packet.payload.count == responseCiphertextSize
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

    /// Advances through every init wait, so an unanswered attempt ends.
    private func spendInitBudget(_ mesh: SimulatedMesh) {
        for initsSent in 1...TransportConfig.hybridRekeyMaxInitAttempts {
            mesh.advanceTime(by: TransportConfig.hybridRekeyInitWaitSeconds(afterInit: initsSent))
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
        mesh.advanceTime(by: TransportConfig.hybridRekeyFirstInitRetrySeconds)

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
    func withdrawnOfferIsNeverAnswered() throws {
        // Drop the first init so the responder can withdraw before any
        // init reaches it.
        let dropUpgradeTraffic = LockedFlag()
        dropUpgradeTraffic.value = true
        let mesh = SimulatedMesh(packetTransform: { packet in
            dropUpgradeTraffic.value && Self.isUpgradeKeyPacket(packet) ? nil : packet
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

        // The responder's user turns the feature off; later inits get through.
        (aIsInitiator ? bobOffers : aliceOffers).value = false
        responder.service.refreshHybridRekeyPreference()
        mesh.pump()
        dropUpgradeTraffic.value = false
        spendInitBudget(mesh)

        // The responder never answered, so the attempt ended and the
        // session stays classical.
        #expect(mesh.emittedPackets(from: responderIndex).filter(Self.isUpgradeKeyPacket).isEmpty)
        let attempt = try #require(initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID))
        #expect(attempt.abandoned)
        #expect(attempt.initsSent == TransportConfig.hybridRekeyMaxInitAttempts)
        #expect(status(initiator, with: responder) == .classical)
        #expect(status(responder, with: initiator) == .classical)
    }

    @Test
    func initiatorTurningOffEndsTheAttemptForThisSession() throws {
        let dropUpgradeTraffic = LockedFlag()
        dropUpgradeTraffic.value = true
        let mesh = SimulatedMesh(packetTransform: { packet in
            dropUpgradeTraffic.value && Self.isUpgradeKeyPacket(packet) ? nil : packet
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
        let initiatorIndex = aIsInitiator ? 0 : 1
        let initiatorOffers = aIsInitiator ? aliceOffers : bobOffers

        // The initiator's user turns it off while the first init is lost.
        initiatorOffers.value = false
        initiator.service.refreshHybridRekeyPreference()
        mesh.pump()
        let withdrawn = try #require(initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID))
        #expect(withdrawn.abandoned)
        #expect(withdrawn.initsSent == 1)

        // Turning it back on does not start a second attempt in this
        // session; the next handshake will.
        dropUpgradeTraffic.value = false
        initiatorOffers.value = true
        initiator.service.refreshHybridRekeyPreference()
        mesh.pump()
        spendInitBudget(mesh)
        #expect(initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID)?.initsSent == 1)
        #expect(mesh.emittedPackets(from: initiatorIndex).filter(Self.isUpgradeKeyPacket).count == 1)
        #expect(status(a, with: b) == .classical)
        #expect(status(b, with: a) == .classical)
    }

    @Test
    func lostInitsEndTheAttemptAndSessionStaysClassical() async {
        let dropUpgradeTraffic = LockedFlag()
        dropUpgradeTraffic.value = true
        let mesh = SimulatedMesh(packetTransform: { packet in
            dropUpgradeTraffic.value && Self.isUpgradeKeyPacket(packet) ? nil : packet
        })
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        a.service.hybridRekeyKEMProvider = { Self.testKEM() }
        b.service.hybridRekeyKEMProvider = { Self.testKEM() }
        let bobEvents = PrivatePayloadCapture()
        b.service.eventDelegate = bobEvents

        establish(mesh, a, b)
        spendInitBudget(mesh)
        // Every init was lost: the attempt ended, it is not stuck.
        let aIsInitiator = role(a, with: b) == .initiator
        let initiator = aIsInitiator ? a : b
        let responder = aIsInitiator ? b : a
        let attempt = initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID)
        #expect(attempt?.abandoned == true)
        #expect(attempt?.initsSent == TransportConfig.hybridRekeyMaxInitAttempts)

        // Nothing retries later in this session, and messages still flow.
        dropUpgradeTraffic.value = false
        mesh.advanceTime(by: 600)
        #expect(initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID)?.initsSent
            == TransportConfig.hybridRekeyMaxInitAttempts)
        #expect(status(a, with: b) == .classical)
        #expect(status(b, with: a) == .classical)
        sendPrivate("classical after a failed upgrade", from: a, to: b)
        mesh.pump()
        #expect(await bobEvents.drainedCount(content: "classical after a failed upgrade") == 1)
    }

    @Test
    func answersSlowerThanTheFirstRetryStillComplete() throws {
        // Every response reaches the initiator 9 s after it was sent: after
        // the first retry (8 s) replaced the key pair it answers. Doubling
        // waits leave the second init's answer time to arrive.
        let delay = DelayedPackets(by: 9, matching: Self.isResponsePacket)
        let mesh = SimulatedMesh(packetTransform: { delay.intercept($0) })
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        a.service.hybridRekeyKEMProvider = { Self.testKEM() }
        b.service.hybridRekeyKEMProvider = { Self.testKEM() }
        delay.setClock { a.scheduler.currentTime }

        establish(mesh, a, b)
        let aIsInitiator = role(a, with: b) == .initiator
        let initiator = aIsInitiator ? a : b
        let responder = aIsInitiator ? b : a
        let initiatorIndex = aIsInitiator ? 0 : 1
        let responderIndex = aIsInitiator ? 1 : 0
        let link = BLEIngressLinkID.central(mesh.linkUUID(from: responderIndex, at: initiatorIndex))

        for _ in 0..<60 {
            if status(a, with: b) == .hybrid && status(b, with: a) == .hybrid { break }
            mesh.advanceTime(by: 1)
            for packet in delay.takeDue() {
                initiator.service._test_ingestFrame(packet, link: link)
            }
            mesh.pump()
        }
        #expect(status(a, with: b) == .hybrid)
        #expect(status(b, with: a) == .hybrid)
        let attempt = try #require(initiator.service.hybridRekeyAttempts.attempt(for: responder.service.myPeerID))
        #expect(attempt.initsSent == 2)
        #expect(!attempt.abandoned)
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
    func allConfirmationsLostKeepsBothSidesOnClassicalKeys() async {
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
        // Spend the whole confirmation budget.
        for _ in 0..<TransportConfig.hybridRekeyMaxConfirmTransmissions {
            mesh.advanceTime(by: TransportConfig.hybridRekeyConfirmRetryIntervalSeconds)
        }
        dropConfirms.value = false
        mesh.advanceTime(by: 600)

        // Neither side switched, nothing retries, and ordinary traffic
        // still flows both ways on the classical keys.
        #expect(status(a, with: b) != .hybrid)
        #expect(status(b, with: a) != .hybrid)
        sendPrivate("still classical", from: a, to: b)
        sendPrivate("still classical back", from: b, to: a)
        mesh.pump()
        #expect(await bobEvents.drainedCount(content: "still classical") == 1)
        #expect(await aliceEvents.drainedCount(content: "still classical back") == 1)
        #expect(status(a, with: b) != .hybrid)
        #expect(status(b, with: a) != .hybrid)
    }
}

/// Holds matching packets and releases each once `delay` seconds of the
/// test clock have passed since it was sent.
private final class DelayedPackets: @unchecked Sendable {
    private let lock = NSLock()
    private let delay: TimeInterval
    private let matches: (BitchatPacket) -> Bool
    private var clock: () -> TimeInterval = { 0 }
    private var held: [(sentAt: TimeInterval, packet: BitchatPacket)] = []

    init(by delay: TimeInterval, matching matches: @escaping (BitchatPacket) -> Bool) {
        self.delay = delay
        self.matches = matches
    }

    func setClock(_ clock: @escaping () -> TimeInterval) {
        lock.withLock { self.clock = clock }
    }

    func intercept(_ packet: BitchatPacket) -> BitchatPacket? {
        guard matches(packet) else { return packet }
        lock.withLock { held.append((clock(), packet)) }
        return nil
    }

    func takeDue() -> [BitchatPacket] {
        lock.withLock {
            let now = clock()
            let due = held.filter { now - $0.sentAt >= delay }.map(\.packet)
            held.removeAll { now - $0.sentAt >= delay }
            return due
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
