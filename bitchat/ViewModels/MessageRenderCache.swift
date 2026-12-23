//
// MessageRenderCache.swift
// bitchat
//
// Bounded `@MainActor` cache for derived UI rendering artifacts (`AttributedString`
// and `BitchatMessage.ContentScan`), keeping `BitchatMessage` a pure, immutable-friendly
// `Sendable` value type while preserving O(1) row re-render lookups and panic-wipe safety.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

@MainActor
final class MessageRenderCache {
    static let shared = MessageRenderCache()
    static let defaultCapacity = 2_048

    private struct FormattedTextKey: Hashable {
        let messageID: String
        let sender: String
        let content: String
        let timestamp: Date
        let senderPeerID: PeerID?
        let mentions: [String]?
        let isPrivate: Bool
        let isSystemNotice: Bool
        let isDark: Bool
        let isSelf: Bool
        let variant: String

        static func == (lhs: FormattedTextKey, rhs: FormattedTextKey) -> Bool {
            lhs.messageID == rhs.messageID
                && lhs.variant == rhs.variant
                && lhs.isDark == rhs.isDark
                && lhs.isSelf == rhs.isSelf
                && lhs.isPrivate == rhs.isPrivate
                && lhs.isSystemNotice == rhs.isSystemNotice
                && lhs.timestamp == rhs.timestamp
                && lhs.senderPeerID == rhs.senderPeerID
                && lhs.sender == rhs.sender
                && lhs.mentions == rhs.mentions
                && lhs.content == rhs.content
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(messageID)
            hasher.combine(variant)
            hasher.combine(isDark)
            hasher.combine(isSelf)
            hasher.combine(isPrivate)
            hasher.combine(isSystemNotice)
            hasher.combine(timestamp)
            hasher.combine(senderPeerID)
            hasher.combine(sender)
            hasher.combine(mentions)
            hasher.combine(content)
        }
    }

    private struct ContentScanKey: Hashable {
        let messageID: String
        let content: String

        static func == (lhs: ContentScanKey, rhs: ContentScanKey) -> Bool {
            lhs.messageID == rhs.messageID && lhs.content == rhs.content
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(messageID)
            hasher.combine(content)
        }
    }

    private var formattedTextCache: BoundedCache<FormattedTextKey, AttributedString>
    private var contentScanCache: BoundedCache<ContentScanKey, BitchatMessage.ContentScan>

    init(
        formattedTextCapacity: Int = defaultCapacity,
        contentScanCapacity: Int = defaultCapacity
    ) {
        self.formattedTextCache = BoundedCache(capacity: formattedTextCapacity)
        self.contentScanCache = BoundedCache(capacity: contentScanCapacity)
    }

    func formattedText(
        for message: BitchatMessage,
        isDark: Bool,
        isSelf: Bool,
        variant: String
    ) -> AttributedString? {
        formattedTextCache.value(
            for: Self.formattedTextKey(for: message, isDark: isDark, isSelf: isSelf, variant: variant)
        )
    }

    func setFormattedText(
        _ text: AttributedString,
        for message: BitchatMessage,
        isDark: Bool,
        isSelf: Bool,
        variant: String
    ) {
        formattedTextCache.set(
            Self.formattedTextKey(for: message, isDark: isDark, isSelf: isSelf, variant: variant),
            value: text
        )
    }

    func contentScan(for message: BitchatMessage) -> BitchatMessage.ContentScan? {
        contentScanCache.value(
            for: ContentScanKey(messageID: message.id, content: message.content)
        )
    }

    func setContentScan(_ scan: BitchatMessage.ContentScan, for message: BitchatMessage) {
        contentScanCache.set(
            ContentScanKey(messageID: message.id, content: message.content),
            value: scan
        )
    }

    /// Panic-wipe hook: drops all cached formatted strings and extracted
    /// payment-link scans from memory immediately.
    func resetForPanic() {
        formattedTextCache.removeAll(keepingCapacity: false)
        contentScanCache.removeAll(keepingCapacity: false)
    }

    private static func formattedTextKey(
        for message: BitchatMessage,
        isDark: Bool,
        isSelf: Bool,
        variant: String
    ) -> FormattedTextKey {
        FormattedTextKey(
            messageID: message.id,
            sender: message.sender,
            content: message.content,
            timestamp: message.timestamp,
            senderPeerID: message.senderPeerID,
            mentions: message.mentions,
            isPrivate: message.isPrivate,
            isSystemNotice: message.isSystemNotice,
            isDark: isDark,
            isSelf: isSelf,
            variant: variant
        )
    }
}
