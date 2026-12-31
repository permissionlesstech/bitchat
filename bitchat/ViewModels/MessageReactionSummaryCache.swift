//
// MessageReactionSummaryCache.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

/// Memoizes and incrementally updates reaction aggregation across renders.
/// Tail appends (including steady-state cap evictions) run in O(1) for
/// non-reaction messages instead of rescanning the entire timeline.
final class MessageReactionSummaryCache {
    private var lastContextKey: String?
    private var lastCount = 0
    private var lastFirstID: String?
    private var lastSecondID: String?
    private var lastTailID: String?
    private var lastTailContentCount = 0

    private var targetIDByShortID: [String: String] = [:]
    private var shortIDsByTargetID: [String: [String]] = [:]
    private var unresolvedTargetShortIDs: Set<String> = []
    private var actorsByTargetAndEmoji: [String: [String: Set<String>]] = [:]
    private var emojiOrderByTarget: [String: [String]] = [:]
    private var reactionsByMessageID: [String: [AggregatedReaction]] = [:]
    private var consumedControlMessageIDs: Set<String> = []
    private var hasIndexedTargets = false
    private var hasIndexedStableIDs = false
    private var cached: MessageInteractionCodec.ReactionSummary?

    func summary(
        contextKey: String,
        messages: [BitchatMessage],
        isCurrentUser: (BitchatMessage) -> Bool
    ) -> MessageInteractionCodec.ReactionSummary {
        let count = messages.count
        let firstID = messages.first?.id
        let secondID = count >= 2 ? messages[1].id : nil
        let tailID = messages.last?.id
        let tailContentCount = messages.last?.content.utf8.count ?? 0

        // Exact hit: no timeline change at all.
        if let cached,
           lastContextKey == contextKey,
           lastCount == count,
           lastFirstID == firstID,
           lastTailID == tailID,
           lastTailContentCount == tailContentCount {
            return cached
        }

        // Fast incremental path 1: pure tail append(s), same head.
        if lastContextKey == contextKey,
           lastCount > 0,
           count > lastCount,
           firstID == lastFirstID,
           messages[lastCount - 1].id == lastTailID,
           messages[lastCount - 1].content.utf8.count == lastTailContentCount {
            var needsRebuild = false
            for index in lastCount..<count {
                if applyAppendedMessage(messages[index], isCurrentUser: isCurrentUser) {
                    needsRebuild = true
                    break
                }
            }
            if !needsRebuild {
                return publish(
                    contextKey: contextKey,
                    count: count,
                    firstID: firstID,
                    secondID: secondID,
                    tailID: tailID,
                    tailContentCount: tailContentCount
                )
            }
        }

        // Fast incremental path 2: steady-state single eviction from front + single append at tail.
        if lastContextKey == contextKey,
           lastCount >= 2,
           count == lastCount,
           firstID == lastSecondID,
           messages[count - 2].id == lastTailID,
           messages[count - 2].content.utf8.count == lastTailContentCount,
           let evictedID = lastFirstID,
           !consumedControlMessageIDs.contains(evictedID),
           reactionsByMessageID[evictedID] == nil {
            if let evictedKeys = shortIDsByTargetID.removeValue(forKey: evictedID) {
                for evictedShort in evictedKeys where targetIDByShortID[evictedShort] == evictedID {
                    targetIDByShortID.removeValue(forKey: evictedShort)
                }
            }
            if !applyAppendedMessage(messages[count - 1], isCurrentUser: isCurrentUser) {
                return publish(
                    contextKey: contextKey,
                    count: count,
                    firstID: firstID,
                    secondID: secondID,
                    tailID: tailID,
                    tailContentCount: tailContentCount
                )
            }
        }

        // Full rebuild for context switch, cap jump, edit, or deletion.
        rebuild(messages: messages, isCurrentUser: isCurrentUser)
        return publish(
            contextKey: contextKey,
            count: count,
            firstID: firstID,
            secondID: secondID,
            tailID: tailID,
            tailContentCount: tailContentCount
        )
    }

