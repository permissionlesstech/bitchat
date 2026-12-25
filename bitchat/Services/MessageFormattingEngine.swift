//
// MessageFormattingEngine.swift
// bitchat
//
// Shared precompiled regex patterns and content hint scanner for message parsing.
// This is free and unencumbered software released into the public domain.
//

import Foundation

/// Shared precompiled regex patterns and hint scanner for message content parsing.
enum MessageFormattingEngine {
    /// Precompiled regex patterns for message content parsing
    enum Patterns {
        static let hashtag = SafeRegex.compile("#([a-zA-Z0-9_]+)")

        // Allow combining marks (\p{M}) after a non-extending starter so both NFD
        // accents and mark-bearing NFC scripts (Indic, Thai, Arabic) stay in one
        // token without fusing a leading mark/extender (e.g. U+0301, U+FF9E) into `@`
        // or splitting a `#abcd` suffix right before a trailing mark.
        static let mention = SafeRegex.compile(
            "@(?!\\p{Grapheme_Extend})([\\p{L}0-9_][\\p{L}\\p{M}0-9_]*(?:#[a-fA-F0-9]{4})?)(?!\\p{M})"
        )

        /// Trailing partial `@nickname` at the composer cursor — autocomplete only.
        static let mentionAutocomplete = SafeRegex.compile(
            "@(?!\\p{Grapheme_Extend})((?:[\\p{L}0-9_][\\p{L}\\p{M}0-9_]*)?)$"
        )

        // Ends on a base64url character, not `\b`: `-` is not a word character,
        // so a trailing `\b` stopped one short of a token whose encoding ends in
        // `-`, and that token no longer decoded. A `.` after the token is still
        // left out, and the minimum length is unchanged.
        static let cashu = SafeRegex.compile("\\bcashu[AB][A-Za-z0-9._-]{39,}[A-Za-z0-9_-]")

        static let bolt11 = SafeRegex.compile("(?i)\\bln(bc|tb|bcrt)[0-9][a-z0-9]{50,}\\b")

        static let lnurl = SafeRegex.compile("(?i)\\blnurl1[a-z0-9]{20,}\\b")

        static let lightningScheme = SafeRegex.compile("(?i)\\blightning:[^\\s]+")

        static let linkDetector: NSDataDetector? = {
            try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        }()
    }

    /// The URL that a tap on a detected link opens. A web link typed without a
    /// scheme (`www.example.com`) gets `https://`; a URL with no scheme cannot open.
    static func linkURL(for matchText: String) -> URL? {
        // `example.com:8443` parses with `example.com` as its scheme, but an app
        // scheme such as `com.example.app:/callback` must stay as typed.
        if let url = URL(string: matchText), let scheme = url.scheme,
           matchText.contains("://") || !scheme.contains(".") {
            return url
        }
        let range = NSRange(location: 0, length: (matchText as NSString).length)
        let match = Patterns.linkDetector?.firstMatch(in: matchText, options: [], range: range)
        let detectedScheme = match?.url?.scheme?.lowercased()
        guard match?.range == range, detectedScheme == "http" || detectedScheme == "https" else {
            return URL(string: matchText)
        }
        return URL(string: "https://" + matchText)
    }

    struct ContentHints {
        var hasMentions = false
        var hasHashtags = false
        var hasURLs = false
        var hasLightning = false
        var hasCashu = false

        var any: Bool {
            hasMentions || hasHashtags || hasURLs || hasLightning || hasCashu
        }
    }

    /// Single-pass UTF-8 scanner that detects candidate rich tokens without
    /// allocating lowercased copies or bridging to NSString.
    static func scanContentHints(in content: String) -> ContentHints {
        if let hints = content.utf8.withContiguousStorageIfAvailable({ scanContentHintsBuffer($0) }) {
            return hints
        }
        return Array(content.utf8).withUnsafeBufferPointer { scanContentHintsBuffer($0) }
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
    }

