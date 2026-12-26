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
import CryptoKit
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
        readData: (@Sendable (URL) throws -> Data)? = nil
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
        let historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("audit-history-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("private-chats.sealed")
        let identityManager = MockIdentityManager(keychain)
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let transport = MockTransport()
        let historyStore = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: historyURL,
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
            encryptedHistoryStore: historyStore
        )
        return (viewModel, transport, keychain, historyStore, historyURL, defaults, suiteName)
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

    private func withIsolatedHistoryDir(
        _ prefix: String = "history-retry",
        _ body: (URL, URL) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent("private-chats.sealed")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        try await body(directory, url)
    }

    private func makeHistoryStore(
        keychain: MockKeychain,
        url: URL,
        notificationCenter: NotificationCenter,
        persistenceEnabledProvider: @escaping () -> Bool = { true },
        readData: (@Sendable (URL) throws -> Data)? = nil
    ) -> EncryptedHistoryStore {
        EncryptedHistoryStore(
            keychain: keychain,
            fileURL: url,
            persistenceEnabledProvider: persistenceEnabledProvider,
            notificationCenter: notificationCenter,
            readData: readData
        )
    }

    @Test("A later private message persists after a failed history write")
    func laterMessageSurvivesFailedHistoryWrite() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let center = NotificationCenter()
            let (vm, _, keychain, store, url, defaults, suite) = makeIsolatedEnvironment(notificationCenter: center)
            let directory = url.deletingLastPathComponent()
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                try? FileManager.default.removeItem(at: directory)
                defaults.removePersistentDomain(forName: suite)
            }
            try #require(await TestHelpers.waitUntil({ !store.isLoadInFlight }, timeout: TestConstants.settleTimeout))
            let peer = PeerID(str: "1234567890abcdef")
            @MainActor func receive(_ id: String) {
                vm.handlePrivateMessage(BitchatMessage(
                    id: id, sender: "Alice", content: id, timestamp: Date(),
                    isRelay: false, isPrivate: true, senderPeerID: peer
                ))
            }

            receive("A")
            vm.flushPersistedPrivateHistorySynchronously()
            let original = try Data(contentsOf: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
            receive("B")
            vm.flushPersistedPrivateHistorySynchronously()
            try #require(try Data(contentsOf: url) == original)
            #expect(!store.isLoadUnavailable)

            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            receive("C")
            try #require(vm.privateChats[peer]?.map(\.id) == ["A", "B", "C"])
            try #require(await TestHelpers.waitUntil({ vm.historyPersistTask == nil }, timeout: TestConstants.settleTimeout))
            let fresh = makeHistoryStore(keychain: keychain, url: url, notificationCenter: NotificationCenter())
            let reopened = try #require(fresh.load())
            #expect(reopened.messagesByPeerID[peer.id]?.map(\.id) == ["A", "B", "C"])
        }
    }

    @Test("Unlock during pending debounce writes one fresh snapshot including newer messages")
    func debounceWindowUnlockWritesSingleFreshSnapshot() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let center = NotificationCenter()
            let (vm, _, keychain, store, url, defaults, suite) = makeIsolatedEnvironment(notificationCenter: center)
            let directory = url.deletingLastPathComponent()
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                try? FileManager.default.removeItem(at: directory)
                defaults.removePersistentDomain(forName: suite)
            }
            try #require(await TestHelpers.waitUntil({ !store.isLoadInFlight }, timeout: TestConstants.settleTimeout))
            let peer = PeerID(str: "1234567890abcdef")
            @MainActor func receive(_ id: String) {
                vm.handlePrivateMessage(BitchatMessage(
                    id: id, sender: "Alice", content: id, timestamp: Date(),
                    isRelay: false, isPrivate: true, senderPeerID: peer
                ))
            }

            receive("A")
            vm.flushPersistedPrivateHistorySynchronously()
            let beforeFailure = try Data(contentsOf: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
            receive("B")
            vm.flushPersistedPrivateHistorySynchronously()
            try #require(try Data(contentsOf: url) == beforeFailure)
            try #require(store.writeGate.pendingGeneration() != nil)
            #expect(!store.isLoadUnavailable)

            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            receive("C")
            let debounceTask = try #require(vm.historyPersistTask)
            let retryCount = OSAllocatedUnfairLock(initialState: 0)
            let originalRetry = store.onPendingWriteRetry
            store.onPendingWriteRetry = {
                retryCount.withLock { $0 += 1 }
                originalRetry?()
            }
            let writesBeforeUnlock = store.writeGate.current()
            center.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
            try #require(await TestHelpers.waitUntil({
                store.writeGate.pendingGeneration() == nil
            }, timeout: TestConstants.settleTimeout))

            #expect(debounceTask.isCancelled)
            #expect(vm.historyPersistTask == nil)
            #expect(retryCount.withLock { $0 == 1 })
            #expect(store.writeGate.current() == writesBeforeUnlock + 1)
            let fresh = makeHistoryStore(keychain: keychain, url: url, notificationCenter: NotificationCenter())
            let reopened = try #require(fresh.load())
            #expect(reopened.messagesByPeerID[peer.id]?.map(\.id) == ["A", "B", "C"])
        }
    }

    @Test("First-key storage failure recovers on unlock without invoking read recovery or pruning media")
    func firstKeyStorageFailureRecoversOnUnlockWithoutPruningMedia() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("history-retry-cache-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: isolatedCache, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                try await withIsolatedHistoryDir("history-first-key") { _, url in
                    let keychain = MockKeychain()
                    keychain.simulatedSaveError = .otherError(-25291)
                    let center = NotificationCenter()
                    let store = makeHistoryStore(keychain: keychain, url: url, notificationCenter: center)
                    let peer = PeerID(str: "1234567890abcdef")
                    let conversations = ConversationStore()
                    _ = conversations.append(
                        BitchatMessage(
                            id: "first-key-msg", sender: "Alice", content: "waiting",
                            timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: peer
                        ),
                        to: .directPeer(peer)
                    )
                    let readRecoveryCalled = OSAllocatedUnfairLock(initialState: false)
                    store.onProtectedDataRecovery = { _, _ in readRecoveryCalled.withLock { $0 = true } }
                    store.onPendingWriteRetry = { [weak store] in
                        store?.save(from: conversations, nostrKeyMapping: [:], synchronous: false)
                    }

                    let (_, orphanDesc, orphanURL) = try makeEncryptedMediaMessage(
                        id: "orphan-media", senderPeerID: peer, timestamp: Date(), seed: "write-only-retry"
                    )
                    defer { BlossomMediaService.removeCachedDecryptedFile(for: orphanDesc) }
                    try #require(FileManager.default.fileExists(atPath: orphanURL.path))

                    store.save(from: conversations, nostrKeyMapping: [:], synchronous: true)
                    #expect(!store.isLoadUnavailable)
                    try #require(!FileManager.default.fileExists(atPath: url.path))
                    try #require(store.writeGate.pendingGeneration() != nil)

                    keychain.simulatedSaveError = nil
                    center.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
                    try #require(await TestHelpers.waitUntil({
                        store.writeGate.pendingGeneration() == nil
                            && FileManager.default.fileExists(atPath: url.path)
                    }, timeout: TestConstants.settleTimeout))

                    #expect(!readRecoveryCalled.withLock { $0 })
                    #expect(FileManager.default.fileExists(atPath: orphanURL.path))
                    let fresh = makeHistoryStore(keychain: keychain, url: url, notificationCenter: NotificationCenter())
                    #expect(try #require(fresh.load()).messagesByPeerID[peer.id]?.map(\.id) == ["first-key-msg"])
                }
            }
        }
    }

    @Test("Failed Clear History removal retries on unlock and lets a newer message persist without stale merge")
    func emptyHistoryRemovalFailureVariants() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let peer = PeerID(str: "abcdef0123456789")
            @MainActor func msg(_ id: String) -> BitchatMessage {
                BitchatMessage(
                    id: id, sender: "Alice", content: id, timestamp: Date(),
                    isRelay: false, isPrivate: true, senderPeerID: peer
                )
            }

            // 1. Unlock retries empty removal without invoking read recovery; old message stays gone.
            do {
                let center = NotificationCenter()
                let (vm, _, keychain, store, url, defaults, suite) = makeIsolatedEnvironment(notificationCenter: center)
                let directory = url.deletingLastPathComponent()
                defer {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                    try? FileManager.default.removeItem(at: directory)
                    defaults.removePersistentDomain(forName: suite)
                }
                try #require(await TestHelpers.waitUntil({ !store.isLoadInFlight }, timeout: TestConstants.settleTimeout))
                let readRecoveryCalled = OSAllocatedUnfairLock(initialState: false)
                store.onProtectedDataRecovery = { _, _ in readRecoveryCalled.withLock { $0 = true } }

                vm.handlePrivateMessage(msg("old-msg"))
                vm.flushPersistedPrivateHistorySynchronously()
                let beforeClear = try Data(contentsOf: url)
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
                vm.conversations.clear(.directPeer(peer))
                vm.flushPersistedPrivateHistorySynchronously()
                #expect(!store.isLoadUnavailable)
                try #require(try Data(contentsOf: url) == beforeClear)
                try #require(store.writeGate.pendingGeneration() != nil)

                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                center.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
                try #require(await TestHelpers.waitUntil({
                    store.writeGate.pendingGeneration() == nil
                        && !FileManager.default.fileExists(atPath: url.path)
                }, timeout: TestConstants.settleTimeout))
                #expect(!readRecoveryCalled.withLock { $0 })
                #expect(makeHistoryStore(keychain: keychain, url: url, notificationCenter: NotificationCenter()).load() == nil)
            }

            // 2. New message after failed empty removal persists only the new message without merging stale disk.
            do {
                let (vm, _, keychain, store, url, defaults, suite) = makeIsolatedEnvironment(notificationCenter: NotificationCenter())
                let directory = url.deletingLastPathComponent()
                defer {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                    try? FileManager.default.removeItem(at: directory)
                    defaults.removePersistentDomain(forName: suite)
                }
                try #require(await TestHelpers.waitUntil({ !store.isLoadInFlight }, timeout: TestConstants.settleTimeout))
                vm.handlePrivateMessage(msg("cleared-A"))
                vm.flushPersistedPrivateHistorySynchronously()
                let beforeClear = try Data(contentsOf: url)
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
                vm.conversations.clear(.directPeer(peer))
                vm.flushPersistedPrivateHistorySynchronously()
                try #require(try Data(contentsOf: url) == beforeClear)
                try #require(store.writeGate.pendingGeneration() != nil)

                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                vm.handlePrivateMessage(msg("new-B"))
                vm.flushPersistedPrivateHistorySynchronously()
                #expect(store.writeGate.pendingGeneration() == nil)
                let fresh = makeHistoryStore(keychain: keychain, url: url, notificationCenter: NotificationCenter())
                #expect(try #require(fresh.load()).messagesByPeerID[peer.id]?.map(\.id) == ["new-B"])
            }
        }
    }

    @Test("Late completion of an older save does not settle a newer pending save")
    func olderQueuedSaveDoesNotSettleNewerPendingSave() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            try await withIsolatedHistoryDir("history-late-save") { _, url in
                let keychain = MockKeychain()
                let center = NotificationCenter()
                let store = makeHistoryStore(keychain: keychain, url: url, notificationCenter: center)
                let peer = PeerID(str: "0011223344556677")
                func snapshot(_ id: String) -> EncryptedHistoryStore.Snapshot {
                    EncryptedHistoryStore.Snapshot(messagesByPeerID: [
                        peer.id: [BitchatMessage(
                            id: id, sender: "Alice", content: id, timestamp: Date(),
                            isRelay: false, isPrivate: true, senderPeerID: peer
                        )]
                    ])
                }
                let newerSnapshot = snapshot("newer")
                store.onPendingWriteRetry = { [weak store] in
                    store?.persistSnapshot(newerSnapshot, synchronous: false)
                }

                // Seed cachedKey, pause the serial history queue synchronously with no suspension point,
                // enqueue an older write, and supersede it with a newer first-key failure.
                store.persistSnapshot(snapshot("seed"), synchronous: true)
                let releaseQueue = DispatchSemaphore(value: 0)
                let olderGen: UInt64
                let newerGen: UInt64
                do {
                    defer { releaseQueue.signal() }
                    store.fileStore.performOffMain { releaseQueue.wait() }
                    store.persistSnapshot(snapshot("older"), synchronous: false)
                    olderGen = try #require(store.writeGate.pendingGeneration())
                    store.cachedKey = nil
                    _ = keychain.deleteIdentityKey(forKey: EncryptedHistoryStore.encryptionKeyName)
                    keychain.simulatedSaveError = .otherError(-25291)
                    store.persistSnapshot(newerSnapshot, synchronous: false)
                    newerGen = try #require(store.writeGate.pendingGeneration())
                }
                #expect(newerGen != olderGen)
                // Simulate an older in-flight write finishing right after newerGen became active.
                #expect(!store.writeGate.settleIfMatching(olderGen))

                await withCheckedContinuation { continuation in
                    store.fileStore.performOffMain { continuation.resume() }
                }
                #expect(store.writeGate.pendingGeneration() == newerGen)

                keychain.simulatedSaveError = nil
                center.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
                try #require(await TestHelpers.waitUntil({
                    store.writeGate.pendingGeneration() == nil
                        && FileManager.default.fileExists(atPath: url.path)
                }, timeout: TestConstants.settleTimeout))
                let fresh = makeHistoryStore(keychain: keychain, url: url, notificationCenter: NotificationCenter())
                #expect(try #require(fresh.load()).messagesByPeerID[peer.id]?.map(\.id) == ["newer"])
            }
        }
    }

    @Test("Write retry respects wipe, Stealth cancellation, panic guard, and standalone callback contract")
    func writeRetryControlsPanicGuardAndStandaloneContract() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let peer = PeerID(str: "1111111111111111")
            let now = Date()
            let snap = EncryptedHistoryStore.Snapshot(messagesByPeerID: [
                peer.id: [BitchatMessage(
                    id: "pending-1", sender: "Alice", content: "x", timestamp: now,
                    isRelay: false, isPrivate: true, senderPeerID: peer
                )]
            ])

            // 1. Wipe cancels pending write retry.
            try await withIsolatedHistoryDir("history-retry-wipe") { dir, url in
                let keychain = MockKeychain()
                let store = makeHistoryStore(keychain: keychain, url: url, notificationCenter: NotificationCenter())
                let retried = OSAllocatedUnfairLock(initialState: false)
                store.onPendingWriteRetry = { retried.withLock { $0 = true } }
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
                store.persistSnapshot(snap, synchronous: true)
                try #require(!FileManager.default.fileExists(atPath: url.path))
                try #require(store.writeGate.pendingGeneration() != nil)

                store.wipe()
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
                await withCheckedContinuation { continuation in
                    store.retryLoadAfterProtectedDataAvailable { continuation.resume() }
                }
                #expect(!retried.withLock { $0 })
                #expect(store.writeGate.pendingGeneration() == nil)
                #expect(!FileManager.default.fileExists(atPath: url.path))
            }

            // 2. Stealth -> Everyday cancels a queued retry; disabled persistence cancels and clears disk.
            try await withIsolatedHistoryDir("history-retry-stealth") { dir, url in
                let keychain = MockKeychain()
                let enabled = OSAllocatedUnfairLock(initialState: true)
                let store = makeHistoryStore(
                    keychain: keychain, url: url, notificationCenter: NotificationCenter(),
                    persistenceEnabledProvider: { enabled.withLock { $0 } }
                )
                let retryCount = OSAllocatedUnfairLock(initialState: 0)
                store.onPendingWriteRetry = { retryCount.withLock { $0 += 1 } }
                store.persistSnapshot(snap, synchronous: true)
                let savedBytes = try Data(contentsOf: url)
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
                store.persistSnapshot(snap, synchronous: true)
                try #require(try Data(contentsOf: url) == savedBytes)
                try #require(store.writeGate.pendingGeneration() != nil)

                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
                await withCheckedContinuation { continuation in
                    store.retryLoadAfterProtectedDataAvailable { continuation.resume() }
                    enabled.withLock { $0 = false }
                    store.clearPersistedHistory()
                    enabled.withLock { $0 = true }
                }
                #expect(retryCount.withLock { $0 == 0 })
                #expect(store.writeGate.pendingGeneration() == nil)
                #expect(!FileManager.default.fileExists(atPath: url.path))
            }

            // 3. ChatViewModel panicRecoveryBlocked prevents onPendingWriteRetry without consuming generation.
            do {
                let center = NotificationCenter()
                let (vm, _, _, store, url, defaults, suite) = makeIsolatedEnvironment(notificationCenter: center)
                let directory = url.deletingLastPathComponent()
                defer {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                    try? FileManager.default.removeItem(at: directory)
                    defaults.removePersistentDomain(forName: suite)
                }
                try #require(await TestHelpers.waitUntil({ !store.isLoadInFlight }, timeout: TestConstants.settleTimeout))
                vm.setPanicRecoveryBlocked(true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
                vm.handlePrivateMessage(BitchatMessage(
                    id: "panic-gated", sender: "Alice", content: "hold", timestamp: now,
                    isRelay: false, isPrivate: true, senderPeerID: peer
                ))
                vm.flushPersistedPrivateHistorySynchronously()
                try #require(!FileManager.default.fileExists(atPath: url.path))
                let pendingBefore = try #require(store.writeGate.pendingGeneration())

                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                await withCheckedContinuation { continuation in
                    store.retryLoadAfterProtectedDataAvailable { continuation.resume() }
                }
                await withCheckedContinuation { continuation in
                    store.fileStore.performOffMain { continuation.resume() }
                }
                #expect(store.writeGate.pendingGeneration() == pendingBefore)
                #expect(!FileManager.default.fileExists(atPath: url.path))
            }

            // 4. Standalone callback-free store skips unlock retry and recovers on the next explicit save.
            try await withIsolatedHistoryDir("history-retry-standalone") { dir, url in
                let keychain = MockKeychain()
                let store = makeHistoryStore(keychain: keychain, url: url, notificationCenter: NotificationCenter())
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
                store.persistSnapshot(snap, synchronous: true)
                try #require(!FileManager.default.fileExists(atPath: url.path))
                let pendingBefore = try #require(store.writeGate.pendingGeneration())

                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
                await withCheckedContinuation { continuation in
                    store.retryLoadAfterProtectedDataAvailable { continuation.resume() }
                }
                await withCheckedContinuation { continuation in
                    store.fileStore.performOffMain { continuation.resume() }
                }
                #expect(store.writeGate.pendingGeneration() == pendingBefore)
                #expect(!FileManager.default.fileExists(atPath: url.path))

                store.persistSnapshot(snap, synchronous: true)
                #expect(store.writeGate.pendingGeneration() == nil)
                let fresh = makeHistoryStore(keychain: keychain, url: url, notificationCenter: NotificationCenter())
                #expect(try #require(fresh.load()).messagesByPeerID[peer.id]?.map(\.id) == ["pending-1"])
            }
        }
    }

    @Test("Inaccessible existing key and corrupt history remain fail-closed across saves and unlock")
    func inaccessibleKeyAndCorruptHistoryStayFailClosed() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let peer = PeerID(str: "4444444444444444")
            let msg = BitchatMessage(
                id: "disk-1", sender: "Alice", content: "keep", timestamp: Date(),
                isRelay: false, isPrivate: true, senderPeerID: peer
            )

            // 1. Inaccessible existing key runs read recovery first on unlock without overwriting disk.
            try await withIsolatedHistoryDir("history-locked-key") { _, url in
                let keychain = MockKeychain()
                let writer = makeHistoryStore(keychain: keychain, url: url, notificationCenter: NotificationCenter())
                let seed = ConversationStore()
                _ = seed.append(msg, to: .directPeer(peer))
                writer.save(from: seed, nostrKeyMapping: [:], synchronous: true)
                let original = try Data(contentsOf: url)

                keychain.simulatedReadError = .deviceLocked
                keychain.simulatedReadErrorKeys = [EncryptedHistoryStore.encryptionKeyName]
                let store = makeHistoryStore(keychain: keychain, url: url, notificationCenter: NotificationCenter())
                let live = ConversationStore()
                _ = live.append(
                    BitchatMessage(
                        id: "live-1", sender: "Alice", content: "while locked",
                        timestamp: Date().addingTimeInterval(1),
                        isRelay: false, isPrivate: true, senderPeerID: peer
                    ),
                    to: .directPeer(peer)
                )
                store.save(from: live, nostrKeyMapping: [:], synchronous: true)
                #expect(store.isLoadUnavailable)
                #expect(store.writeGate.pendingGeneration() == nil)
                #expect(try Data(contentsOf: url) == original)

                keychain.simulatedReadError = nil
                await withCheckedContinuation { continuation in
                    store.retryLoadAfterProtectedDataAvailable { continuation.resume() }
                }
                await withCheckedContinuation { continuation in
                    store.fileStore.performOffMain { continuation.resume() }
                }
                #expect(!store.isLoadUnavailable)
                #expect(try #require(writer.load()).messagesByPeerID[peer.id]?.map(\.id) == ["disk-1", "live-1"])
            }

            // 2. Corrupt history file with a valid Keychain key stays loadUnavailable and untouched across save and unlock.
            try await withIsolatedHistoryDir("history-corrupt") { _, url in
                let keychain = MockKeychain()
                let key = SymmetricKey(size: .bits256)
                let rawKey = key.withUnsafeBytes { Data($0) }
                #expect(keychain.saveIdentityKey(rawKey, forKey: EncryptedHistoryStore.encryptionKeyName))
                let corrupt = Data("not-a-valid-sealed-envelope".utf8)
                try corrupt.write(to: url)
                let store = makeHistoryStore(keychain: keychain, url: url, notificationCenter: NotificationCenter())
                await withCheckedContinuation { continuation in
                    store.loadAsync { _ in continuation.resume() }
                }
                #expect(store.isLoadUnavailable)
                let live = ConversationStore()
                _ = live.append(msg, to: .directPeer(peer))
                store.save(from: live, nostrKeyMapping: [:], synchronous: true)
                await withCheckedContinuation { continuation in
                    store.retryLoadAfterProtectedDataAvailable { continuation.resume() }
                }
                #expect(store.isLoadUnavailable)
                #expect(try Data(contentsOf: url) == corrupt)
            }
        }
    }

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
            vm.commandProcessor.cancelInFlightPayTasks()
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
