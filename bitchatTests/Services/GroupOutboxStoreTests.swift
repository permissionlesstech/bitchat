//
// GroupOutboxStoreTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
@testable import bitchat

@MainActor
struct GroupOutboxStoreTests {
    private static let encryptionKeychainKey = "groupOutboxEncryptionKey"

    private func makeTempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("group-outbox-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("group_outbox.sealed")
    }

    private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String, notificationCenter: NotificationCenter) {
        let suiteName = TestEnvironment.scratchSuiteName("group-outbox-tests")
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName, NotificationCenter())
    }

    private func flushMainActorObservers() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                Task { @MainActor in
                    continuation.resume()
                }
            }
        }
    }

    private func makeEntry(
        groupID: Data = Data(repeating: 0x22, count: 16),
        messageID: String = "msg-\(UUID().uuidString)",
        pendingMembers: Set<String> = ["fp-alice"],
        createdAt: Date = Date()
    ) -> GroupOutboxStore.Entry {
        GroupOutboxStore.Entry(
            groupID: groupID,
            messageID: messageID,
            payload: Data("sealed-wire-envelope-\(messageID)".utf8),
            pendingMemberFingerprints: pendingMembers,
            hadMeshDeliveryAtSend: false,
            createdAt: createdAt
        )
    }

    @Test func everydayModePersistsSealedOutboxAndReloads() throws {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let store = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        let entry = makeEntry(messageID: "everyday-1")
        _ = store.enqueue(entry)
        AppSupportFileStore.drainPendingWrites()

        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey)?.count == 32)
        let rawBytes = try Data(contentsOf: fileURL)
        #expect(rawBytes.range(of: Data("everyday-1".utf8)) == nil)

        let reloaded = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        #expect(reloaded.entries == [entry])
    }

    @Test func stealthLaunchSkipsDiskLoadScrubsArtifactsAndStaysRamOnly() async throws {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let seeder = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        _ = seeder.enqueue(makeEntry(messageID: "pre-stealth"))
        AppSupportFileStore.drainPendingWrites()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())

        for loadSynchronously in [true, false] {
            if !loadSynchronously {
                // Re-seed in Everyday Mode before testing async Stealth launch scrub.
                PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: NotificationCenter())
                let reSeeder = GroupOutboxStore(
                    keychain: keychain,
                    fileURL: fileURL,
                    defaults: defaults,
                    notificationCenter: NotificationCenter(),
                    loadSynchronously: true
                )
                _ = reSeeder.enqueue(makeEntry(messageID: "pre-stealth-async"))
                AppSupportFileStore.drainPendingWrites()
                PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
            }

            let stealthStore = GroupOutboxStore(
                keychain: keychain,
                fileURL: fileURL,
                defaults: defaults,
                notificationCenter: notificationCenter,
                loadSynchronously: loadSynchronously
            )
            var restoredCallbackFired = false
            stealthStore.setOnEntriesRestored {
                restoredCallbackFired = true
            }

            let scrubbed = await TestHelpers.waitUntil {
                AppSupportFileStore.drainPendingWrites()
                return !FileManager.default.fileExists(atPath: fileURL.path)
                    && keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil
            }
            #expect(scrubbed)
            #expect(stealthStore.entries.isEmpty)
            #expect(!restoredCallbackFired)

            // In-session queue mutations still work in RAM without hitting disk or Keychain.
            let ramEntry = makeEntry(messageID: "ram-only-msg", pendingMembers: ["fp-bob"])
            _ = stealthStore.enqueue(ramEntry)
            AppSupportFileStore.drainPendingWrites()
            #expect(stealthStore.entries == [ramEntry])
            #expect(!FileManager.default.fileExists(atPath: fileURL.path))
            #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil)

            let delivered = stealthStore.markDelivered(
                messageID: ramEntry.messageID,
                groupID: ramEntry.groupID,
                memberFingerprint: "fp-bob"
            )
            #expect(delivered.shouldMarkSent)
            #expect(stealthStore.entries.isEmpty)
        }
    }

    @Test func switchingEverydayToRamOnlyScrubsArtifactsWhileKeepingSessionEntriesInRam() async {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let store = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        let first = makeEntry(messageID: "before-switch")
        _ = store.enqueue(first)
        AppSupportFileStore.drainPendingWrites()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        // Toggle RAM-only history off (without switching full mode to Stealth).
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: notificationCenter)

        let scrubbed = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return !FileManager.default.fileExists(atPath: fileURL.path)
                && keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil
        }
        #expect(scrubbed)
        #expect(store.entries == [first])

        let second = makeEntry(messageID: "during-ram-only")
        _ = store.enqueue(second)
        AppSupportFileStore.drainPendingWrites()
        #expect(store.entries == [first, second])
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil)

        let relaunched = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        #expect(relaunched.entries.isEmpty)
    }

    @Test func switchingStealthToEverydayPersistsSessionEntriesToDisk() async {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
        let store = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        let ramEntry = makeEntry(messageID: "carried-to-everyday")
        _ = store.enqueue(ramEntry)
        AppSupportFileStore.drainPendingWrites()
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil)

        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)
        let persisted = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return FileManager.default.fileExists(atPath: fileURL.path)
                && keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil
        }
        #expect(persisted)

        let reloaded = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        #expect(reloaded.entries == [ramEntry])
    }

    @Test func switchToStealthDuringAsyncLoadBlocksDiskResurrectionAndRestoreCallback() async {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let seeder = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            loadSynchronously: true
        )
        _ = seeder.enqueue(makeEntry(messageID: "stale-disk"))
        AppSupportFileStore.drainPendingWrites()

        let store = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: false
        )
        var restoredCallbackCount = 0
        store.setOnEntriesRestored {
            restoredCallbackCount += 1
        }
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)

        let scrubbed = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return !FileManager.default.fileExists(atPath: fileURL.path)
                && keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil
        }
        #expect(scrubbed)
        // Drain any in-flight async load Task as well before asserting.
        await flushMainActorObservers()
        #expect(store.entries.isEmpty)
        #expect(restoredCallbackCount == 0)
    }

    @Test func ramOnlyLaunchRetriesFailedKeyScrubOnNextSave() async {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let everyday = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        _ = everyday.enqueue(makeEntry(messageID: "old-entry"))
        AppSupportFileStore.drainPendingWrites()
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        keychain.simulatedIdentityDeleteFailure = true
        let store = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            loadSynchronously: true
        )
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        keychain.simulatedIdentityDeleteFailure = false
        let ramEntry = makeEntry(messageID: "new-ram-entry")
        _ = store.enqueue(ramEntry)

        let deleted = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil
                && !FileManager.default.fileExists(atPath: fileURL.path)
        }
        #expect(deleted)
        #expect(store.entries == [ramEntry])
    }

    @Test func switchToStealthRetriesFailedKeyScrubWhenProtectedDataReturns() async {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let store = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        let entry = makeEntry(messageID: "live-entry")
        _ = store.enqueue(entry)
        AppSupportFileStore.drainPendingWrites()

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
        #expect(store.entries == [entry])
    }

    @Test func pendingKeyScrubDoesNotDeleteKeyAfterReturningToEverydayMode() async {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        keychain.simulatedIdentityDeleteFailure = true
        let store = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        keychain.simulatedIdentityDeleteFailure = false

        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)
        await flushMainActorObservers()
        _ = store.enqueue(makeEntry(messageID: "kept-in-everyday"))
        AppSupportFileStore.drainPendingWrites()
        notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        await flushMainActorObservers()

        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func returnToEverydayModeWithEmptyOutboxStillScrubsPreStealthKey() async {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let everyday = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            loadSynchronously: true
        )
        _ = everyday.enqueue(makeEntry(messageID: "old-entry"))
        AppSupportFileStore.drainPendingWrites()
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        keychain.simulatedIdentityDeleteFailure = true
        let store = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        #expect(store.entries.isEmpty)
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        keychain.simulatedIdentityDeleteFailure = false
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)

        let deleted = await TestHelpers.waitUntil {
            keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil
        }
        #expect(deleted)
    }

    @Test func appActivationRetriesFailedKeyScrubWithoutProtectedDataNotification() async {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let store = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        _ = store.enqueue(makeEntry(messageID: "live-entry"))
        AppSupportFileStore.drainPendingWrites()

        keychain.simulatedIdentityDeleteFailure = true
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
        await flushMainActorObservers()
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        keychain.simulatedIdentityDeleteFailure = false
        #if os(iOS)
        let activeNotification = UIApplication.didBecomeActiveNotification
        #elseif os(macOS)
        let activeNotification = NSApplication.didBecomeActiveNotification
        #endif
        notificationCenter.post(name: activeNotification, object: nil)

        let deleted = await TestHelpers.waitUntil {
            keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil
        }
        #expect(deleted)
        #expect(store.entries.count == 1)
    }

    @Test func switchToStealthClearsUnavailableLoadAndScrubsExistingArtifacts() async {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let seeder = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            loadSynchronously: true
        )
        _ = seeder.enqueue(makeEntry(messageID: "locked-disk-entry"))
        AppSupportFileStore.drainPendingWrites()

        keychain.simulatedReadError = .deviceLocked
        keychain.simulatedReadErrorKeys = [Self.encryptionKeychainKey]
        let store = GroupOutboxStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: true
        )
        #expect(store.entries.isEmpty)
        keychain.simulatedReadError = nil
        keychain.simulatedReadErrorKeys = nil
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) != nil)

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
        let scrubbed = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return !FileManager.default.fileExists(atPath: fileURL.path)
                && keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil
        }
        #expect(scrubbed)

        let ramEntry = makeEntry(messageID: "post-unlock-ram")
        _ = store.enqueue(ramEntry)
        AppSupportFileStore.drainPendingWrites()
        #expect(store.entries == [ramEntry])
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(keychain.getIdentityKey(forKey: Self.encryptionKeychainKey) == nil)
    }
}
