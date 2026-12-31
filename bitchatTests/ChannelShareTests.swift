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
        #expect(text.contains("https://apps.apple.com/us/app/bitchat-mesh/id6748219622"))
        #expect(text.contains("https://play.google.com/store/apps/details?id=com.bitchat.droid"))
        #expect(!text.lowercased().contains("i'm in"))
    }

    /// The deep link, both store links, and the standalone `#geohash` token in
    /// a channel invite must survive link/hashtag detection across every locale.
    /// Prefix letters glued directly onto `#u4pru` (such as Amharic `የ#u4pru` or
    /// Japanese `の#u4pru`) fail `ChatMessageFormatter.isStandaloneHashtag`.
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
            #expect(links.contains(ChannelShare.appStoreURL), "\(locale): App Store link not intact in \(links)")
            #expect(links.contains(ChannelShare.playStoreURL), "\(locale): Google Play link not intact in \(links)")
            #expect(
                Self.allHashtagsAreStandalone("#u4pru", in: text),
                "\(locale): #u4pru is glued to a non-whitespace prefix in '\(text)'"
            )
        }
    }

    /// Every locale's `friend_invite.share_payload` must preserve the invite URL
    /// and both store URLs under `NSDataDetector` (no RTL BiDi-isolate truncation)
    /// and round-trip through `FriendInvite.parse(from:)`, including when an
    /// external RTL app wraps a pasted link in BiDi isolate marks (`U+2068…U+2069`).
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
            #expect(links.contains(ChannelShare.appStoreURL), "\(locale): App Store link not intact in \(links)")
            #expect(links.contains(ChannelShare.playStoreURL), "\(locale): Google Play link not intact in \(links)")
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

    @Test func crossPlatformFriendInviteAndChannelShareGoldenVectors() throws {
        let noisePublicKey = Data((1...32).map(UInt8.init))
        let ed25519PrivateKey = try Curve25519.Signing.PrivateKey(
            rawRepresentation: Data((33...64).map(UInt8.init))
        )
        let signingPublicKey = ed25519PrivateKey.publicKey.rawRepresentation
        let nostrIdentity = try NostrIdentity(
            privateKeyData: Data((65...96).map(UInt8.init))
        )
        let schnorrKey = try nostrIdentity.schnorrSigningKey()
        let bindingDigest = FriendInvite.bindingDigest(
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey
        )
        let bindingSignature = try schnorrKey.sign(
            message: Array(bindingDigest),
            auxiliaryRand: [UInt8](repeating: 0, count: 32)
        )
        let edDigest = try #require(
            FriendInvite.ed25519BindingDigest(
                noisePublicKey: noisePublicKey,
                signingPublicKey: signingPublicKey,
                nostrNpub: nostrIdentity.npub
            )
        )
        let edSignature = try #require(
            Base64URLCoding.decode("qqUxc1hcLEciYiIjRXkFn4_qLPs8TIL2Oa2en6kp4LM5DlVbcSWO4cmECtRvg9AlV1lTZ8M4q81PfVSgz2BRCQ")
        )
        let freshCryptoKitSig = try ed25519PrivateKey.signature(for: edDigest)
        #expect(
            FriendInvite.verifyEd25519Binding(
                noisePublicKey: noisePublicKey,
                signingPublicKey: signingPublicKey,
                nostrNpub: nostrIdentity.npub,
                signature: freshCryptoKitSig
            )
        )

        let invite = FriendInvite(
            nickname: "alice & bob",
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            nostrNpub: nostrIdentity.npub,
            bindingSignature: bindingSignature,
            ed25519BindingSignature: edSignature
        )
        let universalURL = try #require(invite.universalURL?.absoluteString)
        let legacyQueryURL = try #require(invite.universalURL(useFragment: false)?.absoluteString)
        let deepLinkURL = try #require(invite.deepLinkURL?.absoluteString)
        let fullAcceptance = invite.favoriteAcceptancePayload(includeEd25519Binding: true)
        let meshAcceptance = invite.favoriteAcceptancePayload(includeEd25519Binding: false)

        let expectedUniversalURL = "https://bitchat.free/invite#v=1&n=alice%20%26%20bob&k=AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA&s=5_FioQvsVZr-oZXk3OhLaVaNXSywlj60RsBoXisX8vA&p=npub10slsg2tkssm6jsh3sx80zctvvzdh5mv23hfytcteerqg8rnaz6wsvj0ehv&b=brS-4XuVdXA0yxhqXyZg__15Sj6NQPfrj8TOU2vfOHR8tBTF6StqyyOXgk-FqddZmfYMuWBf3eXYv77nmQ2IhA&e=qqUxc1hcLEciYiIjRXkFn4_qLPs8TIL2Oa2en6kp4LM5DlVbcSWO4cmECtRvg9AlV1lTZ8M4q81PfVSgz2BRCQ"
        let expectedLegacyURL = "https://bitchat.free/invite?v=1&n=alice%20%26%20bob&k=AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA&s=5_FioQvsVZr-oZXk3OhLaVaNXSywlj60RsBoXisX8vA&p=npub10slsg2tkssm6jsh3sx80zctvvzdh5mv23hfytcteerqg8rnaz6wsvj0ehv&b=brS-4XuVdXA0yxhqXyZg__15Sj6NQPfrj8TOU2vfOHR8tBTF6StqyyOXgk-FqddZmfYMuWBf3eXYv77nmQ2IhA&e=qqUxc1hcLEciYiIjRXkFn4_qLPs8TIL2Oa2en6kp4LM5DlVbcSWO4cmECtRvg9AlV1lTZ8M4q81PfVSgz2BRCQ"
        let expectedDeepLinkURL = "bitchat://invite?v=1&n=alice%20%26%20bob&k=AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA&s=5_FioQvsVZr-oZXk3OhLaVaNXSywlj60RsBoXisX8vA&p=npub10slsg2tkssm6jsh3sx80zctvvzdh5mv23hfytcteerqg8rnaz6wsvj0ehv&b=brS-4XuVdXA0yxhqXyZg__15Sj6NQPfrj8TOU2vfOHR8tBTF6StqyyOXgk-FqddZmfYMuWBf3eXYv77nmQ2IhA&e=qqUxc1hcLEciYiIjRXkFn4_qLPs8TIL2Oa2en6kp4LM5DlVbcSWO4cmECtRvg9AlV1lTZ8M4q81PfVSgz2BRCQ"
        let expectedFullAcceptance = "[FAVORITED]:npub10slsg2tkssm6jsh3sx80zctvvzdh5mv23hfytcteerqg8rnaz6wsvj0ehv:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA:5_FioQvsVZr-oZXk3OhLaVaNXSywlj60RsBoXisX8vA:brS-4XuVdXA0yxhqXyZg__15Sj6NQPfrj8TOU2vfOHR8tBTF6StqyyOXgk-FqddZmfYMuWBf3eXYv77nmQ2IhA:ed25519=qqUxc1hcLEciYiIjRXkFn4_qLPs8TIL2Oa2en6kp4LM5DlVbcSWO4cmECtRvg9AlV1lTZ8M4q81PfVSgz2BRCQ"
        let expectedMeshAcceptance = "[FAVORITED]:npub10slsg2tkssm6jsh3sx80zctvvzdh5mv23hfytcteerqg8rnaz6wsvj0ehv:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA:5_FioQvsVZr-oZXk3OhLaVaNXSywlj60RsBoXisX8vA:brS-4XuVdXA0yxhqXyZg__15Sj6NQPfrj8TOU2vfOHR8tBTF6StqyyOXgk-FqddZmfYMuWBf3eXYv77nmQ2IhA"

        #expect(bindingDigest.hexEncodedString() == "e255150552b5e904c2cab083119b5b0951214d19716b2c866da31f53ecc0e399")
        #expect(edDigest.hexEncodedString() == "979be2b504417f6d46083d1902f47062641cbf66f493bb73e07295c81535129f")
        #expect(universalURL == expectedUniversalURL)
        #expect(legacyQueryURL == expectedLegacyURL)
        #expect(deepLinkURL == expectedDeepLinkURL)
        #expect(fullAcceptance == expectedFullAcceptance)
        #expect(meshAcceptance == expectedMeshAcceptance)

        #expect(invite.hasVerifiedEd25519Binding)
        #expect(FriendInvite.parse(from: universalURL) == invite)
        #expect(FriendInvite.parse(from: legacyQueryURL) == invite)
        #expect(FriendInvite.parse(from: deepLinkURL) == invite)
        #expect(
            FriendInvite.parseFavoriteAcceptancePayload(
                fullAcceptance,
                expectedSenderPubkeyHex: nostrIdentity.publicKeyHex,
                nickname: "alice & bob"
            ) == invite
        )
        #expect(meshAcceptance.utf8.count == 250)
        #expect(fullAcceptance.utf8.count == 345)
    }

    private static func allHashtagsAreStandalone(_ hashtag: String, in content: String) -> Bool {
        var searchStart = content.startIndex
        var found = false
        while let range = content.range(of: hashtag, range: searchStart..<content.endIndex) {
            if range.lowerBound != content.startIndex,
               !content[content.index(before: range.lowerBound)].isWhitespace { return false }
            found = true
            searchStart = range.upperBound
        }
        return found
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
