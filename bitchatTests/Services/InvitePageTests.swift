//
// InvitePageTests.swift
// bitchatTests
//
// Runs the script of `docs/universal-links/invite.html` on invite links. The
// page must forward every key, because the app decides which keys it needs.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import JavaScriptCore
import Testing
@testable import bitchat

struct InvitePageTests {
    private static let pageURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Services
        .deletingLastPathComponent()  // bitchatTests
        .deletingLastPathComponent()  // repo root
        .appendingPathComponent("docs/universal-links/invite.html")

    private let noiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
    private let signingKey = Curve25519.Signing.PrivateKey()

    @Test(arguments: [true, false])
    func pageKeepsEveryFriendInviteKey(useFragment: Bool) throws {
        let invite = try #require(FriendInvite.makeSigned(
            nickname: "alice & bob #1 = who?",
            noisePublicKey: noiseKey,
            signingPublicKey: signingKey.publicKey.rawRepresentation,
            nostrIdentity: NostrIdentity.generate(),
            signWithEd25519: { try? signingKey.signature(for: $0) }
        ))
        let link = try #require(invite.universalURL(useFragment: useFragment))

        let appLink = try Self.openInAppLink(for: link)

        #expect(appLink.scheme == "bitchat")
        #expect(FriendInvite.parse(url: appLink) == invite)
    }

    @Test(arguments: [true, false])
    func pageKeepsEveryCrewInviteKey(useFragment: Bool) throws {
        let group = BitchatGroup(
            groupID: Data(repeating: 0x22, count: BitchatGroup.groupIDLength),
            name: "Trail & Crew #1",
            epoch: 1,
            members: [],
            creatorFingerprint: noiseKey.sha256Fingerprint(),
            crewModeEnabled: true
        )
        let invite = try #require(CrewInvite.makeSigned(
            group: group,
            inviterNickname: "alice",
            inviterNoisePublicKey: noiseKey,
            inviterSigningPublicKey: signingKey.publicKey.rawRepresentation,
            inviterNostrIdentity: NostrIdentity.generate(),
            signWithEd25519: { try? signingKey.signature(for: $0) }
        ))
        let link = try #require(invite.universalURL(useFragment: useFragment))

        let appLink = try Self.openInAppLink(for: link)

        #expect(appLink.scheme == "bitchat")
        #expect(CrewInvite.parse(url: appLink) == invite)
    }

    /// A newer app can write a key that the live page has never seen.
    @Test(arguments: ["invite", "crew"])
    func pageForwardsUnknownKeys(route: String) throws {
        let link = try #require(URL(string: "https://bitchat.free/\(route)#b=signature&future=a%26b"))

        let appLink = try Self.openInAppLink(for: link)

        #expect(appLink.absoluteString == "bitchat://\(route)?b=signature&future=a%26b")
    }

    /// The link that the page puts behind "Open in bitchat" for `link`.
    private static func openInAppLink(for link: URL) throws -> URL {
        let page = try String(contentsOf: pageURL, encoding: .utf8)
        let start = try #require(page.range(of: "<script>"))
        let end = try #require(page.range(of: "</script>", range: start.upperBound..<page.endIndex))
        let components = try #require(URLComponents(url: link, resolvingAgainstBaseURL: false))
        let location = [
            "pathname": components.path,
            "hash": components.percentEncodedFragment.map { "#" + $0 } ?? "",
            "search": components.percentEncodedQuery.map { "?" + $0 } ?? ""
        ]

        let context = try #require(JSContext())
        context.setObject(location, forKeyedSubscript: "location" as NSString)
        context.evaluateScript("const button = {}; const document = { getElementById: () => button };")
        context.evaluateScript(String(page[start.upperBound..<end.lowerBound]))
        #expect(context.exception == nil)

        let href = try #require(context.evaluateScript("button.href")?.toString())
        return try #require(URL(string: href))
    }
}
