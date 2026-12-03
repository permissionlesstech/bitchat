import Foundation

/// In-app override for the UI language, on top of the system per-app
/// language. Apple resolves localization from the AppleLanguages default at
/// process start, so a new choice takes effect on the next launch — callers
/// surface a "restart to apply" note after changing it.
enum AppLanguageSettings {
    /// "" means no override: follow the device (or per-app system) language.
    static let overrideKey = "app.languageOverride"
    private static let appleLanguagesKey = "AppleLanguages"

    /// Normalizes legacy locale identifiers persisted by older builds.
    static func canonicalCode(_ code: String) -> String {
        switch code {
        case "pt":
            return "pt-PT"
        default:
            return code
        }
    }

    /// Language codes the app ships translations for, straight from the
    /// built bundle so this never drifts from the string catalog.
    static var availableLanguages: [String] {
        Bundle.main.localizations
            .filter { $0 != "Base" }
            .sorted { endonym(for: $0).localizedCaseInsensitiveCompare(endonym(for: $1)) == .orderedAscending }
    }

    /// The language's name in that language ("English", "Français", "فارسی",
    /// "한국어") with its leading character capitalized for standalone menu rows
    /// so every user can find their own entry regardless of the current UI language.
    /// Georgian Mkhedruli is kept lowercase because Unicode uppercases it to
    /// Mtavruli (all-caps heading forms), which is not used for initial title case.
    static func endonym(for code: String) -> String {
        let canonical = canonicalCode(code)
        let locale = Locale(identifier: canonical)
        let name = locale.localizedString(forIdentifier: canonical) ?? canonical
        guard let first = name.first else { return name }
        if canonical == "ka" || canonical.hasPrefix("ka-") {
            return name
        }
        return String(first).uppercased(with: locale) + name.dropFirst()
    }

    /// Migrates persisted legacy locale overrides (such as `pt` → `pt-PT`)
    /// so upgrading users keep their chosen language.
    static func migrateLegacyOverrideIfNeeded(defaults: UserDefaults = .standard) {
        guard let stored = defaults.string(forKey: overrideKey), !stored.isEmpty else {
            return
        }
        let canonical = canonicalCode(stored)
        if canonical != stored {
            setOverride(canonical, defaults: defaults)
        }
    }

    /// Persists the override (nil clears it). AppleLanguages drives the
    /// actual localization lookup on next launch.
    static func setOverride(_ code: String?, defaults: UserDefaults = .standard) {
        if let code, !code.isEmpty {
            let canonical = canonicalCode(code)
            defaults.set(canonical, forKey: overrideKey)
            defaults.set([canonical], forKey: appleLanguagesKey)
        } else {
            defaults.removeObject(forKey: overrideKey)
            defaults.removeObject(forKey: appleLanguagesKey)
        }
    }
}
