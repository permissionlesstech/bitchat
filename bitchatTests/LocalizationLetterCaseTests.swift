//
// LocalizationLetterCaseTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing

/// English was lower-case throughout until 2.0.0 gave it sentence case. The
/// translations were not touched then, so they kept starting lower-case next
/// to an upper-case English UI. This guards the repaired state.
struct LocalizationLetterCaseTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // bitchatTests
        .deletingLastPathComponent()  // repo root

    private static let catalogPaths = [
        "bitchat/Localizable.xcstrings",
        "bitchatShareExtension/Localization/Localizable.xcstrings",
        "bitchatNotificationServiceExtension/Localization/Localizable.xcstrings"
    ]

    /// German also needs its nouns capitalised, which a first-letter fix does
    /// not give. Remove it from this set when that is done.
    private static let pendingLocales: Set<String> = ["de"]

    /// Values that are literal command syntax, not prose. `/group create` is
    /// matched case-sensitively, so its hint stays lower-case in translations.
    private static let literalSyntaxKeys: Set<String> = ["content.input.group_placeholder"]

    /// Names that stay lower-case at the start of a sentence.
    private static let lowerCaseStarts = [
        "bitchat", "ios", "macos", "iphone", "ipad", "cashua", "cashub",
        "npub", "nsec", "nostr:", "http:", "https:", "www.", "e-"
    ]

    /// The letter a sentence-like value starts with. `nil` when the value
    /// starts with a placeholder, digit, command or link, or with a name that
    /// is always lower-case, and when it is written in a script that has no
    /// capital letters to start a sentence with.
    private static func sentenceStart(of value: String) -> Character? {
        guard let index = value.firstIndex(where: { $0.isLetter || $0.isNumber || "%#@/\\{[<$".contains($0) }),
              value[index].isLetter
        else { return nil }
        let rest = value[index...].lowercased()
        guard !lowerCaseStarts.contains(where: { rest.hasPrefix($0) }) else { return nil }
        // Arabic, Han, Devanagari and others have no letter case. Georgian
        // Mkhedruli counts as lower-case but is never capitalised.
        let hasCapitals = value.unicodeScalars.allSatisfy { scalar in
            guard scalar.properties.isAlphabetic else { return true }
            let isGeorgian = (0x10D0...0x10FF).contains(scalar.value)
            return scalar.properties.isCased && !isGeorgian
        }
        return hasCapitals ? value[index] : nil
    }

    @Test func translationsStartUpperCaseWhenEnglishDoes() throws {
        var offenders: [String] = []
        for path in Self.catalogPaths {
            let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent(path))
            let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let strings = try #require(root["strings"] as? [String: Any])
            #expect(!strings.isEmpty)

            for (key, rawEntry) in strings.sorted(by: { $0.key < $1.key }) where !Self.literalSyntaxKeys.contains(key) {
                guard let localizations = (rawEntry as? [String: Any])?["localizations"] as? [String: Any] else { continue }
                let values = localizations.compactMapValues { localization in
                    ((localization as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
                }
                guard let english = values["en"], Self.sentenceStart(of: english)?.isUppercase == true else { continue }

                let lowerCase = values.keys.sorted().filter { locale in
                    guard locale != "en", !Self.pendingLocales.contains(locale), let value = values[locale] else { return false }
                    return Self.sentenceStart(of: value)?.isLowercase == true
                }
                if !lowerCase.isEmpty {
                    offenders.append("\(path) \(key): \(lowerCase.joined(separator: ", "))")
                }
            }
        }
        #expect(
            offenders.isEmpty,
            """
            These translations start lower-case where the English value starts upper-case:
            \(offenders.joined(separator: "\n"))
            """
        )
    }

    @Test func sentenceStartSkipsValuesThatAreNotSentences() {
        #expect(Self.sentenceStart(of: "Mesh") == "M")
        #expect(Self.sentenceStart(of: "✓ gespeichert") == "g")
        #expect(Self.sentenceStart(of: "• tryck här") == "t")
        // Placeholders, commands, links and fixed lower-case names.
        #expect(Self.sentenceStart(of: "%@ joined") == nil)
        #expect(Self.sentenceStart(of: "/pay <token>") == nil)
        #expect(Self.sentenceStart(of: "#mesh") == nil)
        #expect(Self.sentenceStart(of: "24h left") == nil)
        #expect(Self.sentenceStart(of: "bitchat requires Bluetooth") == nil)
        #expect(Self.sentenceStart(of: "iOS removes the alert") == nil)
        // Scripts without capitals, even when a Latin word comes first.
        #expect(Self.sentenceStart(of: "meshブリッジング") == nil)
        #expect(Self.sentenceStart(of: "مطلوب Bluetooth") == nil)
        #expect(Self.sentenceStart(of: "ქართული") == nil)
    }
}
