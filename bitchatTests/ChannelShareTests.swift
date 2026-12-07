//
// ChannelShareTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CryptoKit
import Foundation
import Testing
@testable import bitchat

struct ChannelShareTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // bitchatTests
        .deletingLastPathComponent()  // repo root

    private static let nonLatinLocales: [String] = [
        "am", "ar", "be", "bg", "bn", "ckb", "el", "fa", "gu", "he",
        "hi", "ja", "ka", "kk", "km", "kn", "ko", "ml", "mr", "my",
        "ne", "pa", "ps", "ru", "si", "sr", "ta", "te", "th", "uk",
        "ur", "zh-HK", "zh-Hans", "zh-Hant"
    ]

    @Test func payloadIncludesGeohashDeepLinkAndStoreURL() {
        let text = ChannelShare.payload(forGeohash: "u4pru")
        #expect(text.contains("#u4pru"))
        #expect(text.contains("bitchat://geohash/u4pru"))
        #expect(text.contains(ChannelShare.appStoreURL))
        #expect(!text.lowercased().contains("i'm in"))
    }

    /// Both links and the standalone `#geohash` token in a channel invite must
    /// survive link/hashtag detection across every locale. Prefix letters glued
    /// directly onto `#u4pru` (such as Amharic `የ#u4pru` or Japanese `の#u4pru`)
    /// fail `ChatMessageFormatter.isStandaloneHashtag`.
    @Test func everyLocaleKeepsBothInviteLinksIntact() throws {
        let formats = try Self.catalogFormats(
            forKey: "channel.share.payload",
            relativePath: "bitchat/Localizable.xcstrings"
        )
        #expect(formats.count > 1, "catalog should carry more locales than the source language")
        let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        for (locale, format) in formats.sorted(by: { $0.key < $1.key }) {
            let text = ChannelShare.payload(forGeohash: "u4pru", format: format)
            let links = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
                .compactMap { $0.url?.absoluteString }
            #expect(links.contains("bitchat://geohash/u4pru"), "\(locale): deep link not intact in \(links)")
            #expect(links.contains(ChannelShare.appStoreURL), "\(locale): store link not intact in \(links)")
            #expect(
                Self.hasStandaloneHashtag("#u4pru", in: text),
                "\(locale): #u4pru is glued to a non-whitespace prefix in '\(text)'"
            )
        }
    }

    /// Every locale's `friend_invite.share_payload` must preserve both URLs
    /// under `NSDataDetector` (no RTL BiDi-isolate truncation) and round-trip
    /// through `FriendInvite.parse(from:)`, including when an external RTL app
    /// wraps a pasted link in BiDi isolate marks (`U+2068…U+2069`).
    @Test func everyLocaleKeepsFriendInviteLinksIntactAndParsable() throws {
        let noiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let signingKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let nostrIdentity = try NostrIdentity.generate()
        let invite = try #require(
            FriendInvite.makeSigned(
                nickname: "alice",
                noisePublicKey: noiseKey,
                signingPublicKey: signingKey,
                nostrIdentity: nostrIdentity
            )
        )
        let inviteLink = try #require(invite.universalURL?.absoluteString)

        let formats = try Self.catalogFormats(
            forKey: "friend_invite.share_payload",
            relativePath: "bitchat/Localizable.xcstrings"
        )
        #expect(formats.count > 1)
        let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

        for (locale, format) in formats.sorted(by: { $0.key < $1.key }) {
            let text = FriendInvite.sharePayloadText(
                nickname: invite.nickname,
                link: inviteLink,
                format: format
            )
            let links = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
                .compactMap { $0.url?.absoluteString }
            #expect(links.contains(inviteLink), "\(locale): invite link not intact in \(links)")
            #expect(links.contains(ChannelShare.appStoreURL), "\(locale): store link not intact in \(links)")
            #expect(FriendInvite.parse(from: text) == invite, "\(locale): invite failed to round-trip from share text")
        }

        let bidiWrapped = "\u{2068}\(inviteLink)\u{2069}"
        #expect(FriendInvite.parse(from: bidiWrapped) == invite)
        #expect(FriendInvite.parse(from: "سلام \(bidiWrapped)!") == invite)
    }

    @Test func extensionCatalogsContainNoVerbatimEnglishInNonLatinLocales() throws {
        for relativePath in [
            "bitchatShareExtension/Localization/Localizable.xcstrings",
            "bitchatNotificationServiceExtension/Localization/Localizable.xcstrings"
        ] {
            let strings = try Self.loadStrings(relativePath: relativePath)
            var offenders: [String] = []
            for (key, rawEntry) in strings.sorted(by: { $0.key < $1.key }) {
                guard let entry = rawEntry as? [String: Any],
                      entry["shouldTranslate"] as? Bool != false,
                      let locs = entry["localizations"] as? [String: Any],
                      let enUnit = (locs["en"] as? [String: Any])?["stringUnit"] as? [String: Any],
                      let enValue = enUnit["value"] as? String
                else { continue }
                let normalizedEn = enValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let hits = Self.nonLatinLocales.filter { locale in
                    guard let unit = (locs[locale] as? [String: Any])?["stringUnit"] as? [String: Any],
                          let val = unit["value"] as? String
                    else { return false }
                    return val.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedEn
                }
                if !hits.isEmpty {
                    offenders.append("\(relativePath) \(key): \(hits.joined(separator: ", "))")
                }
            }
            #expect(offenders.isEmpty, "Verbatim English in non-Latin extension locales:\n\(offenders.joined(separator: "\n"))")
        }
    }

    @Test func sinhalaPluralCatalogDistinguishesSingularAndPlural() throws {
        let strings = try Self.loadStrings(relativePath: "bitchat/Resources/LocalizablePlurals.xcstrings")
        #expect(!strings.isEmpty)
        for (key, rawEntry) in strings.sorted(by: { $0.key < $1.key }) {
            let entry = try #require(rawEntry as? [String: Any])
            let locs = try #require(entry["localizations"] as? [String: Any])
            let si = try #require(locs["si"] as? [String: Any])
            let subs = try #require(si["substitutions"] as? [String: Any])
            for (subName, rawSub) in subs {
                let sub = try #require(rawSub as? [String: Any])
                let variations = try #require(sub["variations"] as? [String: Any])
                let plural = try #require(variations["plural"] as? [String: Any])
                let one = try #require(((plural["one"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String)
                let other = try #require(((plural["other"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String)
                #expect(one != other, "Sinhala plural '\(key).\(subName)' uses identical text for one and other: '\(one)'")
                #expect(!one.contains("පුද්ගලයන්"), "Sinhala singular '\(key).\(subName)' still uses plural noun පුද්ගලයන්: '\(one)'")
            }
        }
    }

    @Test func precisionWarningStartsAtNeighborhood() {
        #expect(!ChannelShare.shouldWarn(forGeohash: "u4pru")) // city = 5
        #expect(ChannelShare.shouldWarn(forGeohash: "u4pruy")) // neighborhood = 6
        #expect(ChannelShare.shouldWarn(forGeohash: "u4pruyzd"))
    }

    private static func hasStandaloneHashtag(_ hashtag: String, in content: String) -> Bool {
        var searchStart = content.startIndex
        while let range = content.range(of: hashtag, range: searchStart..<content.endIndex) {
            let isStandaloneStart: Bool
            if range.lowerBound == content.startIndex {
                isStandaloneStart = true
            } else {
                let previous = content[content.index(before: range.lowerBound)]
                isStandaloneStart = previous.isWhitespace || previous.isNewline
            }
            if isStandaloneStart {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func loadStrings(relativePath: String) throws -> [String: Any] {
        let catalogURL = repoRoot.appendingPathComponent(relativePath)
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
        return try #require(root["strings"] as? [String: Any])
    }

    private static func catalogFormats(forKey key: String, relativePath: String) throws -> [String: String] {
        let strings = try loadStrings(relativePath: relativePath)
        let entry = try #require(strings[key] as? [String: Any])
        let localizations = try #require(entry["localizations"] as? [String: [String: Any]])
        return try localizations.mapValues { localization in
            let unit = try #require(localization["stringUnit"] as? [String: Any])
            return try #require(unit["value"] as? String)
        }
    }
}
