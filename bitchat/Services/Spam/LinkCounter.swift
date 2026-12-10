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
        guard let link, text.utf8.count >= 4, mightContainLink(text) else { return 0 }
        return link.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    /// Every branch of `link` requires either `.` (hostnames, `www.`) or `://`
    /// (`http://`, `https://`), so plain messages without either skip bridging
    /// to `NSString` and running ICU regexes altogether.
    private static func mightContainLink(_ text: String) -> Bool {
        if let result = text.utf8.withContiguousStorageIfAvailable({ buf in
            let count = buf.count
            var i = 0
            while i < count {
                let b = buf[i]
                if b == 0x2E { return true }
                if b == 0x3A, i &+ 2 < count, buf[i &+ 1] == 0x2F, buf[i &+ 2] == 0x2F {
                    return true
                }
                i &+= 1
            }
            return false
        }) {
            return result
        }
        var seenColon = false
        var slashRun = 0
        for b in text.utf8 {
            if b == 0x2E { return true }
            if seenColon {
                if b == 0x2F {
                    slashRun &+= 1
                    if slashRun == 2 { return true }
                    continue
                }
                seenColon = false
                slashRun = 0
            }
            if b == 0x3A {
                seenColon = true
                slashRun = 0
            }
        }
        return false
    }
}