    private func publish(
        contextKey: String,
        count: Int,
        firstID: String?,
        secondID: String?,
        tailID: String?,
        tailContentCount: Int
    ) -> MessageInteractionCodec.ReactionSummary {
        let summary = MessageInteractionCodec.ReactionSummary(
            reactionsByMessageID: reactionsByMessageID,
            consumedControlMessageIDs: consumedControlMessageIDs
        )
        lastContextKey = contextKey
        lastCount = count
        lastFirstID = firstID
        lastSecondID = secondID
        lastTailID = tailID
        lastTailContentCount = tailContentCount
        cached = summary
        return summary
    }

    private func rebuild(
        messages: [BitchatMessage],
        isCurrentUser: (BitchatMessage) -> Bool
    ) {
        targetIDByShortID.removeAll(keepingCapacity: true)
        shortIDsByTargetID.removeAll(keepingCapacity: true)
        unresolvedTargetShortIDs.removeAll(keepingCapacity: true)
        actorsByTargetAndEmoji.removeAll(keepingCapacity: true)
        emojiOrderByTarget.removeAll(keepingCapacity: true)
        reactionsByMessageID.removeAll(keepingCapacity: true)
        consumedControlMessageIDs.removeAll(keepingCapacity: true)
        hasIndexedTargets = false
        hasIndexedStableIDs = false

        var reactionEntries: [(parsed: ParsedReaction, message: BitchatMessage)] = []
        for message in messages where message.sender != "system" {
            if ChessWireMessage.isChessWireMessage(message.content) {
                consumedControlMessageIDs.insert(message.id)
                continue
            }
            if let parsed = MessageInteractionCodec.parseReaction(from: message.content) {
                reactionEntries.append((parsed, message))
            }
        }
        guard !reactionEntries.isEmpty else { return }

        // First index only cheap message.id prefixes (zero SHA-256).
        hasIndexedTargets = true
        for message in messages where message.sender != "system" {
            if MessageInteractionCodec.parseReaction(from: message.content) == nil {
                let shortKey = MessageInteractionCodec.shortID(for: message.id)
                shortIDsByTargetID[message.id] = [shortKey]
                targetIDByShortID[shortKey] = message.id
            }
        }

        // Compute cross-transport SHA-256 stableIDs only when at least one reaction
        // does not match a local message.id prefix.
        let needsStableIDs = reactionEntries.contains {
            targetIDByShortID[$0.parsed.targetShortID.lowercased()] == nil
        }
        if needsStableIDs {
            hasIndexedStableIDs = true
            for message in messages where message.sender != "system" {
                if MessageInteractionCodec.parseReaction(from: message.content) == nil {
                    let keys = MessageInteractionCodec.targetShortIDKeys(for: message)
                    shortIDsByTargetID[message.id] = keys
                    for key in keys {
                        targetIDByShortID[key] = message.id
                    }
                }
            }
        }

        for entry in reactionEntries {
            applyReaction(entry.parsed, from: entry.message, isCurrentUser: isCurrentUser)
        }
    }

    /// Returns `true` when an appended target message resolves an earlier
    /// out-of-order reaction or when lazy target indexing must be materialized,
    /// signaling the caller to fall back to `rebuild`.
    private func applyAppendedMessage(
        _ message: BitchatMessage,
        isCurrentUser: (BitchatMessage) -> Bool
    ) -> Bool {
        guard message.sender != "system" else { return false }
        if ChessWireMessage.isChessWireMessage(message.content) {
            consumedControlMessageIDs.insert(message.id)
            return false
        }
        if let parsed = MessageInteractionCodec.parseReaction(from: message.content) {
            if !hasIndexedTargets {
                return true
            }
            let normalizedShort = parsed.targetShortID.lowercased()
            if targetIDByShortID[normalizedShort] == nil && !hasIndexedStableIDs {
                return true
            }
            applyReaction(parsed, from: message, isCurrentUser: isCurrentUser)
            return false
        } else {
            guard hasIndexedTargets else { return false }
            if hasIndexedStableIDs || !unresolvedTargetShortIDs.isEmpty {
                let keys = MessageInteractionCodec.targetShortIDKeys(for: message)
                if keys.contains(where: { unresolvedTargetShortIDs.contains($0) }) {
                    return true
                }
                shortIDsByTargetID[message.id] = keys
                for key in keys {
                    targetIDByShortID[key] = message.id
                }
            } else {
                let shortKey = MessageInteractionCodec.shortID(for: message.id)
                shortIDsByTargetID[message.id] = [shortKey]
                targetIDByShortID[shortKey] = message.id
            }
            return false
        }
    }

