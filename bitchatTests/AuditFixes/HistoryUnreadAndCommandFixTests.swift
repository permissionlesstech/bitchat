//
// HistoryUnreadAndCommandFixTests.swift
// bitchatTests
//
// Regression tests for History, Unread State, CommandProcessor, Media Receipt,
// and Test Stability audit fixes (H3, M10, M11, M12, M13, M14, M15, #17-M2).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import os
import Testing
@testable import bitchat

@Suite("History, Unread State & CommandProcessor Audit Fixes")
@MainActor
struct HistoryUnreadAndCommandFixTests {

    // MARK: - Helpers

    private func makeIsolatedEnvironment(
        keychain: MockKeychain = MockKeychain(),
        notificationCenter: NotificationCenter = NotificationCenter(),
        historyURL: URL? = nil,
        readData: (@Sendable (URL) throws -> Data)? = nil,
        panicRecoveryOperations: PanicRecoveryOperations? = nil
    ) -> (
        viewModel: ChatViewModel,
        transport: MockTransport,
        keychain: MockKeychain,
        historyStore: EncryptedHistoryStore,
        historyURL: URL,
        defaults: UserDefaults,
        suiteName: String
    ) {
        let suiteName = "audit.history.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let resolvedHistoryURL = historyURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("audit-history-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("private-chats.sealed")
        let identityManager = MockIdentityManager(keychain)
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let transport = MockTransport()
        let historyStore = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: resolvedHistoryURL,
            persistenceEnabledProvider: { true },
            notificationCenter: notificationCenter,
            readData: readData
        )
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            transport: transport,
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: historyStore,
            panicRecoveryOperations: panicRecoveryOperations
        )
        return (viewModel, transport, keychain, historyStore, resolvedHistoryURL, defaults, suiteName)
    }

    private func makeEncryptedMediaMessage(
        id: String,
        senderPeerID: PeerID,
        timestamp: Date,
        seed: String
    ) throws -> (message: BitchatMessage, descriptor: EncryptedRemoteMediaDescriptor, cachedURL: URL) {
        let plaintext = Data("audit-media-bytes-\(seed)-\(UUID().uuidString)".utf8)
        let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
        let descriptor = EncryptedRemoteMediaDescriptor(
            v: EncryptedRemoteMediaDescriptor.currentVersion,
            u: "https://blossom.primal.net/\(sealed.cipherSha256Hex)",
            k: Base64URLCoding.encode(sealed.keyData),
            h: sealed.cipherSha256Hex,
            p: sealed.plainSha256Hex,
            m: "image/jpeg",
            n: "photo-\(seed).jpg",
            s: plaintext.count
        )
        let marker = try EncryptedRemoteMedia.encodeMarker(descriptor)
        let suite = "audit-history-media-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let cachedURL = try #require(
            BlossomMediaService.precacheDecryptedFile(
                plaintext: plaintext,
                descriptor: descriptor,
                defaults: defaults
            )
        )
        let message = BitchatMessage(
            id: id,
            sender: "alice",
            content: marker,
            timestamp: timestamp,
            isRelay: false,
            isPrivate: true,
            recipientNickname: "me",
            senderPeerID: senderPeerID
        )
        return (message, descriptor, cachedURL)
    }

    // MARK: - [H3 / #24-H2 + #26] EncryptedHistoryStore Protected-Data Recovery & Media Cache Pruning

    @Test("H3: Locked-screen .completeFileProtection EPERM wake recovers on protectedDataDidBecomeAvailable, merges live DMs, and persists immediately")
    func lockedScreenFileProtectionEPERMRecoversAndMergesLiveMessages() async throws {
        let keychain = MockKeychain()
        let notificationCenter = NotificationCenter()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("audit-eperm-\(UUID().uuidString)", isDirectory: true)
        let historyURL = tempDir.appendingPathComponent("private-chats.sealed")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let alice = PeerID(str: String(repeating: "aa", count: 32))
        let bob = PeerID(str: String(repeating: "bb", count: 32))
        let t0 = Date().addingTimeInterval(-600)
        let t1 = Date().addingTimeInterval(-120)
        let t2 = Date().addingTimeInterval(-30)

        // Step 1: Seed prior durable history on disk before device locks.
        do {
            let initialConversations = ConversationStore()
            _ = initialConversations.append(
                BitchatMessage(
                    id: "disk-alice-1",
                    sender: "Alice",
                    content: "Saved before lock",
                    timestamp: t0,
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: alice
                ),
                to: .directPeer(alice)
            )
            initialConversations.markUnread(.directPeer(alice))
            let writer = EncryptedHistoryStore(
                keychain: keychain,
                persistsToDisk: true,
                fileURL: historyURL,
                persistenceEnabledProvider: { true }
            )
            writer.save(from: initialConversations, nostrKeyMapping: [alice: "abcd01"], synchronous: true)
        }
        let preLockSealedBytes = try Data(contentsOf: historyURL)

        // Step 2: Simulate locked-screen background BLE/push wake where Data(contentsOf:) fails with EPERM.
        let fileLocked = OSAllocatedUnfairLock(initialState: true)
        let lockedReader: @Sendable (URL) throws -> Data = { url in
            if fileLocked.withLock({ $0 }) {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
            }
            return try Data(contentsOf: url)
        }

        let suiteName = "audit.eperm.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let historyStore = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: historyURL,
            persistenceEnabledProvider: { true },
            notificationCenter: notificationCenter,
            readData: lockedReader
        )
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: historyStore
        )

        #expect(await TestHelpers.waitUntil(
            { historyStore.isLoadUnavailable },
            timeout: TestConstants.settleTimeout
        ))

        // Step 3: Receive and send live messages while locked; flush must NOT overwrite disk history!
        vm.handlePrivateMessage(
            BitchatMessage(
                id: "live-bob-while-locked",
                sender: "Bob",
                content: "BLE message while screen locked",
                timestamp: t1,
                isRelay: false,
                isPrivate: true,
                senderPeerID: bob
            )
        )
        _ = vm.conversations.append(
            BitchatMessage(
                id: "live-alice-reply",
                sender: vm.nickname,
                content: "Queued reply while locked",
                timestamp: t2,
                isRelay: false,
                isPrivate: true,
                senderPeerID: vm.meshService.myPeerID,
                deliveryStatus: .sending
            ),
            to: .directPeer(alice)
        )
        vm.flushPersistedPrivateHistorySynchronously()
        #expect(try Data(contentsOf: historyURL) == preLockSealedBytes)

        // Step 4: Unlock device and post protectedDataDidBecomeAvailableNotification.
        fileLocked.withLock { $0 = false }
        notificationCenter.post(
            name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification,
            object: nil
        )

        #expect(await TestHelpers.waitUntil({
            !historyStore.isLoadUnavailable
                && vm.conversations.conversationsByID[.directPeer(alice)]?.messages.map(\.id) == ["disk-alice-1", "live-alice-reply"]
                && vm.conversations.conversationsByID[.directPeer(bob)]?.messages.map(\.id) == ["live-bob-while-locked"]
        }, timeout: TestConstants.settleTimeout))

        // Both restored unread (Alice) and live unread (Bob) must be preserved.
        #expect(vm.conversations.unreadConversations.contains(.directPeer(alice)))
        #expect(vm.conversations.unreadConversations.contains(.directPeer(bob)))
        #expect(vm.nostrKeyMapping[alice] == "abcd01")

        // Step 5: Verify merged snapshot was persisted immediately without requiring another manual save!
        AppSupportFileStore.drainPendingWrites()
        let verifierStore = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: historyURL,
            persistenceEnabledProvider: { true }
        )
        let persistedSnapshot = try #require(verifierStore.load())
        #expect(persistedSnapshot.messagesByPeerID[alice.id]?.map(\.id) == ["disk-alice-1", "live-alice-reply"])
        #expect(persistedSnapshot.messagesByPeerID[bob.id]?.map(\.id) == ["live-bob-while-locked"])
        #expect(Set(persistedSnapshot.unreadPeerIDs) == [alice.id, bob.id])
    }

    @Test("H3: Locked Keychain on fresh cold launch recovers on unlock and persists messages received while locked")
    func lockedKeychainWithoutExistingFileFlushesLiveMessagesOnUnlock() async throws {
        let keychain = MockKeychain()
        keychain.simulatedReadError = .deviceLocked
        keychain.simulatedReadErrorKeys = ["privateHistoryEncryptionKey"]
        let notificationCenter = NotificationCenter()

        let (vm, _, _, historyStore, historyURL, defaults, suiteName) = makeIsolatedEnvironment(
            keychain: keychain,
            notificationCenter: notificationCenter
        )
        defer {
            try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent())
            defaults.removePersistentDomain(forName: suiteName)
        }

        // Wait for initial empty loadAsync to finish, then receive a message while Keychain is still locked.
        let peer = PeerID(str: "0123456789abcdef")
        vm.handlePrivateMessage(
            BitchatMessage(
                id: "locked-fresh-1",
                sender: "Carol",
                content: "First message before first unlock",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peer
            )
        )
        #expect(await TestHelpers.waitUntil({
            vm.flushPersistedPrivateHistorySynchronously()
            return historyStore.isLoadUnavailable
        }, timeout: TestConstants.settleTimeout))
        #expect(!FileManager.default.fileExists(atPath: historyURL.path))

        // Unlock Keychain and fire protected-data notification.
        keychain.simulatedReadError = nil
        notificationCenter.post(
            name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification,
            object: nil
        )

        #expect(await TestHelpers.waitUntil({
            AppSupportFileStore.drainPendingWrites()
            return !historyStore.isLoadUnavailable && FileManager.default.fileExists(atPath: historyURL.path)
        }, timeout: TestConstants.settleTimeout))

        let verifier = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: historyURL,
            persistenceEnabledProvider: { true }
        )
        let loaded = try #require(verifier.load())
        #expect(loaded.messagesByPeerID[peer.id]?.map(\.id) == ["locked-fresh-1"])
    }

    @Test("Recovery merge keeps withheld reads from the disk history and from the save made while locked")
    func recoveryMergeKeepsWithheldReadsFromDiskAndLockedSave() async throws {
        let keychain = MockKeychain()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("audit-withheld-\(UUID().uuidString)", isDirectory: true)
        let historyURL = tempDir.appendingPathComponent("private-chats.sealed")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let peer = PeerID(str: String(repeating: "cc", count: 32))
        func conversations(_ messageID: String) -> ConversationStore {
            let store = ConversationStore()
            _ = store.append(
                BitchatMessage(
                    id: messageID,
                    sender: "Carol",
                    content: messageID,
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                ),
                to: .directPeer(peer)
            )
            return store
        }

        let writer = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: historyURL,
            persistenceEnabledProvider: { true }
        )
        writer.save(
            from: conversations("held-on-disk"),
            nostrKeyMapping: [:],
            sentReadReceipts: ["held-on-disk"],
            withheldReadReceipts: ["held-on-disk"],
            synchronous: true
        )

        let fileLocked = OSAllocatedUnfairLock(initialState: true)
        // No `onProtectedDataRecovery` handler, so the store keeps the locked
        // save as a snapshot and merges it with the disk history itself.
        let historyStore = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: historyURL,
            persistenceEnabledProvider: { true },
            notificationCenter: NotificationCenter(),
            readData: { url in
                if fileLocked.withLock({ $0 }) {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
                }
                return try Data(contentsOf: url)
            }
        )
        #expect(historyStore.load() == nil)
        #expect(historyStore.isLoadUnavailable)
        historyStore.save(
            from: conversations("held-while-locked"),
            nostrKeyMapping: [:],
            sentReadReceipts: ["held-while-locked"],
            withheldReadReceipts: ["held-while-locked"]
        )

        fileLocked.withLock { $0 = false }
        historyStore.retryLoadAfterProtectedDataAvailable()

        let expected = ["held-on-disk", "held-while-locked"]
        #expect(await TestHelpers.waitUntil({
            AppSupportFileStore.drainPendingWrites()
            return writer.load()?.sentReadReceipts == expected
        }, timeout: TestConstants.settleTimeout))
        #expect(writer.load()?.withheldReadReceipts == expected)
    }

    @Test("ChatViewModel unlock recovery keeps withheld reads on disk")
    func viewModelUnlockRecoveryKeepsWithheldReadsOnDisk() async throws {
        let keychain = MockKeychain()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("audit-withheld-vm-\(UUID().uuidString)", isDirectory: true)
        let historyURL = tempDir.appendingPathComponent("private-chats.sealed")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let peer = PeerID(str: String(repeating: "dd", count: 32))
        func message(_ id: String) -> BitchatMessage {
            BitchatMessage(
                id: id,
                sender: "Dave",
                content: id,
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peer
            )
        }

        let writer = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: historyURL,
            persistenceEnabledProvider: { true }
        )
        let diskConversations = ConversationStore()
        _ = diskConversations.append(message("held-on-disk"), to: .directPeer(peer))
        writer.save(
            from: diskConversations,
            nostrKeyMapping: [:],
            sentReadReceipts: ["held-on-disk"],
            withheldReadReceipts: ["held-on-disk"],
            synchronous: true
        )

        let fileLocked = OSAllocatedUnfairLock(initialState: true)
        let notificationCenter = NotificationCenter()
        let historyStore = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: historyURL,
            persistenceEnabledProvider: { true },
            notificationCenter: notificationCenter,
            readData: { url in
                if fileLocked.withLock({ $0 }) {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
                }
                return try Data(contentsOf: url)
            }
        )
        let suiteName = "audit.withheld.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: historyStore
        )
        #expect(await TestHelpers.waitUntil(
            { historyStore.isLoadUnavailable },
            timeout: TestConstants.settleTimeout
        ))
        _ = viewModel.conversations.append(message("held-while-locked"), to: .directPeer(peer))
        viewModel.markReadReceiptWithheld("held-while-locked")

        fileLocked.withLock { $0 = false }
        notificationCenter.post(
            name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification,
            object: nil
        )

        #expect(await TestHelpers.waitUntil({
            AppSupportFileStore.drainPendingWrites()
            return writer.load()?.sentReadReceipts == ["held-on-disk", "held-while-locked"]
        }, timeout: TestConstants.settleTimeout))
        #expect(writer.load()?.withheldReadReceipts == ["held-on-disk", "held-while-locked"])
    }

    private func withTempHistory(_ prefix: String, body: @MainActor (URL, URL, MockKeychain, NotificationCenter, EncryptedHistoryStore) async throws -> Void) async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
            let url = dir.appendingPathComponent("private-chats.sealed")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
                try? FileManager.default.removeItem(at: dir)
            }
            let keychain = MockKeychain()
            let verifier = EncryptedHistoryStore(keychain: keychain, fileURL: url, persistenceEnabledProvider: { true })
            try await body(dir, url, keychain, NotificationCenter(), verifier)
        }
    }

    @discardableResult
    private func withLoadedVM<T>(keychain: MockKeychain, nc: NotificationCenter = NotificationCenter(), url: URL, panicOps: PanicRecoveryOperations? = nil, body: @MainActor (ChatViewModel, EncryptedHistoryStore) async throws -> T) async throws -> T {
        let (vm, _, _, store, _, defaults, suite) = makeIsolatedEnvironment(keychain: keychain, notificationCenter: nc, historyURL: url, panicRecoveryOperations: panicOps)
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(await TestHelpers.waitUntil({ !store.isLoadInFlight }, timeout: TestConstants.settleTimeout))
        return try await body(vm, store)
    }

    private func setWritable(_ writable: Bool, at dir: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: dir.path)
    }

    private func makeHistoryMessage(id: String, peerID: PeerID, timestamp: Date = Date()) -> BitchatMessage {
        BitchatMessage(id: id, sender: "Alice", content: id, timestamp: timestamp, isRelay: false, isPrivate: true, senderPeerID: peerID)
    }

    @Test("Ordinary saves continue after a write failure and fence stale completions")
    func ordinarySaveRecoversAfterWriteFailureAndFencesStaleCompletion() async throws {
        try await withTempHistory("history-write-recovery") { dir, url, keychain, _, verifier in
            let alice = PeerID(str: String(repeating: "a1", count: 32))
            try await withLoadedVM(keychain: keychain, url: url) { vm, store in
                _ = vm.conversations.append(makeHistoryMessage(id: "msg-a", peerID: alice, timestamp: Date().addingTimeInterval(-120)), to: .directPeer(alice))
                vm.flushPersistedPrivateHistorySynchronously()
                // Start a failing write before yielding so msg-a's queued completion is superseded.
                try setWritable(false, at: dir)
                _ = vm.conversations.append(makeHistoryMessage(id: "msg-b", peerID: alice, timestamp: Date().addingTimeInterval(-60)), to: .directPeer(alice))
                vm.flushPersistedPrivateHistorySynchronously()
                for _ in 0..<3 { await Task.yield() }
                #expect(!store.isLoadUnavailable && store.needsWriteRetry)
                #expect(verifier.load()?.messagesByPeerID[alice.id]?.map(\.id) == ["msg-a"])
                try setWritable(true, at: dir)
                _ = vm.conversations.append(makeHistoryMessage(id: "msg-c", peerID: alice), to: .directPeer(alice))
                vm.flushPersistedPrivateHistorySynchronously()
                #expect(await TestHelpers.waitUntil({ !store.needsWriteRetry }, timeout: TestConstants.settleTimeout))
                #expect(verifier.load()?.messagesByPeerID[alice.id]?.map(\.id) == ["msg-a", "msg-b", "msg-c"])
                var retryCount = 0
                let originalRetry = store.onPendingWriteRetry
                store.onPendingWriteRetry = { retryCount += 1; originalRetry?() }
                await withCheckedContinuation { cont in store.retryLoadAfterProtectedDataAvailable { cont.resume() } }
                #expect(retryCount == 0)
            }
        }
    }

    @Test("Unlock retry persists current live timer, deletion, and RAM-only state")
    func unlockRetryUsesCurrentLiveStateAcrossTimerDeletionAndRamOnly() async throws {
        try await withTempHistory("history-live-state") { dir, url, keychain, nc, verifier in
            let timerPeer = PeerID(str: String(repeating: "7a", count: 32))
            let deletedPeer = PeerID(str: String(repeating: "7b", count: 32))
            let ramPeer = PeerID(str: String(repeating: "7c", count: 32))
            try await withLoadedVM(keychain: keychain, nc: nc, url: url) { vm, store in
                vm.setDisappearingTimer(.hours24, for: timerPeer)
                _ = vm.conversations.append(makeHistoryMessage(id: "timer-msg", peerID: timerPeer), to: .directPeer(timerPeer))
                _ = vm.conversations.append(makeHistoryMessage(id: "del-msg", peerID: deletedPeer), to: .directPeer(deletedPeer))
                _ = vm.conversations.append(makeHistoryMessage(id: "ram-msg", peerID: ramPeer), to: .directPeer(ramPeer))
                vm.flushPersistedPrivateHistorySynchronously()
                #expect(verifier.load()?.timersByPeerID[timerPeer.id] == .hours24)
                try setWritable(false, at: dir)
                vm.setDisappearingTimer(.off, for: timerPeer)
                vm.deleteInboxConversation(peerID: deletedPeer, pinKey: deletedPeer.id, isGroup: false)
                vm.setDisappearingTimer(.ephemeral, for: ramPeer)
                #expect(!store.isLoadUnavailable && store.needsWriteRetry && verifier.load()?.timersByPeerID[timerPeer.id] == .hours24)
                try setWritable(true, at: dir)
                nc.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
                #expect(await TestHelpers.waitUntil({
                    let loaded = verifier.load()
                    return !store.needsWriteRetry && loaded?.timersByPeerID[timerPeer.id] == nil
                        && loaded?.messagesByPeerID[deletedPeer.id] == nil && loaded?.deletedMessageIDs.contains("del-msg") == true
                        && loaded?.timersByPeerID[ramPeer.id] == .ephemeral && loaded?.messagesByPeerID[ramPeer.id] == nil
                }, timeout: TestConstants.settleTimeout))
            }
            try await withLoadedVM(keychain: keychain, url: url) { vm2, store2 in
                #expect(store2.timer(for: timerPeer) == .off && store2.timer(for: ramPeer) == .ephemeral)
                #expect(vm2.conversations.conversationsByID[.directPeer(timerPeer)]?.messages.map(\.id) == ["timer-msg"])
                #expect(vm2.conversations.conversationsByID[.directPeer(deletedPeer)] == nil)
                #expect(vm2.conversations.conversationsByID[.directPeer(ramPeer)] == nil)
            }
        }
    }

    @Test("Deleting the last group while unwritable removes the archive after unlock")
    func emptyHistoryRemovalFailurePersistsAfterUnlock() async throws {
        try await withTempHistory("history-empty-removal") { dir, url, keychain, nc, _ in
            let groupPeerID: PeerID = try await withLoadedVM(keychain: keychain, nc: nc, url: url) { vm, store in
                if case .error(let err) = vm.groupCoordinator.createGroup(named: "TempGroup") { Issue.record("Failed to create group: \(err)") }
                let groupPeerID = try #require(vm.selectedPrivateChatPeer)
                _ = vm.conversations.append(makeHistoryMessage(id: "group-msg-1", peerID: groupPeerID), to: .directPeer(groupPeerID))
                vm.flushPersistedPrivateHistorySynchronously()
                #expect(FileManager.default.fileExists(atPath: url.path))
                try setWritable(false, at: dir)
                vm.deleteInboxConversation(peerID: groupPeerID, pinKey: groupPeerID.id, isGroup: true)
                #expect(!store.isLoadUnavailable && store.needsWriteRetry && FileManager.default.fileExists(atPath: url.path))
                try setWritable(true, at: dir)
                nc.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
                #expect(await TestHelpers.waitUntil({ !store.needsWriteRetry && !FileManager.default.fileExists(atPath: url.path) }, timeout: TestConstants.settleTimeout))
                return groupPeerID
            }
            try await withLoadedVM(keychain: keychain, url: url) { vm2, _ in
                #expect(vm2.conversations.conversationsByID[.directPeer(groupPeerID)] == nil)
            }
        }
    }

    @Test("Failed Keychain key creation retries on unlock without another mutation")
    func failedKeychainKeyCreationRetriesOnUnlock() async throws {
        try await withTempHistory("history-key-create-retry") { _, url, keychain, nc, verifier in
            let alice = PeerID(str: String(repeating: "8d", count: 32))
            try await withLoadedVM(keychain: keychain, nc: nc, url: url) { vm, store in
                keychain.simulatedSaveError = .otherError(-25308)
                _ = vm.conversations.append(makeHistoryMessage(id: "key-fail-msg", peerID: alice), to: .directPeer(alice))
                vm.flushPersistedPrivateHistorySynchronously()
                #expect(!store.isLoadUnavailable && store.needsWriteRetry && !FileManager.default.fileExists(atPath: url.path))
                keychain.simulatedSaveError = nil
                nc.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
                #expect(await TestHelpers.waitUntil({ !store.needsWriteRetry && verifier.load()?.messagesByPeerID[alice.id]?.map(\.id) == ["key-fail-msg"] }, timeout: TestConstants.settleTimeout))
            }
        }
    }

    @Test("Panic recovery, wipe, and Stealth clear block or invalidate pending write retries")
    func panicAndStealthInvalidatePendingWriteRetry() async throws {
        try await withTempHistory("history-panic-stealth") { dir, url, keychain, _, verifier in
            let alice = PeerID(str: String(repeating: "9e", count: 32))
            let seeded = ConversationStore()
            _ = seeded.append(makeHistoryMessage(id: "seed-msg", peerID: alice), to: .directPeer(alice))
            verifier.save(from: seeded, nostrKeyMapping: [:], synchronous: true)
            let originalCiphertext = try Data(contentsOf: url)
            let ops = PanicRecoveryOperations(
                isPending: { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)) },
                begin: { PanicRecoveryIntent(fileMarkerEstablished: true, externalMarkerEstablished: false) }, wipeMedia: { _ in }, complete: {}
            )
            try await withLoadedVM(keychain: keychain, url: url, panicOps: ops) { blockedVM, blockedStore in
                #expect(blockedVM.panicRecoveryBlocked)
                blockedVM.flushPersistedPrivateHistorySynchronously()
                blockedVM.schedulePersistPrivateHistory()
                #expect(!blockedStore.needsWriteRetry && blockedVM.historyPersistTask == nil)
                let actualCiphertext = try Data(contentsOf: url)
                #expect(actualCiphertext == originalCiphertext)
            }
            try await withLoadedVM(keychain: keychain, url: url) { vm, store in
                try setWritable(false, at: dir)
                _ = vm.conversations.append(makeHistoryMessage(id: "unsaved-1", peerID: alice), to: .directPeer(alice))
                vm.flushPersistedPrivateHistorySynchronously()
                try setWritable(true, at: dir)
                vm.setPanicRecoveryBlocked(true)
                store.retryLoadAfterProtectedDataAvailable()
                AppSupportFileStore.drainPendingWrites()
                #expect(store.needsWriteRetry && verifier.load()?.messagesByPeerID[alice.id]?.map(\.id) == ["seed-msg"])
                vm.setPanicRecoveryBlocked(false)
                store.clearPersistedHistory()
                store.retryLoadAfterProtectedDataAvailable()
                AppSupportFileStore.drainPendingWrites()
                #expect(!store.needsWriteRetry && !FileManager.default.fileExists(atPath: url.path))
                vm.flushPersistedPrivateHistorySynchronously()
                try setWritable(false, at: dir)
                _ = vm.conversations.append(makeHistoryMessage(id: "unsaved-2", peerID: alice), to: .directPeer(alice))
                vm.flushPersistedPrivateHistorySynchronously()
                try setWritable(true, at: dir)
                store.wipe()
                store.retryLoadAfterProtectedDataAvailable()
                AppSupportFileStore.drainPendingWrites()
                #expect(!store.needsWriteRetry && !FileManager.default.fileExists(atPath: url.path))
            }
        }
    }

    @Test("Standalone unlock retry reapplies expiration pruning before sealing")
    func standaloneUnlockRetryReappliesExpirationPruning() async throws {
        try await withTempHistory("history-standalone-expiry") { dir, url, keychain, _, _ in
            let alice = PeerID(str: String(repeating: "1a", count: 32))
            let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
            let store = EncryptedHistoryStore(keychain: keychain, fileURL: url, persistenceEnabledProvider: { true }, notificationCenter: NotificationCenter())
            store.setTimer(.hours24, for: alice)
            let convs = ConversationStore()
            _ = convs.append(makeHistoryMessage(id: "expiring-msg", peerID: alice, timestamp: baseTime.addingTimeInterval(-(24 * 3_600 - 60))), to: .directPeer(alice))
            _ = convs.append(makeHistoryMessage(id: "fresh-msg", peerID: alice, timestamp: baseTime.addingTimeInterval(-30)), to: .directPeer(alice))
            try setWritable(false, at: dir)
            store.save(from: convs, nostrKeyMapping: [:], sentReadReceipts: ["expiring-msg", "fresh-msg"], now: baseTime, synchronous: true)
            #expect(store.needsWriteRetry && !FileManager.default.fileExists(atPath: url.path))
            try setWritable(true, at: dir)
            store.retryLoadAfterProtectedDataAvailable(now: baseTime.addingTimeInterval(120))
            #expect(await TestHelpers.waitUntil({ !store.needsWriteRetry }, timeout: TestConstants.settleTimeout))
            guard case .loaded(let raw, _) = store.sealedStore.readAndOpenJSON(EncryptedHistoryStore.Snapshot.self, keychain: keychain) else {
                Issue.record("Expected sealed archive after standalone unlock retry")
                return
            }
            #expect(raw.messagesByPeerID[alice.id]?.map(\.id) == ["fresh-msg"] && raw.sentReadReceipts == ["fresh-msg"])
        }
    }

    @Test("H3 / #27-C-M1: EncryptedHistoryStore.prunedSnapshot and pruneExpiredIfIncomingDirectChange remove expired Blossom decrypted cache files")
    func expiredMessagesPurgeBlossomCachedDecryptedFiles() throws {
        let now = Date()
        let peer = PeerID(str: "1122334455667788")

        // Part A: EncryptedHistoryStore.prunedSnapshot purges expired 24h media while preserving fresh media.
        let (expiredMedia, expiredDesc, expiredURL) = try makeEncryptedMediaMessage(
            id: "media-expired-1",
            senderPeerID: peer,
            timestamp: now.addingTimeInterval(-(26 * 3_600)),
            seed: "pruned-expired"
        )
        let (freshMedia, freshDesc, freshURL) = try makeEncryptedMediaMessage(
            id: "media-fresh-1",
            senderPeerID: peer,
            timestamp: now.addingTimeInterval(-600),
            seed: "pruned-fresh"
        )
        defer {
            BlossomMediaService.removeCachedDecryptedFile(for: expiredDesc)
            BlossomMediaService.removeCachedDecryptedFile(for: freshDesc)
        }

        #expect(FileManager.default.fileExists(atPath: expiredURL.path))
        #expect(FileManager.default.fileExists(atPath: freshURL.path))

        let snapshot = EncryptedHistoryStore.Snapshot(
            messagesByPeerID: [peer.id: [expiredMedia, freshMedia]],
            timersByPeerID: [peer.id: .hours24],
            unreadPeerIDs: [peer.id]
        )
        let pruned = EncryptedHistoryStore.prunedSnapshot(snapshot, now: now)
        #expect(pruned.messagesByPeerID[peer.id]?.map(\.id) == ["media-fresh-1"])
        #expect(!FileManager.default.fileExists(atPath: expiredURL.path))
        #expect(BlossomMediaService.cachedDecryptedFileURL(for: expiredDesc) == nil)
        #expect(FileManager.default.fileExists(atPath: freshURL.path))

        // Part B: ChatViewModel.pruneExpiredIfIncomingDirectChange purges expired decrypted media on live changes.
        let (vm, _, _, _, historyURL, defaults, suiteName) = makeIsolatedEnvironment()
        defer {
            try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent())
            defaults.removePersistentDomain(forName: suiteName)
        }
        vm.setDisappearingTimer(.hours24, for: peer)
        let convID = ConversationID.directPeer(peer)
        let (incomingExpired, incomingDesc, incomingURL) = try makeEncryptedMediaMessage(
            id: "media-incoming-expired",
            senderPeerID: peer,
            timestamp: now.addingTimeInterval(-(30 * 3_600)),
            seed: "incoming-expired"
        )
        defer { BlossomMediaService.removeCachedDecryptedFile(for: incomingDesc) }
        #expect(FileManager.default.fileExists(atPath: incomingURL.path))

        _ = vm.conversations.append(incomingExpired, to: convID)
        vm.pruneExpiredIfIncomingDirectChange(.appended(convID, incomingExpired), now: now)

        #expect(vm.conversations.conversationsByID[convID]?.messages.isEmpty == true)
        #expect(!FileManager.default.fileExists(atPath: incomingURL.path))
        #expect(BlossomMediaService.cachedDecryptedFileURL(for: incomingDesc) == nil)
    }

    // MARK: - [M10 / #11-H1] Group & Offline 16-Hex Unread Badge Preservation

    @Test("M10: ChatPeerListCoordinator preserves unread badges for group_* chats and offline 16-hex DM threads")
    func peerListCoordinatorPreservesGroupAndOfflineShortDMUnreadBadges() async {
        final class MockPeerListCtx: ChatPeerListContext {
            var privateChats: [PeerID: [BitchatMessage]] = [:]
            var unreadPrivateMessages: Set<PeerID> = []
            var hasTrackedPrivateChatSelection = false
            var unifiedPeers: [BitchatPeer] = []
            func privateMessages(for peerID: PeerID) -> [BitchatMessage] { privateChats[peerID] ?? [] }
            func markPrivateChatRead(_ peerID: PeerID) { unreadPrivateMessages.remove(peerID) }
            func updatePrivateChatPeerIfNeeded() {}
            func cleanupOldReadReceipts() {}
            func isPeerConnected(_: PeerID) -> Bool { false }
            func isPeerReachable(_: PeerID) -> Bool { false }
            func activeMeshPeerCount() -> Int { 0 }
            func updateEncryptionStatusForPeers() {}
            func notifyNetworkAvailable(peerCount _: Int) {}
        }

        let context = MockPeerListCtx()
        let coordinator = ChatPeerListCoordinator(context: context)

        let groupID = Data((0..<16).map { UInt8($0 &+ 0x20) })
        let groupPeer = PeerID(groupID: groupID)
        let offlineShortWithMessages = PeerID(str: "0123456789abcdef")
        let staleShortWithoutMessages = PeerID(str: "fedcba9876543210")

        context.privateChats[offlineShortWithMessages] = [
            BitchatMessage(
                id: "short-dm-1",
                sender: "Passerby",
                content: "Meet at exit B",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: offlineShortWithMessages
            )
        ]
        context.unreadPrivateMessages = [groupPeer, offlineShortWithMessages, staleShortWithoutMessages]

        coordinator.didUpdatePeerListSynchronously([])

        #expect(context.unreadPrivateMessages.contains(groupPeer))
        #expect(context.unreadPrivateMessages.contains(offlineShortWithMessages))
        #expect(!context.unreadPrivateMessages.contains(staleShortWithoutMessages))
    }

    // MARK: - [M11 / #24-M9] PrivateChatManager Consolidation Preserves Unread on >=60s Contacts

    @Test("M11: PrivateChatManager.consolidateMessages preserves unread status on >=60s-old and manually marked-unread conversations")
    func consolidateMessagesPreservesUnreadBeyondSixtySeconds() {
        let transport = MockTransport()
        transport.myPeerID = PeerID(str: "a1b2c3d4e5f60718")
        let store = ConversationStore()
        let manager = PrivateChatManager(meshService: transport, conversationStore: store)

        let noiseKey = Data((0..<32).map { UInt8($0 &+ 0x40) })
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        manager.resolveStablePeerID = { candidate in
            candidate == shortPeerID ? stablePeerID : nil
        }

        // Message is 10 minutes old (>= 60s threshold) and unread on the 64-hex stable contact.
        _ = store.append(
            BitchatMessage(
                id: "old-unread-dm",
                sender: "Alice",
                content: "Sent 10 minutes ago over Nostr",
                timestamp: Date().addingTimeInterval(-600),
                isRelay: false,
                isPrivate: true,
                senderPeerID: stablePeerID
            ),
            to: .directPeer(stablePeerID)
        )
        store.markUnread(.directPeer(stablePeerID))

        // Consolidating 64-hex -> 16-hex when Alice comes into BLE range must keep unread!
        let hadUnreadToShort = manager.consolidateMessages(for: shortPeerID, persistedReadReceipts: [])
        #expect(hadUnreadToShort)
        #expect(store.unreadConversations.contains(.directPeer(shortPeerID)))

        // Manually marked unread (even with persisted read receipt) consolidating 16-hex -> 64-hex must ALSO keep unread!
        let hadUnreadToStable = manager.consolidateMessages(
            for: stablePeerID,
            persistedReadReceipts: ["old-unread-dm"]
        )
        #expect(hadUnreadToStable)
        #expect(store.unreadConversations.contains(.directPeer(stablePeerID)))
    }

    // MARK: - [M12 / #11-M3] Snapshot Origin Channel in Async `/pay <amount>`

    @Test("M12: Async /pay <amount> snapshots origin public channel so switching to another channel or DM mid-split never misroutes token")
    func asyncPayAmountSnapshotsOriginChannelAcrossChatSwitches() async throws {
        let (vm, transport, _, _, historyURL, defaults, suiteName) = makeIsolatedEnvironment()
        defer {
            try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent())
            defaults.removePersistentDomain(forName: suiteName)
        }

        let originGeo = GeohashChannel(level: .city, geohash: "u4pruydq")
        let otherGeo = GeohashChannel(level: .city, geohash: "9q8yyk8y")
        let privatePeer = PeerID(str: "abcd1234abcd1234")
        transport.connectedPeers.insert(privatePeer)
        transport.peerNicknames[privatePeer] = "Bob"

        vm.switchLocationChannel(to: .location(originGeo))
        #expect(vm.activeChannel == .location(originGeo))

        var tokenContinuation: CheckedContinuation<String, Error>?
        vm.commandProcessor.cashuSpendableBalance = { _ in 500 }
        vm.commandProcessor.prepareCashuSendToken = { _, _, _, _, _ in
            try await withCheckedThrowingContinuation { continuation in
                tokenContinuation = continuation
            }
        }

        let commandResult = vm.commandProcessor.process("/pay 42 coffee public")
        guard case .success = commandResult else {
            Issue.record("Expected /pay 42 coffee public to start async preparation")
            return
        }

        #expect(await TestHelpers.waitUntil(
            { tokenContinuation != nil },
            timeout: TestConstants.settleTimeout
        ))

        // Switch BOTH public channel AND open a private DM while mint split is in flight!
        vm.switchLocationChannel(to: .location(otherGeo))
        vm.startPrivateChat(with: privatePeer)
        #expect(vm.selectedPrivateChatPeer == privatePeer)
        #expect(vm.activeChannel == .location(otherGeo))

        let mintedToken = "cashuAeyJ0b2tlbiI6W3sibWludCI6Imh0dHBzOi8vbWludC5leGFtcGxlLmNvbSIsInByb29mcyI6W3siYW1vdW50Ijo0MiwiaWQiOiIwMDlhMWYyOTMyNTNlNDFlIiwic2VjcmV0IjoicyIsIkMiOiIwMmMifV19XSwidW5pdCI6InNhdCJ9"
        tokenContinuation?.resume(returning: mintedToken)

        let originConvID = ConversationID(channelID: .location(originGeo))
        let otherConvID = ConversationID(channelID: .location(otherGeo))
        #expect(await TestHelpers.waitUntil({
            vm.conversations.conversationsByID[originConvID]?.messages.contains(where: { $0.content == mintedToken }) == true
        }, timeout: TestConstants.settleTimeout))

        // Must NOT have leaked into the newly opened private DM or the newly selected geohash channel!
        #expect(vm.conversations.conversationsByID[.directPeer(privatePeer)]?.messages.contains(where: { $0.content == mintedToken }) != true)
        #expect(vm.conversations.conversationsByID[otherConvID]?.messages.contains(where: { $0.content == mintedToken }) != true)
        #expect(transport.sentPrivateMessages.isEmpty)
    }

    @Test("Async /pay <amount> in DM aborts on mid-flight panic wipe without resurrecting wiped DM thread")
    func asyncPayInDMAbortsOnMidFlightPanicWipeWithoutResurrectingThread() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            for shouldThrow in [true, false] {
                let (vm, transport, _, _, historyURL, defaults, suiteName) = makeIsolatedEnvironment()
                defer {
                    try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent())
                    defaults.removePersistentDomain(forName: suiteName)
                }

                let peerID = PeerID(str: "abcd1234abcd1234")
                transport.connectedPeers.insert(peerID)
                transport.peerNicknames[peerID] = "Alice"
                vm.startPrivateChat(with: peerID)

                var tokenContinuation: CheckedContinuation<String, Error>?
                var cancelledTokens: [String] = []
                vm.commandProcessor.cashuSpendableBalance = { _ in 500 }
                vm.commandProcessor.prepareCashuSendToken = { _, _, _, _, _ in
                    try await withCheckedThrowingContinuation { continuation in
                        tokenContinuation = continuation
                    }
                }
                vm.commandProcessor.cancelPreparedCashuSendToken = { token in
                    cancelledTokens.append(token)
                }

                let result = vm.commandProcessor.process("/pay 25 coffee")
                guard case .success = result else {
                    Issue.record("Expected /pay 25 coffee to start async preparation")
                    return
                }

                #expect(await TestHelpers.waitUntil(
                    { tokenContinuation != nil },
                    timeout: TestConstants.settleTimeout
                ))

                #expect(vm.panicClearAllData(restartServices: false))
                #expect(vm.conversations.conversationsByID[.directPeer(peerID)] == nil)

                // Guard on addLocalPrivateSystemMessage while isPanicResetting is true
                vm.isPanicResetting = true
                vm.addLocalPrivateSystemMessage("should be ignored", to: peerID)
                vm.isPanicResetting = false
                #expect(vm.conversations.conversationsByID[.directPeer(peerID)] == nil)

                if shouldThrow {
                    tokenContinuation?.resume(throwing: CashuWalletError.storageUnavailable)
                } else {
                    tokenContinuation?.resume(returning: "cashuA_stale_post_wipe_token")
                }

                #expect(await TestHelpers.waitUntil(
                    { vm.commandProcessor.activePayTaskCount == 0 },
                    timeout: TestConstants.settleTimeout
                ))

                #expect(vm.conversations.conversationsByID[.directPeer(peerID)] == nil)
                #expect(transport.sentPrivateMessages.isEmpty)
                #expect(cancelledTokens.isEmpty)
            }
        }
    }

    @Test("Async /pay <amount> aborts and rolls back token when mesh or GeoDM peer is blocked mid-flight")
    func asyncPayAbortsAndRollsBackWhenPeerBlockedMidFlight() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            // 1. Mesh peer blocked mid-flight
            do {
                let (vm, transport, _, _, historyURL, defaults, suiteName) = makeIsolatedEnvironment()
                defer {
                    try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent())
                    defaults.removePersistentDomain(forName: suiteName)
                }

                let noiseKey = Data(repeating: 0x42, count: 32)
                let peerID = PeerID(str: String(noiseKey.sha256Fingerprint().prefix(16)))
                transport.connectedPeers.insert(peerID)
                transport.peerNicknames[peerID] = "Alice"
                transport.peerFingerprints[peerID] = noiseKey.sha256Fingerprint()
                transport.updatePeerSnapshots([
                    TransportPeerSnapshot(
                        peerID: peerID,
                        nickname: "Alice",
                        isConnected: true,
                        noisePublicKey: noiseKey,
                        lastSeen: Date()
                    )
                ])
                #expect(await TestHelpers.waitUntil(
                    { vm.unifiedPeerService.getPeer(by: peerID) != nil },
                    timeout: TestConstants.settleTimeout
                ))
                vm.startPrivateChat(with: peerID)

                var tokenContinuation: CheckedContinuation<String, Error>?
                var cancelledTokens: [String] = []
                vm.commandProcessor.cashuSpendableBalance = { _ in 500 }
                vm.commandProcessor.prepareCashuSendToken = { _, _, _, _, _ in
                    try await withCheckedThrowingContinuation { continuation in
                        tokenContinuation = continuation
                    }
                }
                vm.commandProcessor.cancelPreparedCashuSendToken = { token in
                    cancelledTokens.append(token)
                }

                let result = vm.commandProcessor.process("/pay 25")
                guard case .success = result else {
                    Issue.record("Expected /pay 25 to start async preparation")
                    return
                }

                #expect(await TestHelpers.waitUntil(
                    { tokenContinuation != nil },
                    timeout: TestConstants.settleTimeout
                ))

                vm.blockMeshPeer(peerID: peerID, displayName: "Alice")
                #expect(vm.isPeerBlocked(peerID))

                let mintedToken = "cashuB_blocked_peer_token"
                tokenContinuation?.resume(returning: mintedToken)

                #expect(await TestHelpers.waitUntil(
                    { cancelledTokens == [mintedToken] && vm.commandProcessor.activePayTaskCount == 0 },
                    timeout: TestConstants.settleTimeout
                ))
                #expect(transport.sentPrivateMessages.isEmpty)
                #expect(vm.conversations.conversationsByID[.directPeer(peerID)]?.messages.contains(where: { $0.content == mintedToken }) != true)

                // Pre-blocked peer refuses /pay synchronously without invoking prepareCashuSendToken
                var prepareCalledForBlocked = false
                vm.commandProcessor.prepareCashuSendToken = { _, _, _, _, _ in
                    prepareCalledForBlocked = true
                    return "unexpected"
                }
                if case .error = vm.commandProcessor.process("/pay 10") {
                    // Expected refusal
                } else {
                    Issue.record("Expected synchronous error when paying a blocked peer")
                }
                #expect(!prepareCalledForBlocked)
            }

            // 2. GeoDM peer blocked mid-flight
            do {
                let (vm, transport, _, _, historyURL, defaults, suiteName) = makeIsolatedEnvironment()
                defer {
                    try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent())
                    defaults.removePersistentDomain(forName: suiteName)
                }

                let geoSender = try NostrIdentity.generate()
                let geoPeerID = PeerID(nostr_: geoSender.publicKeyHex)
                vm.registerGeoDMGeohash("u4pruydq", for: geoPeerID)
                vm.registerNostrKeyMapping(geoSender.publicKeyHex, for: geoPeerID)
                vm.startPrivateChat(with: geoPeerID)

                var tokenContinuation: CheckedContinuation<String, Error>?
                var cancelledTokens: [String] = []
                vm.commandProcessor.cashuSpendableBalance = { _ in 500 }
                vm.commandProcessor.prepareCashuSendToken = { _, _, _, _, _ in
                    try await withCheckedThrowingContinuation { continuation in
                        tokenContinuation = continuation
                    }
                }
                vm.commandProcessor.cancelPreparedCashuSendToken = { token in
                    cancelledTokens.append(token)
                }

                let result = vm.commandProcessor.process("/pay 15")
                guard case .success = result else {
                    Issue.record("Expected /pay 15 to start async preparation in GeoDM")
                    return
                }

                #expect(await TestHelpers.waitUntil(
                    { tokenContinuation != nil },
                    timeout: TestConstants.settleTimeout
                ))

                vm.blockGeohashUser(pubkeyHexLowercased: geoSender.publicKeyHex.lowercased(), displayName: "geoPeer")

                let mintedToken = "cashuB_blocked_geodm_token"
                tokenContinuation?.resume(returning: mintedToken)

                #expect(await TestHelpers.waitUntil(
                    { cancelledTokens == [mintedToken] && vm.commandProcessor.activePayTaskCount == 0 },
                    timeout: TestConstants.settleTimeout
                ))
                #expect(transport.sentPrivateMessages.isEmpty)
                #expect(vm.conversations.conversationsByID[.directPeer(geoPeerID)]?.messages.isEmpty != false)
            }
        }
    }

    @Test("Async /pay <amount> in group chat aborts on mid-flight /group leave without resurrecting thread, and normal DM /pay succeeds")
    func asyncPayAbortsOnMidFlightGroupLeaveAndSucceedsNormallyInDM() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            // 1. Mid-flight /group leave aborts and rolls back token without resurrecting group thread
            do {
                let (vm, transport, _, _, historyURL, defaults, suiteName) = makeIsolatedEnvironment()
                defer {
                    try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent())
                    defaults.removePersistentDomain(forName: suiteName)
                }

                let createRes = vm.groupCoordinator.createGroup(named: "Payments")
                if case .error(let err) = createRes {
                    Issue.record("Failed to create group: \(err)")
                }
                let groupPeerID = try #require(vm.selectedPrivateChatPeer)
                #expect(groupPeerID.isGroup)

                var tokenContinuation: CheckedContinuation<String, Error>?
                var cancelledTokens: [String] = []
                vm.commandProcessor.cashuSpendableBalance = { _ in 500 }
                vm.commandProcessor.prepareCashuSendToken = { _, _, _, _, _ in
                    try await withCheckedThrowingContinuation { continuation in
                        tokenContinuation = continuation
                    }
                }
                vm.commandProcessor.cancelPreparedCashuSendToken = { token in
                    cancelledTokens.append(token)
                }

                let result = vm.commandProcessor.process("/pay 30")
                guard case .success = result else {
                    Issue.record("Expected /pay 30 to start async preparation in group")
                    return
                }

                #expect(await TestHelpers.waitUntil(
                    { tokenContinuation != nil },
                    timeout: TestConstants.settleTimeout
                ))

                if case .success = vm.commandProcessor.process("/group leave") {
                    // Left group mid-flight
                } else {
                    Issue.record("Expected /group leave to succeed")
                }
                #expect(vm.conversations.conversationsByID[.directPeer(groupPeerID)] == nil)

                let mintedToken = "cashuB_left_group_token"
                tokenContinuation?.resume(returning: mintedToken)

                #expect(await TestHelpers.waitUntil(
                    { cancelledTokens == [mintedToken] && vm.commandProcessor.activePayTaskCount == 0 },
                    timeout: TestConstants.settleTimeout
                ))
                #expect(transport.sentPrivateMessages.isEmpty)
                #expect(vm.conversations.conversationsByID[.directPeer(groupPeerID)] == nil)
            }

            // 2. Normal unblocked DM /pay <amount> succeeds even if user switches back to #mesh mid-flight
            do {
                let (vm, transport, _, _, historyURL, defaults, suiteName) = makeIsolatedEnvironment()
                defer {
                    try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent())
                    defaults.removePersistentDomain(forName: suiteName)
                }

                let peerID = PeerID(str: "1122334455667788")
                transport.connectedPeers.insert(peerID)
                transport.peerNicknames[peerID] = "Bob"
                vm.startPrivateChat(with: peerID)

                var tokenContinuation: CheckedContinuation<String, Error>?
                var cancelledTokens: [String] = []
                vm.commandProcessor.cashuSpendableBalance = { _ in 500 }
                vm.commandProcessor.prepareCashuSendToken = { _, _, _, _, _ in
                    try await withCheckedThrowingContinuation { continuation in
                        tokenContinuation = continuation
                    }
                }
                vm.commandProcessor.cancelPreparedCashuSendToken = { token in
                    cancelledTokens.append(token)
                }

                let result = vm.commandProcessor.process("/pay 20")
                guard case .success = result else {
                    Issue.record("Expected /pay 20 to start async preparation in DM")
                    return
                }

                #expect(await TestHelpers.waitUntil(
                    { tokenContinuation != nil },
                    timeout: TestConstants.settleTimeout
                ))

                vm.endPrivateChat()
                let mintedToken = "cashuA_normal_dm_token"
                tokenContinuation?.resume(returning: mintedToken)

                #expect(await TestHelpers.waitUntil({
                    vm.conversations.conversationsByID[.directPeer(peerID)]?.messages.contains(where: { $0.content == mintedToken }) == true
                        && vm.commandProcessor.activePayTaskCount == 0
                }, timeout: TestConstants.settleTimeout))
                #expect(cancelledTokens.isEmpty)
            }
        }
    }

    @Test("Async /pay <amount> aborts and rolls back token on mid-flight identity change")
    func asyncPayAbortsAndRollsBackOnMidFlightIdentityChange() async {
        await SharedStateTestGate.shared.withSharedAccess {
            let (vm, transport, _, _, historyURL, defaults, suiteName) = makeIsolatedEnvironment()
            defer {
                try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent())
                defaults.removePersistentDomain(forName: suiteName)
            }

            let peerID = PeerID(str: "9988776655443322")
            transport.connectedPeers.insert(peerID)
            transport.peerNicknames[peerID] = "Carol"
            vm.startPrivateChat(with: peerID)

            var tokenContinuation: CheckedContinuation<String, Error>?
            var cancelledTokens: [String] = []
            vm.commandProcessor.cashuSpendableBalance = { _ in 500 }
            vm.commandProcessor.prepareCashuSendToken = { _, _, _, _, _ in
                try await withCheckedThrowingContinuation { continuation in
                    tokenContinuation = continuation
                }
            }
            vm.commandProcessor.cancelPreparedCashuSendToken = { token in
                cancelledTokens.append(token)
            }

            let result = vm.commandProcessor.process("/pay 50")
            guard case .success = result else {
                Issue.record("Expected /pay 50 to start async preparation")
                return
            }

            #expect(await TestHelpers.waitUntil(
                { tokenContinuation != nil },
                timeout: TestConstants.settleTimeout
            ))

            vm.conversations.clearAll()
            vm.commandProcessor.invalidateInFlightPays()
            let mintedToken = "cashuB_identity_restore_token"
            tokenContinuation?.resume(returning: mintedToken)

            #expect(await TestHelpers.waitUntil(
                { cancelledTokens == [mintedToken] && vm.commandProcessor.activePayTaskCount == 0 },
                timeout: TestConstants.settleTimeout
            ))
            #expect(transport.sentPrivateMessages.isEmpty)
            #expect(vm.conversations.conversationsByID[.directPeer(peerID)] == nil)
        }
    }

    // MARK: - [M13 / #11-M4] `/block` & `/unblock` for Offline 64-Hex Contacts & Route Cleanup

    @Test("M13: /block and /unblock work for offline 64-hex contacts and run nostrPeerRouteStore cleanup, syncDirectNostrRoutes, and refreshPeers")
    func blockAndUnblockOfflineContactCleansRoutesAndRefreshesPeers() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (vm, _, _, _, historyURL, defaults, suiteName) = makeIsolatedEnvironment()
            defer {
                try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent())
                defaults.removePersistentDomain(forName: suiteName)
            }

            // Unique 32-byte Noise key so parallel tests touching FavoritesPersistenceService.shared never collide.
            var noiseKey = Data(count: 32)
            for idx in 0..<32 { noiseKey[idx] = UInt8.random(in: 1...254) }
            let fingerprint = noiseKey.sha256Fingerprint()
            let peerNostr = try NostrIdentity.generate()
            let uniqueNickname = "offlinePeer_\(UUID().uuidString.prefix(6))"

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: peerNostr.npub,
                peerNickname: uniqueNickname
            )
            defer { FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: noiseKey) }

            vm.nostrPeerRouteStore.upsert(
                noisePublicKey: noiseKey,
                nostrPubkey: peerNostr.npub,
                nickname: uniqueNickname
            )
            vm.syncDirectNostrRoutes()
            vm.unifiedPeerService.refreshPeers()

            let stablePeerID = PeerID(hexData: noiseKey)
            #expect(vm.meshService.getFingerprint(for: stablePeerID) == nil)
            #expect(vm.nostrPeerRouteStore.routes[noiseKey] != nil)
            #expect(vm.hasDirectNostrRoute(for: stablePeerID))
            #expect(vm.messageRouter.nostrTransport?.isPeerReachable(stablePeerID) == true)
            #expect(vm.unifiedPeerService.peers.contains(where: { $0.peerID == stablePeerID }))

            // Execute `/block @<offlineContact>` with zero BLE session.
            let blockResult = vm.commandProcessor.process("/block @\(uniqueNickname)")
            if case .success(let msg) = blockResult {
                #expect(msg?.contains(uniqueNickname) == true)
            } else {
                Issue.record("Expected /block to succeed for offline 64-hex contact, got \(blockResult)")
            }

            #expect(vm.identityManager.isBlocked(fingerprint: fingerprint))
            #expect(vm.identityManager.isNostrBlocked(pubkeyHexLowercased: peerNostr.publicKeyHex.lowercased()))
            #expect(vm.nostrPeerRouteStore.routes[noiseKey] == nil)
            #expect(!vm.hasDirectNostrRoute(for: stablePeerID))
            #expect(vm.messageRouter.nostrTransport?.isPeerReachable(stablePeerID) != true)
            #expect(!vm.unifiedPeerService.peers.contains(where: { $0.peerID == stablePeerID }))

            // Execute `/unblock @<offlineContact>` while still offline (and removed from favorites & route store).
            let unblockResult = vm.commandProcessor.process("/unblock @\(uniqueNickname)")
            if case .success(let msg) = unblockResult {
                #expect(msg == "unblocked \(uniqueNickname)")
            } else {
                Issue.record("Expected /unblock to succeed for offline blocked contact, got \(unblockResult)")
            }

            #expect(!vm.identityManager.isBlocked(fingerprint: fingerprint))
            #expect(!vm.identityManager.isNostrBlocked(pubkeyHexLowercased: peerNostr.publicKeyHex.lowercased()))
        }
    }

    // MARK: - [M14 / #11-M5] `/hug` & `/slap` Across All Private Chat Types

    @Test("M14: /hug and /slap work in offline 64-hex DMs, GeoDMs, and Groups, and never misroute to a third peer")
    func hugAndSlapInPrivateChatsRouteViaSelectedConversation() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (vm, transport, _, _, historyURL, defaults, suiteName) = makeIsolatedEnvironment()
            defer {
                try? FileManager.default.removeItem(at: historyURL.deletingLastPathComponent())
                defaults.removePersistentDomain(forName: suiteName)
            }
            vm.nickname = "me"

            // 1. Offline 64-hex favorite (meshService.peerNickname == nil): routes via MessageRouter & adds local confirmation.
            var offlineKey = Data(count: 32)
            for idx in 0..<32 { offlineKey[idx] = UInt8.random(in: 1...254) }
            let offlinePeerID = PeerID(hexData: offlineKey)
            let offlineNick = "diana_\(UUID().uuidString.prefix(5))"
            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: offlineKey,
                peerNostrPublicKey: nil,
                peerNickname: offlineNick
            )
            defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: offlineKey) }
            vm.unifiedPeerService.refreshPeers()

            #expect(transport.peerNickname(peerID: offlinePeerID) == nil)
            vm.selectedPrivateChatPeer = offlinePeerID
            let hugOffline = vm.commandProcessor.process("/hug @\(offlineNick)")
            if case .handled = hugOffline {} else {
                Issue.record("Expected .handled for /hug in offline 64-hex DM")
            }
            #expect(vm.privateChats[offlinePeerID]?.contains(where: { $0.content == "🫂 you hugged \(offlineNick)" }) == true)

            // 2. Typing `/hug @otherPeer` while inside offlinePeerID's DM must stay in offlinePeerID, NEVER leak a PM to otherPeer!
            let thirdPeerID = PeerID(str: "9988776655443322")
            transport.connectedPeers.insert(thirdPeerID)
            transport.peerNicknames[thirdPeerID] = "mallory"
            transport.updatePeerSnapshots([
                TransportPeerSnapshot(
                    peerID: thirdPeerID,
                    nickname: "mallory",
                    isConnected: true,
                    noisePublicKey: Data(repeating: 0x77, count: 32),
                    lastSeen: Date()
                )
            ])
            #expect(await TestHelpers.waitUntil(
                { vm.unifiedPeerService.getPeer(by: thirdPeerID) != nil },
                timeout: TestConstants.settleTimeout
            ))

            _ = vm.commandProcessor.process("/slap @mallory")
            #expect(transport.sentPrivateMessages.filter { $0.peerID == thirdPeerID }.isEmpty)
            #expect(vm.privateChats[offlinePeerID]?.contains(where: { $0.content.contains("you slapped mallory") }) == true)

            // 3. GeoDM (`nostr_...`): queues GeoDM emote and adds local confirmation even when meshService has no entry.
            let geoSender = try NostrIdentity.generate()
            let geoPeerID = PeerID(nostr_: geoSender.publicKeyHex)
            vm.registerGeoDMGeohash("u4pruydq", for: geoPeerID)
            vm.registerNostrKeyMapping(geoSender.publicKeyHex, for: geoPeerID)
            vm.geoNicknames[geoSender.publicKeyHex.lowercased()] = "geofriend"
            vm.selectedPrivateChatPeer = geoPeerID

            let hugGeo = vm.commandProcessor.process("/hug @geofriend")
            if case .handled = hugGeo {} else {
                Issue.record("Expected .handled for /hug in GeoDM")
            }
            #expect(vm.privateChats[geoPeerID]?.contains(where: { $0.content == "🫂 you hugged geofriend" }) == true)

            // 4. Private Group (`group_...`): seals and sends group emote to the group conversation.
            let createRes = vm.groupCoordinator.createGroup(named: "Crew")
            if case .error(let err) = createRes {
                Issue.record("Failed to create test group: \(err)")
            }
            let groupPeerID = try #require(vm.selectedPrivateChatPeer)
            #expect(groupPeerID.isGroup)
            let slapGroup = vm.commandProcessor.process("/slap @me")
            if case .handled = slapGroup {} else {
                Issue.record("Expected .handled for /slap in group chat")
            }
            #expect(vm.privateChats[groupPeerID]?.contains(where: { $0.content == "* 🐟 me slaps me around a bit with a large trout *" }) == true)
        }
    }

    // MARK: - [M15 / #11-M6] Nostr Delivery & Read Receipts Release BLE Media Reconnect-Retry Buffer

    @Test("M15: Nostr handleDelivered and handleReadReceipt call confirmPrivateMediaDelivery for authenticated outgoing messages")
    func nostrDeliveryAndReadReceiptsConfirmPrivateMediaDelivery() throws {
        final class MediaConfirmingMockContext: ChatPrivateConversationContext, ChatPrivateMediaDeliveryConfirming {
            var nickname = "me"
            var myPeerID = PeerID(str: "1111222233334444")
            var activeChannel: ChannelID = .mesh
            var privateChats: [PeerID: [BitchatMessage]] = [:]
            var sentReadReceipts: Set<String> = []
            var selectedPrivateChatPeer: PeerID?
            var isAppActive = true
            var isStealthMode = false
            var sendReadReceiptsEnabled = true
            var isNostrRelayConnected = true
            var nostrKeyMapping: [PeerID: String] = [:]
            private(set) var confirmedMediaMessageIDs: [String] = []

            func confirmPrivateMediaDelivery(_ messageID: String) {
                confirmedMediaMessageIDs.append(messageID)
            }
            func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool {
                privateChats[peerID, default: []].append(message)
                return true
            }
            func markPrivateChatRead(_: PeerID) {}
            func upsertPrivateMessage(_ message: BitchatMessage, in peerID: PeerID) {
                privateChats[peerID, default: []].append(message)
            }
            func setPrivateDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String, peerID: PeerID) -> Bool {
                guard let idx = privateChats[peerID]?.firstIndex(where: { $0.id == messageID }) else { return false }
                privateChats[peerID]?[idx].deliveryStatus = status
                return true
            }
            func markPrivateChatUnread(_: PeerID) {}
            func migratePrivateChat(from _: PeerID, to _: PeerID) {}
            func hasHandledRead(_: String, in _: PeerID) -> Bool { false }
            func markReadReceiptSent(_: String, in _: PeerID) -> Bool { true }
            func markReadReceiptWithheld(_: String, in _: PeerID) -> Bool { true }
            func markGeoDeliveryAckSent(_: String, fromIdentity _: String) -> Bool { true }
            func handOffSelectedPrivateChat(from _: [PeerID], to _: PeerID) {}
            func peerNickname(for _: PeerID) -> String? { "Alice" }
            func isPeerConnected(_: PeerID) -> Bool { false }
            func isPeerReachable(_: PeerID) -> Bool { false }
            func isPeerBlocked(_: PeerID) -> Bool { false }
            func noisePublicKey(for peerID: PeerID) -> Data? { peerID.noiseKey }
            func getFingerprint(for peerID: PeerID) -> String? { peerID.noiseKey?.sha256Fingerprint() }
            func storedFingerprint(for _: PeerID) -> String? { nil }
            func clearStoredFingerprint(for _: PeerID) {}
            func isNostrBlocked(pubkeyHexLowercased _: String) -> Bool { false }
            func displayNameForNostrPubkey(_: String) -> String { "Alice" }
            func deriveNostrIdentity(forGeohash _: String) throws -> NostrIdentity { try NostrIdentity.generate() }
            func isOutgoingPrivateMessage(_ messageID: String, toAny peerIDs: Set<PeerID>) -> Bool {
                peerIDs.contains { peerID in
                    privateChats[peerID]?.contains { $0.id == messageID && $0.senderPeerID == myPeerID } ?? false
                }
            }
            func routePrivateMessage(_: String, to _: PeerID, recipientNickname _: String, messageID _: String) {}
            func markMessageDelivered(_: String, for _: [PeerID]) -> Bool { true }
            func routeReadReceipt(_: ReadReceipt, to _: PeerID) -> Bool { true }
            func sendGeohashPrivateMessage(_: String, toRecipientHex _: String, from _: NostrIdentity, messageID _: String) {}
            func sendGeohashDeliveryAck(for _: String, toRecipientHex _: String, from _: NostrIdentity) {}
            func sendGeohashReadReceipt(_: String, toRecipientHex _: String, from _: NostrIdentity) {}
            func addLocalPrivateSystemMessage(_: String, to _: PeerID) {}
            func favoriteRelationship(forNoiseKey _: Data) -> FavoritesPersistenceService.FavoriteRelationship? { nil }
            func favoriteRelationship(forPeerID _: PeerID) -> FavoritesPersistenceService.FavoriteRelationship? { nil }
            func favoriteNoiseKey(forNostrPubkey _: String) -> Data? { nil }
            func storedNostrPubkeyDiffers(forNoiseKey _: Data, from _: String) -> Bool { false }
            var nostrBindingStoresLoaded: Bool { true }
            func waitForNostrBindingStores() async -> Bool { true }
            func myNoisePublicKey() -> Data { Data(repeating: 0x09, count: 32) }
            func updatePeerFavoritedUs(noiseKey _: Data, favorited _: Bool, nickname _: String, nostrPublicKey _: String?) {}
            func notifyPrivateMessage(from _: String, message _: String, peerID _: PeerID) {}
        }

        let context = MediaConfirmingMockContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)

        let peerNoiseKey = Data(repeating: 0x44, count: 32)
        let peerID = PeerID(hexData: peerNoiseKey)
        let otherPeerID = PeerID(hexData: Data(repeating: 0x55, count: 32))
        let senderNostr = try NostrIdentity.generate()

        let mediaMsg1 = try #require(
            PrivateMediaMessageIdentity.stableID(
                senderPeerID: context.myPeerID,
                recipientPeerID: peerID,
                fileName: "voice_0011223344556677.m4a"
            )
        )
        let mediaMsg2 = try #require(
            PrivateMediaMessageIdentity.stableID(
                senderPeerID: context.myPeerID,
                recipientPeerID: peerID,
                fileName: "voice_8899aabbccddeeff.m4a"
            )
        )

        _ = context.appendPrivateMessage(
            BitchatMessage(
                id: mediaMsg1,
                sender: "me",
                content: "[voice] voice_1.m4a",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: context.myPeerID,
                deliveryStatus: .sent
            ),
            to: peerID
        )
        _ = context.appendPrivateMessage(
            BitchatMessage(
                id: mediaMsg2,
                sender: "me",
                content: "[voice] voice_2.m4a",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: context.myPeerID,
                deliveryStatus: .sent
            ),
            to: peerID
        )

        // Unrelated peer forging a receipt for mediaMsg1 must NOT release Alice's media retry!
        let spoofedPayload = NoisePayload(type: .delivered, data: Data(mediaMsg1.utf8))
        // Override markMessageDelivered return for unrelated peer check:
        let unrelatedGeo = PeerID(nostr_: String(repeating: "ef", count: 32))
        coordinator.handleDelivered(spoofedPayload, senderPubkey: String(repeating: "ef", count: 32), convKey: unrelatedGeo)
        #expect(context.confirmedMediaMessageIDs.isEmpty)

        // Authenticated Nostr DELIVERED receipt from Alice releases mediaMsg1!
        coordinator.handleDelivered(
            NoisePayload(type: .delivered, data: Data(mediaMsg1.utf8)),
            senderPubkey: senderNostr.publicKeyHex,
            convKey: peerID
        )
        #expect(context.confirmedMediaMessageIDs == [mediaMsg1])

        // Authenticated Nostr READ receipt from Alice releases mediaMsg2!
        coordinator.handleReadReceipt(
            NoisePayload(type: .readReceipt, data: Data(mediaMsg2.utf8)),
            senderPubkey: senderNostr.publicKeyHex,
            convKey: peerID
        )
        #expect(context.confirmedMediaMessageIDs == [mediaMsg1, mediaMsg2])
        _ = otherPeerID
    }
}
