import BitFoundation
import Foundation
import Security
import XCTest
@testable import bitchat

final class KeychainTransientReadSafetyTests: XCTestCase {
    func test_secureIdentityStateManager_transientCacheReadErrorDoesNotOverwritePersistedPins() {
        let keychain = MockKeychain()
        let fingerprint = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"

        // First launch: persist a verified fingerprint in the identity cache.
        let initial = SecureIdentityStateManager(keychain)
        initial.setVerified(fingerprint: fingerprint, verified: true)
        XCTAssertTrue(initial.isVerified(fingerprint: fingerprint))

        // Second launch: encryption key succeeds, but reading cacheKey transiently fails.
        keychain.simulatedReadError = .deviceLocked
        keychain.simulatedReadErrorKeys = ["bitchat.identityCache.v2"]
        let degraded = SecureIdentityStateManager(keychain)
        XCTAssertFalse(degraded.isVerified(fingerprint: fingerprint))

        // Mutating during the degraded session must NOT overwrite the persisted cache.
        degraded.setVerified(fingerprint: "other-fp", verified: true)
        degraded.forceSave()

        // Third launch (healthy): original verified fingerprint is still intact.
        keychain.simulatedReadError = nil
        keychain.simulatedReadErrorKeys = nil
        let recovered = SecureIdentityStateManager(keychain)
        XCTAssertTrue(recovered.isVerified(fingerprint: fingerprint))
        XCTAssertFalse(recovered.isVerified(fingerprint: "other-fp"))
    }

    func test_nostrIdentityBridge_transientReadErrorsDoNotOverwriteIdentityOrDeviceSeed() throws {
        let keychain = MockKeychain()
        let bridge = NostrIdentityBridge(keychain: keychain)

        let originalIdentity = try XCTUnwrap(try bridge.getCurrentNostrIdentity())
        let originalGeo = try bridge.deriveIdentity(forGeohash: "u4pruy")

        // Simulate locked keychain on fresh bridge instances (cold cache).
        keychain.simulatedGenericReadError = .deviceLocked
        let lockedBridge = NostrIdentityBridge(keychain: keychain)
        XCTAssertNil(try lockedBridge.getCurrentNostrIdentity())
        XCTAssertThrowsError(try lockedBridge.deriveIdentity(forGeohash: "u4pruy"))

        // Once unlocked, original identity and derived geohash key remain intact.
        keychain.simulatedGenericReadError = nil
        let recoveredBridge = NostrIdentityBridge(keychain: keychain)
        let recoveredIdentity = try XCTUnwrap(try recoveredBridge.getCurrentNostrIdentity())
        let recoveredGeo = try recoveredBridge.deriveIdentity(forGeohash: "u4pruy")
        XCTAssertEqual(recoveredIdentity.publicKeyHex, originalIdentity.publicKeyHex)
        XCTAssertEqual(recoveredGeo.publicKeyHex, originalGeo.publicKeyHex)
    }

    func test_localPrekeyStore_transientReadErrorFailsClosedAndRecoversWithoutOverwriting() throws {
        let keychain = MockKeychain()
        let store1 = LocalPrekeyStore(keychain: keychain)
        let initialBundle = store1.currentBundlePrekeys()
        XCTAssertFalse(initialBundle.prekeys.isEmpty)
        let firstPrekeyID = try XCTUnwrap(initialBundle.prekeys.first?.id)
        let firstPrivateBefore = try XCTUnwrap(store1.privateKey(for: firstPrekeyID))

        // Simulate locked keychain on next launch: store must fail closed and
        // must NOT latch `loaded = true` or overwrite Keychain with fresh IDs.
        keychain.simulatedReadError = .deviceLocked
        let store2 = LocalPrekeyStore(keychain: keychain)
        XCTAssertTrue(store2.currentBundlePrekeys().prekeys.isEmpty)
        XCTAssertNil(store2.privateKey(for: firstPrekeyID))
        XCTAssertFalse(store2.replenishIfNeeded())
        XCTAssertEqual(store2.unconsumedCount, 0)

        // Once unlocked, the SAME store2 instance retries loadLocked() and
        // recovers the exact persisted prekey privates intact.
        keychain.simulatedReadError = nil
        let recoveredPrivate = try XCTUnwrap(store2.privateKey(for: firstPrekeyID))
        XCTAssertEqual(recoveredPrivate.rawRepresentation, firstPrivateBefore.rawRepresentation)
        XCTAssertEqual(store2.currentBundlePrekeys().prekeys, initialBundle.prekeys)
    }

