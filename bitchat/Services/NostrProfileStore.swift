//
// NostrProfileStore.swift
// bitchat
//
// Manages:
// 1. The user's optional persistent Nostr public handle (NIP-01 kind 0),
//    disabled by default so per-place unlinkable personas remain the default.
// 2. A bounded in-memory cache of remote kind-0 profiles fetched in batched,
//    Tor-friendly REQs on the default relay set.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Combine
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

struct NostrProfileStoreDependencies {
    typealias Subscribe = @MainActor (_ filter: NostrFilter, _ id: String, _ handler: @escaping (NostrEvent) -> Void, _ onEOSE: (() -> Void)?) -> Void
    typealias Unsubscribe = @MainActor (_ id: String) -> Void
    typealias SendEvent = @MainActor (_ event: NostrEvent) -> Void

    var subscribe: Subscribe
    var unsubscribe: Unsubscribe
    var sendEvent: SendEvent
    var currentIdentity: () throws -> NostrIdentity?
    var now: () -> Date
    /// Whether at least one default relay is currently connected. Used on EOSE
    /// to distinguish a real empty response from a pre-Tor connectivity timeout.
    var isAnyDefaultRelayConnected: @MainActor () -> Bool = { true }
    /// Event-driven relay connectivity stream so offline profile retries wake up
    /// immediately when a relay connects instead of polling on a 5s timer.
    var defaultRelayConnectedUpdates: @MainActor () -> AnyPublisher<Bool, Never> = {
        Empty().eraseToAnyPublisher()
    }

    @MainActor
    static let live = NostrProfileStoreDependencies(
        subscribe: { filter, id, handler, onEOSE in
            NostrRelayManager.shared.subscribe(
                filter: filter,
                id: id,
                relayUrls: nil,
                handler: handler,
                onEOSE: onEOSE
            )
        },
        unsubscribe: { id in
            NostrRelayManager.shared.unsubscribe(id: id)
        },
        sendEvent: { event in
            NostrRelayManager.shared.sendEvent(event)
        },
        currentIdentity: {
            try NostrIdentityBridge.shared.getCurrentNostrIdentity()
        },
        now: Date.init,
        // Kind-0 lookups run in the `.nostrFeed` context (the relay manager
        // resolves it from the filter). A lookup had a socket only when that
        // pool was connected.
        isAnyDefaultRelayConnected: {
            NostrRelayManager.shared.isFeedRelayConnected
        },
        // The feed pool opens on demand, so a pending lookup must also wake
        // when the DM pool connects (the network gate or the relay policy
        // opened): the new request then opens the feed pool. Only changes
        // count, not the current value, so a connected DM pool cannot make a
        // failing lookup retry in a loop.
        defaultRelayConnectedUpdates: {
            Publishers.Merge(
                NostrRelayManager.shared.$isDMRelayConnected.removeDuplicates().dropFirst(),
                NostrRelayManager.shared.$isFeedRelayConnected.removeDuplicates().dropFirst()
            )
            .eraseToAnyPublisher()
        }
    )
}

@Observable
@MainActor
final class NostrProfileStore {
    struct OwnPublicProfile: Codable, Equatable, Sendable {
        var isEnabled: Bool = false
        var displayName: String = ""
        var about: String = ""
        var nip05: String = ""

        var metadata: NostrProtocol.ProfileMetadata {
            NostrProtocol.ProfileMetadata(
                name: displayName.trimmedOrNilIfEmpty,
                displayName: displayName.trimmedOrNilIfEmpty,
                about: about.trimmedOrNilIfEmpty,
                nip05: nip05.trimmedOrNilIfEmpty
            )
        }
    }

    struct CachedProfile: Equatable {
        let metadata: NostrProtocol.ProfileMetadata
        let createdAt: Int
    }

    static let shared = NostrProfileStore()
    static let didChangeNotification = Notification.Name("bitchat.nostrProfileDidChange")

