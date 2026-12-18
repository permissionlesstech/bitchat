import Foundation

extension NostrProtocol {
    /// The tags of a kind-1 note that the Place and Following feeds read.
    struct TextNoteTags: Equatable {
        /// First `g` value the feed accepted, lowercased.
        var geohash: String?
        /// First `n` value that is a usable nickname, normalized and truncated.
        var nickname: String?
        /// First NIP-40 `expiration` value that parses.
        var expiresAt: Date?
        /// Carries `["t", "teleport"]`: published remotely rather than on-site.
        var isTeleported = false
    }

    /// Reads the feed tags of a kind-1 note in one pass, so both feeds apply
    /// the same rule to each tag.
    ///
    /// Only the `g` rule differs per feed: `acceptsGeohash` receives each
    /// lowercased `g` value in order, and the first one it accepts is kept.
    ///
    /// `["t", "urgent"]` is not read. These are untrusted public events, and
    /// an arbitrary remote author must not pin a note to the top of a feed.
    static func parseTextNoteTags(
        from tags: [[String]],
        acceptsGeohash: (String) -> Bool
    ) -> TextNoteTags {
        var parsed = TextNoteTags()
        for tag in tags where tag.count >= 2 {
            switch tag[0].lowercased() {
            case "g":
                if parsed.geohash == nil {
                    let candidate = tag[1].lowercased()
                    if acceptsGeohash(candidate) {
                        parsed.geohash = candidate
                    }
                }
            case "n":
                if parsed.nickname == nil {
                    parsed.nickname = tag[1].normalizedNickname
                        .truncatedToUTF8Bytes(String.maxNicknameUTF8Bytes)
                        .trimmedOrNilIfEmpty
                }
            case "expiration":
                if parsed.expiresAt == nil {
                    parsed.expiresAt = parseExpirationDate(from: tag[1])
                }
            case "t":
                if tag[1].lowercased() == "teleport" {
                    parsed.isTeleported = true
                }
            default:
                break
            }
        }
        return parsed
    }
}
