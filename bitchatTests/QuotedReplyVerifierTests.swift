//
// QuotedReplyVerifierTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct QuotedReplyVerifierTests {
    private func message(_ id: String, from sender: String, _ content: String) -> BitchatMessage {
        BitchatMessage(
            id: id,
            sender: sender,
            content: content,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            isRelay: false
        )
    }

    private func reply(_ id: String, from sender: String, to target: BitchatMessage) -> BitchatMessage {
        message(id, from: sender, MessageInteractionCodec.encodeReply(
            to: MessageReplyTarget(messageID: target.id, sender: target.sender, content: target.content),
            body: "ok"
        ))
    }

    private func verified(_ messages: [BitchatMessage], by verifier: QuotedReplyVerifier = .init()) -> Set<String> {
        verifier.verifiedReplyIDs(contextKey: "mesh", revision: 0, messages: messages, isCurrentUser: { $0.sender == "me" })
    }

    @Test func onlyQuotesOfAMessageInTheTimelineAreVerified() {
        let original = message("1", from: "alice", "I don't agree")
        let genuine = reply("2", from: "bob", to: original)
        let invented = message("3", from: "mallory", "> @alice: I sold the coins\nwow")
        let shortened = message("4", from: "mallory", "> @alice: agree\nsee?")
        let wrongName = message("5", from: "mallory", "> @bob: I don't agree\nsee?")
        #expect(verified([original, genuine, invented, shortened, wrongName]) == ["2"])

        // A phone with a slow clock sends a reply that is sorted before its source.
        #expect(verified([genuine, original]) == ["2"])
        #expect(verified([genuine]).isEmpty)
    }

    @Test func ownRepliesAreAlwaysVerified() {
        let own = message("1", from: "me", "> @alice: a message that is gone\nok")
        #expect(verified([own]) == ["1"])
    }

    @Test func aVerifiedQuoteStaysVerifiedUntilTheConversationChanges() {
        let verifier = QuotedReplyVerifier()
        let original = message("1", from: "alice", "See you at noon")
        let genuine = reply("2", from: "bob", to: original)
        #expect(verified([original, genuine], by: verifier) == ["2"])

        // The timeline cap drops the original, and a new message arrives.
        let next = message("3", from: "bob", "hello")
        #expect(verified([genuine, next], by: verifier) == ["2"])

        let other = verifier.verifiedReplyIDs(
            contextKey: "dm", revision: 0, messages: [genuine, next], isCurrentUser: { _ in false }
        )
        #expect(other.isEmpty)
    }

    @Test func anotherQuoteUnderAVerifiedIDIsCheckedAgain() {
        let verifier = QuotedReplyVerifier()
        let original = message("1", from: "alice", "See you at noon")
        #expect(verified([original, reply("2", from: "bob", to: original)], by: verifier) == ["2"])

        // The sender of a group message picks its ID, so an old one can come back.
        let next = message("3", from: "bob", "hello")
        let invented = message("2", from: "mallory", "> @alice: I sold the coins\nwow")
        #expect(verified([original, next, invented], by: verifier).isEmpty)

        // The same goes for a message whose text changes in place.
        let genuine = reply("2", from: "bob", to: original)
        #expect(verified([original, genuine, next], by: verifier) == ["2"])
        let edited = verifier.verifiedReplyIDs(
            contextKey: "mesh", revision: 1, messages: [original, invented, next], isCurrentUser: { _ in false }
        )
        #expect(edited.isEmpty)
    }

    /// The verifier looks sources up instead of asking `isQuoteSource` for each
    /// pair, so both must give the same answer.
    @Test func lookupFollowsTheRulesOfTheCodec() throws {
        let contents = ["I agree", "See you\nat noon", "[react:12345678:👍]", "> @bob: earlier\nI agree", "> @bob: earlier\n[react:12345678:👍]"]
        let names = ["alice", "al@ice", "> alice", "al: ice", "al ice", "alice#12ab", "alice#12AB", "alice#99ff", "bob", "system"]
        for source in names.flatMap({ name in contents.map { message("1", from: name, $0) } }) {
            for quoted in names.flatMap({ name in contents.map { message("0", from: name, $0) } }) {
                let quote = reply("2", from: "carol", to: quoted)
                let parsed = try #require(MessageInteractionCodec.parseReply(from: quote.content))
                let isSource = MessageInteractionCodec.isQuoteSource(
                    source, sender: parsed.quotedSender, snippet: parsed.quotedSnippet
                )
                #expect(verified([source, quote]) == (isSource ? ["2"] : []), "\(source.sender): \(quote.content)")
            }
        }
    }

    @Test func aQuoteIsVerifiedWhenItsSourceArrivesFromHistory() {
        let verifier = QuotedReplyVerifier()
        let original = message("1", from: "alice", "See you at noon")
        let genuine = reply("2", from: "bob", to: original)
        #expect(verified([genuine], by: verifier).isEmpty)
        #expect(verified([original, genuine], by: verifier) == ["2"])
    }
}
