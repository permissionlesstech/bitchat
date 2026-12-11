//
// ExtensionLanguage.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// Carries the app's chosen language to the share and notification extensions.
///
/// An extension runs in its own process with its own preferences, so it cannot
/// read the `AppleLanguages` value the app's language picker writes. The app
/// copies its choice into the app group, and each extension loads its strings
/// from the matching `.lproj` instead of the device language.
enum ExtensionLanguage {
    static let defaultsKey = "app.languageForExtensions"

    /// Stores the app's language for the extensions. `nil` removes it, so the
    /// extensions follow the device language again.
    static func store(_ code: String?, in defaults: UserDefaults?) {
        guard let defaults else { return }
        if let code, !code.isEmpty {
            guard defaults.string(forKey: defaultsKey) != code else { return }
            defaults.set(code, forKey: defaultsKey)
        } else if defaults.object(forKey: defaultsKey) != nil {
            defaults.removeObject(forKey: defaultsKey)
        }
    }

    /// The bundle to load strings from: the `.lproj` of `base` that matches
    /// the stored language, or `base` itself when none is stored.
    static func bundle(defaults: UserDefaults?, base: Bundle = .main) -> Bundle {
        guard let code = defaults?.string(forKey: defaultsKey), !code.isEmpty,
              let localization = Bundle.preferredLocalizations(
                from: base.localizations,
                forPreferences: [code]
              ).first,
              let path = base.path(forResource: localization, ofType: "lproj"),
              let localized = Bundle(path: path)
        else { return base }
        return localized
    }
}
