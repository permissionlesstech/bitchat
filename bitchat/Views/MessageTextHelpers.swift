//
// MessageTextHelpers.swift
// Shared text parsing helpers for message rendering.
//

import BitFoundation
import Foundation

extension BitchatMessage {
    /// The row's payment chips and collapse decision, scanned on first use
    /// and stored in the bounded `@MainActor` render cache so repeated row
    /// renders skip regex passes without mutating the value-typed message.
    @MainActor
    var contentScan: ContentScan {
        if let cached = MessageRenderCache.shared.contentScan(for: self) {
            return cached
        }
        // Single-pass UTF-8 hint scan skips all four payment regexes on the
        // vast majority of plain chat lines.
        let hints = MessageFormattingEngine.scanContentHints(in: content)
        let scan = ContentScan(
            cashuLinks: hints.hasCashu ? content.extractCashuLinks() : [],
            lightningLinks: hints.hasLightning ? content.extractLightningLinks() : [],
            isLongForDisplay: content.isLongForDisplay()
        )
        MessageRenderCache.shared.setContentScan(scan, for: self)
        return scan
    }
}

extension String {
    /// Zero-allocation check: returns `true` on the first character that is
    /// neither whitespace nor a newline.
    var hasNonWhitespaceContent: Bool {
        contains { !$0.isWhitespace && !$0.isNewline }
    }

    // Detect if there is an extremely long token (no whitespace/newlines) that could break layout
    func hasVeryLongToken(threshold: Int) -> Bool {
        if utf8.count < threshold { return false }
        var current = 0
        for ch in self {
            if ch.isWhitespace || ch.isNewline {
                if current >= threshold { return true }
                current = 0
            } else {
                current += 1
                if current >= threshold { return true }
            }
        }
        return current >= threshold
    }

    private func hasMoreLines(than limit: Int) -> Bool {
        // Every line break takes at least one byte.
        guard utf8.count >= limit else { return false }
        var lines = 1
        for ch in self where ch.isNewline {
            lines += 1
            if lines > limit { return true }
        }
        return false
    }

    /// True when the message should collapse behind Show more in the UI.
    /// Length alone decides this — embedding a Cashu-looking token must not
    /// disable the guard (remote DoS via unbounded layout). Lines count too: a
    /// blank line is one character but takes a full row.
    func isLongForDisplay(
        lengthThreshold: Int = TransportConfig.uiLongMessageLengthThreshold,
        tokenThreshold: Int = TransportConfig.uiVeryLongTokenThreshold,
        lineLimit: Int = TransportConfig.uiLongMessageLineLimit
    ) -> Bool {
        if hasMoreLines(than: lineLimit) { return true }
        if utf8.count < min(lengthThreshold, tokenThreshold) { return false }
        return count > lengthThreshold || hasVeryLongToken(threshold: tokenThreshold)
    }

    /// True when rich formatting (regex / link detectors) should be skipped.
    /// Cashu presence used to exempt oversized content from the plain path;
    /// that let untrusted input force expensive formatting work.
    func isOversizedForRichFormatting(
        lengthThreshold: Int = 4000,
        tokenThreshold: Int = 1024
    ) -> Bool {
        if utf8.count < min(lengthThreshold, tokenThreshold) { return false }
        return count > lengthThreshold || hasVeryLongToken(threshold: tokenThreshold)
    }

    // Extract up to `max` distinct Cashu tokens (cashuA/cashuB), as the bare
    // bearer strings. Allow dot '.' and shorter lengths. The `cashu:` URI
    // form matches too — the token embedded after the scheme is the match.
    func extractCashuLinks(max: Int = 3) -> [String] {
        guard utf8.count >= 46, MessageFormattingEngine.scanContentHints(in: self).hasCashu else {
            return []
        }
        let regex = MessageFormattingEngine.Patterns.cashu
        let ns = self as NSString
        let range = NSRange(location: 0, length: ns.length)
        var found: [String] = []
        for m in regex.matches(in: self, range: range) where m.numberOfRanges > 0 {
            let token = ns.substring(with: m.range(at: 0))
            // Dedup: repeated tokens are one bearer instrument (and duplicate
            // ForEach IDs) — one chip is enough.
            if !found.contains(token) {
                found.append(token)
                if found.count >= max { break }
            }
        }
        return found
    }

    private static let lightningURLInvalidTrailingDelimiters = Set(">\"`”’“‘…»›")
    private static let lightningNonURLTrailingDelimiters = Set(".,;:!?>\"'`”’“‘…»›*_~")

