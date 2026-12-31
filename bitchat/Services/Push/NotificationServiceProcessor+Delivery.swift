//
// NotificationServiceProcessor+Delivery.swift
// bitchat / bitchatNotificationServiceExtension
//
// Delivery completion registry, notification suppression tracking, untrusted
// gateway banner sanitization, and Cashu/media preview redaction.
//
// This is free and unencumbered software released into the public domain.
//

import Foundation
import Synchronization
import UserNotifications

extension NotificationServiceProcessor {
    /// Strips untrusted gateway userInfo keys and resets alert text and thread grouping
    /// to safe generic fallbacks so rogue gateways cannot spoof banners or threads.
    static func sanitizeUntrustedContent(_ mutable: UNMutableNotificationContent) {
        var sanitizedInfo = mutable.userInfo
        for key in strippedUntrustedUserInfoKeys {
            sanitizedInfo.removeValue(forKey: key)
        }
        mutable.userInfo = sanitizedInfo
        mutable.title = fallbackTitle
        mutable.subtitle = ""
        mutable.body = fallbackBody
        mutable.threadIdentifier = genericPrivateThreadID
    }

    static func shouldSuppressNotification(_ content: UNNotificationContent) -> Bool {
        (content.userInfo["bitchat_silent_control"] as? Bool) == true
    }

    /// Returns a genuinely empty `UNNotificationContent()` when `shouldSuppressNotification`
    /// is true and the extension holds `com.apple.developer.usernotifications.filtering`.
    /// When the restricted filtering entitlement is unavailable, returns a non-empty
    /// passive/silent replacement so iOS does not reject the empty content and fall back
    /// to displaying the original loud `time-sensitive` APNs alert.
    static func deliveryContent(
        for processedContent: UNMutableNotificationContent,
        supportsNotificationFiltering: Bool = true
    ) -> UNNotificationContent {
        if shouldSuppressNotification(processedContent) {
            if supportsNotificationFiltering {
                return UNNotificationContent()
            }
            let quiet = UNMutableNotificationContent()
            quiet.title = fallbackTitle
            quiet.subtitle = ""
            quiet.body = suppressedFallbackBody
            quiet.sound = nil
            quiet.badge = nil
            quiet.interruptionLevel = .passive
            quiet.relevanceScore = 0
            quiet.threadIdentifier = suppressedThreadID
            quiet.userInfo = ["bitchat_silent_control": true]
            return quiet
        }
        return processedContent
    }

    /// Thread-safe per-request completion registry for `UNNotificationServiceExtension`.
    /// Apple may reuse one `NotificationService` instance across overlapping push
    /// deliveries, so handlers and pre-sanitized timeout fallbacks must be tracked per
    /// `UNNotificationRequest.identifier` rather than in a single shared slot.
    final class DeliveryRegistry: Sendable {
        private struct Entry: @unchecked Sendable {
            let fallbackContent: UNNotificationContent
            let contentHandler: (UNNotificationContent) -> Void
        }

        private let pendingByRequestID = Mutex<[String: Entry]>([:])

        init() {}

        func register(
            requestID: String,
            fallbackContent: UNNotificationContent,
            contentHandler: @escaping (UNNotificationContent) -> Void
        ) {
            let entry = Entry(fallbackContent: fallbackContent, contentHandler: contentHandler)
            let displaced: Entry? = pendingByRequestID.withLock { pendingByRequestID in
                pendingByRequestID.updateValue(entry, forKey: requestID)
            }
            if let displaced {
                displaced.contentHandler(displaced.fallbackContent)
            }
        }

        func deliverOnce(requestID: String, content: UNNotificationContent) {
            let entry: Entry? = pendingByRequestID.withLock { pendingByRequestID in
                pendingByRequestID.removeValue(forKey: requestID)
            }
            entry?.contentHandler(content)
        }

        func expireAll() {
            let drained: [Entry] = pendingByRequestID.withLock { pendingByRequestID in
                let entries = Array(pendingByRequestID.values)
                pendingByRequestID.removeAll()
                return entries
            }
            for entry in drained {
                entry.contentHandler(entry.fallbackContent)
            }
        }
    }

