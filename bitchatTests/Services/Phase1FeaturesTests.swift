//
// Phase1FeaturesTests.swift
// bitchatTests
//
// Focused unit tests for Phase 1 everyday-utility features:
// - PrivacyModeSettings (Everyday vs Stealth)
// - EncryptedHistoryStore + DisappearingTimer
// - FriendInvite URL/QR parsing & acceptance
// - Hybrid BLE + Nostr group encoding and delivery
//

import BitFoundation
import CryptoKit
import Foundation
import os
#if os(iOS)
import UIKit
#endif
import XCTest
@testable import bitchat

final class PrivacyModeSettingsTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "bitchat.tests.privacyMode.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func test_defaultsToEverydayMode() {
        let defaults = makeDefaults()
        XCTAssertEqual(PrivacyModeSettings.currentMode(in: defaults), .everyday)
        XCTAssertTrue(PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults))
        XCTAssertFalse(PrivacyModeSettings.isTripleTapPanicEnabled(in: defaults))
    }

    func test_stealthModeDisablesPersistenceAndArmsTripleTapPanic() {
        let defaults = makeDefaults()
        PrivacyModeSettings.setMode(.stealth, in: defaults)

        XCTAssertEqual(PrivacyModeSettings.currentMode(in: defaults), .stealth)
        XCTAssertFalse(PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults))
        XCTAssertTrue(PrivacyModeSettings.isTripleTapPanicEnabled(in: defaults))
    }

    func test_resetRestoresEverydayDefault() {
        let defaults = makeDefaults()
        PrivacyModeSettings.setMode(.stealth, in: defaults)
        PrivacyModeSettings.reset(in: defaults)

        XCTAssertEqual(PrivacyModeSettings.currentMode(in: defaults), .everyday)
        XCTAssertTrue(PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults))
    }

    /// "Get Started" in onboarding confirms the mode that is already active.
    func test_confirmingEverydayModeKeepsRamOnlyHistoryAfterUpgrade() throws {
        let suiteName = "privacy-mode-confirm-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let center = NotificationCenter()

        // A 1.x user who turned Tor off starts in Everyday Mode with RAM-only history.
        defaults.set(false, forKey: NetworkActivationService.torPreferenceKey)
        XCTAssertTrue(PrivacyModeSettings.migrateLegacyInstallIfNeeded(in: defaults, notificationCenter: center))
        XCTAssertEqual(PrivacyModeSettings.currentMode(in: defaults), .everyday)
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
        XCTAssertFalse(PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults))

        // Leaving Stealth Mode is a choice for Everyday Mode with its history.
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
        XCTAssertTrue(PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults))
    }

    func test_migrateLegacyInstall_preservesImplicitTorOnAndRamOnlyHistory() {
        let defaults = makeDefaults()
        // Simulate a 1.x user who relied on the old Tor-on default (never
        // toggled userTorEnabled, so key is absent) and has 1.x install state.
        defaults.set("alice", forKey: "bitchat.nickname")
        defaults.set(true, forKey: "keychain.installLifecycleMarker.present")

        let migrated = PrivacyModeSettings.migrateLegacyInstallIfNeeded(in: defaults)

        XCTAssertTrue(migrated)
        XCTAssertTrue(NetworkActivationService.persistedTorPreference(in: defaults))
        XCTAssertEqual(PrivacyModeSettings.currentMode(in: defaults), .stealth)
        XCTAssertFalse(PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults))
        XCTAssertTrue(PrivacyModeSettings.isTripleTapPanicEnabled(in: defaults))

        // Idempotent on subsequent launches; user choice to Everyday is respected.
        XCTAssertFalse(PrivacyModeSettings.migrateLegacyInstallIfNeeded(in: defaults))
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        defaults.set(false, forKey: NetworkActivationService.torPreferenceKey)
        XCTAssertFalse(PrivacyModeSettings.migrateLegacyInstallIfNeeded(in: defaults))
        XCTAssertEqual(PrivacyModeSettings.currentMode(in: defaults), .everyday)
        XCTAssertFalse(NetworkActivationService.persistedTorPreference(in: defaults))
    }

    func test_migrateLegacyInstall_preservesExplicitTorOffAndRamOnlyHistory() {
        let defaults = makeDefaults()
        // Simulate a 1.x user who explicitly disabled Tor before upgrading.
        defaults.set("bob", forKey: "bitchat.nickname")
        defaults.set(false, forKey: NetworkActivationService.torPreferenceKey)

        let migrated = PrivacyModeSettings.migrateLegacyInstallIfNeeded(in: defaults)

        XCTAssertTrue(migrated)
        XCTAssertFalse(NetworkActivationService.persistedTorPreference(in: defaults))
        XCTAssertEqual(PrivacyModeSettings.currentMode(in: defaults), .everyday)
        // Still preserves 1.x RAM-only history until the user explicitly opts in.
        XCTAssertFalse(PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults))
    }

    func test_migrateLegacyInstall_leavesFresh20InstallInEverydayModeWithTorOn() {
        let defaults = makeDefaults()

        let migrated = PrivacyModeSettings.migrateLegacyInstallIfNeeded(in: defaults)

        XCTAssertFalse(migrated)
        XCTAssertEqual(PrivacyModeSettings.currentMode(in: defaults), .everyday)
        XCTAssertTrue(NetworkActivationService.persistedTorPreference(in: defaults))
        XCTAssertTrue(PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults))
        XCTAssertFalse(PrivacyModeSettings.isTripleTapPanicEnabled(in: defaults))

        // Writing 2.0 keys afterwards never retro-triggers 1.x migration.
        defaults.set("charlie", forKey: "bitchat.nickname")
        XCTAssertFalse(PrivacyModeSettings.migrateLegacyInstallIfNeeded(in: defaults))
        XCTAssertTrue(NetworkActivationService.persistedTorPreference(in: defaults))
    }

    func test_resetForPanic_preservesStealthTorPostureAndTripleTap() {
        let defaults = makeDefaults()
        PrivacyModeSettings.setMode(.stealth, in: defaults)
        defaults.set(true, forKey: NetworkActivationService.torPreferenceKey)

        PrivacyModeSettings.resetForPanic(in: defaults)

        XCTAssertEqual(PrivacyModeSettings.currentMode(in: defaults), .stealth)
        XCTAssertTrue(NetworkActivationService.persistedTorPreference(in: defaults))
        XCTAssertFalse(PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults))
        XCTAssertTrue(PrivacyModeSettings.isTripleTapPanicEnabled(in: defaults))
    }

    func test_resetForPanic_everydayRestoresDefaultTorOnWithoutForcingStealth() {
        let defaults = makeDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        defaults.set(false, forKey: NetworkActivationService.torPreferenceKey)
        XCTAssertFalse(NetworkActivationService.persistedTorPreference(in: defaults))

        PrivacyModeSettings.resetForPanic(in: defaults)

        XCTAssertEqual(PrivacyModeSettings.currentMode(in: defaults), .everyday)
        XCTAssertTrue(NetworkActivationService.persistedTorPreference(in: defaults))
        XCTAssertTrue(PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults))
        XCTAssertFalse(PrivacyModeSettings.isTripleTapPanicEnabled(in: defaults))
    }

    @MainActor
    func test_stealthMode_enforcesBridgeOffAndPublicAutoPlayOff() {
        let defaults = makeDefaults()
        let center = NotificationCenter()

        let bridge = BridgeService(defaults: defaults, notificationCenter: center)
        bridge.setEnabled(true)
        PTTSettings.setPublicAutoPlayEnabled(true, in: defaults)

        XCTAssertTrue(bridge.isEnabled)
        XCTAssertTrue(PTTSettings.publicAutoPlayEnabled(in: defaults))

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)

        XCTAssertFalse(bridge.isEnabled)
        XCTAssertFalse(PTTSettings.publicAutoPlayEnabled(in: defaults))
        XCTAssertTrue(NotificationPrivacySettings.hideMessagePreviews(in: defaults))

        // Enabling Bridge while in Stealth Mode must be rejected.
        bridge.setEnabled(true)
        XCTAssertFalse(bridge.isEnabled)

        // Switching back to Everyday restores the user's Everyday settings.
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
        XCTAssertTrue(bridge.isEnabled)
        XCTAssertTrue(PTTSettings.publicAutoPlayEnabled(in: defaults))
    }

    func test_publicAutoPlay_enableInStealthIsIgnoredAfterLeavingStealth() {
        let defaults = makeDefaults()
        let center = NotificationCenter()
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)

        // The Walkie-Talkie pill shows Off in Stealth Mode, so a tap asks for On.
        PTTSettings.setPublicAutoPlayEnabled(true, in: defaults)
        XCTAssertFalse(PTTSettings.publicAutoPlayEnabled(in: defaults))

        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
        XCTAssertFalse(PTTSettings.publicAutoPlayEnabled(in: defaults))
    }

    func test_publicAutoPlay_disableInStealthIsKeptAfterLeavingStealth() {
        let defaults = makeDefaults()
        let center = NotificationCenter()
        PTTSettings.setPublicAutoPlayEnabled(true, in: defaults)
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)

        PTTSettings.setPublicAutoPlayEnabled(false, in: defaults)

        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
        XCTAssertFalse(PTTSettings.publicAutoPlayEnabled(in: defaults))
    }

    func test_hideAppSwitcherScreen_defaultsOnInEverydayAndAlwaysOnInStealthOrRamOnly() {
        let defaults = makeDefaults()

        // Everyday default (persisted history): on by default.
        XCTAssertTrue(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults))

        // Explicit Everyday opt-out and re-enable toggles work.
        PrivacyModeSettings.setHideAppSwitcherScreen(false, in: defaults)
        XCTAssertFalse(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults))

        PrivacyModeSettings.setHideAppSwitcherScreen(true, in: defaults)
        XCTAssertTrue(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults))

        PrivacyModeSettings.setHideAppSwitcherScreen(false, in: defaults)
        XCTAssertFalse(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults))

        // Everyday RAM-only (history off) enforces app-switcher privacy.
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults)
        XCTAssertTrue(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults))

        // Re-enabling history restores the explicit Everyday opt-out (false).
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
        XCTAssertFalse(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults))

        // Stealth Mode always enforces app-switcher privacy even if toggle is false.
        PrivacyModeSettings.setMode(.stealth, in: defaults)
        XCTAssertTrue(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults))

        // Panic wipe keeps the cover on in Stealth and restores the default ON in Everyday.
        PrivacyModeSettings.resetForPanic(in: defaults)
        XCTAssertTrue(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults))

        PrivacyModeSettings.setMode(.everyday, in: defaults)
        PrivacyModeSettings.setHideAppSwitcherScreen(false, in: defaults)
        XCTAssertFalse(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults))
        PrivacyModeSettings.resetForPanic(in: defaults)
        XCTAssertTrue(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults))
    }

    func test_privacyModeNotifications_flagOnlyAppSwitcherTighteningTransitions() {
        let defaults = makeDefaults()
        let center = NotificationCenter()
        let tightenedFlags = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let observer = center.addObserver(
            forName: PrivacyModeSettings.didChangeNotification,
            object: nil,
            queue: nil
        ) { notification in
            let tightened = (notification.userInfo?[PrivacyModeSettings.didTightenAppSwitcherPrivacyUserInfoKey] as? Bool) == true
            tightenedFlags.withLock { $0.append(tightened) }
        }
        defer { center.removeObserver(observer) }

        PrivacyModeSettings.setHideAppSwitcherScreen(true, in: defaults, notificationCenter: center)
        PrivacyModeSettings.setSendReadReceipts(false, in: defaults, notificationCenter: center)
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: center)
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: center)
        PrivacyModeSettings.setHideAppSwitcherScreen(false, in: defaults, notificationCenter: center)

        XCTAssertEqual(tightenedFlags.withLock { $0 }, [true, false, true, true, false, false, false])

        // 1.x legacy migration also flags tightening.
        let legacyDefaults = makeDefaults()
        legacyDefaults.set("alice", forKey: "bitchat.nickname")
        XCTAssertTrue(PrivacyModeSettings.migrateLegacyInstallIfNeeded(in: legacyDefaults, notificationCenter: center))
        XCTAssertEqual(tightenedFlags.withLock { $0.last }, true)
    }
}

