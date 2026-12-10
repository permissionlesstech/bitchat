import Foundation
import os

/// Loads non-plural UI localizations on demand from `Localizations.zlib`
/// (generated from `Localizable.xcstrings` at Xcode build time), keeping only
/// the active locale and English fallback in memory instead of shipping 61
/// uncompressed `.lproj/Localizable.strings` files.
///
/// Supports both:
/// - **BL10 per-locale container** (fast path): independently raw-deflated
///   `keys` + per-locale string tables, so cold launch decompresses & parses
///   only 1–2 locales (~55–85 KB) instead of all 61 (~3.13 MB).
/// - **Legacy single-blob JSON** (transparent fallback for older fixtures/builds).
final class CompressedLocalizations: @unchecked Sendable {
    static let shared = CompressedLocalizations(bundle: .main)

    private static let containerMagic: UInt32 = 0x424C_3130 // "BL10"

    private struct LegacyPayload: Decodable {
        let k: [String]
        let l: [String: [String]]
    }

    private struct ContainerSlice: Decodable {
        let o: Int
        let n: Int
    }

    private struct ContainerIndex: Decodable {
        let k: ContainerSlice
        let l: [String: ContainerSlice]
    }

    private let activeTable: [String: String]?
    private let fallbackTable: [String: String]?
    private let resolvedFallbackCache = OSAllocatedUnfairLock(initialState: [String: String]())

    convenience init(
        bundle: Bundle,
        defaults: UserDefaults = .standard,
        domainName: String? = nil
    ) {
        if let url = bundle.url(forResource: "Localizations", withExtension: "zlib"),
           let compressed = try? Data(contentsOf: url, options: .mappedIfSafe) {
            let preferred = AppLanguageSettings.preferredLookupLanguages(
                defaults: defaults,
                domainName: domainName
            )
            self.init(compressedData: compressed, preferredLanguages: preferred)
        } else {
            self.init(activeTable: nil, fallbackTable: nil)
        }
    }

    convenience init(compressedData: Data, preferredLanguages: [String]? = nil) {
        if let tables = Self.loadFromPerLocaleContainer(compressedData, preferredLanguages: preferredLanguages) {
            self.init(activeTable: tables.active, fallbackTable: tables.fallback)
            return
        }

        guard let raw = Self.decompress(compressedData),
              let payload = try? JSONDecoder().decode(LegacyPayload.self, from: raw)
        else {
            self.init(activeTable: nil, fallbackTable: nil)
            return
        }

        let selected = Self.selectLocale(
            from: Array(payload.l.keys),
            preferredLanguages: preferredLanguages
        )
        let active = Self.buildDictionary(keys: payload.k, values: payload.l[selected])
        let fallback = selected == "en"
            ? nil
            : Self.buildDictionary(keys: payload.k, values: payload.l["en"])
        self.init(activeTable: active, fallbackTable: fallback)
    }

    private init(activeTable: [String: String]?, fallbackTable: [String: String]?) {
        self.activeTable = activeTable
        self.fallbackTable = fallbackTable
    }

    func lookup(_ key: String) -> String? {
        if let value = activeTable?[key], !value.isEmpty {
            return value
        }
        if let fallback = fallbackTable?[key], !fallback.isEmpty {
            return fallback
        }
        return nil
    }

    func cachedBundleFallback(for key: String, resolve: () -> String) -> String {
        if let cached = resolvedFallbackCache.withLock({ $0[key] }) {
            return cached
        }
        let value = resolve()
        resolvedFallbackCache.withLock { $0[key] = value }
        return value
    }

    private static func selectLocale(from available: [String], preferredLanguages: [String]?) -> String {
        if let preferredLanguages {
            return Bundle.preferredLocalizations(
                from: available,
                forPreferences: preferredLanguages
            ).first ?? "en"
        }
        return Bundle.preferredLocalizations(from: available).first ?? "en"
    }

