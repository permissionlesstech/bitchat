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
        // Chat is almost always ASCII. The expression above is correct, and
        // expensive: 20,000 plain messages took 0.247s, the scan below took
        // 0.0090s, about 27x. Non-ASCII still uses the expression so the two
        // stay in agreement.
        if let ascii = countASCII(text) { return ascii }
        guard let link else { return 0 }
        return link.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    /// `nil` when `text` has a non-ASCII byte.
    private static func countASCII(_ text: String) -> Int? {
        let http: [UInt8] = Array("http://".utf8)
        let https: [UInt8] = Array("https://".utf8)
        let www: [UInt8] = Array("www.".utf8)
        var text = text
        var result = 0
        var rejected = false
        text.withUTF8 { raw in
            guard let base = raw.baseAddress else { return }
            let n = raw.count
            for index in 0..<n where base[index] >= 128 {
                rejected = true
                return
            }
            var i = 0
            while i < n {
                let prevOK = i == 0 || !blocksLookbehind(base[i &- 1])
                if !prevOK {
                    i &+= 1
                    continue
                }
                if starts(base, n, i, https) {
                    let end = run(base, n, from: i &+ https.count)
                    if end > i &+ https.count && accept(base, n, end: end, into: &result, index: &i) { continue }
                } else if starts(base, n, i, http) {
                    let end = run(base, n, from: i &+ http.count)
                    if end > i &+ http.count && accept(base, n, end: end, into: &result, index: &i) { continue }
                }
                if starts(base, n, i, www) {
                    let end = run(base, n, from: i &+ www.count)
                    if end > i &+ www.count && accept(base, n, end: end, into: &result, index: &i) { continue }
                }
                if isDomainChar(base[i]), let end = bareDomainEnd(base, n, from: i),
                   accept(base, n, end: end, into: &result, index: &i) {
                    continue
                }
                i &+= 1
            }
        }
        return rejected ? nil : result
    }

    private static func blocksLookbehind(_ byte: UInt8) -> Bool {
        isWord(byte) || byte == UInt8(ascii: "@") || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "-")
    }

    private static func isWord(_ byte: UInt8) -> Bool {
        isLetter(byte) || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) || byte == UInt8(ascii: "_")
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
    }

    private static func isDomainChar(_ byte: UInt8) -> Bool {
        isLetter(byte) || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) || byte == UInt8(ascii: "-")
    }

    private static func isGap(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || (byte >= 0x09 && byte <= 0x0D)
            || byte == UInt8(ascii: "<") || byte == UInt8(ascii: ">")
    }

    private static func starts(_ base: UnsafePointer<UInt8>, _ n: Int, _ i: Int, _ literal: [UInt8]) -> Bool {
        if i &+ literal.count > n { return false }
        for offset in 0..<literal.count {
            var byte = base[i &+ offset]
            if byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") { byte &+= 32 }
            if byte != literal[offset] { return false }
        }
        return true
    }

    /// End of a `[^\s<>]+` run, not including the byte at `from` when it is a gap.
    private static func run(_ base: UnsafePointer<UInt8>, _ n: Int, from: Int) -> Int {
        var index = from
        while index < n && !isGap(base[index]) { index &+= 1 }
        return index
    }

    private static func accept(
        _ base: UnsafePointer<UInt8>,
        _ n: Int,
        end: Int,
        into result: inout Int,
        index: inout Int
    ) -> Bool {
        if end < n && (isWord(base[end]) || base[end] == UInt8(ascii: "@")) { return false }
        result &+= 1
        index = end
        return true
    }

    /// End index of the longest bare-domain match starting at `from`, including an optional path.
    private static func bareDomainEnd(_ base: UnsafePointer<UInt8>, _ n: Int, from: Int) -> Int? {
        var span = from
        while span < n {
            if isDomainChar(base[span]) {
                span &+= 1
            } else if base[span] == UInt8(ascii: "."), span &+ 1 < n, isDomainChar(base[span &+ 1]) {
                span &+= 1
            } else {
                break
            }
        }
        var end = -1
        var cursor = from
        while cursor < span {
            while cursor < span && isDomainChar(base[cursor]) { cursor &+= 1 }
            if cursor >= span || base[cursor] != UInt8(ascii: ".") { break }
            let tld = cursor &+ 1
            var letterEnd = tld
            while letterEnd < span && isLetter(base[letterEnd]) { letterEnd &+= 1 }
            if letterEnd &- tld >= 2 && (letterEnd >= n || !(isWord(base[letterEnd]) || base[letterEnd] == UInt8(ascii: "@"))) {
                end = letterEnd
            }
            cursor = tld
        }
        guard end > from else { return nil }
        if end < n && base[end] == UInt8(ascii: "/") {
            end &+= 1
            while end < n && !isGap(base[end]) { end &+= 1 }
        }
        return end
    }
}