#if os(iOS)
private final class PartialFailSnapshotFileManager: FileManager {
    private let blockedNames: Set<String>
    private let unreadableDirSuffixes: Set<String>

    init(blockedNames: Set<String> = [], unreadableDirSuffixes: Set<String> = []) {
        self.blockedNames = blockedNames
        self.unreadableDirSuffixes = unreadableDirSuffixes
        super.init()
    }

    override func contentsOfDirectory(
        at url: URL,
        includingPropertiesForKeys keys: [URLResourceKey]?,
        options mask: FileManager.DirectoryEnumerationOptions = []
    ) throws -> [URL] {
        if unreadableDirSuffixes.contains(where: { url.path.hasSuffix($0) }) {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
        }
        return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
    }

    override func removeItem(at URL: URL) throws {
        if blockedNames.contains(URL.lastPathComponent) {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
        }
        try super.removeItem(at: URL)
    }
}

@MainActor
final class PrivacyScreenTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "bitchat.tests.privacyScreen.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func test_privacyScreen_coversInEverydayDefaultAndHonorsExplicitOptOut() {
        let defaults = makeDefaults()
        let center = NotificationCenter()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let screen = PrivacyScreen(
            notificationCenter: center,
            shouldCover: { PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults) },
            windowsProvider: { [window] },
            onClearSnapshots: { true }
        )
        screen.install()

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 1)
        XCTAssertEqual(window.subviews.count, 1)

        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 0)
        XCTAssertTrue(window.subviews.isEmpty)

        PrivacyModeSettings.setHideAppSwitcherScreen(false, in: defaults, notificationCenter: center)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 0)
        XCTAssertTrue(window.subviews.isEmpty)
    }

    func test_appDelegate_hasActiveRAMOnlySurface_failsClosedAndCoversAliasesGroupAndGeoDM() throws {
        XCTAssertTrue(AppDelegate.hasActiveRAMOnlySurface(in: nil))

        let (runtime, _, suiteName) = AppFlowSmokeTests.makeIsolatedRuntime(start: false)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(AppDelegate.hasActiveRAMOnlySurface(in: runtime))

        let noiseKey = Data(repeating: 0x42, count: 32)
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        let creator = GroupMember(
            fingerprint: runtime.chatViewModel.myNoiseFingerprint(),
            signingKey: Data(repeating: 0x22, count: 32),
            nickname: runtime.chatViewModel.nickname
        )
        let group = try XCTUnwrap(runtime.chatViewModel.groupStore.createGroup(named: "FieldTeam", creator: creator))
        let geoPeerID = PeerID(nostr_: String(repeating: "b", count: 64))

        // Persisted/timed DM stays uncovered.
        runtime.conversations.setSelectedPrivatePeer(stablePeerID)
        runtime.chatViewModel.setDisappearingTimer(.hours24, for: stablePeerID)
        XCTAssertFalse(AppDelegate.hasActiveRAMOnlySurface(in: runtime))

        // Ephemeral 1:1 DM covers on both its stable key and its short BLE alias.
        runtime.chatViewModel.setDisappearingTimer(.ephemeral, for: stablePeerID)
        XCTAssertTrue(AppDelegate.hasActiveRAMOnlySurface(in: runtime))
        runtime.conversations.setSelectedPrivatePeer(shortPeerID)
        XCTAssertTrue(AppDelegate.hasActiveRAMOnlySurface(in: runtime))

        // Closing the chat while an in-memory message exists under the short BLE alias still covers.
        runtime.conversations.setSelectedPrivatePeer(nil)
        XCTAssertFalse(AppDelegate.hasActiveRAMOnlySurface(in: runtime))
        runtime.conversations.append(
            BitchatMessage(
                id: "ephem-alias-1",
                sender: "alice",
                content: "burn after reading",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: shortPeerID
            ),
            to: .directPeer(shortPeerID)
        )
        XCTAssertTrue(AppDelegate.hasActiveRAMOnlySurface(in: runtime))
        runtime.conversations.removeConversation(.directPeer(shortPeerID))
        XCTAssertFalse(AppDelegate.hasActiveRAMOnlySurface(in: runtime))

        // Ephemeral private group covers.
        runtime.conversations.setSelectedPrivatePeer(group.peerID)
        XCTAssertFalse(AppDelegate.hasActiveRAMOnlySurface(in: runtime))
        runtime.chatViewModel.setDisappearingTimer(.ephemeral, for: group.peerID)
        XCTAssertTrue(AppDelegate.hasActiveRAMOnlySurface(in: runtime))

        // Ephemeral Geo-DM covers.
        runtime.conversations.setSelectedPrivatePeer(geoPeerID)
        XCTAssertFalse(AppDelegate.hasActiveRAMOnlySurface(in: runtime))
        runtime.chatViewModel.setDisappearingTimer(.ephemeral, for: geoPeerID)
        XCTAssertTrue(AppDelegate.hasActiveRAMOnlySurface(in: runtime))

        // Closing the private chat clears the active RAM-only surface flag.
        runtime.conversations.setSelectedPrivatePeer(nil)
        XCTAssertFalse(AppDelegate.hasActiveRAMOnlySurface(in: runtime))
    }

    func test_privacyScreen_coversOnBackgroundAndUncoversOnWillEnterForegroundWithoutResignFlash() {
        let defaults = makeDefaults()
        let center = NotificationCenter()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        var clearCount = 0
        PrivacyModeSettings.setHideAppSwitcherScreen(false, in: defaults, notificationCenter: center)

        let screen = PrivacyScreen(
            notificationCenter: center,
            shouldCover: { PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults) },
            windowsProvider: { [window] },
            onClearSnapshots: {
                clearCount += 1
                return true
            }
        )
        screen.install()

        // Enabling Stealth triggers stale snapshot cleanup once.
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)
        XCTAssertEqual(clearCount, 1)

        // Temporary interruptions (Control Center, alerts) must not flash a cover.
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 0)
        XCTAssertTrue(window.subviews.isEmpty)

        // Backgrounding adds the cover synchronously and lays out the label.
        center.post(name: UIScene.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 1)
        XCTAssertEqual(window.subviews.count, 1)

        // Repeated background notification (scene + app) is idempotent.
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 1)
        XCTAssertEqual(window.subviews.count, 1)

        // Uncovers immediately on willEnterForeground (before didBecomeActive).
        center.post(name: UIScene.willEnterForegroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 0)
        XCTAssertTrue(window.subviews.isEmpty)

        // Disabling privacy while covered clears any active cover.
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 1)
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
        XCTAssertEqual(screen.coveredWindowCount, 0)
        XCTAssertTrue(window.subviews.isEmpty)
    }

    func test_privacyScreen_clearsSnapshotsOnEveryTighteningTransitionEvenWhenAlreadyCovered() {
        let defaults = makeDefaults()
        let center = NotificationCenter()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        var clearCount = 0

        let screen = PrivacyScreen(
            notificationCenter: center,
            shouldCover: { PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults) },
            windowsProvider: { [window] },
            onClearSnapshots: {
                clearCount += 1
                return true
            }
        )
        screen.install()

        // Explicit tightening still sweeps snapshots even though Everyday Mode covers by default.
        PrivacyModeSettings.setHideAppSwitcherScreen(true, in: defaults, notificationCenter: center)
        XCTAssertEqual(clearCount, 1)

        // Unrelated setting changes do not trigger redundant snapshot cleanup.
        PrivacyModeSettings.setSendReadReceipts(false, in: defaults, notificationCenter: center)
        XCTAssertEqual(clearCount, 1)

        // Disabling history persistence while already covered still clears snapshots.
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: center)
        XCTAssertEqual(clearCount, 2)

        // Entering Stealth while already covered still clears snapshots.
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)
        XCTAssertEqual(clearCount, 3)
    }

    func test_clearPreMigrationSnapshotsIfNeeded_runsOnceWhenCoveringAndSkipsExplicitOptOut() {
        let defaultDefaults = makeDefaults()
        var defaultClearCount = 0
        let defaultScreen = PrivacyScreen(
            shouldCover: { PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaultDefaults) },
            onClearSnapshots: {
                defaultClearCount += 1
                return true
            }
        )

        defaultScreen.clearPreMigrationSnapshotsIfNeeded(in: defaultDefaults)
        defaultScreen.clearPreMigrationSnapshotsIfNeeded(in: defaultDefaults)

        XCTAssertEqual(defaultClearCount, 1)
        XCTAssertTrue(defaultDefaults.bool(forKey: PrivacyScreen.preMigrationSnapshotCleanupKey))

        let optOutDefaults = makeDefaults()
        PrivacyModeSettings.setHideAppSwitcherScreen(false, in: optOutDefaults)
        var optOutClearCount = 0
        let optOutScreen = PrivacyScreen(
            shouldCover: { PrivacyModeSettings.shouldHideAppSwitcherScreen(in: optOutDefaults) },
            onClearSnapshots: {
                optOutClearCount += 1
                return true
            }
        )

        optOutScreen.clearPreMigrationSnapshotsIfNeeded(in: optOutDefaults)
        XCTAssertEqual(optOutClearCount, 0)
        XCTAssertFalse(optOutDefaults.bool(forKey: PrivacyScreen.preMigrationSnapshotCleanupKey))
        XCTAssertFalse(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: optOutDefaults))

        PrivacyModeSettings.setHideAppSwitcherScreen(true, in: optOutDefaults)
        optOutScreen.clearPreMigrationSnapshotsIfNeeded(in: optOutDefaults)
        optOutScreen.clearPreMigrationSnapshotsIfNeeded(in: optOutDefaults)
        XCTAssertEqual(optOutClearCount, 1)
        XCTAssertTrue(optOutDefaults.bool(forKey: PrivacyScreen.preMigrationSnapshotCleanupKey))
    }

    func test_clearPreMigrationSnapshotsIfNeeded_retriesAfterCleanupFailure() {
        let defaults = makeDefaults()
        var attempts = 0
        var shouldSucceed = false
        let screen = PrivacyScreen(
            shouldCover: { PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults) },
            onClearSnapshots: {
                attempts += 1
                return shouldSucceed
            }
        )

        screen.clearPreMigrationSnapshotsIfNeeded(in: defaults)
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(defaults.bool(forKey: PrivacyScreen.preMigrationSnapshotCleanupKey))

        shouldSucceed = true
        screen.clearPreMigrationSnapshotsIfNeeded(in: defaults)
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(defaults.bool(forKey: PrivacyScreen.preMigrationSnapshotCleanupKey))

        screen.clearPreMigrationSnapshotsIfNeeded(in: defaults)
        XCTAssertEqual(attempts, 2)
    }

    func test_clearCachedSnapshots_removesBothSplashBoardAndLegacyCachesSnapshots() throws {
        let tempLibrary = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-library-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempLibrary) }

        let splashBoardDir = tempLibrary.appendingPathComponent("SplashBoard/Snapshots/scene-board", isDirectory: true)
        let legacyDir = tempLibrary.appendingPathComponent("Caches/Snapshots/chat.bitchat", isDirectory: true)
        let unrelatedDir = tempLibrary.appendingPathComponent("Preferences", isDirectory: true)

        try FileManager.default.createDirectory(at: splashBoardDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)

        let modernSnapshot = splashBoardDir.appendingPathComponent("snapshot.ktx")
        let legacySnapshot = legacyDir.appendingPathComponent("snapshot.png")
        let unrelatedFile = unrelatedDir.appendingPathComponent("keep.plist")

        try Data("modern".utf8).write(to: modernSnapshot)
        try Data("legacy".utf8).write(to: legacySnapshot)
        try Data("keep".utf8).write(to: unrelatedFile)

        XCTAssertTrue(PrivacyScreen.clearCachedSnapshots(libraryDirectory: tempLibrary))

        XCTAssertFalse(FileManager.default.fileExists(atPath: modernSnapshot.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacySnapshot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedFile.path))
    }

    func test_clearCachedSnapshots_continuesAfterSingleItemRemovalFailure() throws {
        let tempLibrary = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-library-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempLibrary) }

        let splashBoardRoot = tempLibrary.appendingPathComponent("SplashBoard/Snapshots", isDirectory: true)
        let blockedScene = splashBoardRoot.appendingPathComponent("locked-scene", isDirectory: true)
        let removableScene = splashBoardRoot.appendingPathComponent("removable-scene", isDirectory: true)
        let legacyDir = tempLibrary.appendingPathComponent("Caches/Snapshots/chat.bitchat", isDirectory: true)

        try FileManager.default.createDirectory(at: blockedScene, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: removableScene, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)

        let blockedSnapshot = blockedScene.appendingPathComponent("locked.ktx")
        let removableSnapshot = removableScene.appendingPathComponent("chat.ktx")
        let legacySnapshot = legacyDir.appendingPathComponent("legacy.png")

        try Data("locked".utf8).write(to: blockedSnapshot)
        try Data("chat".utf8).write(to: removableSnapshot)
        try Data("legacy".utf8).write(to: legacySnapshot)

        let fileManager = PartialFailSnapshotFileManager(blockedNames: ["locked-scene"])
        XCTAssertFalse(PrivacyScreen.clearCachedSnapshots(libraryDirectory: tempLibrary, fileManager: fileManager))

        XCTAssertTrue(FileManager.default.fileExists(atPath: blockedSnapshot.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: removableSnapshot.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacySnapshot.path))
    }

    func test_clearCachedSnapshots_continuesAndReturnsFalseWhenDirectoryListingFails() throws {
        let tempLibrary = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-library-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempLibrary) }

        let splashBoardDir = tempLibrary.appendingPathComponent("SplashBoard/Snapshots/scene-board", isDirectory: true)
        let legacyDir = tempLibrary.appendingPathComponent("Caches/Snapshots/chat.bitchat", isDirectory: true)

        try FileManager.default.createDirectory(at: splashBoardDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)

        let modernSnapshot = splashBoardDir.appendingPathComponent("snapshot.ktx")
        let legacySnapshot = legacyDir.appendingPathComponent("legacy.png")
        try Data("modern".utf8).write(to: modernSnapshot)
        try Data("legacy".utf8).write(to: legacySnapshot)

        let fileManager = PartialFailSnapshotFileManager(unreadableDirSuffixes: ["SplashBoard/Snapshots"])
        XCTAssertFalse(PrivacyScreen.clearCachedSnapshots(libraryDirectory: tempLibrary, fileManager: fileManager))

        XCTAssertTrue(FileManager.default.fileExists(atPath: modernSnapshot.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacySnapshot.path))
    }

    func test_privacyScreen_coversInEverydayModeWhenSensitiveSurfaceProviderIsActive() {
        let defaults = makeDefaults()
        let center = NotificationCenter()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        var hasEphemeralSurface = true
        PrivacyModeSettings.setHideAppSwitcherScreen(false, in: defaults, notificationCenter: center)

        let screen = PrivacyScreen(
            notificationCenter: center,
            shouldCover: { PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults) },
            hasSensitiveSurface: { hasEphemeralSurface },
            windowsProvider: { [window] },
            onClearSnapshots: { true }
        )
        screen.install()

        // Opted-out Everyday Mode still covers while an ephemeral conversation is active.
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 1)
        XCTAssertEqual(window.subviews.count, 1)

        // Switching to Everyday Mode while an ephemeral surface is active must not strip the cover.
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
        XCTAssertEqual(screen.coveredWindowCount, 1)
        XCTAssertEqual(window.subviews.count, 1)

        // Uncovering on foreground and leaving the ephemeral surface restores opted-out Everyday behavior.
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 0)
        XCTAssertTrue(window.subviews.isEmpty)

        hasEphemeralSurface = false
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 0)
        XCTAssertTrue(window.subviews.isEmpty)
    }

    func test_privacyScreen_coversInEverydayModeWhileSensitiveSurfaceTokenIsActive() {
        let defaults = makeDefaults()
        let center = NotificationCenter()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        PrivacyModeSettings.setHideAppSwitcherScreen(false, in: defaults, notificationCenter: center)

        let screen = PrivacyScreen(
            notificationCenter: center,
            shouldCover: { PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults) },
            windowsProvider: { [window] },
            onClearSnapshots: { true }
        )
        screen.install()

        let tokenA = screen.beginSensitiveSurface()
        let tokenB = screen.beginSensitiveSurface()

        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 1)
        XCTAssertEqual(window.subviews.count, 1)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 0)
        XCTAssertTrue(window.subviews.isEmpty)

        // Ending one overlapping surface keeps the cover active for the other.
        screen.endSensitiveSurface(tokenA)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 1)
        XCTAssertEqual(window.subviews.count, 1)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 0)

        // Ending the last surface restores opted-out Everyday behavior.
        screen.endSensitiveSurface(tokenB)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertEqual(screen.coveredWindowCount, 0)
        XCTAssertTrue(window.subviews.isEmpty)
    }
}
#endif

