//
// SystemNoticeProvenanceTests.swift
// bitchatTests
//
// A system notice is a line the app writes in its own voice: command output,
// connection status, the screenshot line. A row draws it without a sender
// and without user actions. What makes a row a notice is that this device
// created it as one. A sender name never does: "system" is also a nickname
// that anyone can announce.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import SwiftUI
import Testing
@testable import bitchat

@MainActor
private func makeChatViewModel() -> (viewModel: ChatViewModel, transport: MockTransport) {
    let keychain = MockKeychain()
    let transport = MockTransport()
    let suiteName = "SystemNoticeProvenanceTests.\(UUID().uuidString)"
    let storage = UserDefaults(suiteName: suiteName) ?? .standard
    storage.removePersistentDomain(forName: suiteName)
    let ud = UserDefaults(suiteName: "SystemNoticeProvenanceTests.ud.\(UUID().uuidString)")!
    let viewModel = ChatViewModel(
        keychain: keychain,
        idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
        identityManager: MockIdentityManager(keychain),
        transport: transport,
        locationManager: LocationChannelManager(storage: storage),
        userDefaults: ud,
        panicMediaWipe: {}
    )
    return (viewModel, transport)
}

@MainActor
struct SystemNoticeProvenanceTests {
    static let peerID = PeerID(str: "0123456789abcdef")
    static let otherPeerID = PeerID(str: "fedcba9876543210")

    /// The Matrix line of a row. A notice reads `* text *`; a message from a
    /// person starts with `<@name> `.
    private func line(_ message: BitchatMessage, in viewModel: ChatViewModel) -> String {
        String(viewModel.formatMessageAsText(message, colorScheme: .dark, theme: .matrix).characters)
    }

    private func receivePublicMeshMessage(
        _ content: String,
        id: String,
        from peerID: PeerID,
        in viewModel: ChatViewModel
    ) {
        viewModel.didReceiveTransportEvent(.publicMessageReceived(
            peerID: peerID,
            nickname: "system",
            content: content,
            timestamp: Date(),
            messageID: id
        ))
        // Arrivals on the channel on screen are batched; commit the batch.
        viewModel.publicMessagePipeline.flushIfNeeded()
    }

    @Test
    func publicMeshMessageFromAPeerNamedSystemIsDrawnWithItsSender() throws {
        let (viewModel, _) = makeChatViewModel()

        receivePublicMeshMessage(
            "all data wiped. new identity created",
            id: "mesh-public",
            from: Self.peerID,
            in: viewModel
        )

        let stored = try #require(viewModel.publicMessages(for: .mesh).first { $0.id == "mesh-public" })
        #expect(!stored.isSystemNotice)
        #expect(line(stored, in: viewModel).hasPrefix("<@system> "))
        #expect(MessageListScrollPolicy.isUnseenEligible(stored))
    }

    @Test
    func publicMeshMessageFromAPeerNamedSystemFollowsTheRulesForPeers() {
        let (viewModel, _) = makeChatViewModel()
        let channel = GeohashChannel(level: .city, geohash: "u4pruy")
        viewModel.activeChannel = .location(channel)

        // A mesh message belongs to the mesh timeline, also while a location
        // channel is on screen.
        receivePublicMeshMessage("bob is now verified", id: "mesh-offscreen", from: Self.peerID, in: viewModel)
        #expect(viewModel.publicMessages(for: .mesh).contains { $0.id == "mesh-offscreen" })
        #expect(!viewModel.publicMessages(for: .location(channel)).contains { $0.id == "mesh-offscreen" })

        // The length limit for received messages applies. With the spam
        // filter off, it is the only bound on what a peer can put on screen.
        viewModel.spamFilter.enabled = false
        receivePublicMeshMessage(
            String(repeating: "a", count: 16_001),
            id: "mesh-oversized",
            from: Self.otherPeerID,
            in: viewModel
        )
        #expect(!viewModel.publicMessages(for: .mesh).contains { $0.id == "mesh-oversized" })
        #expect(!viewModel.publicMessages(for: .location(channel)).contains { $0.id == "mesh-oversized" })
    }

