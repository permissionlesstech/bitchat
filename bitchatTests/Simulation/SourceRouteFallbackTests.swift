//
// SourceRouteFallbackTests.swift
// bitchatTests
//
// A source route stays in use only while the recipient shows that routed
// traffic reaches it. Packets that merely name the recipient as their sender
// show nothing: anyone can write that field.
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct SourceRouteFallbackTests {
    /// Traffic that reaches the sender while the hop swallows its routed
    /// messages, and that the recipient did not send in answer to them.
    enum UnprovenTraffic: CaseIterable, Sendable {
        /// An unsigned packet with the recipient's ID in the sender field.
        case forgedSender
        /// The recipient's own announce, relayed by the hop.
        case relayedAnnounce
    }

    @Test(arguments: UnprovenTraffic.allCases)
    func hopThatSwallowsRoutedMessagesLosesTheRoute(despite traffic: UnprovenTraffic) async throws {
        let line = try await RoutedLine()
        line.hopStartsSwallowingRoutedPackets()

        let first = line.sendPrivateMessage(id: "first")
        #expect(!first.isEmpty)
        #expect(first.allSatisfy { $0.route == [line.hopRoutingData] })
        #expect(await !line.recipientReceived("first"))

        switch traffic {
        case .forgedSender:
            line.hopInjectsPacketNamingRecipientAsSender()
        case .relayedAnnounce:
            line.recipientAnnounces()
        }

        // The first message was never acknowledged, so the next one floods
        // and reaches the recipient through the hop's ordinary relay.
        let second = line.sendPrivateMessage(id: "second")
        #expect(!second.isEmpty)
        #expect(second.allSatisfy { $0.route == nil })
        #expect(await line.recipientReceived("second"))
    }

    @Test
    func recipientDeliveryReceiptKeepsTheRoute() async throws {
        let line = try await RoutedLine()

        let first = line.sendPrivateMessage(id: "first")
        #expect(first.allSatisfy { $0.route == [line.hopRoutingData] })
        #expect(await line.recipientReceived("first"))
        line.recipientSendsDeliveryReceipt(for: "first")

        let second = line.sendPrivateMessage(id: "second")
        #expect(!second.isEmpty)
        #expect(second.allSatisfy { $0.route == [line.hopRoutingData] })
        #expect(await line.recipientReceived("second"))
    }
}

/// sender — hop — recipient, with a Noise session between the two ends and
/// a confirmed source route through the hop.
private final class RoutedLine {
    private let mesh: SimulatedMesh
    private let hopDrop: RoutedPacketDrop
    private let sender: BLEService
    private let recipient: BLEService
    private let received: PrivateMessageCapture
    private var seenPayloads = Set<Data>()
    let hopRoutingData: Data

    init() async throws {
        let hopDrop = RoutedPacketDrop()
        let mesh = SimulatedMesh(packetTransform: { hopDrop.filter($0) })
        let sender = mesh.addNode(nickname: "sender").service
        let hop = mesh.addNode(nickname: "hop").service
        let recipient = mesh.addNode(nickname: "recipient").service
        let received = PrivateMessageCapture()
        mesh.connect(0, 1)
        mesh.connect(1, 2)
        recipient.eventDelegate = received
        self.mesh = mesh
        self.hopDrop = hopDrop
        self.sender = sender
        self.recipient = recipient
        self.received = received
        hopRoutingData = try #require(hop.myPeerID.routingData)

        // The second announce round carries each node's neighbours, which
        // confirms both edges of the path.
        mesh.announceAll()
        mesh.advanceTime(by: 2)
        mesh.announceAll()
        mesh.advanceTime(by: 2)
        try #require(sender.computeRoute(to: recipient.myPeerID) == [hopRoutingData])
        try #require(!sender.isPeerConnected(recipient.myPeerID))

        // A first message brings up the Noise session across the hop.
        _ = sendPrivateMessage(id: "warm-up")
        mesh.settleUntil {
            sender.canDeliverSecurely(to: recipient.myPeerID)
                && recipient.canDeliverSecurely(to: sender.myPeerID)
        }
        mesh.advanceTime(by: 2)
        mesh.advanceTime(by: 2)
        try #require(await recipientReceived("warm-up"))

        // The route health cache reads the system clock, which the manual
        // scheduler cannot move. With a zero window, a routed send that is
        // still unconfirmed at the next routing decision counts as failed.
        // Replacing the cache also forgets the warm-up traffic.
        sender.onEngine {
            sender.engine.sourceRouteFailures = BLESourceRouteFailureCache(config: .init(
                confirmationWindowSeconds: 0,
                suppressionSeconds: TestConstants.unlosableInterval
            ))
        }
    }

