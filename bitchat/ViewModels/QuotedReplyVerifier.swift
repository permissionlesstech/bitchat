//
// QuotedReplyVerifier.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

/// Finds the replies in a timeline whose quote matches a message in it.
///
/// The text of a quoted reply comes from the person who replies, so anyone in a
/// chat can write a quote that its supposed author never sent. Only a quote with
/// its source in the local timeline may be drawn in that author's name and color.
final class QuotedReplyVerifier {
    private struct Quote {
        let source: Source
        let suffix: String
    }

    /// What a quote shows of a message, without the `#abcd` suffix of the name.
    private struct Source: Hashable {
        let name: String
        // periphery:ignore - read only via the synthesized Hashable
        let snippet: String
    }

    private struct TimelineMark: Equatable {
        // periphery:ignore - read only via the synthesized Equatable
        let revision: UInt64
        // periphery:ignore - see `revision`.
        let count: Int
        // periphery:ignore - see `revision`.
        let firstID: String?
        // periphery:ignore - see `revision`.
        let lastID: String?
    }

    private var contextKey: String?
    private var mark: TimelineMark?
    private var verifiedIDs: Set<String> = []
    /// The text of each reply whose quote had its source, by message ID. Kept
    /// while the conversation stays open, so a verified quote does not change its
    /// look when the timeline cap drops the message it quotes. The sender picks
    /// the ID of a group message, so an ID alone does not prove anything.
    private var verifiedContent: [String: String] = [:]
    /// Quotes and snippets from the last pass, by message ID, with the text they
    /// are from. A message can be long, so its text is read only once.
    private var openQuotes: [String: (content: String, quote: Quote?)] = [:]
    private var snippets: [String: (content: String, snippet: String)] = [:]

    /// IDs of the replies in `messages` whose quote is genuine. Our own replies
    /// always are: this device wrote them. `revision` changes with the timeline.
    func verifiedReplyIDs(
        contextKey: String,
        revision: UInt64,
        messages: [BitchatMessage],
        isCurrentUser: (BitchatMessage) -> Bool
    ) -> Set<String> {
        if self.contextKey != contextKey {
            self.contextKey = contextKey
            mark = nil
            verifiedContent = [:]
            openQuotes = [:]
            snippets = [:]
        }
        let newMark = TimelineMark(
            revision: revision, count: messages.count, firstID: messages.first?.id, lastID: messages.last?.id
        )
        guard mark != newMark else { return verifiedIDs }
        mark = newMark

        var verifiedIDs: Set<String> = []
        var stillVerified: [String: String] = [:]
        var usedQuotes: [String: (content: String, quote: Quote?)] = [:]
        var quotes: [String: Quote] = [:]
        for message in messages where message.content.hasPrefix("> @") {
            if verifiedContent[message.id] == message.content {
                verifiedIDs.insert(message.id)
                stillVerified[message.id] = message.content
            } else if isCurrentUser(message) {
                verifiedIDs.insert(message.id)
            } else if let last = openQuotes[message.id], last.content == message.content {
                usedQuotes[message.id] = last
                quotes[message.id] = last.quote
            } else {
                let quote = Self.quote(in: message.content)
                usedQuotes[message.id] = (message.content, quote)
                quotes[message.id] = quote
            }
        }
        openQuotes = usedQuotes
        if !quotes.isEmpty {
            for (id, content) in repliesWithSource(quotes, in: messages) {
                verifiedIDs.insert(id)
                stillVerified[id] = content
            }
        }
        verifiedContent = stillVerified
        self.verifiedIDs = verifiedIDs
        return verifiedIDs
    }

    private static func quote(in content: String) -> Quote? {
        guard let header = MessageInteractionCodec.parseReplyHeader(from: content) else { return nil }
        let (name, suffix) = MessageInteractionCodec.splitQuotedName(header.sender)
        return Quote(source: Source(name: name, snippet: header.snippet), suffix: suffix)
    }

    /// Follows the rules of `MessageInteractionCodec.isQuoteSource`, but looks
    /// quotes up, so many open quotes do not slow down a long chat. The source may
    /// come after the reply: each phone sets its own times, and clocks differ.
    private func repliesWithSource(_ quotes: [String: Quote], in messages: [BitchatMessage]) -> [String: String] {
        // Snippets are built only for people whom someone quoted.
        let quotedNames = Set(quotes.values.map(\.source.name))
        var authors: [String: (name: String, suffix: String)?] = [:]
        var suffixes: [Source: Set<String>] = [:]
        var usedSnippets: [String: (content: String, snippet: String)] = [:]
        for message in messages where message.sender != "system" {
            let author: (name: String, suffix: String)?
            if let known = authors[message.sender] {
                author = known
            } else {
                author = MessageInteractionCodec.isUnchangedInQuote(message.sender)
                    ? MessageInteractionCodec.splitQuotedName(message.sender)
                    : nil
                authors[message.sender] = .some(author)
            }
            guard let author, quotedNames.contains(author.name),
                  MessageInteractionCodec.parseReaction(from: message.content) == nil else { continue }
            let entry: (content: String, snippet: String)
            if let last = snippets[message.id], last.content == message.content {
                entry = last
            } else {
                entry = (message.content, MessageInteractionCodec.quotedSnippet(for: message.content))
            }
            usedSnippets[message.id] = entry
            suffixes[Source(name: author.name, snippet: entry.snippet), default: []].insert(author.suffix)
        }
        snippets = usedSnippets

        var found: [String: String] = [:]
        for message in messages {
            if let quote = quotes[message.id],
               let known = suffixes[quote.source],
               quote.suffix.isEmpty || known.contains("") || known.contains(quote.suffix) {
                found[message.id] = message.content
            }
        }
        return found
    }
}
