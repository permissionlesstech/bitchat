//
// ColdLaunchUpgradeSafetyTests.swift
// bitchatTests
//
// Regression tests verifying upgrade format compatibility and cold-launch
// async load / early mutation / panic-wipe ordering across persisted stores.
//

import BitFoundation
import CryptoKit
import Foundation
import XCTest
@testable import bitchat

@MainActor
final class ColdLaunchUpgradeSafetyTests: XCTestCase {
    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-upgrade-safety-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Writes a sealed file as v2.2.3 did, without the app's own seal code.
    /// A changed key name, AAD, magic or JSON field in a store then fails its test.
    private func writeV223File(
        _ json: String,
        to url: URL,
        keyName: String,
        magic: Data = Data(),
        in keychain: MockKeychain
    ) throws {
        let key = Data(repeating: 0x42, count: 32)
        XCTAssertTrue(keychain.saveIdentityKey(key, forKey: keyName))
        let box = try ChaChaPoly.seal(Data(json.utf8), using: SymmetricKey(data: key), authenticating: magic)
        try (magic + box.combined).write(to: url)
    }

    func test_encryptedHistoryStore_saveWhileAsyncLoadInFlightPreservesExistingHistory() async {
        let keychain = MockKeychain()
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("private-chats.sealed")

        let peerID = PeerID(str: "0123456789abcdef")
        let seededStore = ConversationStore()
        let message = BitchatMessage(
            id: "msg-upgrade-1",
            sender: "alice",
            content: "persisted before upgrade",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "bob",
            senderPeerID: peerID
        )
        _ = seededStore.append(message, to: .directPeer(peerID))

        let writer = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        writer.save(from: seededStore, nostrKeyMapping: [:], synchronous: true)

        // Simulate cold launch: start loadAsync and immediately fire an early empty save
        // before loadAsync finishes delivering its snapshot.
        let reader = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let exp = expectation(description: "loadAsync returns existing history")
        var restored: EncryptedHistoryStore.Snapshot?
        reader.loadAsync { snapshot in
            restored = snapshot
            exp.fulfill()
        }
        // Early save while initial load is still in flight must neither cancel loadAsync
        // nor overwrite durable history on disk.
        reader.save(from: ConversationStore(), nostrKeyMapping: [:], synchronous: false)

        await fulfillment(of: [exp], timeout: TestConstants.settleTimeout)
        XCTAssertEqual(restored?.messagesByPeerID[peerID.id]?.first?.content, "persisted before upgrade")

        // Verify disk file is still intact on a subsequent synchronous load.
        let verifier = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let onDisk = verifier.load()
        XCTAssertEqual(onDisk?.messagesByPeerID[peerID.id]?.first?.content, "persisted before upgrade")
    }

    func test_nostrPeerRouteStore_distinguishesEmptyAndUnavailableSnapshots() async {
        let keychain = MockKeychain()
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("peer_routes.sealed")
        let empty = NostrPeerRouteStore(keychain: keychain, fileURL: url, loadSynchronously: true, persistenceEnabledProvider: { true })
        XCTAssertTrue(empty.hasCompleteRouteState)

        let key = Data(repeating: 0x11, count: 32)
        let pubkey = String(repeating: "a", count: 64)
        XCTAssertTrue(empty.upsert(noisePublicKey: key, nostrPubkey: pubkey, nickname: "alice"))
        AppSupportFileStore.drainPendingWrites()
        keychain.simulatedReadError = .deviceLocked
        let loading = NostrPeerRouteStore(keychain: keychain, fileURL: url, loadSynchronously: false, persistenceEnabledProvider: { true })
        XCTAssertFalse(loading.hasCompleteRouteState)
        let settled = await TestHelpers.waitUntil { loading.isInitialLoadSettled }
        XCTAssertTrue(settled)
        XCTAssertFalse(loading.hasCompleteRouteState)

        keychain.simulatedReadError = nil
        let loaded = NostrPeerRouteStore(keychain: keychain, fileURL: url, loadSynchronously: true, persistenceEnabledProvider: { true })
        XCTAssertTrue(loaded.hasCompleteRouteState)
        XCTAssertEqual(loaded.nostrPubkeyHex(forNoiseKey: key), pubkey)
    }

