//
// HomeFeedManagerTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Combine
import Foundation
import Testing
import Tor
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
                now: { now },
                // The own reply below arrives from the relay, so the REQ must ask for the own key.
                isPublicHandleEnabled: { true }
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

    @Test("Following feed ignores non-finite NIP-40 expiration tags without poisoning expiry or pruning")
    func followingFeedIgnoresNonFiniteExpirationTags() throws {
        let alice = try NostrIdentity.generate()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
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
                sendDefaultRelays: { _ in },
                publicIdentity: { nil },
                ensureProfiles: { _ in },
                isNetworkActivationAllowed: { true },
                now: { now }
            )
        )

        manager.activate(bookmarks: [], followedPubkeys: [alice.publicKeyHex])

        for (index, rawExpiry) in ["nan", "inf", "-inf", "1e500"].enumerated() {
            let note = try NostrEvent(
                pubkey: alice.publicKeyHex,
                createdAt: now.addingTimeInterval(TimeInterval(index)),
                kind: .textNote,
                tags: [["expiration", rawExpiry]],
                content: "following-\(rawExpiry)"
            ).sign(with: alice.schnorrSigningKey())
            followingHandler?(note)
        }

        #expect(manager.items.count == 4)
        #expect(manager.items.allSatisfy { $0.note.expiresAt == nil })

        // A valid expired tag after a non-finite tag still drops the event, and
        // a valid future tag still prunes once the clock passes it.
        let expiredAfterInf = try NostrEvent(
            pubkey: alice.publicKeyHex,
            createdAt: now.addingTimeInterval(10),
            kind: .textNote,
            tags: [
                ["expiration", "inf"],
                ["expiration", String(Int(now.timeIntervalSince1970) - 30)]
            ],
            content: "expired-after-inf"
        ).sign(with: alice.schnorrSigningKey())
        followingHandler?(expiredAfterInf)
        #expect(!manager.items.contains(where: { $0.id == expiredAfterInf.id.lowercased() }))

        let validFutureEpoch = Int(now.timeIntervalSince1970) + 90
        let validExpiring = try NostrEvent(
            pubkey: alice.publicKeyHex,
            createdAt: now.addingTimeInterval(11),
            kind: .textNote,
            tags: [
                ["expiration", "nan"],
                ["expiration", String(validFutureEpoch)]
            ],
            content: "valid-after-nan"
        ).sign(with: alice.schnorrSigningKey())
        followingHandler?(validExpiring)

        let stored = try #require(manager.items.first(where: { $0.id == validExpiring.id.lowercased() }))
        #expect(stored.note.expiresAt == Date(timeIntervalSince1970: TimeInterval(validFutureEpoch)))

        now = now.addingTimeInterval(120)
        manager.pruneExpiredFollowingNotes()
        #expect(!manager.items.contains(where: { $0.id == validExpiring.id.lowercased() }))
        #expect(manager.items.count == 4)

        // Finite epoch <= 0 is still parsed as expired and rejected at ingest.
        for pastEpoch in ["0", "-60"] {
            let pastEvent = try NostrEvent(
                pubkey: alice.publicKeyHex,
                createdAt: now,
                kind: .textNote,
                tags: [["expiration", pastEpoch]],
                content: "following-past-\(pastEpoch)"
            ).sign(with: alice.schnorrSigningKey())
            followingHandler?(pastEvent)
            #expect(!manager.items.contains(where: { $0.id == pastEvent.id.lowercased() }))
        }

        manager.deactivate()
    }

    @Test("Geo-follow subscriptions fetch per-place followed author updates with .nostrGeo isolation and deduplicate against default relays")
    func geoFollowSubscriptionsFetchPerPlacePostsAndDeduplicate() throws {
        let alice = try NostrIdentity.generate()
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        var defaultHandler: ((NostrEvent) -> Void)?
        var defaultEOSE: (() -> Void)?
        var geoSubCalls: [(geohash: String, relays: [String], context: TorURLSession.IsolationContext, authors: [String], id: String)] = []
        var geoHandlers: [String: (NostrEvent) -> Void] = [:]
        var geoEOSEs: [String: () -> Void] = [:]
        var unsubscribedIDs: [String] = []

        let manager = HomeFeedManager(
            dependencies: HomeFeedDependencies(
                acquirePlaceManager: { LocationNotesManager(geohash: $0) },
                releasePlaceManager: { _ in },
                subscribeDefaultRelays: { _, _, handler, onEOSE in
                    defaultHandler = handler
                    defaultEOSE = onEOSE
                },
                unsubscribe: { unsubscribedIDs.append($0) },
                sendDefaultRelays: { _ in },
                publicIdentity: { nil },
                ensureProfiles: { _ in },
                isNetworkActivationAllowed: { true },
                now: { now },
                isPublicHandleEnabled: { false },
                geoRelayLookup: { gh, _ in
                    gh == "9q8yy" ? ["wss://geo-sf.example"] : []
                },
                subscribeGeoRelays: { filter, id, relays, context, handler, onEOSE in
                    geoSubCalls.append((
                        geohash: context.rawValue,
                        relays: relays,
                        context: context,
                        authors: filter.authors ?? [],
                        id: id
                    ))
                    geoHandlers[id] = handler
                    if let onEOSE {
                        geoEOSEs[id] = onEOSE
                    }
                }
            )
        )

        manager.activate(
            bookmarks: [],
            followedPubkeys: [alice.publicKeyHex],
            followedPubkeysByGeohash: ["9q8yy": [alice.publicKeyHex]]
        )

        #expect(geoSubCalls.count == 1)
        let geoCall = try #require(geoSubCalls.first)
        #expect(geoCall.relays == ["wss://geo-sf.example"])
        #expect(geoCall.context == .nostrGeo("9q8yy"))
        #expect(geoCall.authors == [alice.publicKeyHex.lowercased()])

        // Default relay EOSE alone must not clear loading while the geo-follow EOSE is still pending.
        #expect(manager.isLoadingFollowing)
        defaultEOSE?()
        #expect(manager.isLoadingFollowing)
        geoEOSEs[geoCall.id]?()
        #expect(!manager.isLoadingFollowing)

        // Alice posts with .placePersona to #9q8yy's geo relays (never sent to default relays).
        let placePost = try NostrProtocol.createGeohashTextNote(
            content: "fresh sourdough at tartine",
            geohash: "9q8yy",
            senderIdentity: alice,
            nickname: "alice",
            createdAt: now
        )
        geoHandlers[geoCall.id]?(placePost)

        #expect(manager.items.count == 1)
        let item = try #require(manager.items.first)
        #expect(item.id == placePost.id.lowercased())
        #expect(item.isFromFollowedAuthor)
        #expect(item.savedPlaceGeohash == nil)
        #expect(item.note.geohash == "9q8yy")
        #expect(manager.filteredItems(scope: .all, sort: .latest, filter: .all).map(\.id) == [placePost.id.lowercased()])
        #expect(manager.filteredItems(scope: .following, sort: .latest, filter: .all).map(\.id) == [placePost.id.lowercased()])
        #expect(manager.filteredItems(scope: .savedPlaces, sort: .latest, filter: .all).isEmpty)

        // Duplicate delivery on default relays deduplicates cleanly.
        defaultHandler?(placePost)
        #expect(manager.items.count == 1)

        // Unfollowing Alice tears down the geo-follow subscription and clears her non-bookmarked posts.
        manager.updateSources(bookmarks: [], followedPubkeys: [], followedPubkeysByGeohash: [:])
        #expect(unsubscribedIDs.contains(geoCall.id))
        #expect(manager.items.isEmpty)

        manager.deactivate()
    }

    @Test("HomeFeedManager recovers unregistered following subscriptions when network activation opens")
    func homeFeedRecoversUnregisteredSubscriptionsOnNetworkAvailability() async throws {
        let alice = try NostrIdentity.generate()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var activationAllowed = false
        var registeredIDs = Set<String>()
        var defaultSubscribeCount = 0
        var geoSubscribeCount = 0
        var latestDefaultHandler: ((NostrEvent) -> Void)?
        var latestGeoHandler: ((NostrEvent) -> Void)?
        let networkAvailableSubject = PassthroughSubject<Void, Never>()

        let manager = HomeFeedManager(
            dependencies: HomeFeedDependencies(
                acquirePlaceManager: { LocationNotesManager(geohash: $0) },
                releasePlaceManager: { _ in },
                subscribeDefaultRelays: { _, id, handler, onEOSE in
                    defaultSubscribeCount += 1
                    if activationAllowed {
                        registeredIDs.insert(id)
                        latestDefaultHandler = handler
                        onEOSE?()
                    }
                },
                unsubscribe: { registeredIDs.remove($0) },
                sendDefaultRelays: { _ in },
                publicIdentity: { nil },
                ensureProfiles: { _ in },
                isNetworkActivationAllowed: { activationAllowed },
                now: { now },
                isPublicHandleEnabled: { false },
                geoRelayLookup: { gh, _ in gh == "9q8yy" ? ["wss://geo.example"] : [] },
                subscribeGeoRelays: { _, id, _, _, handler, onEOSE in
                    geoSubscribeCount += 1
                    if activationAllowed {
                        registeredIDs.insert(id)
                        latestGeoHandler = handler
                        onEOSE?()
                    }
                },
                hasRegisteredSubscription: { registeredIDs.contains($0) },
                networkBecameAvailable: { networkAvailableSubject.eraseToAnyPublisher() }
            )
        )

        // Initial activation happens before network/default-relay policy opens -> subs are dropped
        // without leaving the loading indicator stuck.
        manager.activate(
            bookmarks: [],
            followedPubkeys: [alice.publicKeyHex],
            followedPubkeysByGeohash: ["9q8yy": [alice.publicKeyHex]]
        )
        #expect(defaultSubscribeCount == 1)
        #expect(geoSubscribeCount == 1)
        #expect(registeredIDs.isEmpty)
        #expect(!manager.isLoadingFollowing)

        // Network activation opens -> HomeFeedManager automatically recovers both subscriptions.
        activationAllowed = true
        networkAvailableSubject.send(())
        let recovered = await TestHelpers.waitUntil {
            defaultSubscribeCount == 2 && geoSubscribeCount == 2
        }
        #expect(recovered)

        let post = try NostrProtocol.createPublicTextNote(
            content: "recovered global update",
            senderIdentity: alice,
            nickname: "alice",
            createdAt: now
        )
        let geoPost = try NostrProtocol.createGeohashTextNote(
            content: "recovered place update",
            geohash: "9q8yy",
            senderIdentity: alice,
            nickname: "alice",
            createdAt: now.addingTimeInterval(5)
        )
        latestDefaultHandler?(post)
        latestGeoHandler?(geoPost)

        #expect(Set(manager.items.map(\.id)) == [post.id.lowercased(), geoPost.id.lowercased()])
        manager.deactivate()
    }

    @Test("HomeFeedManager subscribes own Public Handle even when follow list is empty")
    func homeFeedSubscribesOwnPublicHandleWithoutFollows() throws {
        let me = try NostrIdentity.generate()
        var subscribedAuthors: [[String]] = []

        let manager = HomeFeedManager(
            dependencies: HomeFeedDependencies(
                acquirePlaceManager: { LocationNotesManager(geohash: $0) },
                releasePlaceManager: { _ in },
                subscribeDefaultRelays: { filter, _, _, onEOSE in
                    subscribedAuthors.append(filter.authors ?? [])
                    onEOSE?()
                },
                unsubscribe: { _ in },
                sendDefaultRelays: { _ in },
                publicIdentity: { me },
                ensureProfiles: { _ in },
                isNetworkActivationAllowed: { true },
                now: Date.init,
                isPublicHandleEnabled: { true }
            )
        )

        manager.activate(bookmarks: [], followedPubkeys: [])
        #expect(subscribedAuthors == [[me.publicKeyHex.lowercased()]])
        manager.deactivate()
    }

    @Test("Off-main deallocation with an active expiry prune timer invalidates safely on main thread")
    func offMainDeallocationWithActiveExpiryTimerIsSafe() async throws {
        final class ReleaseBox<Value>: @unchecked Sendable {
            var value: Value?
            init(_ value: Value) { self.value = value }
        }

        let alice = try NostrIdentity.generate()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var followingHandler: ((NostrEvent) -> Void)?
        var unsubscribedIDs: [String] = []

        let (box, isDeallocated): (ReleaseBox<HomeFeedManager>, () -> Bool) = try {
            let manager = HomeFeedManager(
                dependencies: HomeFeedDependencies(
                    acquirePlaceManager: { LocationNotesManager(geohash: $0) },
                    releasePlaceManager: { _ in },
                    subscribeDefaultRelays: { _, _, handler, onEOSE in
                        followingHandler = handler
                        onEOSE?()
                    },
                    unsubscribe: { unsubscribedIDs.append($0) },
                    sendDefaultRelays: { _ in },
                    publicIdentity: { nil },
                    ensureProfiles: { _ in },
                    isNetworkActivationAllowed: { true },
                    now: { now }
                )
            )

            manager.activate(bookmarks: [], followedPubkeys: [alice.publicKeyHex])
            let expiringPost = try NostrProtocol.createPublicTextNote(
                content: "expiring post",
                senderIdentity: alice,
                nickname: "alice",
                expiresAt: now.addingTimeInterval(3600),
                createdAt: now
            )
            followingHandler?(expiringPost)
            #expect(manager.items.count == 1)

            return (ReleaseBox(manager), { [weak manager] in manager == nil })
        }()

        let releasedOffMain = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let offMain = !Thread.isMainThread
                box.value = nil
                continuation.resume(returning: offMain)
            }
        }
        #expect(releasedOffMain)
        #expect(isDeallocated())

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        let unsubscribed = await TestHelpers.waitUntil { !unsubscribedIDs.isEmpty }
        #expect(unsubscribed)
    }

    // MARK: - Author check on following subscriptions

    /// Relay handlers and profile requests captured from one `HomeFeedManager`.
    private final class FollowingCapture {
        var defaultHandler: ((NostrEvent) -> Void)?
        var geoHandlers: [String: (NostrEvent) -> Void] = [:]
        var profileRequests: [String] = []
        var registeredIDs = Set<String>()
        var acceptsSubscriptions = true
    }

    private func makeAuthorCheckManager(
        capture: FollowingCapture,
        now: Date,
        me: NostrIdentity? = nil,
        networkAvailable: AnyPublisher<Void, Never> = Empty(completeImmediately: false).eraseToAnyPublisher()
    ) -> HomeFeedManager {
        HomeFeedManager(
            dependencies: HomeFeedDependencies(
                acquirePlaceManager: { LocationNotesManager(geohash: $0) },
                releasePlaceManager: { _ in },
                subscribeDefaultRelays: { _, id, handler, _ in
                    guard capture.acceptsSubscriptions else { return }
                    capture.registeredIDs.insert(id)
                    capture.defaultHandler = handler
                },
                unsubscribe: { capture.registeredIDs.remove($0) },
                sendDefaultRelays: { _ in },
                publicIdentity: { me },
                ensureProfiles: { capture.profileRequests.append(contentsOf: $0) },
                isNetworkActivationAllowed: { capture.acceptsSubscriptions },
                now: { now },
                isPublicHandleEnabled: { me != nil },
                geoRelayLookup: { gh, _ in ["wss://geo-\(gh).example"] },
                subscribeGeoRelays: { _, id, _, context, handler, _ in
                    guard capture.acceptsSubscriptions else { return }
                    capture.registeredIDs.insert(id)
                    capture.geoHandlers[context.rawValue] = handler
                },
                hasRegisteredSubscription: { capture.registeredIDs.contains($0) },
                networkBecameAvailable: { networkAvailable }
            )
        )
    }

    @Test("Geo-follow subscription drops a note from an author that its REQ did not ask for")
    func geoFollowSubscriptionDropsUnrequestedAuthors() throws {
        let alice = try NostrIdentity.generate()
        let bob = try NostrIdentity.generate()
        let stranger = try NostrIdentity.generate()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let capture = FollowingCapture()
        let manager = makeAuthorCheckManager(capture: capture, now: now)

        // Alice is followed in 9q8yy and Bob in u4pru.
        manager.activate(
            bookmarks: [],
            followedPubkeys: [alice.publicKeyHex, bob.publicKeyHex],
            followedPubkeysByGeohash: [
                "9q8yy": [alice.publicKeyHex],
                "u4pru": [bob.publicKeyHex]
            ]
        )
        let sfHandler = try #require(capture.geoHandlers[TorURLSession.IsolationContext.nostrGeo("9q8yy").rawValue])
        capture.profileRequests.removeAll()

        func placeNote(_ content: String, by author: NostrIdentity, offset: TimeInterval) throws -> NostrEvent {
            try NostrProtocol.createGeohashTextNote(
                content: content,
                geohash: "9q8yy",
                senderIdentity: author,
                nickname: "alice",
                createdAt: now.addingTimeInterval(offset)
            )
        }
        let strangerNote = try placeNote("not followed", by: stranger, offset: 0)
        let bobNote = try placeNote("followed in another place", by: bob, offset: 1)
        let aliceNote = try placeNote("followed here", by: alice, offset: 2)

        sfHandler(strangerNote)
        sfHandler(bobNote)
        sfHandler(aliceNote)

        #expect(manager.items.map(\.id) == [aliceNote.id.lowercased()])
        #expect(
            manager.filteredItems(scope: .following, sort: .latest, filter: .all).map(\.id)
                == [aliceNote.id.lowercased()]
        )
        // No profile lookup for a key that the relay chose.
        #expect(!capture.profileRequests.contains(stranger.publicKeyHex.lowercased()))

        // The default-relay REQ asked for Bob, so the same note is accepted there.
        let defaultHandler = try #require(capture.defaultHandler)
        defaultHandler(bobNote)
        #expect(Set(manager.items.map(\.id)) == [aliceNote.id.lowercased(), bobNote.id.lowercased()])

        manager.deactivate()
    }

    @Test("Default following subscription drops unrequested authors and keeps the own Public Handle")
    func defaultFollowingSubscriptionDropsUnrequestedAuthors() throws {
        let me = try NostrIdentity.generate()
        let alice = try NostrIdentity.generate()
        let stranger = try NostrIdentity.generate()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let capture = FollowingCapture()
        let manager = makeAuthorCheckManager(capture: capture, now: now, me: me)

        manager.activate(bookmarks: [], followedPubkeys: [alice.publicKeyHex])
        let defaultHandler = try #require(capture.defaultHandler)
        capture.profileRequests.removeAll()

        func publicNote(_ content: String, by author: NostrIdentity, offset: TimeInterval) throws -> NostrEvent {
            try NostrProtocol.createPublicTextNote(
                content: content,
                senderIdentity: author,
                nickname: "alice",
                createdAt: now.addingTimeInterval(offset)
            )
        }
        let strangerNote = try publicNote("not followed", by: stranger, offset: 0)
        let aliceNote = try publicNote("followed", by: alice, offset: 1)
        let ownNote = try publicNote("own public handle", by: me, offset: 2)

        defaultHandler(strangerNote)
        defaultHandler(aliceNote)
        defaultHandler(ownNote)

        #expect(Set(manager.items.map(\.id)) == [aliceNote.id.lowercased(), ownNote.id.lowercased()])
        #expect(!capture.profileRequests.contains(stranger.publicKeyHex.lowercased()))

        manager.deactivate()
    }

    @Test("Recovered following subscriptions drop unrequested authors")
    func recoveredFollowingSubscriptionsDropUnrequestedAuthors() async throws {
        let alice = try NostrIdentity.generate()
        let stranger = try NostrIdentity.generate()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let capture = FollowingCapture()
        capture.acceptsSubscriptions = false
        let networkAvailable = PassthroughSubject<Void, Never>()
        let manager = makeAuthorCheckManager(
            capture: capture,
            now: now,
            networkAvailable: networkAvailable.eraseToAnyPublisher()
        )

        // The first subscriptions are dropped. The recovery path opens them later.
        manager.activate(
            bookmarks: [],
            followedPubkeys: [alice.publicKeyHex],
            followedPubkeysByGeohash: ["9q8yy": [alice.publicKeyHex]]
        )
        #expect(capture.defaultHandler == nil)
        capture.acceptsSubscriptions = true
        networkAvailable.send(())
        let geoKey = TorURLSession.IsolationContext.nostrGeo("9q8yy").rawValue
        let recovered = await TestHelpers.waitUntil {
            capture.defaultHandler != nil && capture.geoHandlers[geoKey] != nil
        }
        try #require(recovered)

        let strangerNote = try NostrProtocol.createPublicTextNote(
            content: "not followed",
            senderIdentity: stranger,
            nickname: "alice",
            createdAt: now
        )
        let aliceNote = try NostrProtocol.createPublicTextNote(
            content: "followed",
            senderIdentity: alice,
            nickname: "alice",
            createdAt: now.addingTimeInterval(1)
        )
        capture.defaultHandler?(strangerNote)
        capture.geoHandlers[geoKey]?(strangerNote)
        capture.defaultHandler?(aliceNote)

        #expect(manager.items.map(\.id) == [aliceNote.id.lowercased()])

        manager.deactivate()
    }
}
