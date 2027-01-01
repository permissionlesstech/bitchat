//
// BridgeMeshSenderPrivacyTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Synchronization
import Testing
@testable import bitchat

/// What the bridge sends to relays must not say which radio device wrote it.
/// The mesh peer ID does not change, so one copy of it next to a rendezvous
/// cell lets anyone who reads the relay follow the device from cell to cell
/// and tie every per-cell key to the radio identity.
@Suite("Bridged copies keep the mesh sender off relays")
@MainActor
struct BridgeMeshSenderPrivacyTests {
    nonisolated private static let firstCell = "u4pruy"
    nonisolated private static let secondCell = "9q8yyk"
    nonisolated private static let meshPeerIDHex = "0011223344556677"

    /// A bridge that records what it publishes and signs with a separate key
    /// per cell, as the real derivation does. Its transport answers with the
    /// tag of a freshly signed radio packet for every message sent.
    @MainActor
    private final class Fixture {
        var locationCell: String? = BridgeMeshSenderPrivacyTests.firstCell
        private(set) var published: [(event: NostrEvent, cell: String)] = []
        private var identities: [String: NostrIdentity] = [:]
        private var nextSignatureByte: UInt8 = 1
        let defaults: UserDefaults
        let service: BridgeService

        init() {
            let suite = "BridgeMeshSenderPrivacyTests-\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            service = BridgeService(defaults: defaults)
            service.publishToRelays = { [weak self] event, cell, _ in
                self?.published.append((event, cell))
            }
            service.relaysConnected = { true }
            service.locationCell = { [weak self] in self?.locationCell }
            service.deriveIdentity = { [weak self] cell in
                guard let self else { throw NostrError.invalidEvent }
                return try self.identity(for: cell)
            }
            service.myNickname = { "tester" }
            service.scheduleTimer = { _, _ in }
            service.sentRadioCopyTag = { [weak self] _, completion in
                completion(self?.tagOfNextRadioPacket())
            }
            service.setEnabled(true)
        }

        func identity(for cell: String) throws -> NostrIdentity {
            if let known = identities[cell] { return known }
            let fresh = try NostrIdentity.generate()
            identities[cell] = fresh
            return fresh
        }

        /// Every radio packet is signed afresh, whoever sends it.
        private func tagOfNextRadioPacket() -> String? {
            defer { nextSignatureByte += 1 }
            return MeshMessageIdentity.radioCopyTag(signature: Data(repeating: nextSignatureByte, count: 64))
        }

        func move(to cell: String) {
            locationCell = cell
            service.refreshRendezvous()
        }

        func events(in cell: String) -> [NostrEvent] {
            published.filter { $0.cell == cell }.map(\.event)
        }
    }

    /// Every tag value of the events except the nickname, which the user
    /// chose to show.
    private static func tagValues(of events: [NostrEvent]) -> Set<String> {
        Set(events.flatMap(\.tags).filter { $0.first != "n" }.flatMap { $0.dropFirst() })
    }

    private static func isMessage(_ event: NostrEvent) -> Bool {
        event.kind == NostrProtocol.EventKind.ephemeralEvent.rawValue
    }

    private static func hasRadioCopyHint(_ event: NostrEvent) -> Bool {
        event.tags.contains { $0.first == "m" }
    }

