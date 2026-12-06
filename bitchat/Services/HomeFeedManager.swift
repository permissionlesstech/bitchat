//
// HomeFeedManager.swift
// bitchat
//
// Aggregates a Tor-friendly merged Home Feed across:
// 1. Saved Places (bookmarked geohashes, pooled via LocationNotesPool so open
//    Place rooms and Home Feed share the same subscriptions).
// 2. Following (a single bounded `authors` kind-1 REQ on default relays,
//    avoiding heavy NIP-65 multi-relay fan-out over Tor).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import Combine
import Foundation
import Tor

struct HomeFeedDependencies {
    typealias AcquirePlaceManager = @MainActor (_ geohash: String) -> LocationNotesManager
    typealias ReleasePlaceManager = @MainActor (_ manager: LocationNotesManager?) -> Void
    typealias SubscribeDefaultRelays = @MainActor (_ filter: NostrFilter, _ id: String, _ handler: @escaping (NostrEvent) -> Void, _ onEOSE: (() -> Void)?) -> Void
    typealias Unsubscribe = @MainActor (_ id: String) -> Void
    typealias SendDefaultRelays = @MainActor (_ event: NostrEvent) -> Void
    typealias GeoRelayLookup = @MainActor (_ geohash: String, _ count: Int) -> [String]
    typealias SubscribeGeoRelays = @MainActor (_ filter: NostrFilter, _ id: String, _ relays: [String], _ isolationContext: TorURLSession.IsolationContext, _ handler: @escaping (NostrEvent) -> Void, _ onEOSE: (() -> Void)?) -> Void

    var acquirePlaceManager: AcquirePlaceManager
    var releasePlaceManager: ReleasePlaceManager
    var subscribeDefaultRelays: SubscribeDefaultRelays
    var unsubscribe: Unsubscribe
    var sendDefaultRelays: SendDefaultRelays
    var publicIdentity: () throws -> NostrIdentity?
    var ensureProfiles: @MainActor (_ pubkeys: [String]) -> Void
    var isNetworkActivationAllowed: @MainActor () -> Bool = { true }
    var isLocationNotesEnabled: () -> Bool = { LocationNotesSettings.enabled }
    var now: () -> Date
    var isPublicHandleEnabled: @MainActor () -> Bool = { false }
    var geoRelayLookup: GeoRelayLookup = { _, _ in [] }
    var subscribeGeoRelays: SubscribeGeoRelays = { _, _, _, _, _, onEOSE in onEOSE?() }
    var hasRegisteredSubscription: @MainActor (_ id: String) -> Bool = { _ in true }
    var networkBecameAvailable: @MainActor () -> AnyPublisher<Void, Never> = {
        Empty(completeImmediately: false).eraseToAnyPublisher()
    }
    var relayDirectoryUpdates: AnyPublisher<Void, Never> = Empty(completeImmediately: false).eraseToAnyPublisher()

    @MainActor
    static let live = HomeFeedDependencies(
        acquirePlaceManager: { LocationNotesPool.shared.acquire($0) },
        releasePlaceManager: { LocationNotesPool.shared.release($0) },
        subscribeDefaultRelays: { filter, id, handler, onEOSE in
            // EOSE only ends the loading state and the subscription stays open.
            NostrRelayManager.shared.subscribe(
                filter: filter,
                id: id,
                relayUrls: nil,
                allowsEOSEGrace: true,
                handler: handler,
                onEOSE: onEOSE
            )
        },
        unsubscribe: { NostrRelayManager.shared.unsubscribe(id: $0) },
        sendDefaultRelays: { NostrRelayManager.shared.sendEvent($0, isolationContext: .nostrDM) },
        publicIdentity: { try NostrIdentityBridge.shared.getCurrentNostrIdentity() },
        ensureProfiles: { NostrProfileStore.shared.ensureProfiles(for: $0) },
        isNetworkActivationAllowed: { NetworkActivationService.shared.activationAllowed },
        now: Date.init,
        isPublicHandleEnabled: { NostrProfileStore.shared.isPublicHandleEnabled },
        geoRelayLookup: { geohash, count in
            GeoRelayDirectory.shared.closestRelays(toGeohash: geohash, count: count)
        },
        subscribeGeoRelays: { filter, id, relays, isolationContext, handler, onEOSE in
            NostrRelayManager.shared.subscribe(
                filter: filter,
                id: id,
                relayUrls: relays,
                isolationContext: isolationContext,
                allowsEOSEGrace: true,
                handler: handler,
                onEOSE: onEOSE
            )
        },
        hasRegisteredSubscription: { id in
            NostrRelayManager.shared.hasRegisteredSubscription(id: id)
        },
        networkBecameAvailable: {
            Publishers.Merge4(
                NetworkActivationService.shared.$activationAllowed
                    .removeDuplicates()
                    .filter { $0 }
                    .map { _ in () },
                NostrRelayManager.shared.defaultRelayPolicyPublisher
                    .filter { $0 }
                    .map { _ in () },
                NostrRelayManager.shared.$isDMRelayConnected
                    .removeDuplicates()
                    .filter { $0 }
                    .map { _ in () },
                NostrRelayManager.shared.$isConnected
                    .removeDuplicates()
                    .filter { $0 }
                    .map { _ in () }
            ).eraseToAnyPublisher()
        },
        relayDirectoryUpdates: NotificationCenter.default
            .publisher(for: .geoRelayDirectoryDidRefresh)
            .map { _ in () }
            .eraseToAnyPublisher()
    )
}

