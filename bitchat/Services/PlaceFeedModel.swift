//
// PlaceFeedModel.swift
// bitchat
//
// Pure sorting, filtering, and search organizer for the Place Feed, plus
// the Chat / Feed mode enum shared by active Place rooms.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// Active surface inside a Place room (`Places` tab).
enum PlaceRoomMode: String, CaseIterable, Identifiable {
    case chat
    case feed

    var id: String { rawValue }
}

/// Top-level surface inside the Places tab (`Explore` directory vs. merged `Feed` home stream).
enum PlacesTabMode: String, CaseIterable, Identifiable {
    case explore
    case feed

    var id: String { rawValue }
}

/// Scope filter inside the Home Feed stream.
enum HomeFeedScope: String, CaseIterable, Identifiable {
    case all
    case savedPlaces
    case following

    var id: String { rawValue }
}

/// Cryptographic identity posture used when publishing a post or reply.
enum PostingIdentityMode: String, CaseIterable, Identifiable {
    /// Default: deterministic, unlinkable per-geohash key (`HMAC(deviceSeed, geohash)`).
    case placePersona
    /// Opt-in: persistent primary Nostr identity (`kind 0` public handle) so followers can follow across places.
    case publicHandle

    var id: String { rawValue }
}

/// Sort order for the Place Feed timeline.
enum PlaceFeedSort: String, CaseIterable, Identifiable {
    case latest
    case top

    var id: String { rawValue }
}

/// Signal filter for the Place Feed timeline.
enum PlaceFeedFilter: String, CaseIterable, Identifiable {
    case all
    case localOnly
    case verifiedPoW
    case vouched

    var id: String { rawValue }
}

/// Deterministic organizer for merged Nostr + mesh-board Place Feed items.
enum PlaceFeedOrganizer {
    /// Engagement score used by `.top` sort. Gives higher weight to discussion
    /// (replies), then reactions, plus a small bonus for validated NIP-13 PoW.
    static func engagementScore(
        for item: NoticeItem,
        replyCount: Int,
        reactionCount: Int
    ) -> Int {
        let powBonus = item.powDifficulty >= NostrProtocol.verifiedPoWThresholdBits ? 2 : 0
        return reactionCount * 2 + replyCount * 3 + powBonus
    }

    static func organize(
        items: [NoticeItem],
        sort: PlaceFeedSort,
        filter: PlaceFeedFilter,
        query: String = "",
        blockedPubkeys: Set<String> = [],
        replyCount: (String) -> Int = { _ in 0 },
        reactionCount: (String) -> Int = { _ in 0 },
        isVouched: (NoticeItem) -> Bool = { _ in false }
    ) -> [NoticeItem] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)

        let filtered = items.filter { item in
            if !blockedPubkeys.isEmpty,
               let pubkey = item.nostrNote?.pubkey.lowercased(),
               blockedPubkeys.contains(pubkey) {
                return false
            }

            switch filter {
            case .all:
                break
            case .localOnly:
                if item.isTeleported { return false }
            case .verifiedPoW:
                if !item.hasVerifiedPoW { return false }
            case .vouched:
                if !isVouched(item) { return false }
            }

            if !trimmedQuery.isEmpty {
                let matchesContent = Self.containsIgnoringCase(item.content, trimmedQuery)
                let matchesAuthor = Self.containsIgnoringCase(item.author, trimmedQuery)
                if !matchesContent && !matchesAuthor {
                    return false
                }
            }
            return true
        }

        switch sort {
        case .latest:
            return filtered.sorted { lhs, rhs in
                if lhs.isUrgent != rhs.isUrgent {
                    return lhs.isUrgent
                }
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt > rhs.createdAt
                }
                return lhs.id < rhs.id
            }
        case .top:
            // Precompute engagement scores once in O(N) instead of recomputing
            // reply/reaction counts O(N log N) times inside the sort comparator.
            var scoresByID: [String: Int] = [:]
            scoresByID.reserveCapacity(filtered.count)
            for item in filtered {
                scoresByID[item.id] = engagementScore(
                    for: item,
                    replyCount: replyCount(item.id),
                    reactionCount: reactionCount(item.id)
                )
            }
            return filtered.sorted { lhs, rhs in
                if lhs.isUrgent != rhs.isUrgent {
                    return lhs.isUrgent
                }
                let lhsScore = scoresByID[lhs.id] ?? 0
                let rhsScore = scoresByID[rhs.id] ?? 0
                if lhsScore != rhsScore {
                    return lhsScore > rhsScore
                }
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt > rhs.createdAt
                }
                return lhs.id < rhs.id
            }
        }
    }

    /// Case-insensitive substring match. ASCII haystacks and needles skip
    /// Foundation's Unicode case folding, which dominated Place Feed search
    /// on every keystroke. Non-ASCII input keeps the localized matcher so
    /// `CAROL` still hits `carol` and accented text still follows locale rules.
    static func containsIgnoringCase(_ haystack: String, _ needle: String) -> Bool {
        if needle.isEmpty { return true }
        var haystack = haystack
        var needle = needle
        let asciiHit: Bool? = haystack.withUTF8 { hayBuf in
            needle.withUTF8 { nedBuf in
                asciiCaseInsensitiveContains(hay: hayBuf, needle: nedBuf)
            }
        }
        if let asciiHit { return asciiHit }
        return haystack.localizedCaseInsensitiveContains(needle)
    }

    /// Returns nil when either string is non-ASCII, so the caller can fall
    /// back to the localized matcher.
    private static func asciiCaseInsensitiveContains(
        hay: UnsafeBufferPointer<UInt8>,
        needle: UnsafeBufferPointer<UInt8>
    ) -> Bool? {
        for byte in hay where byte >= 0x80 { return nil }
        for byte in needle where byte >= 0x80 { return nil }
        if needle.isEmpty { return true }
        if needle.count > hay.count { return false }
        func fold(_ byte: UInt8) -> UInt8 {
            (byte >= 65 && byte <= 90) ? byte &+ 32 : byte
        }
        let first = fold(needle[0])
        let lastStart = hay.count - needle.count
        var start = 0
        while start <= lastStart {
            if fold(hay[start]) == first {
                var matched = true
                var offset = 1
                while offset < needle.count {
                    if fold(hay[start + offset]) != fold(needle[offset]) {
                        matched = false
                        break
                    }
                    offset += 1
                }
                if matched { return true }
            }
            start += 1
        }
        return false
    }
}