    @Test func eventsFromTwoCellsShareNothingThatNamesTheDevice() throws {
        let fixture = Fixture()
        let meshPeerID = PeerID(str: Self.meshPeerIDHex)
        let firstSend = Date(timeIntervalSince1970: 1_750_000_000.123)
        let secondSend = firstSend.addingTimeInterval(600)

        fixture.service.bridgeOutgoing(content: "leaving the square", senderPeerID: meshPeerID, timestamp: firstSend)
        fixture.move(to: Self.secondCell)
        fixture.service.bridgeOutgoing(content: "at the river now", senderPeerID: meshPeerID, timestamp: secondSend)

        // Heartbeats and messages alike: everything that went to a relay.
        let first = fixture.events(in: Self.firstCell)
        let second = fixture.events(in: Self.secondCell)
        #expect(first.contains(where: Self.isMessage))
        #expect(second.contains(where: Self.isMessage))
        // The copies still say which radio packet they duplicate.
        #expect(first.contains(where: Self.hasRadioCopyHint))
        #expect(second.contains(where: Self.hasRadioCopyHint))

        for event in first + second {
            let wire = try event.jsonString().lowercased()
            #expect(!wire.contains(Self.meshPeerIDHex), "the event carries the mesh peer ID")
        }
        #expect(
            Self.tagValues(of: first).isDisjoint(with: Self.tagValues(of: second)),
            "a tag value repeats from one cell to the next"
        )
        #expect(Set(first.map(\.pubkey)).isDisjoint(with: Set(second.map(\.pubkey))))
    }

    @Test func publishedEventCarriesNoHashOfTheMeshSender() throws {
        // A hash over the peer ID and fields the event itself shows is no
        // better than the ID: whoever holds a list of peer IDs heard on the
        // radio can test each of them against every event.
        let fixture = Fixture()
        let meshPeerID = PeerID(str: Self.meshPeerIDHex)
        let sentAt = Date(timeIntervalSince1970: 1_750_000_000.123)
        let content = "leaving the square"

        fixture.service.bridgeOutgoing(content: content, senderPeerID: meshPeerID, timestamp: sentAt)

        let message = try #require(fixture.events(in: Self.firstCell).first(where: Self.isMessage))
        let hashOfSender = MeshMessageIdentity.stableID(
            senderIDHex: Self.meshPeerIDHex,
            timestampMs: MeshMessageIdentity.millisecondTimestamp(sentAt),
            content: content
        )
        #expect(!Self.tagValues(of: [message]).contains(hashOfSender))
    }

    @Test func sameWordsAtTheSameInstantGetDifferentTags() throws {
        // Sender, timestamp and content are what an observer may know or
        // guess. The tag must not follow from them: it follows from the
        // signature of the one packet that carried the message.
        let fixture = Fixture()
        let meshPeerID = PeerID(str: Self.meshPeerIDHex)
        let sentAt = Date(timeIntervalSince1970: 1_750_000_000.123)

        fixture.service.bridgeOutgoing(content: "same words", senderPeerID: meshPeerID, timestamp: sentAt)
        fixture.service.bridgeOutgoing(content: "same words", senderPeerID: meshPeerID, timestamp: sentAt)

        let hints = fixture.events(in: Self.firstCell)
            .filter(Self.isMessage)
            .compactMap { $0.tags.first { $0.first == "m" } }
        #expect(hints.count == 2)
        #expect(hints.allSatisfy { $0.count == 2 })
        #expect(Set(hints).count == 2)
    }

    // MARK: - The tag

    @Test func tagIsAHashOfThePacketSignatureAndNothingElse() {
        // Pinned: every platform must derive the same tag from one packet.
        // First 16 bytes of SHA256("bitchat-bridge-radio-copy-v1" || signature).
        #expect(MeshMessageIdentity.radioCopyTag(signature: Data(repeating: 0xAB, count: 64))
            == "5a619f7ce4b4f3ac3fd57046f0ff44a9")
        #expect(MeshMessageIdentity.radioCopyTag(signature: Data((0..<64).map { UInt8($0) }))
            == "1e895a3c8324e342beb13ef6b21010b5")
        // An unsigned packet has no tag: one shared tag for all of them
        // would pair unrelated messages.
        #expect(MeshMessageIdentity.radioCopyTag(signature: Data()) == nil)
    }

    @Test func onlyAWellFormedTagIsAcceptedOrPublished() throws {
        let tag = "5a619f7ce4b4f3ac3fd57046f0ff44a9"
        #expect(MeshMessageIdentity.normalizedRadioCopyTag(tag) == tag)
        #expect(MeshMessageIdentity.normalizedRadioCopyTag(tag.uppercased()) == tag)
        for malformed in [
            "",
            Self.meshPeerIDHex,
            String(tag.dropLast()),
            tag + "0",
            "z" + String(tag.dropFirst())
        ] {
            #expect(MeshMessageIdentity.normalizedRadioCopyTag(malformed) == nil, "\(malformed)")
        }

        // The composer writes a tag or nothing, so a caller that hands it a
        // peer ID by mistake publishes no `m` tag at all.
        let event = try NostrProtocol.createBridgeMeshEvent(
            content: "hi",
            cell: Self.firstCell,
            senderIdentity: NostrIdentity.generate(),
            radioCopyTag: Self.meshPeerIDHex
        )
        #expect(event.tags == [["r", Self.firstCell]])
    }

    @Test func tagStoreKeepsATagOnlyForASignedPacket() {
        let store = BLERadioCopyTagStore(capacity: 2)
        func packet(signature: Data?) -> BitchatPacket {
            BitchatPacket(
                type: MessageType.message.rawValue,
                senderID: Data(hexString: Self.meshPeerIDHex) ?? Data(),
                recipientID: nil,
                timestamp: 1_750_000_000_123,
                payload: Data("hi".utf8),
                signature: signature,
                ttl: 3
            )
        }

        store.record(tagOf: packet(signature: nil), messageID: "unsigned")
        store.record(tagOf: packet(signature: Data(repeating: 0xAB, count: 64)), messageID: "signed")
        #expect(store.tag(forMessageID: "unsigned") == nil)
        #expect(store.tag(forMessageID: "signed") == "5a619f7ce4b4f3ac3fd57046f0ff44a9")

        // Bounded, oldest first out; and a panic wipe leaves nothing.
        store.record(tagOf: packet(signature: Data(repeating: 0x01, count: 64)), messageID: "second")
        store.record(tagOf: packet(signature: Data(repeating: 0x02, count: 64)), messageID: "third")
        #expect(store.tag(forMessageID: "signed") == nil)
        #expect(store.tag(forMessageID: "third") != nil)
        store.removeAll()
        #expect(store.tag(forMessageID: "third") == nil)
    }
}