/// One deduplicated post in the merged Saved Places + Following Home Feed.
struct HomeFeedItem: Identifiable, Equatable {
    let note: LocationNotesManager.Note
    /// Non-nil when this post belongs to (or was seen in) a bookmarked place.
    let savedPlaceGeohash: String?
    /// True when the author is in the user's private follow list or favorites.
    let isFromFollowedAuthor: Bool

    var id: String { note.id }

    var noticeItem: NoticeItem {
        NoticeItem(note: note)
    }
}

@MainActor
final class HomeFeedManager: ObservableObject {
    static let shared = HomeFeedManager()

    /// Cap concurrently subscribed Saved Places to keep Tor circuit/socket load bounded.
    static let maxSubscribedPlaces = 12
    /// Cap concurrently subscribed per-place geo-follow relay sets for Tor circuit hygiene.
    static let maxSubscribedFollowedPlaces = 12
    private static let maxFollowingNotesInMemory = 300
    private static let maxFollowingReplyThreads = 300
    private static let maxFollowingRepliesPerThread = 100
    private static let maxRequestedProfilePubkeys = 1_000
    private static let maxDeletedFollowingIDs = 500

    @Published private(set) var items: [HomeFeedItem] = []
    @Published private(set) var isLoadingFollowing: Bool = false
    @Published private(set) var isSending: Bool = false
    @Published private(set) var errorMessage: String?

    private nonisolated(unsafe) let dependencies: HomeFeedDependencies
    private var placeManagers: [String: LocationNotesManager] = [:]
    private var placeCancellables: [String: AnyCancellable] = [:]
    private var settingsCancellable: AnyCancellable?
    private var networkAvailableCancellable: AnyCancellable?
    private var relayDirectoryCancellable: AnyCancellable?
    private var followingNotes: [LocationNotesManager.Note] = []
    private var followingRepliesByRootID: [String: [LocationNotesManager.Note]] = [:]
    private var followingNoteIDs = Set<String>()
    private var deletedFollowingIDs = Set<String>()
    private var followingSubscriptionID: String?
    private var geoFollowingSubscriptionIDs: [String: String] = [:]
    private var pendingFollowingEOSEIDs = Set<String>()
    private var requestedBookmarks: [String] = []
    private var subscribedBookmarks: [String] = []
    private var subscribedFollows: [String] = []
    private var subscribedFollowsByGeohash: [String: [String]] = [:]
    private var subscribedOwnPublicHex: String?
    private nonisolated(unsafe) var expiryPruneTimer: Timer?
    private var isActive = false
    private var rebuildScheduled = false
    private var requestedProfilePubkeys = Set<String>()

