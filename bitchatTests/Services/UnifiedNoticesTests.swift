//
// UnifiedNoticesTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct UnifiedNoticesTests {

    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    private var baseMs: UInt64 { UInt64(baseDate.timeIntervalSince1970 * 1000) }

    private func makePost(
        content: String,
        nickname: String = "alice",
        createdAt: UInt64? = nil,
        urgent: Bool = false
    ) -> BoardPostPacket {
        BoardPostPacket(
            postID: Data((0..<16).map { _ in UInt8.random(in: 0...255) }),
            geohash: "9q8yy",
            content: content,
            authorSigningKey: Data(repeating: 1, count: 32),
            authorNickname: nickname,
            createdAt: createdAt ?? baseMs,
            expiresAt: (createdAt ?? baseMs) + 24 * 60 * 60 * 1000,
            flags: urgent ? BoardPostPacket.urgentFlag : 0,
            signature: Data(repeating: 2, count: 64)
        )
    }

    private func makeNote(
        content: String,
        nickname: String? = "alice",
        createdAt: Date? = nil,
        geohash: String = "9q8yy"
    ) -> LocationNotesManager.Note {
        LocationNotesManager.Note(
            id: UUID().uuidString,
            pubkey: "ab" + UUID().uuidString.replacingOccurrences(of: "-", with: ""),
            content: content,
            createdAt: createdAt ?? baseDate,
            nickname: nickname,
            geohash: geohash
        )
    }

    @Test
    func merge_dropsBridgedCopyOfBoardPost() {
        let post = makePost(content: "free couch on 5th")
        let bridged = makeNote(content: "free couch on 5th", createdAt: baseDate.addingTimeInterval(30))

        let merged = UnifiedNotices.merge(posts: [post], notes: [bridged])

        #expect(merged.count == 1)
        #expect(merged[0].isBoardPost)
    }

    @Test
    func merge_keepsNoteWithSameContentOutsideWindow() {
        let post = makePost(content: "water station here")
        let oldNote = makeNote(
            content: "water station here",
            createdAt: baseDate.addingTimeInterval(-UnifiedNotices.bridgeDedupeWindow - 60)
        )

        let merged = UnifiedNotices.merge(posts: [post], notes: [oldNote])

        #expect(merged.count == 2)
    }

    @Test
    func merge_keepsSameTextNoteFromNeighborCell() {
        // The notes subscription covers the center cell plus 8 neighbors; a
        // matching note posted to a *neighbor* is not the bridged copy.
        let post = makePost(content: "free couch on 5th")
        let neighborNote = makeNote(content: "free couch on 5th", createdAt: baseDate.addingTimeInterval(30), geohash: "9q8yz")

        let merged = UnifiedNotices.merge(posts: [post], notes: [neighborNote])

        #expect(merged.count == 2)
    }

    @Test
    func merge_keepsNoteFromDifferentAuthor() {
        let post = makePost(content: "meetup at 6", nickname: "alice")
        let note = makeNote(content: "meetup at 6", nickname: "bob")

        let merged = UnifiedNotices.merge(posts: [post], notes: [note])

        #expect(merged.count == 2)
    }

    @Test
    func merge_sortsUrgentFirstThenNewest() {
        let urgent = makePost(content: "road closed", createdAt: baseMs - 60_000, urgent: true)
        let newerPost = makePost(content: "later post", createdAt: baseMs)
        let note = makeNote(content: "a note", nickname: "carol", createdAt: baseDate.addingTimeInterval(30))

        let merged = UnifiedNotices.merge(posts: [newerPost, urgent], notes: [note])

        #expect(merged.map(\.content) == ["road closed", "a note", "later post"])
        #expect(merged[0].isUrgent)
    }

    @Test
    func merge_anonNicknamesMatchForDedupe() {
        // Bridged posts from an empty nickname arrive as anon notes with no
        // "n" tag; they must still dedupe against the anon board copy.
        let post = makePost(content: "hello", nickname: "")
        let bridged = makeNote(content: "hello", nickname: nil)

        let merged = UnifiedNotices.merge(posts: [post], notes: [bridged])

        #expect(merged.count == 1)
        #expect(merged[0].isBoardPost)
        #expect(merged[0].author == "anon")
    }

    @Test
    func noticeItem_normalizesNoteDisplayName() {
        let note = LocationNotesManager.Note(
            id: "e1",
            pubkey: "deadbeef",
            content: "hi",
            createdAt: baseDate,
            nickname: "dave",
            geohash: "9q8yy"
        )

        let item = NoticeItem(note: note)

        #expect(item.author == "dave")
        #expect(!item.isBoardPost)
        #expect(!item.isUrgent)
    }

    @Test
    func merge_withNowFiltersExpiredPostsAndNotes() {
        let expiredPost = makePost(content: "stale mesh notice", createdAt: baseMs - 48 * 60 * 60 * 1000)
        let livePost = makePost(content: "fresh mesh notice", createdAt: baseMs)
        let expiredNote = LocationNotesManager.Note(
            id: "e-exp",
            pubkey: "deadbeef",
            content: "expired drop",
            createdAt: baseDate.addingTimeInterval(-3600),
            nickname: "alice",
            geohash: "9q8yy",
            expiresAt: baseDate.addingTimeInterval(-60)
        )
        let liveNote = LocationNotesManager.Note(
            id: "e-live",
            pubkey: "deadbeef",
            content: "active drop",
            createdAt: baseDate,
            nickname: "bob",
            geohash: "9q8yy",
            expiresAt: baseDate.addingTimeInterval(3600)
        )

        let merged = UnifiedNotices.merge(
            posts: [expiredPost, livePost],
            notes: [expiredNote, liveNote],
            now: baseDate
        )

        #expect(merged.map(\.content) == ["fresh mesh notice", "active drop"])
    }

    @Test @MainActor
    func boardManager_normalizesGeohash_filtersExpired_andClearsBridgedIDsOnWipe() async throws {
        var currentNow = baseDate
        let store = BoardStore(persistsToDisk: false, now: { currentNow })
        let transport = MockTransport()
        var bridgedGeohashes: [String] = []
        var deletedEventIDs: [(String, String)] = []

        let manager = BoardManager(
            transport: transport,
            store: store,
            now: { currentNow },
            publishToNostr: { _, gh, _, _, _ in
                bridgedGeohashes.append(gh)
                return String(repeating: "a", count: 64)
            },
            deleteFromNostr: { eventID, gh in
                deletedEventIDs.append((eventID, gh))
            }
        )

        // Invalid geohash must be rejected before signing or bridging.
        #expect(!manager.createPost(content: "bad", geohash: "INVALID!", urgent: false, lifetime: PostExpiry.hours24.duration!, nickname: "alice"))
        #expect(bridgedGeohashes.isEmpty)

        // Uppercase valid geohash is normalized to lowercase in both wire packet and Nostr bridge.
        #expect(manager.createPost(content: "ok", geohash: "9Q8YY", urgent: false, lifetime: PostExpiry.hours1.duration!, nickname: "alice"))
        #expect(bridgedGeohashes == ["9q8yy"])
        let encoded = try #require(transport.sentBoardPayloads.last)
        guard case .post(let createdPost) = BoardWire.decode(from: encoded) else {
            Issue.record("Expected decodable BoardPostPacket")
            return
        }
        #expect(createdPost.geohash == "9q8yy")
        #expect(createdPost.expiresAt - createdPost.createdAt == 60 * 60 * 1000)

        // Wipe clears bridgedEventIDs so a subsequent delete cannot leak pre-wipe Nostr event IDs.
        store.wipe()
        await drainMainQueueTwice()

        #expect(manager.deletePost(createdPost))
        #expect(deletedEventIDs.isEmpty)

        // posts(forGeohash:) filters expired posts even before a store prune runs.
        let expiring = BoardPostPacket(
            postID: Data((0..<16).map { _ in UInt8.random(in: 0...255) }),
            geohash: "9q8yy",
            content: "short",
            authorSigningKey: transport.noiseSigningPublicKeyData(),
            authorNickname: "alice",
            createdAt: baseMs,
            expiresAt: baseMs + 60 * 60 * 1000,
            flags: 0,
            signature: Data(repeating: 2, count: 64)
        )
        let wire = BoardWire.post(expiring)
        let packet = BitchatPacket(
            type: MessageType.boardPost.rawValue,
            senderID: Data(repeating: 1, count: 8),
            recipientID: nil,
            timestamp: baseMs,
            payload: wire.encode(),
            signature: nil,
            ttl: 7
        )
        #expect(store.ingest(wire, packet: packet) == .accepted)
        await drainMainQueueTwice()
        #expect(manager.posts(forGeohash: "9Q8YY").count == 1)

        currentNow = baseDate.addingTimeInterval(2 * 60 * 60)
        #expect(manager.posts(forGeohash: "9q8yy").isEmpty)
    }

    @MainActor
    private func drainMainQueueTwice() async {
        for _ in 0..<2 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
        }
    }
}
