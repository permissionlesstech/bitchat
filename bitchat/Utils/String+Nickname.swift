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
        precomposedStringWithCanonicalMapping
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
        let bytes = name.utf8
        guard bytes.count >= 5 else { return (name, "") }
        let suffixStart = bytes.index(bytes.endIndex, offsetBy: -5)
        guard bytes[suffixStart] == UInt8(ascii: "#") else {
            return (name, "")
        }
        var idx = bytes.index(after: suffixStart)
        while idx < bytes.endIndex {
            let b = bytes[idx]
            let isHex = (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                || (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "f"))
                || (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "F"))
            if !isHex {
                return (name, "")
            }
            bytes.formIndex(after: &idx)
        }
        guard let splitIdx = suffixStart.samePosition(in: name),
              splitIdx == name.index(name.endIndex, offsetBy: -5) else {
            return (name, "")
        }
        return (String(name[..<splitIdx]), String(name[splitIdx...]))
    }
}