    init(dependencies: HomeFeedDependencies = .live) {
        self.dependencies = dependencies
        self.settingsCancellable = NotificationCenter.default
            .publisher(for: LocationNotesSettings.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isActive else { return }
                let notesEnabled = self.dependencies.isLocationNotesEnabled()
                if !notesEnabled {
                    self.releaseAllPlaceManagers()
                    self.subscribedBookmarks = []
                    self.closeGeoFollowingSubscriptions()
                    self.rebuildItems()
                } else {
                    if self.requestedBookmarks != self.subscribedBookmarks {
                        self.reconcilePlaceManagers(targetBookmarks: self.requestedBookmarks)
                        self.subscribedBookmarks = self.requestedBookmarks
                    }
                    self.subscribeMissingGeoFollows()
                    self.rebuildItems()
                }
            }
        self.networkAvailableCancellable = dependencies.networkBecameAvailable()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isActive else { return }
                self.recoverUnregisteredFollowingSubscriptions()
            }
        self.relayDirectoryCancellable = dependencies.relayDirectoryUpdates
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isActive else { return }
                self.subscribeMissingGeoFollows()
            }
    }

    deinit {
        expiryPruneTimer?.invalidate()
        var subIDs = Array(geoFollowingSubscriptionIDs.values)
        if let sub = followingSubscriptionID {
            subIDs.append(sub)
        }
        if !subIDs.isEmpty {
            let unsubscribe = dependencies.unsubscribe
            Task { @MainActor in
                for sub in subIDs {
                    unsubscribe(sub)
                }
            }
        }
        let managers = Array(placeManagers.values)
        let release = dependencies.releasePlaceManager
        if !managers.isEmpty {
            Task { @MainActor in
                for manager in managers {
                    release(manager)
                }
            }
        }
    }

    // MARK: - Lifecycle

    func activate(
        bookmarks: [String],
        followedPubkeys: [String],
        followedPubkeysByGeohash: [String: [String]] = [:]
    ) {
        let wasActive = isActive
        isActive = true
        updateSources(
            bookmarks: bookmarks,
            followedPubkeys: followedPubkeys,
            followedPubkeysByGeohash: followedPubkeysByGeohash,
            forceResubscribeFollowing: !wasActive
        )
    }

    func updateSources(
        bookmarks: [String],
        followedPubkeys: [String],
        followedPubkeysByGeohash: [String: [String]] = [:],
        forceResubscribeFollowing: Bool = false
    ) {
        guard isActive else { return }

        let validBookmarks = Array(
            NSOrderedSet(array: bookmarks.map { $0.lowercased() }.filter { Geohash.isValidGeohash($0) })
                .compactMap { $0 as? String }
                .prefix(Self.maxSubscribedPlaces)
        )
        requestedBookmarks = validBookmarks

        // Respect the Location Notes privacy kill switch: when disabled, do
        // not acquire or maintain pooled place subscriptions.
        let normalizedBookmarks: [String] = dependencies.isLocationNotesEnabled()
            ? validBookmarks
            : []
        let normalizedFollows = Array(
            NSOrderedSet(array: followedPubkeys.compactMap { NostrProtocol.normalizePubkeyHex($0) })
                .compactMap { $0 as? String }
        )
        let followedSet = Set(normalizedFollows)
        var normalizedGeoFollows: [String: [String]] = [:]
        for gh in followedPubkeysByGeohash.keys.sorted() {
            let normGeo = gh.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard Geohash.isValidGeohash(normGeo),
                  normalizedGeoFollows.count < Self.maxSubscribedFollowedPlaces else {
                continue
            }
            var seen = Set<String>()
            var authors: [String] = []
            for raw in followedPubkeysByGeohash[gh] ?? [] {
                guard let hex = NostrProtocol.normalizePubkeyHex(raw),
                      followedSet.contains(hex),
                      seen.insert(hex).inserted else {
                    continue
                }
                authors.append(hex)
            }
            if !authors.isEmpty {
                normalizedGeoFollows[normGeo] = authors
            }
        }
        let targetOwnPublicHex: String? = dependencies.isPublicHandleEnabled()
            ? (try? dependencies.publicIdentity())?.publicKeyHex.lowercased()
            : nil

        if normalizedBookmarks != subscribedBookmarks {
            reconcilePlaceManagers(targetBookmarks: normalizedBookmarks)
            subscribedBookmarks = normalizedBookmarks
        }

        if forceResubscribeFollowing
            || normalizedFollows != subscribedFollows
            || normalizedGeoFollows != subscribedFollowsByGeohash
            || targetOwnPublicHex != subscribedOwnPublicHex {
            subscribedFollows = normalizedFollows
            subscribedFollowsByGeohash = normalizedGeoFollows
            subscribedOwnPublicHex = targetOwnPublicHex
            resubscribeFollowing(
                pubkeys: normalizedFollows,
                pubkeysByGeohash: normalizedGeoFollows,
                ownPublicHex: targetOwnPublicHex
            )
        }

        rebuildItems()
    }

    func deactivate() {
        isActive = false
        rebuildScheduled = false
        stopExpiryPruneTimer()
        releaseAllPlaceManagers()
        closeFollowingSubscription()
        requestedBookmarks = []
        subscribedBookmarks = []
        subscribedFollows = []
        subscribedFollowsByGeohash = [:]
        subscribedOwnPublicHex = nil
        requestedProfilePubkeys.removeAll(keepingCapacity: false)
    }

    func refresh() {
        guard isActive else { return }
        if !dependencies.isLocationNotesEnabled() {
            if !placeManagers.isEmpty || !subscribedBookmarks.isEmpty {
                releaseAllPlaceManagers()
                subscribedBookmarks = []
            }
        } else if requestedBookmarks != subscribedBookmarks {
            reconcilePlaceManagers(targetBookmarks: requestedBookmarks)
            subscribedBookmarks = requestedBookmarks
        } else {
            for manager in placeManagers.values {
                manager.refresh()
            }
        }
        let ownPublicHex: String? = dependencies.isPublicHandleEnabled()
            ? (try? dependencies.publicIdentity())?.publicKeyHex.lowercased()
            : nil
        subscribedOwnPublicHex = ownPublicHex
        resubscribeFollowing(
            pubkeys: subscribedFollows,
            pubkeysByGeohash: subscribedFollowsByGeohash,
            ownPublicHex: ownPublicHex
        )
        rebuildItems()
    }

    func clearError() {
        errorMessage = nil
    }

    // MARK: - Queries

    func manager(forGeohash geohash: String) -> LocationNotesManager? {
        placeManagers[geohash.lowercased()]
    }

    func replyCount(for item: HomeFeedItem) -> Int {
        var ids = Set<String>()
        if let gh = item.savedPlaceGeohash, let manager = placeManagers[gh] {
            for r in manager.replies(forRootID: item.id) { ids.insert(r.id) }
        }
        for r in followingRepliesByRootID[item.id] ?? [] {
            ids.insert(r.id)
        }
        return ids.count
    }

    func reactions(for item: HomeFeedItem) -> [AggregatedReaction] {
        guard let gh = item.savedPlaceGeohash, let manager = placeManagers[gh] else {
            return []
        }
        return manager.reactions(forNoteID: item.id)
    }

    func totalReactionCount(for item: HomeFeedItem) -> Int {
        reactions(for: item).reduce(0) { $0 + $1.count }
    }

    func isOwn(_ item: HomeFeedItem) -> Bool {
        if let gh = item.savedPlaceGeohash,
           let manager = placeManagers[gh],
           manager.isOwnNote(item.note) {
            return true
        }
        if let ownPubkey = (try? dependencies.publicIdentity())?.publicKeyHex.lowercased(),
           item.note.pubkey.lowercased() == ownPubkey {
            return true
        }
        return false
    }

    func filteredItems(
        scope: HomeFeedScope,
        sort: PlaceFeedSort,
        filter: PlaceFeedFilter,
        query: String = ""
    ) -> [HomeFeedItem] {
        let scoped = items.filter { item in
            switch scope {
            case .all:
                return true
            case .savedPlaces:
                return item.savedPlaceGeohash != nil
            case .following:
                return item.isFromFollowedAuthor
            }
        }
        let lookup = Dictionary(uniqueKeysWithValues: scoped.map { ($0.id, $0) })
        let organizedNotices = PlaceFeedOrganizer.organize(
            items: scoped.map(\.noticeItem),
            sort: sort,
            filter: filter,
            query: query,
            replyCount: { id in
                guard let item = lookup[id] else { return 0 }
                return self.replyCount(for: item)
            },
            reactionCount: { id in
                guard let item = lookup[id] else { return 0 }
                return self.totalReactionCount(for: item)
            },
            isVouched: { notice in
                guard let note = notice.nostrNote else { return false }
                return LocalWebOfTrustService.shared.isTrustedAuthor(note.pubkey)
            }
        )
        return organizedNotices.compactMap { lookup[$0.id] }
    }

    // MARK: - Publishing & Interactions

    /// Publishes a global (non-geohash) kind-1 post signed synchronously with
    /// the user's persistent public handle.
    @discardableResult
    func sendGlobalPost(
        content: String,
        nickname: String,
        expiresAt: Date? = nil
    ) -> Bool {
        guard let trimmed = content.trimmedOrNilIfEmpty else { return false }
        guard dependencies.isNetworkActivationAllowed() else {
            errorMessage = String(localized: "location_notes.error.no_relays")
            return false
        }
        guard let identity = try? dependencies.publicIdentity() else {
            errorMessage = String(localized: "home_feed.error.handle_required", defaultValue: "Enable your Public Handle to post globally.", comment: "Shown when attempting a global post without a persistent handle")
            return false
        }

        isSending = true
        defer { isSending = false }
        do {
            let event = try NostrProtocol.createPublicTextNote(
                content: trimmed,
                senderIdentity: identity,
                nickname: nickname,
                expiresAt: expiresAt,
                replyTo: nil,
                createdAt: dependencies.now()
            )
            dependencies.sendDefaultRelays(event)
            ingestFollowingEvent(event)
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func toggleReaction(emoji: String, on item: HomeFeedItem) {
        if let gh = item.savedPlaceGeohash, let manager = placeManagers[gh] {
            manager.toggleReaction(emoji: emoji, on: item.note)
        }
    }

    func delete(_ item: HomeFeedItem) {
        if let gh = item.savedPlaceGeohash,
           let manager = placeManagers[gh],
           manager.isOwnNote(item.note) {
            manager.delete(note: item.note)
        }
        if let identity = try? dependencies.publicIdentity(),
           item.note.pubkey.lowercased() == identity.publicKeyHex.lowercased() {
            let targetID = item.id.lowercased()
            if deletedFollowingIDs.count >= Self.maxDeletedFollowingIDs {
                deletedFollowingIDs.removeAll(keepingCapacity: true)
            }
            deletedFollowingIDs.insert(targetID)
            followingNoteIDs.remove(targetID)
            followingRepliesByRootID.removeValue(forKey: targetID)
            if let deletion = try? NostrProtocol.createDeleteEvent(ofEventID: item.id, senderIdentity: identity) {
                dependencies.sendDefaultRelays(deletion)
            }
            followingNotes.removeAll { $0.id == targetID }
            rebuildItems()
        }
    }

    /// Panic-wipe hook: tears down all subscriptions, releases pooled managers,
    /// and erases cached feed items.
    func resetForPanic() {
        isSending = false
        isActive = false
        rebuildScheduled = false
        stopExpiryPruneTimer()
        releaseAllPlaceManagers()
        closeFollowingSubscription()
        followingNotes.removeAll(keepingCapacity: false)
        followingRepliesByRootID.removeAll(keepingCapacity: false)
        followingNoteIDs.removeAll(keepingCapacity: false)
        deletedFollowingIDs.removeAll(keepingCapacity: false)
        requestedBookmarks = []
        subscribedBookmarks = []
        subscribedFollows = []
        subscribedFollowsByGeohash = [:]
        subscribedOwnPublicHex = nil
        requestedProfilePubkeys.removeAll(keepingCapacity: false)
        items.removeAll(keepingCapacity: false)
        isLoadingFollowing = false
        errorMessage = nil
    }

    // MARK: - Internal Subscription Wiring

    private func reconcilePlaceManagers(targetBookmarks: [String]) {
        let targetSet = Set(targetBookmarks)
        for existingKey in Array(placeManagers.keys) where !targetSet.contains(existingKey) {
            placeCancellables.removeValue(forKey: existingKey)
            let manager = placeManagers.removeValue(forKey: existingKey)
            dependencies.releasePlaceManager(manager)
        }
        for gh in targetBookmarks where placeManagers[gh] == nil {
            let manager = dependencies.acquirePlaceManager(gh)
            placeManagers[gh] = manager
            placeCancellables[gh] = Publishers.Merge3(
                manager.$notes.map { _ in () },
                manager.$repliesByRootID.map { _ in () },
                manager.$reactionsByNoteID.map { _ in () }
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleRebuildItems()
            }
        }
    }

    private func releaseAllPlaceManagers() {
        placeCancellables.removeAll()
        let managers = Array(placeManagers.values)
        placeManagers.removeAll()
        for manager in managers {
            dependencies.releasePlaceManager(manager)
        }
    }

    private func closeGeoFollowingSubscriptions() {
        for sub in geoFollowingSubscriptionIDs.values {
            pendingFollowingEOSEIDs.remove(sub)
            dependencies.unsubscribe(sub)
        }
        geoFollowingSubscriptionIDs.removeAll()
        isLoadingFollowing = !pendingFollowingEOSEIDs.isEmpty
    }

    private func closeFollowingSubscription() {
        if let sub = followingSubscriptionID {
            dependencies.unsubscribe(sub)
            followingSubscriptionID = nil
        }
        for sub in geoFollowingSubscriptionIDs.values {
            dependencies.unsubscribe(sub)
        }
        geoFollowingSubscriptionIDs.removeAll()
        pendingFollowingEOSEIDs.removeAll()
        isLoadingFollowing = false
    }

    private func effectiveFollowingAuthors(
        pubkeys: [String],
        ownPublicHex: String?
    ) -> [String] {
        var authors = pubkeys
        if let ownHex = ownPublicHex, !authors.contains(ownHex) {
            authors.append(ownHex)
        }
        return authors
    }

    private func resubscribeFollowing(
        pubkeys: [String],
        pubkeysByGeohash: [String: [String]],
        ownPublicHex: String?
    ) {
        closeFollowingSubscription()
        followingNotes.removeAll()
        followingRepliesByRootID.removeAll()
        followingNoteIDs.removeAll()

        let authors = effectiveFollowingAuthors(pubkeys: pubkeys, ownPublicHex: ownPublicHex)
        guard !authors.isEmpty else { return }

        let batchSize = 64
        var start = 0
        while start < authors.count {
            let end = min(start + batchSize, authors.count)
            dependencies.ensureProfiles(Array(authors[start..<end]))
            start = end
        }

        let subID = "homefeed-following-\(UUID().uuidString.prefix(8))"
        followingSubscriptionID = subID
        pendingFollowingEOSEIDs.insert(subID)
        isLoadingFollowing = true
        let filter = NostrFilter.authorNotes(authors, since: nil, limit: 200)

        dependencies.subscribeDefaultRelays(filter, subID, { [weak self] event in
            guard let self, self.followingSubscriptionID == subID else { return }
            self.ingestFollowingEvent(event)
        }, { [weak self] in
            guard let self, self.followingSubscriptionID == subID else { return }
            self.pendingFollowingEOSEIDs.remove(subID)
            self.isLoadingFollowing = !self.pendingFollowingEOSEIDs.isEmpty
        })
        if !dependencies.hasRegisteredSubscription(subID) {
            pendingFollowingEOSEIDs.remove(subID)
            isLoadingFollowing = !pendingFollowingEOSEIDs.isEmpty
        }

        subscribeGeoFollows(pubkeysByGeohash)
    }

    /// Subscribes on each followed author's source place geo relays under
    /// `.nostrGeo(geohash)` stream isolation so per-place posts (`.placePersona`)
    /// that are never sent to default relays still appear in Home Feed.
    private func subscribeGeoFollows(_ pubkeysByGeohash: [String: [String]]) {
        guard dependencies.isLocationNotesEnabled(), !pubkeysByGeohash.isEmpty else { return }
        for gh in pubkeysByGeohash.keys.sorted().prefix(Self.maxSubscribedFollowedPlaces) {
            guard let ghAuthors = pubkeysByGeohash[gh], !ghAuthors.isEmpty else { continue }
            subscribeGeoFollow(geohash: gh, authors: ghAuthors)
        }
    }

    private func subscribeMissingGeoFollows() {
        guard dependencies.isLocationNotesEnabled(), !subscribedFollowsByGeohash.isEmpty else { return }
        for gh in subscribedFollowsByGeohash.keys.sorted().prefix(Self.maxSubscribedFollowedPlaces) {
            guard let ghAuthors = subscribedFollowsByGeohash[gh], !ghAuthors.isEmpty else { continue }
            if let existingID = geoFollowingSubscriptionIDs[gh],
               dependencies.hasRegisteredSubscription(existingID) {
                continue
            }
            subscribeGeoFollow(geohash: gh, authors: ghAuthors)
        }
    }

    private func subscribeGeoFollow(geohash gh: String, authors: [String]) {
        let relays = dependencies.geoRelayLookup(gh, TransportConfig.nostrGeoRelayCount)
        guard !relays.isEmpty else { return }
        if let oldSub = geoFollowingSubscriptionIDs.removeValue(forKey: gh) {
            pendingFollowingEOSEIDs.remove(oldSub)
            dependencies.unsubscribe(oldSub)
        }
        let subID = "homefeed-geofollow-\(UUID().uuidString.prefix(8))"
        geoFollowingSubscriptionIDs[gh] = subID
        pendingFollowingEOSEIDs.insert(subID)
        isLoadingFollowing = true
        let filter = NostrFilter.authorNotes(authors, since: nil, limit: 150)

        dependencies.subscribeGeoRelays(filter, subID, relays, .nostrGeo(gh), { [weak self] event in
            guard let self, self.geoFollowingSubscriptionIDs[gh] == subID else { return }
            self.ingestFollowingEvent(event)
        }, { [weak self] in
            guard let self, self.geoFollowingSubscriptionIDs[gh] == subID else { return }
            self.pendingFollowingEOSEIDs.remove(subID)
            self.isLoadingFollowing = !self.pendingFollowingEOSEIDs.isEmpty
        })
        if !dependencies.hasRegisteredSubscription(subID) {
            pendingFollowingEOSEIDs.remove(subID)
            isLoadingFollowing = !pendingFollowingEOSEIDs.isEmpty
        }
    }

    /// Re-establishes any following subscription that was dropped earlier
    /// because network activation or default-relay policy had not opened yet.
    private func recoverUnregisteredFollowingSubscriptions() {
        guard dependencies.isNetworkActivationAllowed() else { return }
        let authors = effectiveFollowingAuthors(
            pubkeys: subscribedFollows,
            ownPublicHex: subscribedOwnPublicHex
        )
        guard !authors.isEmpty else { return }

        let defaultMissing = followingSubscriptionID.map { !dependencies.hasRegisteredSubscription($0) } ?? true
        if defaultMissing {
            if let old = followingSubscriptionID {
                pendingFollowingEOSEIDs.remove(old)
                dependencies.unsubscribe(old)
            }
            let subID = "homefeed-following-\(UUID().uuidString.prefix(8))"
            followingSubscriptionID = subID
            pendingFollowingEOSEIDs.insert(subID)
            isLoadingFollowing = true
            let filter = NostrFilter.authorNotes(authors, since: nil, limit: 200)
            dependencies.subscribeDefaultRelays(filter, subID, { [weak self] event in
                guard let self, self.followingSubscriptionID == subID else { return }
                self.ingestFollowingEvent(event)
            }, { [weak self] in
                guard let self, self.followingSubscriptionID == subID else { return }
                self.pendingFollowingEOSEIDs.remove(subID)
                self.isLoadingFollowing = !self.pendingFollowingEOSEIDs.isEmpty
            })
            if !dependencies.hasRegisteredSubscription(subID) {
                pendingFollowingEOSEIDs.remove(subID)
                isLoadingFollowing = !pendingFollowingEOSEIDs.isEmpty
            }
        }
        subscribeMissingGeoFollows()
    }

    private func ingestFollowingEvent(_ event: NostrEvent) {
        guard event.kind == NostrProtocol.EventKind.textNote.rawValue else { return }
        guard event.content.count <= 16_000 else { return }
        let normalizedID = event.id.lowercased()
        guard !followingNoteIDs.contains(normalizedID),
              !deletedFollowingIDs.contains(normalizedID) else { return }

        var geohash = ""
        var nick: String?
        var expiresAt: Date?
        var teleported = false
        for tag in event.tags where tag.count >= 2 {
            switch tag[0].lowercased() {
            case "g":
                if geohash.isEmpty {
                    let raw = tag[1]
                    if Geohash.isValidGeohash(raw) {
                        geohash = raw.lowercased()
                    }
                }
            case "n":
                if nick == nil { nick = tag[1].normalizedNickname.truncatedToUTF8Bytes(String.maxNicknameUTF8Bytes).trimmedOrNilIfEmpty }
            case "expiration":
                if expiresAt == nil {
                    expiresAt = NostrProtocol.parseExpirationDate(from: tag[1])
                }
            case "t":
                let val = tag[1].lowercased()
                if val == "teleport" { teleported = true }
            default:
                break
            }
        }
        let now = dependencies.now()
        if let expiresAt, expiresAt <= now { return }
        followingNoteIDs.insert(normalizedID)

        let latestAccepted = now.addingTimeInterval(TimeInterval(BoardStore.Limits.clockSkewMs) / 1000)
        let ts = min(Date(timeIntervalSince1970: TimeInterval(event.created_at)), latestAccepted)
        let threadRef = NostrProtocol.parseThreadReference(from: event.tags)
        let powDifficulty = NostrProtocol.validatedPoWDifficulty(idHex: event.id, tags: event.tags)
        let attachments = NostrProtocol.parseMediaAttachments(from: event.tags)

        let note = LocationNotesManager.Note(
            id: normalizedID,
            pubkey: event.pubkey.lowercased(),
            content: event.content,
            createdAt: ts,
            nickname: nick,
            geohash: geohash,
            expiresAt: expiresAt,
            isUrgent: false,
            rootEventID: threadRef?.rootEventID,
            replyToEventID: threadRef?.replyEventID,
            powDifficulty: powDifficulty,
            isTeleported: teleported,
            attachments: attachments
        )

        if let rootID = note.rootEventID {
            if followingRepliesByRootID[rootID] == nil,
               followingRepliesByRootID.count >= Self.maxFollowingReplyThreads {
                let liveNoteIDs = Set(followingNotes.map(\.id))
                let orphans = followingRepliesByRootID.keys.filter { !liveNoteIDs.contains($0) }
                for key in orphans.prefix(max(1, followingRepliesByRootID.count / 4)) {
                    followingRepliesByRootID.removeValue(forKey: key)
                }
            }
            var thread = followingRepliesByRootID[rootID] ?? []
            var low = 0
            var high = thread.count
            while low < high {
                let mid = (low + high) / 2
                if thread[mid].createdAt <= note.createdAt {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            thread.insert(note, at: low)
            if thread.count > Self.maxFollowingRepliesPerThread {
                thread = Array(thread.suffix(Self.maxFollowingRepliesPerThread))
            }
            followingRepliesByRootID[rootID] = thread
        } else {
            var low = 0
            var high = followingNotes.count
            while low < high {
                let mid = (low + high) / 2
                if followingNotes[mid].createdAt >= note.createdAt {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            followingNotes.insert(note, at: low)
            if followingNotes.count > Self.maxFollowingNotesInMemory {
                followingNotes.removeLast(followingNotes.count - Self.maxFollowingNotesInMemory)
            }
        }
        if note.expiresAt != nil {
            startExpiryPruneTimer()
        }
        scheduleRebuildItems()
    }

    private func scheduleRebuildItems() {
        if TestEnvironment.isRunningTests {
            rebuildItems()
            return
        }
        guard !rebuildScheduled else { return }
        rebuildScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.rebuildScheduled else { return }
                self.rebuildScheduled = false
                self.rebuildItems()
            }
        }
    }

    /// Drops NIP-40 expired entries from the Following cache and triggers a
    /// feed rebuild so expired followed posts cannot linger or resurrect
    /// expired Saved Place posts.
    func pruneExpiredFollowingNotes() {
        let now = dependencies.now()
        var removedIDs: [String] = []
        followingNotes.removeAll { note in
            if let expiresAt = note.expiresAt, expiresAt <= now {
                removedIDs.append(note.id)
                return true
            }
            return false
        }
        for (rootID, replies) in followingRepliesByRootID {
            let kept = replies.filter { reply in
                if let expiresAt = reply.expiresAt, expiresAt <= now {
                    removedIDs.append(reply.id)
                    return false
                }
                return true
            }
            if kept.isEmpty {
                followingRepliesByRootID.removeValue(forKey: rootID)
            } else if kept.count != replies.count {
                followingRepliesByRootID[rootID] = kept
            }
        }
        if !removedIDs.isEmpty {
            for id in removedIDs {
                followingNoteIDs.remove(id)
            }
            rebuildItems()
        }
    }

    private func startExpiryPruneTimer() {
        guard expiryPruneTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pruneExpiredFollowingNotes()
            }
        }
        timer.tolerance = 10.0
        expiryPruneTimer = timer
    }

    private func stopExpiryPruneTimer() {
        expiryPruneTimer?.invalidate()
        expiryPruneTimer = nil
    }

    private func rebuildItems() {
        let now = dependencies.now()
        // Drop any expired following entries before merging so an expired
        // saved-place post cannot be resurrected from the Following cache.
        var expiredFollowingIDs: [String] = []
        followingNotes.removeAll { note in
            if let expiresAt = note.expiresAt, expiresAt <= now {
                expiredFollowingIDs.append(note.id)
                return true
            }
            return false
        }
        for id in expiredFollowingIDs {
            followingNoteIDs.remove(id)
        }

        let followedSet = Set(subscribedFollows)
        let ownPublicHex = (try? dependencies.publicIdentity())?.publicKeyHex.lowercased()
        var mergedByID: [String: HomeFeedItem] = [:]
        var authorPubkeys = Set<String>()

        // 1. Saved Places notes
        for (bookmarkGeohash, manager) in placeManagers {
            for note in manager.notes {
                if let expiresAt = note.expiresAt, expiresAt <= now { continue }
                let pubkey = note.pubkey.lowercased()
                // Only query default relays for kind-0 profiles of followed
                // public accounts — never query default relays for per-place
                // ephemeral `.placePersona` pubkeys, which would link our
                // primary-identity WebSocket to our bookmarked places & personas.
                let isFollowed = followedSet.contains(pubkey) || (ownPublicHex == pubkey)
                if isFollowed {
                    authorPubkeys.insert(pubkey)
                }
                if let existing = mergedByID[note.id] {
                    mergedByID[note.id] = HomeFeedItem(
                        note: existing.note,
                        savedPlaceGeohash: existing.savedPlaceGeohash ?? bookmarkGeohash,
                        isFromFollowedAuthor: existing.isFromFollowedAuthor || isFollowed
                    )
                } else {
                    mergedByID[note.id] = HomeFeedItem(
                        note: note,
                        savedPlaceGeohash: bookmarkGeohash,
                        isFromFollowedAuthor: isFollowed
                    )
                }
            }
        }

        // 2. Following notes (merge into existing place entry when same event ID)
        for note in followingNotes {
            let pubkey = note.pubkey.lowercased()
            authorPubkeys.insert(pubkey)
            if let existing = mergedByID[note.id] {
                mergedByID[note.id] = HomeFeedItem(
                    note: existing.note,
                    savedPlaceGeohash: existing.savedPlaceGeohash,
                    isFromFollowedAuthor: true
                )
            } else {
                let matchedBookmark = !note.geohash.isEmpty && placeManagers[note.geohash] != nil
                    ? note.geohash
                    : nil
                mergedByID[note.id] = HomeFeedItem(
                    note: note,
                    savedPlaceGeohash: matchedBookmark,
                    isFromFollowedAuthor: true
                )
            }
        }

        var newAuthorPubkeys: [String] = []
        for pubkey in authorPubkeys where !requestedProfilePubkeys.contains(pubkey) {
            newAuthorPubkeys.append(pubkey)
        }
        if !newAuthorPubkeys.isEmpty {
            if requestedProfilePubkeys.count + newAuthorPubkeys.count > Self.maxRequestedProfilePubkeys {
                requestedProfilePubkeys.removeAll(keepingCapacity: true)
            }
            // Chunk to match NostrProfileStore's 64-key REQ cap so rebuilds with
            // >64 newly discovered authors never silently drop the tail.
            let batchSize = 64
            var start = 0
            while start < newAuthorPubkeys.count {
                let end = min(start + batchSize, newAuthorPubkeys.count)
                let batch = Array(newAuthorPubkeys[start..<end])
                requestedProfilePubkeys.formUnion(batch)
                dependencies.ensureProfiles(batch)
                start = end
            }
        }

        let sorted = mergedByID.values.sorted { lhs, rhs in
            if lhs.note.isUrgent != rhs.note.isUrgent { return lhs.note.isUrgent }
            if lhs.note.createdAt != rhs.note.createdAt { return lhs.note.createdAt > rhs.note.createdAt }
            return lhs.id < rhs.id
        }
        if items != sorted {
            items = sorted
        } else {
            // Replies or reactions on existing items may have changed; notify
            // observers without re-allocating/diffing an identical list.
            objectWillChange.send()
        }
    }
}
