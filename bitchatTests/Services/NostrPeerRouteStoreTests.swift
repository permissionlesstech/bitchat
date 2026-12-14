//
// NostrPeerRouteStoreTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import bitchat

@MainActor
struct NostrPeerRouteStoreTests {
    private static let encryptionKeychainKey = "nostrPeerRoutesEncryptionKey"

    private func tempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("nostr-peer-route-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("peer_routes.sealed")
    }

    private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String, notificationCenter: NotificationCenter) {
        let suiteName = "nostr-peer-route-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName, NotificationCenter())
    }

    private func makeNoiseKey(_ seed: UInt8) -> Data {
        Data(repeating: seed, count: 32)
    }

    private func makeNostrHex(_ hexByte: String) -> String {
        String(repeating: hexByte, count: 32)
    }

    @Test func stealthLaunchScrubsPriorPersistenceAndKeepsNewRoutesRAMOnly() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let aliceNoise = makeNoiseKey(0x11)
        let aliceNostr = makeNostrHex("aa")
        let everyday = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(everyday.upsert(noisePublicKey: aliceNoise, nostrPubkey: aliceNostr, nickname: "alice"))
        AppSupportFileStore.drainPendingWrites()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        let stealth = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        let scrubbed = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return !FileManager.default.fileExists(atPath: fileURL.path)
        }
        #expect(scrubbed)
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil)
        #expect(stealth.routes.isEmpty)

        let bobNoise = makeNoiseKey(0x22)
        let bobNostr = makeNostrHex("bb")
        #expect(stealth.upsert(noisePublicKey: bobNoise, nostrPubkey: bobNostr, nickname: "bob"))
        AppSupportFileStore.drainPendingWrites()
        #expect(stealth.nostrPubkeyHex(forNoiseKey: bobNoise) == bobNostr)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil)

        let relaunched = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(relaunched.routes.isEmpty)
    }

    @Test func disablingHistoryPersistenceInEverydayModeStaysRAMOnly() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let aliceNoise = makeNoiseKey(0x31)
        let aliceNostr = makeNostrHex("cc")
        let store = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(store.upsert(noisePublicKey: aliceNoise, nostrPubkey: aliceNostr, nickname: "alice"))
        AppSupportFileStore.drainPendingWrites()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: notificationCenter)
        let scrubbed = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return !FileManager.default.fileExists(atPath: fileURL.path)
                && keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil
        }
        #expect(scrubbed)
        #expect(store.nostrPubkeyHex(forNoiseKey: aliceNoise) == aliceNostr)
    }

    @Test func everydayToStealthToEverydayRoundTripScrubsAndResealsLiveRoutes() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let store = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        let aliceNoise = makeNoiseKey(0x41)
        let aliceNostr = makeNostrHex("11")
        #expect(store.upsert(noisePublicKey: aliceNoise, nostrPubkey: aliceNostr, nickname: "alice"))
        AppSupportFileStore.drainPendingWrites()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
        let scrubbed = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return !FileManager.default.fileExists(atPath: fileURL.path)
                && keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil
        }
        #expect(scrubbed)

        let bobNoise = makeNoiseKey(0x42)
        let bobNostr = makeNostrHex("22")
        #expect(store.upsert(noisePublicKey: bobNoise, nostrPubkey: bobNostr, nickname: "bob"))
        AppSupportFileStore.drainPendingWrites()
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil)

        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)
        let resealed = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return FileManager.default.fileExists(atPath: fileURL.path)
                && keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil
        }
        #expect(resealed)

        let reloaded = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(reloaded.nostrPubkeyHex(forNoiseKey: aliceNoise) == aliceNostr)
        #expect(reloaded.nostrPubkeyHex(forNoiseKey: bobNoise) == bobNostr)
    }

    @Test func asyncLoadDroppedWhenSwitchingToStealthBeforeCompletion() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let aliceNoise = makeNoiseKey(0x51)
        let aliceNostr = makeNostrHex("55")
        let seeder = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(seeder.upsert(noisePublicKey: aliceNoise, nostrPubkey: aliceNostr, nickname: "alice"))
        AppSupportFileStore.drainPendingWrites()

        let store = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: false
        )
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)

        let settledAndScrubbed = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return store.isInitialLoadSettled
                && !FileManager.default.fileExists(atPath: fileURL.path)
                && keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil
        }
        #expect(settledAndScrubbed)
        #expect(store.routes.isEmpty)
    }

    @Test func ramOnlyLaunchRetriesFailedKeyScrubOnNextUpsert() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let everyday = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(everyday.upsert(noisePublicKey: makeNoiseKey(0x61), nostrPubkey: makeNostrHex("61"), nickname: "old"))
        AppSupportFileStore.drainPendingWrites()
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        keychain.simulatedIdentityDeleteFailure = true
        let store = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        keychain.simulatedIdentityDeleteFailure = false
        #expect(store.upsert(noisePublicKey: makeNoiseKey(0x62), nostrPubkey: makeNostrHex("62"), nickname: "new"))
        AppSupportFileStore.drainPendingWrites()
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func switchToRamOnlyRetriesFailedKeyScrubWhenProtectedDataReturns() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let store = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(store.upsert(noisePublicKey: makeNoiseKey(0x71), nostrPubkey: makeNostrHex("71"), nickname: "live"))
        AppSupportFileStore.drainPendingWrites()
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        keychain.simulatedIdentityDeleteFailure = true
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
        let fileDeleted = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return !FileManager.default.fileExists(atPath: fileURL.path)
        }
        #expect(fileDeleted)
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        keychain.simulatedIdentityDeleteFailure = false
        notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        let keyDeleted = await TestHelpers.waitUntil {
            keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil
        }
        #expect(keyDeleted)
    }

    @Test func pendingKeyScrubDoesNotRunAfterReturningToEverydayMode() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let seeder = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(seeder.upsert(noisePublicKey: makeNoiseKey(0x80), nostrPubkey: makeNostrHex("80"), nickname: "prior"))
        AppSupportFileStore.drainPendingWrites()
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        keychain.simulatedIdentityDeleteFailure = true
        let store = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        keychain.simulatedIdentityDeleteFailure = false

        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)
        await Task.yield()

        let noiseKey = makeNoiseKey(0x81)
        let nostrHex = makeNostrHex("81")
        #expect(store.upsert(noisePublicKey: noiseKey, nostrPubkey: nostrHex, nickname: "kept"))
        AppSupportFileStore.drainPendingWrites()
        notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        await Task.yield()
        let persisted = await TestHelpers.waitUntil {
            keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil
                && FileManager.default.fileExists(atPath: fileURL.path)
        }
        #expect(persisted)

        let reloaded = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(reloaded.nostrPubkeyHex(forNoiseKey: noiseKey) == nostrHex)
    }

    @Test func sameTurnEverydayUpsertThenStealthLeavesNoPersistedState() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
        let store = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )

        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)
        #expect(store.upsert(noisePublicKey: makeNoiseKey(0x91), nostrPubkey: makeNostrHex("91"), nickname: "alice"))
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)

        let scrubbed = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return !FileManager.default.fileExists(atPath: fileURL.path)
                && keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil
        }
        #expect(scrubbed)
    }

    @Test func clearPersistedStorageThenSameTurnReturnToEverydayResealsLiveRoutes() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let store = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        let aliceNoise = makeNoiseKey(0x92)
        let aliceNostr = makeNostrHex("92")
        #expect(store.upsert(noisePublicKey: aliceNoise, nostrPubkey: aliceNostr, nickname: "alice"))
        AppSupportFileStore.drainPendingWrites()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // Simulate PrivacyModeSettings.applyMode(.stealth, onClearPersistedHistory:) followed by
        // returning to Everyday before the queued stealth notification runs.
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
        store.clearPersistedStorage(synchronous: true)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil)

        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)
        let resealed = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return FileManager.default.fileExists(atPath: fileURL.path)
                && keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil
        }
        #expect(resealed)

        let reloaded = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        #expect(reloaded.nostrPubkeyHex(forNoiseKey: aliceNoise) == aliceNostr)
    }
}
