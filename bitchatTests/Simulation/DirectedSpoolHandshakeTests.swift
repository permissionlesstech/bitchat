import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// A Noise message 1 that waited in the directed spool must not leave it
/// after its initiator timed out (#2273). If it reaches the peer right after
/// a fresh message 1, the peer replaces its responder, the handshake fails
/// at message 3, and the first DM is lost.
@Suite(.serialized)
struct DirectedSpoolHandshakeTests {
    @Test
    func timedOutMessageOneDoesNotReplaceAFreshResponder() async throws {
        let (mesh, sender, receiver) = await onSpoolMeshQueue {
            let mesh = makeWireMesh()
            let sender = mesh.addNode(nickname: "spool-sender")
            let receiver = mesh.addNode(nickname: "spool-receiver")
            mesh.pump()
            return (mesh, sender, receiver)
        }
        let receiverID = receiver.service.myPeerID
        let events = PrivateMessageCapture()
        receiver.service.eventDelegate = events
        func drain() async {
            for _ in 0..<2 {
                await sender.service._test_drainAllPipelines()
                await receiver.service._test_drainAllPipelines()
            }
        }
        func isMessageOne(_ packet: BitchatPacket) -> Bool {
            packet.type == MessageType.noiseHandshake.rawValue
                && packet.payload.count == NoiseSecurityConstants.xxInitialMessageSize
        }

        // Apart: the DM starts a handshake, and with no link its message 1
        // waits in the sender's directed spool.
        sender.service.sendPrivateMessage("first DM", to: receiverID, messageID: "first-dm")
        await drain()
        await onSpoolMeshQueue { mesh.pump() }
        let staleMessageOne = try #require(mesh.emittedPackets(from: 0).first(where: isMessageOne))
        #expect(sender.service.onEngine { sender.service.engine.pendingDirectedRelays.count } == 1)

        // The initiator times out, and the peers stay apart for 12 s.
        #expect(sender.service.noiseService._test_fireOrdinaryInitiatorTimeout(for: receiverID))
        await drain()
        sender.service.onEngine {
            let entries = sender.service.engine.pendingDirectedRelays.drainUnexpired(
                now: ContinuousClock.now,
                window: TransportConfig.bleDirectedSpoolWindowSeconds
            )
            for entry in entries {
                sender.service.engine.pendingDirectedRelays.enqueue(
                    packet: entry.packet,
                    recipient: entry.recipient,
                    messageID: BLEOutboundPacketPolicy.messageID(for: entry.packet),
                    enqueuedAt: entry.enqueuedAt - .seconds(12),
                    ingressPeerID: entry.ingressPeerID
                )
            }
        }

        // The peers meet. The receiver's announce reaches the sender first.
        // The sender starts a fresh handshake, as the router's outbox flush
        // on `.peerConnected` does, and then flushes its spool with its own
        // link-up announce.
        await onSpoolMeshQueue {
            mesh.connect(0, 1)
            receiver.service._test_resetAnnounceThrottle()
            receiver.service._test_forceAnnounce()
            receiver.service._test_fenceEngine()
            mesh.pumpOneRound()
        }
        sender.service.triggerHandshake(with: receiverID)
        await drain()
        sender.service._test_resetAnnounceThrottle()
        sender.service._test_forceAnnounce()
        sender.service.bleQueue.sync { sender.service.engine.flushDirectedSpool() }
        await drain()
        sender.service._test_fenceEngine()

        let deadline = Date().addingTimeInterval(TestConstants.settleTimeout)
        repeat {
            await onSpoolMeshQueue { mesh.pump() }
            await drain()
            if events.received("first-dm") { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        } while Date() < deadline

        #expect(events.received("first-dm"), "The first DM must reach the peer")
        let staleCopies = mesh.emittedPackets(from: 0).filter { $0.payload == staleMessageOne.payload }
        #expect(staleCopies.count == 1, "The timed-out message 1 must not leave the spool again")
    }
}

private final class PrivateMessageCapture: TransportEventDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var messageIDs: [String] = []

    func didReceiveTransportEvent(_ event: TransportEvent) {
        guard case let .noisePayloadReceived(_, type, payload, _) = event,
              type == .privateMessage,
              let message = PrivateMessagePacket.decode(from: payload) else { return }
        lock.withLock { messageIDs.append(message.messageID) }
    }

    func received(_ messageID: String) -> Bool {
        lock.withLock { messageIDs.contains(messageID) }
    }
}

private func onSpoolMeshQueue<T: Sendable>(_ operation: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(returning: operation())
        }
    }
}

/// Round-trips every frame through the wire codec, as a radio would.
private func makeWireMesh() -> SimulatedMesh {
    SimulatedMesh(packetTransform: { packet in
        guard let data = packet.toBinaryData(
            padding: BLEOutboundPacketPolicy.padsBLEFrame(for: packet.type)
        ) else { return nil }
        return BitchatPacket.from(data)
    })
}