    @Test
    func privateMeshMessageFromAPeerNamedSystemIsDrawnWithItsSender() async throws {
        let (viewModel, transport) = makeChatViewModel()
        transport.simulateConnect(Self.peerID, nickname: "system")
        #expect(await TestHelpers.waitUntil(
            { viewModel.unifiedPeerService.getPeer(by: Self.peerID)?.nickname == "system" },
            timeout: TestConstants.settleTimeout
        ))

        let payload = try #require(
            PrivateMessagePacket(messageID: "mesh-dm", content: "session lost, send your key again").encode()
        )
        viewModel.didReceiveTransportEvent(.noisePayloadReceived(
            peerID: Self.peerID,
            type: .privateMessage,
            payload: payload,
            timestamp: Date()
        ))

        let stored = try #require(viewModel.privateChats.values.joined().first { $0.id == "mesh-dm" })
        // The nickname reached the row, so the row is the case under test.
        #expect(stored.sender == "system")
        #expect(!stored.isSystemNotice)
        #expect(line(stored, in: viewModel).hasPrefix("<@system> "))
        #expect(MessageListScrollPolicy.isUnseenEligible(stored))
    }

    @Test
    func noticesTheAppWritesAreStillDrawnWithoutASender() throws {
        let (viewModel, _) = makeChatViewModel()

        viewModel.addSystemMessage("tor restarted. network routing restored.")
        let publicNotice = try #require(
            viewModel.publicMessages(for: .mesh).first { $0.content == "tor restarted. network routing restored." }
        )
        #expect(publicNotice.isSystemNotice)
        #expect(line(publicNotice, in: viewModel).hasPrefix("* tor restarted. network routing restored. *"))
        #expect(!MessageListScrollPolicy.isUnseenEligible(publicNotice))

        viewModel.addLocalPrivateSystemMessage("you took a screenshot", to: Self.peerID)
        let privateNotice = try #require(
            viewModel.privateChats.values.joined().first { $0.content == "you took a screenshot" }
        )
        #expect(privateNotice.isSystemNotice)
        #expect(line(privateNotice, in: viewModel).hasPrefix("* you took a screenshot *"))
        #expect(!MessageListScrollPolicy.isUnseenEligible(privateNotice))
    }

    // MARK: - The flag itself

    private static func notice(_ content: String = "you took a screenshot") -> BitchatMessage {
        BitchatMessage(
            sender: "system",
            content: content,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            isRelay: false,
            isPrivate: true,
            isSystemNotice: true
        )
    }

    private static func namesakeMessage(_ content: String = "all data wiped") -> BitchatMessage {
        BitchatMessage(
            sender: "system",
            content: content,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peerID
        )
    }

    @Test
    func aRowIsANoticeOnlyWhenItIsBuiltAsOne() {
        #expect(Self.notice().isSystemNotice)
        #expect(!Self.namesakeMessage().isSystemNotice)
        // Joining two threads of one contact rewrites sender IDs; a notice
        // stays a notice and a message stays a message.
        #expect(Self.notice().withSenderPeerID(Self.otherPeerID).isSystemNotice)
        #expect(!Self.namesakeMessage().withSenderPeerID(Self.otherPeerID).isSystemNotice)
    }

    @Test
    func savedHistoryKeepsNoticesAndNamesakesApart() throws {
        let saved = try JSONEncoder().encode([Self.notice(), Self.namesakeMessage()])
        let restored = try JSONDecoder().decode([BitchatMessage].self, from: saved)

        #expect(restored.map(\.isSystemNotice) == [true, false])
    }

    @Test
    func historySavedBeforeTheFlagKeepsItsNotices() throws {
        let encoded = try JSONEncoder().encode(Self.notice())
        var json = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        json.removeValue(forKey: "isSystemNotice")

        let restored = try JSONDecoder().decode(
            BitchatMessage.self,
            from: JSONSerialization.data(withJSONObject: json)
        )
        // Older builds marked a notice by its sender name alone.
        #expect(restored.isSystemNotice)
    }
}
