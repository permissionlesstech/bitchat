//
// PrivacyModeSettings.swift
// bitchat
//
// Coordinates the high-level Everyday vs Stealth privacy posture.
// Tor defaults ON everywhere (disabling it is an explicit opt-out in
// Connectivity settings). Everyday Mode keeps encrypted local DM/group
// history and standard Settings flexibility. Stealth Mode activates
// activist/high-risk defenses (enforced Tor, RAM-only ephemeral timelines,
// read receipts off, mesh bridge off, public live-voice auto-play off,
// redacted lock-screen notifications, top-bar triple-tap panic wipe).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

enum PrivacyMode: String, CaseIterable, Identifiable {
    case everyday
    case stealth

    var id: String { rawValue }
}

enum PanicGestureMode: String, CaseIterable {
    case confirm
    case instant
    case off

    static let storageKey = "panic.gestureMode"
    static let resetNote = String(localized: "app_info.settings.danger.gesture_reset", defaultValue: "After a wipe, triple-tapping the top bar erases everything without asking.")

    static func stored(in defaults: UserDefaults) -> Self {
        defaults.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .confirm
    }

    /// Write before clearing recovery markers so a startup retry repeats this
    /// step. A failed commit must not leave a disabled shortcut armed.
    static func commitWipe(in defaults: UserDefaults, complete: () throws -> Void) throws {
        let previous = defaults.object(forKey: storageKey)
        if PrivacyModeSettings.isTripleTapPanicEnabled(in: defaults) {
            defaults.set(Self.instant.rawValue, forKey: storageKey)
        } else {
            defaults.removeObject(forKey: storageKey)
        }
        do {
            try complete()
        } catch {
            defaults.set(previous, forKey: storageKey)
            throw error
        }
    }
}

enum PrivacyModeSettings {
    static let modeKey = "bitchat.privacyMode"
    static let persistHistoryKey = "bitchat.persistPrivateHistory"
    static let sendReadReceiptsKey = "bitchat.sendReadReceipts"
    static let hideAppSwitcherKey = "bitchat.hideAppSwitcherScreen"
    static let migrationCompletedKey = "bitchat.privacyMode.migrationV2Completed"
    static let didChangeNotification = Notification.Name("bitchat.privacyModeDidChange")
    static let didTightenAppSwitcherPrivacyUserInfoKey = "didTightenAppSwitcherPrivacy"

    /// Pre-2.0 keys written on every 1.x launch or user session. Presence of any
    /// of these while `modeKey` is absent proves this container is an upgrade from
    /// 1.x (where Tor defaulted ON and private timelines were RAM-only), not a
    /// fresh 2.0 install.
    static let legacyInstallIndicatorKeys: [String] = [
        "keychain.installLifecycleMarker.present",
        "bitchat.nickname",
        NetworkActivationService.torPreferenceKey,
        "appInfo.selectedPane",
        "bitchat.favorites",
        "locationChannels.bookmarkedGeohashes",
        "locationChannels.selectedChannel",
        "notifications.hideMessagePreviews"
    ]

    /// Runs once at app launch (before `KeychainManager`, `ChatViewModel`, or
    /// `NetworkActivationService` touch `UserDefaults` or open any socket) so an
    /// upgrading 1.x user never silently loses Tor routing or RAM-only history
    /// before choosing a 2.0 privacy mode.
    ///
    /// - 1.x upgrade with unset or `true` Tor preference → pins `userTorEnabled = true`,
    ///   sets `.stealth` mode, and keeps `persistPrivateHistory = false` (RAM-only,
    ///   triple-tap wipe armed) until the user explicitly chooses Everyday Mode.
    /// - 1.x upgrade with explicit `false` Tor preference → keeps `userTorEnabled = false`
    ///   and keeps `persistPrivateHistory = false` (RAM-only) until the user chooses.
    /// - Fresh 2.0 install (no legacy keys) → marks migration complete and leaves
    ///   2.0's `.everyday` defaults intact.
    @discardableResult
    static func migrateLegacyInstallIfNeeded(
        in defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) -> Bool {
        if defaults.string(forKey: modeKey) != nil || defaults.bool(forKey: migrationCompletedKey) {
            return false
        }

        let hasLegacyState = legacyInstallIndicatorKeys.contains { key in
            defaults.object(forKey: key) != nil
        }

        defer {
            defaults.set(true, forKey: migrationCompletedKey)
        }

        guard hasLegacyState else {
            return false
        }

        let explicitLegacyTor = defaults.object(forKey: NetworkActivationService.torPreferenceKey) as? Bool
        if explicitLegacyTor == false {
            // User explicitly opted out of Tor in 1.x: preserve direct relays,
            // keep 1.x's RAM-only history until they opt in to Everyday Mode.
            defaults.set(PrivacyMode.everyday.rawValue, forKey: modeKey)
            defaults.set(false, forKey: persistHistoryKey)
        } else {
            // User relied on 1.x's Tor-on default (unset or explicit true):
            // pin Tor ON fail-closed and keep Stealth Mode (RAM-only + triple-tap)
            // until the user explicitly chooses Everyday Mode.
            defaults.set(true, forKey: NetworkActivationService.torPreferenceKey)
            defaults.set(PrivacyMode.stealth.rawValue, forKey: modeKey)
            defaults.set(false, forKey: persistHistoryKey)
        }

        notificationCenter.post(
            name: didChangeNotification,
            object: nil,
            userInfo: [didTightenAppSwitcherPrivacyUserInfoKey: true]
        )
        return true
    }

