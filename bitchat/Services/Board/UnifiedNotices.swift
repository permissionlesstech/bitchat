//
// UnifiedNotices.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// One row in the unified notices sheet: a mesh board post or a Nostr
/// location note, normalized for display.
struct NoticeItem: Identifiable, Equatable {
    enum Source: Equatable {
        /// Signed board post carried by the mesh.
        case board(BoardPostPacket)
        /// Kind-1 location note seen on geo relays.
        case nostr(LocationNotesManager.Note)
    }

    let id: String
    let author: String
    let content: String
    let createdAt: Date
    let isUrgent: Bool
    /// When the notice fades (board expiry or a note's NIP-40 tag, as dead
    /// drops carry). Nil means it only ages out of the relay window.
    let expiresAt: Date?
    let source: Source

    var isBoardPost: Bool {
        if case .board = source { return true }
        return false
    }

    var nostrNote: LocationNotesManager.Note? {
        if case .nostr(let note) = source { return note }
        return nil
    }

    var authorSuffix: String? {
        switch source {
        case .nostr(let note):
            return note.authorSuffix
        case .board(let post):
            return String(post.authorSigningKey.hexEncodedString().suffix(4))
        }
    }

    var authorColorSeed: String {
        switch source {
        case .nostr(let note):
            return note.pubkey
        case .board(let post):
            return post.authorSigningKey.hexEncodedString()
        }
    }

    var powDifficulty: Int {
        nostrNote?.powDifficulty ?? 0
    }

    var hasVerifiedPoW: Bool {
        isBoardPost || powDifficulty >= NostrProtocol.verifiedPoWThresholdBits
    }

    var isTeleported: Bool {
        nostrNote?.isTeleported ?? false
    }

    init(post: BoardPostPacket) {
        id = post.postID.hexEncodedString()
        author = post.authorNickname.trimmedOrNilIfEmpty ?? "anon"
        content = post.content
        createdAt = Date(timeIntervalSince1970: TimeInterval(post.createdAt) / 1000)
        isUrgent = post.isUrgent
        expiresAt = post.expiresAt > 0
            ? Date(timeIntervalSince1970: TimeInterval(post.expiresAt) / 1000)
            : nil
        source = .board(post)
    }

    init(note: LocationNotesManager.Note) {
        id = note.id
        let display = note.displayName
        author = display.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? display
        content = note.content
        createdAt = note.createdAt
        isUrgent = note.isUrgent
        expiresAt = note.expiresAt
        source = .nostr(note)
    }
}

/// Merges mesh board posts and Nostr location notes into one deduplicated
/// list for the notices sheet's geo tab.
enum UnifiedNotices {
    /// Board posts on geohash channels are bridged to Nostr as kind-1 notes at
    /// post time, so the same notice arrives twice. The copies share content
    /// and nickname but are signed by unlinkable keys; match them
    /// heuristically by content + author within a time window.
    static let bridgeDedupeWindow: TimeInterval = 15 * 60

    /// Whether `note` looks like the Nostr-bridged copy of `post`: exact
    /// geohash match, identical content and normalized nickname, within
    /// `bridgeDedupeWindow`.
    static func isBridgedCopy(post: BoardPostPacket, note: LocationNotesManager.Note) -> Bool {
        let noteNickname = note.nickname?.trimmedOrNilIfEmpty ?? "anon"
        let postNickname = post.authorNickname.trimmedOrNilIfEmpty ?? "anon"
        return post.geohash == note.geohash
            && post.content == note.content
            && postNickname == noteNickname
            && abs(Date(timeIntervalSince1970: TimeInterval(post.createdAt) / 1000).timeIntervalSince(note.createdAt)) <= bridgeDedupeWindow
    }

    /// The note in `notes` that is the bridged copy of `post`, for a delete
    /// when the copy's event id is not known. Pass only our own notes. The
    /// bridge sets the copy's NIP-40 `expiration` from the post's own
    /// `expiresAt`, in whole seconds. So this match does not depend on when
    /// the copy was published, and a second post with the same text matches
    /// only if it expires in the same second. Such copies cannot be told
    /// apart; then the first one in `notes` is returned.
    static func bridgedCopy(
        of post: BoardPostPacket,
        in notes: [LocationNotesManager.Note]
    ) -> LocationNotesManager.Note? {
        let expiry = Date(timeIntervalSince1970: TimeInterval(post.expiresAt / 1000))
        return notes.first { $0.expiresAt == expiry && isBridgedCopy(post: post, note: $0) }
    }

    /// Returns board posts and notes as one list, urgent posts first, then
    /// newest first. Notes that look like bridged copies of a board post are
    /// dropped — the board copy wins because it carries urgency and supports
    /// merged deletion. The geohash must match exactly: the notes
    /// subscription also surfaces neighboring cells, and a same-text note
    /// from a neighbor is not the bridged copy. When `now` is supplied,
    /// expired board posts and NIP-40 notes are excluded.
    static func merge(
        posts: [BoardPostPacket],
        notes: [LocationNotesManager.Note],
        now: Date? = nil
    ) -> [NoticeItem] {
        let livePosts: [BoardPostPacket]
        let liveNotes: [LocationNotesManager.Note]
        if let now {
            let nowMs = UInt64(max(0, now.timeIntervalSince1970) * 1000)
            livePosts = posts.filter { $0.expiresAt == 0 || $0.expiresAt > nowMs }
            liveNotes = notes.filter { $0.expiresAt.map { $0 > now } ?? true }
        } else {
            livePosts = posts
            liveNotes = notes
        }
        var items = livePosts.map(NoticeItem.init(post:))
        items.reserveCapacity(livePosts.count + liveNotes.count)

        if livePosts.isEmpty {
            for note in liveNotes {
                items.append(NoticeItem(note: note))
            }
        } else {
            struct BridgeKey: Hashable {
                let geohash: String
                let content: String
                let nickname: String
            }
            var postTimestampsByKey: [BridgeKey: [TimeInterval]] = [:]
            postTimestampsByKey.reserveCapacity(livePosts.count)
            for post in livePosts {
                let key = BridgeKey(
                    geohash: post.geohash,
                    content: post.content,
                    nickname: normalizedNickname(post.authorNickname)
                )
                postTimestampsByKey[key, default: []].append(TimeInterval(post.createdAt) / 1000)
            }

            for note in liveNotes {
                let key = BridgeKey(
                    geohash: note.geohash,
                    content: note.content,
                    nickname: normalizedNickname(note.nickname)
                )
                let noteTimestamp = note.createdAt.timeIntervalSince1970
                let isBridged = postTimestampsByKey[key]?.contains {
                    abs($0 - noteTimestamp) <= bridgeDedupeWindow
                } ?? false
                if !isBridged {
                    items.append(NoticeItem(note: note))
                }
            }
        }
        return items.sorted {
            if $0.isUrgent != $1.isUrgent { return $0.isUrgent }
            return $0.createdAt > $1.createdAt
        }
    }

    /// Empty or whitespace-only nicknames collapse to `anon`. Already-trimmed
    /// names skip the Foundation trim allocation that ran for every post and
    /// note on each merge.
    private static func normalizedNickname(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "anon" }
        let utf8 = raw.utf8
        if let first = utf8.first, let last = utf8.last,
           first > 0x20, last > 0x20, first < 0x80, last < 0x80 {
            return raw
        }
        return raw.trimmedOrNilIfEmpty ?? "anon"
    }
}
