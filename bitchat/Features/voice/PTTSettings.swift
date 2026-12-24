//
// PTTSettings.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Observation
#if os(iOS)
import Synchronization
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Per-conversation live voice speaker auto-play override.
enum PTTAutoListenPolicy: String, CaseIterable, Identifiable {
    case automatic
    case always
    case never

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic:
            return String(localized: "walkie.autolisten.automatic", defaultValue: "Automatic", comment: "Per-chat auto-listen option using default rules")
        case .always:
            return String(localized: "walkie.autolisten.always", defaultValue: "Always Auto-Play", comment: "Per-chat auto-listen option to always play incoming live voice aloud")
        case .never:
            return String(localized: "walkie.autolisten.never", defaultValue: "Tap to Play Only", comment: "Per-chat auto-listen option disabling automatic speaker playback")
        }
    }

    var shortLabel: String {
        switch self {
        case .automatic:
            return String(localized: "walkie.autolisten.short.automatic", defaultValue: "Auto", comment: "Short label for automatic per-chat auto-listen")
        case .always:
            return String(localized: "walkie.autolisten.short.always", defaultValue: "Always", comment: "Short label for always per-chat auto-listen")
        case .never:
            return String(localized: "walkie.autolisten.short.never", defaultValue: "Manual", comment: "Short label for manual tap-to-play per-chat auto-listen")
        }
    }
}

/// User preference for live push-to-talk voice. One switch controls both
/// directions: streaming your holds live, and auto-playing inbound bursts.
/// Off means voice messages behave exactly like classic voice notes.
/// Autoplay also needs `shouldAutoPlayInbound`: the session mute, the #mesh
/// setting, or the chat's auto-listen policy.
///
/// Off by default: live mode sends audio to other people before the hold is
/// released and plays strangers' voices out of the speaker unprompted. Both
/// are consequences someone must opt into, not discover.
enum PTTSettings {
    static let liveVoiceEnabledKey = "ptt.liveVoiceEnabled"
    static let toneCuesEnabledKey = "ptt.toneCuesEnabled"
    static let publicAutoPlayEnabledKey = "ptt.publicAutoPlayEnabled"
    static let chatAutoListenPoliciesKey = "ptt.chatAutoListenPolicies"
    static let liveVoiceDidChangeNotification = Notification.Name("chat.bitchat.ptt.liveVoiceDidChange")

    #if os(iOS)
    private final class LiveVoiceRevisionStore: Sendable {
        private let revisionsByStore = Mutex<[ObjectIdentifier: UInt64]>([:])

        func current(for defaults: UserDefaults) -> UInt64 {
            let key = ObjectIdentifier(defaults)
            return revisionsByStore.withLock { $0[key, default: 0] }
        }

        func bump(for defaults: UserDefaults) {
            let key = ObjectIdentifier(defaults)
            revisionsByStore.withLock { $0[key, default: 0] &+= 1 }
        }
    }

    private static let liveVoiceRevisions = LiveVoiceRevisionStore()

