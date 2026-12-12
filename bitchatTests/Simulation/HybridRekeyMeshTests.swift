import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// End-to-end hybrid post-quantum upgrade over two real `BLEService`
/// engines: announce, Noise XX, authenticated peer state, the four-message
/// upgrade, and ordinary private messaging afterwards.
@Suite(.serialized)
struct HybridRekeyMeshTests {
    /// X-Wing where the OS has it; otherwise the X25519 stand-in, which
    /// exercises the identical transport plumbing.
    private static func testKEM() -> NoiseHybridKEM {
        XWingNoiseHybridKEM.makeIfSupported() ?? X25519TestKEM()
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
        mesh.settleUntil {
            a.service.noiseService.hybridRekeyStatus(for: b.service.myPeerID) == .hybrid
                && b.service.noiseService.hybridRekeyStatus(for: a.service.myPeerID) == .hybrid
        }
        #expect(a.service.noiseService.hybridRekeyStatus(for: b.service.myPeerID) == .hybrid)
        #expect(b.service.noiseService.hybridRekeyStatus(for: a.service.myPeerID) == .hybrid)

        a.service.sendPrivateMessage(
            "after upgrade",
            to: b.service.myPeerID,
            recipientNickname: "bob",
            messageID: UUID().uuidString
        )
        b.service.sendPrivateMessage(
            "reply after upgrade",
            to: a.service.myPeerID,
            recipientNickname: "alice",
            messageID: UUID().uuidString
        )
        mesh.pump()

        #expect(await bobEvents.drainedCount(content: "after upgrade") == 1)
        #expect(await aliceEvents.drainedCount(content: "reply after upgrade") == 1)
        // Upgrade control stays inside the transport.
        #expect(aliceEvents.hybridControlEventCount == 0)
        #expect(bobEvents.hybridControlEventCount == 0)
    }

    @Test
    func peerWithoutOptInStaysClassicalAndMessagingWorks() async {
        let mesh = SimulatedMesh()
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        a.service.hybridRekeyKEMProvider = { Self.testKEM() }
        b.service.hybridRekeyKEMProvider = { nil }
        let bobEvents = PrivatePayloadCapture()
        b.service.eventDelegate = bobEvents

        establish(mesh, a, b)
        // Give any (unwanted) upgrade traffic and retries time to run.
        for _ in 0..<4 {
            mesh.advanceTime(by: TransportConfig.hybridRekeyInitRetryIntervalSeconds)
        }

        #expect(a.service.noiseService.hybridRekeyStatus(for: b.service.myPeerID) == .classical)
        #expect(b.service.noiseService.hybridRekeyStatus(for: a.service.myPeerID) == .classical)

        a.service.sendPrivateMessage(
            "classical hello",
            to: b.service.myPeerID,
            recipientNickname: "bob",
            messageID: UUID().uuidString
        )
        mesh.pump()
        #expect(await bobEvents.drainedCount(content: "classical hello") == 1)
    }

    @Test
    func enablingMidSessionUpgradesLiveSession() async {
        let mesh = SimulatedMesh()
        let a = mesh.addNode(nickname: "alice")
        let b = mesh.addNode(nickname: "bob")
        let enabled = LockedFlag()
        a.service.hybridRekeyKEMProvider = { Self.testKEM() }
        b.service.hybridRekeyKEMProvider = { enabled.value ? Self.testKEM() : nil }

        establish(mesh, a, b)
        mesh.pump()
        #expect(b.service.noiseService.hybridRekeyStatus(for: a.service.myPeerID) == .classical)

        // Bob opts in while the session is live; either Noise role converges.
        enabled.value = true
        a.service.refreshHybridRekeyPreference()
        b.service.refreshHybridRekeyPreference()
        mesh.settleUntil {
            a.service.noiseService.hybridRekeyStatus(for: b.service.myPeerID) == .hybrid
                && b.service.noiseService.hybridRekeyStatus(for: a.service.myPeerID) == .hybrid
        }
        #expect(a.service.noiseService.hybridRekeyStatus(for: b.service.myPeerID) == .hybrid)
        #expect(b.service.noiseService.hybridRekeyStatus(for: a.service.myPeerID) == .hybrid)
    }

    @Test
    func lostInitsAbandonThenRestartAfterBackoff() {
        // X-Wing inits are the only Noise packets over 1 KB in this exchange.
        let dropUpgradeTraffic = LockedFlag()
        dropUpgradeTraffic.value = true
        let mesh = SimulatedMesh(packetTransform: { packet in
            if dropUpgradeTraffic.value,
               packet.type == MessageType.noiseEncrypted.rawValue,
               packet.payload.count > 1000 {
                return nil
            }
            return packet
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
        #expect(a.service.noiseService.hybridRekeyStatus(for: b.service.myPeerID) == .classical)
        #expect(b.service.noiseService.hybridRekeyStatus(for: a.service.myPeerID) == .classical)

        dropUpgradeTraffic.value = false
        mesh.advanceTime(by: TransportConfig.hybridRekeyRestartBackoffSeconds)
        mesh.settleUntil {
            a.service.noiseService.hybridRekeyStatus(for: b.service.myPeerID) == .hybrid
                && b.service.noiseService.hybridRekeyStatus(for: a.service.myPeerID) == .hybrid
        }
        #expect(a.service.noiseService.hybridRekeyStatus(for: b.service.myPeerID) == .hybrid)
        #expect(b.service.noiseService.hybridRekeyStatus(for: a.service.myPeerID) == .hybrid)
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
