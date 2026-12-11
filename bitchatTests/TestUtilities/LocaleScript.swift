//
// LocaleScript.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// Script lookups shared by the localization tests.
enum LocaleScript {
    /// The codes in `locales` whose default script is not Latin, sorted.
    ///
    /// The script comes from Foundation's likely-subtag data (`sr` is
    /// Cyrillic, `uz` is Latin, `zh-HK` is Traditional Han), so a locale
    /// added to a catalog is classified without editing a list in a test.
    /// A code Foundation cannot place counts as non-Latin: a guard that runs
    /// for one locale too many fails loudly, and one that skips a locale
    /// does not fail at all.
    static func nonLatin(among locales: some Sequence<String>) -> [String] {
        locales.filter { code in
            let maximal = Locale.Language(identifier: code).maximalIdentifier
            return Locale.Language(identifier: maximal).script != .latin
        }
        .sorted()
    }
}