    /// Monotonic counter incremented strictly on `liveVoiceEnabled` writes and
    /// panic resets (never on tone, mute, or auto-listen policy changes), so
    /// asynchronous Lock-Screen PTT activation never overwrites an explicit
    /// `liveVoiceEnabled` toggle made while joining.
    static func liveVoiceRevision(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> UInt64 {
        liveVoiceRevisions.current(for: defaults)
    }
    #endif

    static var liveVoiceEnabled: Bool {
        get { liveVoiceEnabled(in: TestEnvironment.appUserDefaults) }
        set { setLiveVoiceEnabled(newValue, in: TestEnvironment.appUserDefaults) }
    }

    /// Controls whether unprompted incoming live bursts in public Nearby (`#mesh`)
    /// auto-play aloud when Live Voice is enabled. Off by default so trusted DMs
    /// and groups can auto-play without strangers' voices playing out loud in public.
    static var publicAutoPlayEnabled: Bool {
        get { publicAutoPlayEnabled(in: TestEnvironment.appUserDefaults) }
        set { setPublicAutoPlayEnabled(newValue, in: TestEnvironment.appUserDefaults) }
    }

    /// Store-injecting forms, so tests can assert the default and both settings
    /// without touching the shared preferences other tests read.
    static func liveVoiceEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: liveVoiceEnabledKey) as? Bool ?? false
    }

    static func setLiveVoiceEnabled(_ enabled: Bool, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: liveVoiceEnabledKey)
        #if os(iOS)
        liveVoiceRevisions.bump(for: defaults)
        #endif
        if defaults === TestEnvironment.appUserDefaults {
            NotificationCenter.default.post(name: liveVoiceDidChangeNotification, object: nil)
        }
    }

    static func toneCuesEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: toneCuesEnabledKey) as? Bool ?? true
    }

    static func setToneCuesEnabled(_ enabled: Bool, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: toneCuesEnabledKey)
        if defaults === TestEnvironment.appUserDefaults {
            NotificationCenter.default.post(name: liveVoiceDidChangeNotification, object: nil)
        }
    }

    static func publicAutoPlayEnabled(in defaults: UserDefaults) -> Bool {
        if PrivacyModeSettings.currentMode(in: defaults) == .stealth {
            return false
        }
        return defaults.object(forKey: publicAutoPlayEnabledKey) as? Bool ?? false
    }

    static func setPublicAutoPlayEnabled(_ enabled: Bool, in defaults: UserDefaults) {
        // Stealth Mode keeps public auto-play off, and a control that still
        // shows "Off" there must not store On for the return to Everyday Mode.
        if enabled && PrivacyModeSettings.currentMode(in: defaults) == .stealth {
            return
        }
        defaults.set(enabled, forKey: publicAutoPlayEnabledKey)
        if defaults === TestEnvironment.appUserDefaults {
            NotificationCenter.default.post(name: liveVoiceDidChangeNotification, object: nil)
        }
    }

    static func chatAutoListenPolicy(
        for key: String,
        fallbackKeys: [String] = [],
        in defaults: UserDefaults = TestEnvironment.appUserDefaults
    ) -> PTTAutoListenPolicy {
        guard let map = defaults.dictionary(forKey: chatAutoListenPoliciesKey) as? [String: String] else {
            return .automatic
        }
        if let raw = map[key], let policy = PTTAutoListenPolicy(rawValue: raw) {
            return policy
        }
        for fallbackKey in fallbackKeys where fallbackKey != key {
            if let raw = map[fallbackKey], let policy = PTTAutoListenPolicy(rawValue: raw) {
                return policy
            }
        }
        return .automatic
    }

    static func setChatAutoListenPolicy(
        _ policy: PTTAutoListenPolicy,
        for key: String,
        clearingLegacyKeys legacyKeys: [String] = [],
        in defaults: UserDefaults = TestEnvironment.appUserDefaults
    ) {
        var map = (defaults.dictionary(forKey: chatAutoListenPoliciesKey) as? [String: String]) ?? [:]
        for legacyKey in legacyKeys where legacyKey != key {
            map.removeValue(forKey: legacyKey)
        }
        if policy == .automatic {
            map.removeValue(forKey: key)
        } else {
            map[key] = policy.rawValue
        }
        if map.isEmpty {
            defaults.removeObject(forKey: chatAutoListenPoliciesKey)
        } else {
            defaults.set(map, forKey: chatAutoListenPoliciesKey)
        }
        if defaults === TestEnvironment.appUserDefaults {
            NotificationCenter.default.post(name: liveVoiceDidChangeNotification, object: nil)
        }
    }

    static func clearChatAutoListenPolicies(
        forKeys keys: [String]? = nil,
        in defaults: UserDefaults = TestEnvironment.appUserDefaults
    ) {
        guard var map = defaults.dictionary(forKey: chatAutoListenPoliciesKey) as? [String: String],
              !map.isEmpty else {
            return
        }
        let changed: Bool
        if let keys {
            var removed = false
            for key in keys where map.removeValue(forKey: key) != nil {
                removed = true
            }
            changed = removed
        } else {
            map.removeAll()
            changed = true
        }
        guard changed else { return }
        if map.isEmpty {
            defaults.removeObject(forKey: chatAutoListenPoliciesKey)
        } else {
            defaults.set(map, forKey: chatAutoListenPoliciesKey)
        }
        if defaults === TestEnvironment.appUserDefaults {
            NotificationCenter.default.post(name: liveVoiceDidChangeNotification, object: nil)
        }
    }

    /// Evaluates whether an inbound live burst should auto-play aloud given
    /// global settings, speaker mute state, scope, and per-chat override.
    static func shouldAutoPlayInbound(
        isPublicMesh: Bool,
        chatKey: String?,
        fallbackChatKeys: [String] = [],
        isChatMuted: Bool,
        liveEnabled: Bool = PTTSettings.liveVoiceEnabled,
        publicAutoPlay: Bool = PTTSettings.publicAutoPlayEnabled,
        isSpeakerMuted: Bool,
        defaults: UserDefaults = TestEnvironment.appUserDefaults
    ) -> Bool {
        guard liveEnabled, !isSpeakerMuted else { return false }
        if isPublicMesh {
            return publicAutoPlay
        }
        let policy = chatKey.map {
            chatAutoListenPolicy(for: $0, fallbackKeys: fallbackChatKeys, in: defaults)
        } ?? .automatic
        switch policy {
        case .always:
            return true
        case .never:
            return false
        case .automatic:
            return !isChatMuted
        }
    }

    /// Session-only mute for incoming live speaker autoplay. Lets users silence
    /// incoming live voices with one tap without turning off live sending.
    @MainActor
    static var isAutoListenMuted: Bool = false {
        didSet {
            if oldValue != isAutoListenMuted {
                NotificationCenter.default.post(name: liveVoiceDidChangeNotification, object: nil)
            }
        }
    }

    /// Panic-wipe hook. Removing the key restores the off default, so a wiped
    /// device cannot come back streaming live.
    static func reset(in defaults: UserDefaults = TestEnvironment.appUserDefaults) {
        defaults.removeObject(forKey: liveVoiceEnabledKey)
        defaults.removeObject(forKey: toneCuesEnabledKey)
        defaults.removeObject(forKey: publicAutoPlayEnabledKey)
        defaults.removeObject(forKey: chatAutoListenPoliciesKey)
        #if os(iOS)
        liveVoiceRevisions.bump(for: defaults)
        #endif
        if defaults === TestEnvironment.appUserDefaults {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    isAutoListenMuted = false
                }
            } else {
                Task { @MainActor in
                    isAutoListenMuted = false
                }
            }
            NotificationCenter.default.post(name: liveVoiceDidChangeNotification, object: nil)
        }
    }

    /// Autoplay is foreground-only: audio must never start from the
    /// background.
    @MainActor
    static var isAppActive: Bool {
        #if os(iOS)
        return UIApplication.shared.applicationState == .active
        #elseif os(macOS)
        return NSApplication.shared.isActive
        #else
        return true
        #endif
    }
}

