//
// VouchSettings.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// The user's choice to vouch for the contacts they verified.
///
/// A vouch tells one verified contact which other contacts the user verified,
/// in statements signed with the long-term identity key. That is a disclosure
/// about the user and about those contacts, so it can be turned off, and it
/// is always off in Stealth Mode. Receiving vouches does not depend on it.
enum VouchSettings {
    static let enabledKey = "bitchat.vouchForVerifiedContacts"

    /// What a device does until the user chooses.
    static let enabledByDefault = true

    /// The stored choice, which Stealth Mode overrides but does not change.
    static func storedEnabled(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? enabledByDefault
    }

    /// Whether this device may send vouches now: never in Stealth Mode.
    static func isEnabled(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> Bool {
        guard PrivacyModeSettings.currentMode(in: defaults) != .stealth else { return false }
        return storedEnabled(in: defaults)
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = TestEnvironment.appUserDefaults) {
        defaults.set(enabled, forKey: enabledKey)
    }

    /// Panic-wipe hook. A stored "off" stays, so a wiped device does not start
    /// vouching for the contacts its user verifies next; a stored "on" goes
    /// back to the default.
    static func resetForPanic(in defaults: UserDefaults = TestEnvironment.appUserDefaults) {
        guard storedEnabled(in: defaults) else { return }
        defaults.removeObject(forKey: enabledKey)
    }
}
