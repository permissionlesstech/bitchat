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
        urgent: Bool = false,
        postID: Data? = nil,
        authorSigningKey: Data = Data(repeating: 1, count: 32)
    ) -> BoardPostPacket {
        BoardPostPacket(
            postID: postID ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) }),
            geohash: "9q8yy",
            content: content,
            authorSigningKey: authorSigningKey,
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
        geohash: String = "9q8yy",
        expiresAt: Date? = nil
    ) -> LocationNotesManager.Note {
        LocationNotesManager.Note(
            id: UUID().uuidString,
            pubkey: "ab" + UUID().uuidString.replacingOccurrences(of: "-", with: ""),
            content: content,
            createdAt: createdAt ?? baseDate,
            nickname: nickname,
            geohash: geohash,
            expiresAt: expiresAt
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

    @Test
    func merge_assignsDistinctIDsForCollidingPostIDsFromDifferentAuthors() {
        let sharedID = Data(repeating: 9, count: 16)
        let first = makePost(content: "first notice", nickname: "alice", postID: sharedID, authorSigningKey: Data(repeating: 1, count: 32))
        let second = makePost(content: "second notice", nickname: "bob", postID: sharedID, authorSigningKey: Data(repeating: 2, count: 32))

        let merged = UnifiedNotices.merge(posts: [first, second], notes: [])

        #expect(merged.count == 2)
        #expect(Set(merged.map(\.id)).count == 2)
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

        #expect(manager.deletePost(createdPost, notesManager: nil))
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

    @Test
    func bridgedCopy_matchesThePostsExpiry() {
        // Post at +0.6 s: its copy's created_at is truncated to +0 s, while a
        // twin posted at +1.4 s gets +1 s, which is nearer in time. The
        // expiration tag (whole seconds of the post's expiresAt) still tells
        // them apart.
        let lifetime: TimeInterval = 24 * 60 * 60
        let post = makePost(content: "free couch on 5th", createdAt: baseMs + 600)
        let copy = makeNote(
            content: "free couch on 5th",
            createdAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(lifetime)
        )
        let twin = makeNote(
            content: "free couch on 5th",
            createdAt: baseDate.addingTimeInterval(1),
            expiresAt: baseDate.addingTimeInterval(lifetime + 1)
        )
        let other = makeNote(
            content: "other text",
            createdAt: baseDate,
            expiresAt: baseDate.addingTimeInterval(lifetime)
        )

        let match = UnifiedNotices.bridgedCopy(of: post, in: [twin, other, copy])

        #expect(match?.id == copy.id)
    }

    @Test
    func bridgedCopy_ignoresSameTextNoteWithAnotherExpiry() {
        // Both notes still merge away in the list, but neither is this
        // post's copy, so a delete must not pick them.
        let post = makePost(content: "free couch on 5th")
        let plainNote = makeNote(content: "free couch on 5th", createdAt: baseDate.addingTimeInterval(30))
        let laterTwin = makeNote(
            content: "free couch on 5th",
            createdAt: baseDate.addingTimeInterval(60),
            expiresAt: baseDate.addingTimeInterval(24 * 60 * 60 + 60)
        )

        #expect(UnifiedNotices.isBridgedCopy(post: post, note: plainNote))
        #expect(UnifiedNotices.isBridgedCopy(post: post, note: laterTwin))
        #expect(UnifiedNotices.bridgedCopy(of: post, in: [plainNote, laterTwin]) == nil)
    }

    @Test @MainActor
    func deletePost_withKnownEventID_deletesOnlyThatCopy() throws {
        let fixture = try BridgeFixture(baseDate: baseDate)
        let board = fixture.makeBoard(retractOnDelete: true)
        // Both copies expire in the same second. B is urgent only to make its
        // copy a different Nostr event (live bridged posts are never urgent);
        // then only the known event id tells the copies apart.
        let postA = try fixture.createPost(on: board, at: baseDate)
        let postB = try fixture.createPost(on: board, at: baseDate.addingTimeInterval(0.5), urgent: true)
        let copyA = try #require(fixture.bridgedIDs.first)
        let copyB = try #require(fixture.bridgedIDs.last)
        #expect(copyA != copyB)
        #expect(postA.expiresAt / 1000 == postB.expiresAt / 1000)

        #expect(board.deletePost(postA, notesManager: fixture.notes))

        #expect(fixture.deletedFromNostr.map(\.eventID) == [copyA])
        #expect(fixture.deletedFromNostr.map(\.geohash) == ["9q8yy"])
        // The twin's copy stays: no notes search ran after the exact delete.
        #expect(fixture.notes.notes.map(\.id) == [copyB])
        #expect(fixture.log.sent.isEmpty)
    }

    @Test @MainActor
    func deletePost_afterRelaunch_deletesThisPostsCopy() throws {
        let fixture = try BridgeFixture(baseDate: baseDate)
        let board = fixture.makeBoard(retractOnDelete: false)
        let postA = try fixture.createPost(on: board, at: baseDate.addingTimeInterval(0.6))
        _ = try fixture.createPost(on: board, at: baseDate.addingTimeInterval(1.4))
        let copyA = try #require(fixture.bridgedIDs.first)
        let copyB = try #require(fixture.bridgedIDs.last)
        // Someone else's same-text note with the same expiry is newest in the
        // list, but it is not ours to delete.
        let foreign = try fixture.deliverForeignCopy(of: postA, at: baseDate.addingTimeInterval(2))

        // A new BoardManager has no bridged event ids, as after a relaunch.
        let relaunched = fixture.makeBoard(retractOnDelete: false)
        #expect(relaunched.deletePost(postA, notesManager: fixture.notes))

        #expect(fixture.deletedFromNostr.isEmpty)
        let deletions = fixture.log.sent.filter { $0.kind == NostrProtocol.EventKind.deletion.rawValue }
        #expect(deletions.count == 1)
        let deletion = try #require(deletions.first)
        #expect(deletion.tags.contains(["e", copyA]))
        #expect(deletion.tags.contains(["g", "9q8yy"]))
        #expect(fixture.notes.notes.map(\.id) == [foreign, copyB])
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

/// Board managers and one notes manager for "9q8yy" that share a fake relay.
/// The fake bridge signs a real kind-1 copy with the per-place key and
/// delivers it to the notes manager, as the relay echo does.
@MainActor
private final class BridgeFixture {
    final class EventLog {
        var handler: ((NostrEvent) -> Void)?
        var sent: [NostrEvent] = []
    }

    struct NotAPost: Error {}

    let transport = MockTransport()
    let store: BoardStore
    let identity: NostrIdentity
    let log: EventLog
    let notes: LocationNotesManager
    var now: Date
    private(set) var bridgedIDs: [String] = []
    private(set) var deletedFromNostr: [(eventID: String, geohash: String)] = []

    init(baseDate: Date) throws {
        let identity = try NostrIdentity.generate()
        let log = EventLog()
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://relay.one"] },
            subscribe: { _, _, _, handler, _ in log.handler = handler },
            unsubscribe: { _ in },
            sendEvent: { event, _ in log.sent.append(event) },
            deriveIdentity: { _ in identity },
            now: { baseDate.addingTimeInterval(120) }
        )
        self.identity = identity
        self.log = log
        self.now = baseDate
        self.store = BoardStore(persistsToDisk: false, now: { baseDate })
        self.notes = LocationNotesManager(geohash: "9q8yy", dependencies: deps)
    }

    /// `retractOnDelete` mirrors the live delete, which removes the exact
    /// copy from the pooled notes managers at once.
    func makeBoard(retractOnDelete: Bool) -> BoardManager {
        BoardManager(
            transport: transport,
            store: store,
            now: { [unowned self] in self.now },
            publishToNostr: { [unowned self] content, geohash, nickname, expiresAtMs, urgent in
                self.bridge(content: content, geohash: geohash, nickname: nickname, expiresAtMs: expiresAtMs, urgent: urgent)
            },
            deleteFromNostr: { [unowned self] eventID, geohash in
                self.deletedFromNostr.append((eventID: eventID, geohash: geohash))
                if retractOnDelete {
                    self.notes.retractLocalEvent(id: eventID)
                }
            }
        )
    }

    func createPost(on board: BoardManager, at date: Date, urgent: Bool = false) throws -> BoardPostPacket {
        now = date
        #expect(board.createPost(
            content: "free couch on 5th",
            geohash: "9q8yy",
            urgent: urgent,
            lifetime: PostExpiry.hours24.duration!,
            nickname: "alice"
        ))
        let encoded = try #require(transport.sentBoardPayloads.last)
        guard case .post(let post) = BoardWire.decode(from: encoded) else { throw NotAPost() }
        return post
    }

    /// Delivers a same-text note signed by another key, with the expiry of
    /// `post`, and returns its event id.
    func deliverForeignCopy(of post: BoardPostPacket, at date: Date) throws -> String {
        let event = try NostrProtocol.createGeohashTextNote(
            content: post.content,
            geohash: post.geohash,
            senderIdentity: try NostrIdentity.generate(),
            nickname: post.authorNickname,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(post.expiresAt) / 1000),
            createdAt: date
        )
        log.handler?(event)
        return event.id
    }

    /// Builds the copy as `BoardManager.livePublishToNostr` does, stamped
    /// with the board's clock.
    private func bridge(content: String, geohash: String, nickname: String, expiresAtMs: UInt64, urgent: Bool) -> String? {
        guard let event = try? NostrProtocol.createGeohashTextNote(
            content: content,
            geohash: geohash,
            senderIdentity: identity,
            nickname: nickname,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(expiresAtMs) / 1000),
            urgent: urgent,
            createdAt: now
        ) else { return nil }
        log.handler?(event)
        bridgedIDs.append(event.id)
        return event.id
    }
}
