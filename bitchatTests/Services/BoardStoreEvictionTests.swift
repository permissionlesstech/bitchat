//
// BoardStoreEvictionTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

private typealias BoardPostFixture = (wire: BoardWire, packet: BitchatPacket, post: BoardPostPacket)

private func makeBoardPost(
    authorKey: Data,
    content: String,
    createdAt: UInt64,
    sign: (Data) throws -> Data
) throws -> BoardPostFixture {
    let postID = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    let expiresAt = createdAt + 24 * 60 * 60 * 1000
    let signingBytes = BoardPostPacket.signingBytes(
        postID: postID,
        geohash: "",
        content: content,
        authorSigningKey: authorKey,
        authorNickname: "tester",
        createdAt: createdAt,
        expiresAt: expiresAt,
        flags: 0
    )
    let post = BoardPostPacket(
        postID: postID,
        geohash: "",
        content: content,
        authorSigningKey: authorKey,
        authorNickname: "tester",
        createdAt: createdAt,
        expiresAt: expiresAt,
        flags: 0,
        signature: try sign(signingBytes)
    )
    let wire = BoardWire.post(post)
    let packet = BitchatPacket(
        type: MessageType.boardPost.rawValue,
        senderID: Data((0..<8).map { _ in UInt8.random(in: 0...255) }),
        recipientID: nil,
        timestamp: createdAt,
        payload: wire.encode(),
        signature: nil,
        ttl: 7
    )
    return (wire, packet, post)
}

private func makeBoardPost(
    author: Curve25519.Signing.PrivateKey,
    content: String,
    createdAt: UInt64
) throws -> BoardPostFixture {
    try makeBoardPost(
        authorKey: author.publicKey.rawRepresentation,
        content: content,
        createdAt: createdAt,
        sign: { try author.signature(for: $0) }
    )
}

/// Which posts a full board keeps. Signing keys cost nothing to make and
/// `createdAt` is chosen by the sender, so neither may decide it.
@Suite("Board store eviction")
struct BoardStoreEvictionTests {

    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private var nowMs: UInt64 { UInt64(now.timeIntervalSince1970 * 1000) }

    private func makeStore() -> BoardStore {
        BoardStore(persistsToDisk: false, fileURL: nil, now: { [now] in now })
    }

    /// One board's worth of posts from keys made for the purpose, each key
    /// staying inside the per-author cap.
    private func fillBoard(_ store: BoardStore, createdAt: UInt64) throws {
        for _ in 0..<(BoardStore.Limits.maxPosts / BoardStore.Limits.maxPostsPerAuthor) {
            let key = Curve25519.Signing.PrivateKey()
            for index in 0..<BoardStore.Limits.maxPostsPerAuthor {
                let filler = try makeBoardPost(author: key, content: "filler \(index)", createdAt: createdAt)
                store.ingest(filler.wire, packet: filler.packet)
            }
        }
    }

    // MARK: - Posts dated ahead of the clock

    @Test("Posts from throwaway keys dated an hour ahead neither push a post off the board nor keep a new one out")
    func postsDatedAnHourAheadDoNotEmptyTheBoard() throws {
        let store = makeStore()
        let author = Curve25519.Signing.PrivateKey()
        let earlier = try makeBoardPost(author: author, content: "medics at the north gate", createdAt: nowMs - 60_000)
        #expect(store.ingest(earlier.wire, packet: earlier.packet) == .accepted)

        try fillBoard(store, createdAt: nowMs + 59 * 60 * 1000)

        #expect(
            store.posts(forGeohash: "").contains { $0.postID == earlier.post.postID },
            "a post already on the board was pushed off by posts dated ahead of the clock"
        )