    private static func hasURLScheme(_ body: Substring) -> Bool {
        guard let separator = body.range(of: "://") else { return false }
        let scheme = body[..<separator.lowerBound]
        guard let first = scheme.first, first.isASCII, first.isLetter else { return false }
        return scheme.dropFirst().allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }
    }

    private static func usesURLTrailingDelimiterRules(_ payload: Substring) -> Bool {
        if let queryIndex = payload.firstIndex(of: "?") {
            if hasURLScheme(payload[..<queryIndex]) {
                return true
            }
            let query = payload[payload.index(after: queryIndex)...]
            return query.contains { ch in
                !lightningNonURLTrailingDelimiters.contains(ch)
                    && ch != ")" && ch != "]" && ch != "}"
            }
        }
        return hasURLScheme(payload)
    }

    private static func isLightningAddress(_ body: Substring) -> Bool {
        guard let atIndex = body.firstIndex(of: "@"),
              atIndex == body.lastIndex(of: "@") else {
            return false
        }
        let local = body[..<atIndex]
        let domain = body[body.index(after: atIndex)...]
        guard !local.isEmpty, !domain.isEmpty, domain.contains(".") else {
            return false
        }
        let localValid = local.utf8.allSatisfy { byte in
            (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
                || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || byte == UInt8(ascii: ".")
                || byte == UInt8(ascii: "_")
                || byte == UInt8(ascii: "-")
                || byte == UInt8(ascii: "+")
        }
        guard localValid else { return false }
        let domainValid = domain.utf8.allSatisfy { byte in
            (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
                || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || byte == UInt8(ascii: ".")
                || byte == UInt8(ascii: "-")
        }
        guard domainValid,
              let first = domain.first, first.isASCII, first.isLetter || first.isNumber,
              let last = domain.last, last.isASCII, last.isLetter || last.isNumber else {
            return false
        }
        return true
    }

    private static func trimLightningTrailingDelimiters(
        _ raw: String,
        usesURLRules: Bool
    ) -> Substring {
        var parenDepth = 0
        var bracketDepth = 0
        var braceDepth = 0
        var lastKeptEnd = raw.startIndex

        for index in raw.indices {
            let ch = raw[index]
            if lightningURLInvalidTrailingDelimiters.contains(ch) {
                break
            }

            let keep: Bool
            switch ch {
            case "(":
                parenDepth += 1
                keep = true
            case ")":
                if parenDepth == 0 {
                    return raw[..<lastKeptEnd]
                }
                parenDepth -= 1
                keep = true
            case "[":
                bracketDepth += 1
                keep = true
            case "]":
                if bracketDepth == 0 {
                    return raw[..<lastKeptEnd]
                }
                bracketDepth -= 1
                keep = true
            case "{":
                braceDepth += 1
                keep = true
            case "}":
                if braceDepth == 0 {
                    return raw[..<lastKeptEnd]
                }
                braceDepth -= 1
                keep = true
            default:
                keep = usesURLRules || !lightningNonURLTrailingDelimiters.contains(ch)
            }
            if keep {
                lastKeptEnd = raw.index(after: index)
            }
        }
        return raw[..<lastKeptEnd]
    }

    private static func normalizeLightningURI(_ raw: String) -> (link: String, trimmedUTF16Length: Int)? {
        guard raw.count > "lightning:".count else { return nil }
        let rawPayload = raw.dropFirst("lightning:".count)
        let usesURLRules = usesURLTrailingDelimiterRules(rawPayload)
        let trimmed = trimLightningTrailingDelimiters(raw, usesURLRules: usesURLRules)
        guard trimmed.count > "lightning:".count else { return nil }
        let payload = trimmed.dropFirst("lightning:".count)
        let body = payload.firstIndex(of: "?").map { payload[..<$0] } ?? payload
        if !hasURLScheme(body), !isLightningAddress(body) {
            let lowerBody = body.lowercased()
            if hasBech32LightningPrefix(lowerBody), !isBech32LightningPayload(lowerBody) {
                let cleanPrefix = body.prefix { ch in
                    ch.isASCII && (ch.isLetter || ch.isNumber)
                }
                let lowerPrefix = cleanPrefix.lowercased()
                guard cleanPrefix.count >= 20, isBech32LightningPayload(lowerPrefix) else {
                    return nil
                }
                let prefixLength = "lightning:".utf16.count + cleanPrefix.utf16.count
                return ("lightning:\(lowerPrefix)", prefixLength)
            }
        }
        return ("lightning:\(normalizeLightningPayload(payload))", trimmed.utf16.count)
    }

    private static func normalizeLightningPayload(
        _ payload: Substring,
        allowFallbackQuery: Bool = true
    ) -> String {
        guard let queryIndex = payload.firstIndex(of: "?") else {
            return normalizeLightningPayloadBody(payload)
        }
        let body = payload[..<queryIndex]
        let normalizedBody = normalizeLightningPayloadBody(body)
        let query = payload[payload.index(after: queryIndex)...]
        let supportsFallbackQuery = allowFallbackQuery
            && (body.isEmpty || isBech32LightningPayload(normalizedBody))
        guard supportsFallbackQuery else {
            return "\(normalizedBody)?\(query)"
        }
        var rebuiltQuery = ""
        rebuiltQuery.reserveCapacity(query.utf8.count)
        var isFirst = true
        for param in query.split(separator: "&", omittingEmptySubsequences: false) {
            if isFirst {
                isFirst = false
            } else {
                rebuiltQuery.append("&")
            }
            if param.count >= 10, param.prefix(10).lowercased() == "lightning=" {
                let value = param.dropFirst(10)
                rebuiltQuery.append("lightning=")
                rebuiltQuery.append(normalizeLightningPayload(value, allowFallbackQuery: false))
            } else {
                rebuiltQuery.append(contentsOf: param)
            }
        }
        return "\(normalizedBody)?\(rebuiltQuery)"
    }

    private static func normalizeLightningPayloadBody(_ body: Substring) -> String {
        guard !body.isEmpty else { return "" }
        if hasURLScheme(body) {
            if var components = URLComponents(string: String(body)) {
                components.scheme = components.scheme?.lowercased()
                components.percentEncodedHost = components.percentEncodedHost?.lowercased()
                return components.string ?? String(body)
            }
            return String(body)
        }
        if isLightningAddress(body), let atIndex = body.lastIndex(of: "@") {
            let local = body[..<atIndex]
            let domain = body[body.index(after: atIndex)...].lowercased()
            return "\(local)@\(domain)"
        }
        let lower = body.lowercased()
        if isBech32LightningPayload(lower) {
            return lower
        }
        return String(body)
    }

    private static func hasBech32LightningPrefix(_ lower: String) -> Bool {
        if lower.hasPrefix("lnurl1")
            || lower.hasPrefix("lno1")
            || lower.hasPrefix("lnr1")
            || lower.hasPrefix("lni1") {
            return true
        }
        for hrp in ["lnbcrt", "lntbs", "lnbc", "lntb", "lnsb"] where lower.hasPrefix(hrp) {
            if let next = lower.dropFirst(hrp.count).first, next.isASCII, next.isNumber {
                return true
            }
        }
        return false
    }

    private static func isBech32LightningPayload(_ lower: String) -> Bool {
        hasBech32LightningPrefix(lower)
            && lower.utf8.allSatisfy { byte in
                (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                    || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            }
    }

    // Extract up to `max` distinct Lightning payloads (scheme, BOLT11, LNURL).
    // Returned as `lightning:<payload>` URIs with scheme, host, and bech32 payloads normalized to lowercase.
    func extractLightningLinks(max: Int = 3) -> [String] {
        guard max > 0, MessageFormattingEngine.scanContentHints(in: self).hasLightning else {
            return []
        }
        let ns = self as NSString
        let full = NSRange(location: 0, length: ns.length)
        var candidates: [(location: Int, link: String)] = []
        var schemeRanges: [NSRange] = []

        // Collect `lightning:` URIs first so overlapping BOLT11/LNURL matches
        // inside a valid `lightning:...` token (e.g. URI or fallback query) are skipped.
        for m in MessageFormattingEngine.Patterns.lightningScheme.matches(in: self, range: full)
        where m.numberOfRanges > 0 {
            let range = m.range(at: 0)
            let raw = ns.substring(with: range)
            if let normalized = Self.normalizeLightningURI(raw) {
                let trimmedRange = NSRange(location: range.location, length: normalized.trimmedUTF16Length)
                schemeRanges.append(trimmedRange)
                candidates.append((range.location, normalized.link))
            }
        }

        // `schemeRanges` is sorted ascending and disjoint (from NSRegularExpression),
        // so binary search bounds overlap checks to O(log S) per bare payload.
        func overlapsScheme(_ range: NSRange) -> Bool {
            var low = 0
            var high = schemeRanges.count - 1
            let rangeEnd = range.location + range.length
            while low <= high {
                let mid = (low + high) / 2
                let candidate = schemeRanges[mid]
                let candidateEnd = candidate.location + candidate.length
                if candidateEnd <= range.location {
                    low = mid + 1
                } else if rangeEnd <= candidate.location {
                    high = mid - 1
                } else {
                    return true
                }
            }
            return false
        }

        for pattern in [MessageFormattingEngine.Patterns.bolt11, MessageFormattingEngine.Patterns.lnurl] {
            for m in pattern.matches(in: self, range: full) where m.numberOfRanges > 0 {
                let range = m.range(at: 0)
                guard !overlapsScheme(range) else { continue }
                let payload = ns.substring(with: range).lowercased()
                candidates.append((range.location, "lightning:\(payload)"))
            }
        }

        candidates.sort { $0.location < $1.location }

        // Dedup normalized URIs: one chip per distinct link prevents SwiftUI
        // duplicate ForEach IDs and preserves chip slots up to `max`.
        var results: [String] = []
        var seen = Set<String>()
        for candidate in candidates where seen.insert(candidate.link).inserted {
            results.append(candidate.link)
            if results.count >= max { break }
        }
        return results
    }
}