    /// Sends one private message and returns the packets the sender put on
    /// the wire for it.
    func sendPrivateMessage(id: String) -> [BitchatPacket] {
        let alreadyEmitted = mesh.emittedPackets(from: 0).count
        sender.sendPrivateMessage("text \(id)", to: recipient.myPeerID, messageID: id)
        mesh.pump()
        let packets = mesh.emittedPackets(from: 0).dropFirst(alreadyEmitted).filter {
            $0.type == MessageType.noiseEncrypted.rawValue && !seenPayloads.contains($0.payload)
        }
        seenPayloads.formUnion(packets.map(\.payload))
        // Relay jitter at the hop, then the same again for anything it causes.
        mesh.advanceTime(by: 2)
        mesh.advanceTime(by: 2)
        return Array(packets)
    }

    func recipientReceived(_ messageID: String) async -> Bool {
        await received.contains(messageID)
    }

    func hopStartsSwallowingRoutedPackets() {
        hopDrop.start()
    }

    func hopInjectsPacketNamingRecipientAsSender() {
        let forged = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: recipient.myPeerIDData,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data("anyone can write the sender field".utf8),
            signature: nil,
            ttl: 3
        )
        sender._test_ingestFrame(forged, link: .central(mesh.linkUUID(from: 1, at: 0)))
        mesh.pump()
    }

    func recipientAnnounces() {
        recipient._test_resetAnnounceThrottle()
        mesh.forceAnnounce(from: 2)
        mesh.advanceTime(by: 2)
        mesh.advanceTime(by: 2)
    }

    /// The app layer answers a private message with a delivery receipt.
    func recipientSendsDeliveryReceipt(for messageID: String) {
        recipient.sendDeliveryAck(for: messageID, to: sender.myPeerID)
        mesh.pump()
        mesh.advanceTime(by: 2)
        mesh.advanceTime(by: 2)
    }
}

/// Stands in for a hop that forwards nothing it was asked to route. The
/// hop's own copy of a routed packet is the one with a hop already spent.
private final class RoutedPacketDrop: @unchecked Sendable {
    private let lock = NSLock()
    private var isDropping = false

    func start() {
        lock.withLock { isDropping = true }
    }

    func filter(_ packet: BitchatPacket) -> BitchatPacket? {
        let dropping = lock.withLock { isDropping }
        guard dropping,
              packet.route?.isEmpty == false,
              packet.ttl < TransportConfig.messageTTLDefault else {
            return packet
        }
        return nil
    }
}

/// Collects the IDs of private messages a node decrypted. Delivery crosses
/// the main actor, so a check first drains that hop: a bounded number of
/// main-actor turns on an already quiet mesh, never a wall-clock wait.
private final class PrivateMessageCapture: TransportEventDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var messageIDs = Set<String>()

    func didReceiveTransportEvent(_ event: TransportEvent) {
        guard case let .noisePayloadReceived(_, type, payload, _) = event,
              type == .privateMessage,
              let message = PrivateMessagePacket.decode(from: payload) else {
            return
        }
        lock.withLock { _ = messageIDs.insert(message.messageID) }
    }

    func contains(_ messageID: String, drains: Int = 50) async -> Bool {
        for _ in 0..<drains {
            if lock.withLock({ messageIDs.contains(messageID) }) { return true }
            await MainActor.run {}
        }
        return lock.withLock { messageIDs.contains(messageID) }
    }
}