    private static func loadFromPerLocaleContainer(
        _ data: Data,
        preferredLanguages: [String]?
    ) -> (active: [String: String]?, fallback: [String: String]?)? {
        guard data.count >= 8 else { return nil }
        let (magic, indexLen): (UInt32, Int) = data.withUnsafeBytes { raw in
            (
                raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian,
                Int(raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian)
            )
        }
        guard magic == containerMagic, indexLen > 0, 8 + indexLen <= data.count else {
            return nil
        }
        let indexEnd = 8 + indexLen
        let indexSlice = data.subdata(in: 8..<indexEnd)
        let decoder = JSONDecoder()
        guard let index = try? decoder.decode(ContainerIndex.self, from: indexSlice) else {
            return nil
        }

        func decodeStringArray(_ slice: ContainerSlice) -> [String]? {
            let start = indexEnd + slice.o
            let end = start + slice.n
            guard slice.o >= 0, slice.n > 0, end <= data.count else { return nil }
            let compressed = data.subdata(in: start..<end)
            guard let raw = decompress(compressed) else { return nil }
            return try? decoder.decode([String].self, from: raw)
        }

        guard let keys = decodeStringArray(index.k) else { return nil }
        let selected = selectLocale(
            from: Array(index.l.keys),
            preferredLanguages: preferredLanguages
        )
        let activeValues = index.l[selected].flatMap(decodeStringArray)
        let active = buildDictionary(keys: keys, values: activeValues)
        let fallback: [String: String]?
        if selected == "en" {
            fallback = nil
        } else {
            let enValues = index.l["en"].flatMap(decodeStringArray)
            fallback = buildDictionary(keys: keys, values: enValues)
        }
        return (active, fallback)
    }

    private static func decompress(_ data: Data) -> Data? {
        try? (data as NSData).decompressed(using: .zlib) as Data
    }

    private static func buildDictionary(keys: [String], values: [String]?) -> [String: String]? {
        guard let values, values.count == keys.count else { return nil }
        var dict: [String: String] = [:]
        dict.reserveCapacity(keys.count)
        for index in keys.indices {
            let value = values[index]
            if !value.isEmpty {
                dict[keys[index]] = value
            }
        }
        return dict
    }
}

extension String {
    private static let missingLocalizationSentinel = "\u{0000}__bitchat_missing_l10n__"

    /// Resolves literal localization keys from `CompressedLocalizations` when
    /// running in the Xcode app bundle, falling back to `LocalizablePlurals`
    /// (native CLDR plural/substitution keys) and `Bundle.main`'s default table.
    init(localized key: StaticString, comment _: StaticString? = nil) {
        self = Self.resolveCompressedLocalization(key: key, defaultValue: nil)
    }

    init(
        localized key: StaticString,
        defaultValue: StaticString,
        comment _: StaticString? = nil
    ) {
        self = Self.resolveCompressedLocalization(key: key, defaultValue: defaultValue)
    }

    private static func resolveCompressedLocalization(
        key: StaticString,
        defaultValue: StaticString?
    ) -> String {
        let keyString = String(describing: key)
        if let resolved = CompressedLocalizations.shared.lookup(keyString) {
            return resolved
        }

        let cacheKey = defaultValue == nil ? keyString : "\(keyString)\u{0000}\(String(describing: defaultValue!))"
        return CompressedLocalizations.shared.cachedBundleFallback(for: cacheKey) {
            let plural = Bundle.main.localizedString(
                forKey: keyString,
                value: Self.missingLocalizationSentinel,
                table: "LocalizablePlurals"
            )
            if plural != Self.missingLocalizationSentinel {
                return plural
            }

            let standard = Bundle.main.localizedString(
                forKey: keyString,
                value: Self.missingLocalizationSentinel,
                table: nil
            )
            if standard != Self.missingLocalizationSentinel {
                return standard
            }

            if let defaultValue {
                return String(describing: defaultValue)
            }
            return keyString
        }
    }
}