@MainActor
final class EncryptedHistoryStoreTests: XCTestCase {
    private func makeTempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-history-\(UUID().uuidString)")
            .appendingPathComponent("private-chats.sealed")
    }

    func test_saveAndLoad_roundTripsPrivateConversationsOnly() {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let store = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )

        let conversations = ConversationStore()
        let alice = PeerID(str: "0123456789abcdef")
        let dmMessage = BitchatMessage(
            id: "msg-dm-1",
            sender: "alice",
            content: "Meet at Blue Bottle at 3pm",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "me",
            senderPeerID: alice
        )
        let publicMessage = BitchatMessage(
            id: "msg-pub-1",
            sender: "stranger",
            content: "Public mesh chatter",
            timestamp: Date(),
            isRelay: false,
            isPrivate: false
        )
        conversations.append(dmMessage, to: .directPeer(alice))
        conversations.markUnread(.directPeer(alice))
        conversations.append(publicMessage, to: .mesh)
        store.setTimer(.days7, for: alice)

        store.save(from: conversations, nostrKeyMapping: [alice: "abcd1234"])
        AppSupportFileStore.drainPendingWrites()

        // File must exist and must NOT contain plaintext message
        let rawBytes = try? Data(contentsOf: fileURL)
        XCTAssertNotNil(rawBytes)
        XCTAssertFalse(String(data: rawBytes ?? Data(), encoding: .utf8)?.contains("Blue Bottle") == true)

        // Fresh store instance with the same keychain decrypts the DM & timer, excluding public mesh
        let reloaded = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let snapshot = reloaded.load()
        XCTAssertEqual(snapshot?.messagesByPeerID.count, 1)
        XCTAssertEqual(snapshot?.messagesByPeerID[alice.id]?.first?.content, "Meet at Blue Bottle at 3pm")
        XCTAssertEqual(snapshot?.unreadPeerIDs, [alice.id])
        XCTAssertEqual(snapshot?.nostrKeyMapping[alice.id], "abcd1234")
        XCTAssertEqual(reloaded.timer(for: alice), .days7)
    }

    func test_disappearingTimerPrunesExpiredMessagesAndSkipsEphemeral() {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let now = Date()
        let alice = PeerID(str: "aaaaaaaaaaaaaaaa")
        let bob = PeerID(str: "bbbbbbbbbbbbbbbb")

        let oldMsg = BitchatMessage(
            id: "old",
            sender: "alice",
            content: "Expired yesterday",
            timestamp: now.addingTimeInterval(-30 * 60 * 60),
            isRelay: false,
            isPrivate: true,
            senderPeerID: alice
        )
        let freshMsg = BitchatMessage(
            id: "fresh",
            sender: "alice",
            content: "Still fresh",
            timestamp: now.addingTimeInterval(-2 * 60 * 60),
            isRelay: false,
            isPrivate: true,
            senderPeerID: alice
        )
        let ephemeralMsg = BitchatMessage(
            id: "eph",
            sender: "bob",
            content: "Never write to disk",
            timestamp: now,
            isRelay: false,
            isPrivate: true,
            senderPeerID: bob
        )

        let conversations = ConversationStore()
        conversations.append(oldMsg, to: .directPeer(alice))
        conversations.append(freshMsg, to: .directPeer(alice))
        conversations.append(ephemeralMsg, to: .directPeer(bob))

        let store = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        store.setTimer(.hours24, for: alice)
        store.setTimer(.ephemeral, for: bob)
        store.save(from: conversations, nostrKeyMapping: [:], now: now)

        let reloaded = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let snapshot = reloaded.load(now: now)
        XCTAssertEqual(snapshot?.messagesByPeerID[alice.id]?.map(\.id), ["fresh"])
        XCTAssertNil(snapshot?.messagesByPeerID[bob.id])
        XCTAssertEqual(reloaded.timer(for: bob), .ephemeral)
    }

    func test_wipeRemovesFileKeyAndTimers() {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let store = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let peer = PeerID(str: "cccccccccccccccc")
        let conversations = ConversationStore()
        conversations.append(
            BitchatMessage(id: "m1", sender: "c", content: "secret", timestamp: Date(), isRelay: false, isPrivate: true),
            to: .directPeer(peer)
        )
        store.setTimer(.hours24, for: peer)
        store.save(from: conversations, nostrKeyMapping: [:])
        AppSupportFileStore.drainPendingWrites()
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        store.wipe()

        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertEqual(store.timer(for: peer), .off)
        XCTAssertNil(store.load())
    }

    func test_synchronousSaveLandsOnDiskBeforeReturning() {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let store = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        let peer = PeerID(str: "dddddddddddddddd")
        let conversations = ConversationStore()
        conversations.append(
            BitchatMessage(id: "sync-1", sender: "d", content: "flush me now", timestamp: Date(), isRelay: false, isPrivate: true),
            to: .directPeer(peer)
        )

        // Do NOT call drainPendingWrites(): synchronous save must land before return.
        store.save(from: conversations, nostrKeyMapping: [:], synchronous: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func test_migrateTimerPreservesStricterRetentionAcrossAliases() {
        let store = EncryptedHistoryStore(
            keychain: MockKeychain(),
            persistsToDisk: false,
            persistenceEnabledProvider: { true }
        )
        let stableNostrID = PeerID(hexData: Data(repeating: 0xAA, count: 32))
        let shortMeshID = PeerID(str: "1122334455667788")

        // Ephemeral Nostr chat migrating to default (.off) short mesh ID stays ephemeral.
        store.setTimer(.ephemeral, for: stableNostrID)
        store.migrateTimer(from: stableNostrID, to: shortMeshID)
        XCTAssertEqual(store.timer(for: stableNostrID), .off)
        XCTAssertEqual(store.timer(for: shortMeshID), .ephemeral)

        // Reconciling two aliases keeps the stricter (shorter) retention window.
        let aliasA = PeerID(str: "aaaaaaaaaaaaaaaa")
        let aliasB = PeerID(str: "bbbbbbbbbbbbbbbb")
        store.setTimer(.days7, for: aliasA)
        store.setTimer(.hours24, for: aliasB)
        store.migrateTimer(from: aliasA, to: aliasB)
        XCTAssertEqual(store.timer(for: aliasA), .off)
        XCTAssertEqual(store.timer(for: aliasB), .hours24)
    }

    func test_ramOnlyTimerTransitionNotifiesForDirectAndAliasUpdates() {
        var transitionCount = 0
        let store = EncryptedHistoryStore(
            keychain: MockKeychain(),
            persistsToDisk: false,
            onTimerBecameEphemeral: { transitionCount += 1 },
            persistenceEnabledProvider: { true }
        )
        let source = PeerID(str: "aaaaaaaaaaaaaaaa")
        let reconciled = PeerID(str: "bbbbbbbbbbbbbbbb")
        let migrated = PeerID(str: "cccccccccccccccc")
        let alreadyEphemeral = PeerID(str: "dddddddddddddddd")

        store.setTimer(.ephemeral, for: source)
        XCTAssertEqual(transitionCount, 1)

        // Repeating `.ephemeral` on the same peer does not trigger duplicate cleanup.
        store.setTimer(.ephemeral, for: source)
        XCTAssertEqual(transitionCount, 1)

        // Reconciling into a non-ephemeral alias notifies once.
        store.setTimer(.hours24, for: reconciled)
        store.reconcileTimer(from: source, to: reconciled)
        XCTAssertEqual(store.timer(for: reconciled), .ephemeral)
        XCTAssertEqual(transitionCount, 2)

        // Reconciling again when destination is already ephemeral does not re-notify.
        store.reconcileTimer(from: source, to: reconciled)
        XCTAssertEqual(transitionCount, 2)

        // Migrating into a non-ephemeral alias notifies once.
        store.migrateTimer(from: source, to: migrated)
        XCTAssertEqual(store.timer(for: migrated), .ephemeral)
        XCTAssertEqual(transitionCount, 3)

        // Migrating into an already-ephemeral destination does not re-notify.
        store.setTimer(.ephemeral, for: alreadyEphemeral)
        XCTAssertEqual(transitionCount, 4)
        store.migrateTimer(from: migrated, to: alreadyEphemeral)
        XCTAssertEqual(transitionCount, 4)
    }

    func test_restoringPersistedEphemeralTimersNotifiesOnAsyncLoadAndProtectedDataRecovery() async {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let alice = PeerID(str: "aaaaaaaaaaaaaaaa")
        let bob = PeerID(str: "bbbbbbbbbbbbbbbb")
        let carol = PeerID(str: "cccccccccccccccc")

        let writer = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        writer.setTimer(.ephemeral, for: alice)
        writer.setTimer(.ephemeral, for: bob)
        writer.setTimer(.hours24, for: carol)
        writer.save(from: ConversationStore(), nostrKeyMapping: [:], synchronous: true)

        // 1. Cold-launch async load restoring multiple persisted `.ephemeral` timers notifies once.
        var asyncTransitionCount = 0
        let asyncReader = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            onTimerBecameEphemeral: { asyncTransitionCount += 1 },
            persistenceEnabledProvider: { true }
        )
        let asyncLoaded = expectation(description: "loadAsync restores ephemeral timers")
        asyncReader.loadAsync { _ in
            asyncLoaded.fulfill()
        }
        await fulfillment(of: [asyncLoaded], timeout: TestConstants.settleTimeout)
        XCTAssertEqual(asyncReader.timer(for: alice), .ephemeral)
        XCTAssertEqual(asyncReader.timer(for: bob), .ephemeral)
        XCTAssertEqual(asyncReader.timer(for: carol), .hours24)
        XCTAssertEqual(asyncTransitionCount, 1)

        // Re-loading when those peers are already `.ephemeral` in memory does not re-notify.
        _ = asyncReader.load()
        XCTAssertEqual(asyncTransitionCount, 1)

        // 2. Protected-data recovery notifies once when unlocking restores persisted `.ephemeral` timers.
        let center = NotificationCenter()
        let fileLocked = OSAllocatedUnfairLock(initialState: true)
        var recoveryTransitionCount = 0
        let lockedReader = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            onTimerBecameEphemeral: { recoveryTransitionCount += 1 },
            persistenceEnabledProvider: { true },
            notificationCenter: center,
            readData: { url in
                if fileLocked.withLock({ $0 }) {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
                }
                return try Data(contentsOf: url)
            }
        )
        let initialLockedLoad = expectation(description: "locked loadAsync marks store unavailable")
        lockedReader.loadAsync { _ in
            initialLockedLoad.fulfill()
        }
        await fulfillment(of: [initialLockedLoad], timeout: TestConstants.settleTimeout)
        XCTAssertTrue(lockedReader.isLoadUnavailable)
        XCTAssertEqual(recoveryTransitionCount, 0)

        let recovered = expectation(description: "protected-data unlock restores ephemeral timers")
        lockedReader.onProtectedDataRecovery = { _, _ in
            recovered.fulfill()
        }
        fileLocked.withLock { $0 = false }
        center.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        await fulfillment(of: [recovered], timeout: TestConstants.settleTimeout)
        XCTAssertEqual(lockedReader.timer(for: alice), .ephemeral)
        XCTAssertEqual(lockedReader.timer(for: bob), .ephemeral)
        XCTAssertEqual(recoveryTransitionCount, 1)

        // 3. Restoring only non-ephemeral timers does not trigger snapshot cleanup.
        let nonEphemeralURL = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: nonEphemeralURL.deletingLastPathComponent()) }
        let nonEphemeralWriter = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: nonEphemeralURL,
            persistenceEnabledProvider: { true }
        )
        nonEphemeralWriter.setTimer(.hours24, for: carol)
        nonEphemeralWriter.save(from: ConversationStore(), nostrKeyMapping: [:], synchronous: true)

        var nonEphemeralTransitionCount = 0
        let nonEphemeralReader = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: nonEphemeralURL,
            onTimerBecameEphemeral: { nonEphemeralTransitionCount += 1 },
            persistenceEnabledProvider: { true }
        )
        let nonEphemeralLoaded = expectation(description: "loadAsync restores non-ephemeral timers")
        nonEphemeralReader.loadAsync { _ in
            nonEphemeralLoaded.fulfill()
        }
        await fulfillment(of: [nonEphemeralLoaded], timeout: TestConstants.settleTimeout)
        XCTAssertEqual(nonEphemeralReader.timer(for: carol), .hours24)
        XCTAssertEqual(nonEphemeralTransitionCount, 0)
    }

    func test_hasActiveEphemeralChat_coversSelectedAndInMemoryEphemeralConversations() {
        let store = EncryptedHistoryStore(
            keychain: MockKeychain(),
            persistsToDisk: false,
            persistenceEnabledProvider: { true }
        )
        let conversations = ConversationStore()
        let dmPeer = PeerID(str: "1122334455667788")
        let groupPeer = PeerID(groupID: Data(repeating: 0x33, count: 16))
        let persistedPeer = PeerID(str: "8877665544332211")

        store.setTimer(.hours24, for: persistedPeer)
        conversations.setSelectedPrivatePeer(persistedPeer)
        XCTAssertFalse(store.hasActiveEphemeralChat(in: conversations))

        // Open ephemeral DM covers even before any message is sent.
        store.setTimer(.ephemeral, for: dmPeer)
        conversations.setSelectedPrivatePeer(dmPeer)
        XCTAssertTrue(store.hasActiveEphemeralChat(in: conversations))

        // Open ephemeral group covers even before any message is sent.
        store.setTimer(.ephemeral, for: groupPeer)
        conversations.setSelectedPrivatePeer(groupPeer)
        XCTAssertTrue(store.hasActiveEphemeralChat(in: conversations))

        // Open ephemeral Geo-DM covers too.
        let geoDMPeer = PeerID(nostr_: String(repeating: "ab", count: 32))
        XCTAssertTrue(geoDMPeer.isGeoDM)
        store.setTimer(.ephemeral, for: geoDMPeer)
        conversations.setSelectedPrivatePeer(geoDMPeer)
        XCTAssertTrue(store.hasActiveEphemeralChat(in: conversations))

        // Closing empty ephemeral chats turns the cover predicate back off.
        conversations.setSelectedPrivatePeer(nil)
        XCTAssertFalse(store.hasActiveEphemeralChat(in: conversations))

        // An ephemeral chat holding in-memory messages (shown in the Chats inbox)
        // still keeps the cover active even after closing the chat sheet.
        conversations.append(
            BitchatMessage(id: "ephem-1", sender: "alice", content: "burn after reading", timestamp: Date(), isRelay: false, isPrivate: true),
            to: .directPeer(dmPeer)
        )
        XCTAssertTrue(store.hasActiveEphemeralChat(in: conversations))

        // Removing the ephemeral conversation clears the active-surface flag.
        conversations.removeConversation(.directPeer(dmPeer))
        XCTAssertFalse(store.hasActiveEphemeralChat(in: conversations))
    }

    func test_hasActiveEphemeralChat_failsClosedWhileTimersLoad() async {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let alice = PeerID(str: "aaaaaaaaaaaaaaaa")
        let writer = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        writer.setTimer(.ephemeral, for: alice)
        writer.save(from: ConversationStore(), nostrKeyMapping: [:], synchronous: true)

        // Hold the cold-launch read. Until it finishes, every timer reads `.off`.
        let readGate = DispatchSemaphore(value: 0)
        let reader = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true },
            readData: { url in
                readGate.wait()
                return try Data(contentsOf: url)
            }
        )
        let conversations = ConversationStore()
        conversations.setSelectedPrivatePeer(alice)
        let loaded = expectation(description: "loadAsync restores timers")
        reader.loadAsync { _ in loaded.fulfill() }

        XCTAssertEqual(reader.timer(for: alice), .off)
        XCTAssertTrue(reader.hasActiveEphemeralChat(in: conversations))
        // The inbox is covered too: a live message can arrive before the timers load.
        conversations.setSelectedPrivatePeer(nil)
        XCTAssertTrue(reader.hasActiveEphemeralChat(in: conversations))

        readGate.signal()
        await fulfillment(of: [loaded], timeout: TestConstants.settleTimeout)

        // Timers are known now, so only a RAM-only chat keeps the cover.
        XCTAssertEqual(reader.timer(for: alice), .ephemeral)
        XCTAssertFalse(reader.hasActiveEphemeralChat(in: conversations))
        conversations.setSelectedPrivatePeer(alice)
        XCTAssertTrue(reader.hasActiveEphemeralChat(in: conversations))
    }

    func test_hasActiveRAMOnlyConversation_failsClosedWhileLoadingAndCoversAliases() async {
        let keychain = MockKeychain()
        let fileURL = makeTempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let ephemeralNoiseKey = Data(repeating: 0xEE, count: 32)
        let ephemeralStablePeer = PeerID(hexData: ephemeralNoiseKey)
        let ephemeralShortPeer = ephemeralStablePeer.toShort()
        let unrelatedPeer = PeerID(str: "1111111111111111")

        let writer = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        writer.setTimer(.ephemeral, for: ephemeralStablePeer)
        writer.save(from: ConversationStore(), nostrKeyMapping: [:], synchronous: true)

        let readGate = DispatchSemaphore(value: 0)
        defer { readGate.signal() }
        let pauseFirstRead = OSAllocatedUnfairLock(initialState: true)
        let fileLocked = OSAllocatedUnfairLock(initialState: true)
        let reader = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true },
            readData: { url in
                let shouldPause = pauseFirstRead.withLock { flag -> Bool in
                    guard flag else { return false }
                    flag = false
                    return true
                }
                if shouldPause {
                    readGate.wait()
                }
                if fileLocked.withLock({ $0 }) {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
                }
                return try Data(contentsOf: url)
            }
        )
        // `ChatViewModel.init` launches the initial async history restore on `reader`.
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: SecureIdentityStateManager(keychain),
            transport: MockTransport(),
            encryptedHistoryStore: reader
        )
        vm.conversations.setSelectedPrivatePeer(unrelatedPeer)

        // Fails closed while the cold-launch async load is in flight.
        XCTAssertTrue(reader.hasPendingTimerLoad)
        XCTAssertTrue(vm.hasActiveRAMOnlyConversation())

        readGate.signal()
        let becameUnavailable = await TestHelpers.waitUntil(
            { reader.isLoadUnavailable },
            timeout: TestConstants.settleTimeout
        )
        XCTAssertTrue(becameUnavailable)

        // Remains fail-closed while protected data is unavailable.
        XCTAssertTrue(reader.isLoadUnavailable)
        XCTAssertTrue(reader.hasPendingTimerLoad)
        XCTAssertTrue(vm.hasActiveRAMOnlyConversation())

        let recoveryDone = expectation(description: "unlock recovery completes")
        reader.onProtectedDataRecovery = { _, _ in recoveryDone.fulfill() }
        fileLocked.withLock { $0 = false }
        reader.retryLoadAfterProtectedDataAvailable()
        await fulfillment(of: [recoveryDone], timeout: TestConstants.settleTimeout)

        XCTAssertFalse(reader.hasPendingTimerLoad)
        XCTAssertFalse(vm.hasActiveRAMOnlyConversation())

        // Short 16-hex alias resolves the 64-hex Noise-key `.ephemeral` timer for both open and in-memory chats.
        vm.conversations.setSelectedPrivatePeer(ephemeralShortPeer)
        XCTAssertTrue(vm.hasActiveRAMOnlyConversation())
        vm.conversations.setSelectedPrivatePeer(nil)
        XCTAssertFalse(vm.hasActiveRAMOnlyConversation())

        vm.conversations.append(
            BitchatMessage(
                id: "ephem-alias-msg",
                sender: "alice",
                content: "ephemeral alias message",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: ephemeralShortPeer
            ),
            to: .directPeer(ephemeralShortPeer)
        )
        XCTAssertTrue(vm.hasActiveRAMOnlyConversation())
    }
}

