//
// CompressedLocalizationsRuntimeTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import bitchat

struct CompressedLocalizationsRuntimeTests {
    @Test func firstLaunchAfterLegacyPortugueseUpgradeResolvesEuropeanPortuguese() throws {
        // CoreFoundation maps bare "pt" via CLDR likely subtags to "pt-BR" when
        // only regional Portuguese catalogs ("pt-BR", "pt-PT") exist, which is
        // what happens on first launch if Frozen process AppleLanguages is ["pt"].
        let cldrFallback = Bundle.preferredLocalizations(
            from: ["en", "pt-BR", "pt-PT"],
            forPreferences: ["pt"]
        ).first
        #expect(cldrFallback == "pt-BR")

        let suiteName = TestEnvironment.scratchSuiteName("chat.bitchat.tests.lang-first-launch")
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("pt", forKey: AppLanguageSettings.overrideKey)
        defaults.set(["pt"], forKey: "AppleLanguages")

        AppLanguageSettings.migrateLegacyOverrideIfNeeded(defaults: defaults, domainName: suiteName)
        #expect(defaults.string(forKey: AppLanguageSettings.overrideKey) == "pt-PT")
        #expect(defaults.stringArray(forKey: "AppleLanguages") == ["pt-PT"])

        let bundleURL = try Self.makeTemporaryBundleWithBL10Container()
        defer { try? FileManager.default.removeItem(at: bundleURL) }
        let bundle = try #require(Bundle(url: bundleURL))

        let loader = CompressedLocalizations(
            bundle: bundle,
            defaults: defaults,
            domainName: suiteName
        )
        #expect(loader.lookup("settings.title") == "Definições")
    }

