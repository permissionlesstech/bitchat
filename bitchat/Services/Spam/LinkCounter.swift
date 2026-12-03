//
// LinkCounter.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// Counts links: scheme URLs, `www.` hosts and bare domains such as
/// `example.com/path`. Email addresses and abbreviations like `e.g.` don't
/// count. Same pattern as Android, so both apps rate-limit the same messages.
enum LinkCounter {
    private static let link: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![\w@.\-])(?:https?://[^\s<>]+|www\.[^\s<>]+|[a-z0-9\-]+(?:\.[a-z0-9\-]+)*\.[a-z]{2,}(?:/[^\s<>]*)?)(?![\w@])"#,
        options: [.caseInsensitive]
    )

    static func count(_ text: String) -> Int {
        guard let link, mayContainLink(text) else { return 0 }
        return link.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    /// Every branch of `link` contains either `.` (domains / `www.`) or `://` (`https?://`),
    /// so plain chat lines without either can skip `NSRegularExpression` and `NSString` bridging.
    private static func mayContainLink(_ text: String) -> Bool {
        if let fast = text.utf8.withContiguousStorageIfAvailable({ hasDotOrSchemeSeparator($0) }) {
            return fast
        }
        var colonState = 0
        for byte in text.utf8 {
            if byte == 0x2E { return true }
            if byte == 0x3A {
                colonState = 1
            } else if byte == 0x2F && (colonState == 1 || colonState == 2) {
                colonState += 1
                if colonState == 3 { return true }
            } else {
                colonState = 0
            }
        }
        return false
    }

    private static func hasDotOrSchemeSeparator(_ utf8: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = utf8.count
        var i = 0
        while i < count {
            let byte = utf8[i]
            if byte == 0x2E { return true }
            if byte == 0x3A && i + 2 < count && utf8[i + 1] == 0x2F && utf8[i + 2] == 0x2F {
                return true
            }
            i &+= 1
        }
        return false
    }
}
