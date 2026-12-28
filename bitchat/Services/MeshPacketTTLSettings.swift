//
// MeshPacketTTLSettings.swift
// bitchat
//
// Persistent preference for outgoing multi-hop BLE mesh packet TTL.
//
// Protocol & privacy invariants:
// - Default is `TransportConfig.messageTTLDefault` (`7`), bounded to `7...15`.
// - Presence packets (`announce`, `announceV2`, `leave`) and 1-hop direct-link
//   announce checks ignore this setting and always use `TransportConfig.announceTTL` (`7`).
// - Stealth Mode always returns `TransportConfig.messageTTLDefault` (`7`) so
//   originating packets carry no distinguishable TTL wire fingerprint.
// - Panic wipe removes the stored preference and restores the default (`7`).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

enum MeshPacketTTLSettings {
    static let messageTTLKey = "bitchat.mesh.messageTTL"
    static let didChangeNotification = Notification.Name("bitchat.mesh.messageTTLDidChange")

    /// Clamps any candidate TTL value into `TransportConfig.messageTTLRange` (`7...15`).
    static func clamp(_ rawValue: Int) -> UInt8 {
        let low = Int(TransportConfig.messageTTLRange.lowerBound)
        let high = Int(TransportConfig.messageTTLRange.upperBound)
        return UInt8(min(max(rawValue, low), high))
    }

    /// Stored user preference (clamped to `7...15`), defaulting to `7`.
    static func storedTTL(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> UInt8 {
        guard let number = defaults.object(forKey: messageTTLKey) as? NSNumber else {
            return TransportConfig.messageTTLDefault
        }
        return clamp(number.intValue)
    }

    /// Effective multi-hop packet TTL: always `7` while Stealth Mode is active.
    static func effectiveTTL(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> UInt8 {
        if PrivacyModeSettings.currentMode(in: defaults) == .stealth {
            return TransportConfig.messageTTLDefault
        }
        return storedTTL(in: defaults)
    }

    static var storedTTL: UInt8 {
        get { storedTTL(in: TestEnvironment.appUserDefaults) }
        set { setTTL(newValue, in: TestEnvironment.appUserDefaults) }
    }

    static var effectiveTTL: UInt8 {
        effectiveTTL(in: TestEnvironment.appUserDefaults)
    }

    static func setTTL(
        _ ttl: UInt8,
        in defaults: UserDefaults = TestEnvironment.appUserDefaults,
        notificationCenter: NotificationCenter = .default
    ) {
        setTTL(Int(ttl), in: defaults, notificationCenter: notificationCenter)
    }

    static func setTTL(
        _ ttl: Int,
        in defaults: UserDefaults = TestEnvironment.appUserDefaults,
        notificationCenter: NotificationCenter = .default
    ) {
        let clamped = clamp(ttl)
        if clamped == TransportConfig.messageTTLDefault {
            defaults.removeObject(forKey: messageTTLKey)
        } else {
            defaults.set(Int(clamped), forKey: messageTTLKey)
        }
        notificationCenter.post(name: didChangeNotification, object: nil)
    }

    static func resetForPanic(
        in defaults: UserDefaults = TestEnvironment.appUserDefaults,
        notificationCenter: NotificationCenter = .default
    ) {
        defaults.removeObject(forKey: messageTTLKey)
        notificationCenter.post(name: didChangeNotification, object: nil)
    }
}

final class MeshPacketTTLPanicParticipant: PanicWipeable, Sendable {
    static let shared = MeshPacketTTLPanicParticipant()

    private init() {}

    nonisolated var panicWipeID: String { "MeshPacketTTLSettings" }
    nonisolated var panicWipePhase: PanicWipePhase { .persistentStores }

    @MainActor
    func wipeForPanic() {
        MeshPacketTTLSettings.resetForPanic()
    }
}
