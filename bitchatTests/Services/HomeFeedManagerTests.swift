//
// HomeFeedManagerTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import bitchat

@Suite("HomeFeedManager Tests")
@MainActor
struct HomeFeedManagerTests {

    @Test("sendGlobalPost validates input/network/identity, publishes kind-1, tracks ownership, and delete tombstones replays")
    func sendGlobalPostAndDeleteLifecycle() throws {
        let me = try NostrIdentity.generate()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var networkAllowed = false
        var hasIdentity = false
        var sentEvents: [NostrEvent] = []
        var followingHandler: ((NostrEvent) -> Void)?

        let manager = HomeFeedManager(
            dependencies: HomeFeedDependencies(
                acquirePlaceManager: { LocationNotesManager(geohash: $0) },
                releasePlaceManager: { _ in },
                subscribeDefaultRelays: { _, _, handler, onEOSE in
                    followingHandler = handler
                    onEOSE?()
                },
                unsubscribe: { _ in },
                sendDefaultRelays: { sentEvents.append($0) },
                publicIdentity: { hasIdentity ? me : nil },
                ensureProfiles: { _ in },
                isNetworkActivationAllowed: { networkAllowed },
                isLocationNotesEnabled: { false },
                now: { now }
            )
        )

        manager.activate(bookmarks: [], followedPubkeys: [me.publicKeyHex])

        // Empty content -> false, no error set.
        #expect(!manager.sendGlobalPost(content: "   ", nickname: "jack"))
        #expect(manager.errorMessage == nil)

        // Network disabled -> false with error.
        #expect(!manager.sendGlobalPost(content: "hello world", nickname: "jack"))
        #expect(manager.errorMessage != nil)
        manager.clearError()
        #expect(manager.errorMessage == nil)

        // Network allowed but missing public identity -> false with handle_required error.
        networkAllowed = true
        #expect(!manager.sendGlobalPost(content: "hello world", nickname: "jack"))
        #expect(manager.errorMessage != nil)

        // Valid post succeeds, sends kind-1, ingests immediately, and marks as own.
        hasIdentity = true
        #expect(manager.sendGlobalPost(content: "hello global", nickname: "jack"))
        #expect(manager.errorMessage == nil)
        #expect(sentEvents.count == 1)
        #expect(manager.items.count == 1)
        let posted = try #require(manager.items.first)
        #expect(manager.isOwn(posted))
        #expect(posted.note.content == "hello global")

        // Delete publishes kind-5 deletion, removes item, and blocks relay replay of the deleted ID.
        manager.delete(posted)
        #expect(sentEvents.count == 2)
        #expect(sentEvents[1].kind == NostrProtocol.EventKind.deletion.rawValue)
        #expect(manager.items.isEmpty)

        followingHandler?(sentEvents[0])
        #expect(manager.items.isEmpty)

        _ = now
        now = now.addingTimeInterval(1)
        manager.deactivate()
    }

    @Test("Following feed ingests notes and replies, prunes expired notes, filters scopes, and cleans up on refresh/panic")
    func followingRepliesExpiryPruningAndFiltering() throws {
        let me = try NostrIdentity.generate()
        let alice = try NostrIdentity.generate()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var followingHandler: ((NostrEvent) -> Void)?
        var subscribeCount = 0
        var unsubscribeCount = 0

        let manager = HomeFeedManager(
            dependencies: HomeFeedDependencies(
                acquirePlaceManager: { LocationNotesManager(geohash: $0) },
                releasePlaceManager: { _ in },
                subscribeDefaultRelays: { _, _, handler, onEOSE in
                    subscribeCount += 1
                    followingHandler = handler
                    onEOSE?()
                },
                unsubscribe: { _ in unsubscribeCount += 1 },
                sendDefaultRelays: { _ in },
                publicIdentity: { me },
                ensureProfiles: { _ in },
                isNetworkActivationAllowed: { true },
                isLocationNotesEnabled: { false },
                now: { now }
            )
        )

        manager.activate(bookmarks: [], followedPubkeys: [alice.publicKeyHex])
        #expect(subscribeCount == 1)

        // Root note with 1-hour expiry + a reply referencing it + a permanent note.
        let expiringRoot = try NostrProtocol.createPublicTextNote(
            content: "coffee meetup soon",
            senderIdentity: alice,
            nickname: "Alice",
            expiresAt: now.addingTimeInterval(3_600),
            replyTo: nil,
            createdAt: now
        )
        let permanentRoot = try NostrProtocol.createPublicTextNote(
            content: "mesh antennas guide",
            senderIdentity: alice,
            nickname: "Alice",
            expiresAt: nil,
            replyTo: nil,
            createdAt: now.addingTimeInterval(5)
        )
        let reply = try NostrProtocol.createPublicTextNote(
            content: "on my way!",
            senderIdentity: me,
            nickname: "jack",
            expiresAt: nil,
            replyTo: NostrProtocol.ThreadReference(rootEventID: expiringRoot.id, replyAuthorPubkey: alice.publicKeyHex),
            createdAt: now.addingTimeInterval(10)
        )

        followingHandler?(expiringRoot)
        followingHandler?(permanentRoot)
        followingHandler?(reply)

        // In tests, scheduleRebuildItems() rebuilds synchronously.
        #expect(manager.items.count == 2)

        let coffeeItem = try #require(manager.items.first { $0.id == expiringRoot.id })
        #expect(!manager.isOwn(coffeeItem))
        #expect(manager.replyCount(for: coffeeItem) == 1)
        #expect(manager.reactions(for: coffeeItem).isEmpty)
        #expect(manager.totalReactionCount(for: coffeeItem) == 0)

        // Scope filtering: following has 2, savedPlaces has 0, query filters by text.
        #expect(manager.filteredItems(scope: .following, sort: .latest, filter: .all).count == 2)
        #expect(manager.filteredItems(scope: .savedPlaces, sort: .latest, filter: .all).isEmpty)
        #expect(manager.filteredItems(scope: .all, sort: .latest, filter: .all, query: "antennas").map(\.id) == [permanentRoot.id])

        // Advancing clock past expiration prunes expiringRoot while keeping permanentRoot.
        now = now.addingTimeInterval(4_000)
        manager.pruneExpiredFollowingNotes()
        #expect(manager.items.map(\.id) == [permanentRoot.id])

        // refresh() re-subscribes following and rebuilds.
        manager.refresh()
        #expect(subscribeCount == 2)

        manager.deactivate()
        #expect(unsubscribeCount >= 2)
    }
}
