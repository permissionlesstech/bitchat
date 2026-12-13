import BitFoundation
import CryptoKit
import Foundation
import os
import Testing
@testable import bitchat

struct MessageOutboxPageTests {
    private let peer = PeerID(str: "0000000000000001")
    private let file = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString).appendingPathComponent("outbox.sealed")
    private var directory: URL { file.appendingPathExtension("pages") }

    private func messages(_ count: Int) -> [MessageOutboxStore.QueuedMessage] {
        (0..<count).map {
            MessageOutboxStore.QueuedMessage(
                content: "message body \($0)", nickname: "Offline", messageID: "m\($0)",
                timestamp: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + $0))
            )
        }
    }

    @Test
    func legacyInlineQueueMigratesOnFirstEdit() throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let keychain = MockKeychain()
        let queue = messages(24)
        let data = try JSONEncoder().encode([peer.id: queue])
        var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]])
        old[peer.id] = old[peer.id]?.map { $0.filter { $0.key != "bridgeAccepted" } }
        let key = SymmetricKey(size: .bits256)
        keychain.save(key: "outbox-encryption-key", data: key.withUnsafeBytes { Data($0) },
                      service: "chat.bitchat.outbox", accessible: nil)
        let legacy = try ChaChaPoly.seal(JSONSerialization.data(withJSONObject: old), using: key).combined
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try legacy.write(to: file)
        let store = MessageOutboxStore(keychain: keychain, fileURL: file)
        #expect(store.load() == [peer: queue])
        #expect(try Data(contentsOf: file) == legacy)
        let edited = [peer: Array(queue.dropFirst())]
        store.save(edited)
        #expect(FileManager.default.fileExists(atPath: directory.path))
        #expect(MessageOutboxStore(keychain: keychain, fileURL: file).load() == edited)
    }

    @Test
    func uncommittedPagesAreRemovedAfterRestart() throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let keychain = MockKeychain()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: staged)
        let store = MessageOutboxStore(keychain: keychain, fileURL: file)
        #expect(store.load().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        let queue = [peer: messages(24)]
        store.save(queue)
        try Data([2]).write(to: staged)
        #expect(MessageOutboxStore(keychain: keychain, fileURL: file).load() == queue)
        #expect(!FileManager.default.fileExists(atPath: staged.path))
    }

    @Test @MainActor
    func crossesInlineBoundaryInBothDirectionsAndWipesPages() throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let keychain = MockKeychain()
        func reopen() -> MessageOutboxStore { MessageOutboxStore(keychain: keychain, fileURL: file) }
        let small = [peer: messages(2)]
        var large = [peer: messages(40)]
        large[peer]?[13].bridgeAccepted = true
        reopen().save(small)
        let growing = reopen()
        #expect(growing.load() == small)
        growing.save(large)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        #expect(files.count > 1)
        for url in files + [file] {
            let data = try Data(contentsOf: url)
            #expect(data.range(of: Data("message body".utf8)) == nil)
        }
        let shrinking = reopen()
        #expect(shrinking.load() == large)
        shrinking.save(small)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(reopen().load() == small)
        shrinking.save(large)
        shrinking.wipe()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(reopen().load().isEmpty)
    }

    @Test(arguments: [true, false])
    func failedCommitKeepsPreviousSnapshotAndRetries(failIndex: Bool) throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let keychain = MockKeychain()
        let original = [peer: messages(36)]
        let replacement = [peer: Array(messages(38).dropFirst())]
        MessageOutboxStore(keychain: keychain, fileURL: file).save(original)
        let previousPages = try Set(FileManager.default.contentsOfDirectory(atPath: directory.path))
        var injectFailure = true
        let store = MessageOutboxStore(keychain: keychain, fileURL: file, writeData: { data, url, options in
            if injectFailure && (url == file) == failIndex { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url, options: options)
        })
        #expect(store.load() == original)
        store.save(replacement)
        #expect(store.hasDeferredDiskState)
        let retainedPages = try Set(FileManager.default.contentsOfDirectory(atPath: directory.path))
        #expect(previousPages == retainedPages)
        #expect(MessageOutboxStore(keychain: keychain, fileURL: file).load() == original)
        injectFailure = false
        store.retryDeferredLoad()
        #expect(MessageOutboxStore(keychain: keychain, fileURL: file).load() == replacement)
    }

    @Test
    func unreadablePagePreservesQueueUntilRecovery() {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let keychain = MockKeychain()
        let original = [peer: messages(30)]
        MessageOutboxStore(keychain: keychain, fileURL: file).save(original)
        var locked = true
        let store = MessageOutboxStore(keychain: keychain, fileURL: file, readData: { url in
            if locked && url != file { throw CocoaError(.fileReadNoPermission) }
            return try Data(contentsOf: url)
        })
        #expect(store.load().isEmpty)
        #expect(store.hasDeferredDiskState)
        store.recordRemoval(messageID: "m12", for: [peer])
        store.save([:])
        locked = false
        store.retryDeferredLoad()
        let reloaded = MessageOutboxStore(keychain: keychain, fileURL: file).load()
        #expect(reloaded[peer] == messages(30).filter { $0.messageID != "m12" })
    }

    @Test(arguments: [true, false])
    func damagedPageDoesNotBlockOtherPeersOrNewWrites(missing: Bool) throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let keychain = MockKeychain()
        func reopen() -> MessageOutboxStore { MessageOutboxStore(keychain: keychain, fileURL: file) }
        reopen().save([peer: messages(36)])
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let damaged = try #require(files.first)
        if missing {
            try FileManager.default.removeItem(at: damaged)
        } else {
            try Data([1]).write(to: damaged)
        }
        let store = reopen()
        var recovered = store.load()
        #expect(!store.hasDeferredDiskState)
        #expect(recovered[peer]?.count == 24)
        let damagedIndex = try Data(contentsOf: file)
        store.save(recovered)
        #expect(try Data(contentsOf: file) != damagedIndex)
        #expect(reopen().load() == recovered)
        let other = PeerID(str: "0000000000000002")
        recovered[other] = messages(2)
        store.save(recovered)
        #expect(reopen().load() == recovered)
    }

    @Test
    func firstAcknowledgementAtomicallyReplacesOnePageAndKeepsIndex() throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let keychain = MockKeychain()
        var writes: [URL] = []
        let store = MessageOutboxStore(keychain: keychain, fileURL: file, writeData: { data, url, options in
            #expect(options.contains(.atomic))
            writes.append(url)
            try data.write(to: url, options: options)
        })
        let queue = messages(100)
        store.save([peer: queue])
        let index = try Data(contentsOf: file)
        writes.removeAll()
        let remaining = [peer: Array(queue.dropFirst())]
        store.save(remaining)
        store.save(remaining)
        #expect(writes.count == 1)
        #expect(writes.first != file)
        #expect(try Data(contentsOf: file) == index)
        #expect(MessageOutboxStore(keychain: keychain, fileURL: file).load() == remaining)
    }

    @Test(arguments: [true, false])
    func failedSinglePageEditPreservesPriorCommitUntilRetry(removeOtherPeer: Bool) throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let keychain = MockKeychain()
        let other = PeerID(str: "0000000000000002")
        let original = [peer: messages(29), other: messages(12)]
        var updated = original
        updated[peer]?[13].bridgeAccepted = true
        if removeOtherPeer { updated[other] = nil }
        MessageOutboxStore(keychain: keychain, fileURL: file).save(original)
        var rejected: URL?
        var fail = true
        let store = MessageOutboxStore(keychain: keychain, fileURL: file, writeData: { data, url, options in
            // Removing another peer makes this a layout change. A failure at
            // index commit must leave the edited peer's old page untouched.
            if fail && (url == file) == removeOtherPeer {
                rejected = url
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try data.write(to: url, options: options)
        })
        #expect(store.load() == original)
        store.save(updated)
        let failedURL = try #require(rejected)
        #expect((failedURL == file) == removeOtherPeer)
        #expect(store.hasDeferredDiskState)
        #expect(MessageOutboxStore(keychain: keychain, fileURL: file).load() == original)
        fail = false
        store.retryDeferredLoad()
        #expect(MessageOutboxStore(keychain: keychain, fileURL: file).load() == updated)
    }

    @Test
    func outOfOrderReceiptsAndRestartKeepPeerQueuesIndependent() throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let keychain = MockKeychain()
        let other = PeerID(str: "0000000000000002")
        // Both peers use the same IDs. Alternate receipts across page
        // boundaries and reopen after each edit, down to the inline format.
        var expected = [peer: messages(25), other: messages(25)]
        var store = MessageOutboxStore(keychain: keychain, fileURL: file)
        store.save(expected)
        for step in 0..<40 {
            let recipient = step.isMultiple(of: 2) ? peer : other
            var queue = try #require(expected[recipient])
            queue.remove(at: (step * 7) % queue.count)
            queue[queue.count / 2].bridgeAccepted = true
            expected[recipient] = queue
            store.save(expected)
            store = MessageOutboxStore(keychain: keychain, fileURL: file)
            #expect(store.load() == expected, "After receipt \(step)")
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test @MainActor
    func firstHandoffWaitsForDiskAndRespectsReceiptsAndReplacements() async throws {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let keychain = MockKeychain()
        let entered = OSAllocatedUnfairLock(initialState: false)
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let store = MessageOutboxStore(keychain: keychain, fileURL: file, writeData: { data, url, options in
            #expect(!Thread.isMainThread)
            let first = entered.withLock { flag in
                defer { flag = true }
                return !flag
            }
            if first {
                #expect(resume.wait(timeout: .now() + TestConstants.settleTimeout) == .success)
            }
            try data.write(to: url, options: options)
        })
        let mesh = MockTransport()
        mesh.connectedPeers = [peer]
        mesh.securePeers = [peer]
        let router = MessageRouter(transports: [mesh], outboxStore: store)
        var persistedAtHandoff: [String] = []
        mesh.onSendPrivateMessage = { [weak router, peer, file] id in
            let persisted = MessageOutboxStore(keychain: keychain, fileURL: file).load()
            if let item = persisted[peer]?.first(where: { $0.messageID == id }) {
                persistedAtHandoff.append(item.content)
            }
            router?.markDelivered(id, from: [peer])
        }
        router.sendPrivate("cancelled", to: peer, recipientNickname: "Peer", messageID: "a")
        try #require(await TestHelpers.waitUntil { entered.withLock { $0 } })
        // A stalled disk must not block the UI or let a competing flush
        // hand a message to the radio before its encrypted snapshot lands.
        router.markDelivered("a", from: [peer])
        router.sendPrivate("old", to: peer, recipientNickname: "Peer", messageID: "b")
        router.sendPrivate("first", to: peer, recipientNickname: "Peer", messageID: "c")
        router.sendPrivate("replacement", to: peer, recipientNickname: "Peer", messageID: "b")
        router.flushOutbox(for: peer)
        router.retrySecurePrivateMessagesAfterAuthentication(for: [peer])
        #expect(mesh.sentPrivateMessages.isEmpty)
        resume.signal()
        await router.waitForOutboxWrites()
        #expect(mesh.sentPrivateMessages.map(\.content) == ["first", "replacement"])
        #expect(persistedAtHandoff == ["first", "replacement"])
        #expect(MessageOutboxStore(keychain: keychain, fileURL: file).load().isEmpty)
    }

    @Test @MainActor
    func panicCancelsPendingWritesAndStaleHandoffsBeforeIDReuse() async {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let keychain = MockKeychain()
        let mesh = MockTransport()
        mesh.connectedPeers = [peer]
        mesh.securePeers = [peer]
        let store = MessageOutboxStore(keychain: keychain, fileURL: file)
        let router = MessageRouter(transports: [mesh], outboxStore: store)
        router.sendPrivate("writing", to: peer, recipientNickname: "Peer", messageID: "a")
        router.sendPrivate("queued", to: peer, recipientNickname: "Peer", messageID: "b")
        router.wipeOutbox()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        router.sendPrivate("new", to: peer, recipientNickname: "Peer", messageID: "a")
        await router.waitForOutboxWrites()
        #expect(mesh.sentPrivateMessages.map(\.content) == ["new"])
        #expect(MessageOutboxStore(keychain: keychain, fileURL: file).load()[peer]?.map(\.content) == ["new"])
    }

    @Test @MainActor
    func offlineBacklogReusesUnchangedPages() async {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let keychain = MockKeychain()
        var totalBytes = 0
        var writes = 0
        let store = MessageOutboxStore(keychain: keychain, fileURL: file, writeData: { data, url, options in
            totalBytes += data.count
            writes += 1
            try data.write(to: url, options: options)
        })
        let directory = CourierDirectory(noiseKey: { _ in nil }, isTrustedCourier: { _ in false })
        let router = MessageRouter(transports: [], now: { Date(timeIntervalSince1970: 1_700_000_000) },
                                   courierDirectory: directory, outboxStore: store)
        let peers = (1...4).map { PeerID(str: String(format: "%016x", $0)) }
        for i in 0..<400 {
            router.sendPrivate(String(repeating: "m", count: 100), to: peers[i % 4],
                               recipientNickname: "Peer", messageID: String(format: "%08d", i))
        }
        await router.waitForOutboxWrites()
        // Full snapshots previously wrote 17,769,274 bytes for this fixture.
        print("Offline outbox bytes written for 400 messages: \(totalBytes) in \(writes) writes")
        #expect(writes <= 450)
        #expect(totalBytes < 800_000)
        let reloaded = MessageOutboxStore(keychain: keychain, fileURL: file).load()
        for (index, peer) in peers.enumerated() {
            let expected = stride(from: index, to: 400, by: 4).map { String(format: "%08d", $0) }
            #expect(reloaded[peer]?.map(\.messageID) == expected)
        }
    }

    @Test
    func nonPersistentPagesNeverFallBackToDefaultDirectory() throws {
        var pages = MessageOutboxPages(fileURL: nil)
        let key = SymmetricKey(size: .bits256)
        let nonPersistentRoot = AppSupportFileStore(
            persistsToDisk: false,
            subdirectory: "courier",
            fileName: "outbox.sealed",
            protection: .untilFirstUserAuthentication
        )
        var writtenURLs: [URL] = []
        try pages.write([peer: messages(24)], key: key, root: nonPersistentRoot) { _, url, _ in
            writtenURLs.append(url)
        }
        #expect(writtenURLs.isEmpty)

        let indexData = try JSONSerialization.data(
            withJSONObject: ["pagesByPeer": [peer.id: [UUID().uuidString]]]
        )
        var readURLs: [URL] = []
        #expect(throws: CocoaError.self) {
            _ = try pages.read(indexData, key: key) { url in
                readURLs.append(url)
                return Data()
            }
        }
        #expect(readURLs.isEmpty)
    }
}