    /// Atomically pops previously delivered suppressed notification identifiers (so the
    /// extension can remove stale quiet cards from Notification Center) and records
    /// `currentRequestID` when the current push is a non-filtered suppressed control.
    static func takeAndRecordSuppressedRequestIDs(
        currentRequestID: String,
        isCurrentSuppressed: Bool,
        in sharedDefaults: UserDefaults?,
        expectedPanicGeneration: UInt64? = nil,
        lockFileURL: URL? = nil
    ) -> [String] {
        guard let sharedDefaults else { return [] }
        let trimmedID = currentRequestID.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = withSharedStateLock(
            defaults: sharedDefaults,
            lockFileURL: lockFileURL
        ) { lockFD -> [String] in
            _ = sharedDefaults.synchronize()
            // Do not re-write `suppressedRequestIDsKey` after a panic wipe fenced this run.
            if let expectedPanicGeneration,
               readPanicGenerationLocked(from: sharedDefaults, lockFileFD: lockFD) != expectedPanicGeneration {
                return []
            }
            let existing = sharedDefaults.stringArray(forKey: suppressedRequestIDsKey) ?? []
            let stale = existing.filter { !$0.isEmpty && $0 != trimmedID }
            if isCurrentSuppressed && !trimmedID.isEmpty {
                var next = [trimmedID]
                if next.count > maxSuppressedRequestIDs {
                    next = Array(next.suffix(maxSuppressedRequestIDs))
                }
                sharedDefaults.set(next, forKey: suppressedRequestIDsKey)
            } else if !existing.isEmpty {
                sharedDefaults.removeObject(forKey: suppressedRequestIDsKey)
            }
            _ = sharedDefaults.synchronize()
            return stale
        }
        switch result {
        case .acquired(let stale):
            return stale
        case .lockFailed:
            return []
        }
    }

    /// Drains all tracked suppressed notification request identifiers so the main app
    /// can clear any lingering passive sync cards from Notification Center.
    static func drainSuppressedRequestIDs(
        in sharedDefaults: UserDefaults?,
        lockFileURL: URL? = nil
    ) -> [String] {
        guard let sharedDefaults else { return [] }
        let result = withSharedStateLock(
            defaults: sharedDefaults,
            lockFileURL: lockFileURL
        ) { _ -> [String] in
            _ = sharedDefaults.synchronize()
            let existing = (sharedDefaults.stringArray(forKey: suppressedRequestIDsKey) ?? [])
                .filter { !$0.isEmpty }
            if !existing.isEmpty {
                sharedDefaults.removeObject(forKey: suppressedRequestIDsKey)
                _ = sharedDefaults.synchronize()
            }
            return existing
        }
        switch result {
        case .acquired(let ids):
            return ids
        case .lockFailed:
            return []
        }
    }


    // MARK: - Preview Sanitization