    func test_nostrPeerRouteStore_asyncLoadPreservesDiskRoutesAndBlocksWipeResurrection() async {
        let keychain = MockKeychain()
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("peer_routes.sealed")

        let key1 = Data(repeating: 0x11, count: 32)
        let key2 = Data(repeating: 0x22, count: 32)
        let nostr1 = String(repeating: "a", count: 64)
        let nostr2 = String(repeating: "b", count: 64)

        let seeder = NostrPeerRouteStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            loadSynchronously: true,
            persistenceEnabledProvider: { true }
        )
        XCTAssertTrue(seeder.upsert(noisePublicKey: key1, nostrPubkey: nostr1, nickname: "alice"))
        AppSupportFileStore.drainPendingWrites()

        // Cold launch async load + immediate mutation before load completes must merge AND flush both.
        let upgraded = NostrPeerRouteStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            loadSynchronously: false,
            persistenceEnabledProvider: { true }
        )
        XCTAssertTrue(upgraded.upsert(noisePublicKey: key2, nostrPubkey: nostr2, nickname: "bob"))
        AppSupportFileStore.drainPendingWrites()
        try? await Task.sleep(nanoseconds: 50_000_000)
        AppSupportFileStore.drainPendingWrites()

        XCTAssertEqual(upgraded.nostrPubkeyHex(forNoiseKey: key1), nostr1)
        XCTAssertEqual(upgraded.nostrPubkeyHex(forNoiseKey: key2), nostr2)

        // Confirm both survived on disk.
        let reloaded = NostrPeerRouteStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            loadSynchronously: true,
            persistenceEnabledProvider: { true }
        )
        XCTAssertEqual(reloaded.nostrPubkeyHex(forNoiseKey: key1), nostr1)
        XCTAssertEqual(reloaded.nostrPubkeyHex(forNoiseKey: key2), nostr2)

        // Panic wipe while async load is in flight must never resurrect routes.
        let wiped = NostrPeerRouteStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            loadSynchronously: false,
            persistenceEnabledProvider: { true }
        )
        wiped.wipe()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(wiped.routes.isEmpty)
    }

    func test_nostrPeerRouteStore_unlockDuringReadKeepsWaitersUntilRetry() async {
        let center = NotificationCenter()
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var reads: [NostrPeerRouteStore.RouteReadCompletion] = []
        let store = NostrPeerRouteStore(
            keychain: MockKeychain(), notificationCenter: center,
            fileURL: dir.appendingPathComponent("peer_routes.sealed"),
            loadSynchronously: false, readRoutesAsync: { reads.append($0) }, persistenceEnabledProvider: { true }
        )
        defer { store.wipe() }
        guard reads.count == 1 else { return XCTFail("Expected the initial read") }
        let waiting = expectation(description: "binding lookup started")
        var result: Bool?
        Task { @MainActor in
            waiting.fulfill()
            result = await store.waitForCompleteRouteState()
        }
        await fulfillment(of: [waiting], timeout: TestConstants.settleTimeout)

        // Queue the unlock ahead of the first read's completion on the main queue.
        center.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        reads[0](.failure(CocoaError(.fileReadNoPermission)))
        let retried = await TestHelpers.waitUntil { reads.count == 2 }
        guard retried else { return XCTFail("Expected the queued retry") }
        XCTAssertNil(result)
        reads[1](.success(nil))
        let finished = await TestHelpers.waitUntil { result != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(result, true)
        XCTAssertTrue(store.hasCompleteRouteState)
    }

    func test_nostrPeerRouteStore_retriesOnUnlockAndHonorsRemovalsWhileLocked() async {
        let keychain = MockKeychain()
        let center = NotificationCenter()
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("peer_routes.sealed")
        let kept = Data(repeating: 0x11, count: 32)
        let removed = Data(repeating: 0x22, count: 32)
        let pubkey = String(repeating: "a", count: 64)
        let seed = NostrPeerRouteStore(keychain: keychain, fileURL: url, persistenceEnabledProvider: { true })
        XCTAssertTrue(seed.upsert(noisePublicKey: kept, nostrPubkey: pubkey, nickname: "alice"))
        XCTAssertTrue(seed.upsert(noisePublicKey: removed, nostrPubkey: String(repeating: "b", count: 64), nickname: "bob"))
        AppSupportFileStore.drainPendingWrites()

        keychain.simulatedReadError = .deviceLocked
        let store = NostrPeerRouteStore(keychain: keychain, notificationCenter: center, fileURL: url, loadSynchronously: false, persistenceEnabledProvider: { true })
        let settled = await TestHelpers.waitUntil { store.isInitialLoadSettled }
        XCTAssertTrue(settled)
        XCTAssertTrue(store.routes.isEmpty)
        store.removeRoute(forFingerprint: removed.sha256Fingerprint())

        // An early notification must not flush the empty store or lose the removal.
        let reads = keychain.getIdentityKeyCallCount
        let notification = EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification
        center.post(name: notification, object: nil)
        let retried = await TestHelpers.waitUntil {
            store.isInitialLoadSettled && keychain.getIdentityKeyCallCount > reads
        }
        guard retried else { return XCTFail("Expected a retry while the key was still locked") }
        XCTAssertTrue(store.routes.isEmpty)

        keychain.simulatedReadError = nil
        center.post(name: notification, object: nil)
        let recovered = await TestHelpers.waitUntil { store.noisePublicKey(forNostrPubkey: pubkey) == kept }
        XCTAssertTrue(recovered)
        XCTAssertNil(store.nostrPubkeyHex(forNoiseKey: removed))
        AppSupportFileStore.drainPendingWrites()
        let reloaded = NostrPeerRouteStore(keychain: keychain, fileURL: url, persistenceEnabledProvider: { true })
        XCTAssertEqual(reloaded.noisePublicKey(forNostrPubkey: pubkey), kept)
        XCTAssertNil(reloaded.nostrPubkeyHex(forNoiseKey: removed))
    }

    func test_nostrPeerRouteStore_unlockFlushesFirstRouteWhenKeyCreationWasLocked() async {
        let keychain = MockKeychain()
        let center = NotificationCenter()
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("peer_routes.sealed")
        let store = NostrPeerRouteStore(keychain: keychain, notificationCenter: center, fileURL: url, persistenceEnabledProvider: { true })
        let noise = Data(repeating: 0x33, count: 32)
        let pubkey = String(repeating: "c", count: 64)

        keychain.simulatedReadError = .deviceLocked
        XCTAssertTrue(store.upsert(noisePublicKey: noise, nostrPubkey: pubkey, nickname: "alice"))
        AppSupportFileStore.drainPendingWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        keychain.simulatedReadError = nil
        center.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        let saved = await TestHelpers.waitUntil { FileManager.default.fileExists(atPath: url.path) }
        XCTAssertTrue(saved)
        let reloaded = NostrPeerRouteStore(keychain: keychain, fileURL: url, persistenceEnabledProvider: { true })
        XCTAssertEqual(reloaded.noisePublicKey(forNostrPubkey: pubkey), noise)
    }

    func test_nostrPeerRouteStore_unreadableDirectoryKeepsStoredRoutes() async throws {
        let keychain = MockKeychain()
        let dir = makeTempDir()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let url = dir.appendingPathComponent("peer_routes.sealed")
        let stored = Data(repeating: 0x51, count: 32)
        let lockedUpsert = Data(repeating: 0x52, count: 32)
        let laterUpsert = Data(repeating: 0x53, count: 32)
        let seed = NostrPeerRouteStore(keychain: keychain, fileURL: url)
        XCTAssertTrue(seed.upsert(noisePublicKey: stored, nostrPubkey: String(repeating: "d", count: 64), nickname: "alice"))
        AppSupportFileStore.drainPendingWrites()

        // `stat` fails with EACCES, so `fileExists` says "no file" for a file that exists.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
        let store = NostrPeerRouteStore(keychain: keychain, fileURL: url, loadSynchronously: false)
        let settled = await TestHelpers.waitUntil { store.isInitialLoadSettled }
        XCTAssertTrue(settled)
        XCTAssertTrue(store.upsert(noisePublicKey: lockedUpsert, nostrPubkey: String(repeating: "e", count: 64), nickname: "bob"))
        AppSupportFileStore.drainPendingWrites()

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        XCTAssertTrue(store.upsert(noisePublicKey: laterUpsert, nostrPubkey: String(repeating: "f", count: 64), nickname: "carol"))
        AppSupportFileStore.drainPendingWrites()

        let reloaded = NostrPeerRouteStore(keychain: keychain, fileURL: url)
        XCTAssertEqual(Set(reloaded.routes.keys), [stored, lockedUpsert, laterUpsert])
    }

    func test_nostrPeerRouteStore_preservesPubkeyOwnershipDuringUnlockRetryAndLockedUpserts() async {
        let keychain = MockKeychain()
        let center = NotificationCenter()
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("peer_routes.sealed")

        let ownerNoise = Data(repeating: 0x11, count: 32)
        let hijackerNoise = Data(repeating: 0x22, count: 32)
        let lateHijackerNoise = Data(repeating: 0x33, count: 32)
        let legitNoise = Data(repeating: 0x44, count: 32)
        let ownedPubkey = String(repeating: "a", count: 64)
        let legitPubkey = String(repeating: "b", count: 64)

        let seed = NostrPeerRouteStore(keychain: keychain, fileURL: url)
        XCTAssertTrue(seed.upsert(noisePublicKey: ownerNoise, nostrPubkey: ownedPubkey, nickname: "alice"))
        AppSupportFileStore.drainPendingWrites()

        // 1. Upsert while still locked must defer until disk ownership is recovered and drop conflicting claims.
        keychain.simulatedReadError = .deviceLocked
        let lockedStore = NostrPeerRouteStore(
            keychain: keychain,
            notificationCenter: center,
            fileURL: url,
            loadSynchronously: false
        )
        let initialSettled = await TestHelpers.waitUntil { lockedStore.isInitialLoadSettled }
        XCTAssertTrue(initialSettled)
        _ = lockedStore.upsert(noisePublicKey: hijackerNoise, nostrPubkey: ownedPubkey, nickname: "mallory")
        XCTAssertTrue(lockedStore.upsert(noisePublicKey: legitNoise, nostrPubkey: legitPubkey, nickname: "bob"))
        XCTAssertNil(lockedStore.noisePublicKey(forNostrPubkey: ownedPubkey))

        keychain.simulatedReadError = nil
        center.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        let recovered = await TestHelpers.waitUntil {
            lockedStore.noisePublicKey(forNostrPubkey: ownedPubkey) == ownerNoise
                && lockedStore.noisePublicKey(forNostrPubkey: legitPubkey) == legitNoise
        }
        XCTAssertTrue(recovered)
        XCTAssertNil(lockedStore.nostrPubkeyHex(forNoiseKey: hijackerNoise))
        XCTAssertEqual(lockedStore.routes.count, 2)
        AppSupportFileStore.drainPendingWrites()

        let reloadedAfterLocked = NostrPeerRouteStore(keychain: keychain, fileURL: url)
        XCTAssertEqual(reloadedAfterLocked.routes.count, 2)
        XCTAssertEqual(reloadedAfterLocked.noisePublicKey(forNostrPubkey: ownedPubkey), ownerNoise)
        XCTAssertEqual(reloadedAfterLocked.noisePublicKey(forNostrPubkey: legitPubkey), legitNoise)
        XCTAssertNil(reloadedAfterLocked.nostrPubkeyHex(forNoiseKey: hijackerNoise))

        // 2. Upsert racing an in-flight async unlock retry must reload synchronously and reject pubkey hijacking.
        keychain.simulatedReadError = .deviceLocked
        let retryRaceStore = NostrPeerRouteStore(
            keychain: keychain,
            notificationCenter: center,
            fileURL: url,
            loadSynchronously: false
        )
        let raceSettled = await TestHelpers.waitUntil { retryRaceStore.isInitialLoadSettled }
        XCTAssertTrue(raceSettled)

        let gate = DispatchSemaphore(value: 0)
        AppSupportFileStore.performOffMain {
            _ = gate.wait(timeout: .now() + 2)
        }
        keychain.simulatedReadError = nil
        center.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        let startedAsyncRetry = await TestHelpers.waitUntil { !retryRaceStore.isInitialLoadSettled }
        gate.signal()
        XCTAssertTrue(startedAsyncRetry)
        XCTAssertFalse(retryRaceStore.isInitialLoadSettled)
        XCTAssertFalse(retryRaceStore.upsert(noisePublicKey: lateHijackerNoise, nostrPubkey: ownedPubkey, nickname: "eve"))
        XCTAssertTrue(retryRaceStore.isInitialLoadSettled)
        XCTAssertEqual(retryRaceStore.noisePublicKey(forNostrPubkey: ownedPubkey), ownerNoise)
        XCTAssertNil(retryRaceStore.nostrPubkeyHex(forNoiseKey: lateHijackerNoise))
        AppSupportFileStore.drainPendingWrites()

        let reloadedAfterRace = NostrPeerRouteStore(keychain: keychain, fileURL: url)
        XCTAssertEqual(reloadedAfterRace.routes.count, 2)
        XCTAssertEqual(reloadedAfterRace.noisePublicKey(forNostrPubkey: ownedPubkey), ownerNoise)
        XCTAssertNil(reloadedAfterRace.nostrPubkeyHex(forNoiseKey: lateHijackerNoise))
    }

    func test_groupOutboxStore_asyncLoadPreservesDiskEntriesAndBlocksWipeResurrection() async {
        let keychain = MockKeychain()
        let dir = makeTempDir()
        let suiteName = "cold-launch-outbox-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let notificationCenter = NotificationCenter()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dir)
        }
        let fileURL = dir.appendingPathComponent("group_outbox.sealed")

        let groupID = Data(repeating: 0x33, count: 16)
        let now = Date()
        let entry1 = GroupOutboxStore.Entry(
            groupID: groupID,
            messageID: "m1",
            payload: Data([1, 2, 3]),
            pendingMemberFingerprints: ["fp1"],
            hadMeshDeliveryAtSend: false,
            createdAt: now
        )
        let entry2 = GroupOutboxStore.Entry(
            groupID: groupID,
            messageID: "m2",
            payload: Data([4, 5, 6]),
            pendingMemberFingerprints: ["fp2"],
            hadMeshDeliveryAtSend: false,
            createdAt: now
        )

        let seeder = GroupOutboxStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        _ = seeder.enqueue(entry1)
        AppSupportFileStore.drainPendingWrites()

        let upgraded = GroupOutboxStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: false
        )
        _ = upgraded.enqueue(entry2)
        AppSupportFileStore.drainPendingWrites()
        try? await Task.sleep(nanoseconds: 50_000_000)
        AppSupportFileStore.drainPendingWrites()

        XCTAssertEqual(Set(upgraded.entries.map(\.messageID)), ["m1", "m2"])

        let reloaded = GroupOutboxStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        XCTAssertEqual(Set(reloaded.entries.map(\.messageID)), ["m1", "m2"])

        let wiped = GroupOutboxStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: false
        )
        wiped.wipe()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(wiped.entries.isEmpty)
    }

    func test_groupOutboxStore_asyncLoadInvokesRestorationCallbackForDeliveryRecovery() async {
        let keychain = MockKeychain()
        let dir = makeTempDir()
        let suiteName = "cold-launch-outbox-recovery-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let notificationCenter = NotificationCenter()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dir)
        }
        let fileURL = dir.appendingPathComponent("group_outbox_recovery.sealed")

        let groupID = Data(repeating: 0x44, count: 16)
        let seeder = GroupOutboxStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        _ = seeder.enqueue(GroupOutboxStore.Entry(
            groupID: groupID,
            messageID: "m-recover",
            payload: Data([7, 8, 9]),
            pendingMemberFingerprints: ["fp-member"],
            hadMeshDeliveryAtSend: false,
            createdAt: Date()
        ))
        AppSupportFileStore.drainPendingWrites()

        // Cold launch async load: callback registered while load is still in flight
        // must fire once persisted entries are restored on @MainActor.
        let coldLaunchStore = GroupOutboxStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: false
        )
        let exp = expectation(description: "onEntriesRestored fires after async outbox load")
        var restoredIDs: [String] = []
        coldLaunchStore.setOnEntriesRestored {
            restoredIDs = coldLaunchStore.entries.map(\.messageID)
            exp.fulfill()
        }

        await fulfillment(of: [exp], timeout: TestConstants.settleTimeout)
        XCTAssertEqual(restoredIDs, ["m-recover"])
    }

    func test_nostrPeerRouteStore_opensV223File() throws {
        let keychain = MockKeychain()
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("peer_routes.sealed")
        let route = NostrPeerRouteStore.Route(
            peerNoisePublicKey: Data(repeating: 0x11, count: 32),
            nostrPubkeyHex: String(repeating: "a", count: 64),
            peerNickname: "alice",
            updatedAt: Date(timeIntervalSinceReferenceDate: 780_000_000)
        )
        try writeV223File(
            """
            [{"peerNoisePublicKey":"\(route.peerNoisePublicKey.base64EncodedString())",
              "nostrPubkeyHex":"\(route.nostrPubkeyHex)",
              "peerNickname":"alice",
              "updatedAt":780000000}]
            """,
            to: url,
            keyName: "nostrPeerRoutesEncryptionKey",
            in: keychain
        )

        let store = NostrPeerRouteStore(
            keychain: keychain,
            notificationCenter: NotificationCenter(),
            fileURL: url,
            loadSynchronously: true,
            persistenceEnabledProvider: { true }
        )
        XCTAssertEqual(store.routes, [route.peerNoisePublicKey: route])
    }

    func test_groupOutboxStore_opensV223File() throws {
        let keychain = MockKeychain()
        let dir = makeTempDir()
        let suiteName = "v223-outbox-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dir)
        }
        let url = dir.appendingPathComponent("group_outbox.sealed")
        let entry = GroupOutboxStore.Entry(
            groupID: Data(repeating: 0x33, count: 16),
            messageID: "m1",
            payload: Data([1, 2, 3]),
            pendingMemberFingerprints: ["fp1"],
            hadMeshDeliveryAtSend: true,
            createdAt: Date(timeIntervalSinceReferenceDate: 780_000_000),
            attemptsByMember: ["fp1": 2]
        )
        try writeV223File(
            """
            [{"groupID":"\(entry.groupID.base64EncodedString())",
              "messageID":"m1",
              "payload":"\(entry.payload.base64EncodedString())",
              "pendingMemberFingerprints":["fp1"],
              "hadMeshDeliveryAtSend":true,
              "hadAnyNostrConfirmation":false,
              "createdAt":780000000,
              "attemptsByMember":{"fp1":2}}]
            """,
            to: url,
            keyName: "groupOutboxEncryptionKey",
            in: keychain
        )

        let store = GroupOutboxStore(
            keychain: keychain,
            fileURL: url,
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            loadSynchronously: true
        )
        XCTAssertEqual(store.entries, [entry])
    }

    func test_groupStore_opensV223File() throws {
        let keychain = MockKeychain()
        let dir = makeTempDir()
        let suiteName = "v223-groups-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dir)
        }
        let url = dir.appendingPathComponent("groups.json")
        let founder = GroupMember(
            fingerprint: String(repeating: "c", count: 64),
            signingKey: Data(repeating: 0x55, count: 32),
            nickname: "alice"
        )
        let group = BitchatGroup(
            groupID: Data(repeating: 0x44, count: 16),
            name: "crew",
            epoch: 3,
            members: [founder],
            creatorFingerprint: founder.fingerprint
        )
        let groupKey = Data(repeating: 0x66, count: 32)
        let groupHex = String(repeating: "44", count: 16)
        XCTAssertTrue(keychain.saveIdentityKey(groupKey, forKey: "groupKey-\(groupHex)"))
        try writeV223File(
            """
            {"version":1,
             "removedMemberships":[],
             "groups":[{"groupID":"\(group.groupID.base64EncodedString())",
                        "name":"crew",
                        "epoch":3,
                        "members":[{"fingerprint":"\(founder.fingerprint)",
                                    "signingKey":"\(founder.signingKey.base64EncodedString())",
                                    "nickname":"alice"}],
                        "creatorFingerprint":"\(founder.fingerprint)",
                        "adminFingerprints":["\(founder.fingerprint)"],
                        "crewModeEnabled":false}],
             "verifiedMemberBindingsByGroupHex":{},
             "locallyParticipatedGroupHexes":["\(groupHex)"],
             "pendingKeyDeliveriesByGroupHex":{}}
            """,
            to: url,
            keyName: "groupStoreEncryptionKey",
            magic: Data("BCGS1\0".utf8),
            in: keychain
        )

        let store = GroupStore(
            keychain: keychain,
            fileURL: url,
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            loadSynchronously: true
        )
        XCTAssertEqual(store.groups, [group])
        XCTAssertEqual(store.key(forGroupID: group.groupID), groupKey)
        XCTAssertEqual(store.locallyParticipatedGroupIDs, [group.groupID])
    }

    func test_gossipMessageArchive_readsLegacyJSONAndRoundTripsBinaryFormat() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("gossip_archive.json")

        let packets = [Data([0x01, 0x02, 0x03]), Data([0xAA, 0xBB, 0xCC, 0xDD])]
        // Write legacy JSON+Base64 archive produced by older BitChat versions.
        let legacyJSON = try JSONEncoder().encode(packets)
        try legacyJSON.write(to: fileURL, options: .atomic)

        let archive = GossipMessageArchive(fileURL: fileURL)
        XCTAssertEqual(archive.load(), packets)

        // Saving upgrades transparently to BGMA binary format and still loads identically.
        archive.save(packets)
        let savedBytes = try Data(contentsOf: fileURL)
        XCTAssertEqual(Array(savedBytes.prefix(4)), Array("BGMA".utf8))
        XCTAssertEqual(archive.load(), packets)
    }

    func test_compressedLocalizations_readsLegacySingleBlobPayload() throws {
        struct LegacyPayload: Encodable {
            let k: [String]
            let l: [String: [String]]
        }
        let payload = LegacyPayload(
            k: ["hello.key"],
            l: ["en": ["Hello"], "es": ["Hola"]]
        )
        let raw = try JSONEncoder().encode(payload)
        let compressed = try (raw as NSData).compressed(using: .zlib) as Data

        let esLoc = CompressedLocalizations(compressedData: compressed, preferredLanguages: ["es"])
        XCTAssertEqual(esLoc.lookup("hello.key"), "Hola")
    }

    func test_nostrPeerRouteStore_offMainPrivacyNotificationDoesNotCrashAndSyncsPersistence() async {
        let keychain = MockKeychain()
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("peer_routes.sealed")
        let notificationCenter = NotificationCenter()
        final class PersistenceFlag: @unchecked Sendable {
            var enabled = true
        }
        let flag = PersistenceFlag()

        let store = NostrPeerRouteStore(
            keychain: keychain,
            notificationCenter: notificationCenter,
            persistsToDisk: true,
            fileURL: fileURL,
            loadSynchronously: true,
            persistenceEnabledProvider: { flag.enabled }
        )
        let key = Data(repeating: 0x33, count: 32)
        let pubkey = String(repeating: "c", count: 64)
        XCTAssertTrue(store.upsert(noisePublicKey: key, nostrPubkey: pubkey, nickname: "carol"))
        AppSupportFileStore.drainPendingWrites()
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        // Post PrivacyModeSettings.didChangeNotification from a background queue:
        // Swift 6 must not assert MainActor isolation inside the Combine sink closure.
        flag.enabled = false
        nonisolated(unsafe) let centerBox = notificationCenter
        let posted = expectation(description: "off-main notification posted")
        DispatchQueue.global(qos: .utility).async {
            centerBox.post(name: PrivacyModeSettings.didChangeNotification, object: nil)
            posted.fulfill()
        }
        await fulfillment(of: [posted], timeout: TestConstants.settleTimeout)

        let cleared = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return !FileManager.default.fileExists(atPath: fileURL.path)
        }
        XCTAssertTrue(cleared, "Off-main privacy notification should scrub persisted peer routes on MainActor")
    }

    #if os(iOS)
    func test_appDelegate_backgroundRefreshLaunchDispatchRunsSafelyOffMainThread() async {
        final class FakeTask: @unchecked Sendable {
            var completedWith: Bool?
        }

        let appDelegate = AppDelegate()
        let fakeTask = FakeTask()
        let finished = expectation(description: "off-main BGTask dispatch completed")
        DispatchQueue.global(qos: .utility).async {
            AppDelegate.dispatchBackgroundRefreshLaunch(
                fakeTask,
                appDelegate: appDelegate,
                asRefreshTask: { _ in nil },
                complete: { task, success in
                    task.completedWith = success
                }
            )
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: TestConstants.settleTimeout)
        XCTAssertEqual(fakeTask.completedWith, false)
    }
    #endif

    func test_chatViewModel_offMainFavoriteAndPeerStatusNotificationsDoNotCrash() async {
        let keychain = MockKeychain()
        let suiteName = "off-main-notif-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: SecureIdentityStateManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            panicMediaWipe: {}
        )
        defer { _ = viewModel }

        let posted = expectation(description: "off-main notifications posted")
        DispatchQueue.global(qos: .utility).async {
            NotificationCenter.default.post(name: .favoriteStatusChanged, object: nil)
            NotificationCenter.default.post(name: .peerStatusUpdated, object: nil)
            posted.fulfill()
        }
        await fulfillment(of: [posted], timeout: TestConstants.settleTimeout)
        await Task.yield()
    }
}
