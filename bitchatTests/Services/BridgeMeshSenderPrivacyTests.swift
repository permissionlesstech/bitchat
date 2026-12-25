//
// BridgeMeshSenderPrivacyTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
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
        #expect(bob.service.radioCopyTag(forPublicMessageID: messageID) == expected)
        // Nobody holds a tag for a message that was never on the radio.
        #expect(bob.service.radioCopyTag(forPublicMessageID: String(messageID.reversed())) == nil)
    }
}
