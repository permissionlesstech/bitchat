//
// String+Nickname.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

extension String {
    /// Maximum UTF-8 byte length accepted by `AnnouncementPacket` TLV encoding.
    static let maxNicknameUTF8Bytes = 255

    /// Canonical form for nickname storage and comparison (Unicode NFC).
    /// "café" typed with a combining accent and "café" typed precomposed
    /// must resolve to the same user wherever nicknames are stored or
    /// matched (mentions, DM resolution, autocomplete, geo presence).
    var normalizedNickname: String {
        // Pure-ASCII strings are already in Unicode NFC; skip Foundation/ICU normalization.
        let isASCII = utf8.withContiguousStorageIfAvailable { buf in
            for byte in buf where byte >= 0x80 {
                return false
            }
            return true
        } ?? utf8.allSatisfy { $0 < 0x80 }
        return isASCII ? self : precomposedStringWithCanonicalMapping
    }

    /// Returns true iff `self.normalizedNickname.lowercased().hasPrefix(lowercasedNormalizedPrefix)`,
    /// avoiding ICU normalization and lowercased `String` allocations on ASCII nicknames.
    /// - Parameter lowercasedNormalizedPrefix: A prefix that is already NFC-normalized and lowercased.
    func hasNormalizedLowercasedPrefix(_ lowercasedNormalizedPrefix: String) -> Bool {
        if lowercasedNormalizedPrefix.isEmpty {
            return true
        }
        let fastResult: Bool? = utf8.withContiguousStorageIfAvailable { selfBuf in
            lowercasedNormalizedPrefix.utf8.withContiguousStorageIfAvailable { prefixBuf -> Bool? in
                let prefixCount = prefixBuf.count
                guard selfBuf.count >= prefixCount else {
                    for byte in selfBuf where byte >= 0x80 {
                        return nil
                    }
                    return false
                }
                for byte in selfBuf where byte >= 0x80 {
                    return nil
                }
                for byte in prefixBuf where byte >= 0x80 {
                    return nil
                }
                for i in 0..<prefixCount {
                    let s = selfBuf[i]
                    let lowered = (s >= UInt8(ascii: "A") && s <= UInt8(ascii: "Z")) ? (s &+ 32) : s
                    if lowered != prefixBuf[i] {
                        return false
                    }
                }
                return true
            } ?? nil
        } ?? nil
        if let fastResult {
            return fastResult
        }
        return normalizedNickname.lowercased().hasPrefix(lowercasedNormalizedPrefix)
    }

    /// Truncates the string on `Character` boundaries so its UTF-8 encoding
    /// fits within `maxBytes` without splitting multi-byte scalars or grapheme clusters.
    func truncatedToUTF8Bytes(_ maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        guard utf8.count > maxBytes else { return self }
        var result = ""
        var byteCount = 0
        for character in self {
            let charBytes = character.utf8.count
            if byteCount + charBytes > maxBytes {
                break
            }
            result.append(character)
            byteCount += charBytes
        }
        return result
    }

    /// Split a nickname into base and a '#abcd' suffix if present
    func splitSuffix() -> (String, String) {
        let name = utf8.contains(UInt8(ascii: "@"))
            ? replacingOccurrences(of: "@", with: "")
            : self
        let split: (String, String)? = name.utf8.withContiguousStorageIfAvailable { buf in
            let count = buf.count
            guard count >= 5, buf[count &- 5] == UInt8(ascii: "#") else {
                return (name, "")
            }
            for i in (count &- 4)..<count {
                let b = buf[i]
                let isHex = (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                    || (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "f"))
                    || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "F"))
                if !isHex {
                    return (name, "")
                }
            }
            let base = String(decoding: UnsafeBufferPointer(rebasing: buf[0..<(count &- 5)]), as: UTF8.self)
            let suffix = String(decoding: UnsafeBufferPointer(rebasing: buf[(count &- 5)..<count]), as: UTF8.self)
            return (base, suffix)
        }
        if let split {
            return split
        }
        guard name.count >= 5 else { return (name, "") }
        let suffix = String(name.suffix(5))
        if suffix.first == "#", suffix.dropFirst().allSatisfy({ c in
            guard let b = c.asciiValue else { return false }
            return (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                || (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "f"))
                || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "F"))
        }) {
            let base = String(name.dropLast(5))
            return (base, suffix)
        }
        return (name, "")
    }
}