    private static let keychainService = "chat.bitchat.nostr.profile"
    private static let storageKey = "own-public-profile"
    private static let maxCachedProfiles = 500
    private static let fetchCooldownSeconds: TimeInterval = 10 * 60

    private(set) var ownProfile: OwnPublicProfile = OwnPublicProfile()
    private(set) var profiles: [String: CachedProfile] = [:]

    @ObservationIgnored private let keychain: KeychainManagerProtocol
    @ObservationIgnored private nonisolated(unsafe) let dependencies: NostrProfileStoreDependencies
    @ObservationIgnored private var fetchOrder: [String] = []
    @ObservationIgnored private var fetchOrderHead = 0
    @ObservationIgnored private var lastRequestedAt: [String: Date] = [:]
    @ObservationIgnored private var lastRequestedOrder: [(pubkey: String, timestamp: Date)] = []
    @ObservationIgnored private var lastRequestedOrderHead = 0
    @ObservationIgnored private var activeSubscriptionIDs: Set<String> = []
    @ObservationIgnored private var pendingRetryPubkeys: Set<String> = []
    @ObservationIgnored private nonisolated(unsafe) var connectivityCancellable: AnyCancellable?
    @ObservationIgnored private var loadUnavailable = false
    #if os(iOS)
    @ObservationIgnored private nonisolated(unsafe) var unlockObserver: NSObjectProtocol?
    #endif