    /// Sanitizes message content for lock-screen notification previews so encrypted
    /// remote media keys/URLs (`[bitchat-media:v1:...]`), media prefixes, and Cashu
    /// bearer ecash tokens (`cashuA`/`cashuB`) are never rendered verbatim.
    static func sanitizePreviewText(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let emoji = reactionEmoji(in: text) {
            return String(format: localized("push.preview.reacted", fallback: "Reacted %@"), emoji)
        }
        // Strip leading reply metadata block (`[reply:<id>|<sender>|<snippet>]\n...`) if present,
        // matching the closing `]` of the header line rather than any `]` inside the quoted snippet.
        if text.hasPrefix("[reply:") {
            if let newlineIdx = text.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
                let headerLine = text[..<newlineIdx].trimmingCharacters(in: .whitespaces)
                if headerLine.hasSuffix("]") {
                    let after = text[text.index(after: newlineIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !after.isEmpty {
                        text = after
                    }
                }
            } else if let closeIdx = text.lastIndex(of: "]") {
                let after = text[text.index(after: closeIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !after.isEmpty {
                    text = after
                }
            }
        }
        // Strip BitChat wire quoted-reply prefix (`> @sender: snippet\nbody`) if present.
        if text.hasPrefix("> @"), let newlineIdx = text.firstIndex(of: "\n") {
            let after = text[text.index(after: newlineIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !after.isEmpty {
                text = after
            }
        }

        if text.contains("[bitchat-media:") {
            return localized("push.preview.encrypted_media", fallback: "Encrypted media")
        }
        if text.hasPrefix("[voice]") {
            return localized("push.preview.voice_message", fallback: "Voice message")
        }
        if text.hasPrefix("[image]") {
            return localized("push.preview.photo", fallback: "Photo")
        }
        if text.hasPrefix("[file]") {
            return localized("push.preview.file", fallback: "File")
        }
        if containsCashuBearerToken(text) {
            return localized("push.preview.cashu_ecash", fallback: "Cashu ecash")
        }

        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.count > 240 ? String(collapsed.prefix(240)) + "…" : collapsed
    }

    /// The emoji of a standalone `[react:<id>:<emoji>]` message, or `nil`.
    /// The app's parser, `MessageInteractionCodec`, is not in the extension target.
    /// Only a single emoji passes, so the banner never shows other text as a reaction.
    private static func reactionEmoji(in text: String) -> String? {
        guard text.hasPrefix("[react:"), text.hasSuffix("]") else { return nil }
        let fields = text.dropFirst("[react:".count).dropLast()
            .split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2,
              (1...16).contains(fields[0].count),
              fields[1].count == 1 else { return nil }
        let scalars = fields[1].unicodeScalars
        let isKeycap = scalars.contains("\u{20E3}")
        guard scalars.count <= 16,
              isKeycap || scalars.contains(where: { $0.properties.isEmoji && !$0.isASCII }) else { return nil }
        return String(fields[1])
    }

    /// Fast UTF-8 prefilter so plain-text search can skip token scanning when a string
    /// contains neither `cashuA`/`cashuB`, a `cashu:` URI scheme, nor percent-encoded `c`.
    static func mightContainCashuBearerToken(_ text: String) -> Bool {
        text.utf8.withContiguousStorageIfAvailable(scanCashuHint)
            ?? Array(text.utf8).withUnsafeBufferPointer(scanCashuHint)
    }

    private static func scanCashuHint(_ utf8: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = utf8.count
        guard count >= 12 else { return false }
        var i = 0
        while i < count {
            let b0 = utf8[i]
            if b0 == UInt8(ascii: "%"), i + 2 < count,
               utf8[i + 1] == UInt8(ascii: "6") || utf8[i + 1] == UInt8(ascii: "4"),
               utf8[i + 2] == UInt8(ascii: "3") {
                return true
            }
            if i + 5 < count,
               (b0 | 0x20) == UInt8(ascii: "c"),
               (utf8[i + 1] | 0x20) == UInt8(ascii: "a"),
               (utf8[i + 2] | 0x20) == UInt8(ascii: "s"),
               (utf8[i + 3] | 0x20) == UInt8(ascii: "h"),
               (utf8[i + 4] | 0x20) == UInt8(ascii: "u") {
                let next = utf8[i + 5]
                if (b0 == UInt8(ascii: "c")
                    && utf8[i + 1] == UInt8(ascii: "a")
                    && utf8[i + 2] == UInt8(ascii: "s")
                    && utf8[i + 3] == UInt8(ascii: "h")
                    && utf8[i + 4] == UInt8(ascii: "u")
                    && (next == UInt8(ascii: "A") || next == UInt8(ascii: "B")))
                    || next == UInt8(ascii: ":") {
                    return true
                }
            }
            i += 1
        }
        return false
    }

    private static let leadingTokenPunctuation = Set("\"'([{<>*_~`“‘«—–")
    private static let trailingTokenPunctuation = Set("\"'.,;:!?)]}>*~`”’»")
    private static let maxCashuPercentDecodeBytes = 160_000

    static func containsCashuBearerToken(_ text: String) -> Bool {
        guard mightContainCashuBearerToken(text) else { return false }
        for rawSlice in text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            let word = trimWrapperPunctuation(rawSlice)
            guard word.utf8.count >= 12 else { continue }
            if hasCaseInsensitiveASCIIPrefix(word, "http://") || hasCaseInsensitiveASCIIPrefix(word, "https://") {
                // Skip HTTP(S) authority and path segments (e.g. `github.com/cashuBTC/nuts/...`),
                // inspecting only query/fragment values where web-wallet redeem links place tokens.
                guard let qfIndex = word.firstIndex(where: { $0 == "?" || $0 == "#" }) else {
                    continue
                }
                let suffix = word[word.index(after: qfIndex)...]
                for part in suffix.split(whereSeparator: { $0 == "?" || $0 == "#" || $0 == "&" || $0 == "=" }) {
                    let candidate = decodePercentIfBounded(trimWrapperPunctuation(part))
                    if hasBareCashuToken(in: candidate[...]) {
                        return true
                    }
                }
                continue
            }
            if hasCaseInsensitiveASCIIPrefix(word, "cashu://") {
                let stripped = word.dropFirst(8)
                let decoded = trimWrapperPunctuation(decodePercentIfBounded(stripped)[...])
                if startsWithCashuPayload(decoded) {
                    return true
                }
                continue
            }
            if hasCaseInsensitiveASCIIPrefix(word, "cashu:") {
                let stripped = word.dropFirst(6)
                let decoded = trimWrapperPunctuation(decodePercentIfBounded(stripped)[...])
                if startsWithCashuPayload(decoded) {
                    return true
                }
                continue
            }
            if hasBareCashuToken(in: word) {
                return true
            }
        }
        return false
    }

    private static func trimWrapperPunctuation(_ slice: Substring) -> Substring {
        var start = slice.startIndex
        var end = slice.endIndex
        while start < end, leadingTokenPunctuation.contains(slice[start]) {
            start = slice.index(after: start)
        }
        while end > start {
            let prev = slice.index(before: end)
            guard trailingTokenPunctuation.contains(slice[prev]) else { break }
            end = prev
        }
        return slice[start..<end]
    }

    private static func hasCaseInsensitiveASCIIPrefix(_ slice: Substring, _ lowerPrefix: StaticString) -> Bool {
        let prefixCount = lowerPrefix.utf8CodeUnitCount
        guard slice.utf8.count >= prefixCount else { return false }
        return lowerPrefix.withUTF8Buffer { pBuf in
            var idx = slice.utf8.startIndex
            for i in 0..<prefixCount {
                let b = slice.utf8[idx]
                let lower = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                if lower != pBuf[i] { return false }
                idx = slice.utf8.index(after: idx)
            }
            return true
        }
    }

    private static func decodePercentIfBounded(_ slice: Substring) -> String {
        guard slice.utf8.count <= maxCashuPercentDecodeBytes,
              slice.utf8.contains(UInt8(ascii: "%")),
              let decoded = String(slice).removingPercentEncoding else {
            return String(slice)
        }
        return decoded
    }

    private static func hasBareCashuToken(in slice: Substring) -> Bool {
        for prefix in ["cashuA", "cashuB"] {
            var searchStart = slice.startIndex
            while let range = slice.range(of: prefix, range: searchStart..<slice.endIndex) {
                let atValidBoundary: Bool
                if range.lowerBound == slice.startIndex {
                    atValidBoundary = true
                } else {
                    let prev = slice[slice.index(before: range.lowerBound)]
                    // Markdown, typographic quotes and Unicode dashes can
                    // wrap a token; URL/path separators and token characters
                    // do not start a bare token.
                    atValidBoundary = prev == "`" || prev == "=" ||
                        (prev.isPunctuation && !"/\\_.-".contains(prev))
                }
                if atValidBoundary, startsWithCashuPayload(slice[range.lowerBound...]) {
                    return true
                }
                searchStart = range.upperBound
            }
        }
        return false
    }

    private static func startsWithCashuPayload(_ slice: Substring) -> Bool {
        let isV3: Bool
        if slice.hasPrefix("cashuA") {
            isV3 = true
        } else if slice.hasPrefix("cashuB") {
            isV3 = false
        } else {
            return false
        }
        let body = slice.dropFirst(6)
        // Standard-Base64 V3 JSON tokens (`{"...` -> `ey...` / `ew...`) may contain `/`;
        // V4 CBOR (`cashuB`) is Base64URL and path-like `/` segments (`cashuBTC/nuts/...`) are never tokens.
        let allowSlash = isV3 && (body.hasPrefix("ey") || body.hasPrefix("ew"))
        var idx = body.startIndex
        var validCount = 0
        while idx < body.endIndex && validCount < 12 {
            let ch = body[idx]
            let isAllowed = ch.isASCII && (
                ch.isLetter
                    || ch.isNumber
                    || ch == "-"
                    || ch == "_"
                    || ch == "+"
                    || ch == "="
                    || ch == "."
                    || (allowSlash && ch == "/")
            )
            guard isAllowed else { break }
            validCount += 1
            idx = body.index(after: idx)
        }
        return validCount >= 12
    }

}