final class FriendInviteTests: XCTestCase {
    private func sampleInvite(
        nickname: String = "alice",
        noiseByte: UInt8 = 0x11,
        signingByte: UInt8 = 0x22
    ) throws -> (invite: FriendInvite, identity: NostrIdentity) {
        let noiseKey = Data(repeating: noiseByte, count: 32)
        let signingKey = Data(repeating: signingByte, count: 32)
        let identity = try NostrIdentity.generate()
        let invite = try XCTUnwrap(
            FriendInvite.makeSigned(
                nickname: nickname,
                noisePublicKey: noiseKey,
                signingPublicKey: signingKey,
                nostrIdentity: identity
            )
        )
        return (invite, identity)
    }

    func test_universalAndDeepLinkRoundTrip() throws {
        let (invite, _) = try sampleInvite(nickname: "alice & bob #1 = best")
        let universal = try XCTUnwrap(invite.universalURL)
        let legacyQueryUniversal = try XCTUnwrap(invite.universalURL(useFragment: false))
        let deep = try XCTUnwrap(invite.deepLinkURL)
        let qr = try XCTUnwrap(invite.qrCodeURL)

        // Default Universal Link places all parameters strictly in the client-only `#` fragment and round-trips.
        let universalComponents = try XCTUnwrap(URLComponents(url: universal, resolvingAgainstBaseURL: false))
        let encodedFragment = try XCTUnwrap(universalComponents.percentEncodedFragment)
        XCTAssertEqual(universal.scheme, "https")
        XCTAssertEqual(universal.host, "bitchat.free")
        XCTAssertEqual(universal.path, "/invite")
        XCTAssertNil(universal.query)
        XCTAssertNil(universalComponents.percentEncodedQuery)
        XCTAssertNotNil(universal.fragment)
        XCTAssertTrue(universal.absoluteString.hasPrefix("https://bitchat.free/invite#"))
        XCTAssertFalse(universal.absoluteString.contains("?"))
        XCTAssertTrue(encodedFragment.contains("k=\(Base64URLCoding.encode(invite.noisePublicKey))"))
        XCTAssertTrue(encodedFragment.contains("s=\(Base64URLCoding.encode(invite.signingPublicKey))"))
        XCTAssertTrue(encodedFragment.contains("p=\(invite.nostrNpub)"))
        XCTAssertTrue(encodedFragment.contains("b=\(Base64URLCoding.encode(invite.bindingSignature))"))
        XCTAssertEqual(FriendInvite.parse(url: universal), invite)
        XCTAssertEqual(FriendInvite.parse(from: "Add me: \(universal.absoluteString)"), invite)

        // Legacy `?` query helper still parses for backward compatibility with older clients.
        XCTAssertEqual(legacyQueryUniversal.scheme, "https")
        XCTAssertEqual(legacyQueryUniversal.host, "bitchat.free")
        XCTAssertEqual(legacyQueryUniversal.path, "/invite")
        XCTAssertNotNil(legacyQueryUniversal.query)
        XCTAssertNil(legacyQueryUniversal.fragment)
        XCTAssertTrue(legacyQueryUniversal.absoluteString.hasPrefix("https://bitchat.free/invite?"))
        XCTAssertEqual(FriendInvite.parse(url: legacyQueryUniversal), invite)

        XCTAssertEqual(deep.scheme, "bitchat")
        XCTAssertEqual(qr, deep, "In-person QR payload should prefer offline bitchat:// deep link")
        XCTAssertEqual(FriendInvite.parse(url: deep), invite)
    }

