//
// ForgedCopyDedupTests.swift
// bitchatTests
//
// A copy of a packet that cannot pass the checks for its type must not
// stand in for the real packet in duplicate suppression: the real one is
// still accepted and relayed when it arrives afterwards.
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct ForgedCopyDedupTests {
    /// author — near relay — far relay — reader, with a bystander beside the
    /// far relay. An unsigned copy of the author's message enters at the
    /// bystander inside a single broadcast fragment. Fragments relay after
    /// 8–25 ms and a relay with three peers holds a public message for at
    /// least 60 ms, so the copy reaches the far relay before the message.
    @Test
    func unsignedCopyInAFasterFragmentDoesNotSuppressThePublicMessage() async throws {
        let mesh = SimulatedMesh()
        let author = mesh.addNode(nickname: "author")
        let nearRelay = mesh.addNode(nickname: "near-relay")
        let farRelay = mesh.addNode(nickname: "far-relay")
        let reader = mesh.addNode(nickname: "reader")
        let bystander = mesh.addNode(nickname: "bystander")
        mesh.addNode(nickname: "leaf")
        mesh.connect(0, 1)
        mesh.connect(1, 2)
        mesh.connect(2, 3)
        mesh.connect(4, 2)
        // A third peer puts the near relay in the 60–150 ms relay band.
        mesh.connect(5, 1)
        Self.settleDiscovery(mesh)
        try #require(nearRelay.service.getConnectedPeers().count == 3)

        let atFarRelay = PublicMessageCapture()
        farRelay.service.eventDelegate = atFarRelay
        let atReader = PublicMessageCapture()
        reader.service.eventDelegate = atReader

        let content = "meet at the north gate"
        let alreadyEmitted = mesh.emittedPackets(from: 0).count
        author.service.sendMessage(content, mentions: [])
        mesh.pump()
        let genuine = try #require(mesh.emittedPackets(from: 0).dropFirst(alreadyEmitted).first {
            $0.type == MessageType.message.rawValue
        })
        try #require(genuine.signature != nil)

        let unsignedCopy = Self.copy(of: genuine, signature: nil, recipientID: genuine.recipientID)
        let train = try Self.oneFragmentBroadcastTrain(carrying: unsignedCopy)
        bystander.service._test_ingestFrame(train, link: .central("SIM-DEVICE-THAT-NEVER-ANNOUNCED"))
        mesh.pump()

        // The bystander's fragment relay is due; the near relay still holds
        // the message.
        mesh.advanceTime(by: 0.05)
        // Now the message leaves the near relay and travels on.
        mesh.advanceTime(by: 2)
        mesh.advanceTime(by: 2)
        mesh.advanceTime(by: 2)

        #expect(await atFarRelay.count(of: content) == 1)
        #expect(await atReader.count(of: content) == 1)
    }

    enum PrivateCopy: CaseIterable, Sendable {
        /// Same sender, timestamp and ciphertext, addressed to someone else.
        case readdressed
        /// The packet itself, byte for byte.
        case exact
    }

    /// sender — three relays — recipient, with a bystander beside the last
    /// relay. A copy of the private packet enters at the bystander inside a
    /// single broadcast fragment. It needs one fragment relay to reach the
    /// last relay; the packet itself needs two directed relays.
    @Test(arguments: PrivateCopy.allCases)
    func copyOfAPrivatePacketInABroadcastFragmentDoesNotStopItsRelay(_ kind: PrivateCopy) throws {
        let mesh = SimulatedMesh()
        let sender = mesh.addNode(nickname: "sender")
        let firstRelay = mesh.addNode(nickname: "first-relay")
        mesh.addNode(nickname: "second-relay")
        mesh.addNode(nickname: "last-relay")
        let recipient = mesh.addNode(nickname: "recipient")
        let bystander = mesh.addNode(nickname: "bystander")
        mesh.connect(0, 1)
        mesh.connect(1, 2)
        mesh.connect(2, 3)
        mesh.connect(3, 4)
        mesh.connect(5, 3)
        Self.settleDiscovery(mesh)

        // Relays cannot read a private packet, so opaque bytes serve.
        let genuine = BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: sender.service.myPeerIDData,
            recipientID: recipient.service.myPeerIDData,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data((0..<96).map { _ in UInt8.random(in: 0...255) }),
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )
        firstRelay.service._test_ingestFrame(genuine, link: .central(mesh.linkUUID(from: 0, at: 1)))
        mesh.pump()

        let copy: BitchatPacket
        switch kind {
        case .readdressed:
            copy = Self.copy(of: genuine, signature: nil, recipientID: Data(repeating: 0xAB, count: 8))
        case .exact:
            copy = genuine
        }
        let train = try Self.oneFragmentBroadcastTrain(carrying: copy)
        bystander.service._test_ingestFrame(train, link: .central("SIM-DEVICE-THAT-NEVER-ANNOUNCED"))
        mesh.pump()

        // Long enough for the bystander's fragment relay (25 ms at most),
        // too short for two directed relays (20 ms each at least).
        mesh.advanceTime(by: 0.03)
        for _ in 0..<4 {
            mesh.advanceTime(by: 2)
        }

        let lastRelayForwardedIt = mesh.emittedPackets(from: 3).contains {
            $0.type == MessageType.noiseEncrypted.rawValue
                && $0.payload == genuine.payload
                && $0.recipientID == genuine.recipientID
        }
        #expect(lastRelayForwardedIt)
    }

    /// A relay with three peers drops its pending relay when another
    /// neighbour delivers the same broadcast. An unsigned copy is not the
    /// same broadcast.
    @Test
    func unsignedCopyFromAnotherNeighbourDoesNotCancelThePendingRelay() {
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

        let genuine = alice.service.signPacketForBroadcast(BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: alice.service.myPeerIDData,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data("keep relaying".utf8),
            signature: nil,
            ttl: 5
        ))
        hub.service._test_ingestFrame(genuine, link: .central(mesh.linkUUID(from: 1, at: 0)))
        mesh.pump()
        let unsignedCopy = Self.copy(of: genuine, signature: nil, recipientID: genuine.recipientID)
        hub.service._test_ingestFrame(unsignedCopy, link: .central(mesh.linkUUID(from: 2, at: 0)))
        mesh.pump()
        mesh.advanceTime(by: 2)

        let relayed = mesh.emittedPackets(from: 0).filter {
            $0.type == MessageType.message.rawValue && $0.payload == genuine.payload
        }
        #expect(relayed.count == 1)
        #expect(relayed.allSatisfy { $0.signature == genuine.signature })
    }

    // MARK: - Helpers

    /// Announces, then advances until a full window passes with no new
    /// frames, so discovery traffic is over before a test starts timing.
    private static func settleDiscovery(_ mesh: SimulatedMesh) {
        mesh.announceAll()
        var settled = mesh.deliveredFrameCount
        for _ in 0..<20 {
            mesh.advanceTime(by: 2)
            let now = mesh.deliveredFrameCount
            if now == settled { break }
            settled = now
        }
    }

    private static func copy(of packet: BitchatPacket, signature: Data?, recipientID: Data?) -> BitchatPacket {
        BitchatPacket(
            type: packet.type,
            senderID: packet.senderID,
            recipientID: recipientID,
            timestamp: packet.timestamp,
            payload: packet.payload,
            signature: signature,
            ttl: packet.ttl,
            version: packet.version,
            route: packet.route
        )
    }

    /// One broadcast fragment that holds the whole of `inner`: 8-byte
    /// fragment ID, index 0 of 1, the inner type, then the inner frame.
    private static func oneFragmentBroadcastTrain(carrying inner: BitchatPacket) throws -> BitchatPacket {
        let innerFrame = try #require(inner.toBinaryData(padding: false))
        var payload = Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        payload.append(contentsOf: [0, 0, 0, 1, inner.type])
        payload.append(innerFrame)
        return BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: Data((0..<8).map { _ in UInt8.random(in: 1...254) }),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: TransportConfig.messageTTLDefault
        )
    }
}

/// Counts public messages a node delivered to its app layer. Delivery
/// crosses the main actor, so a count first drains that hop: a bounded
/// number of main-actor turns on an already quiet mesh, never a wall-clock
/// wait.
private final class PublicMessageCapture: TransportEventDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var contents: [String] = []

    func didReceiveTransportEvent(_ event: TransportEvent) {
        guard case let .publicMessageReceived(_, _, content, _, _, _) = event else { return }
        lock.withLock { contents.append(content) }
    }

    func count(of content: String, drains: Int = 50) async -> Int {
        for _ in 0..<drains {
            if current(content) > 0 { break }
            await MainActor.run {}
        }
        return current(content)
    }

    private func current(_ content: String) -> Int {
        lock.withLock { contents.filter { $0 == content }.count }
    }
}
