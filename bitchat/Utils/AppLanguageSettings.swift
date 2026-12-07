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
        code == "pt" ? "pt-PT" : code
    }

    /// Language codes the app ships translations for, straight from the
    /// built bundle so this never drifts from the string catalog.
    static var availableLanguages: [String] {
        Bundle.main.localizations
            .filter { $0 != "Base" }
            .sorted { endonym(for: $0).localizedCaseInsensitiveCompare(endonym(for: $1)) == .orderedAscending }
    }

    /// The language's name in that language ("English", "Français", "فارسی",
    /// "한국어") with its leading character title-cased for standalone menu rows
    /// so every user can find their own entry regardless of the current UI language.
    /// Title case (`capitalized(with:)`) keeps Georgian Mkhedruli (`ქართული`)
    /// instead of uppercasing it to all-caps Mtavruli.
    static func endonym(for code: String) -> String {
        let canonical = canonicalCode(code)
        let locale = Locale(identifier: canonical)
        let name = locale.localizedString(forIdentifier: canonical) ?? canonical
        guard let first = name.first else { return name }
        return String(first).capitalized(with: locale) + name.dropFirst()
    }

    /// Explicit language preferences persisted for this app (either via the
    /// in-app picker or via iOS/macOS per-app system Settings), normalized so
    /// first-launch lookup after an upgrade sees `pt-PT` even before the next
    /// process start refreshes CoreFoundation's cached `AppleLanguages`.
    static func preferredLookupLanguages(
        defaults: UserDefaults = .standard,
        domainName: String? = nil
    ) -> [String]? {
        if let stored = defaults.string(forKey: overrideKey), !stored.isEmpty {
            return [canonicalCode(stored)]
        }
        if let appLanguages = persistedAppLanguages(in: defaults, domainName: domainName),
           !appLanguages.isEmpty {
            return appLanguages.map(canonicalCode)
        }
        return nil
    }

    /// Migrates persisted legacy locale overrides (such as `pt` → `pt-PT`)
    /// across both the in-app override key and per-app `AppleLanguages` so
    /// upgrading users keep European Portuguese instead of falling back to
    /// `pt-BR`.
    static func migrateLegacyOverrideIfNeeded(
        defaults: UserDefaults = .standard,
        domainName: String? = nil
    ) {
        if let stored = defaults.string(forKey: overrideKey), !stored.isEmpty {
            let canonical = canonicalCode(stored)
            if canonical != stored {
                setOverride(canonical, defaults: defaults)
                return
            }
        }

        if let appLanguages = persistedAppLanguages(in: defaults, domainName: domainName) {
            let migrated = appLanguages.map(canonicalCode)
            if migrated != appLanguages {
                defaults.set(migrated, forKey: appleLanguagesKey)
            }
        }
    }

    /// Persists the override (nil clears an existing in-app override without
    /// clobbering a system per-app `AppleLanguages` choice).
    static func setOverride(_ code: String?, defaults: UserDefaults = .standard) {
        if let code, !code.isEmpty {
            let canonical = canonicalCode(code)
            defaults.set(canonical, forKey: overrideKey)
            defaults.set([canonical], forKey: appleLanguagesKey)
        } else if defaults.object(forKey: overrideKey) != nil {
            defaults.removeObject(forKey: overrideKey)
            defaults.removeObject(forKey: appleLanguagesKey)
        }
    }

    /// Reads `AppleLanguages` strictly from the app's (or test suite's) own
    /// persistent domain so OS-wide `NSGlobalDomain` languages are never
    /// mistaken for or pinned as a per-app override.
    private static func persistedAppLanguages(
        in defaults: UserDefaults,
        domainName: String?
    ) -> [String]? {
        if let domainName {
            return defaults.persistentDomain(forName: domainName)?[appleLanguagesKey] as? [String]
        }
        if defaults === UserDefaults.standard {
            return CFPreferencesCopyAppValue(
                appleLanguagesKey as CFString,
                kCFPreferencesCurrentApplication
            ) as? [String]
        }
        guard let languages = defaults.stringArray(forKey: appleLanguagesKey) else {
            return nil
        }
        let globalLanguages = UserDefaults.standard
            .persistentDomain(forName: UserDefaults.globalDomain)?[appleLanguagesKey] as? [String]
        return languages == globalLanguages ? nil : languages
    }
}