    private static func scanContentHintsBuffer(_ utf8: UnsafeBufferPointer<UInt8>) -> ContentHints {
        var hints = ContentHints()
        let count = utf8.count
        var i = 0
        while i < count {
            let b = utf8[i]
            switch b {
            case UInt8(ascii: "@"):
                hints.hasMentions = true
            case UInt8(ascii: "#"):
                hints.hasHashtags = true
            case UInt8(ascii: ":"):
                if !hints.hasURLs && i + 2 < count
                    && utf8[i + 1] == UInt8(ascii: "/")
                    && utf8[i + 2] == UInt8(ascii: "/") {
                    hints.hasURLs = true
                }
            case UInt8(ascii: "."):
                // `example.com`: the link detector decides whether it is a domain.
                if !hints.hasURLs && i > 0 && i + 1 < count
                    && (isASCIILetter(utf8[i - 1]) || isDigit(utf8[i - 1]))
                    && isASCIILetter(utf8[i + 1]) {
                    hints.hasURLs = true
                }
            case UInt8(ascii: "w"), UInt8(ascii: "W"):
                if !hints.hasURLs && i + 3 < count
                    && (utf8[i + 1] | 0x20) == UInt8(ascii: "w")
                    && (utf8[i + 2] | 0x20) == UInt8(ascii: "w")
                    && utf8[i + 3] == UInt8(ascii: ".") {
                    hints.hasURLs = true
                }
            case UInt8(ascii: "h"):
                if !hints.hasURLs && i + 3 < count
                    && utf8[i + 1] == UInt8(ascii: "t")
                    && utf8[i + 2] == UInt8(ascii: "t")
                    && utf8[i + 3] == UInt8(ascii: "p") {
                    hints.hasURLs = true
                }
            case UInt8(ascii: "l"), UInt8(ascii: "L"):
                if !hints.hasLightning {
                    if i + 3 < count && (utf8[i + 1] | 0x20) == UInt8(ascii: "n") {
                        let c2 = utf8[i + 2] | 0x20
                        let c3 = utf8[i + 3] | 0x20
                        // Match bolt11 ("lnbc", "lntb", "lnbcrt") or lnurl ("lnurl")
                        // without false positives on ordinary English words like "wellness" or "walnut".
                        if (c2 == UInt8(ascii: "b") && c3 == UInt8(ascii: "c"))
                            || (c2 == UInt8(ascii: "t") && c3 == UInt8(ascii: "b"))
                            || (c2 == UInt8(ascii: "u") && c3 == UInt8(ascii: "r")
                                && i + 4 < count && (utf8[i + 4] | 0x20) == UInt8(ascii: "l")) {
                            hints.hasLightning = true
                        }
                    } else if i + 9 < count
                        && (utf8[i + 1] | 0x20) == UInt8(ascii: "i")
                        && (utf8[i + 2] | 0x20) == UInt8(ascii: "g")
                        && (utf8[i + 3] | 0x20) == UInt8(ascii: "h")
                        && (utf8[i + 4] | 0x20) == UInt8(ascii: "t")
                        && (utf8[i + 5] | 0x20) == UInt8(ascii: "n")
                        && (utf8[i + 6] | 0x20) == UInt8(ascii: "i")
                        && (utf8[i + 7] | 0x20) == UInt8(ascii: "n")
                        && (utf8[i + 8] | 0x20) == UInt8(ascii: "g")
                        && utf8[i + 9] == UInt8(ascii: ":") {
                        hints.hasLightning = true
                    }
                }
            case UInt8(ascii: "c"), UInt8(ascii: "C"):
                if !hints.hasCashu && i + 4 < count
                    && (utf8[i + 1] | 0x20) == UInt8(ascii: "a")
                    && (utf8[i + 2] | 0x20) == UInt8(ascii: "s")
                    && (utf8[i + 3] | 0x20) == UInt8(ascii: "h")
                    && (utf8[i + 4] | 0x20) == UInt8(ascii: "u") {
                    hints.hasCashu = true
                }
            default:
                break
            }
            i += 1
        }
        return hints
    }
}