    func test_parseExtractsInviteFromFullShareMessageUsingDirectDeepLink() throws {
        let (invite, _) = try sampleInvite(nickname: "bob")
        XCTAssertTrue(invite.sharePayloadText.contains("https://bitchat.free/invite#"))
        XCTAssertFalse(invite.sharePayloadText.contains("https://bitchat.free/invite?"))
        let parsed = FriendInvite.parse(from: invite.sharePayloadText)
        XCTAssertEqual(parsed, invite)
    }

    func test_parseAcceptsFragmentAndQueryUniversalLinksAndRejectsCleartextHTTP() throws {
        let (invite, _) = try sampleInvite(nickname: "carol")
        let fragmentUniversal = try XCTUnwrap(invite.universalURL)
        XCTAssertNil(fragmentUniversal.query)
        XCTAssertNotNil(fragmentUniversal.fragment)
        let fragmentPayload = try XCTUnwrap(
            URLComponents(url: fragmentUniversal, resolvingAgainstBaseURL: false)?.percentEncodedFragment
        )

        // Both fragment (`#`) and legacy query (`?`) formats parse across apex and www hosts.
        let legacyQueryUniversal = try XCTUnwrap(invite.universalURL(useFragment: false))
        let fragmentWWWURL = try XCTUnwrap(URL(string: "https://www.bitchat.free/invite#\(fragmentPayload)"))
        let queryURL = try XCTUnwrap(URL(string: "https://bitchat.free/invite?\(fragmentPayload)"))
        let queryWWWURL = try XCTUnwrap(URL(string: "https://www.bitchat.free/invite?\(fragmentPayload)"))
        let queryWithSectionAnchor = try XCTUnwrap(URL(string: "https://bitchat.free/invite?\(fragmentPayload)#top"))
        XCTAssertEqual(FriendInvite.parse(url: fragmentUniversal), invite)
        XCTAssertEqual(FriendInvite.parse(url: legacyQueryUniversal), invite)
        XCTAssertEqual(FriendInvite.parse(url: fragmentWWWURL), invite)
        XCTAssertEqual(FriendInvite.parse(url: queryURL), invite)
        XCTAssertEqual(FriendInvite.parse(url: queryWWWURL), invite)
        XCTAssertEqual(FriendInvite.parse(url: queryWithSectionAnchor), invite)
        // An anchor with `key=value` after `#` must not hide the `?` invite.
        for anchor in ["source=message", ":~:text=hello", "n=Eve", "_=_"] {
            let anchored = try XCTUnwrap(URL(string: "https://bitchat.free/invite?\(fragmentPayload)#\(anchor)"))
            XCTAssertEqual(FriendInvite.parse(url: anchored), invite, "anchor \(anchor)")
        }

        // Fragment parameters take precedence over conflicting query parameters.
        let fragmentOverQueryURL = try XCTUnwrap(URL(string: "https://bitchat.free/invite?v=99&k=bad#\(fragmentPayload)"))
        XCTAssertEqual(FriendInvite.parse(url: fragmentOverQueryURL), invite)

        // Cleartext http:// Universal Links must be rejected (both fragment and query forms).
        let httpFragmentURL = try XCTUnwrap(URL(string: "http://bitchat.free/invite#\(fragmentPayload)"))
        let httpQueryURL = try XCTUnwrap(URL(string: "http://bitchat.free/invite?\(fragmentPayload)"))
        let httpWWWURL = try XCTUnwrap(URL(string: "http://www.bitchat.free/invite#\(fragmentPayload)"))
        XCTAssertNil(FriendInvite.parse(url: httpFragmentURL))
        XCTAssertNil(FriendInvite.parse(url: httpQueryURL))
        XCTAssertNil(FriendInvite.parse(url: httpWWWURL))
    }

