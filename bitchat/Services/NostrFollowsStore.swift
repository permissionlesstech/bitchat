//
// NostrFollowsStore.swift
// bitchat
//
// Private, local-only follow list stored in Keychain (never published as a
// public kind-3 graph) merged with Nostr pubkeys already exchanged with
// favorite peers via FavoritesPersistenceService.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitNostrCore
import BitFoundation
import BitLogger
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

@Observable
@MainActor
final class NostrFollowsStore {
    struct FollowedAuthor: Codable, Equatable, Identifiable {
        static let maxSourceGeohashes = 4

        let pubkeyHex: String
        var alias: String?
        let followedAt: Date
        /// Optional geohashes where this author was observed/followed (e.g. a
        /// Place Feed or thread reply), allowing Home Feed to query those place
        /// geo relays under `.nostrGeo(geohash)` isolation for per-place posts
        /// that are not mirrored to default relays.
        var sourceGeohashes: [String]?
        /// Cached Bech32 `npub1…` encoding computed once at init/decode so SwiftUI
        /// follow-list rows never re-encode hex -> Bech32 during render/scroll.
        let npub: String?

        private enum CodingKeys: String, CodingKey {
            case pubkeyHex, alias, followedAt, sourceGeohashes
        }

        private static func encodeNpub(for pubkeyHex: String) -> String? {
            guard let data = Data(hexString: pubkeyHex), data.count == 32 else { return nil }
            return try? Bech32.encode(hrp: "npub", data: data)
        }

        init(
            pubkeyHex: String,
            alias: String? = nil,
            followedAt: Date,
            sourceGeohashes: [String]? = nil
        ) {
            self.pubkeyHex = pubkeyHex
            self.alias = alias
            self.followedAt = followedAt
            let normalized = Self.normalizedGeohashes(sourceGeohashes)
            self.sourceGeohashes = normalized.isEmpty ? nil : normalized
            self.npub = Self.encodeNpub(for: pubkeyHex)
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let pubkeyHex = try container.decode(String.self, forKey: .pubkeyHex)
            self.pubkeyHex = pubkeyHex
            self.alias = try container.decodeIfPresent(String.self, forKey: .alias)
            self.followedAt = try container.decode(Date.self, forKey: .followedAt)
            self.sourceGeohashes = try container.decodeIfPresent([String].self, forKey: .sourceGeohashes)
            self.npub = Self.encodeNpub(for: pubkeyHex)
        }

        var id: String { pubkeyHex }

        static func normalizedGeohashes(_ raw: [String]?) -> [String] {
            guard let raw else { return [] }
            var seen = Set<String>()
            var result: [String] = []
            for gh in raw {
                let norm = gh.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard Geohash.isValidGeohash(norm), seen.insert(norm).inserted else { continue }
                result.append(norm)
                if result.count >= maxSourceGeohashes { break }
            }
            return result
        }

        static func normalizedGeohash(_ raw: String?) -> String? {
            guard let raw else { return nil }
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return Geohash.isValidGeohash(norm) ? norm : nil
        }

        mutating func addSourceGeohash(_ geohash: String?) -> Bool {
            guard let norm = Self.normalizedGeohash(geohash) else { return false }
            var list = sourceGeohashes ?? []
            if list.contains(norm) { return false }
            list.insert(norm, at: 0)
            if list.count > Self.maxSourceGeohashes {
                list = Array(list.prefix(Self.maxSourceGeohashes))
            }
            sourceGeohashes = list
            return true
        }
    }

    static let shared = NostrFollowsStore()
    static let maxExplicitFollows = 250

    private static let keychainService = "chat.bitchat.nostr.follows"
    private static let storageKey = "followed-authors"

    private(set) var explicitFollows: [FollowedAuthor] = []
    private(set) var favoriteFollowPubkeys: Set<String> = []
    private(set) var allFollowedPubkeys: [String] = []
    /// Geohash -> followed author pubkeys observed in that place, so Home Feed
    /// can subscribe on those places' geo relays in addition to default relays.
    private(set) var followedPubkeysByGeohash: [String: [String]] = [:]

