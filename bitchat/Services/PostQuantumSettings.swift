//
// PostQuantumSettings.swift
// bitchat
//
// Opt-in preference for the hybrid post-quantum Noise session upgrade
// (X-Wing: ML-KEM-768 + X25519). When enabled on an OS with CryptoKit's
// X-Wing (iOS / macOS 26 or later), each new private session with a contact
// who also enabled it runs one extra key exchange right after the Noise XX
// handshake. Contacts on older clients or Android are unaffected.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

enum PostQuantumSettings {
    static let enabledKey = "bitchat.noise.hybridPostQuantumEnabled"
    static let didChangeNotification = Notification.Name("bitchat.postQuantumSettingsDidChange")

    /// True when this OS can run the upgrade at all.
    static var isSupported: Bool {
        XWingNoiseHybridKEM.isSupported
    }

    /// Stored user preference (off until the user opts in).
    static func storedEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    /// Effective state: the user opted in and this OS supports X-Wing.
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        isSupported && storedEnabled(in: defaults)
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    /// An uncommon opt-in that peers see inside the authenticated peer state
    /// could link a wiped device to its old identity, so a panic wipe turns
    /// it back off, like a fresh install.
    static func resetForPanic(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: enabledKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    /// The KEM to offer peers, or nil when the upgrade is off or unsupported.
    static func offeredKEM(in defaults: UserDefaults = .standard) -> NoiseHybridKEM? {
        isEnabled(in: defaults) ? XWingNoiseHybridKEM.makeIfSupported() : nil
    }
}
