//
// PushMetadataBlobCompatibilityTests.swift
// bitchatTests
//
// Tests that the sealed extension metadata blob can gain fields in a later
// version: a reader ignores bytes after the fields it knows, and it still
// rejects a blob that ends too early.
//

import CryptoKit
import Foundation
import Testing
import UserNotifications
@testable import bitchat

struct PushMetadataBlobCompatibilityTests {

    private typealias Metadata = NotificationServiceProcessor.SealedExtensionMetadata

    private let privateKey = Data((1...32).map { UInt8($0) })

    private let metadata = Metadata(
        peerNames: [String(repeating: "a", count: 64): "Alice"],
        peerIDs: [String(repeating: "a", count: 64): "deadbeef01234567"],
        blockedPubkeys: [String(repeating: "b", count: 64)],
        mutedPubkeys: [String(repeating: "c", count: 64)],
        ephemeralPubkeys: [String(repeating: "d", count: 64)]
    )

    /// A field as a later version would append it: a list with one string.
    private var appendedField: Data {
        var field = Data([0, 0, 0, 1])
        let item = Data("added-in-a-later-version".utf8)
        field.append(contentsOf: [0, 0, 0, UInt8(item.count)])
        field.append(item)
        return field
    }

    private func plaintext(ofSealed sealed: Data, privateKey: Data) throws -> Data {
        try ChaChaPoly.open(
            ChaChaPoly.SealedBox(combined: sealed),
            using: NotificationServiceProcessor.metadataSealingKey(nostrPrivateKey: privateKey)
        )
    }

    private func seal(_ plaintext: Data, privateKey: Data) throws -> Data {
        try ChaChaPoly.seal(
            plaintext,
            using: NotificationServiceProcessor.metadataSealingKey(nostrPrivateKey: privateKey)
        ).combined
    }

    @Test func blobWithAnAppendedFieldDecodesToTheKnownFields() throws {
        let sealed = try #require(NotificationServiceProcessor.sealMetadata(metadata, nostrPrivateKey: privateKey))
        var plain = try plaintext(ofSealed: sealed, privateKey: privateKey)
        #expect(plain.prefix(4) == Data("BCM1".utf8))

        plain.append(appendedField)
        let opened = NotificationServiceProcessor.openMetadata(
            try seal(plain, privateKey: privateKey),
            nostrPrivateKey: privateKey
        )
        #expect(opened == metadata)
    }

    @Test func blobThatEndsEarlyIsRejected() throws {
        let sealed = try #require(NotificationServiceProcessor.sealMetadata(metadata, nostrPrivateKey: privateKey))
        let plain = try plaintext(ofSealed: sealed, privateKey: privateKey)

        // The full blob opens. No shorter prefix of it does.
        #expect(NotificationServiceProcessor.openMetadata(sealed, nostrPrivateKey: privateKey) == metadata)
        for length in 0..<plain.count {
            let opened = NotificationServiceProcessor.openMetadata(
                try seal(plain.prefix(length), privateKey: privateKey),
                nostrPrivateKey: privateKey
            )
            #expect(opened == nil, "a blob cut to \(length) of \(plain.count) bytes must not open")
        }
    }

    @Test func blockedAndMutedSendersStaySilentWhenTheBlobHasAnAppendedField() throws {
        let recipient = try NostrIdentity.generate()
        let blocked = try NostrIdentity.generate()
        let muted = try NostrIdentity.generate()

        let suiteName = "push-metadata-appended-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: false,
            persistPrivateHistory: true,
            blockedPubkeys: [blocked.publicKeyHex.lowercased()],
            mutedPubkeys: [muted.publicKeyHex.lowercased()],
            in: defaults
        )

        // Store the blob as a later app version would write it.
        let sealed = try #require(defaults.data(forKey: NotificationServiceProcessor.sealedMetadataKey))
        var plain = try plaintext(ofSealed: sealed, privateKey: recipient.privateKey)
        plain.append(appendedField)
        defaults.set(
            try seal(plain, privateKey: recipient.privateKey),
            forKey: NotificationServiceProcessor.sealedMetadataKey
        )

        for silencedSender in [blocked, muted] {
            let wrap = try NostrProtocol.createNIP17PrivateMessage(
                content: "Should be silent",
                recipientPubkey: recipient.publicKeyHex,
                senderIdentity: silencedSender
            )
            let content = UNMutableNotificationContent()
            content.userInfo = ["event_id": wrap.id, "gw": ["p": wrap.pubkey, "c": wrap.content]]
            _ = NotificationServiceProcessor.process(
                content: content,
                sharedDefaults: defaults,
                recipientPrivateKey: recipient.privateKey
            )
            #expect(NotificationServiceProcessor.shouldSuppressNotification(content))
            #expect(content.body.isEmpty)
        }
    }
}