/// Observable SwiftUI bridge over `PTTSettings` so Settings, headers, composer,
/// and the Walkie-Talkie deck stay instantly synchronized.
@Observable
@MainActor
final class PTTPreferences {
    static let shared = PTTPreferences()

    private(set) var liveVoiceEnabled: Bool
    private(set) var toneCuesEnabled: Bool
    private(set) var publicAutoPlayEnabled: Bool
    private(set) var isAutoListenMuted: Bool
    private(set) var policyRevision: UInt64 = 0

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private nonisolated let notificationCenter: NotificationCenter
    @ObservationIgnored private nonisolated(unsafe) var observer: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var privacyModeObserver: NSObjectProtocol?
    @ObservationIgnored private var lastPoliciesMap: [String: String]

    init(
        userDefaults: UserDefaults = TestEnvironment.appUserDefaults,
        notificationCenter: NotificationCenter = .default
    ) {
        self.userDefaults = userDefaults
        self.notificationCenter = notificationCenter
        self.liveVoiceEnabled = PTTSettings.liveVoiceEnabled(in: userDefaults)
        self.toneCuesEnabled = PTTSettings.toneCuesEnabled(in: userDefaults)
        self.publicAutoPlayEnabled = PTTSettings.publicAutoPlayEnabled(in: userDefaults)
        self.isAutoListenMuted = PTTSettings.isAutoListenMuted
        self.lastPoliciesMap = (userDefaults.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey) as? [String: String]) ?? [:]
        observer = notificationCenter.addObserver(
            forName: PTTSettings.liveVoiceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncFromSettings()
            }
        }
        privacyModeObserver = notificationCenter.addObserver(
            forName: PrivacyModeSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncFromSettings()
            }
        }
    }

    deinit {
        if let observer {
            notificationCenter.removeObserver(observer)
        }
        if let privacyModeObserver {
            notificationCenter.removeObserver(privacyModeObserver)
        }
    }

    func setLiveVoiceEnabled(_ enabled: Bool) {
        PTTSettings.setLiveVoiceEnabled(enabled, in: userDefaults)
        syncFromSettings()
    }

    func setToneCuesEnabled(_ enabled: Bool) {
        PTTSettings.setToneCuesEnabled(enabled, in: userDefaults)
        syncFromSettings()
    }

    func setPublicAutoPlayEnabled(_ enabled: Bool) {
        PTTSettings.setPublicAutoPlayEnabled(enabled, in: userDefaults)
        syncFromSettings()
    }

    func setAutoListenMuted(_ muted: Bool) {
        PTTSettings.isAutoListenMuted = muted
        syncFromSettings()
    }

    func toggleAutoListenMuted() {
        setAutoListenMuted(!isAutoListenMuted)
    }

    func chatAutoListenPolicy(for key: String, fallbackKeys: [String] = []) -> PTTAutoListenPolicy {
        _ = policyRevision
        return PTTSettings.chatAutoListenPolicy(for: key, fallbackKeys: fallbackKeys, in: userDefaults)
    }

    func setChatAutoListenPolicy(
        _ policy: PTTAutoListenPolicy,
        for key: String,
        clearingLegacyKeys legacyKeys: [String] = []
    ) {
        PTTSettings.setChatAutoListenPolicy(policy, for: key, clearingLegacyKeys: legacyKeys, in: userDefaults)
        syncFromSettings()
    }

    private func syncFromSettings() {
        let live = PTTSettings.liveVoiceEnabled(in: userDefaults)
        let tones = PTTSettings.toneCuesEnabled(in: userDefaults)
        let publicAuto = PTTSettings.publicAutoPlayEnabled(in: userDefaults)
        let muted = PTTSettings.isAutoListenMuted
        let policies = (userDefaults.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey) as? [String: String]) ?? [:]
        if liveVoiceEnabled != live { liveVoiceEnabled = live }
        if toneCuesEnabled != tones { toneCuesEnabled = tones }
        if publicAutoPlayEnabled != publicAuto { publicAutoPlayEnabled = publicAuto }
        if isAutoListenMuted != muted { isAutoListenMuted = muted }
        if lastPoliciesMap != policies {
            lastPoliciesMap = policies
            policyRevision &+= 1
        }
    }
}