    func test_parseRejectsRecombinedVictimNpubAndUnsignedInvites() throws {
        let (attacker, _) = try sampleInvite(nickname: "mallory", noiseByte: 0xAA, signingByte: 0xBB)
        let victimIdentity = try NostrIdentity.generate()

        // Swapping `p` to a victim's npub while keeping attacker's k/s/b must be rejected.
        var components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(attacker.deepLinkURL), resolvingAgainstBaseURL: false))
        components.queryItems = components.queryItems?.map { item in
            item.name == "p" ? URLQueryItem(name: "p", value: victimIdentity.npub) : item
        }
        let forgedURL = try XCTUnwrap(components.url)
        XCTAssertNil(FriendInvite.parse(url: forgedURL))

        // Removing the binding signature `b` must also be rejected.
        components.queryItems = components.queryItems?.filter { $0.name != "b" }
        let unsignedURL = try XCTUnwrap(components.url)
        XCTAssertNil(FriendInvite.parse(url: unsignedURL))
    }

    func test_favoriteAcceptancePayloadVerifiesSenderBinding() throws {
        let (bob, bobIdentity) = try sampleInvite(nickname: "bob")
        let otherIdentity = try NostrIdentity.generate()
        let payload = bob.favoriteAcceptancePayload()

        // Legacy 1.x parser sees [FAVORITED] in parts[0] and npub in parts[1].
        let parts = payload.split(separator: ":")
        XCTAssertEqual(parts[0], "[FAVORITED]")
        XCTAssertEqual(String(parts[1]), bobIdentity.npub)

        // Valid when NIP-17 sender pubkey matches the embedded npub.
        let parsed = FriendInvite.parseFavoriteAcceptancePayload(
            payload,
            expectedSenderPubkeyHex: bobIdentity.publicKeyHex,
            nickname: "bob"
        )
        XCTAssertEqual(parsed, bob)

        // Rejected when a different NIP-17 sender relays Bob's payload.
        XCTAssertNil(
            FriendInvite.parseFavoriteAcceptancePayload(
                payload,
                expectedSenderPubkeyHex: otherIdentity.publicKeyHex,
                nickname: "bob"
            )
        )
    }

    func test_parseRejectsMalformedKeysAndWrongHost() {
        XCTAssertNil(FriendInvite.parse(from: "https://example.com/invite?v=1&k=abc&s=def&p=npub1invalid"))
        XCTAssertNil(FriendInvite.parse(from: "https://bitchat.free/invite?v=99&k=abc&s=def&p=npub1invalid"))
        XCTAssertNil(FriendInvite.parse(from: "not a link at all"))
    }
}

@MainActor
final class HybridGroupDeliveryTests: XCTestCase {
    private final class MockHybridGroupContext: ChatGroupContext {
        var nickname = "creator"
        var myPeerID = PeerID(str: "1111111111111111")
        var selectedPrivateChatPeer: PeerID?
        var isAppActive = true
        let groupStore: GroupStore

        let mySigningPrivateKey = Curve25519.Signing.PrivateKey()
        var myFingerprint = Data(repeating: 0xAA, count: 32).sha256Fingerprint()

        var identitiesByPeer: [PeerID: (fingerprint: String, signingKey: Data)] = [:]
        var nicknamesByPeer: [PeerID: String] = [:]
        var connectedPeers = Set<PeerID>()
        var nostrPeerByFingerprint: [String: PeerID] = [:]

        var bleInvites: [(Data, PeerID)] = []
        var nostrInvites: [(Data, PeerID)] = []
        var bleGroupBroadcasts: [Data] = []
        var nostrGroupMessages: [(Data, PeerID)] = []
        var nostrDirectPubkeyGroupMessages: [(Data, String)] = []
        var nostrPubkeyByFingerprint: [String: String] = [:]
        var ownNostrPubkeyHex: String?
        var conversations = ConversationStore()

        init(groupStore: GroupStore) {
            self.groupStore = groupStore
        }

        func myNoiseFingerprint() -> String { myFingerprint }
        func mySigningPublicKey() -> Data { mySigningPrivateKey.publicKey.rawRepresentation }
        func signWithNoiseKey(_ data: Data) -> Data? { try? mySigningPrivateKey.signature(for: data) }
        func getPeerIDForNickname(_ nickname: String) -> PeerID? {
            nicknamesByPeer.first(where: { $0.value == nickname })?.key
        }
        func isPeerConnected(_ peerID: PeerID) -> Bool { connectedPeers.contains(peerID) }
        func peerNickname(for peerID: PeerID) -> String? { nicknamesByPeer[peerID] }
        func meshFingerprint(for peerID: PeerID) -> String? { identitiesByPeer[peerID]?.fingerprint }
        func cryptoIdentity(for peerID: PeerID) -> (fingerprint: String, signingKey: Data)? { identitiesByPeer[peerID] }
        func connectedPeerID(forFingerprint fingerprint: String) -> PeerID? {
            identitiesByPeer.first(where: { $0.value.fingerprint == fingerprint && connectedPeers.contains($0.key) })?.key
        }
        func nostrReachablePeerID(forFingerprint fingerprint: String) -> PeerID? {
            nostrPeerByFingerprint[fingerprint]
        }
        func myNostrPubkeyHex() -> String? { ownNostrPubkeyHex }
        func nostrPubkeyHex(forFingerprint fingerprint: String) -> String? {
            nostrPubkeyByFingerprint[fingerprint]
        }
        func isFingerprintBlocked(_ fingerprint: String) -> Bool { false }
        func sendGroupInvitePayload(_ payload: Data, to peerID: PeerID) { bleInvites.append((payload, peerID)) }
        func sendGroupKeyUpdatePayload(_ payload: Data, to peerID: PeerID) {}
        func broadcastGroupMessagePayload(_ payload: Data) { bleGroupBroadcasts.append(payload) }
        func sendGroupStateViaNostrConfirmed(
            _ payload: Data,
            kind: GroupStore.PendingKeyDelivery.Kind,
            to member: GroupMember,
            completion: @escaping @MainActor @Sendable (Bool) -> Void
        ) {
            if kind == .invite, let peerID = nostrPeerByFingerprint[member.fingerprint] {
                nostrInvites.append((payload, peerID))
            }
            completion(true)
        }
        func sendGroupKeyUpdateViaNostr(_ payload: Data, to peerID: PeerID) {}
        func sendGroupMessageViaNostr(_ payload: Data, to peerID: PeerID) { nostrGroupMessages.append((payload, peerID)) }
        func sendGroupMessageViaNostr(_ payload: Data, toPubkeyHex pubkeyHex: String) {
            nostrDirectPubkeyGroupMessages.append((payload, pubkeyHex))
        }

        @discardableResult
        func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool {
            conversations.append(message, to: .directPeer(peerID))
        }
        func markPrivateChatUnread(_ peerID: PeerID) { conversations.markUnread(.directPeer(peerID)) }
        func cancelOutgoingMediaSends(forPeerID peerID: PeerID) {}
        func removePrivateChat(_ peerID: PeerID) { conversations.removeConversation(.directPeer(peerID)) }
        func startPrivateChat(with peerID: PeerID) { selectedPrivateChatPeer = peerID }
        func endPrivateChat() { selectedPrivateChatPeer = nil }
        func addSystemMessage(_ content: String) {}
        func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID) {}
        func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID) {}
    }

    func test_inviteAndSendGroupMessageViaNostrForRemoteFriend() throws {
        let keychain = MockKeychain()
        let groupStore = GroupStore(keychain: keychain, persistsToDisk: false)
        let context = MockHybridGroupContext(groupStore: groupStore)
        let coordinator = ChatGroupCoordinator(context: context)

        let remoteNoiseKey = Data(repeating: 0x55, count: 32)
        let remotePeerID = PeerID(hexData: remoteNoiseKey)
        let remoteFingerprint = remoteNoiseKey.sha256Fingerprint()
        let remoteSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation

        // Remote friend is NOT connected over BLE — only reachable via Nostr
        context.identitiesByPeer[remotePeerID] = (remoteFingerprint, remoteSigningKey)
        context.nicknamesByPeer[remotePeerID] = "remote_bob"
        context.nostrPeerByFingerprint[remoteFingerprint] = remotePeerID

        let result = coordinator.createGroup(named: "Weekend Crew", initialMemberPeerIDs: [remotePeerID])
        if case .error(let msg) = result {
            XCTFail("Expected group creation to succeed, got error: \(msg)")
        }

        XCTAssertEqual(context.bleInvites.count, 0)
        XCTAssertEqual(context.nostrInvites.count, 1)
        XCTAssertEqual(context.nostrInvites.first?.1, remotePeerID)

        let group = try XCTUnwrap(groupStore.groups.first)
        XCTAssertEqual(group.members.count, 2)

        coordinator.sendGroupMessage("See everyone at 6!", to: group.peerID)
        XCTAssertEqual(context.bleGroupBroadcasts.count, 1)
        XCTAssertEqual(context.nostrGroupMessages.count, 1)
        XCTAssertEqual(context.nostrGroupMessages.first?.1, remotePeerID)
    }

    func test_groupStateDistributesMemberNostrRoutingAndDeliversWithoutDirectFavorites() throws {
        let keychain = MockKeychain()
        let groupStore = GroupStore(keychain: keychain, persistsToDisk: false)
        let context = MockHybridGroupContext(groupStore: groupStore)
        let coordinator = ChatGroupCoordinator(context: context)

        let alicePubkeyHex = Data(repeating: 0xA1, count: 32).hexEncodedString()
        let bobPubkeyHex = Data(repeating: 0xB2, count: 32).hexEncodedString()
        let creatorPubkeyHex = Data(repeating: 0xC3, count: 32).hexEncodedString()
        context.ownNostrPubkeyHex = creatorPubkeyHex

        let aliceNoiseKey = Data(repeating: 0x51, count: 32)
        let alicePeerID = PeerID(hexData: aliceNoiseKey)
        let aliceFp = aliceNoiseKey.sha256Fingerprint()
        let aliceSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        context.identitiesByPeer[alicePeerID] = (aliceFp, aliceSigningKey)
        context.nicknamesByPeer[alicePeerID] = "alice"
        context.nostrPeerByFingerprint[aliceFp] = alicePeerID
        context.nostrPubkeyByFingerprint[aliceFp] = alicePubkeyHex

        let bobNoiseKey = Data(repeating: 0x52, count: 32)
        let bobPeerID = PeerID(hexData: bobNoiseKey)
        let bobFp = bobNoiseKey.sha256Fingerprint()
        let bobSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        context.identitiesByPeer[bobPeerID] = (bobFp, bobSigningKey)
        context.nicknamesByPeer[bobPeerID] = "bob"
        context.nostrPeerByFingerprint[bobFp] = bobPeerID
        context.nostrPubkeyByFingerprint[bobFp] = bobPubkeyHex

        _ = coordinator.createGroup(named: "Trio", initialMemberPeerIDs: [alicePeerID, bobPeerID])
        let lastInviteBytes = try XCTUnwrap(context.nostrInvites.last?.0)
        let decodedState = try XCTUnwrap(GroupStatePayload.decode(lastInviteBytes))
        XCTAssertTrue(decodedState.verifyCreatorSignature())
        XCTAssertEqual(decodedState.members.first(where: { $0.fingerprint == aliceFp })?.nostrPubkeyHex, alicePubkeyHex)
        XCTAssertEqual(decodedState.members.first(where: { $0.fingerprint == bobFp })?.nostrPubkeyHex, bobPubkeyHex)
        XCTAssertEqual(decodedState.members.first(where: { $0.fingerprint == context.myFingerprint })?.nostrPubkeyHex, creatorPubkeyHex)

        // Simulate Alice's device: Alice has NO local favorite for Bob, only the
        // creator-distributed group state. Sending a group message must still
        // fan out to Bob and the creator via their roster nostrPubkeyHex, while
        // skipping Alice herself.
        let aliceStore = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        XCTAssertTrue(aliceStore.upsert(decodedState.asGroup, key: decodedState.key))
        let aliceContext = MockHybridGroupContext(groupStore: aliceStore)
        aliceContext.myFingerprint = aliceFp
        let aliceCoordinator = ChatGroupCoordinator(context: aliceContext)
        aliceCoordinator.sendGroupMessage("Hey Bob!", to: decodedState.asGroup.peerID)

        let deliveredHexes = Set(aliceContext.nostrDirectPubkeyGroupMessages.map(\.1))
        XCTAssertEqual(deliveredHexes, Set([bobPubkeyHex, creatorPubkeyHex]))
    }

    func test_nostrEmbeddedGroupStateAndMessagePacketsDecodeCleanly() throws {
        let recipient = PeerID(hexData: Data(repeating: 0x44, count: 32))
        let sender = PeerID(str: "0102030405060708")
        let samplePayload = Data([0xDE, 0xAD, 0xBE, 0xEF])

        let encodedState = try XCTUnwrap(
            NostrEmbeddedBitChat.encodeGroupStateForNostr(
                type: .groupInvite,
                payload: samplePayload,
                recipientPeerID: recipient,
                senderPeerID: sender
            )
        )
        XCTAssertTrue(encodedState.hasPrefix("bitchat1:"))
        let stateBytes = try XCTUnwrap(Base64URLCoding.decode(String(encodedState.dropFirst("bitchat1:".count))))
        let statePacket = try XCTUnwrap(BitchatPacket.from(stateBytes))
        XCTAssertEqual(statePacket.type, MessageType.noiseEncrypted.rawValue)
        let decodedNoise = try XCTUnwrap(NoisePayload.decode(statePacket.payload))
        XCTAssertEqual(decodedNoise.type, .groupInvite)
        XCTAssertEqual(decodedNoise.data, samplePayload)

        let encodedMsg = try XCTUnwrap(
            NostrEmbeddedBitChat.encodeGroupMessageForNostr(
                payload: samplePayload,
                recipientPeerID: recipient,
                senderPeerID: sender
            )
        )
        XCTAssertTrue(encodedMsg.hasPrefix("bitchat1:"))
        let msgBytes = try XCTUnwrap(Base64URLCoding.decode(String(encodedMsg.dropFirst("bitchat1:".count))))
        let msgPacket = try XCTUnwrap(BitchatPacket.from(msgBytes))
        XCTAssertEqual(msgPacket.type, MessageType.groupMessage.rawValue)
        XCTAssertEqual(msgPacket.payload, samplePayload)
    }
}

