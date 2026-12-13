//
// MessageTextHelpers.swift
// Shared text parsing helpers for message rendering.
//

import BitFoundation
import Foundation

extension BitchatMessage {
    /// The row's payment chips and collapse decision, scanned on first use
    /// and cached on the message: a row re-renders far more often than its
    /// immutable `content` could change.
    var contentScan: ContentScan {
        if let cached = getCachedContentScan() {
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
        setCachedContentScan(scan)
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

    /// True when the message should collapse behind Show more in the UI.
    /// Length alone decides this — embedding a Cashu-looking token must not
    /// disable the guard (remote DoS via unbounded layout).
    func isLongForDisplay(
        lengthThreshold: Int = TransportConfig.uiLongMessageLengthThreshold,
        tokenThreshold: Int = TransportConfig.uiVeryLongTokenThreshold
    ) -> Bool {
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

    private static let lightningAlwaysStopDelimiters = Set(
        "<>\"`”’“‘…»›\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"
    )
    private static let lightningURLProseTrailingDelimiters = Set(".,;:")
    private static let lightningNonURLTrailingDelimiters = Set(".,;:!?>\"'`”’“‘…»›*_~")
    private static let allowedLightningURLSchemes: Set<String> = [
        "lnurlp", "lnurlw", "lnurlc", "keyauth", "https", "http"
    ]

    private enum LightningOuterContext {
        case literalDelimiter       // <...>, `...`, "...", “...”
        case doubleAsterisk         // **...**
        case singleAsterisk         // *...*
        case doubleUnderscore       // __...__
        case singleUnderscore       // _..._
        case doubleTilde            // ~~...~~
        case singleQuote            // '...'
    }

    private static let lightningBiDiFormatScalars: Set<Unicode.Scalar> = [
        "\u{200E}", "\u{200F}",
        "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
        "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}"
    ]

    private static func outerContext(before matchStart: String.Index, in source: String) -> LightningOuterContext? {
        var cursor = matchStart
        while cursor > source.startIndex {
            let prevScalarIndex = source.unicodeScalars.index(before: cursor)
            if lightningBiDiFormatScalars.contains(source.unicodeScalars[prevScalarIndex]) {
                cursor = prevScalarIndex
            } else {
                break
            }
        }
        let prefix = source[..<cursor]
        if let last = prefix.last, last == "<" || last == "`" || last == "\"" || last == "“" {
            return .literalDelimiter
        }
        if prefix.hasSuffix("**") { return .doubleAsterisk }
        if prefix.hasSuffix("*") { return .singleAsterisk }
        if prefix.hasSuffix("__") { return .doubleUnderscore }
        if prefix.hasSuffix("_") { return .singleUnderscore }
        if prefix.hasSuffix("~~") { return .doubleTilde }
        if prefix.hasSuffix("'") { return .singleQuote }
        return nil
    }

    private static func hasASCIIPrefixLightningColon(_ slice: Substring) -> Bool {
        let utf8 = slice.utf8
        guard utf8.count >= 10 else { return false }
        let expected: [UInt8] = [
            UInt8(ascii: "l"), UInt8(ascii: "i"), UInt8(ascii: "g"), UInt8(ascii: "h"),
            UInt8(ascii: "t"), UInt8(ascii: "n"), UInt8(ascii: "i"), UInt8(ascii: "n"),
            UInt8(ascii: "g"), UInt8(ascii: ":")
        ]
        var idx = utf8.startIndex
        for i in 0..<9 {
            if (utf8[idx] | 0x20) != expected[i] { return false }
            utf8.formIndex(after: &idx)
        }
        return utf8[idx] == expected[9]
    }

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

    private static func isOnlyTrailingProseOrAdjacentScheme(_ tail: Substring) -> Bool {
        if tail.isEmpty { return true }
        if let first = tail.first,
           (first == "," || first == ";" || first == "—" || first == "–"),
           hasASCIIPrefixLightningColon(tail[tail.index(after: tail.startIndex)...]) {
            return true
        }
        return tail.allSatisfy { ch in
            lightningNonURLTrailingDelimiters.contains(ch)
                || lightningAlwaysStopDelimiters.contains(ch)
                || ch == ")" || ch == "]" || ch == "}"
        }
    }

    private static func trimLightningTrailingDelimiters(
        _ raw: Substring,
        payloadStart: String.Index,
        usesURLRules: Bool,
        outerContext: LightningOuterContext?
    ) -> (trimmed: Substring, stoppedAtIndex: String.Index?) {
        var parenDepth = 0
        var bracketDepth = 0
        var braceDepth = 0
        var lastKeptEnd = payloadStart
        var stoppedAtIndex: String.Index?

        var index = payloadStart
        while index < raw.endIndex {
            let ch = raw[index]
            if lightningAlwaysStopDelimiters.contains(ch) {
                stoppedAtIndex = raw.index(after: index)
                break
            }

            let nextIndex = raw.index(after: index)

            // Split adjacent `lightning:` URIs separated by `,`, `;`, or em/en-dash without spaces.
            if parenDepth == 0, bracketDepth == 0, braceDepth == 0,
               (ch == "," || ch == ";" || ch == "—" || ch == "–"),
               hasASCIIPrefixLightningColon(raw[nextIndex...]) {
                stoppedAtIndex = nextIndex
                break
            }

            // Close paired Markdown / single-quote outer wrappers before URL rules can keep them.
            if let outerContext {
                switch outerContext {
                case .doubleAsterisk where ch == "*" && raw[nextIndex...].first == "*":
                    stoppedAtIndex = raw.index(after: nextIndex)
                    return (trimLoneTrailingQuestionMark(raw[..<lastKeptEnd], preserveLiteral: false), stoppedAtIndex)
                case .doubleTilde where ch == "~" && raw[nextIndex...].first == "~":
                    stoppedAtIndex = raw.index(after: nextIndex)
                    return (trimLoneTrailingQuestionMark(raw[..<lastKeptEnd], preserveLiteral: false), stoppedAtIndex)
                case .doubleUnderscore where ch == "_" && raw[nextIndex...].first == "_":
                    let afterClose = raw.index(after: nextIndex)
                    if isOnlyTrailingProseOrAdjacentScheme(raw[afterClose...]) {
                        stoppedAtIndex = afterClose
                        return (trimLoneTrailingQuestionMark(raw[..<lastKeptEnd], preserveLiteral: false), stoppedAtIndex)
                    }
                case .singleAsterisk where ch == "*":
                    stoppedAtIndex = nextIndex
                    return (trimLoneTrailingQuestionMark(raw[..<lastKeptEnd], preserveLiteral: false), stoppedAtIndex)
                case .singleQuote where ch == "'":
                    stoppedAtIndex = nextIndex
                    return (trimLoneTrailingQuestionMark(raw[..<lastKeptEnd], preserveLiteral: false), stoppedAtIndex)
                case .singleUnderscore where ch == "_":
                    if isOnlyTrailingProseOrAdjacentScheme(raw[nextIndex...]) {
                        stoppedAtIndex = nextIndex
                        return (trimLoneTrailingQuestionMark(raw[..<lastKeptEnd], preserveLiteral: false), stoppedAtIndex)
                    }
                default:
                    break
                }
            }

            let keep: Bool
            switch ch {
            case "(":
                parenDepth += 1
                keep = false
            case ")":
                if parenDepth == 0 {
                    return (
                        trimLoneTrailingQuestionMark(raw[..<lastKeptEnd], preserveLiteral: outerContext == .literalDelimiter),
                        nextIndex
                    )
                }
                parenDepth -= 1
                keep = true
            case "[":
                bracketDepth += 1
                keep = false
            case "]":
                if bracketDepth == 0 {
                    return (
                        trimLoneTrailingQuestionMark(raw[..<lastKeptEnd], preserveLiteral: outerContext == .literalDelimiter),
                        nextIndex
                    )
                }
                bracketDepth -= 1
                keep = true
            case "{":
                braceDepth += 1
                keep = false
            case "}":
                if braceDepth == 0 {
                    return (
                        trimLoneTrailingQuestionMark(raw[..<lastKeptEnd], preserveLiteral: outerContext == .literalDelimiter),
                        nextIndex
                    )
                }
                braceDepth -= 1
                keep = true
            default:
                if usesURLRules {
                    let keepProse = (outerContext == .literalDelimiter && stoppedAtIndex == nil)
                    keep = keepProse || !lightningURLProseTrailingDelimiters.contains(ch)
                } else {
                    keep = !lightningNonURLTrailingDelimiters.contains(ch)
                }
            }
            if keep {
                lastKeptEnd = nextIndex
            }
            index = nextIndex
        }

        // When a URL/query payload is explicitly wrapped in `<...>`, `` `...` ``, or `"..."` and
        // closed by that delimiter, preserve literal trailing `.`/`,` inside the wrapper.
        if usesURLRules, outerContext == .literalDelimiter, let stop = stoppedAtIndex {
            let delimiterStart = raw.index(before: stop)
            if delimiterStart > payloadStart, lightningAlwaysStopDelimiters.contains(raw[delimiterStart]) {
                return (raw[..<delimiterStart], stop)
            }
        }

        let trimmed = trimLoneTrailingQuestionMark(
            raw[..<lastKeptEnd],
            preserveLiteral: false
        )
        return (trimmed, stoppedAtIndex)
    }

    private static func trimLoneTrailingQuestionMark(
        _ candidate: Substring,
        preserveLiteral: Bool
    ) -> Substring {
        guard !preserveLiteral, candidate.last == "?" else { return candidate }
        let withoutLast = candidate.dropLast()
        // Only strip `?` when it introduces an empty query (`Did you pay lightning:https://.../?`),
        // never when `?` is inside an already-open query value.
        if !withoutLast.contains("?") {
            return withoutLast
        }
        return candidate
    }

    private static func normalizeValidatedLightningURL(
        body: Substring,
        query: Substring?
    ) -> String? {
        let fullCandidate = query.map { "\(body)?\($0)" } ?? String(body)
        guard let fullComponents = URLComponents(string: fullCandidate) else {
            return nil
        }
        if let port = fullComponents.port, !(1...65_535).contains(port) {
            return nil
        }
        guard var bodyComponents = URLComponents(string: String(body)),
              let scheme = bodyComponents.scheme?.lowercased(),
              allowedLightningURLSchemes.contains(scheme),
              let host = bodyComponents.percentEncodedHost,
              !host.isEmpty else {
            return nil
        }
        bodyComponents.scheme = scheme
        bodyComponents.percentEncodedHost = host.lowercased()
        guard let normalizedBody = bodyComponents.string else {
            return nil
        }
        return query.map { "\(normalizedBody)?\($0)" } ?? normalizedBody
    }

    private struct NormalizedLightningCandidate {
        let link: String
        let trimmedUTF16Length: Int
        let nextSearchOffsetDelta: Int?
    }

    private static func normalizeLightningURI(
        in source: String,
        matchStart: String.Index,
        matchEnd: String.Index
    ) -> NormalizedLightningCandidate? {
        let raw = source[matchStart..<matchEnd]
        guard hasASCIIPrefixLightningColon(raw) else { return nil }
        let payloadStart = raw.utf8.index(raw.utf8.startIndex, offsetBy: 10)
        guard payloadStart < raw.endIndex,
              let firstScalar = raw[payloadStart...].unicodeScalars.first,
              !firstScalar.properties.isGraphemeExtend,
              firstScalar.properties.canonicalCombiningClass == .notReordered else {
            return nil
        }

        let rawPayload = raw[payloadStart...]
        let usesURLRules = usesURLTrailingDelimiterRules(rawPayload)
        let context = outerContext(before: matchStart, in: source)
        let (trimmed, stoppedAtIndex) = trimLightningTrailingDelimiters(
            raw,
            payloadStart: payloadStart,
            usesURLRules: usesURLRules,
            outerContext: context
        )
        let earlyStopDelta = stoppedAtIndex.map { raw[..<$0].utf16.count }
        let rawUTF16Count = raw.utf16.count
        func rejected() -> NormalizedLightningCandidate? {
            earlyStopDelta.map { NormalizedLightningCandidate(link: "", trimmedUTF16Length: 0, nextSearchOffsetDelta: $0) }
        }
        func accepted(_ link: String, trimmedLen: Int, forceDelta: Int? = nil) -> NormalizedLightningCandidate? {
            guard URL(string: link) != nil else { return rejected() }
            let delta = forceDelta ?? earlyStopDelta ?? (trimmedLen < rawUTF16Count ? trimmedLen : nil)
            return NormalizedLightningCandidate(link: link, trimmedUTF16Length: trimmedLen, nextSearchOffsetDelta: delta)
        }

        guard trimmed.endIndex > payloadStart else { return rejected() }

        let fullTrimmedPayload = trimmed[payloadStart...]
        let hasDoubleSlash = fullTrimmedPayload.hasPrefix("//") && !fullTrimmedPayload.hasPrefix("///")
        let payload = hasDoubleSlash ? fullTrimmedPayload.dropFirst(2) : fullTrimmedPayload
        let schemeHeaderUTF16 = 10 + (hasDoubleSlash ? 2 : 0)
        guard !payload.isEmpty else { return rejected() }

        let queryIndex = payload.firstIndex(of: "?")
        let body = queryIndex.map { payload[..<$0] } ?? payload
        let query = queryIndex.map { payload[payload.index(after: $0)...] }
        let trimmedUTF16 = trimmed.utf16.count

        // 1. URL-form Lightning payload (`lnurlp://`, `https://`, etc. — not preceded by `lightning://`).
        if !hasDoubleSlash, hasURLScheme(body) {
            guard let normalizedURL = normalizeValidatedLightningURL(body: body, query: query) else {
                return rejected()
            }
            return accepted("lightning:\(normalizedURL)", trimmedLen: trimmedUTF16)
        }

        // 2. Lightning Address (`local@domain.tld`).
        if isLightningAddress(body), let atIndex = body.lastIndex(of: "@") {
            let local = body[..<atIndex]
            let domain = body[body.index(after: atIndex)...].lowercased()
            let normalizedAddress = "\(local)@\(domain)"
            let link = query.map { "lightning:\(normalizedAddress)?\($0)" } ?? "lightning:\(normalizedAddress)"
            return accepted(link, trimmedLen: trimmedUTF16)
        }

        // 3. Bech32 Lightning payload (clean or followed by non-alphanumeric separator like `—` or `⚡`).
        if !body.isEmpty {
            let lowerBody = body.lowercased()
            guard hasBech32LightningPrefix(lowerBody) else { return rejected() }
            if !isBech32LightningPayload(lowerBody) {
                let cleanPrefix = body.prefix { ch in
                    ch.isASCII && (ch.isLetter || ch.isNumber)
                }
                let lowerPrefix = cleanPrefix.lowercased()
                guard cleanPrefix.count >= 20, isBech32LightningPayload(lowerPrefix) else {
                    return rejected()
                }
                let prefixLength = schemeHeaderUTF16 + cleanPrefix.utf16.count
                return accepted("lightning:\(lowerPrefix)", trimmedLen: prefixLength, forceDelta: prefixLength)
            }
            if let query {
                let (rebuiltQuery, droppedTailUTF16, _) = rebuildFallbackQuery(query)
                let trimmedLen = trimmedUTF16 - droppedTailUTF16
                return accepted(
                    "lightning:\(lowerBody)?\(rebuiltQuery)",
                    trimmedLen: trimmedLen,
                    forceDelta: droppedTailUTF16 > 0 ? trimmedLen : nil
                )
            }
            return accepted("lightning:\(lowerBody)", trimmedLen: trimmedUTF16)
        }

        // 4. Empty body with BIP-21-style `?lightning=<valid-payload>` fallback query.
        if let query, !hasDoubleSlash {
            let (rebuiltQuery, droppedTailUTF16, hasValidFallback) = rebuildFallbackQuery(query)
            guard hasValidFallback else { return rejected() }
            let trimmedLen = trimmedUTF16 - droppedTailUTF16
            return accepted(
                "lightning:?\(rebuiltQuery)",
                trimmedLen: trimmedLen,
                forceDelta: droppedTailUTF16 > 0 ? trimmedLen : nil
            )
        }

        return rejected()
    }

    private static func rebuildFallbackQuery(
        _ query: Substring
    ) -> (rebuilt: String, droppedTailUTF16: Int, hasValidFallback: Bool) {
        let params = query.split(separator: "&", omittingEmptySubsequences: false)
        var rebuiltQuery = ""
        rebuiltQuery.reserveCapacity(query.utf8.count)
        var droppedTailUTF16 = 0
        var hasValidFallback = false

        for (idx, param) in params.enumerated() {
            if idx > 0 {
                rebuiltQuery.append("&")
            }
            let isLastParam = (idx == params.count - 1)
            if param.utf8.count >= 10,
               param.prefix(10).allSatisfy({ $0.isASCII }),
               param.prefix(10).lowercased() == "lightning=" {
                let value = param.dropFirst(10)
                rebuiltQuery.append("lightning=")
                if let normalized = normalizeFallbackQueryValue(value, allowTrailingProseTrim: isLastParam) {
                    rebuiltQuery.append(normalized.value)
                    if isLastParam {
                        droppedTailUTF16 = normalized.droppedTailUTF16
                    }
                    hasValidFallback = true
                } else {
                    rebuiltQuery.append(contentsOf: value)
                }
            } else {
                rebuiltQuery.append(contentsOf: param)
            }
        }
        return (rebuiltQuery, droppedTailUTF16, hasValidFallback)
    }

    private static func normalizeFallbackQueryValue(
        _ value: Substring,
        allowTrailingProseTrim: Bool
    ) -> (value: String, droppedTailUTF16: Int)? {
        guard !value.isEmpty else { return nil }
        let queryIndex = value.firstIndex(of: "?")
        let body = queryIndex.map { value[..<$0] } ?? value
        let query = queryIndex.map { value[value.index(after: $0)...] }

        if hasURLScheme(body) {
            guard let normalizedURL = normalizeValidatedLightningURL(body: body, query: query) else {
                return nil
            }
            return (normalizedURL, 0)
        }
        if isLightningAddress(body), let atIndex = body.lastIndex(of: "@") {
            let local = body[..<atIndex]
            let domain = body[body.index(after: atIndex)...].lowercased()
            let normalized = query.map { "\(local)@\(domain)?\($0)" } ?? "\(local)@\(domain)"
            return (normalized, 0)
        }
        let lowerBody = body.lowercased()
        guard hasBech32LightningPrefix(lowerBody) else { return nil }
        if isBech32LightningPayload(lowerBody) {
            let normalized = query.map { "\(lowerBody)?\($0)" } ?? lowerBody
            return (normalized, 0)
        }
        guard allowTrailingProseTrim, query == nil else { return nil }
        let cleanPrefix = body.prefix { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber)
        }
        let lowerPrefix = cleanPrefix.lowercased()
        guard cleanPrefix.count >= 20, isBech32LightningPayload(lowerPrefix) else {
            return nil
        }
        return (lowerPrefix, body.utf16.count - cleanPrefix.utf16.count)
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
        let fullLength = ns.length
        let full = NSRange(location: 0, length: fullLength)
        var candidates: [(location: Int, link: String)] = []
        var schemeRanges: [NSRange] = []

        // Collect `lightning:` URIs first so overlapping BOLT11/LNURL matches
        // inside a valid `lightning:...` token (e.g. URI or fallback query) are skipped.
        // Resumes from the trimmed end when a token stops early at punctuation or markup.
        var searchLocation = 0
        while searchLocation < fullLength,
              let match = MessageFormattingEngine.Patterns.lightningScheme.firstMatch(
                  in: self,
                  options: [],
                  range: NSRange(location: searchLocation, length: fullLength - searchLocation)
              ),
              match.numberOfRanges > 0 {
            let range = match.range(at: 0)
            guard let swiftRange = Range(range, in: self) else {
                searchLocation = range.location + Swift.max(1, range.length)
                continue
            }
            if let candidate = Self.normalizeLightningURI(
                in: self,
                matchStart: swiftRange.lowerBound,
                matchEnd: swiftRange.upperBound
            ) {
                if !candidate.link.isEmpty, candidate.trimmedUTF16Length > 0 {
                    let trimmedRange = NSRange(location: range.location, length: candidate.trimmedUTF16Length)
                    schemeRanges.append(trimmedRange)
                    candidates.append((range.location, candidate.link))
                }
                if let delta = candidate.nextSearchOffsetDelta, delta > 0, range.location + delta < range.location + range.length {
                    searchLocation = range.location + delta
                } else {
                    searchLocation = range.location + range.length
                }
            } else {
                searchLocation = range.location + range.length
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