    /// Active privacy posture. Defaults to `.everyday` for instant, reliable
    /// daily messaging; users can switch to `.stealth` with one tap in Settings.
    static func currentMode(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> PrivacyMode {
        guard let raw = defaults.string(forKey: modeKey),
              let mode = PrivacyMode(rawValue: raw) else {
            return .everyday
        }
        return mode
    }

    static var mode: PrivacyMode {
        get { currentMode() }
        set {
            setMode(newValue)
        }
    }

    /// Whether private DM and group histories are sealed to encrypted local storage.
    /// Defaults to `true` in Everyday Mode and `false` in Stealth Mode.
    static func shouldPersistPrivateHistory(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> Bool {
        if currentMode(in: defaults) == .stealth {
            return false
        }
        if let stored = defaults.object(forKey: persistHistoryKey) as? Bool {
            return stored
        }
        return true
    }

    static var persistPrivateHistory: Bool {
        get { shouldPersistPrivateHistory() }
        set {
            setPersistPrivateHistory(newValue)
        }
    }

    static func setPersistPrivateHistory(
        _ enabled: Bool,
        in defaults: UserDefaults = TestEnvironment.appUserDefaults,
        notificationCenter: NotificationCenter = .default
    ) {
        defaults.set(enabled, forKey: persistHistoryKey)
        notificationCenter.post(
            name: didChangeNotification,
            object: nil,
            userInfo: enabled ? nil : [didTightenAppSwitcherPrivacyUserInfoKey: true]
        )
    }

    /// Whether outbound read receipts are emitted when viewing private messages.
    /// Defaults to `true` in Everyday Mode and is always `false` in Stealth Mode
    /// so high-risk users never broadcast live reading or foreground activity.
    static func shouldSendReadReceipts(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> Bool {
        if currentMode(in: defaults) == .stealth {
            return false
        }
        if let stored = defaults.object(forKey: sendReadReceiptsKey) as? Bool {
            return stored
        }
        return true
    }

    static var sendReadReceipts: Bool {
        get { shouldSendReadReceipts() }
        set { setSendReadReceipts(newValue) }
    }

    static func setSendReadReceipts(
        _ enabled: Bool,
        in defaults: UserDefaults = TestEnvironment.appUserDefaults,
        notificationCenter: NotificationCenter = .default
    ) {
        defaults.set(enabled, forKey: sendReadReceiptsKey)
        if !enabled {
            NostrTransport.sharedAckPacer.purgeReadReceipts()
        }
        notificationCenter.post(name: didChangeNotification, object: nil)
    }

    /// Whether the iOS app-switcher privacy cover is active.
    /// Defaults to `true` in Everyday Mode (opt-out in Settings), and is always
    /// `true` in Stealth Mode or whenever private history is RAM-only
    /// (`persistPrivateHistory == false`) so iOS never writes an unencrypted
    /// screenshot of an ephemeral chat to disk.
    static func shouldHideAppSwitcherScreen(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> Bool {
        if currentMode(in: defaults) == .stealth || !shouldPersistPrivateHistory(in: defaults) {
            return true
        }
        return defaults.object(forKey: hideAppSwitcherKey) as? Bool ?? true
    }

    /// Whether keyboard autocorrection and dictionary learning should be disabled.
    /// Always `true` in Stealth Mode or whenever private chat history is
    /// RAM-only (`persistPrivateHistory == false`) so iOS does not learn typed
    /// words into the system keyboard dictionary.
    static func shouldDisableKeyboardAutocorrection(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> Bool {
        currentMode(in: defaults) == .stealth || !shouldPersistPrivateHistory(in: defaults)
    }

    #if os(iOS)
    static var hideAppSwitcherScreen: Bool {
        get { shouldHideAppSwitcherScreen() }
        set { setHideAppSwitcherScreen(newValue) }
    }
    #endif

    static func setHideAppSwitcherScreen(
        _ enabled: Bool,
        in defaults: UserDefaults = TestEnvironment.appUserDefaults,
        notificationCenter: NotificationCenter = .default
    ) {
        defaults.set(enabled, forKey: hideAppSwitcherKey)
        notificationCenter.post(
            name: didChangeNotification,
            object: nil,
            userInfo: enabled ? [didTightenAppSwitcherPrivacyUserInfoKey: true] : nil
        )
    }

    /// Only Stealth handles the gesture, even when it just shows the Off notice.
    /// In Everyday Mode panic wipe remains available in Settings.
    static func isTripleTapPanicEnabled(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> Bool {
        currentMode(in: defaults) == .stealth
    }

    static func setMode(
        _ newMode: PrivacyMode,
        in defaults: UserDefaults = TestEnvironment.appUserDefaults,
        notificationCenter: NotificationCenter = .default
    ) {
        defaults.set(newMode.rawValue, forKey: modeKey)
        switch newMode {
        case .everyday:
            defaults.set(true, forKey: persistHistoryKey)
        case .stealth:
            defaults.set(false, forKey: persistHistoryKey)
            NostrTransport.sharedAckPacer.purgeReadReceipts()
        }
        notificationCenter.post(
            name: didChangeNotification,
            object: nil,
            userInfo: newMode == .stealth ? [didTightenAppSwitcherPrivacyUserInfoKey: true] : nil
        )
    }

    /// Applies a full mode switch across Tor routing, notification redaction,
    /// and local encrypted history persistence.
    @MainActor
    static func applyMode(
        _ newMode: PrivacyMode,
        in defaults: UserDefaults = TestEnvironment.appUserDefaults,
        networkActivation: NetworkActivationService? = nil,
        notificationService: NotificationService = .shared,
        systemPTT: SystemPTTChannelManager? = nil,
        crewRadarStore: CrewRadarStore? = nil,
        locationStateManager: LocationStateManager? = nil,
        pushWakeupService: PushWakeupService? = nil,
        cashuWallet: CashuWalletStore? = nil,
        onClearPersistedHistory: (() -> Void)? = nil
    ) {
        let activation = networkActivation ?? .shared
        let ptt = systemPTT ?? .shared
        let radar = crewRadarStore ?? .shared
        let location = locationStateManager ?? .shared
        let push = pushWakeupService ?? .shared
        let wallet = cashuWallet ?? .shared
        setMode(newMode, in: defaults)
        switch newMode {
        case .everyday:
            // Tor defaults ON everywhere and disabling it is an explicit choice
            // in Connectivity settings; leaving Stealth never silently turns Tor off.
            break
        case .stealth:
            activation.setUserTorEnabled(true)
            NotificationPrivacySettings.setHideMessagePreviews(true, in: defaults)
            notificationService.clearNearbyNotificationsForStealth()
            ptt.leaveCurrentChannel()
            radar.wipe()
            location.handleStealthModeActivated()
            let stealthRevocation = push.activateStealthModeSynchronously()
            if let stealthRevocation {
                Task { await push.dispatchPresignedStealthUnregister(stealthRevocation) }
            }
            PublicChatModel.clearPersistedLastViewedMeshTimestamp(in: defaults)
            wallet.scrubPersistedTransactionMetadataForStealth()
            onClearPersistedHistory?()
        }
    }

    static func reset(
        in defaults: UserDefaults = TestEnvironment.appUserDefaults,
        notificationCenter: NotificationCenter = .default
    ) {
        defaults.removeObject(forKey: modeKey)
        defaults.removeObject(forKey: persistHistoryKey)
        defaults.removeObject(forKey: sendReadReceiptsKey)
        defaults.removeObject(forKey: hideAppSwitcherKey)
        notificationCenter.post(name: didChangeNotification, object: nil)
    }

    /// Panic-wipe reset: clears persisted preferences (restoring default-ON Tor)
    /// while preserving Stealth posture for users who triggered panic wipe from
    /// Stealth Mode (so wiping never unexpectedly turns disk persistence on or
    /// disarms triple-tap wipe) and keeping the v2 migration marker set so
    /// relaunch does not misclassify the wiped container.
    ///
    /// The same holds in Everyday Mode for the two switches whose default is
    /// the looser setting: local history or read receipts that were stored as
    /// off stay off, because with the key gone they would default to on.
    static func resetForPanic(
        in defaults: UserDefaults = TestEnvironment.appUserDefaults,
        notificationCenter: NotificationCenter = .default
    ) {
        let wasStealth = currentMode(in: defaults) == .stealth
        let hadHistoryOff = (defaults.object(forKey: persistHistoryKey) as? Bool) == false
        let hadReadReceiptsOff = (defaults.object(forKey: sendReadReceiptsKey) as? Bool) == false
        defaults.removeObject(forKey: modeKey)
        defaults.removeObject(forKey: persistHistoryKey)
        defaults.removeObject(forKey: sendReadReceiptsKey)
        defaults.removeObject(forKey: hideAppSwitcherKey)
        defaults.removeObject(forKey: NetworkActivationService.torPreferenceKey)
        defaults.set(true, forKey: migrationCompletedKey)
        if wasStealth {
            defaults.set(PrivacyMode.stealth.rawValue, forKey: modeKey)
        }
        if wasStealth || hadHistoryOff {
            defaults.set(false, forKey: persistHistoryKey)
        }
        if hadReadReceiptsOff {
            defaults.set(false, forKey: sendReadReceiptsKey)
        }
        notificationCenter.post(name: didChangeNotification, object: nil)
    }
}