    @Test func migratesSystemPerAppPortugueseWithoutSettingInAppOverride() throws {
        let suiteName = TestEnvironment.scratchSuiteName("chat.bitchat.tests.lang-per-app")
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Simulates iOS/macOS system per-app language Settings having written
        // ["pt"] before bare "pt" was renamed to "pt-PT", with no in-app override.
        defaults.set(["pt", "en"], forKey: "AppleLanguages")

        AppLanguageSettings.migrateLegacyOverrideIfNeeded(defaults: defaults, domainName: suiteName)

        #expect(defaults.object(forKey: AppLanguageSettings.overrideKey) == nil)
        #expect(
            defaults.persistentDomain(forName: suiteName)?["AppleLanguages"] as? [String]
                == ["pt-PT", "en"]
        )
        #expect(
            AppLanguageSettings.preferredLookupLanguages(defaults: defaults, domainName: suiteName)
                == ["pt-PT", "en"]
        )

        // Clearing an unset in-app override must not clobber a system per-app
        // AppleLanguages preference.
        AppLanguageSettings.setOverride(nil, defaults: defaults)
        #expect(
            defaults.persistentDomain(forName: suiteName)?["AppleLanguages"] as? [String]
                == ["pt-PT", "en"]
        )
    }

    @Test func unconfiguredDomainDoesNotPinGlobalLanguagesOrClearUnsetKeys() throws {
        let suiteName = TestEnvironment.scratchSuiteName("chat.bitchat.tests.lang-empty")
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        AppLanguageSettings.migrateLegacyOverrideIfNeeded(defaults: defaults, domainName: suiteName)

        #expect(defaults.persistentDomain(forName: suiteName) == nil)
        #expect(
            AppLanguageSettings.preferredLookupLanguages(defaults: defaults, domainName: suiteName)
                == nil
        )

        AppLanguageSettings.setOverride("pt", defaults: defaults)
        #expect(defaults.string(forKey: AppLanguageSettings.overrideKey) == "pt-PT")
        #expect(
            defaults.persistentDomain(forName: suiteName)?["AppleLanguages"] as? [String]
                == ["pt-PT"]
        )

        AppLanguageSettings.setOverride(nil, defaults: defaults)
        #expect(defaults.object(forKey: AppLanguageSettings.overrideKey) == nil)
        #expect(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"] == nil)
    }

    @Test func systemLanguageChangeSupersedesSavedPickerChoice() throws {
        let suite = TestEnvironment.scratchSuiteName("chat.bitchat.tests.lang-settings")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        AppLanguageSettings.setOverride("pt-PT", defaults: defaults)
        defaults.set(["pt-BR", "en"], forKey: "AppleLanguages")
        AppLanguageSettings.migrateLegacyOverrideIfNeeded(defaults: defaults, domainName: suite)
        #expect(defaults.string(forKey: AppLanguageSettings.overrideKey) == nil)
        #expect(AppLanguageSettings.preferredLookupLanguages(defaults: defaults, domainName: suite) == ["pt-BR", "en"])
        AppLanguageSettings.setOverride(nil, defaults: defaults)
        #expect(defaults.stringArray(forKey: "AppleLanguages") == ["pt-BR", "en"])
    }

    @Test func removingPerAppLanguageDoesNotPinInheritedPortuguese() throws {
        let suite = TestEnvironment.scratchSuiteName("chat.bitchat.tests.lang-inherited")
        let inherited = suite + ".inherited"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.setPersistentDomain(["AppleLanguages": ["pt"]], forName: inherited)
        defaults.addSuite(named: inherited)
        defer {
            defaults.removeSuite(named: inherited)
            defaults.removePersistentDomain(forName: inherited)
            defaults.removePersistentDomain(forName: suite)
        }
        AppLanguageSettings.setOverride("fr", defaults: defaults)
        defaults.removeObject(forKey: "AppleLanguages")
        #expect(defaults.stringArray(forKey: "AppleLanguages") == ["pt"])
        AppLanguageSettings.migrateLegacyOverrideIfNeeded(defaults: defaults, domainName: suite)
        #expect(defaults.string(forKey: AppLanguageSettings.overrideKey) == nil)
        #expect(defaults.persistentDomain(forName: suite)?["AppleLanguages"] == nil)
        #expect(AppLanguageSettings.preferredLookupLanguages(defaults: defaults, domainName: suite) == nil)
    }

    private static func makeTemporaryBundleWithBL10Container() throws -> URL {
        let bundleURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-l10n-\(UUID().uuidString).bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)

        let keysData = try JSONSerialization.data(withJSONObject: ["settings.title"])
        let enData = try JSONSerialization.data(withJSONObject: ["Settings"])
        let ptBRData = try JSONSerialization.data(withJSONObject: ["Configurações"])
        let ptPTData = try JSONSerialization.data(withJSONObject: ["Definições"])

        let keysDeflated = try (keysData as NSData).compressed(using: .zlib) as Data
        let enDeflated = try (enData as NSData).compressed(using: .zlib) as Data
        let ptBRDeflated = try (ptBRData as NSData).compressed(using: .zlib) as Data
        let ptPTDeflated = try (ptPTData as NSData).compressed(using: .zlib) as Data

        var slices = Data()
        let keysOffset = slices.count
        slices.append(keysDeflated)
        let enOffset = slices.count
        slices.append(enDeflated)
        let ptBROffset = slices.count
        slices.append(ptBRDeflated)
        let ptPTOffset = slices.count
        slices.append(ptPTDeflated)

        let indexObject: [String: Any] = [
            "k": ["o": keysOffset, "n": keysDeflated.count],
            "l": [
                "en": ["o": enOffset, "n": enDeflated.count],
                "pt-BR": ["o": ptBROffset, "n": ptBRDeflated.count],
                "pt-PT": ["o": ptPTOffset, "n": ptPTDeflated.count]
            ]
        ]
        let indexData = try JSONSerialization.data(withJSONObject: indexObject)

        var container = Data("BL10".utf8)
        var lengthBE = UInt32(indexData.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { container.append(contentsOf: $0) }
        container.append(indexData)
        container.append(slices)

        try container.write(to: bundleURL.appendingPathComponent("Localizations.zlib"))
        return bundleURL
    }
}