final class PlaceTitleResolutionTests: XCTestCase {
    func test_popularRegionUsesExplicitTitleInsteadOfLocalGPSRegionName() {
        let localUS = GeohashChannel(level: .region, geohash: "dr")
        let italy = GeohashChannel(level: .region, geohash: "sr")

        let title = LocationChannelsModel.resolveDisplayTitle(
            for: italy,
            availableChannels: [localUS],
            locationNames: [.region: "United States"],
            bookmarkNames: [:],
            explicitTitle: "Italy"
        )

        XCTAssertEqual(title, "Italy")
    }

    func test_remoteChannelWithoutExplicitTitleNeverLeaksLocalGPSRegionName() {
        let localUS = GeohashChannel(level: .region, geohash: "dr")
        let italy = GeohashChannel(level: .region, geohash: "sr")

        let fallbackTitle = LocationChannelsModel.resolveDisplayTitle(
            for: italy,
            availableChannels: [localUS],
            locationNames: [.region: "United States"],
            bookmarkNames: [:],
            explicitTitle: nil
        )
        XCTAssertEqual(fallbackTitle, "#sr")

        let bookmarkedTitle = LocationChannelsModel.resolveDisplayTitle(
            for: italy,
            availableChannels: [localUS],
            locationNames: [.region: "United States"],
            bookmarkNames: ["sr": "Italy"],
            explicitTitle: nil
        )
        XCTAssertEqual(bookmarkedTitle, "Italy")
    }

    func test_localChannelUsesLocalGPSLocationName() {
        let localUS = GeohashChannel(level: .region, geohash: "dr")

        let title = LocationChannelsModel.resolveDisplayTitle(
            for: localUS,
            availableChannels: [localUS],
            locationNames: [.region: "United States"],
            bookmarkNames: [:],
            explicitTitle: nil
        )
        XCTAssertEqual(title, "United States")
    }
}

final class AppRootTabPersistenceTests: XCTestCase {
    func test_persistsAndRestoresLastSelectedTab() {
        let suiteName = "AppRootTabPersistenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(AppRootTab.persisted(in: defaults), .chats)

        AppRootTab.persist(.places, in: defaults)
        XCTAssertEqual(AppRootTab.persisted(in: defaults), .places)

        AppRootTab.persist(.nearby, in: defaults)
        XCTAssertEqual(AppRootTab.persisted(in: defaults), .nearby)

        AppRootTab.persist(.settings, in: defaults)
        XCTAssertEqual(AppRootTab.persisted(in: defaults), .settings)
    }
}

final class InboxPinnedChatsTests: XCTestCase {
    func test_toggleUnpinAndClearPersistAcrossReads() {
        let suiteName = "InboxPinnedChatsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(InboxPinnedChats.isPinned("chat-a", in: defaults))
        XCTAssertTrue(InboxPinnedChats.toggle("chat-a", in: defaults))
        XCTAssertTrue(InboxPinnedChats.isPinned("chat-a", in: defaults))

        XCTAssertTrue(InboxPinnedChats.toggle("chat-b", in: defaults))
        XCTAssertEqual(InboxPinnedChats.pinnedKeys(in: defaults), Set(["chat-a", "chat-b"]))

        XCTAssertFalse(InboxPinnedChats.toggle("chat-a", in: defaults))
        XCTAssertFalse(InboxPinnedChats.isPinned("chat-a", in: defaults))

        InboxPinnedChats.unpin("chat-b", in: defaults)
        XCTAssertTrue(InboxPinnedChats.pinnedKeys(in: defaults).isEmpty)

        InboxPinnedChats.toggle("chat-c", in: defaults)
        InboxPinnedChats.clear(in: defaults)
        XCTAssertTrue(InboxPinnedChats.pinnedKeys(in: defaults).isEmpty)
    }

    func test_mutedChatsToggleUnmuteAndClear() {
        let suiteName = "InboxMutedChatsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(InboxMutedChats.isMuted("chat-a", in: defaults))
        XCTAssertTrue(InboxMutedChats.toggle("chat-a", in: defaults))
        XCTAssertTrue(InboxMutedChats.isMuted("chat-a", in: defaults))

        XCTAssertFalse(InboxMutedChats.toggle("chat-a", in: defaults))
        XCTAssertFalse(InboxMutedChats.isMuted("chat-a", in: defaults))

        InboxMutedChats.toggle("chat-b", in: defaults)
        InboxMutedChats.unmute("chat-b", in: defaults)
        XCTAssertTrue(InboxMutedChats.mutedKeys(in: defaults).isEmpty)

        InboxMutedChats.toggle("chat-c", in: defaults)
        InboxMutedChats.clear(in: defaults)
        XCTAssertTrue(InboxMutedChats.mutedKeys(in: defaults).isEmpty)
    }

    func test_onboardingStatePersistsCompletionAndSuppressesInTests() {
        let suiteName = "OnboardingStateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(OnboardingState.shouldPresent(in: defaults, isRunningTests: true))
        XCTAssertTrue(OnboardingState.shouldPresent(in: defaults, isRunningTests: false))

        OnboardingState.markCompleted(in: defaults)
        XCTAssertFalse(OnboardingState.shouldPresent(in: defaults, isRunningTests: false))

        OnboardingState.reset(in: defaults)
        XCTAssertTrue(OnboardingState.shouldPresent(in: defaults, isRunningTests: false))
    }

    func test_stealthModeEnforcesHiddenNotificationPreviews() {
        let suiteName = "StealthNotificationPrivacyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        NotificationPrivacySettings.setHideMessagePreviews(false, in: defaults)
        XCTAssertFalse(NotificationPrivacySettings.hideMessagePreviews(in: defaults))

        PrivacyModeSettings.setMode(.stealth, in: defaults)
        XCTAssertTrue(NotificationPrivacySettings.hideMessagePreviews(in: defaults))

        PrivacyModeSettings.setMode(.everyday, in: defaults)
        XCTAssertFalse(NotificationPrivacySettings.hideMessagePreviews(in: defaults))
    }

    func test_quotedReplyRoundTripAndNestedSnippetStripping() {
        let original = MessageReplyTarget(
            messageID: "msg-12345678",
            sender: "alice",
            content: "Meet at the north gate at 5pm\nBring jackets"
        )
        let encoded = MessageInteractionCodec.encodeReply(to: original, body: "On my way!")
        XCTAssertEqual(encoded, "> @alice: Meet at the north gate at 5pm Bring jackets\nOn my way!")

        let parsed = MessageInteractionCodec.parseReply(from: encoded)
        XCTAssertEqual(parsed?.quotedSender, "alice")
        XCTAssertEqual(parsed?.quotedSnippet, "Meet at the north gate at 5pm Bring jackets")
        XCTAssertEqual(parsed?.body, "On my way!")

        // Replying to a reply quotes only the inner body, not nested `>` lines.
        let nested = MessageReplyTarget(messageID: "msg-2", sender: "bob", content: encoded)
        XCTAssertEqual(nested.snippet, "On my way!")
    }

    func test_reactionAggregationToggleAndOrphanSuppression() {
        let alice = PeerID(str: "1111111111111111")
        let bob = PeerID(str: "2222222222222222")
        let target = BitchatMessage(
            id: "abcd1234-full-id",
            sender: "alice",
            content: "Dinner at 7?",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: alice
        )
        let bobThumbs = BitchatMessage(
            id: "r1",
            sender: "bob",
            content: MessageInteractionCodec.encodeReaction(emoji: "👍", toMessageID: target.id),
            timestamp: Date().addingTimeInterval(1),
            isRelay: false,
            isPrivate: true,
            senderPeerID: bob
        )
        let myThumbs = BitchatMessage(
            id: "r2",
            sender: "me",
            content: MessageInteractionCodec.encodeReaction(emoji: "👍", toMessageID: target.id),
            timestamp: Date().addingTimeInterval(2),
            isRelay: false,
            isPrivate: true,
            senderPeerID: alice
        )
        let myHeartAdd = BitchatMessage(
            id: "r3",
            sender: "me",
            content: MessageInteractionCodec.encodeReaction(emoji: "❤️", toMessageID: target.id),
            timestamp: Date().addingTimeInterval(3),
            isRelay: false,
            isPrivate: true,
            senderPeerID: alice
        )
        let myHeartRemove = BitchatMessage(
            id: "r4",
            sender: "me",
            content: MessageInteractionCodec.encodeReaction(emoji: "❤️", toMessageID: target.id),
            timestamp: Date().addingTimeInterval(4),
            isRelay: false,
            isPrivate: true,
            senderPeerID: alice
        )
        let orphan = BitchatMessage(
            id: "r5",
            sender: "bob",
            content: "[react:deadbeef:🔥]",
            timestamp: Date().addingTimeInterval(5),
            isRelay: false,
            isPrivate: true,
            senderPeerID: bob
        )

        let summary = MessageInteractionCodec.aggregateReactions(
            in: [target, bobThumbs, myThumbs, myHeartAdd, myHeartRemove, orphan],
            isCurrentUser: { $0.sender == "me" }
        )

        XCTAssertEqual(summary.consumedControlMessageIDs, Set(["r1", "r2", "r3", "r4", "r5"]))
        XCTAssertEqual(summary.reactionsByMessageID[target.id], [
            AggregatedReaction(emoji: "👍", count: 2, includesCurrentUser: true)
        ])
    }

