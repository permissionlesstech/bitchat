//
// ExpiredHistoryLoadTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("Expired messages leave the sealed history file when it is loaded")
@MainActor
struct ExpiredHistoryLoadTests {
    private let peer = PeerID(str: "0011223344556677")
    private let now = Date()
    /// When the file was last written: 25 hours ago, with the app closed since.
    private var sealedAt: Date { now.addingTimeInterval(-25 * 3_600) }

    private func makeHistoryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("expired-history-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.enc")
    }

    private func makeStore(_ keychain: MockKeychain, _ url: URL) -> EncryptedHistoryStore {
        EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: url,
            persistenceEnabledProvider: { true }
        )
    }

    private func message(
        _ id: String,
        at timestamp: Date,
        content: String = "text",
        senderPeerID: PeerID? = nil
    ) -> BitchatMessage {
        BitchatMessage(
            id: id,
            sender: "Alice",
            content: content,
            timestamp: timestamp,
            isRelay: false,
            isPrivate: true,
            senderPeerID: senderPeerID ?? peer
        )
    }

    /// Writes a conversation with a 24-hour timer as it stood at `sealedAt`.
    private func sealConversation(
        _ messages: [BitchatMessage],
        nostrKeys: [PeerID: String] = [:],
        keychain: MockKeychain,
        url: URL
    ) {
        let conversations = ConversationStore()
        for message in messages {
            _ = conversations.append(message, to: .directPeer(peer))
        }
        let writer = makeStore(keychain, url)
        writer.setTimer(.hours24, for: peer)
        writer.save(from: conversations, nostrKeyMapping: nostrKeys, now: sealedAt, synchronous: true)
    }

    /// What the file holds. It is read as of `sealedAt`, so this read drops
    /// nothing itself.
    private func snapshotOnDisk(keychain: MockKeychain, url: URL) -> EncryptedHistoryStore.Snapshot? {
        makeStore(keychain, url).load(now: sealedAt)
    }

    private func loadAsync(_ store: EncryptedHistoryStore) async -> EncryptedHistoryStore.Snapshot? {
        await withCheckedContinuation { continuation in
            store.loadAsync(now: now) { snapshot in
                continuation.resume(returning: snapshot)
            }
        }
    }

    @Test("A launch load writes the file back without the expired messages")
    func launchLoadWritesFileBackWithoutExpiredMessages() async throws {
        let keychain = MockKeychain()
        let url = makeHistoryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        sealConversation(
            [message("expired", at: sealedAt), message("fresh", at: now.addingTimeInterval(-60))],
            keychain: keychain,
            url: url
        )
        #expect(snapshotOnDisk(keychain: keychain, url: url)?.messagesByPeerID[peer.id]?.map(\.id) == ["expired", "fresh"])

        let restored = await loadAsync(makeStore(keychain, url))

        #expect(restored?.messagesByPeerID[peer.id]?.map(\.id) == ["fresh"])
        // Nothing was saved after the load, so the load itself rewrote the file.
        #expect(snapshotOnDisk(keychain: keychain, url: url)?.messagesByPeerID[peer.id]?.map(\.id) == ["fresh"])
    }

    @Test("A conversation whose messages all expired keeps its timer and no message in the file")
    func launchLoadOfFullyExpiredConversationLeavesNoMessageInFile() async throws {
        let keychain = MockKeychain()
        let url = makeHistoryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        sealConversation([message("expired", at: sealedAt)], keychain: keychain, url: url)

        let restored = await loadAsync(makeStore(keychain, url))

        #expect(restored?.messagesByPeerID.isEmpty == true)
        let onDisk = try #require(snapshotOnDisk(keychain: keychain, url: url))
        #expect(onDisk.messagesByPeerID.isEmpty)
        #expect(onDisk.timersByPeerID[peer.id] == .hours24)
    }

    /// The alerts of a chat are found by its Nostr key, also after its last
    /// message expired. The key must not stay in the file for that.
    @Test(
        "The Nostr key of a conversation whose messages all expired leaves the file and stays in memory",
        arguments: [false, true]
    )
    func nostrKeyOfFullyExpiredConversationStaysInMemoryOnly(loadsSynchronously: Bool) async throws {
        let keychain = MockKeychain()
        let url = makeHistoryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let nostrKey = String(repeating: "ab", count: 32)
        sealConversation([message("expired", at: sealedAt)], nostrKeys: [peer: nostrKey], keychain: keychain, url: url)
        #expect(snapshotOnDisk(keychain: keychain, url: url)?.nostrKeyMapping == [peer.id: nostrKey])
        let store = makeStore(keychain, url)

        let restored = loadsSynchronously ? store.load(now: now) : await loadAsync(store)

        #expect(restored?.nostrKeyMapping.isEmpty == true)
        #expect(store.nostrKeysDroppedAtLoad == [peer.id: nostrKey])
        #expect(try #require(snapshotOnDisk(keychain: keychain, url: url)).nostrKeyMapping.isEmpty)

        store.clearPersistedHistory()
        #expect(store.nostrKeysDroppedAtLoad.isEmpty)
    }

    @Test("A synchronous load writes the file back without the expired messages")
    func synchronousLoadWritesFileBackWithoutExpiredMessages() throws {
        let keychain = MockKeychain()
        let url = makeHistoryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        sealConversation(
            [message("expired", at: sealedAt), message("fresh", at: now.addingTimeInterval(-60))],
            keychain: keychain,
            url: url
        )

        let restored = makeStore(keychain, url).load(now: now)

        #expect(restored?.messagesByPeerID[peer.id]?.map(\.id) == ["fresh"])
        #expect(snapshotOnDisk(keychain: keychain, url: url)?.messagesByPeerID[peer.id]?.map(\.id) == ["fresh"])
    }

    @Test("A load that drops nothing leaves the file as it was")
    func loadThatDropsNothingLeavesFileUntouched() async throws {
        let keychain = MockKeychain()
        let url = makeHistoryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        sealConversation([message("fresh", at: now.addingTimeInterval(-60))], keychain: keychain, url: url)
        // Every write seals under a new nonce, so equal bytes mean no rewrite.
        let sealedBytes = try Data(contentsOf: url)

        let restored = await loadAsync(makeStore(keychain, url))
        _ = makeStore(keychain, url).load(now: now)
        AppSupportFileStore.drainPendingWrites()

        #expect(restored?.messagesByPeerID[peer.id]?.map(\.id) == ["fresh"])
        #expect(try Data(contentsOf: url) == sealedBytes)
    }

    @Test("A cold launch deletes the local media file of a message that expired while the app was closed")
    func coldLaunchDeletesLocalMediaOfExpiredMessage() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let keychain = MockKeychain()
            let url = makeHistoryURL()
            let suiteName = "expired-history-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            let transport = MockTransport()
            let expiredFile = try outgoingImageURL(named: "expired-\(UUID().uuidString).jpg")
            let freshFile = try outgoingImageURL(named: "fresh-\(UUID().uuidString).jpg")
            defer {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                try? FileManager.default.removeItem(at: expiredFile)
                try? FileManager.default.removeItem(at: freshFile)
                defaults.removePersistentDomain(forName: suiteName)
            }
            try Data("expired image".utf8).write(to: expiredFile, options: .atomic)
            try Data("fresh image".utf8).write(to: freshFile, options: .atomic)
            sealConversation(
                [
                    message(
                        "expired",
                        at: sealedAt,
                        content: "[image] \(expiredFile.lastPathComponent)",
                        senderPeerID: transport.myPeerID
                    ),
                    message(
                        "fresh",
                        at: now.addingTimeInterval(-60),
                        content: "[image] \(freshFile.lastPathComponent)",
                        senderPeerID: transport.myPeerID
                    )
                ],
                keychain: keychain,
                url: url
            )

            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: keychain),
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                locationManager: LocationChannelManager(storage: defaults),
                userDefaults: defaults,
                readReceiptsDefaults: defaults,
                encryptedHistoryStore: makeStore(keychain, url)
            )
            let restored = await TestHelpers.waitUntil(
                {
                    !viewModel.encryptedHistoryStore.isLoadInFlight
                        && viewModel.conversations.conversationsByID[.directPeer(peer)]?.messages.map(\.id) == ["fresh"]
                },
                timeout: TestConstants.settleTimeout
            )

            #expect(restored)
            #expect(!FileManager.default.fileExists(atPath: expiredFile.path))
            #expect(FileManager.default.fileExists(atPath: freshFile.path))
        }
    }

    private func outgoingImageURL(named fileName: String) throws -> URL {
        let directory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("files/images/outgoing", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(fileName)
    }
}
