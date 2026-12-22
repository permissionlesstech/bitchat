//
// MessageInteractionCodec.swift
// bitchat
//
// Backwards-compatible wire encoding/parsing for quoted replies and emoji
// reactions across BLE mesh, Nostr DMs, location channels, and hybrid groups.
// This is free and unencumbered software released into the public domain.
//

import BitFoundation
import Foundation

struct MessageReplyTarget: Equatable {
    let messageID: String
    let sender: String
    let snippet: String

    init(messageID: String, sender: String, content: String) {
        self.messageID = messageID
        self.sender = sender
        self.snippet = MessageInteractionCodec.makeSnippet(from: content)
    }
}

struct ParsedReplyContent: Equatable {
    let quotedSender: String
    let quotedSnippet: String
    let body: String
}

struct ParsedReaction: Equatable {
    let targetShortID: String
    let emoji: String
}

struct AggregatedReaction: Equatable, Identifiable {
    let emoji: String
    let count: Int
    let includesCurrentUser: Bool

    var id: String { emoji }
}

enum MessageInteractionCodec {
    static let quickReactionPalette: [String] = ["👍", "❤️", "😂", "😮", "😢", "🔥"]
    static let maxSnippetLength = 80
    static let reactionTargetPrefixLength = 8
    private static let maxReactionControlScalars = 80
    private static let maxReactionEmojiScalars = 16

    private enum PreviewStrings {
        static let reactedWithSender = String(
            localized: "message.preview.reacted_with_sender",
            defaultValue: "%@ reacted %@",
            comment: "Chat preview when a group member reacted to a message"
        )
        static let reacted = String(
            localized: "message.preview.reacted",
            defaultValue: "Reacted %@",
            comment: "Chat preview when someone reacted to a message"
        )
        static let voice = String(
            localized: "chats.nearby_banner.voice_preview",
            defaultValue: "Voice message",
            comment: "Preview text for a voice message"
        )
        static let photo = String(
            localized: "chats.nearby_banner.photo_preview",
            defaultValue: "Photo",
            comment: "Preview text for a photo message"
        )
        static let file = String(
            localized: "message.preview.file",
            defaultValue: "File",
            comment: "Preview text for a file attachment message"
        )
    }

    // MARK: - Message Previews

