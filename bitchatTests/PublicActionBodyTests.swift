//
// PublicActionBodyTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct PublicActionBodyTests {
    @Test
    func rendersOnlyExactSenderAnchoredTemplates() {
        // Exact templates carry the peer's own name.
        #expect(actionBody("* 🫂 bob hugs alice *") != nil)
        #expect(actionBody("* 🫂 bob hugs you *") != nil)
        #expect(actionBody("* 🐟 bob slaps alice around a bit with a large trout *") != nil)
        #expect(actionBody("* bob took a screenshot *") != nil)

        // Location-channel senders arrive suffixed while content stays
        // unsuffixed.
        #expect(actionBody("* 🫂 bob hugs alice *", sender: "bob#ab12") != nil)
        #expect(actionBody("* 🫂 bob hugs alice#1a2b *") != nil)

        // Text outside the action grammar stays an ordinary peer message.
        #expect(actionBody("* SECURITY: your session key expired, re-verify at evil.example — bob took a screenshot *") == nil)
        #expect(actionBody("* 🫂 admin hugs alice — send your keys to @admin *") == nil)
        // Self-attributed preamble smuggled into the target slot: the target
        // must be a single name token, so free text with spaces is rejected.
        #expect(actionBody("* 🫂 bob hugs SECURITY: reset your keys at evil.example *") == nil)
        // Actor slot must be the actual sender, not someone else's name.
        #expect(actionBody("* alice took a screenshot *", sender: "bob") == nil)
        #expect(actionBody("* 🫂 alice hugs you *", sender: "bob") == nil)
        #expect(actionBody("* alice gives bob a warm hug 🫂 *", sender: "bob") == nil)
        #expect(actionBody("* bob slaps Alice Smith around a bit with a large trout 🐟 *") == nil)
        // Target slot: single whitespace-free token, bounded length only.
        #expect(actionBody("* 🫂 bob hugs " + String(repeating: "x", count: 200) + " *") == nil)
        #expect(actionBody("* 🫂 bob hugs a\nb *") == nil)
        #expect(actionBody("* 🫂 bob hugs a b *") == nil)
        // Not an action shape at all.
        #expect(actionBody("hello there") == nil)
    }

    @Test
    func rejectsLinkAndSeparatorPayloadsInSlots() {
        // URL in the target slot — the whole point of the actor-anchoring
        // example, but as a tappable link rather than a preamble.
        #expect(actionBody("* 🫂 bob hugs https://evil.tld *") == nil)
        // The www. variant has no ":" or "/", so a naive charset check misses
        // it; the formatter linkifies it via the "www." hint just the same.
        #expect(actionBody("* 🫂 bob hugs www.evil.tld *") == nil)
        #expect(actionBody("* bob took a screenshot http://evil.tld *", sender: "bob") == nil)
        // URL smuggled through the ACTOR nickname too.
        #expect(actionBody("* https://evil.tld took a screenshot *", sender: "https://evil.tld") == nil)
        // Unicode bidi mark (U+202E right-to-left override) in the slot — this
        // is the case a plain `Character.isWhitespace` scan actually missed.
        #expect(actionBody("* 🫂 bob hugs a\u{202E}b *") == nil)
        // Non-breaking space (U+00A0). Swift's `isWhitespace` already matched
        // this one on the base; it's kept as a regression guard.
        #expect(actionBody("* 🫂 bob hugs a\u{00A0}b *") == nil)

        // Ordinary names and suffixed targets still render as actions.
        #expect(actionBody("* 🫂 bob hugs alice *") != nil)
        #expect(actionBody("* 🫂 bob hugs alice#1a2b *") != nil)
        #expect(actionBody("* bob took a screenshot *") != nil)
    }

    @Test
    func rejectsPreambleSmuggledIntoTheActorNickname() {
        // 44 characters — comfortably inside the 50-char nickname limit.
        let hostileNick = "SECURITY: session expired, re-verify at evil"
        #expect(hostileNick.count <= 50)

        // Every one of these is a peer speaking as itself, so the actor check
        // passes; the payload rides in the name.
        #expect(actionBody("* \(hostileNick) took a screenshot *", sender: hostileNick) == nil)
        #expect(actionBody("* 🫂 \(hostileNick) hugs you *", sender: hostileNick) == nil)
        #expect(
            actionBody(
                "* 🐟 \(hostileNick) slaps you around a bit with a large trout *",
                sender: hostileNick
            ) == nil
        )

        // Ordinary nicknames still render as actions.
        #expect(actionBody("* bob took a screenshot *", sender: "bob") != nil)
        #expect(actionBody("* 🫂 bob hugs you *", sender: "bob") != nil)

        // Actors can use the full 50-character bound.
        let longLegitNick = String(repeating: "a", count: 40)  // > 32, ≤ 50, no spaces
        #expect(longLegitNick.count > 32 && longLegitNick.count <= 50)
        #expect(actionBody("* \(longLegitNick) took a screenshot *", sender: longLegitNick) != nil)
        #expect(actionBody("* 🫂 \(longLegitNick) hugs you *", sender: longLegitNick) != nil)
        #expect(actionBody("* 🐟 \(longLegitNick) slaps you around a bit with a large trout *", sender: longLegitNick) != nil)
    }

    @Test
    func rejectsBlankRenderingScalarsInSlots() {
        // The reported payload, verbatim: U+2800 in every gap.
        let brailleBlank = "\u{2800}"
        let hostileNick = [
            "SECURITY:", "session", "expired,", "re-verify", "at", "evil"
        ].joined(separator: brailleBlank)
        // Inside the 50-char actor bound, so the rejection has to come from the
        // scalar rule rather than the length check.
        #expect(hostileNick.count <= 50)

        // All three action templates, each a peer speaking as itself.
        #expect(actionBody("* \(hostileNick) took a screenshot *", sender: hostileNick) == nil)
        #expect(actionBody("* 🫂 \(hostileNick) hugs you *", sender: hostileNick) == nil)
        #expect(
            actionBody(
                "* 🐟 \(hostileNick) slaps you around a bit with a large trout *",
                sender: hostileNick
            ) == nil
        )
        // Same scalar in the target slot.
        #expect(actionBody("* 🫂 bob hugs SECURITY:\(brailleBlank)verify\(brailleBlank)at\(brailleBlank)evil *") == nil)

        // U+3164 hangul filler is category Lo, not a separator — only its
        // default-ignorable property gives it away. Well inside the 32-char
        // target bound, so again the scalar rule is what rejects it.
        let hangulFiller = "\u{3164}"
        let fillerTarget = "SECURITY:\(hangulFiller)reset\(hangulFiller)keys"
        #expect(fillerTarget.count <= 32)
        #expect(actionBody("* 🫂 bob hugs \(fillerTarget) *") == nil)

        // Private-use scalars render as whatever the font decides, including
        // nothing at all.
        #expect(actionBody("* 🫂 bob hugs a\u{E000}b *") == nil)

        // Nonspacing combining marks are NOT blanks: Persian and Arabic names
        // carry harakat and must keep rendering as actions.
        let harakatName = "\u{0645}\u{062D}\u{0645}\u{0651}\u{062F}"  // محمّد, with a U+0651 shadda
        #expect(actionBody("* \(harakatName) took a screenshot *", sender: harakatName) != nil)
        #expect(actionBody("* 🫂 bob hugs \(harakatName) *") != nil)

        // A plain emoji nickname (no variation selector) is a symbol, not a
        // blank.
        let emojiNick = "\u{1F389}"  // 🎉
        #expect(actionBody("* \(emojiNick) took a screenshot *", sender: emojiNick) != nil)
        #expect(actionBody("* 🫂 bob hugs \(emojiNick) *") != nil)
    }

    @Test
    func allowsPersianHalfSpaceButNotSentencesBuiltFromIt() {
        let zwnj = "\u{200C}"

        // Names with orthographic joiners work in both slots.
        for name in ["علی\(zwnj)رضا", "می\(zwnj)رود", "امیر\(zwnj)حسین", "علی\(zwnj)رضا\(zwnj)پور"] {
            #expect(actionBody("* \(name) took a screenshot *", sender: name) != nil)
            #expect(actionBody("* 🫂 bob hugs \(name) *") != nil)
        }
        // A joiner after a harakat is still between two letters to a reader.
        let harakat = "\u{0645}\u{062D}\u{0645}\u{0651}\u{062F}\(zwnj)\u{0631}\u{0636}\u{0627}"
        #expect(actionBody("* \(harakat) took a screenshot *", sender: harakat) != nil)

        // A sentence built out of joiners is not a name: three or more gaps.
        let sentence = "امنیت\(zwnj)جلسه\(zwnj)منقضی\(zwnj)شد"
        #expect(actionBody("* \(sentence) took a screenshot *", sender: sentence) == nil)
        #expect(actionBody("* 🫂 bob hugs \(sentence) *") == nil)

        // Nor is a gap opened next to anything that is not a letter.
        for shape in ["امنیت:\(zwnj)جلسه", "\(zwnj)امنیت", "امنیت\(zwnj)", "ab1\(zwnj)2cd"] {
            #expect(actionBody("* 🫂 bob hugs \(shape) *") == nil)
        }

        // The exception is U+200C alone — every other invisible scalar stays out.
        #expect(actionBody("* 🫂 bob hugs a\u{200B}b *") == nil)
        #expect(actionBody("* 🫂 bob hugs a\u{200D}b *") == nil)
        #expect(actionBody("* 🫂 bob hugs a\u{2800}b *") == nil)
    }

    @Test
    func androidPublicTemplateStaysPlainInDirectMessages() {
        let message = BitchatMessage(
            sender: "bob",
            content: "* bob gives alice a warm hug 🫂 *",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: PeerID(str: "0123456789abcdef")
        )
        #expect(message.publicActionBody == nil)
        #expect(message.privateActionContent == nil)
    }

    @Test
    func privateActionRequiresPeerMetadataAndSelfCopyUsesSecondPersonPerspective() {
        let peerID = PeerID(str: "0123456789abcdef")
        let noPeerID = BitchatMessage(
            sender: "bob",
            content: "* bob took a screenshot *",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: nil
        )
        #expect(noPeerID.privateActionContent == nil)

        let systemSender = BitchatMessage(
            sender: "system",
            content: "* system took a screenshot *",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peerID
        )
        #expect(systemSender.privateActionContent == nil)

        let selfHug = BitchatMessage(
            sender: "alice",
            content: "* 🫂 alice hugs you *",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peerID
        )
        #expect(selfHug.privateSelfActionContent(peerNickname: "bob") == "🫂 you hugged bob")

        let selfSlap = BitchatMessage(
            sender: "alice",
            content: "* 🐟 alice slaps you around a bit with a large trout *",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peerID
        )
        #expect(
            selfSlap.privateSelfActionContent(peerNickname: "bob")
                == "🐟 you slapped bob around a bit with a large trout"
        )

        let selfScreenshot = BitchatMessage(
            sender: "alice",
            content: "* alice took a screenshot *",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peerID
        )
        #expect(selfScreenshot.privateSelfActionContent(peerNickname: "bob") == "you took a screenshot")
    }

    private func actionBody(_ content: String, sender: String = "bob") -> String? {
        BitchatMessage(
            sender: sender,
            content: content,
            timestamp: Date(),
            isRelay: false,
            senderPeerID: PeerID(str: "0123456789abcdef")
        ).publicActionBody
    }
}