        let later = try makeBoardPost(author: author, content: "water at the east gate", createdAt: nowMs)
        #expect(store.ingest(later.wire, packet: later.packet) == .accepted)
        #expect(
            store.posts(forGeohash: "").contains { $0.postID == later.post.postID },
            "a new post was dropped in the same call that stored it"
        )
    }

    @Test("A post dated ahead of the clock does not outrank one that arrives after it")
    func postDatedAheadDoesNotOutrankALaterArrival() throws {
        let store = makeStore()
        // One minute ahead is what two honest clocks can disagree by.
        try fillBoard(store, createdAt: nowMs + 60_000)
        #expect(store.posts(forGeohash: "").count == BoardStore.Limits.maxPosts)

        let later = try makeBoardPost(
            author: Curve25519.Signing.PrivateKey(),
            content: "water at the east gate",
            createdAt: nowMs
        )
        #expect(store.ingest(later.wire, packet: later.packet) == .accepted)

        let posts = store.posts(forGeohash: "")
        #expect(
            posts.contains { $0.postID == later.post.postID },
            "a post created now lost its place to posts that only claim to be newer"
        )
        #expect(posts.count == BoardStore.Limits.maxPosts)
    }

    // MARK: - Posts from keys made for the purpose

    @Test("Posts from throwaway keys cannot push a trusted author's post off the board or keep a new one out")
    func throwawayKeysDoNotDisplaceATrustedAuthor() throws {
        let store = makeStore()
        let author = Curve25519.Signing.PrivateKey()
        let trusted: Set<Data> = [author.publicKey.rawRepresentation]

        let earlier = try makeBoardPost(author: author, content: "medics at the north gate", createdAt: nowMs - 60_000)
        #expect(store.ingest(earlier.wire, packet: earlier.packet, trustedAuthors: trusted) == .accepted)

        // Two boards' worth of newer posts. First five from each of 40 keys,
        // dated as far ahead as the store accepts; then one from each of 200
        // more keys, dated now, so that no author cap is in play.
        for _ in 0..<(BoardStore.Limits.maxPosts / BoardStore.Limits.maxPostsPerAuthor) {
            let key = Curve25519.Signing.PrivateKey()
            for index in 0..<BoardStore.Limits.maxPostsPerAuthor {
                let filler = try makeBoardPost(
                    author: key,
                    content: "filler \(index)",
                    createdAt: nowMs + BoardStore.Limits.createdAtSkewMs
                )
                #expect(store.ingest(filler.wire, packet: filler.packet, trustedAuthors: trusted) == .accepted)
            }
        }
        for index in 0..<BoardStore.Limits.maxPosts {
            let filler = try makeBoardPost(
                author: Curve25519.Signing.PrivateKey(),
                content: "filler \(index)",
                createdAt: nowMs
            )
            #expect(store.ingest(filler.wire, packet: filler.packet, trustedAuthors: trusted) == .accepted)
        }
        #expect(
            store.posts(forGeohash: "").contains { $0.postID == earlier.post.postID },
            "the trusted author's post was pushed off by posts from throwaway keys"
        )

        // The author's next post took half a minute to get here, so it is
        // older than every other post on the board.
        let later = try makeBoardPost(author: author, content: "water at the east gate", createdAt: nowMs - 30_000)
        #expect(store.ingest(later.wire, packet: later.packet, trustedAuthors: trusted) == .accepted)

        let posts = store.posts(forGeohash: "")
        #expect(posts.contains { $0.postID == earlier.post.postID })
        #expect(
            posts.contains { $0.postID == later.post.postID },
            "the trusted author's new post was dropped in the same call that stored it"
        )
        #expect(posts.count == BoardStore.Limits.maxPosts)
    }

    @Test("When trusted authors alone fill the board, the oldest post makes room")
    func trustedAuthorsAloneMakeRoomByAge() throws {
        let store = makeStore()
        let authorCount = BoardStore.Limits.maxPosts / BoardStore.Limits.maxPostsPerAuthor + 1
        let authors = (0..<authorCount).map { _ in Curve25519.Signing.PrivateKey() }
        let trusted = Set(authors.map { $0.publicKey.rawRepresentation })

        var oldestID: Data?
        var written: UInt64 = 0
        for author in authors.dropLast() {
            for _ in 0..<BoardStore.Limits.maxPostsPerAuthor {
                let entry = try makeBoardPost(
                    author: author,
                    content: "note \(written)",
                    createdAt: nowMs - 600_000 + written * 1000
                )
                if written == 0 { oldestID = entry.post.postID }
                written += 1
                #expect(store.ingest(entry.wire, packet: entry.packet, trustedAuthors: trusted) == .accepted)
            }
        }
        #expect(store.posts(forGeohash: "").count == BoardStore.Limits.maxPosts)

        let lastAuthor = try #require(authors.last)
        let newest = try makeBoardPost(author: lastAuthor, content: "newest", createdAt: nowMs)
        #expect(store.ingest(newest.wire, packet: newest.packet, trustedAuthors: trusted) == .accepted)

        let posts = store.posts(forGeohash: "")
        #expect(posts.count == BoardStore.Limits.maxPosts)
        #expect(posts.contains { $0.postID == newest.post.postID })
        #expect(!posts.contains { $0.postID == oldestID })
    }
}

/// The mesh transport tells the board store whose notices to keep.
@Suite("Board notices from trusted authors")
struct BoardTrustedAuthorTests {

    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private var nowMs: UInt64 { UInt64(now.timeIntervalSince1970 * 1000) }

    @Test("A device keeps its own notice and a verified contact's when unknown keys fill its board")
    func ownAndVerifiedContactNoticesOutlastUnknownKeys() async throws {
        let keychain = MockKeychain()
        let identityManager = SecureIdentityStateManager(keychain)
        let ble = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            initializeBluetoothManagers: false
        )
        ble.boardStore = BoardStore(persistsToDisk: false, fileURL: nil, now: { [now] in now })
        ble.courierStore = CourierStore(persistsToDisk: false)
        let neighbor = PeerID(str: "0123456789abcdef")

        // A contact the user verified, with the signing key bound to them.
        let contact = Curve25519.Signing.PrivateKey()
        let contactFingerprint = Data(repeating: 0xC0, count: 32).sha256Fingerprint()
        identityManager.setVerified(fingerprint: contactFingerprint, verified: true)
        identityManager.bindAuthenticatedSigningPublicKey(
            contact.publicKey.rawRepresentation,
            fingerprint: contactFingerprint
        )

        let own = try makeBoardPost(
            authorKey: ble.noiseSigningPublicKeyData(),
            content: "medics at the north gate",
            createdAt: nowMs - 60_000,
            sign: { try #require(ble.noiseSignData($0)) }
        )
        ble.sendBoardPayload(own.wire.encode())
        await ble._test_drainAllPipelines()

        let fromContact = try makeBoardPost(author: contact, content: "water at the east gate", createdAt: nowMs - 60_000)
        #expect(ble.engine.handleBoardPost(fromContact.packet, from: neighbor))

        // More newer posts than the board holds, each from a key made for it.
        for index in 0..<(BoardStore.Limits.maxPosts + BoardStore.Limits.maxPostsPerAuthor) {
            let filler = try makeBoardPost(
                author: Curve25519.Signing.PrivateKey(),
                content: "filler \(index)",
                createdAt: nowMs
            )
            #expect(ble.engine.handleBoardPost(filler.packet, from: neighbor))
        }

        let posts = ble.boardStore.posts(forGeohash: "")
        #expect(posts.count == BoardStore.Limits.maxPosts)
        #expect(posts.contains { $0.postID == own.post.postID }, "the device's own notice was pushed off its board")
        #expect(
            posts.contains { $0.postID == fromContact.post.postID },
            "a verified contact's notice was pushed off the board"
        )
    }
}
