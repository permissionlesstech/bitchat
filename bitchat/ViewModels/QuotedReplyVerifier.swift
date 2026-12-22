//
// QuotedReplyVerifier.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

/// Finds the replies in a timeline whose quote matches an earlier message.
///
/// The text of a quoted reply comes from the person who replies, so anyone in a
/// chat can write a quote that its supposed author never sent. Only a quote with
/// its source in the local timeline may be drawn in that author's name and color.
final class QuotedReplyVerifier {
    private struct Quote: Hashable {
        let sender: String
        let snippet: String
    }

    private struct TimelineMark: Equatable {
        let count: Int
        let firstID: String?
        let lastID: String?
    }

    private var contextKey: String?
    private var mark: TimelineMark?
    /// Kept while the conversation stays open, so a verified quote does not
    /// change its look when the timeline cap drops the message it quotes.
    private var verifiedIDs: Set<String> = []

    /// IDs of the replies in `messages` whose quote is genuine. Our own replies
    /// always are: this device wrote them.
    func verifiedReplyIDs(
        contextKey: String,
        messages: [BitchatMessage],
        isCurrentUser: (BitchatMessage) -> Bool
    ) -> Set<String> {
        if self.contextKey != contextKey {
            self.contextKey = contextKey
            mark = nil
            verifiedIDs = []
        }
        let newMark = TimelineMark(count: messages.count, firstID: messages.first?.id, lastID: messages.last?.id)
        guard mark != newMark else { return verifiedIDs }
        mark = newMark

        var openQuotes: [String: Quote] = [:]
        for message in messages where !verifiedIDs.contains(message.id) {
            guard let reply = MessageInteractionCodec.parseReply(from: message.content) else { continue }
            openQuotes[message.id] = Quote(sender: reply.quotedSender, snippet: reply.quotedSnippet)
        }
        guard !openQuotes.isEmpty else { return verifiedIDs }

        // One pass in timeline order: a quote is genuine only if its source came
        // before it. Snippets are built only for people whom someone quoted.
        let quotesBySender = Dictionary(grouping: Set(openQuotes.values), by: { $0.sender.splitSuffix().0 })
        var foundSources: Set<Quote> = []
        for message in messages {
            if let quote = openQuotes[message.id], foundSources.contains(quote) || isCurrentUser(message) {
                verifiedIDs.insert(message.id)
            }
            for quote in quotesBySender[MessageInteractionCodec.quotedName(for: message.sender).splitSuffix().0] ?? []
            where !foundSources.contains(quote)
                && MessageInteractionCodec.isQuoteSource(message, sender: quote.sender, snippet: quote.snippet) {
                foundSources.insert(quote)
            }
        }
        return verifiedIDs
    }
}