    func test_inChatSearchSkipsSystemAndReactionControlMessages() {
        let m1 = BitchatMessage(id: "m1", sender: "alice", content: "Coffee at Blue Bottle", timestamp: Date(), isRelay: false, isPrivate: true)
        let sys = BitchatMessage(id: "sys", sender: "system", content: "Coffee system line", timestamp: Date(), isRelay: false, isPrivate: false)
        let react = BitchatMessage(id: "r1", sender: "bob", content: "[react:m1:☕️]", timestamp: Date(), isRelay: false, isPrivate: true)
        let m2 = BitchatMessage(
            id: "m2",
            sender: "bob",
            content: "> @alice: Coffee at Blue Bottle\nSounds great!",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true
        )

        XCTAssertEqual(MessageInteractionCodec.matchingMessageIDs(in: [m1, sys, react, m2], query: "coffee"), ["m1"])
        XCTAssertEqual(MessageInteractionCodec.matchingMessageIDs(in: [m1, sys, react, m2], query: "sounds"), ["m2"])
        XCTAssertEqual(MessageInteractionCodec.matchingMessageIDs(in: [m1, sys, react, m2], query: "alice"), ["m1"])
    }

    @MainActor
    func test_publicChatModelTracksUnreadMeshMessagesAndClearsOnViewing() {
        let store = ConversationStore()
        let myID = PeerID(str: "0000111122223333")
        let aliceID = PeerID(str: "aaaabbbbccccdddd")
        let model = PublicChatModel(conversations: store, myPeerIDProvider: { myID })
        model.setViewingNearbyMesh(false)

        // System lines, own messages, and reactions do not bump unread count.
        store.append(
            BitchatMessage(id: "sys1", sender: "system", content: "joined", timestamp: Date(), isRelay: false, isPrivate: false),
            to: .mesh
        )
        store.append(
            BitchatMessage(id: "mine1", sender: "me", content: "hello", timestamp: Date(), isRelay: false, isPrivate: false, senderPeerID: myID),
            to: .mesh
        )
        store.append(
            BitchatMessage(id: "react1", sender: "alice", content: "[react:mine1:👍]", timestamp: Date(), isRelay: false, isPrivate: false, senderPeerID: aliceID),
            to: .mesh
        )
        XCTAssertEqual(model.unreadMeshMessageCount, 0)
        XCTAssertNil(model.latestUnreadMeshPreview)

        // Incoming peer message bumps unread count & captures preview.
        store.append(
            BitchatMessage(id: "peer1", sender: "alice", content: "Anyone around?", timestamp: Date(), isRelay: false, isPrivate: false, senderPeerID: aliceID),
            to: .mesh
        )
        XCTAssertEqual(model.unreadMeshMessageCount, 1)
        XCTAssertEqual(model.latestUnreadMeshPreview, PublicChatModel.UnreadMeshPreview(sender: "alice", text: "Anyone around?"))

        // Opening Nearby clears unread state and suppresses new increments while viewing.
        model.setViewingNearbyMesh(true)
        XCTAssertEqual(model.unreadMeshMessageCount, 0)
        XCTAssertNil(model.latestUnreadMeshPreview)

        store.append(
            BitchatMessage(id: "peer2", sender: "alice", content: "Still here", timestamp: Date(), isRelay: false, isPrivate: false, senderPeerID: aliceID),
            to: .mesh
        )
        XCTAssertEqual(model.unreadMeshMessageCount, 0)

        // Switching back away from Nearby and receiving a historical GossipSync replay
        // (e.g. from 2 hours ago) does not re-trigger the "New message in Nearby" banner.
        model.setViewingNearbyMesh(false)
        store.append(
            BitchatMessage(id: "stale1", sender: "alice", content: "Old mesh note", timestamp: Date().addingTimeInterval(-7200), isRelay: false, isPrivate: false, senderPeerID: aliceID),
            to: .mesh
        )
        XCTAssertEqual(model.unreadMeshMessageCount, 0)
        XCTAssertNil(model.latestUnreadMeshPreview)
    }

    func test_replyCodecSanitizesColonSpaceAndLeadingQuoteInSenderNickname() {
        let target = MessageReplyTarget(
            messageID: "m-colon",
            sender: "> alice: admin",
            content: "Original body: with colon"
        )
        let encoded = MessageInteractionCodec.encodeReply(to: target, body: "Got it!")
        let parsed = MessageInteractionCodec.parseReply(from: encoded)
        XCTAssertEqual(parsed?.quotedSender, "alice admin")
        XCTAssertEqual(parsed?.quotedSnippet, "Original body: with colon")
        XCTAssertEqual(parsed?.body, "Got it!")
    }

    func test_formattedPreviewCleansMediaRepliesAndReactions() {
        XCTAssertEqual(
            MessageInteractionCodec.formattedPreview(for: "[voice] 0D84B302-F93A-45D5-986A-CE9196C.m4a"),
            "Voice message"
        )
        XCTAssertEqual(
            MessageInteractionCodec.formattedPreview(for: "[voice] 0D84B302-F93A-45D5-986A-CE9196C.m4a", sender: "jack"),
            "jack: Voice message"
        )
        XCTAssertEqual(
            MessageInteractionCodec.formattedPreview(for: "[image] 12345678-ABCD.jpg"),
            "Photo"
        )
        XCTAssertEqual(
            MessageInteractionCodec.formattedPreview(for: "[image] 12345678-ABCD.jpg", sender: "jack"),
            "jack: Photo"
        )
        XCTAssertEqual(
            MessageInteractionCodec.formattedPreview(for: "[file] document.pdf"),
            "File"
        )
        XCTAssertEqual(
            MessageInteractionCodec.formattedPreview(for: "[react:7831339C:❤️]"),
            "Reacted ❤️"
        )
        XCTAssertEqual(
            MessageInteractionCodec.formattedPreview(for: "[react:7831339C:❤️]", sender: "jack"),
            "jack reacted ❤️"
        )
        XCTAssertEqual(
            MessageInteractionCodec.formattedPreview(for: "> @alice: hi\nOn my way", sender: "jack"),
            "jack: On my way"
        )
        XCTAssertEqual(
            MessageInteractionCodec.formattedPreview(for: "Alice joined", sender: "system"),
            "Alice joined"
        )

        // Reply targets for media messages quote clean labels rather than raw filenames.
        let voiceTarget = MessageReplyTarget(
            messageID: "v1",
            sender: "Lulose",
            content: "[voice] 0D84B302-F93A-45D5-986A-CE9196C.m4a"
        )
        XCTAssertEqual(voiceTarget.snippet, "Voice message")
    }

    func test_latestPreviewMessageSkipsToggledOffReactions() {
        let alice = PeerID(str: "1111111111111111")
        let bob = PeerID(str: "2222222222222222")
        let msg = BitchatMessage(
            id: "7831339C-1111-2222",
            sender: "alice",
            content: "See you soon",
            timestamp: Date(timeIntervalSince1970: 100),
            isRelay: false,
            isPrivate: true,
            senderPeerID: alice
        )
        let reactAdd = BitchatMessage(
            id: "r1",
            sender: "bob",
            content: "[react:7831339C:❤️]",
            timestamp: Date(timeIntervalSince1970: 101),
            isRelay: false,
            isPrivate: true,
            senderPeerID: bob
        )
        let reactRemove = BitchatMessage(
            id: "r2",
            sender: "bob",
            content: "[react:7831339C:❤️]",
            timestamp: Date(timeIntervalSince1970: 102),
            isRelay: false,
            isPrivate: true,
            senderPeerID: bob
        )
        let reactReadd = BitchatMessage(
            id: "r3",
            sender: "bob",
            content: "[react:7831339C:❤️]",
            timestamp: Date(timeIntervalSince1970: 103),
            isRelay: false,
            isPrivate: true,
            senderPeerID: bob
        )

        XCTAssertEqual(MessageInteractionCodec.latestPreviewMessage(in: [msg, reactAdd])?.id, "r1")
        XCTAssertEqual(MessageInteractionCodec.latestPreviewMessage(in: [msg, reactAdd, reactRemove])?.id, msg.id)
        XCTAssertEqual(MessageInteractionCodec.latestPreviewMessage(in: [msg, reactAdd, reactRemove, reactReadd])?.id, "r3")
    }

    func test_inChatSearchMatchesFriendlyMediaLabelsInsteadOfUUIDs() {
        let voice = BitchatMessage(
            id: "v1",
            sender: "Lulose",
            content: "[voice] 0D84B302-F93A-45D5-986A-CE9196C.m4a",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true
        )
        XCTAssertEqual(MessageInteractionCodec.matchingMessageIDs(in: [voice], query: "0D84B302"), [])
        XCTAssertEqual(MessageInteractionCodec.matchingMessageIDs(in: [voice], query: "voice"), ["v1"])
    }

    func test_inChatSearchMatchesReceivedFileNamesButNotStorageUUIDs() {
        // BLEIncomingFileStore stores a received file as "<uuid>_<name>".
        let stored = "[file] 6F9619FF-8B86-4011-B42D-00C04FC964FF_porch.pdf"
        func message(_ id: String, _ content: String) -> BitchatMessage {
            BitchatMessage(id: id, sender: "alice", content: content, timestamp: Date(), isRelay: false, isPrivate: true)
        }
        let messages = [
            message("plain", stored),
            message("quoted", "> @bob: see this\n" + stored),
            message("noUUID", "[file] porch-notes.txt")
        ]

        XCTAssertEqual(MessageInteractionCodec.matchingMessageIDs(in: messages, query: "porch"), ["plain", "quoted", "noUUID"])
        XCTAssertEqual(MessageInteractionCodec.matchingMessageIDs(in: messages, query: "PORCH.PDF"), ["plain", "quoted"])
        XCTAssertEqual(MessageInteractionCodec.matchingMessageIDs(in: messages, query: "6F9619FF"), [])
        XCTAssertEqual(MessageInteractionCodec.matchingMessageIDs(in: messages, query: "File"), ["plain", "quoted", "noUUID"])
        XCTAssertTrue(MessageInteractionCodec.matchesFormattedPreview(content: stored, sender: "alice", trimmedQuery: "porch"))
    }

    func test_matchesQuotedSnippetHandlesFormattedMediaAndLegacyRawSnippets() {
        let voiceRaw = "[voice] 0D84B302-F93A-45D5-986A-CE9196C.m4a"
        let photoRaw = "[image] 9F11B2C3-1111-2222-3333-444455556666.jpg"
        let fileRaw = "[file] itinerary.pdf"

        // Formatted media snippets produced by makeSnippet
        XCTAssertTrue(MessageInteractionCodec.matchesQuotedSnippet(
            MessageInteractionCodec.makeSnippet(from: voiceRaw),
            in: voiceRaw
        ))
        XCTAssertTrue(MessageInteractionCodec.matchesQuotedSnippet(
            MessageInteractionCodec.makeSnippet(from: photoRaw),
            in: photoRaw
        ))
        XCTAssertTrue(MessageInteractionCodec.matchesQuotedSnippet(
            MessageInteractionCodec.makeSnippet(from: fileRaw),
            in: fileRaw
        ))

        // Legacy raw media snippets remain navigable
        XCTAssertTrue(MessageInteractionCodec.matchesQuotedSnippet("[voice] 0D84B302…", in: voiceRaw))

        // Normal text & nested quoted replies
        let quotedText = "> @alice: earlier\nSee you at noon"
        XCTAssertTrue(MessageInteractionCodec.matchesQuotedSnippet("See you at noon", in: quotedText))
        XCTAssertFalse(MessageInteractionCodec.matchesQuotedSnippet("unrelated", in: voiceRaw))
    }
}