    func test_keychainManager_applicationOwnedServicesIncludeFollowsProfileAndPushExt() {
        let services = KeychainManager.applicationOwnedKeychainServices(primaryService: "chat.bitchat")
        XCTAssertTrue(services.contains("chat.bitchat"))
        XCTAssertTrue(services.contains("chat.bitchat.nostr"))
        XCTAssertTrue(services.contains("chat.bitchat.nostr.follows"))
        XCTAssertTrue(services.contains("chat.bitchat.nostr.profile"))
        XCTAssertTrue(services.contains("chat.bitchat.pushExt"))
        XCTAssertTrue(services.contains("chat.bitchat.sharedContent"))
        XCTAssertTrue(services.contains("chat.bitchat.favorites"))
        XCTAssertTrue(services.contains("chat.bitchat.outbox"))

        let customServices = KeychainManager.applicationOwnedKeychainServices(primaryService: "chat.bitchat.debug")
        XCTAssertTrue(customServices.contains("chat.bitchat.debug.pushExt"))
        XCTAssertTrue(customServices.contains("chat.bitchat.debug.sharedContent"))
        XCTAssertTrue(customServices.contains("chat.bitchat.sharedContent"))

        // Accessibility migration must exclude `*.sharedContent` so Share Extension
        // sealing keys retain `WhenUnlockedThisDeviceOnly`.
        let migrationServices = KeychainManager.accessibilityMigrationKeychainServices(primaryService: "chat.bitchat")
        XCTAssertTrue(migrationServices.contains("chat.bitchat"))
        XCTAssertTrue(migrationServices.contains("chat.bitchat.pushExt"))
        XCTAssertFalse(migrationServices.contains("chat.bitchat.sharedContent"))

        var migratedCustomServices: [String] = []
        XCTAssertTrue(
            KeychainManager.migrateAccessibilityForApplicationOwnedServices(primaryService: "chat.bitchat.debug") { service in
                migratedCustomServices.append(service)
                return errSecItemNotFound
            }
        )
        XCTAssertTrue(migratedCustomServices.contains("chat.bitchat.debug.pushExt"))
        XCTAssertFalse(migratedCustomServices.contains("chat.bitchat.debug.sharedContent"))
        XCTAssertFalse(migratedCustomServices.contains("chat.bitchat.sharedContent"))

        XCTAssertEqual(
            KeychainManager.pushKeychainAccessGroup(primaryService: "chat.bitchat", appIdentifierPrefix: "TEAM123456."),
            "TEAM123456.chat.bitchat.push"
        )
        XCTAssertNil(
            KeychainManager.pushKeychainAccessGroup(primaryService: "chat.bitchat", appIdentifierPrefix: "$(AppIdentifierPrefix)")
        )
        XCTAssertNil(
            KeychainManager.pushKeychainAccessGroup(primaryService: "chat.bitchat", appIdentifierPrefix: "")
        )
        XCTAssertEqual(
            KeychainManager.shareKeychainAccessGroup(primaryService: "chat.bitchat", appIdentifierPrefix: "TEAM123456."),
            "TEAM123456.chat.bitchat.share"
        )
        XCTAssertEqual(
            KeychainManager.shareKeychainAccessGroup(
                primaryService: "chat.bitchat",
                appIdentifierPrefix: nil,
                developmentTeamID: "TEAM123456",
                shareKeychainGroup: "chat.bitchat.customShare"
            ),
            "TEAM123456.chat.bitchat.customShare"
        )
        XCTAssertNil(
            KeychainManager.shareKeychainAccessGroup(primaryService: "chat.bitchat", appIdentifierPrefix: "$(AppIdentifierPrefix)")
        )
        XCTAssertNil(
            KeychainManager.shareKeychainAccessGroup(primaryService: "chat.bitchat", appIdentifierPrefix: "")
        )
        #if os(iOS)
        XCTAssertEqual(
            PushNotificationExtensionBridge.resolvedKeychainAccessGroup(
                primaryService: "chat.bitchat",
                appIdentifierPrefix: "TEAM123456."
            ),
            "TEAM123456.chat.bitchat.push"
        )
        XCTAssertNil(
            PushNotificationExtensionBridge.resolvedKeychainAccessGroup(
                primaryService: "chat.bitchat",
                appIdentifierPrefix: "$(AppIdentifierPrefix)"
            )
        )
        XCTAssertNil(
            PushNotificationExtensionBridge.resolvedKeychainAccessGroup(
                primaryService: "chat.bitchat",
                appIdentifierPrefix: "   "
            )
        )
        #endif
    }

