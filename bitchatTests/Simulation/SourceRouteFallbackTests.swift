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

    /// What the sender has for the recipient before the two hold a session.
    /// Nothing answers either by name, so neither starts a wait of its own.
    enum ControlPayload: CaseIterable, Sendable {
        case readReceipt
        case deliveryReceipt
    }

    /// The side that starts a handshake writes its last message and holds a
    /// session from then on. That the message left says nothing about
    /// whether the recipient read it.
    @Test(arguments: ControlPayload.allCases)
    func hopThatSwallowsTheLastHandshakeMessageLosesTheRoute(behind payload: ControlPayload) async throws {
        let line = try await RoutedLine(withSession: false)
        line.hopSwallowsWhatTheSenderRoutesAfterAHandshakeOpening()

        let queued = line.send(payload, id: "queued")
        let handshake = line.senderHandshakeMessages
        try #require(handshake.count == 2)
        try #require(handshake.allSatisfy { $0.route == [line.hopRoutingData] })
        try #require(line.senderHoldsSession)
        try #require(!line.recipientHoldsSession)
        #expect(!queued.isEmpty)
        #expect(queued.allSatisfy { $0.route == [line.hopRoutingData] })

        line.confirmationWindowPasses()

        // The recipient sent nothing under the new session, so the next
        // send floods.
        let next = line.send(payload, id: "next")
        #expect(!next.isEmpty)
        #expect(next.allSatisfy { $0.route == nil })
    }

    /// A recipient with nothing to say still sends its authenticated peer
    /// state as soon as it has read the last handshake message.
    @Test
    func recipientTrafficUnderTheNewSessionKeepsTheRoute() async throws {
        let line = try await RoutedLine(withSession: false)

        let queued = line.send(.readReceipt, id: "queued")
        let handshake = line.senderHandshakeMessages
        try #require(handshake.count == 2)
        try #require(handshake.allSatisfy { $0.route == [line.hopRoutingData] })
        try #require(line.senderHoldsSession)
        try #require(line.recipientStateReachesSender())
        #expect(!queued.isEmpty)

        line.confirmationWindowPasses()

        let next = line.send(.readReceipt, id: "next")
        #expect(!next.isEmpty)
        #expect(next.allSatisfy { $0.route == [line.hopRoutingData] })
    }
}

/// sender — hop — recipient, with a confirmed source route through the hop
/// and, unless a test asks to bring it up itself, a Noise session between
/// the two ends.
private final class RoutedLine {
    private let mesh: SimulatedMesh
    private let hopDrop: RoutedPacketDrop
    private let sender: BLEService
    private let recipient: BLEService
    private let received: PrivateMessageCapture
    private let routeClock = RouteClock()
    private var seenPayloads = Set<Data>()
    let hopRoutingData: Data

    /// Without a session the handshake between the two ends is left to the
    /// test, and so is the time the sender's route health cache reads.
    init(withSession: Bool = true) async throws {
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

        guard withSession else {
            // The production window, on a clock that moves only when the
            // test says so: no wait runs out while a handshake is stepped.
            sender.onEngine { [routeClock] in
                sender.engine.sourceRouteFailures = BLESourceRouteFailureCache(clock: { routeClock.now })
            }
            return
        }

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

    /// Hands the sender one control payload and returns the encrypted
    /// packets it put on the wire for the recipient as a result. The first
    /// one starts the handshake and is sent once the sender holds a session.
    func send(_ payload: SourceRouteFallbackTests.ControlPayload, id: String) -> [BitchatPacket] {
        let alreadyEmitted = mesh.emittedPackets(from: 0).count
        switch payload {
        case .readReceipt:
            sender.sendReadReceipt(
                ReadReceipt(originalMessageID: id, readerID: sender.myPeerID, readerNickname: "sender"),
                to: recipient.myPeerID
            )
        case .deliveryReceipt:
            sender.sendDeliveryAck(for: id, to: recipient.myPeerID)
        }
        mesh.pump()
        mesh.settleUntil { senderHoldsSession }
        // Relay jitter at the hop, then the same again for anything it causes.
        mesh.advanceTime(by: 2)
        mesh.advanceTime(by: 2)
        let packets = mesh.emittedPackets(from: 0).dropFirst(alreadyEmitted).filter {
            $0.type == MessageType.noiseEncrypted.rawValue
                && $0.senderID == sender.myPeerIDData
                && $0.recipientID == recipient.myPeerIDData
                && !seenPayloads.contains($0.payload)
        }
        seenPayloads.formUnion(packets.map(\.payload))
        return Array(packets)
    }

    /// The handshake messages the sender wrote for the recipient.
    var senderHandshakeMessages: [BitchatPacket] {
        var seen = Set<Data>()
        return mesh.emittedPackets(from: 0).filter {
            $0.type == MessageType.noiseHandshake.rawValue
                && $0.senderID == sender.myPeerIDData
                && $0.recipientID == recipient.myPeerIDData
                && seen.insert($0.payload).inserted
        }
    }

    var senderHoldsSession: Bool {
        sender.canDeliverSecurely(to: recipient.myPeerID)
    }

    var recipientHoldsSession: Bool {
        recipient.canDeliverSecurely(to: sender.myPeerID)
    }

    /// Runs the mesh until the sender holds the peer state that the
    /// recipient encrypts under the new session. The send policy for private
    /// media is what shows it from outside the transport.
    func recipientStateReachesSender() -> Bool {
        let arrived = { self.sender.privateMediaSendPolicy(to: self.recipient.myPeerID) == .encrypted }
        mesh.settleUntil(arrived)
        return arrived()
    }

    /// Moves the sender's route health clock past the time a routed send
    /// may stay unanswered.
    func confirmationWindowPasses() {
        routeClock.advance(by: 2 * TransportConfig.bleSourceRouteConfirmationWindowSeconds)
    }

    func recipientReceived(_ messageID: String) async -> Bool {
        await received.contains(messageID)
    }

    func hopStartsSwallowingRoutedPackets() {
        hopDrop.start()
    }

    /// The hop still forwards the message that opens a handshake, and all
    /// that the recipient routes back, so the sender gets as far as writing
    /// the last handshake message before the hop swallows what it routes.
    func hopSwallowsWhatTheSenderRoutesAfterAHandshakeOpening() {
        hopDrop.start(afterHandshakeOpeningsFrom: sender.myPeerIDData)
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
    private var sparedOriginator: Data?

    func start() {
        lock.withLock { isDropping = true }
    }

    /// Swallows only what `originator` routes, and of that not the message
    /// that opens a Noise handshake.
    func start(afterHandshakeOpeningsFrom originator: Data) {
        lock.withLock {
            isDropping = true
            sparedOriginator = originator
        }
    }

    func filter(_ packet: BitchatPacket) -> BitchatPacket? {
        let (dropping, originator) = lock.withLock { (isDropping, sparedOriginator) }
        guard dropping,
              packet.route?.isEmpty == false,
              packet.ttl < TransportConfig.messageTTLDefault else {
            return packet
        }
        if let originator {
            let opensHandshake = packet.type == MessageType.noiseHandshake.rawValue
                && packet.payload.count == NoiseSecurityConstants.xxInitialMessageSize
            if packet.senderID != originator || opensHandshake {
                return packet
            }
        }
        return nil
    }
}

/// The instant the sender's route health cache reads. It moves only when a
/// test advances it.
private final class RouteClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now

    var now: ContinuousClock.Instant {
        lock.withLock { instant }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { instant = instant.advanced(by: .seconds(seconds)) }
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
