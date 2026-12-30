//
// ExtensionLanguageTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import bitchat

struct ExtensionLanguageTests {
    private static func makeDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "chat.bitchat.tests.extension-language.\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suiteName)), suiteName)
    }

    /// A bundle with one `Localizable.strings` table per language, laid out
    /// like a built extension.
    private static func makeBundle(_ greetings: [String: String]) throws -> (bundle: Bundle, url: URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExtensionLanguageTests-\(UUID().uuidString).bundle")
        for (language, greeting) in greetings {
            let lproj = url.appendingPathComponent("\(language).lproj")
            try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
            try "\"greeting\" = \"\(greeting)\";\n".write(
                to: lproj.appendingPathComponent("Localizable.strings"),
                atomically: true,
                encoding: .utf8
            )
        }
        return (try #require(Bundle(url: url)), url)
    }

    private static func greeting(in bundle: Bundle) -> String {
        bundle.localizedString(forKey: "greeting", value: "missing", table: nil)
    }

    @Test func storeWritesAndRemovesTheLanguage() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        ExtensionLanguage.store("de", in: defaults)
        #expect(defaults.string(forKey: ExtensionLanguage.defaultsKey) == "de")

        ExtensionLanguage.store(nil, in: defaults)
        #expect(defaults.object(forKey: ExtensionLanguage.defaultsKey) == nil)

        ExtensionLanguage.store("", in: defaults)
        #expect(defaults.object(forKey: ExtensionLanguage.defaultsKey) == nil)
    }

    @Test func bundleLoadsTheStoredLanguageInsteadOfTheDeviceLanguage() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let (base, url) = try Self.makeBundle(["en": "Hello", "de": "Hallo", "pt-PT": "Olá", "pt-BR": "Oi"])
        defer { try? FileManager.default.removeItem(at: url) }

        ExtensionLanguage.store("de", in: defaults)
        #expect(Self.greeting(in: ExtensionLanguage.bundle(defaults: defaults, base: base)) == "Hallo")

        // The system per-app setting can store a regional code.
        ExtensionLanguage.store("de-AT", in: defaults)
        #expect(Self.greeting(in: ExtensionLanguage.bundle(defaults: defaults, base: base)) == "Hallo")

        ExtensionLanguage.store("pt-PT", in: defaults)
        #expect(Self.greeting(in: ExtensionLanguage.bundle(defaults: defaults, base: base)) == "Olá")
    }

    @Test func bundleIsUnchangedWithoutAStoredLanguage() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let (base, url) = try Self.makeBundle(["en": "Hello", "de": "Hallo"])
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(ExtensionLanguage.bundle(defaults: defaults, base: base) === base)
        #expect(ExtensionLanguage.bundle(defaults: nil, base: base) === base)
    }

    @Test func appMirrorsItsExplicitLanguageAndRemovesItWhenCleared() throws {
        let (appDefaults, appSuite) = try Self.makeDefaults()
        defer { appDefaults.removePersistentDomain(forName: appSuite) }
        let (extensionDefaults, extensionSuite) = try Self.makeDefaults()
        defer { extensionDefaults.removePersistentDomain(forName: extensionSuite) }

        // Nothing chosen: nothing is mirrored.
        AppLanguageSettings.mirrorToExtensions(extensionDefaults, defaults: appDefaults, domainName: appSuite)
        #expect(extensionDefaults.object(forKey: ExtensionLanguage.defaultsKey) == nil)

        AppLanguageSettings.setOverride("de", defaults: appDefaults)
        AppLanguageSettings.mirrorToExtensions(extensionDefaults, defaults: appDefaults, domainName: appSuite)
        #expect(extensionDefaults.string(forKey: ExtensionLanguage.defaultsKey) == "de")

        // A legacy code is mirrored in its canonical form.
        appDefaults.set(["pt", "en"], forKey: "AppleLanguages")
        AppLanguageSettings.mirrorToExtensions(extensionDefaults, defaults: appDefaults, domainName: appSuite)
        #expect(extensionDefaults.string(forKey: ExtensionLanguage.defaultsKey) == "pt-PT")

        appDefaults.removeObject(forKey: "AppleLanguages")
        AppLanguageSettings.mirrorToExtensions(extensionDefaults, defaults: appDefaults, domainName: appSuite)
        #expect(extensionDefaults.object(forKey: ExtensionLanguage.defaultsKey) == nil)
    }

    @Test func notificationStringsUseTheGivenBundle() throws {
        let (base, url) = try Self.makeBundle(["en": "Hello", "de": "Hallo"])
        defer { try? FileManager.default.removeItem(at: url) }
        let germanPath = try #require(base.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: germanPath))

        #expect(NotificationServiceProcessor.localized("greeting", fallback: "fallback", bundle: german) == "Hallo")
        // Outside an extension the processor keeps using the main bundle.
        #expect(NotificationServiceProcessor.localizationBundle === Bundle.main)
    }
}
