//
// EncryptedHistoryStoreFieldRoundTripTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// The history save copies each `BitchatMessage` field by hand before the
/// off-main encode. A field that the copy leaves out is lost after a restart.
@MainActor
struct EncryptedHistoryStoreFieldRoundTripTests {

    private static let peerID = PeerID(str: "0123456789abcdef")
    private static let sentAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))

    /// Every optional field is set, and every flag differs from its `init` default.
    private static func messageWithEveryFieldSet() -> BitchatMessage {
        BitchatMessage(
            id: "field-round-trip",
            sender: "alice",
            content: "all fields",
            timestamp: sentAt,
            isRelay: true,
            originalSender: "carol",
            isPrivate: true,
            recipientNickname: "bob",
            senderPeerID: peerID,
            mentions: ["bob", "dave"],
            deliveryStatus: .read(by: "bob", at: sentAt),
            isBridged: true
        )
    }

    @Test func everyMessageFieldSurvivesSaveAndLoad() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-history-fields-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("private-chats.sealed")
        let keychain = MockKeychain()

        let message = Self.messageWithEveryFieldSet()
        let conversations = ConversationStore()
        _ = conversations.append(message, to: .directPeer(Self.peerID))

        let writer = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        writer.save(from: conversations, nostrKeyMapping: [:], synchronous: true)

        let reader = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let restored = try #require(reader.load()?.messagesByPeerID[Self.peerID.id]?.first)

        #expect(restored.isRelay)
        #expect(restored.originalSender == "carol")
        #expect(restored.isPrivate)
        #expect(restored.recipientNickname == "bob")
        #expect(restored.senderPeerID == Self.peerID)
        #expect(restored.mentions == ["bob", "dave"])
        #expect(restored.deliveryStatus == .read(by: "bob", at: Self.sentAt))
        #expect(restored.isBridged)
        #expect(restored == message)
    }

    /// Fails when `BitchatMessage` gets a new encoded field. Then add the field to
    /// `messageWithEveryFieldSet()` and to the hand-written copy in `EncryptedHistoryStore.save`.
    @Test func theTestMessageSetsEveryEncodedField() throws {
        let encoded = try JSONEncoder().encode(Self.messageWithEveryFieldSet())
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(Set(object.keys) == [
            "id", "sender", "content", "timestamp", "isRelay", "originalSender",
            "isPrivate", "recipientNickname", "senderPeerID", "mentions", "deliveryStatus", "isBridged"
        ])
    }
}