    init(
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        dependencies: NostrProfileStoreDependencies = .live
    ) {
        self.keychain = keychain
        self.dependencies = dependencies
        loadOwnProfile()
        #if os(iOS)
        unlockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.retryDeferredLoad()
            }
        }
        #endif
    }

    deinit {
        connectivityCancellable?.cancel()
        #if os(iOS)
        if let unlockObserver {
            NotificationCenter.default.removeObserver(unlockObserver)
        }
        #endif
        let subs = activeSubscriptionIDs
        let unsubscribe = dependencies.unsubscribe
        if !subs.isEmpty {
            Task { @MainActor in
                for id in subs {
                    unsubscribe(id)
                }
            }
        }
    }

    private func retryDeferredLoad() {
        guard loadUnavailable else { return }
        let wasEnabled = ownProfile.isEnabled
        loadOwnProfile()
        if ownProfile.isEnabled != wasEnabled {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    // MARK: - Own Opt-In Public Handle

    var isPublicHandleEnabled: Bool {
        ownProfile.isEnabled
    }

    func ownPublicIdentity() -> NostrIdentity? {
        try? dependencies.currentIdentity()
    }

    var ownPublicNpub: String? {
        ownPublicIdentity()?.npub
    }

    /// Saves the user's opt-in public profile locally (Keychain) and, when
    /// enabled, signs and publishes a NIP-01 kind-0 event to default relays.
    @discardableResult
    func saveAndPublishOwnProfile(_ updated: OwnPublicProfile) -> Bool {
        if loadUnavailable {
            retryDeferredLoad()
        }
        let wasEnabled = ownProfile.isEnabled
        ownProfile = updated
        saveOwnProfile()
        if ownProfile.isEnabled != wasEnabled {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }

        guard updated.isEnabled else {
            return true
        }
        guard let identity = ownPublicIdentity() else {
            return false
        }
        do {
            let now = dependencies.now()
            let event = try NostrProtocol.createMetadataEvent(
                profile: updated.metadata,
                senderIdentity: identity,
                createdAt: now
            )
            dependencies.sendEvent(event)
            ingestMetadataEvent(event)
            return true
        } catch {
            SecureLogger.error("NostrProfileStore: failed to publish kind-0 metadata: \(error)", category: .nostr)
            return false
        }
    }

    func disablePublicHandle() {
        var updated = ownProfile
        updated.isEnabled = false
        let wasEnabled = ownProfile.isEnabled
        ownProfile = updated
        saveOwnProfile()
        if ownProfile.isEnabled != wasEnabled {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    // MARK: - Remote Profile Lookup & Cache

    func profile(for pubkeyHex: String) -> NostrProtocol.ProfileMetadata? {
        profiles[pubkeyHex.lowercased()]?.metadata
    }

    func displayName(for pubkeyHex: String, fallbackNickname: String?) -> String {
        if let preferred = profile(for: pubkeyHex)?.preferredName {
            return preferred
        }
        return fallbackNickname?.trimmedOrNilIfEmpty ?? "anon"
    }

    /// Batches missing pubkeys into a single short-lived kind-0 REQ on default
    /// relays and auto-closes on EOSE to keep Tor relay usage minimal.
    func ensureProfiles(for pubkeys: [String]) {
        let now = dependencies.now()
        var toFetch: [String] = []
        var seen = Set<String>()

        for raw in pubkeys {
            guard let hex = NostrProtocol.normalizePubkeyHex(raw),
                  seen.insert(hex).inserted else {
                continue
            }
            if let last = lastRequestedAt[hex],
               now.timeIntervalSince(last) < Self.fetchCooldownSeconds {
                continue
            }
            lastRequestedAt[hex] = now
            lastRequestedOrder.append((pubkey: hex, timestamp: now))
            toFetch.append(hex)
            if toFetch.count >= 64 { break }
        }
        trimLastRequestedIfNeeded(now: now)
        guard !toFetch.isEmpty else { return }

        let subID = "profiles-\(UUID().uuidString.prefix(8))"
        activeSubscriptionIDs.insert(subID)
        var receivedPubkeys = Set<String>()
        let filter = NostrFilter.authorProfiles(toFetch)
        dependencies.subscribe(filter, subID, { [weak self] event in
            receivedPubkeys.insert(event.pubkey.lowercased())
            self?.ingestMetadataEvent(event)
        }, { [weak self] in
            // A reset ends the lookup early. Its keys must not come back.
            guard let self, self.activeSubscriptionIDs.remove(subID) != nil else { return }
            self.dependencies.unsubscribe(subID)
            // When Tor or default relays are still disconnected, NostrRelayManager's
            // 10s EOSE fallback fires before any relay responded. Clear the cooldown
            // for unreceived pubkeys and retry once connectivity comes up.
            if !self.dependencies.isAnyDefaultRelayConnected() {
                let unreceived = toFetch.filter { !receivedPubkeys.contains($0) }
                for key in unreceived {
                    self.lastRequestedAt.removeValue(forKey: key)
                    self.pendingRetryPubkeys.insert(key)
                }
                if !self.pendingRetryPubkeys.isEmpty {
                    self.scheduleConnectivityRetry()
                }
            }
        })
    }

    private func scheduleConnectivityRetry() {
        guard connectivityCancellable == nil else { return }
        if dependencies.isAnyDefaultRelayConnected() {
            flushPendingRetries()
            return
        }
        connectivityCancellable = dependencies.defaultRelayConnectedUpdates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connected in
                guard let self, connected else { return }
                self.flushPendingRetries()
            }
    }

    private func flushPendingRetries() {
        connectivityCancellable?.cancel()
        connectivityCancellable = nil
        // Both callers saw connectivity just before. Do not ask again whether
        // the lookup pool is connected: it opens on demand, so the new request
        // is what connects it.
        guard !pendingRetryPubkeys.isEmpty else { return }
        let retryList = Array(pendingRetryPubkeys)
        pendingRetryPubkeys.removeAll(keepingCapacity: false)
        // Chunk retries in batches of 64 so pending sets > 64 are never dropped.
        var start = 0
        while start < retryList.count {
            let end = min(start + 64, retryList.count)
            ensureProfiles(for: Array(retryList[start..<end]))
            start = end
        }
    }

    func ingestMetadataEvent(_ event: NostrEvent) {
        guard let metadata = NostrProtocol.parseMetadataEvent(event) else { return }
        let pubkey = event.pubkey.lowercased()
        let isNew: Bool
        if let existing = profiles[pubkey] {
            guard existing.createdAt < event.created_at else { return }
            isNew = false
        } else {
            isNew = true
        }
        profiles[pubkey] = CachedProfile(metadata: metadata, createdAt: event.created_at)
        if isNew {
            fetchOrder.append(pubkey)
            while profiles.count > Self.maxCachedProfiles, fetchOrderHead < fetchOrder.count {
                let evicted = fetchOrder[fetchOrderHead]
                fetchOrderHead += 1
                if profiles.removeValue(forKey: evicted) != nil {
                    lastRequestedAt.removeValue(forKey: evicted)
                }
            }
            if fetchOrderHead >= 64 && fetchOrderHead * 2 >= fetchOrder.count {
                fetchOrder.removeFirst(fetchOrderHead)
                fetchOrderHead = 0
            }
        }
        trimLastRequestedIfNeeded(now: dependencies.now())
    }

    private func trimLastRequestedIfNeeded(now: Date) {
        let cap = Self.maxCachedProfiles * 2
        guard lastRequestedAt.count > cap else { return }
        let cutoff = now.addingTimeInterval(-Self.fetchCooldownSeconds)
        while lastRequestedAt.count > cap, lastRequestedOrderHead < lastRequestedOrder.count {
            let entry = lastRequestedOrder[lastRequestedOrderHead]
            lastRequestedOrderHead += 1
            if let current = lastRequestedAt[entry.pubkey], current == entry.timestamp {
                if current < cutoff || lastRequestedAt.count > cap {
                    lastRequestedAt.removeValue(forKey: entry.pubkey)
                }
            }
        }
        if lastRequestedOrderHead >= 128 && lastRequestedOrderHead * 2 >= lastRequestedOrder.count {
            lastRequestedOrder.removeFirst(lastRequestedOrderHead)
            lastRequestedOrderHead = 0
        }
    }

    /// Panic-wipe hook: close active profile REQs, clear cached profiles, and
    /// delete the opt-in public profile from Keychain.
    func resetForPanic() {
        connectivityCancellable?.cancel()
        connectivityCancellable = nil
        pendingRetryPubkeys.removeAll(keepingCapacity: false)
        loadUnavailable = false
        // Empty the set first: unsubscribe runs the callback of a running lookup.
        let endedSubscriptionIDs = activeSubscriptionIDs
        activeSubscriptionIDs.removeAll(keepingCapacity: false)
        for subID in endedSubscriptionIDs {
            dependencies.unsubscribe(subID)
        }
        profiles.removeAll(keepingCapacity: false)
        fetchOrder.removeAll(keepingCapacity: false)
        fetchOrderHead = 0
        lastRequestedAt.removeAll(keepingCapacity: false)
        lastRequestedOrder.removeAll(keepingCapacity: false)
        lastRequestedOrderHead = 0
        let wasEnabled = ownProfile.isEnabled
        ownProfile = OwnPublicProfile()
        keychain.delete(key: Self.storageKey, service: Self.keychainService)
        if wasEnabled {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    // MARK: - Persistence

    private func loadOwnProfile() {
        let data: Data
        switch keychain.loadWithResult(key: Self.storageKey, service: Self.keychainService) {
        case .success(let loadedData):
            loadUnavailable = false
            data = loadedData
        case .itemNotFound:
            loadUnavailable = false
            return
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            loadUnavailable = true
            SecureLogger.warning("NostrProfileStore: keychain read unavailable at launch; deferring writes to prevent overwrite", category: .security)
            return
        }
        if let decoded = try? JSONDecoder().decode(OwnPublicProfile.self, from: data) {
            ownProfile = decoded
        }
    }

    private func saveOwnProfile() {
        guard !loadUnavailable else {
            SecureLogger.warning("NostrProfileStore: skipping keychain save while initial load is unavailable", category: .security)
            return
        }
        do {
            let data = try JSONEncoder().encode(ownProfile)
            keychain.save(
                key: Self.storageKey,
                data: data,
                service: Self.keychainService,
                accessible: nil
            )
        } catch {
            SecureLogger.error("NostrProfileStore: failed to save own profile: \(error)", category: .nostr)
        }
    }
}
