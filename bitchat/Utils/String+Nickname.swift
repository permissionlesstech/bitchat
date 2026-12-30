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
    /// Maximum UTF-8 byte length accepted for inbound Place/Home/Geo feed content.
    static let maxFeedContentUTF8Bytes = 16_000
    /// Maximum consecutive Unicode combining marks retained on a single base scalar
    /// so stacked combining-mark ("Zalgo") payloads cannot stall CoreText layout.
    static let maxCombiningMarksPerCluster = 4

    /// Strips excessive consecutive Unicode combining marks beyond
    /// `maxCombiningMarksPerCluster` while preserving normal multilingual scripts
    /// and returning pure-ASCII strings untouched in O(1).
    var clampedCombiningMarks: String {
        guard utf8.count != unicodeScalars.count else { return self }
        var consecutiveMarks = 0
        var droppedAny = false
        var out = String.UnicodeScalarView()
        out.reserveCapacity(unicodeScalars.count)
        for scalar in unicodeScalars {
            let category = scalar.properties.generalCategory
            let isCombiningMark = category == .nonspacingMark
                || category == .enclosingMark
                || category == .spacingMark
            if isCombiningMark {
                consecutiveMarks += 1
                if consecutiveMarks > Self.maxCombiningMarksPerCluster {
                    droppedAny = true
                    continue
                }
            } else {
                consecutiveMarks = 0
            }
            out.append(scalar)
        }
        return droppedAny ? String(out) : self
    }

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
        let name = self.replacingOccurrences(of: "@", with: "")
        guard name.count >= 5 else { return (name, "") }
        let suffix = String(name.suffix(5))
        if suffix.first == "#", suffix.dropFirst().allSatisfy({ c in
            ("0"..."9").contains(String(c)) || ("a"..."f").contains(String(c)) || ("A"..."F").contains(String(c))
        }) {
            let base = String(name.dropLast(5))
            return (base, suffix)
        }
        return (name, "")
    }
}