    #if os(iOS)
    func test_keychainManager_clearSharedContentForReinstallDiscardsEnvelopeAndKey() throws {
        let suiteName = "reinstall-shared-content-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keyStore = InMemorySharedContentKeyStore(scope: suiteName)
        let store = SharedContentStore(defaults: defaults, keyStore: keyStore)
        let payload = SharedContentPayload(
            id: UUID(),
            kind: .text,
            content: "staged before uninstall",
            createdAt: Date()
        )
        try store.stage(payload)
        XCTAssertNotNil(defaults.data(forKey: SharedContentStore.storageKey))
        XCTAssertNotNil(keyStore.loadKey())

        KeychainManager.clearSharedContentForReinstall(in: defaults, keyStore: keyStore)

        XCTAssertNil(defaults.data(forKey: SharedContentStore.storageKey))
        XCTAssertNil(keyStore.loadKey())
        XCTAssertNil(store.pending())
    }
    #endif

    func test_appSupportFileStore_marksWrittenFilesAndDirectoriesExcludedFromBackup() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("backup-exclusion-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fileURL = tempRoot
            .appendingPathComponent("groups", isDirectory: true)
            .appendingPathComponent("state.json")
        let store = AppSupportFileStore(
            fileURL: fileURL,
            subdirectory: "groups",
            fileName: "state.json",
            protection: .untilFirstUserAuthentication
        )
        try store.writeRaw(Data("{\"ok\":true}".utf8))

        let fileValues = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        let dirValues = try fileURL.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(fileValues.isExcludedFromBackup, true)
        XCTAssertEqual(dirValues.isExcludedFromBackup, true)
    }

    func test_excludeFromBackup_leavesSharedApplicationSupportRootUnflagged() throws {
        let sharedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("shared-app-support-\(UUID().uuidString)", isDirectory: true)
        let child = sharedRoot.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sharedRoot) }

        AppSupportFileStore.excludeFromBackup(sharedRoot, sharedRoot: sharedRoot)
        AppSupportFileStore.excludeFromBackup(child.deletingLastPathComponent(), sharedRoot: sharedRoot)
        AppSupportFileStore.excludeFromBackup(child, sharedRoot: sharedRoot)

        let rootValues = try sharedRoot.resourceValues(forKeys: [.isExcludedFromBackupKey])
        let childValues = try child.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertNotEqual(rootValues.isExcludedFromBackup, true)
        XCTAssertEqual(childValues.isExcludedFromBackup, true)
    }

    func test_sharedApplicationSupportRoot_isNilInsideAnAppContainer() {
        let container = URL(
            fileURLWithPath: "/Users/me/Library/Containers/chat.bitchat/Data/Library/Application Support",
            isDirectory: true
        )
        let shared = URL(fileURLWithPath: "/Users/me/Library/Application Support", isDirectory: true)

        XCTAssertNil(AppSupportFileStore.sharedRoot(forApplicationSupport: container))
        XCTAssertNil(AppSupportFileStore.sharedRoot(forApplicationSupport: nil))
        #if os(macOS)
        XCTAssertEqual(AppSupportFileStore.sharedRoot(forApplicationSupport: shared), shared)
        #else
        XCTAssertNil(AppSupportFileStore.sharedRoot(forApplicationSupport: shared))
        #endif
    }

    func test_keychainManager_deleteApplicationOwnedAccessGroups_clearsShareAccessGroupFallback() {
        var deletedGroups: [String] = []
        let succeeded = KeychainManager.deleteApplicationOwnedAccessGroups(
            appGroup: "group.chat.bitchat",
            pushAccessGroup: "TEAM123456.chat.bitchat.push",
            shareAccessGroup: "TEAM123456.chat.bitchat.share"
        ) { group in
            deletedGroups.append(group)
            return group == "group.chat.bitchat" ? -34018 : errSecSuccess
        }
        XCTAssertTrue(succeeded)
        XCTAssertEqual(
            deletedGroups,
            ["group.chat.bitchat", "TEAM123456.chat.bitchat.push", "TEAM123456.chat.bitchat.share"]
        )

        // A failure on pushAccessGroup must still attempt shareAccessGroup deletion,
        // and a failure on shareAccessGroup must mark cleanup incomplete.
        var shareFailureAttempted: [String] = []
        let failedShare = KeychainManager.deleteApplicationOwnedAccessGroups(
            appGroup: "group.chat.bitchat",
            pushAccessGroup: "TEAM123456.chat.bitchat.push",
            shareAccessGroup: "TEAM123456.chat.bitchat.share"
        ) { group in
            shareFailureAttempted.append(group)
            return group == "TEAM123456.chat.bitchat.share" ? errSecInteractionNotAllowed : errSecItemNotFound
        }
        XCTAssertFalse(failedShare)
        XCTAssertEqual(
            shareFailureAttempted,
            ["group.chat.bitchat", "TEAM123456.chat.bitchat.push", "TEAM123456.chat.bitchat.share"]
        )
    }
}
