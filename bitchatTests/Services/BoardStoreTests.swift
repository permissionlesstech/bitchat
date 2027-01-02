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
        postID: Data? = nil,
        geohash: String = "9q8yy",
        content: String = "note",
        createdAt: UInt64,
        lifetimeMs: UInt64 = 24 * 60 * 60 * 1000
    ) throws -> (wire: BoardWire, packet: BitchatPacket, post: BoardPostPacket) {
        let postID = postID ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) })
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

    @Test func tombstoneFromWrongKeyLeavesLivePostIntact() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let author = Curve25519.Signing.PrivateKey()
        let attacker = Curve25519.Signing.PrivateKey()
        let entry = try makePost(author: author, createdAt: baseMs)
        store.ingest(entry.wire, packet: entry.packet)

        // Attacker signs with their own key (self-consistent wire, so it
        // passes signature verification) targeting the same postID. It is
        // isolated as an orphan under attacker's key and leaves author's post live.
        let forged = try makeTombstone(for: entry.post, author: attacker, deletedAt: baseMs + 1000)
        #expect(store.ingest(forged.wire, packet: forged.packet) == .accepted)
        let livePosts = store.posts(forGeohash: "9q8yy")
        #expect(livePosts.count == 1)
        #expect(livePosts.first?.authorSigningKey == author.publicKey.rawRepresentation)
        #expect(store.syncCandidates().count == 2)

        // The wrong-key tombstone counts against attacker's orphan cap.
        for index in 0..<BoardStore.Limits.maxOrphanTombstonesPerAuthor {
            let dummy = try makePost(author: attacker, createdAt: baseMs + 2000 + UInt64(index))
            let dummyTombstone = try makeTombstone(for: dummy.post, author: attacker, deletedAt: baseMs + 3000 + UInt64(index))
            #expect(store.ingest(dummyTombstone.wire, packet: dummyTombstone.packet) == .accepted)
        }
        let attackerPost = try makePost(author: attacker, postID: entry.post.postID, createdAt: baseMs + 500)
        #expect(store.ingest(attackerPost.wire, packet: attackerPost.packet) == .accepted)
        #expect(store.posts(forGeohash: "9q8yy").contains { $0.authorSigningKey == author.publicKey.rawRepresentation })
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

    @Test func attackerPostAndTombstoneDoNotEraseVictimTombstone() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let victim = Curve25519.Signing.PrivateKey()
        let attacker = Curve25519.Signing.PrivateKey()

        // Matched tombstone: victim posts and deletes.
        let matchedPost = try makePost(author: victim, createdAt: baseMs)
        #expect(store.ingest(matchedPost.wire, packet: matchedPost.packet) == .accepted)
        let matchedTombstone = try makeTombstone(for: matchedPost.post, author: victim, deletedAt: baseMs + 1000)
        #expect(store.ingest(matchedTombstone.wire, packet: matchedTombstone.packet) == .accepted)

        // Orphan tombstone: victim's delete arrives before victim's post.
        let orphanPost = try makePost(author: victim, createdAt: baseMs + 500)
        let orphanTombstone = try makeTombstone(for: orphanPost.post, author: victim, deletedAt: baseMs + 1500)
        #expect(store.ingest(orphanTombstone.wire, packet: orphanTombstone.packet) == .accepted)

        // Attacker posts and deletes colliding IDs; both victim tombstones must survive.
        for victimEntry in [matchedPost, orphanPost] {
            let attackerPost = try makePost(author: attacker, postID: victimEntry.post.postID, createdAt: baseMs + 2000)
            #expect(store.ingest(attackerPost.wire, packet: attackerPost.packet) == .accepted)
            let attackerTombstone = try makeTombstone(for: attackerPost.post, author: attacker, deletedAt: baseMs + 3000)
            #expect(store.ingest(attackerTombstone.wire, packet: attackerTombstone.packet) == .accepted)
            #expect(store.ingest(victimEntry.wire, packet: victimEntry.packet) == .rejected)
        }
        #expect(store.posts(forGeohash: "9q8yy").isEmpty)
    }

    @Test func collidingPostIDFromAnotherAuthorDoesNotBlockPostOrDelete() throws {
        let clock = MutableClock(now: baseDate)
        let victim = Curve25519.Signing.PrivateKey()
        let attacker = Curve25519.Signing.PrivateKey()
        let collidingID = Data(repeating: 0x5A, count: BoardWireConstants.postIDLength)

        // Coexisting posts: attacker arrives first, victim's post is accepted, and
        // victim's delete removes only victim's post.
        let store = makeStore(clock: clock)
        let attackerPost = try makePost(author: attacker, postID: collidingID, createdAt: baseMs)
        let victimPost = try makePost(author: victim, postID: collidingID, createdAt: baseMs + 1000)
        #expect(store.ingest(attackerPost.wire, packet: attackerPost.packet) == .accepted)
        #expect(store.ingest(victimPost.wire, packet: victimPost.packet) == .accepted)
        #expect(store.posts(forGeohash: "9q8yy").count == 2)

        let victimTombstone = try makeTombstone(for: victimPost.post, author: victim, deletedAt: baseMs + 2000)
        #expect(store.ingest(victimTombstone.wire, packet: victimTombstone.packet) == .accepted)
        let remaining = store.posts(forGeohash: "9q8yy")
        #expect(remaining.count == 1)
        #expect(remaining.first?.authorSigningKey == attacker.publicKey.rawRepresentation)
        #expect(store.ingest(victimPost.wire, packet: victimPost.packet) == .rejected)

        // Pre-planted colliding post before victim's tombstone arrives must not
        // block victim's out-of-order deletion, including across restart.
        let fileURL = tempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let prePlantStore = makeStore(clock: clock, fileURL: fileURL)
        #expect(prePlantStore.ingest(attackerPost.wire, packet: attackerPost.packet) == .accepted)
        #expect(prePlantStore.ingest(victimTombstone.wire, packet: victimTombstone.packet) == .accepted)
        #expect(prePlantStore.ingest(victimPost.wire, packet: victimPost.packet) == .rejected)
        #expect(prePlantStore.posts(forGeohash: "9q8yy").map(\.authorSigningKey) == [attacker.publicKey.rawRepresentation])

        let restarted = makeStore(clock: clock, fileURL: fileURL)
        #expect(restarted.posts(forGeohash: "9q8yy").map(\.authorSigningKey) == [attacker.publicKey.rawRepresentation])
        #expect(restarted.ingest(victimPost.wire, packet: victimPost.packet) == .rejected)
        #expect(restarted.syncCandidates().count == 2)
    }

    @Test func evictingCollidingPostFromAnotherAuthorLeavesVictimPostIntact() throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let victim = Curve25519.Signing.PrivateKey()
        let attacker = Curve25519.Signing.PrivateKey()
        let collidingID = Data(repeating: 0x6B, count: BoardWireConstants.postIDLength)

        let attackerPost = try makePost(author: attacker, postID: collidingID, createdAt: baseMs)
        let victimPost = try makePost(author: victim, postID: collidingID, createdAt: baseMs + 10_000)
        #expect(store.ingest(attackerPost.wire, packet: attackerPost.packet) == .accepted)
        #expect(store.ingest(victimPost.wire, packet: victimPost.packet) == .accepted)
        for index in 0..<BoardStore.Limits.maxPostsPerAuthor {
            let filler = try makePost(author: attacker, createdAt: baseMs + 1000 + UInt64(index))
            #expect(store.ingest(filler.wire, packet: filler.packet) == .accepted)
        }
        let posts = store.posts(forGeohash: "9q8yy")
        #expect(posts.contains { $0.postID == collidingID && $0.authorSigningKey == victim.publicKey.rawRepresentation })
        #expect(!posts.contains { $0.postID == collidingID && $0.authorSigningKey == attacker.publicKey.rawRepresentation })
    }

    @Test @MainActor func replacingTailCollidingPostPublishesSnapshot() async throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let attacker = Curve25519.Signing.PrivateKey()
        let victim = Curve25519.Signing.PrivateKey()
        let collidingID = Data(repeating: 0xAB, count: BoardWireConstants.postIDLength)

        let attackerPost = try makePost(author: attacker, postID: collidingID, createdAt: baseMs, lifetimeMs: 60 * 60 * 1000)
        #expect(store.ingest(attackerPost.wire, packet: attackerPost.packet) == .accepted)
        await drainMainQueueTwice()
        #expect(store.postsSnapshot.map(\.postID) == [collidingID])
        #expect(store.postsSnapshot.first?.authorSigningKey == attacker.publicKey.rawRepresentation)

        // Advance past attackerPost's expiry so ingest prunes it and inserts
        // victimPost with the same postID, leaving bare postIDs unchanged.
        let laterDate = baseDate.addingTimeInterval(2 * 60 * 60)
        clock.now = laterDate
        let laterMs = UInt64(laterDate.timeIntervalSince1970 * 1000)
        let victimPost = try makePost(author: victim, postID: collidingID, createdAt: laterMs)
        #expect(store.ingest(victimPost.wire, packet: victimPost.packet) == .accepted)
        await drainMainQueueTwice()
        #expect(store.postsSnapshot.count == 1)
        #expect(store.postsSnapshot.first?.postID == collidingID)
        #expect(store.postsSnapshot.first?.authorSigningKey == victim.publicKey.rawRepresentation)
        #expect(!store.postsSnapshot.contains { $0.authorSigningKey == attacker.publicKey.rawRepresentation })
    }

    @Test @MainActor func immediatelyEvictedCollidingPostDoesNotFirePostArrivals() async throws {
        let clock = MutableClock(now: baseDate)
        let store = makeStore(clock: clock)
        let attacker = Curve25519.Signing.PrivateKey()
        let victim = Curve25519.Signing.PrivateKey()
        let collidingID = Data(repeating: 0xCD, count: BoardWireConstants.postIDLength)

        var arrivedAuthors: [Data] = []
        let cancellable = store.postArrivals.sink { post in
            if post.postID == collidingID {
                arrivedAuthors.append(post.authorSigningKey)
            }
        }
        defer { cancellable.cancel() }

        let attackerPost = try makePost(author: attacker, postID: collidingID, createdAt: baseMs + 10_000)
        #expect(store.ingest(attackerPost.wire, packet: attackerPost.packet) == .accepted)
        for index in 0..<BoardStore.Limits.maxPostsPerAuthor {
            let newer = try makePost(author: victim, createdAt: baseMs + 20_000 + UInt64(index) * 1000)
            #expect(store.ingest(newer.wire, packet: newer.packet) == .accepted)
        }

        let olderVictim = try makePost(author: victim, postID: collidingID, createdAt: baseMs)
        #expect(store.ingest(olderVictim.wire, packet: olderVictim.packet) == .accepted)
        await drainMainQueueTwice()
        #expect(arrivedAuthors == [attacker.publicKey.rawRepresentation])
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