    @ObservationIgnored private let keychain: KeychainManagerProtocol
    @ObservationIgnored private let favoritesProvider: () -> [FavoritesPersistenceService.FavoriteRelationship]
    @ObservationIgnored private var contactRoutesProvider: () -> [NostrPeerRouteStore.Route] = { [] }
    @ObservationIgnored private var favoritesObservation: ObservationToken?
    @ObservationIgnored private var contactRoutesObservation: ObservationToken?
    #if os(iOS)
    @ObservationIgnored private nonisolated(unsafe) var unlockObserver: NSObjectProtocol?
    #endif
    private enum LoadState {
        case loaded
        case retryableFailure
        case decodeFailure
    }

    /// Tracks whether the Keychain follow list loaded, hit a retryable read
    /// failure (e.g. locked boot), or failed JSON decoding. Only
    /// `.retryableFailure` retries reads and replays queued mutations;
    /// `.decodeFailure` keeps writes blocked until an explicit clear or panic
    /// wipe so undecodable Keychain bytes stay intact.
    @ObservationIgnored private var loadState: LoadState = .loaded
    @ObservationIgnored private var pendingFollows: [String: FollowedAuthor] = [:]
    @ObservationIgnored private var pendingUnfollows: Set<String> = []
    @ObservationIgnored private var explicitFollowByHex: [String: FollowedAuthor] = [:]
    @ObservationIgnored private var cachedLocalAliasByHex: [String: String] = [:]
    /// Observable revision bumped whenever the O(1) lookup caches mutate so
    /// SwiftUI views reading `isFollowing`/`isExplicitlyFollowing`/`localAlias`
    /// register observation dependencies without scanning arrays.
    private var lookupRevision: UInt64 = 0

