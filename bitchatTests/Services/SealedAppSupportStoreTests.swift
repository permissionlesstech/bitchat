//
// SealedAppSupportStoreTests.swift
// bitchatTests
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("SealedAppSupportStore Tests")
@MainActor
struct SealedAppSupportStoreTests {
    private struct SamplePayload: Codable, Equatable, Sendable {
        let items: [String]
    }

    private func makeTempFileURL(name: String = "sample.sealed") -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-sealed-store-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent(name))
    }

    private func makeStore(
        keychain: MockKeychain,
        fileURL: URL,
        keyAccount: String = "testSealedStoreKey"
    ) -> SealedAppSupportStore<SamplePayload> {
        SealedAppSupportStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            subdirectory: "test",
            fileName: fileURL.lastPathComponent,
            encryptionKeychainKey: keyAccount,
            logLabel: "test sealed store",
            logCategory: .session
        )
    }

    @Test
    func syncRoundTripAndEmptyRemoval() {
        let (dir, fileURL) = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = MockKeychain()

        let writer = makeStore(keychain: keychain, fileURL: fileURL)
        writer.persist(SamplePayload(items: ["alpha", "beta"]), isEmpty: false)
        AppSupportFileStore.drainPendingWrites()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        let reader = makeStore(keychain: keychain, fileURL: fileURL)
        let loaded = reader.loadSynchronously()
        #expect(loaded == SamplePayload(items: ["alpha", "beta"]))
        #expect(!reader.loadUnavailable)

        reader.persist(SamplePayload(items: []), isEmpty: true)
        AppSupportFileStore.drainPendingWrites()
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test
    func lockedKeychainFailsClosedAndRecoversWithoutOverwriting() {
        let (dir, fileURL) = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = MockKeychain()

        let seeder = makeStore(keychain: keychain, fileURL: fileURL)
        seeder.persist(SamplePayload(items: ["durable"]), isEmpty: false)
        AppSupportFileStore.drainPendingWrites()

        keychain.simulatedReadError = .deviceLocked
        let locked = makeStore(keychain: keychain, fileURL: fileURL)
        #expect(locked.loadSynchronously() == nil)
        #expect(locked.loadUnavailable)

        // Writes while loadUnavailable must not clobber the durable ciphertext.
        locked.persist(SamplePayload(items: ["overwrite"]), isEmpty: false)
        AppSupportFileStore.drainPendingWrites()

        keychain.simulatedReadError = nil
        let recovered = locked.loadSynchronously()
        #expect(recovered == SamplePayload(items: ["durable"]))
        #expect(!locked.loadUnavailable)
    }

    @Test
    func corruptCiphertextCleanupRespectsStoreEmptiness() async throws {
        let (dir, fileURL) = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = MockKeychain()

        try Data("not-valid-chachapoly".utf8).write(to: fileURL)
        let emptyStore = makeStore(keychain: keychain, fileURL: fileURL)
        var settled = false
        emptyStore.loadAsynchronously(
            onLoaded: { _ in Issue.record("Corrupt file should not decode") },
            isStoreEmpty: { true },
            flushSnapshot: { (SamplePayload(items: []), true) },
            onSettled: { didLoad in
                #expect(!didLoad)
                settled = true
            }
        )
        for _ in 0..<50 where !settled {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        AppSupportFileStore.drainPendingWrites()
        #expect(settled)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // When in-memory state is non-empty, corrupt cleanup leaves disk alone until flushed.
        try Data("still-corrupt".utf8).write(to: fileURL)
        let nonEmptyStore = makeStore(keychain: keychain, fileURL: fileURL)
        var nonEmptySettled = false
        nonEmptyStore.loadAsynchronously(
            onLoaded: { _ in Issue.record("Corrupt file should not decode") },
            isStoreEmpty: { false },
            flushSnapshot: { (SamplePayload(items: []), true) },
            onSettled: { _ in nonEmptySettled = true }
        )
        for _ in 0..<50 where !nonEmptySettled {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        AppSupportFileStore.drainPendingWrites()
        #expect(nonEmptySettled)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test
    func rapidPersistsCoalesceAndWipeCancelsQueuedWrite() {
        let (dir, fileURL) = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = MockKeychain()

        let store = makeStore(keychain: keychain, fileURL: fileURL, keyAccount: "coalesceKey")
        store.persist(SamplePayload(items: ["first"]), isEmpty: false)
        store.persist(SamplePayload(items: ["second"]), isEmpty: false)
        store.persist(SamplePayload(items: ["third"]), isEmpty: false)
        AppSupportFileStore.drainPendingWrites()

        let reader = makeStore(keychain: keychain, fileURL: fileURL, keyAccount: "coalesceKey")
        #expect(reader.loadSynchronously() == SamplePayload(items: ["third"]))

        store.persist(SamplePayload(items: ["post-wipe-leak"]), isEmpty: false)
        store.wipe()
        AppSupportFileStore.drainPendingWrites()

        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.getIdentityKey(forKey: "coalesceKey") == nil)
    }

    @Test
    func nostrPeerRouteStore_lockedKeychainRecoversWithoutLosingRoutes() {
        let (dir, fileURL) = makeTempFileURL(name: "routes.sealed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = MockKeychain()

        let noise1 = Data(repeating: 0x11, count: 32)
        let noise2 = Data(repeating: 0x22, count: 32)
        let nostr1 = String(repeating: "aa", count: 32)
        let nostr2 = String(repeating: "bb", count: 32)

        let seeder = NostrPeerRouteStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            loadSynchronously: true
        )
        #expect(seeder.upsert(noisePublicKey: noise1, nostrPubkey: nostr1, nickname: "alice"))
        AppSupportFileStore.drainPendingWrites()

        keychain.simulatedReadError = .deviceLocked
        let locked = NostrPeerRouteStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            loadSynchronously: true
        )
        #expect(locked.routes.isEmpty)

        // Once unlocked, next upsert recovers persisted routes before writing.
        keychain.simulatedReadError = nil
        #expect(locked.upsert(noisePublicKey: noise2, nostrPubkey: nostr2, nickname: "bob"))
        AppSupportFileStore.drainPendingWrites()

        #expect(locked.nostrPubkeyHex(forNoiseKey: noise1) == nostr1)
        #expect(locked.nostrPubkeyHex(forNoiseKey: noise2) == nostr2)
    }

    @Test
    func groupOutboxStore_lockedKeychainRecoversWithoutLosingEntries() {
        let (dir, fileURL) = makeTempFileURL(name: "group_outbox.sealed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = MockKeychain()

        let groupID = Data(repeating: 0x55, count: 16)
        let now = Date()
        let entry1 = GroupOutboxStore.Entry(
            groupID: groupID,
            messageID: "m1",
            payload: Data([1, 2]),
            pendingMemberFingerprints: ["fp1"],
            hadMeshDeliveryAtSend: false,
            createdAt: now
        )
        let entry2 = GroupOutboxStore.Entry(
            groupID: groupID,
            messageID: "m2",
            payload: Data([3, 4]),
            pendingMemberFingerprints: ["fp2"],
            hadMeshDeliveryAtSend: false,
            createdAt: now
        )

        let seeder = GroupOutboxStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            loadSynchronously: true
        )
        _ = seeder.enqueue(entry1)
        AppSupportFileStore.drainPendingWrites()

        keychain.simulatedReadError = .deviceLocked
        let locked = GroupOutboxStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            loadSynchronously: true
        )
        #expect(locked.entries.isEmpty)

        keychain.simulatedReadError = nil
        _ = locked.enqueue(entry2)
        AppSupportFileStore.drainPendingWrites()

        #expect(Set(locked.entries.map(\.messageID)) == ["m1", "m2"])
    }
}
