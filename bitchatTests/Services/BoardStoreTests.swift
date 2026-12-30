//
// BoardStoreTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import CryptoKit
import Foundation
import Testing
@testable import bitchat

struct BoardStoreTests {

    private final class MutableClock: @unchecked Sendable {
        var now: Date
        init(now: Date) { self.now = now }
    }

    private final class LockFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        var isLocked: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    private var baseMs: UInt64 { UInt64(baseDate.timeIntervalSince1970 * 1000) }

    private func makeStore(clock: MutableClock, fileURL: URL? = nil) -> BoardStore {
        BoardStore(persistsToDisk: fileURL != nil, fileURL: fileURL, now: { clock.now })
    }

    private func tempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("board-store-\(UUID().uuidString).json")
    }

    private func makePost(
        author: Curve25519.Signing.PrivateKey,
        geohash: String = "9q8yy",
        content: String = "note",
        createdAt: UInt64,
        lifetimeMs: UInt64 = 24 * 60 * 60 * 1000
    ) throws -> (wire: BoardWire, packet: BitchatPacket, post: BoardPostPacket) {
        let postID = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let key = author.publicKey.rawRepresentation
        let expiresAt = createdAt + lifetimeMs
        let signingBytes = BoardPostPacket.signingBytes(
            postID: postID,
            geohash: geohash,
            content: content,
            authorSigningKey: key,
            authorNickname: "tester",
            createdAt: createdAt,
            expiresAt: expiresAt,
            flags: 0
        )
        let post = BoardPostPacket(
            postID: postID,
            geohash: geohash,
            content: content,
            authorSigningKey: key,
            authorNickname: "tester",
            createdAt: createdAt,
            expiresAt: expiresAt,
            flags: 0,
            signature: try author.signature(for: signingBytes)
        )
        let wire = BoardWire.post(post)
        return (wire, makePacket(payload: wire.encode(), timestamp: createdAt), post)
    }

    private func makeTombstone(
        for post: BoardPostPacket,
        author: Curve25519.Signing.PrivateKey,
        deletedAt: UInt64,
        claimKey: Data? = nil
    ) throws -> (wire: BoardWire, packet: BitchatPacket) {
        let tombstone = BoardTombstonePacket(
            postID: post.postID,
            authorSigningKey: claimKey ?? author.publicKey.rawRepresentation,
            deletedAt: deletedAt,
            signature: try author.signature(for: BoardTombstonePacket.signingBytes(postID: post.postID, deletedAt: deletedAt))
        )
        let wire = BoardWire.tombstone(tombstone)
        return (wire, makePacket(payload: wire.encode(), timestamp: deletedAt))
    }

    private func makePacket(payload: Data, timestamp: UInt64) -> BitchatPacket {
        BitchatPacket(
            type: MessageType.boardPost.rawValue,
            senderID: Data((0..<8).map { _ in UInt8.random(in: 0...255) }),
            recipientID: nil,
            timestamp: timestamp,
            payload: payload,
            signature: nil,
            ttl: 7
        )
    }

    @discardableResult
    private func ingestMatchedDelete(
        into store: BoardStore,
        author: Curve25519.Signing.PrivateKey,
        createdAt: UInt64
    ) throws -> (wire: BoardWire, packet: BitchatPacket, post: BoardPostPacket) {
        let entry = try makePost(author: author, createdAt: createdAt)
        #expect(store.ingest(entry.wire, packet: entry.packet) == .accepted)
        let tombstone = try makeTombstone(for: entry.post, author: author, deletedAt: createdAt + 1)
        #expect(store.ingest(tombstone.wire, packet: tombstone.packet) == .accepted)
        return entry
    }

    @discardableResult
    private func ingestOrphans(
        into store: BoardStore,
        count: Int,
        startingAt startMs: UInt64
    ) throws -> (wire: BoardWire, packet: BitchatPacket, post: BoardPostPacket) {
        var first: (wire: BoardWire, packet: BitchatPacket, post: BoardPostPacket)?
        var author = Curve25519.Signing.PrivateKey()
        for index in 0..<count {
            if index % BoardStore.Limits.maxOrphanTombstonesPerAuthor == 0 {
                author = Curve25519.Signing.PrivateKey()
            }
            let ts = startMs + UInt64(index) * 1000
            let unseen = try makePost(author: author, createdAt: ts)
            if index == 0 { first = unseen }
            let orphan = try makeTombstone(for: unseen.post, author: author, deletedAt: ts)
            #expect(store.ingest(orphan.wire, packet: orphan.packet) == .accepted)
        }
        return try #require(first)
    }

    // MARK: - Ingest basics

    @Test func ingestStoresAndDeduplicates() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let entry = try makePost(author: author, createdAt: baseMs)

        #expect(store.ingest(entry.wire, packet: entry.packet) == .accepted)
        #expect(store.ingest(entry.wire, packet: entry.packet) == .duplicate)
        #expect(store.posts(forGeohash: "9q8yy").count == 1)
        #expect(store.posts(forGeohash: "").isEmpty)
        #expect(store.syncCandidates().count == 1)
    }

    @Test func rejectsAlreadyExpiredPost() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let entry = try makePost(author: author, createdAt: baseMs - 2 * 60 * 60 * 1000, lifetimeMs: 60 * 60 * 1000)

        #expect(store.ingest(entry.wire, packet: entry.packet) == .rejected)
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
    }

    // MARK: - Receive-time timestamp policy

    @Test func rejectsPostCreatedBeyondClockSkew() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let entry = try makePost(author: author, createdAt: baseMs + BoardStore.Limits.clockSkewMs + 60 * 1000)

        #expect(store.ingest(entry.wire, packet: entry.packet) == .rejected)
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
    }

    @Test func acceptsPostCreatedWithinClockSkew() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let entry = try makePost(author: author, createdAt: baseMs + BoardStore.Limits.clockSkewMs - 60 * 1000)

        #expect(store.ingest(entry.wire, packet: entry.packet) == .accepted)
        #expect(store.posts(forGeohash: "9q8yy").count == 1)
    }

    @Test func rejectsPostExpiringTooFarInTheFuture() throws {
        // Builds the wire directly, bypassing the decoder's span check, to
        // exercise the ingest-level expiresAt bound on its own.
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let entry = try makePost(author: author, createdAt: baseMs, lifetimeMs: 30 * 24 * 60 * 60 * 1000)

        #expect(store.ingest(entry.wire, packet: entry.packet) == .rejected)
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
    }

    // MARK: - Caps and eviction

    @Test func perAuthorCapEvictsOldest() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()

        var oldestID: Data?
        for index in 0..<(BoardStore.Limits.maxPostsPerAuthor + 1) {
            let entry = try makePost(author: author, createdAt: baseMs + UInt64(index) * 1000)
            if index == 0 { oldestID = entry.post.postID }
            #expect(store.ingest(entry.wire, packet: entry.packet) == .accepted)
        }

        let posts = store.posts(forGeohash: "9q8yy")
        #expect(posts.count == BoardStore.Limits.maxPostsPerAuthor)
        #expect(!posts.contains { $0.postID == oldestID })
    }

    @Test func globalCapEvictsOldest() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)

        var oldestID: Data?
        var author = Curve25519.Signing.PrivateKey()
        for index in 0..<(BoardStore.Limits.maxPosts + 1) {
            if index % BoardStore.Limits.maxPostsPerAuthor == 0 {
                author = Curve25519.Signing.PrivateKey()
            }
            let entry = try makePost(author: author, createdAt: baseMs + UInt64(index) * 1000)
            if index == 0 { oldestID = entry.post.postID }
            #expect(store.ingest(entry.wire, packet: entry.packet) == .accepted)
        }

        let posts = store.posts(forGeohash: "9q8yy")
        #expect(posts.count == BoardStore.Limits.maxPosts)
        #expect(!posts.contains { $0.postID == oldestID })
    }

    // MARK: - Expiry sweep

    @Test func expiredPostsAreSwept() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let shortLived = try makePost(author: author, createdAt: baseMs, lifetimeMs: 60 * 60 * 1000)
        let longLived = try makePost(author: author, createdAt: baseMs, lifetimeMs: 48 * 60 * 60 * 1000)
        store.ingest(shortLived.wire, packet: shortLived.packet)
        store.ingest(longLived.wire, packet: longLived.packet)
        #expect(store.posts(forGeohash: "9q8yy").count == 2)

        clock.now = baseDate.addingTimeInterval(2 * 60 * 60) // 2h later
        let remaining = store.posts(forGeohash: "9q8yy")
        #expect(remaining.count == 1)
        #expect(remaining.first?.postID == longLived.post.postID)
        #expect(store.syncCandidates().count == 1)
    }

    // MARK: - Tombstones

    @Test func tombstoneDeletesPostAndPropagatesUntilOriginalExpiry() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let entry = try makePost(author: author, createdAt: baseMs, lifetimeMs: 24 * 60 * 60 * 1000)
        store.ingest(entry.wire, packet: entry.packet)

        let tombstone = try makeTombstone(for: entry.post, author: author, deletedAt: baseMs + 1000)
        #expect(store.ingest(tombstone.wire, packet: tombstone.packet) == .accepted)

        // Post is gone, tombstone still syncs so the delete propagates.
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
        #expect(store.syncCandidates().count == 1)

        // Replayed copy of the deleted post is refused.
        #expect(store.ingest(entry.wire, packet: entry.packet) == .rejected)

        // After the post's original expiry the tombstone is dropped too.
        clock.now = baseDate.addingTimeInterval(25 * 60 * 60)
        #expect(store.syncCandidates().isEmpty)
    }

    @Test func tombstoneFromWrongKeyIsRejected() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let attacker = Curve25519.Signing.PrivateKey()
        let entry = try makePost(author: author, createdAt: baseMs)
        store.ingest(entry.wire, packet: entry.packet)

        // Attacker signs with their own key (self-consistent wire, so it
        // passes signature verification) but targets the victim's post.
        let forged = try makeTombstone(for: entry.post, author: attacker, deletedAt: baseMs + 1000)
        #expect(store.ingest(forged.wire, packet: forged.packet) == .rejected)
        #expect(store.posts(forGeohash: "9q8yy").count == 1)
    }

    @Test func tombstoneArrivingBeforePostSuppressesIt() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let entry = try makePost(author: author, createdAt: baseMs)

        let tombstone = try makeTombstone(for: entry.post, author: author, deletedAt: baseMs + 1000)
        #expect(store.ingest(tombstone.wire, packet: tombstone.packet) == .accepted)
        #expect(store.ingest(entry.wire, packet: entry.packet) == .rejected)
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
    }

    @Test func orphanTombstoneRetentionIsBoundedByReceiveTime() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let entry = try makePost(author: author, createdAt: baseMs) // never ingested

        // Attacker-chosen far-future deletedAt must not extend retention.
        let farFuture = baseMs + 365 * 24 * 60 * 60 * 1000
        let tombstone = try makeTombstone(for: entry.post, author: author, deletedAt: farFuture)
        #expect(store.ingest(tombstone.wire, packet: tombstone.packet) == .accepted)
        #expect(store.syncCandidates().count == 1)

        // No post can outlive 7 days from receipt, so neither may an orphan
        // tombstone (plus skew allowance).
        clock.now = baseDate.addingTimeInterval(8 * 24 * 60 * 60)
        #expect(store.syncCandidates().isEmpty)
    }

    @Test func orphanTombstonePerAuthorCapEvictsOldest() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()

        var unseenPosts: [(wire: BoardWire, packet: BitchatPacket, post: BoardPostPacket)] = []
        for index in 0..<(BoardStore.Limits.maxOrphanTombstonesPerAuthor + 1) {
            let entry = try makePost(author: author, createdAt: baseMs + UInt64(index))
            unseenPosts.append(entry)
            let tombstone = try makeTombstone(for: entry.post, author: author, deletedAt: baseMs + 1000)
            #expect(store.ingest(tombstone.wire, packet: tombstone.packet) == .accepted)
        }

        #expect(store.syncCandidates().count == BoardStore.Limits.maxOrphanTombstonesPerAuthor)
        // The oldest orphan was evicted, so its post is no longer suppressed…
        #expect(store.ingest(unseenPosts[0].wire, packet: unseenPosts[0].packet) == .accepted)
        // …while the surviving orphans still suppress theirs.
        #expect(store.ingest(unseenPosts[1].wire, packet: unseenPosts[1].packet) == .rejected)
    }

    @Test func orphanTombstoneGlobalCapEvictsOldest() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)

        var author = Curve25519.Signing.PrivateKey()
        for index in 0..<(BoardStore.Limits.maxOrphanTombstones + 1) {
            if index % BoardStore.Limits.maxOrphanTombstonesPerAuthor == 0 {
                author = Curve25519.Signing.PrivateKey()
            }
            let entry = try makePost(author: author, createdAt: baseMs + UInt64(index))
            let tombstone = try makeTombstone(for: entry.post, author: author, deletedAt: baseMs + 1000)
            #expect(store.ingest(tombstone.wire, packet: tombstone.packet) == .accepted)
        }

        #expect(store.syncCandidates().count == BoardStore.Limits.maxOrphanTombstones)
    }

    @Test func matchedTombstonesAreExemptFromOrphanCaps() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()

        // Post-then-delete more times than the per-author orphan cap; every
        // tombstone matched a live post, so none may be evicted.
        let cycles = BoardStore.Limits.maxOrphanTombstonesPerAuthor + 2
        for index in 0..<cycles {
            let entry = try makePost(author: author, createdAt: baseMs + UInt64(index) * 1000)
            #expect(store.ingest(entry.wire, packet: entry.packet) == .accepted)
            let tombstone = try makeTombstone(for: entry.post, author: author, deletedAt: baseMs + UInt64(index) * 1000 + 1)
            #expect(store.ingest(tombstone.wire, packet: tombstone.packet) == .accepted)
        }

        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
        #expect(store.syncCandidates().count == cycles)
    }

    @Test func matchedTombstonePerAuthorCapEvictsOldestWithoutAffectingOtherAuthors() throws {
        let store = makeStore(clock: MutableClock(now: baseDate))
        let honest = Curve25519.Signing.PrivateKey()
        let flooder = Curve25519.Signing.PrivateKey()
        let honestPost = try ingestMatchedDelete(into: store, author: honest, createdAt: baseMs)
        let deleted = try (0..<(BoardStore.Limits.maxMatchedTombstonesPerAuthor + 1)).map {
            try ingestMatchedDelete(into: store, author: flooder, createdAt: baseMs + UInt64($0 + 1) * 1000)
        }

        #expect(store.syncCandidates().count == BoardStore.Limits.maxMatchedTombstonesPerAuthor + 1)
        #expect(store.ingest(honestPost.wire, packet: honestPost.packet) == .rejected)
        #expect(store.ingest(deleted[1].wire, packet: deleted[1].packet) == .rejected)
        #expect(store.ingest(deleted[0].wire, packet: deleted[0].packet) == .accepted)
    }

    @Test func matchedTombstoneGlobalCapEvictsOldest() throws {
        let store = makeStore(clock: MutableClock(now: baseDate))
        var author = Curve25519.Signing.PrivateKey()
        var deleted: [(wire: BoardWire, packet: BitchatPacket, post: BoardPostPacket)] = []
        for index in 0..<(BoardStore.Limits.maxMatchedTombstones + 1) {
            if index % BoardStore.Limits.maxMatchedTombstonesPerAuthor == 0 {
                author = Curve25519.Signing.PrivateKey()
            }
            deleted.append(try ingestMatchedDelete(into: store, author: author, createdAt: baseMs + UInt64(index) * 1000))
        }

        #expect(store.syncCandidates().count == BoardStore.Limits.maxMatchedTombstones)
        #expect(store.ingest(deleted[1].wire, packet: deleted[1].packet) == .rejected)
        #expect(store.ingest(deleted[0].wire, packet: deleted[0].packet) == .accepted)
    }

    @Test func orphanAndMatchedTombstonePoolsDoNotEvictEachOther() throws {
        let orphanFloodStore = makeStore(clock: MutableClock(now: baseDate))
        let alice = Curve25519.Signing.PrivateKey()
        let aliceMatched = try ingestMatchedDelete(into: orphanFloodStore, author: alice, createdAt: baseMs)
        try ingestOrphans(into: orphanFloodStore, count: BoardStore.Limits.maxOrphanTombstones + 1, startingAt: baseMs + 1000)
        #expect(orphanFloodStore.syncCandidates().count == BoardStore.Limits.maxOrphanTombstones + 1)
        #expect(orphanFloodStore.ingest(aliceMatched.wire, packet: aliceMatched.packet) == .rejected)

        let matchedFloodStore = makeStore(clock: MutableClock(now: baseDate))
        let bob = Curve25519.Signing.PrivateKey()
        let bobUnseen = try makePost(author: bob, createdAt: baseMs)
        let bobOrphan = try makeTombstone(for: bobUnseen.post, author: bob, deletedAt: baseMs + 1)
        #expect(matchedFloodStore.ingest(bobOrphan.wire, packet: bobOrphan.packet) == .accepted)
        var oldestSurvivingMatched: (wire: BoardWire, packet: BitchatPacket, post: BoardPostPacket)?
        var author = bob
        for index in 0..<(BoardStore.Limits.maxMatchedTombstones + 1) {
            if index > 0 && index % BoardStore.Limits.maxMatchedTombstonesPerAuthor == 0 {
                author = Curve25519.Signing.PrivateKey()
            }
            let entry = try ingestMatchedDelete(into: matchedFloodStore, author: author, createdAt: baseMs + UInt64(index + 1) * 1000)
            if index == 1 { oldestSurvivingMatched = entry }
        }
        #expect(matchedFloodStore.syncCandidates().count == BoardStore.Limits.maxMatchedTombstones + 1)
        #expect(matchedFloodStore.ingest(bobUnseen.wire, packet: bobUnseen.packet) == .rejected)
        #expect(matchedFloodStore.syncCandidates().count == BoardStore.Limits.maxMatchedTombstones)
        #expect(matchedFloodStore.ingest(bobUnseen.wire, packet: bobUnseen.packet) == .rejected)
        let evictedMatched = try #require(oldestSurvivingMatched)
        #expect(matchedFloodStore.ingest(evictedMatched.wire, packet: evictedMatched.packet) == .accepted)
    }

    @Test func promotedOrphanEvictsOldestPerAuthorMatchedTombstone() throws {
        let store = makeStore(clock: MutableClock(now: baseDate))
        let bob = Curve25519.Signing.PrivateKey()
        let bobUnseen = try makePost(author: bob, createdAt: baseMs)
        let bobOrphan = try makeTombstone(for: bobUnseen.post, author: bob, deletedAt: baseMs + 1)
        #expect(store.ingest(bobOrphan.wire, packet: bobOrphan.packet) == .accepted)

        let matched = try (0..<BoardStore.Limits.maxMatchedTombstonesPerAuthor).map {
            try ingestMatchedDelete(into: store, author: bob, createdAt: baseMs + UInt64($0 + 1) * 1000)
        }
        #expect(store.syncCandidates().count == BoardStore.Limits.maxMatchedTombstonesPerAuthor + 1)
        #expect(store.ingest(bobUnseen.wire, packet: bobUnseen.packet) == .rejected)
        #expect(store.syncCandidates().count == BoardStore.Limits.maxMatchedTombstonesPerAuthor)
        #expect(store.ingest(bobUnseen.wire, packet: bobUnseen.packet) == .rejected)
        #expect(store.ingest(matched[0].wire, packet: matched[0].packet) == .accepted)
        #expect(store.ingest(matched[1].wire, packet: matched[1].packet) == .rejected)
    }

    // MARK: - Persistence and wipe

    @Test func persistsAcrossRestart() throws {
        let fileURL = tempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let clock = MutableClock(now: baseDate)
        let author = Curve25519.Signing.PrivateKey()

        let first = makeStore(clock: clock, fileURL: fileURL)
        let entry = try makePost(author: author, createdAt: baseMs)
        let deleted = try makePost(author: author, createdAt: baseMs + 1)
        first.ingest(entry.wire, packet: entry.packet)
        first.ingest(deleted.wire, packet: deleted.packet)
        let tombstone = try makeTombstone(for: deleted.post, author: author, deletedAt: baseMs + 1000)
        first.ingest(tombstone.wire, packet: tombstone.packet)

        let second = makeStore(clock: clock, fileURL: fileURL)
        let restored = second.posts(forGeohash: "9q8yy")
        #expect(restored.count == 1)
        #expect(restored.first?.postID == entry.post.postID)
        // Post + tombstone both restored into sync.
        #expect(second.syncCandidates().count == 2)

        // Restart after expiry drops everything.
        clock.now = baseDate.addingTimeInterval(25 * 60 * 60)
        let third = makeStore(clock: clock, fileURL: fileURL)
        #expect(third.posts(forGeohash: "9q8yy").isEmpty)
        #expect(third.syncCandidates().isEmpty)
    }

    @Test func persistsOrphanFlagAcrossRestartWithoutPromotingOrphans() throws {
        let fileURL = tempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let clock = MutableClock(now: baseDate)

        let first = makeStore(clock: clock, fileURL: fileURL)
        let oldestOrphan = try ingestOrphans(into: first, count: BoardStore.Limits.maxOrphanTombstones, startingAt: baseMs)
        let matchedAuthor = Curve25519.Signing.PrivateKey()
        let matchedCycles = BoardStore.Limits.maxOrphanTombstonesPerAuthor + 2
        let firstMatched = try (0..<matchedCycles).map {
            try ingestMatchedDelete(into: first, author: matchedAuthor, createdAt: baseMs + UInt64($0) * 1000)
        }[0]
        AppSupportFileStore.drainPendingWrites()

        let second = makeStore(clock: clock, fileURL: fileURL)
        let expectedTotal = BoardStore.Limits.maxOrphanTombstones + matchedCycles
        #expect(second.syncCandidates().count == expectedTotal)
        try ingestOrphans(into: second, count: 1, startingAt: baseMs + 10_000)
        #expect(second.syncCandidates().count == expectedTotal)
        #expect(second.ingest(firstMatched.wire, packet: firstMatched.packet) == .rejected)
        #expect(second.ingest(oldestOrphan.wire, packet: oldestOrphan.packet) == .accepted)
    }

    @Test func legacyPersistedTombstonesWithoutOrphanFlagDecodeAndRespectMatchedCap() throws {
        let fileURL = tempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let author = Curve25519.Signing.PrivateKey()
        let retainUntil = baseMs + 24 * 60 * 60 * 1000
        var entries: [[String: Any]] = []
        var posts: [(wire: BoardWire, packet: BitchatPacket, post: BoardPostPacket)] = []
        for index in 0..<(BoardStore.Limits.maxMatchedTombstonesPerAuthor + 2) {
            let entry = try makePost(author: author, createdAt: baseMs + UInt64(index))
            posts.append(entry)
            let tombstone = try makeTombstone(for: entry.post, author: author, deletedAt: baseMs + UInt64(index))
            let raw = try #require(tombstone.packet.toBinaryData(padding: false))
            entries.append(["packet": raw.base64EncodedString(), "retainUntil": retainUntil])
        }
        try JSONSerialization.data(withJSONObject: entries).write(to: fileURL)

        let store = makeStore(clock: MutableClock(now: baseDate), fileURL: fileURL)
        #expect(store.syncCandidates().count == BoardStore.Limits.maxMatchedTombstonesPerAuthor)
        AppSupportFileStore.drainPendingWrites()
        let persisted = try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [[String: Any]]
        #expect(persisted?.count == BoardStore.Limits.maxMatchedTombstonesPerAuthor)
        #expect(store.ingest(posts[2].wire, packet: posts[2].packet) == .rejected)
        #expect(store.ingest(posts[0].wire, packet: posts[0].packet) == .accepted)
    }

    @Test func lateGenuinePostPromotesOrphanTombstoneToMatchedAndTightensRetention() throws {
        let fileURL = tempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let clock = MutableClock(now: baseDate)
        let author = Curve25519.Signing.PrivateKey()
        let store = makeStore(clock: clock, fileURL: fileURL)

        let entry = try makePost(author: author, createdAt: baseMs, lifetimeMs: 24 * 60 * 60 * 1000)
        let tombstone = try makeTombstone(for: entry.post, author: author, deletedAt: baseMs + 365 * 24 * 60 * 60 * 1000)
        #expect(store.ingest(tombstone.wire, packet: tombstone.packet) == .accepted)
        #expect(store.ingest(entry.wire, packet: entry.packet) == .rejected)
        AppSupportFileStore.drainPendingWrites()

        let reopened = makeStore(clock: clock, fileURL: fileURL)
        try ingestOrphans(into: reopened, count: BoardStore.Limits.maxOrphanTombstones + 1, startingAt: baseMs + 1000)
        #expect(reopened.syncCandidates().count == BoardStore.Limits.maxOrphanTombstones + 1)
        #expect(reopened.ingest(entry.wire, packet: entry.packet) == .rejected)

        clock.now = baseDate.addingTimeInterval(25 * 60 * 60)
        let remaining = reopened.syncCandidates()
        #expect(remaining.count == BoardStore.Limits.maxOrphanTombstones)
        #expect(!remaining.contains { $0.payload == tombstone.packet.payload })
    }

    @Test func deferredUnlockMergesMatchedCapsPromotesOrphansAndFlushesToDisk() throws {
        let fileURL = tempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let clock = MutableClock(now: baseDate)
        let authorA = Curve25519.Signing.PrivateKey()
        let authorB = Curve25519.Signing.PrivateKey()

        let writer = makeStore(clock: clock, fileURL: fileURL)
        let durableDeletes = try (0..<BoardStore.Limits.maxMatchedTombstonesPerAuthor).map {
            try ingestMatchedDelete(into: writer, author: authorA, createdAt: baseMs + UInt64($0) * 1000)
        }
        let durableLive = try makePost(author: authorB, createdAt: baseMs)
        let durableOrphanPost = try makePost(author: authorB, createdAt: baseMs + 1000)
        let durableOrphan = try makeTombstone(for: durableOrphanPost.post, author: authorB, deletedAt: baseMs + 1001)
        #expect(writer.ingest(durableLive.wire, packet: durableLive.packet) == .accepted)
        #expect(writer.ingest(durableOrphan.wire, packet: durableOrphan.packet) == .accepted)
        AppSupportFileStore.drainPendingWrites()

        let bfu = LockFlag()
        let lockedStore = BoardStore(
            persistsToDisk: true,
            fileURL: fileURL,
            now: { clock.now },
            readData: { url in
                if bfu.isLocked { throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError) }
                return try Data(contentsOf: url)
            },
            notificationCenter: NotificationCenter()
        )
        let bfuDeleteA = try ingestMatchedDelete(into: lockedStore, author: authorA, createdAt: baseMs + 40_000)
        let bfuDeleteLive = try makeTombstone(for: durableLive.post, author: authorB, deletedAt: baseMs + 41_000)
        #expect(lockedStore.ingest(bfuDeleteLive.wire, packet: bfuDeleteLive.packet) == .accepted)
        #expect(lockedStore.ingest(durableOrphanPost.wire, packet: durableOrphanPost.packet) == .accepted)
        #expect(lockedStore.ingest(durableOrphan.wire, packet: durableOrphan.packet) == .accepted)

        // Resolve unlock via read (before protected-data notification fires).
        bfu.isLocked = false
        #expect(lockedStore.posts(forGeohash: "9q8yy").isEmpty)
        AppSupportFileStore.drainPendingWrites()

        let reopened = makeStore(clock: clock, fileURL: fileURL)
        try ingestOrphans(into: reopened, count: BoardStore.Limits.maxOrphanTombstones + 1, startingAt: baseMs + 50_000)
        #expect(reopened.syncCandidates().count == BoardStore.Limits.maxOrphanTombstones + BoardStore.Limits.maxMatchedTombstonesPerAuthor + 2)
        #expect(reopened.ingest(bfuDeleteA.wire, packet: bfuDeleteA.packet) == .rejected)
        #expect(reopened.ingest(durableDeletes[1].wire, packet: durableDeletes[1].packet) == .rejected)
        #expect(reopened.ingest(durableDeletes[0].wire, packet: durableDeletes[0].packet) == .accepted)
        #expect(reopened.ingest(durableLive.wire, packet: durableLive.packet) == .rejected)
        #expect(reopened.ingest(durableOrphanPost.wire, packet: durableOrphanPost.packet) == .rejected)
    }

    @Test func wipeClearsMemoryAndDisk() throws {
        let fileURL = tempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let clock = MutableClock(now: baseDate)
        let author = Curve25519.Signing.PrivateKey()

        let store = makeStore(clock: clock, fileURL: fileURL)
        let entry = try makePost(author: author, createdAt: baseMs)
        store.ingest(entry.wire, packet: entry.packet)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        store.wipe()
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
        #expect(store.syncCandidates().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func orphanTombstoneFromWrongAuthorDoesNotBlockRealAuthorDelete() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let attacker = Curve25519.Signing.PrivateKey()

        let entry = try makePost(author: author, createdAt: baseMs)
        let forgedTombstone = try makeTombstone(for: entry.post, author: attacker, deletedAt: baseMs + 500)
        // Attacker plants an orphan tombstone before the real post arrives.
        #expect(store.ingest(forgedTombstone.wire, packet: forgedTombstone.packet) == .accepted)

        // Real post arrives; wrong-key orphan must not suppress it.
        #expect(store.ingest(entry.wire, packet: entry.packet) == .accepted)
        #expect(store.posts(forGeohash: "9q8yy").count == 1)

        // Real author's tombstone must NOT be treated as a duplicate of the
        // attacker's orphan tombstone — it must delete the post.
        let genuineTombstone = try makeTombstone(for: entry.post, author: author, deletedAt: baseMs + 1000)
        #expect(store.ingest(genuineTombstone.wire, packet: genuineTombstone.packet) == .accepted)
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
    }

    @Test @MainActor func wipeEnqueuesDidWipeBeforeSubsequentPostArrival() async throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let first = try makePost(author: author, createdAt: baseMs)
        let second = try makePost(author: author, createdAt: baseMs + 1000)

        #expect(store.ingest(first.wire, packet: first.packet) == .accepted)

        var events: [String] = []
        let sub1 = store.didWipe.sink { _ in events.append("wipe") }
        let sub2 = store.postArrivals.sink { _ in events.append("arrival") }
        defer {
            sub1.cancel()
            sub2.cancel()
        }

        await Task.yield()
        events.removeAll()

        store.wipe()
        #expect(store.ingest(second.wire, packet: second.packet) == .accepted)

        let deadline = Date().addingTimeInterval(TestConstants.settleTimeout)
        while Date() < deadline, events.count < 2 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(events == ["wipe", "arrival"])
    }

    @Test func attackerOrphanEvictionDoesNotDeleteGenuineAuthorTombstone() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let attacker = Curve25519.Signing.PrivateKey()

        // Alice posts and deletes her post, leaving a matched (non-orphan) tombstone.
        let entry = try makePost(author: author, createdAt: baseMs)
        #expect(store.ingest(entry.wire, packet: entry.packet) == .accepted)
        let genuineTombstone = try makeTombstone(for: entry.post, author: author, deletedAt: baseMs + 1000)
        #expect(store.ingest(genuineTombstone.wire, packet: genuineTombstone.packet) == .accepted)
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)

        // Attacker plants an orphan tombstone for Alice's postID under attacker's key,
        // then fills their own orphan quota to force eviction of that orphan.
        let attackerOrphan = try makeTombstone(for: entry.post, author: attacker, deletedAt: baseMs + 2000)
        #expect(store.ingest(attackerOrphan.wire, packet: attackerOrphan.packet) == .accepted)
        for index in 0..<BoardStore.Limits.maxOrphanTombstonesPerAuthor {
            let dummy = try makePost(author: attacker, createdAt: baseMs + 3000 + UInt64(index))
            let dummyTombstone = try makeTombstone(for: dummy.post, author: attacker, deletedAt: baseMs + 4000 + UInt64(index))
            #expect(store.ingest(dummyTombstone.wire, packet: dummyTombstone.packet) == .accepted)
        }

        // Alice's genuine tombstone MUST still be intact so replaying her post is rejected.
        #expect(store.ingest(entry.wire, packet: entry.packet) == .rejected)
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
    }

    @Test @MainActor func immediatelyEvictedPostDoesNotFirePostArrivals() async throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()

        var arrivedIDs: [Data] = []
        let cancellable = store.postArrivals.sink { post in
            arrivedIDs.append(post.postID)
        }
        defer { cancellable.cancel() }

        // Fill author's cap with newer posts.
        for index in 0..<BoardStore.Limits.maxPostsPerAuthor {
            let entry = try makePost(author: author, createdAt: baseMs + 10_000 + UInt64(index) * 1000)
            #expect(store.ingest(entry.wire, packet: entry.packet) == .accepted)
        }

        // Ingest an older post from the same author: accepted for relay, but immediately evicted locally.
        let older = try makePost(author: author, createdAt: baseMs)
        #expect(store.ingest(older.wire, packet: older.packet) == .accepted)
        #expect(!store.posts(forGeohash: "9q8yy").contains { $0.postID == older.post.postID })

        await drainMainQueueTwice()
        #expect(!arrivedIDs.contains(older.post.postID))
        #expect(arrivedIDs.count == BoardStore.Limits.maxPostsPerAuthor)
    }

    @Test @MainActor func pruneExpiredUpdatesSnapshotForIdleStore() async throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()

        let entry = try makePost(author: author, createdAt: baseMs, lifetimeMs: 60 * 60 * 1000)
        #expect(store.ingest(entry.wire, packet: entry.packet) == .accepted)
        await drainMainQueueTwice()
        #expect(store.postsSnapshot.count == 1)

        clock.now = baseDate.addingTimeInterval(2 * 60 * 60)
        store.pruneExpired()
        await drainMainQueueTwice()
        #expect(store.postsSnapshot.isEmpty)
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

    @Test func orphanTombstoneWithMaxDeletedAtDoesNotOverflow() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let entry = try makePost(author: author, createdAt: baseMs)

        let tombstone = try makeTombstone(for: entry.post, author: author, deletedAt: UInt64.max)
        #expect(store.ingest(tombstone.wire, packet: tombstone.packet) == .accepted)
        #expect(store.syncCandidates().count == 1)

        clock.now = baseDate.addingTimeInterval(8 * 24 * 60 * 60)
        #expect(store.syncCandidates().isEmpty)
    }
}