    /// Formats a raw wire/storage message into clean, single-line human-readable
    /// preview text suitable for inbox rows, banners, notifications, and snippets.
    ///
    /// - Media markers (`[voice] <uuid>`, `[image] <uuid>`, `[file] <name>`) become
    ///   localized labels (`"Voice message"`, `"Photo"`, `"File"`).
    /// - Quoted replies (`> @sender: snippet\nbody`) are unwrapped to their body.
    /// - Reaction control payloads (`[react:<id8>:<emoji>]`) become `"<sender> reacted <emoji>"`
    ///   when a non-system `sender` is supplied, or `"Reacted <emoji>"` otherwise.
    static func formattedPreview(for content: String, sender: String? = nil) -> String {
        let cleanSender: String? = {
            guard let raw = sender?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  raw != "system" else {
                return nil
            }
            return raw
        }()

        if let reaction = parseReaction(from: content) {
            if let cleanSender {
                return String(
                    format: PreviewStrings.reactedWithSender,
                    locale: .current,
                    cleanSender,
                    reaction.emoji
                )
            }
            return String(
                format: PreviewStrings.reacted,
                locale: .current,
                reaction.emoji
            )
        }

        let body = parseReply(from: content)?.body ?? content
        let formattedBody: String
        if let remoteMedia = EncryptedRemoteMedia.parseMarker(from: body) {
            if remoteMedia.isAudio {
                formattedBody = PreviewStrings.voice
            } else if remoteMedia.isImage {
                formattedBody = PreviewStrings.photo
            } else {
                formattedBody = PreviewStrings.file
            }
        } else if body.hasPrefix(MimeType.Category.audio.messagePrefix) {
            formattedBody = PreviewStrings.voice
        } else if body.hasPrefix(MimeType.Category.image.messagePrefix) {
            formattedBody = PreviewStrings.photo
        } else if body.hasPrefix(MimeType.Category.file.messagePrefix) {
            formattedBody = PreviewStrings.file
        } else if NotificationServiceProcessor.containsCashuBearerToken(body) {
            formattedBody = "Cashu ecash"
        } else {
            let needsCollapse = body.utf8.contains { $0 == 0x0A || $0 == 0x0D }
            if needsCollapse {
                formattedBody = body
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                formattedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        if let cleanSender {
            return "\(cleanSender): \(formattedBody)"
        }
        return formattedBody
    }

    /// Returns the latest message suitable for a conversation list preview.
    /// Reaction control messages that toggled off (an even number of occurrences
    /// for the same actor, target, and emoji) are skipped so removing a reaction
    /// falls back to the previous message rather than advertising the removed one.
    static func latestPreviewMessage(
        in messages: [BitchatMessage],
        isCurrentUser: ((BitchatMessage) -> Bool)? = nil
    ) -> BitchatMessage? {
        guard let last = messages.last else { return nil }
        if parseReaction(from: last.content) == nil {
            return last
        }

        struct ReactionKey: Hashable {
            let actor: String
            let targetShortID: String
            let emoji: String
        }

        func actorKey(for message: BitchatMessage) -> String {
            if let isCurrentUser, isCurrentUser(message) {
                return "__me__"
            }
            return message.senderPeerID?.id ?? "name:\(message.sender)"
        }

        var counts: [ReactionKey: Int] = [:]
        for message in messages where message.sender != "system" {
            guard let parsed = parseReaction(from: message.content) else { continue }
            let key = ReactionKey(
                actor: actorKey(for: message),
                targetShortID: parsed.targetShortID,
                emoji: parsed.emoji
            )
            counts[key, default: 0] += 1
        }

        for message in messages.reversed() {
            if let parsed = parseReaction(from: message.content) {
                guard message.sender != "system" else { continue }
                let key = ReactionKey(
                    actor: actorKey(for: message),
                    targetShortID: parsed.targetShortID,
                    emoji: parsed.emoji
                )
                if (counts[key] ?? 0) % 2 == 1 {
                    return message
                }
                continue
            }
            return message
        }
        return nil
    }

    /// Matches a quoted reply snippet against a candidate message's content.
    /// Checks the formatted preview first (so localized media labels like
    /// `"Voice message"`, `"Photo"`, and `"File"` match their source media
    /// messages) and falls back to the raw unwrapped body for compatibility
    /// with older quotes captured before media previews were formatted.
    static func matchesQuotedSnippet(_ snippet: String, in content: String) -> Bool {
        let needle = snippet.hasSuffix("…") ? String(snippet.dropLast()) : snippet
        guard !needle.isEmpty else { return false }
        if formattedPreview(for: content).localizedCaseInsensitiveContains(needle) {
            return true
        }
        let rawBody = parseReply(from: content)?.body ?? content
        return rawBody.localizedCaseInsensitiveContains(needle)
    }

    // MARK: - Quoted Replies

    /// Condenses a message into a single-line bounded preview suitable for reply quotes.
    static func makeSnippet(from content: String) -> String {
        let collapsed = formattedPreview(for: content)
        if collapsed.count <= maxSnippetLength {
            return collapsed
        }
        return String(collapsed.prefix(maxSnippetLength - 1)) + "…"
    }

    /// Encodes a quoted reply in a human-readable format that degrades gracefully
    /// on older iOS/Android clients (`> @sender: snippet\nbody`).
    static func encodeReply(to target: MessageReplyTarget, body: String) -> String {
        var cleanSender = target.sender
            .replacingOccurrences(of: "\r\n", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleanSender.contains(": ") {
            cleanSender = cleanSender.replacingOccurrences(of: ": ", with: " ")
        }
        while cleanSender.hasPrefix("> ") {
            cleanSender = String(cleanSender.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        cleanSender = cleanSender.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSnippet = makeSnippet(from: target.snippet)
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSender.isEmpty, !cleanSnippet.isEmpty else {
            return cleanBody
        }
        return "> @\(cleanSender): \(cleanSnippet)\n\(cleanBody)"
    }

    /// Parses a `> @sender: snippet\nbody` reply message back into structured parts.
    static func parseReply(from content: String) -> ParsedReplyContent? {
        guard content.hasPrefix("> @"),
              let newlineIndex = content.firstIndex(of: "\n") else {
            return nil
        }
        let header = content[content.index(content.startIndex, offsetBy: 3)..<newlineIndex]
        guard let colonRange = header.range(of: ": ") else {
            return nil
        }
        let sender = String(header[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        let snippet = String(header[colonRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        let body = String(content[content.index(after: newlineIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sender.isEmpty, !snippet.isEmpty, !body.isEmpty else {
            return nil
        }
        return ParsedReplyContent(
            quotedSender: sender,
            quotedSnippet: snippet,
            body: body
        )
    }

    // MARK: - Emoji Reactions

    static func shortID(for messageID: String) -> String {
        String(messageID.prefix(reactionTargetPrefixLength))
    }

    /// Resolves the cross-device reaction target ID for a message.
    /// Archived mesh echoes carry `echo-`-prefixed local IDs, so derive their
    /// cross-device `MeshMessageIdentity.stableID` when sender info is present.
    static func reactionTargetID(for message: BitchatMessage) -> String {
        if message.id.hasPrefix("echo-"),
           let senderPeerID = message.senderPeerID,
           !message.isPrivate {
            return MeshMessageIdentity.stableID(
                senderIDHex: senderPeerID.toShort().id,
                timestampMs: MeshMessageIdentity.millisecondTimestamp(message.timestamp),
                content: message.content
            )
        }
        return message.id
    }

    /// Lowercased short-ID lookup keys that can resolve reactions targeting
    /// `message`, including deterministic `MeshMessageIdentity` aliases for
    /// public mesh messages and archived echoes.
    static func targetShortIDKeys(for message: BitchatMessage) -> [String] {
        var keys: [String] = [shortID(for: message.id).lowercased()]
        if !message.isPrivate, let senderPeerID = message.senderPeerID {
            let tsMs = MeshMessageIdentity.millisecondTimestamp(message.timestamp)
            let shortMeshID = MeshMessageIdentity.stableID(
                senderIDHex: senderPeerID.toShort().id,
                timestampMs: tsMs,
                content: message.content
            )
            let shortKey = shortID(for: shortMeshID).lowercased()
            if !keys.contains(shortKey) {
                keys.append(shortKey)
            }
            if senderPeerID.id != senderPeerID.toShort().id {
                let fullMeshID = MeshMessageIdentity.stableID(
                    senderIDHex: senderPeerID.id,
                    timestampMs: tsMs,
                    content: message.content
                )
                let fullKey = shortID(for: fullMeshID).lowercased()
                if !keys.contains(fullKey) {
                    keys.append(fullKey)
                }
            }
        }
        return keys
    }

    /// Encodes a compact reaction packet payload (`[react:<id8>:<emoji>]`).
    static func encodeReaction(emoji: String, toMessageID messageID: String) -> String {
        let cleanEmoji = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
        return "[react:\(shortID(for: messageID)):\(cleanEmoji)]"
    }

    /// Parses `[react:<id8>:<emoji>]` if `content` is a standalone single-emoji
    /// reaction control payload. Fast-path scans UTF-8 bytes without allocating
    /// a trimmed `String` for ordinary non-reaction messages, bounds total
    /// Unicode scalars so combining-mark bloat cannot slip through as 1 grapheme,
    /// restricts `targetShortID` to identifier characters (`[0-9A-Za-z_-]{1,16}`),
    /// and restricts `emoji` to a single Unicode emoji grapheme cluster.
    static func parseReaction(from content: String) -> ParsedReaction? {
        let utf8 = content.utf8
        guard utf8.count >= 11, // minimum: "[react:a:❤]"
              utf8.count <= maxReactionControlScalars * 4,
              matchesLeadingReactionPrefix(utf8),
              content.unicodeScalars.count <= maxReactionControlScalars else {
            return nil
        }

        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("[react:"),
              trimmed.hasSuffix("]"),
              !trimmed.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D }) else {
            return nil
        }
        let inner = trimmed.dropFirst("[react:".count).dropLast()
        guard let sep = inner.firstIndex(of: ":") else {
            return nil
        }
        let targetShortID = inner[..<sep]
        let emoji = String(inner[inner.index(after: sep)...])
        guard isValidReactionTargetShortID(targetShortID),
              isValidReactionEmoji(emoji) else {
            return nil
        }
        return ParsedReaction(targetShortID: String(targetShortID), emoji: emoji)
    }

    /// Returns `true` when `message` is a standalone, non-system emoji reaction
    /// control payload (`[react:<id8>:<emoji>]`). Messages with `sender == "system"`
    /// never collapse into reaction chips in the UI and render visibly as notices,
    /// so a remote peer claiming that nickname stays subject to text/content filters.
    static func isReactionControl(_ message: BitchatMessage) -> Bool {
        message.sender != "system" && parseReaction(from: message.content) != nil
    }

    /// Returns `true` when a non-system `message` is framed as a standalone
    /// single-line `[react:<field>:<field>]` control envelope (valid or malformed),
    /// without trailing text outside the closing bracket. Mention notifications
    /// and action haptics suppress any standalone `[react:…]` envelope so neither
    /// valid reaction controls nor forged spoofs (`[react:@me:👍]`,
    /// `[react:hugs you:🫂]`) can trigger alerts or haptics.
    static func hasReactionControlEnvelope(_ message: BitchatMessage) -> Bool {
        guard message.sender != "system" else { return false }
        let utf8 = message.content.utf8
        guard utf8.count >= 9, matchesLeadingReactionPrefix(utf8) else {
            return false
        }
        let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("[react:"),
              trimmed.hasSuffix("]"),
              !trimmed.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D }) else {
            return false
        }
        let inner = trimmed.dropFirst("[react:".count).dropLast()
        return inner.utf8.contains(0x3A) && !inner.utf8.contains(0x5D)
    }

    private static func matchesLeadingReactionPrefix(_ utf8: String.UTF8View) -> Bool {
        // Skip leading ASCII whitespace without touching Foundation CharacterSet.
        var start = utf8.startIndex
        while start < utf8.endIndex {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                start = utf8.index(after: start)
            } else {
                break
            }
        }
        guard start < utf8.endIndex else { return false }

        // Only allocate via trimmingCharacters if leading non-ASCII whitespace might exist.
        let firstByte = utf8[start]
        if firstByte < 0x80 && firstByte != 0x5B { // ASCII and not '['
            return false
        }
        if firstByte == 0x5B {
            // Fast check for ASCII prefix "[react:" (7 bytes).
            let prefixBytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
                0x5B, 0x72, 0x65, 0x61, 0x63, 0x74, 0x3A
            )
            var idx = start
            for expected in [prefixBytes.0, prefixBytes.1, prefixBytes.2, prefixBytes.3, prefixBytes.4, prefixBytes.5, prefixBytes.6] {
                guard idx < utf8.endIndex, utf8[idx] == expected else { return false }
                idx = utf8.index(after: idx)
            }
        }
        return true
    }

    private static func isValidReactionTargetShortID(_ targetShortID: Substring) -> Bool {
        let utf8 = targetShortID.utf8
        guard !utf8.isEmpty, utf8.count <= 16 else { return false }
        return utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) // 0-9
                || (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || byte == 0x2D // -
                || byte == 0x5F // _
        }
    }

    private static func isValidReactionEmoji(_ emoji: String) -> Bool {
        guard emoji.count == 1 else { return false }
        let scalars = emoji.unicodeScalars
        guard scalars.count <= maxReactionEmojiScalars else { return false }
        let hasNonASCIIEmoji = scalars.contains { $0.properties.isEmoji && !$0.isASCII }
        let isKeycap = scalars.first?.properties.isEmoji == true
            && scalars.contains { $0.value == 0x20E3 }
        guard hasNonASCIIEmoji || isKeycap else { return false }
        return scalars.allSatisfy { scalar in
            scalar.properties.isEmoji
                || scalar.value == 0xFE0F
                || scalar.value == 0x200D
                || scalar.value == 0x20E3
                || (0xE0020...0xE007F).contains(scalar.value)
        }
    }

    /// Returns `true` when `content` is a reaction control payload whose arrival
    /// toggled an existing reaction OFF (resulting in an even non-zero count
    /// for that actor, target message, and emoji in `messages`).
    static func isReactionToggleOff(
        content: String,
        matchingActor: (BitchatMessage) -> Bool,
        in messages: [BitchatMessage]
    ) -> Bool {
        guard let parsed = parseReaction(from: content) else { return false }
        let targetKey = parsed.targetShortID.lowercased()
        var count = 0
        for message in messages where message.sender != "system" {
            guard matchingActor(message),
                  let candidate = parseReaction(from: message.content),
                  candidate.targetShortID.lowercased() == targetKey,
                  candidate.emoji == parsed.emoji else {
                continue
            }
            count += 1
        }
        return count > 0 && count % 2 == 0
    }

    struct ReactionSummary {
        let reactionsByMessageID: [String: [AggregatedReaction]]
        let consumedControlMessageIDs: Set<String>
    }

    /// Aggregates reactions across a timeline, toggling when the same actor
    /// reacts with the same emoji twice, and returns IDs of reaction control
    /// messages that should be hidden because their target is in the timeline.
    static func aggregateReactions(
        in messages: [BitchatMessage],
        isCurrentUser: (BitchatMessage) -> Bool
    ) -> ReactionSummary {
        // Fast pass: detect reaction control messages first using byte-level
        // parsing. Timelines with zero reactions return immediately without
        // computing SHA-256 `MeshMessageIdentity.stableID` for every message.
        var reactionMessages: [(message: BitchatMessage, parsed: ParsedReaction, normalizedTargetShortID: String)] = []
        var neededShortIDs = Set<String>()
        for message in messages where message.sender != "system" {
            if let parsed = parseReaction(from: message.content) {
                let normalized = parsed.targetShortID.lowercased()
                reactionMessages.append((message, parsed, normalized))
                neededShortIDs.insert(normalized)
            }
        }
        guard !reactionMessages.isEmpty else {
            return ReactionSummary(reactionsByMessageID: [:], consumedControlMessageIDs: [])
        }

        // Resolve cheap message-ID prefix keys first (covers 100% of geohash
        // and live ID-matched messages with zero SHA-256 work), only computing
        // `MeshMessageIdentity.stableID` aliases when any reaction short ID
        // still remains unresolved.
        var targetIDByShortID: [String: String] = [:]
        targetIDByShortID.reserveCapacity(neededShortIDs.count)
        var nonReactionMessages: [BitchatMessage] = []
        for message in messages where message.sender != "system" {
            guard parseReaction(from: message.content) == nil else { continue }
            let directKey = shortID(for: message.id).lowercased()
            if neededShortIDs.contains(directKey) {
                targetIDByShortID[directKey] = message.id
            }
            if !message.isPrivate, message.senderPeerID != nil {
                nonReactionMessages.append(message)
            }
        }

        if targetIDByShortID.count < neededShortIDs.count, !nonReactionMessages.isEmpty {
            let unresolved = neededShortIDs.subtracting(targetIDByShortID.keys)
            if !unresolved.isEmpty {
                for message in nonReactionMessages {
                    for key in targetShortIDKeys(for: message) where unresolved.contains(key) {
                        targetIDByShortID[key] = message.id
                    }
                }
            }
        }

        // targetMessageID -> emoji -> Set<actorKey>
        var actorsByTargetAndEmoji: [String: [String: Set<String>]] = [:]
        var emojiOrderByTarget: [String: [String]] = [:]
        var currentUserActorKeys = Set<String>()
        var consumedIDs = Set<String>()
        consumedIDs.reserveCapacity(reactionMessages.count)

        for (message, parsed, normalizedTargetShortID) in reactionMessages {
            guard let targetMessageID = targetIDByShortID[normalizedTargetShortID] else {
                // Hide orphan reaction control syntax so timelines stay clean.
                consumedIDs.insert(message.id)
                continue
            }
            consumedIDs.insert(message.id)

            let isMe = isCurrentUser(message)
            let actorKey = isMe ? "__me__" : (message.senderPeerID?.id ?? "name:\(message.sender)")
            if isMe {
                currentUserActorKeys.insert(actorKey)
            }

            let wasPresent = actorsByTargetAndEmoji[targetMessageID, default: [:]][parsed.emoji, default: []].contains(actorKey)
            if wasPresent {
                actorsByTargetAndEmoji[targetMessageID]?[parsed.emoji]?.remove(actorKey)
                if actorsByTargetAndEmoji[targetMessageID]?[parsed.emoji]?.isEmpty == true {
                    actorsByTargetAndEmoji[targetMessageID]?.removeValue(forKey: parsed.emoji)
                }
            } else {
                actorsByTargetAndEmoji[targetMessageID, default: [:]][parsed.emoji, default: []].insert(actorKey)
                if emojiOrderByTarget[targetMessageID]?.contains(parsed.emoji) != true {
                    emojiOrderByTarget[targetMessageID, default: []].append(parsed.emoji)
                }
            }
        }

        var result: [String: [AggregatedReaction]] = [:]
        for (targetID, byEmoji) in actorsByTargetAndEmoji where !byEmoji.isEmpty {
            let order = emojiOrderByTarget[targetID] ?? Array(byEmoji.keys)
            let items: [AggregatedReaction] = order.compactMap { emoji in
                guard let actors = byEmoji[emoji], !actors.isEmpty else { return nil }
                return AggregatedReaction(
                    emoji: emoji,
                    count: actors.count,
                    includesCurrentUser: !actors.isDisjoint(with: currentUserActorKeys)
                )
            }
            if !items.isEmpty {
                result[targetID] = items
            }
        }

        return ReactionSummary(
            reactionsByMessageID: result,
            consumedControlMessageIDs: consumedIDs
        )
    }

    // MARK: - In-Chat Search

    /// Fast-path search matcher equivalent to `formattedPreview(for: content, sender: sender).localizedCaseInsensitiveContains(query)`
    /// (for non-reaction messages) without allocating a formatted `String` for plain-text lines.
    /// A received file also matches by its name, because its preview is only "File".
    static func matchesFormattedPreview(
        content: String,
        sender: String? = nil,
        trimmedQuery query: String
    ) -> Bool {
        // Plain single-line message fast path (no reply header, no media marker, no newlines,
        // and no Cashu bearer token that `formattedPreview` redacts to "Cashu ecash").
        let firstByte = content.utf8.first
        let isPlainSingleLine = firstByte != 0x3E /* '>' */
            && firstByte != 0x5B /* '[' */
            && !content.utf8.contains { $0 == 0x0A || $0 == 0x0D }
            && !NotificationServiceProcessor.mightContainCashuBearerToken(content)
        if isPlainSingleLine {
            if content.localizedCaseInsensitiveContains(query) {
                return true
            }
            if let sender, !sender.isEmpty, sender != "system" {
                if sender.localizedCaseInsensitiveContains(query) {
                    return true
                }
                if query.utf8.contains(UInt8(ascii: ":")) {
                    return formattedPreview(for: content, sender: sender).localizedCaseInsensitiveContains(query)
                }
            }
            return false
        }
        if formattedPreview(for: content, sender: sender).localizedCaseInsensitiveContains(query) {
            return true
        }
        return receivedFileName(in: content)?.localizedCaseInsensitiveContains(query) ?? false
    }

    /// The name of a received `[file] <uuid>_<name>` message (see `BLEIncomingFileStore`),
    /// without the storage UUID, so search does not match fragments of it.
    private static func receivedFileName(in content: String) -> String? {
        let body = parseReply(from: content)?.body ?? content
        let prefix = MimeType.Category.file.messagePrefix
        guard body.hasPrefix(prefix) else { return nil }
        let storedName = body.dropFirst(prefix.count)
        let uuidLength = 36
        if storedName.dropFirst(uuidLength).first == "_",
           UUID(uuidString: String(storedName.prefix(uuidLength))) != nil {
            return String(storedName.dropFirst(uuidLength + 1))
        }
        return String(storedName)
    }

    /// Returns matching message IDs in chronological order (oldest → newest),
    /// excluding system lines and hidden reaction control messages.
    static func matchingMessageIDs(
        in messages: [BitchatMessage],
        query: String
    ) -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return messages.compactMap { message in
            guard message.sender != "system",
                  parseReaction(from: message.content) == nil else {
                return nil
            }
            if matchesFormattedPreview(content: message.content, trimmedQuery: trimmed)
                || message.sender.localizedCaseInsensitiveContains(trimmed) {
                return message.id
            }
            return nil
        }
    }
}