    private func applyReaction(
        _ parsed: ParsedReaction,
        from message: BitchatMessage,
        isCurrentUser: (BitchatMessage) -> Bool
    ) {
        consumedControlMessageIDs.insert(message.id)
        guard parsed.emoji.utf8.count <= MessageInteractionCodec.maxReactionEmojiUTF8Bytes else {
            return
        }
        let normalizedShort = parsed.targetShortID.lowercased()
        guard let targetMessageID = targetIDByShortID[normalizedShort] else {
            unresolvedTargetShortIDs.insert(normalizedShort)
            return
        }

        let isMe = isCurrentUser(message)
        let actorKey = isMe ? "__me__" : (message.senderPeerID?.id ?? "name:\(message.sender)")

        let removedExisting = actorsByTargetAndEmoji[targetMessageID]?[parsed.emoji]?.remove(actorKey) != nil
        if removedExisting {
            if actorsByTargetAndEmoji[targetMessageID]?[parsed.emoji]?.isEmpty == true {
                actorsByTargetAndEmoji[targetMessageID]?.removeValue(forKey: parsed.emoji)
                emojiOrderByTarget[targetMessageID]?.removeAll { $0 == parsed.emoji }
            }
            if actorsByTargetAndEmoji[targetMessageID]?.isEmpty == true {
                actorsByTargetAndEmoji.removeValue(forKey: targetMessageID)
                emojiOrderByTarget.removeValue(forKey: targetMessageID)
                reactionsByMessageID.removeValue(forKey: targetMessageID)
                return
            }
        } else {
            let existingByEmoji = actorsByTargetAndEmoji[targetMessageID]
            let existingActors = existingByEmoji?[parsed.emoji]
            let isNewEmoji = existingActors == nil
            if isNewEmoji, !isMe, (existingByEmoji?.count ?? 0) >= MessageInteractionCodec.maxDistinctEmojisPerMessage {
                return
            }
            if !isMe,
               let existingActors,
               !existingActors.contains(actorKey),
               existingActors.count >= MessageInteractionCodec.maxActorsPerReaction {
                return
            }
            actorsByTargetAndEmoji[targetMessageID, default: [:]][parsed.emoji, default: []].insert(actorKey)
            if emojiOrderByTarget[targetMessageID]?.contains(parsed.emoji) != true {
                emojiOrderByTarget[targetMessageID, default: []].append(parsed.emoji)
            }
        }

        guard let byEmoji = actorsByTargetAndEmoji[targetMessageID], !byEmoji.isEmpty else {
            reactionsByMessageID.removeValue(forKey: targetMessageID)
            return
        }
        let order = emojiOrderByTarget[targetMessageID] ?? Array(byEmoji.keys)
        let items: [AggregatedReaction] = order.compactMap { emoji in
            guard let emojiActors = byEmoji[emoji], !emojiActors.isEmpty else { return nil }
            return AggregatedReaction(
                emoji: emoji,
                count: emojiActors.count,
                includesCurrentUser: emojiActors.contains("__me__")
            )
        }
        if items.isEmpty {
            reactionsByMessageID.removeValue(forKey: targetMessageID)
        } else {
            reactionsByMessageID[targetMessageID] = items
        }
    }
}


enum MessageListExternalURLPolicy {
    static func isAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https"
            || scheme == "http"
            || scheme == "cashu"
            || scheme == "lightning"
            || scheme == "bitchat"
    }
}