    init(
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        favoritesService: FavoritesPersistenceService? = nil,
        favoritesProvider: (() -> [FavoritesPersistenceService.FavoriteRelationship])? = nil
    ) {
        self.keychain = keychain
        if let favoritesProvider {
            self.favoritesProvider = favoritesProvider
        } else {
            let service = favoritesService ?? .shared
            self.favoritesProvider = { Array(service.favorites.values) }
            self.favoritesObservation = ObservationToken.observe { [weak service] in
                _ = service?.favorites
            } onChange: { [weak self] in
                self?.refreshMergedFollows()
            }
        }
        loadExplicitFollows()
        refreshMergedFollows()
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

    #if os(iOS)
    deinit {
        if let unlockObserver {
            NotificationCenter.default.removeObserver(unlockObserver)
        }
    }
    #endif

    /// Re-attempts reading the Keychain follow list after a retryable read
    /// failure and replays any queued follow/unfollow mutations without clobbering.
    func retryDeferredLoad() {
        guard loadState == .retryableFailure else { return }
        loadExplicitFollows()
        guard loadState == .loaded else { return }

        var mutated = false
        if !pendingUnfollows.isEmpty {
            let unfollows = pendingUnfollows
            pendingUnfollows.removeAll(keepingCapacity: false)
            let before = explicitFollows.count
            explicitFollows.removeAll { unfollows.contains($0.pubkeyHex) }
            if explicitFollows.count != before { mutated = true }
        }
        if !pendingFollows.isEmpty {
            let queued = pendingFollows.values.sorted { $0.followedAt < $1.followedAt }
            pendingFollows.removeAll(keepingCapacity: false)
            for entry in queued {
                if let index = explicitFollows.firstIndex(where: { $0.pubkeyHex == entry.pubkeyHex }) {
                    if let alias = entry.alias, explicitFollows[index].alias != alias {
                        explicitFollows[index].alias = alias
                        mutated = true
                    }
                    for gh in entry.sourceGeohashes ?? [] {
                        if explicitFollows[index].addSourceGeohash(gh) {
                            mutated = true
                        }
                    }
                } else if explicitFollows.count < Self.maxExplicitFollows {
                    explicitFollows.insert(entry, at: 0)
                    mutated = true
                }
            }
        }
        if mutated {
            saveExplicitFollows()
        }
        refreshMergedFollows()
    }

    /// Follow a Nostr author by 64-char hex pubkey or `npub1...`.
    /// When `sourceGeohash` is provided (e.g. from a Place Feed post or reply),
    /// it is persisted privately alongside the follow so Home Feed can also
    /// fetch that author's per-place posts from the place's geo relays.
    @discardableResult
    func follow(_ pubkeyOrNpub: String, alias: String? = nil, sourceGeohash: String? = nil) -> Bool {
        if loadState == .retryableFailure {
            retryDeferredLoad()
        }
        guard let hex = NostrProtocol.normalizePubkeyHex(pubkeyOrNpub) else {
            return false
        }
        let cleanAlias = alias?.trimmedOrNilIfEmpty
        let cleanGeohash = FollowedAuthor.normalizedGeohash(sourceGeohash)
        if let index = explicitFollows.firstIndex(where: { $0.pubkeyHex == hex }) {
            var changed = false
            if let cleanAlias, explicitFollows[index].alias != cleanAlias {
                explicitFollows[index].alias = cleanAlias
                changed = true
            }
            if explicitFollows[index].addSourceGeohash(cleanGeohash) {
                changed = true
            }
            if changed {
                switch loadState {
                case .loaded:
                    saveExplicitFollows()
                case .retryableFailure:
                    pendingFollows[hex] = explicitFollows[index]
                    pendingUnfollows.remove(hex)
                case .decodeFailure:
                    break
                }
                refreshMergedFollows()
            }
            return true
        }
        guard explicitFollows.count < Self.maxExplicitFollows else {
            return false
        }
        let entry = FollowedAuthor(
            pubkeyHex: hex,
            alias: cleanAlias,
            followedAt: Date(),
            sourceGeohashes: cleanGeohash.map { [$0] }
        )
        explicitFollows.insert(entry, at: 0)
        switch loadState {
        case .loaded:
            saveExplicitFollows()
        case .retryableFailure:
            pendingFollows[hex] = entry
            pendingUnfollows.remove(hex)
        case .decodeFailure:
            break
        }
        refreshMergedFollows()
        return true
    }

    /// Records a place geohash on an already-explicitly-followed author so
    /// older follows created before source-geohash tracking also pull updates
    /// from that place's geo relays.
    func recordSourceGeohash(_ geohash: String?, for pubkeyHex: String) {
        guard let cleanGeohash = FollowedAuthor.normalizedGeohash(geohash),
              let hex = NostrProtocol.normalizePubkeyHex(pubkeyHex),
              let index = explicitFollows.firstIndex(where: { $0.pubkeyHex == hex }) else {
            return
        }
        guard explicitFollows[index].addSourceGeohash(cleanGeohash) else { return }
        switch loadState {
        case .loaded:
            saveExplicitFollows()
        case .retryableFailure:
            pendingFollows[hex] = explicitFollows[index]
            pendingUnfollows.remove(hex)
        case .decodeFailure:
            break
        }
        refreshMergedFollows()
    }

    /// Remove an explicitly followed pubkey.
    func unfollow(_ pubkeyHex: String) {
        if loadState == .retryableFailure {
            retryDeferredLoad()
        }
        let normalized = NostrProtocol.normalizePubkeyHex(pubkeyHex) ?? pubkeyHex.lowercased()
        let before = explicitFollows.count
        explicitFollows.removeAll { $0.pubkeyHex == normalized }
        switch loadState {
        case .loaded:
            guard explicitFollows.count != before else { return }
            saveExplicitFollows()
            refreshMergedFollows()
        case .retryableFailure:
            pendingFollows.removeValue(forKey: normalized)
            pendingUnfollows.insert(normalized)
            refreshMergedFollows()
        case .decodeFailure:
            guard explicitFollows.count != before else { return }
            refreshMergedFollows()
        }
    }

    @discardableResult
    func toggleFollow(_ pubkeyHex: String, alias: String? = nil, sourceGeohash: String? = nil) -> Bool {
        let normalized = NostrProtocol.normalizePubkeyHex(pubkeyHex) ?? pubkeyHex.lowercased()
        if isExplicitlyFollowing(normalized) {
            unfollow(normalized)
            return false
        }
        return follow(normalized, alias: alias, sourceGeohash: sourceGeohash)
    }

    func isExplicitlyFollowing(_ pubkeyHex: String) -> Bool {
        _ = lookupRevision
        return explicitFollowByHex[pubkeyHex] != nil || explicitFollowByHex[pubkeyHex.lowercased()] != nil
    }

    /// True if followed explicitly OR via a favorited peer's exchanged Nostr pubkey.
    func isFollowing(_ pubkeyHex: String) -> Bool {
        _ = lookupRevision
        if explicitFollowByHex[pubkeyHex] != nil || favoriteFollowPubkeys.contains(pubkeyHex) {
            return true
        }
        let normalized = pubkeyHex.lowercased()
        return explicitFollowByHex[normalized] != nil || favoriteFollowPubkeys.contains(normalized)
    }

    func configureContactRoutesStore(_ store: NostrPeerRouteStore) {
        contactRoutesObservation?.cancel()
        contactRoutesProvider = { [weak store] in
            Array(store?.routes.values ?? [:].values)
        }
        contactRoutesObservation = ObservationToken.observe { [weak store] in
            _ = store?.routes
        } onChange: { [weak self] in
            self?.refreshMergedFollows()
        }
        refreshMergedFollows()
    }

    func localAlias(for pubkeyHex: String) -> String? {
        _ = lookupRevision
        return cachedLocalAliasByHex[pubkeyHex] ?? cachedLocalAliasByHex[pubkeyHex.lowercased()]
    }

    func refreshMergedFollows() {
        var explicitIndex: [String: FollowedAuthor] = [:]
        explicitIndex.reserveCapacity(explicitFollows.count)
        var aliases: [String: String] = [:]
        aliases.reserveCapacity(explicitFollows.count)

        var byGeohash: [String: [String]] = [:]
        var seenByGeohash: [String: Set<String>] = [:]
        for entry in explicitFollows {
            explicitIndex[entry.pubkeyHex] = entry
            if let alias = entry.alias?.trimmedOrNilIfEmpty {
                aliases[entry.pubkeyHex] = alias
            }
            for gh in entry.sourceGeohashes ?? [] {
                if seenByGeohash[gh, default: []].insert(entry.pubkeyHex).inserted {
                    byGeohash[gh, default: []].append(entry.pubkeyHex)
                }
            }
        }

        var favSet = Set<String>()
        for rel in favoritesProvider() where rel.isFavorite {
            if let raw = rel.peerNostrPublicKey,
               let hex = NostrProtocol.normalizePubkeyHex(raw) {
                favSet.insert(hex)
                if aliases[hex] == nil,
                   let nick = rel.peerNickname.trimmedOrNilIfEmpty,
                   nick != "Unknown" {
                    aliases[hex] = nick
                }
            }
        }
        for route in contactRoutesProvider() {
            if let hex = NostrProtocol.normalizePubkeyHex(route.nostrPubkeyHex) {
                favSet.insert(hex)
                if aliases[hex] == nil,
                   let nick = route.peerNickname.trimmedOrNilIfEmpty,
                   nick != "Unknown" {
                    aliases[hex] = nick
                }
            }
        }
        var seen = Set<String>()
        var merged: [String] = []
        // Prioritize mutual favorites / direct contact routes first so hitting
        // `maxExplicitFollows` never silently drops friends from Home Feed.
        for fav in favSet.sorted() {
            if seen.insert(fav).inserted {
                merged.append(fav)
            }
        }
        for entry in explicitFollows {
            if seen.insert(entry.pubkeyHex).inserted {
                merged.append(entry.pubkeyHex)
            }
        }
        let maxMergedFollows = max(Self.maxExplicitFollows, favSet.count)
        if merged.count > maxMergedFollows {
            merged = Array(merged.prefix(maxMergedFollows))
        }

        let aliasesChanged = cachedLocalAliasByHex != aliases
        let explicitChanged = explicitFollowByHex != explicitIndex
        let favsChanged = favoriteFollowPubkeys != favSet
        let mergedChanged = allFollowedPubkeys != merged
        let geoChanged = followedPubkeysByGeohash != byGeohash
        explicitFollowByHex = explicitIndex
        cachedLocalAliasByHex = aliases
        if favsChanged {
            favoriteFollowPubkeys = favSet
        }
        if mergedChanged {
            allFollowedPubkeys = merged
        }
        if geoChanged {
            followedPubkeysByGeohash = byGeohash
        }
        if aliasesChanged || explicitChanged || favsChanged || mergedChanged || geoChanged {
            lookupRevision &+= 1
        }
    }

    /// Clears explicitly followed authors on identity replacement while keeping
    /// merged follows synchronized with the restored identity's favorites.
    func clearExplicitFollows() {
        resetExplicitStorage()
        refreshMergedFollows()
    }

    /// Panic-wipe hook: erase all explicitly followed pubkeys from memory and Keychain.
    func resetForPanic() {
        resetExplicitStorage()
        explicitFollowByHex.removeAll(keepingCapacity: false)
        cachedLocalAliasByHex.removeAll(keepingCapacity: false)
        favoriteFollowPubkeys.removeAll(keepingCapacity: false)
        allFollowedPubkeys.removeAll(keepingCapacity: false)
        followedPubkeysByGeohash.removeAll(keepingCapacity: false)
        lookupRevision &+= 1
    }

    private func resetExplicitStorage() {
        loadState = .loaded
        pendingFollows.removeAll(keepingCapacity: false)
        pendingUnfollows.removeAll(keepingCapacity: false)
        explicitFollows.removeAll(keepingCapacity: false)
        keychain.delete(key: Self.storageKey, service: Self.keychainService)
    }

    // MARK: - Persistence

    private func loadExplicitFollows() {
        let data: Data
        switch keychain.loadWithResult(key: Self.storageKey, service: Self.keychainService) {
        case .success(let loadedData):
            data = loadedData
        case .itemNotFound:
            loadState = .loaded
            return
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            loadState = .retryableFailure
            SecureLogger.warning("NostrFollowsStore: keychain read unavailable at launch; deferring writes to prevent overwrite", category: .security)
            return
        }
        do {
            let decoded = try JSONDecoder().decode([FollowedAuthor].self, from: data)
            var seen = Set<String>()
            explicitFollows = decoded.compactMap { entry in
                guard let hex = NostrProtocol.normalizePubkeyHex(entry.pubkeyHex),
                      seen.insert(hex).inserted else {
                    return nil
                }
                return FollowedAuthor(
                    pubkeyHex: hex,
                    alias: entry.alias?.trimmedOrNilIfEmpty,
                    followedAt: entry.followedAt,
                    sourceGeohashes: entry.sourceGeohashes
                )
            }
            loadState = .loaded
        } catch {
            loadState = .decodeFailure
            pendingFollows.removeAll(keepingCapacity: false)
            pendingUnfollows.removeAll(keepingCapacity: false)
            SecureLogger.error("NostrFollowsStore: failed to decode follows; blocking writes to prevent overwrite: \(error)", category: .nostr)
        }
    }

    private func saveExplicitFollows() {
        guard loadState == .loaded else {
            SecureLogger.warning("NostrFollowsStore: skipping keychain save while stored follows are unavailable", category: .security)
            return
        }
        do {
            let data = try JSONEncoder().encode(explicitFollows)
            keychain.save(
                key: Self.storageKey,
                data: data,
                service: Self.keychainService,
                accessible: nil
            )
        } catch {
            SecureLogger.error("NostrFollowsStore: failed to encode follows: \(error)", category: .nostr)
        }
    }
}