/// The sender tags its bridged copy from the packet it signed; a receiver
/// derives the tag from the packet it authenticated. Both run in the real
/// engine here, so the two paths must agree on one packet.
@Suite(.serialized)
struct BridgeRadioCopyTagMeshTests {
    @Test func senderAndRadioReceiverDeriveOneTagFromOnePacket() async throws {
        let mesh = SimulatedMesh()
        let alice = mesh.addNode(nickname: "alice")
        let bob = mesh.addNode(nickname: "bob")
        mesh.connect(0, 1)
        mesh.announceAll()
        let receiver = await BridgingReceiver()
        bob.service.eventDelegate = receiver

        let content = "meet at the fountain"
        let sentAt = Date()
        // The ID both the sender's bridge and a receiver derive for it.
        let messageID = MeshMessageIdentity.stableID(
            senderIDHex: alice.service.myPeerID.id,
            timestampMs: MeshMessageIdentity.millisecondTimestamp(sentAt),
            content: content
        )

        // Whatever ID the caller gives its own row (a reaction's is random),
        // the tag is filed under the ID the packet's fields derive.
        alice.service.sendMessage(content, mentions: [], messageID: UUID().uuidString, timestamp: sentAt)
        let sentTag: String? = await withCheckedContinuation { continuation in
            alice.service.radioCopyTag(forSentPublicMessageID: messageID) { tag in
                continuation.resume(returning: tag)
            }
        }
        mesh.pump()
        await bob.service._test_drainAllPipelines()

        let packet = try #require(
            mesh.emittedPackets(from: 0).last(where: { $0.type == MessageType.message.rawValue })
        )
        let signature = try #require(packet.signature)
        let expected = try #require(MeshMessageIdentity.radioCopyTag(signature: signature))
        #expect(sentTag == expected)
        // The receiver gets the tag with the message.
        let heardTag = await receiver.tagsByContent[content]
        #expect(heardTag == expected)
        // Nobody holds a tag for a message that was never on the radio, and
        // a device holds tags only for what it sent itself.
        let tagOfNothing = await tagOfSentMessage(String(messageID.reversed()), heldBy: alice.service)
        #expect(tagOfNothing == nil)
        let tagHeldByReceiver = await tagOfSentMessage(messageID, heldBy: bob.service)
        #expect(tagHeldByReceiver == nil)
    }

    /// The tag `service` holds for a public message it sent, as its bridge
    /// asks for it.
    private func tagOfSentMessage(_ messageID: String, heldBy service: BLEService) async -> String? {
        await withCheckedContinuation { continuation in
            service.radioCopyTag(forSentPublicMessageID: messageID) { tag in
                continuation.resume(returning: tag)
            }
        }
    }

    /// A neighbour's sync replay hands the engine a room's history at once,
    /// and the engine authenticates it faster than the main actor takes it.
    /// Each message must still reach the main actor with its tag. Without
    /// the tag the bridge takes the bridged copy of a message this device
    /// already shows for a new one: it shows it again and sends it back
    /// over the radio.
    @Test func everyMessageOfABurstReachesTheBridgeWithItsTag() async throws {
        let mesh = SimulatedMesh()
        let alice = mesh.addNode(nickname: "alice")
        let bob = mesh.addNode(nickname: "bob")
        mesh.connect(0, 1)
        mesh.announceAll()
        let receiver = await BridgingReceiver()
        bob.service.eventDelegate = receiver

        // As many public messages as one sync replay can carry.
        let burst = (0..<TransportConfig.syncSeenCapacity).map { "burst \($0)" }
        var takenWhileHeld = -1
        await whileTheMainActorIsHeld {
            for content in burst {
                alice.service.sendMessage(content, mentions: [])
            }
            // Returns once bob's engine has authenticated every packet.
            mesh.pump()
            takenWhileHeld = receiver.deliveredCount.withLock { $0 }
        }
        // Queued behind every delivery the engine handed to the main actor.
        await bob.service._test_drainAllPipelines()
        // The engine was through with the whole burst before the main actor
        // took its first message, and then the main actor took them all.
        #expect(takenWhileHeld == 0)
        let taken = receiver.deliveredCount.withLock { $0 }
        #expect(taken == burst.count)

        // What alice's bridge publishes with each message: the tag of the
        // packet she signed for it.
        var sentTags: [String: String] = [:]
        for packet in mesh.emittedPackets(from: 0) where packet.type == MessageType.message.rawValue {
            let content = try #require(String(data: packet.payload, encoding: .utf8))
            let signature = try #require(packet.signature)
            sentTags[content] = MeshMessageIdentity.radioCopyTag(signature: signature)
        }
        let deliveredTags = await receiver.tagsByContent
        let untagged = burst.filter { sentTags[$0] == nil || deliveredTags[$0] != sentTags[$0] }
        #expect(
            untagged.isEmpty,
            "\(untagged.count) of \(burst.count) messages reached the main actor without their tag, from \"\(untagged.first ?? "")\" to \"\(untagged.last ?? "")\""
        )

        // The first message of the burst is one this device shows, so its
        // bridged copy is a duplicate: no second row, no airtime.
        let oldest = try #require(burst.first)
        let copyOfOldest = try NostrProtocol.createBridgeMeshEvent(
            content: oldest,
            cell: BridgingReceiver.cell,
            senderIdentity: NostrIdentity.generate(),
            nickname: "alice",
            radioCopyTag: sentTags[oldest]
        )
        let duplicate = await receiver.hearFromRelay(copyOfOldest)
        #expect(duplicate.shown.isEmpty)
        #expect(duplicate.sentToMesh == 0)

        // A message this device never heard is shown and carried once, so
        // the bridge above was listening.
        let neverHeard = try NostrProtocol.createBridgeMeshEvent(
            content: "from another island",
            cell: BridgingReceiver.cell,
            senderIdentity: NostrIdentity.generate(),
            nickname: "carol",
            radioCopyTag: MeshMessageIdentity.radioCopyTag(signature: Data(repeating: 0xC4, count: 64))
        )
        let fresh = await receiver.hearFromRelay(neverHeard)
        #expect(fresh.shown == ["from another island"])
        #expect(fresh.sentToMesh == 1)
    }

    /// Keeps the main actor busy while `work` runs, the way a long timeline
    /// update does, so that whatever is delivered to it meanwhile waits in
    /// line. Returns with the main actor free again.
    private func whileTheMainActorIsHeld(_ work: () -> Void) async {
        let released = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (held: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                held.resume()
                released.wait()
            }
        }
        work()
        released.signal()
    }

    /// The main-actor half of a device that bridges. It hands every public
    /// message the transport delivers to a bridge, the way the app does, and
    /// records what the bridge then shows and sends.
    @MainActor
    private final class BridgingReceiver: TransportEventDelegate {
        nonisolated static let cell = "u4pruy"

        /// Content of a delivered message -> the tag it was delivered with.
        private(set) var tagsByContent: [String: String] = [:]
        /// Messages taken so far. Readable while the main actor is held.
        nonisolated let deliveredCount = Mutex(0)
        private var shownBridgedCopies: [String] = []
        private var copiesSentToMesh = 0
        private var timers: [@MainActor () -> Void] = []
        private let bridge: BridgeService

        init() {
            let suite = "BridgeRadioCopyTagMeshTests-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            bridge = BridgeService(defaults: defaults, notificationCenter: NotificationCenter())
            bridge.locationCell = { Self.cell }
            bridge.relaysConnected = { true }
            bridge.scheduleTimer = { [weak self] _, work in self?.timers.append(work) }
            bridge.injectInbound = { [weak self] message in self?.shownBridgedCopies.append(message.content) }
            bridge.broadcastToMesh = { [weak self] _ in self?.copiesSentToMesh += 1 }
            bridge.setEnabled(true)
        }

        func didReceiveTransportEvent(_ event: TransportEvent) {
            guard case let .publicMessageReceived(_, _, content, _, messageID, radioCopyTag) = event,
                  let messageID else { return }
            deliveredCount.withLock { $0 += 1 }
            tagsByContent[content] = radioCopyTag
            bridge.handleAuthenticatedRadioMessage(messageID: messageID, radioCopyTag: radioCopyTag)
        }

        /// A bridged copy arrives from a relay and the downlink holdoff runs
        /// out. Returns what the bridge did with it: the rows it showed and
        /// how many packets it sent over the radio.
        func hearFromRelay(_ event: NostrEvent) -> (shown: [String], sentToMesh: Int) {
            shownBridgedCopies.removeAll()
            copiesSentToMesh = 0
            bridge.handleRendezvousEvent(event)
            let due = timers
            timers.removeAll()
            for work in due { work() }
            return (shownBridgedCopies, copiesSentToMesh)
        }
    }
}
