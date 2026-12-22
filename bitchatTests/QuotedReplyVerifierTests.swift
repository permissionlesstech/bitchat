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
        verifier.verifiedReplyIDs(contextKey: "mesh", messages: messages, isCurrentUser: { $0.sender == "me" })
    }

    @Test func onlyQuotesOfAnEarlierMessageAreVerified() {
        let original = message("1", from: "alice", "I don't agree")
        let genuine = reply("2", from: "bob", to: original)
        let invented = message("3", from: "mallory", "> @alice: I sold the coins\nwow")
        let shortened = message("4", from: "mallory", "> @alice: agree\nsee?")
        let wrongName = message("5", from: "mallory", "> @bob: I don't agree\nsee?")
        #expect(verified([original, genuine, invented, shortened, wrongName]) == ["2"])

        // Nobody can quote a message that comes later in the timeline.
        #expect(verified([genuine, original]).isEmpty)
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

        let other = verifier.verifiedReplyIDs(contextKey: "dm", messages: [genuine, next], isCurrentUser: { _ in false })
        #expect(other.isEmpty)
    }

    @Test func aQuoteIsVerifiedWhenItsSourceArrivesFromHistory() {
        let verifier = QuotedReplyVerifier()
        let original = message("1", from: "alice", "See you at noon")
        let genuine = reply("2", from: "bob", to: original)
        #expect(verified([genuine], by: verifier).isEmpty)
        #expect(verified([original, genuine], by: verifier) == ["2"])
    }
}
