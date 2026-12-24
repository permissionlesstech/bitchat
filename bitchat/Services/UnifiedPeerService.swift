//
//  UnifiedPeerService.swift
//  bitchat
//
//  Unified peer state management combining mesh connectivity and favorites
//  This is free and unencumbered software released into the public domain.
//

import BitLogger
import BitFoundation
import Foundation
import Combine
import Observation
import SwiftUI

/// Single source of truth for peer state, combining mesh connectivity and favorites
@Observable
@MainActor
final class UnifiedPeerService: TransportPeerEventsDelegate {
    
    // MARK: - Observable Properties
    
    private(set) var peers: [BitchatPeer] = [] {
        didSet { peersRevision &+= 1 }
    }
    /// Monotonic counter bumped on every `peers` rebuild so observers still
    /// refresh when peer metadata (nickname, connectivity, favorite, petname)
    /// changes while `BitchatPeer.==` (peerID-only) compares equal.
    private(set) var peersRevision: UInt64 = 0
    private(set) var connectedPeerIDs: Set<PeerID> = []
    private(set) var favorites: [BitchatPeer] = []
    
    // MARK: - Private Properties
    
    @ObservationIgnored private var peerIndex: [PeerID: BitchatPeer] = [:]
    @ObservationIgnored private var fingerprintCache: [PeerID: String] = [:]
    @ObservationIgnored private var noiseKeyFingerprintCache: [Data: String] = [:]
    @MainActor
    struct VerifiedNostrBindingSnapshot {
        static let empty = VerifiedNostrBindingSnapshot(byFingerprint: [:], byShortPeerID: [:])

        let byFingerprint: [String: [String]]
        let byShortPeerID: [PeerID: [String]]

        func pubkeys(for peerID: PeerID?, fingerprint: String?) -> [String] {
            if let fingerprint {
                return byFingerprint[fingerprint] ?? []
            }
            guard let peerID, peerID.prefix == .empty || peerID.prefix == .noise else {
                return []
            }
            if peerID.isNoiseKeyHex,
               let noiseKey = peerID.noiseKey,
               noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                return byFingerprint[noiseKey.sha256Fingerprint()] ?? []
            }
            return byShortPeerID[peerID.toShort()] ?? []
        }
    }

    @ObservationIgnored private let meshService: Transport
    @ObservationIgnored private let identityManager: SecureIdentityStateManagerProtocol
    @ObservationIgnored weak var messageRouter: MessageRouter?
    @ObservationIgnored var additionalVerifiedNostrPubkeys: ((PeerID, String?) -> [String])?
    @ObservationIgnored var verifiedNostrBindingSnapshotProvider: (() -> VerifiedNostrBindingSnapshot)?
    @ObservationIgnored private let favoritesService: FavoritesPersistenceService
    @ObservationIgnored private weak var nostrPeerRouteStore: NostrPeerRouteStore?
    @ObservationIgnored private var routeObservation: ObservationToken?
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    
    // MARK: - Initialization
    
    init(
        meshService: Transport,
        identityManager: SecureIdentityStateManagerProtocol,
        favoritesService: FavoritesPersistenceService = .shared
    ) {
        self.meshService = meshService
        self.identityManager = identityManager
        self.favoritesService = favoritesService
        
        // Subscribe to changes from both services
        setupSubscriptions()
        
        // Perform initial update
        Task { @MainActor in
            updatePeers()
        }
    }
    
    // MARK: - Setup
    
    private func setupSubscriptions() {
        // Subscribe to mesh peer updates via delegate (preferred over publishers)
        meshService.peerEventsDelegate = self
        
        // Also listen for favorite change notifications
        NotificationCenter.default.publisher(for: .favoriteStatusChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updatePeers()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: SecureIdentityStateManager.blockedUsersDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updatePeers()
            }
            .store(in: &cancellables)

        favoritesService.deferredRelationshipCleared
            .sink { [weak self] relationship in
                self?.handleDeferredRelationshipCleared(relationship)
            }
            .store(in: &cancellables)
    }

    func configureNostrPeerRouteStore(_ store: NostrPeerRouteStore) {
        routeObservation?.cancel()
        nostrPeerRouteStore = store
        routeObservation = ObservationToken.observe { [weak store] in
            _ = store?.routes
        } onChange: { [weak self] in
            self?.updatePeers()
        }
        updatePeers()
    }

    // TransportPeerEventsDelegate
    func didUpdatePeerSnapshots(_: [TransportPeerSnapshot]) {
        updatePeers()
    }

    /// Panic-wipe hook: synchronously clears all in-memory peer rosters and
    /// cached SHA-256 fingerprints so pre-wipe peer metadata does not linger
    /// in RAM after panic completion.
    func resetForPanic() {
        peers = []
        connectedPeerIDs = []
        favorites = []
        peerIndex.removeAll(keepingCapacity: false)
        fingerprintCache.removeAll(keepingCapacity: false)
        noiseKeyFingerprintCache.removeAll(keepingCapacity: false)
    }

    func cachedFingerprint(forNoiseKey noiseKey: Data) -> String {
        if let cached = noiseKeyFingerprintCache[noiseKey] {
            return cached
        }
        let fp = noiseKey.sha256Fingerprint()
        if noiseKeyFingerprintCache.count >= 1024 {
            noiseKeyFingerprintCache.removeAll(keepingCapacity: true)
        }
        noiseKeyFingerprintCache[noiseKey] = fp
        return fp
    }
    
    // MARK: - Core Update Logic
    
    private func updatePeers() {
        let meshPeers = meshService.currentPeerSnapshots()
        // If we have no direct links at all, peers should not be marked reachable
        // "Reachable" means mesh-attached via at least one live link.
        let hasAnyConnected = meshPeers.contains { $0.isConnected }
        let favorites = favoritesService.favorites
        let contactRoutes = nostrPeerRouteStore?.routes ?? [:]
        let blockedNostrPubkeys = identityManager.getBlockedNostrPubkeys()
        let verifiedNostrBindings: VerifiedNostrBindingSnapshot? = blockedNostrPubkeys.isEmpty
            ? .empty
            : verifiedNostrBindingSnapshotProvider?()
        
        let now = Date()
        var enrichedPeers: [BitchatPeer] = []
        enrichedPeers.reserveCapacity(meshPeers.count + favorites.count + contactRoutes.count)
        var connected: Set<PeerID> = []
        var addedPeerIDs: Set<PeerID> = []
        var addedNoiseKeys: Set<Data> = []

        // Phase 1: Add all mesh peers (connected and reachable)
        for peerInfo in meshPeers {
            let peerID = peerInfo.peerID
            guard peerID != meshService.myPeerID else { continue }  // Never add self

            // Memoized SHA-256 fingerprint per Noise key so frequent mesh
            // snapshots don't re-hash unchanged 32-byte keys. Ignore short/non-32B
            // placeholder keys (matching `getFingerprint(for:)`) so they never poison
            // `fingerprintCache` ahead of `meshService.getFingerprint(for:)`.
            let validNoiseKey = peerInfo.noisePublicKey.flatMap {
                $0.count == FavoritesPersistenceService.expectedNoiseKeyLength ? $0 : nil
            }
            let fingerprint = validNoiseKey.map { cachedFingerprint(forNoiseKey: $0) }
                ?? meshService.getFingerprint(for: peerID)
            let peer = buildPeerFromMesh(
                peerInfo: peerInfo,
                fingerprint: fingerprint,
                now: now,
                favorites: favorites,
                contactRoutes: contactRoutes,
                blockedNostrPubkeys: blockedNostrPubkeys,
                verifiedNostrBindings: verifiedNostrBindings,
                meshAttached: hasAnyConnected
            )

            // Update fingerprint cache only for verified 32-byte Noise keys.
            if validNoiseKey != nil, let fingerprint {
                fingerprintCache[peerID] = fingerprint
            }

            // Only record a mesh entry in `addedNoiseKeys` / `enrichedPeers`
            // when it survives the roster visibility filter so a stale
            // unreachable mesh snapshot neither suppresses nor duplicates an
            // offline favorite or direct Nostr route row.
            let survivesPhase5 = peer.isConnected || peer.isReachable || peer.isMutualFavorite || peer.hasDirectNostrRoute
            guard survivesPhase5 else { continue }

            enrichedPeers.append(peer)
            if peer.isConnected { connected.insert(peerID) }
            addedPeerIDs.insert(peerID)
            if let publicKey = validNoiseKey, fingerprint != nil {
                addedNoiseKeys.insert(publicKey)
            }
        }

        // Phase 2: Add offline contacts from friend invites / legacy favorites.
        // Mesh rows use the short 16-hex peer ID while contacts are keyed by
        // the full 32-byte noise key, so dedup must compare noise keys — a
        // PeerID comparison between the two forms can never match.
        for (favoriteKey, favorite) in favorites where favorite.isFavorite {
            if addedNoiseKeys.contains(favoriteKey) { continue }

            let peerID = PeerID(hexData: favoriteKey)
            if addedPeerIDs.contains(peerID) { continue }

            let fingerprint = cachedFingerprint(forNoiseKey: favoriteKey)
            let contactRoute = contactRoutes[favoriteKey]
            guard !isContactBlocked(
                peerID: peerID,
                fingerprint: fingerprint,
                favorite: favorite,
                contactRoute: contactRoute,
                blockedNostrPubkeys: blockedNostrPubkeys,
                verifiedNostrBindings: verifiedNostrBindings
            ) else { continue }

            let peer = buildPeerFromFavorite(
                favorite: favorite,
                contactRoute: contactRoute,
                peerID: peerID,
                fingerprint: fingerprint
            )
            enrichedPeers.append(peer)
            addedPeerIDs.insert(peerID)
            addedNoiseKeys.insert(favoriteKey)

            // Update fingerprint cache
            fingerprintCache[peerID] = fingerprint
        }

        // Phase 2b: Add offline contacts learned from mutual 1:1 DM Nostr
        // route exchanges (no star/favorite required).
        for (noiseKey, route) in contactRoutes {
            if addedNoiseKeys.contains(noiseKey) { continue }
            let peerID = PeerID(hexData: noiseKey)
            if addedPeerIDs.contains(peerID) { continue }

            let fingerprint = cachedFingerprint(forNoiseKey: noiseKey)
            guard !isContactBlocked(
                peerID: peerID,
                fingerprint: fingerprint,
                favorite: favorites[noiseKey],
                contactRoute: route,
                blockedNostrPubkeys: blockedNostrPubkeys,
                verifiedNostrBindings: verifiedNostrBindings
            ) else { continue }
            let peer = buildPeerFromContactRoute(route: route, peerID: peerID, fingerprint: fingerprint)
            enrichedPeers.append(peer)
            addedPeerIDs.insert(peerID)
            addedNoiseKeys.insert(noiseKey)
            fingerprintCache[peerID] = fingerprint
        }
        
        // Phase 3: Sort peers
        enrichedPeers.sort { lhs, rhs in
            // Connectivity rank: connected > reachable > nostrAvailable > offline
            func rank(_ p: BitchatPeer) -> Int {
                switch p.connectionState {
                case .bluetoothConnected: return 3
                case .meshReachable: return 2
                case .nostrAvailable: return 1
                case .offline: return 0
                }
            }
            let lr = rank(lhs), rr = rank(rhs)
            if lr != rr { return lr > rr }
            // Finally alphabetical
            return lhs.displayName < rhs.displayName
        }
        
        // Phase 4: Build subsets and indices
        var favoritesList: [BitchatPeer] = []
        var newIndex: [PeerID: BitchatPeer] = [:]
        newIndex.reserveCapacity(enrichedPeers.count)
        
        for peer in enrichedPeers {
            newIndex[peer.peerID] = peer
            
            if peer.isFavorite {
                favoritesList.append(peer)
            }
        }
        
        // Phase 5: Keep live mesh peers and offline contacts with a Nostr route.
        let filtered = enrichedPeers.filter { p in
            p.isConnected || p.isReachable || p.isMutualFavorite || p.hasDirectNostrRoute
        }
        self.peerIndex = newIndex
        if !Self.peersVisuallyEqual(self.peers, filtered) {
            self.peers = filtered
        }
        if self.connectedPeerIDs != connected {
            self.connectedPeerIDs = connected
        }
        if !Self.peersVisuallyEqual(self.favorites, favoritesList) {
            self.favorites = favoritesList
        }
        
        // Log summary (commented out to reduce noise)
        // let connectedCount = connected.count
        // let offlineCount = enrichedPeers.count - connectedCount
        // Peer update: \(enrichedPeers.count) total (\(connectedCount) connected, \(offlineCount) offline)
    }

    /// Full visual/state equality for `[BitchatPeer]` (`BitchatPeer.==` only compares `peerID`).
    private static func peersVisuallyEqual(_ lhs: [BitchatPeer], _ rhs: [BitchatPeer]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if a.peerID != b.peerID ||
                a.nickname != b.nickname ||
                a.localPetname != b.localPetname ||
                a.isConnected != b.isConnected ||
                a.isReachable != b.isReachable ||
                a.isFavorite != b.isFavorite ||
                a.isMutualFavorite != b.isMutualFavorite ||
                a.theyFavoritedUs != b.theyFavoritedUs ||
                a.hasDirectNostrRoute != b.hasDirectNostrRoute ||
                a.reachableNostrPublicKey != b.reachableNostrPublicKey ||
                a.noisePublicKey != b.noisePublicKey {
                return false
            }
        }
        return true
    }
    
    // MARK: - Peer Building Helpers
    
    private func buildPeerFromMesh(
        peerInfo: TransportPeerSnapshot,
        fingerprint: String?,
        now: Date,
        favorites: [Data: FavoritesPersistenceService.FavoriteRelationship],
        contactRoutes: [Data: NostrPeerRouteStore.Route],
        blockedNostrPubkeys: Set<String>,
        verifiedNostrBindings: VerifiedNostrBindingSnapshot?,
        meshAttached: Bool
    ) -> BitchatPeer {
        let validNoiseKey = peerInfo.noisePublicKey.flatMap {
            $0.count == FavoritesPersistenceService.expectedNoiseKeyLength ? $0 : nil
        }
        let favoriteStatus = validNoiseKey.flatMap { favorites[$0] }
        let route = validNoiseKey.flatMap { contactRoutes[$0] }
        let contactBlocked = isContactBlocked(
            peerID: peerInfo.peerID,
            fingerprint: fingerprint,
            favorite: favoriteStatus,
            contactRoute: route,
            blockedNostrPubkeys: blockedNostrPubkeys,
            verifiedNostrBindings: verifiedNostrBindings
        )

        // Determine reachability based on lastSeen and identity trust
        let isVerified = fingerprint.map { identityManager.isVerified(fingerprint: $0) } ?? false
        let isContact = !contactBlocked && (favoriteStatus?.isFavorite == true || route != nil)
        let retention: TimeInterval = (isVerified || isContact) ? TransportConfig.bleReachabilityRetentionVerifiedSeconds : TransportConfig.bleReachabilityRetentionUnverifiedSeconds
        // A peer is reachable if we recently saw them AND we are attached to the mesh
        let withinRetention = now.timeIntervalSince(peerInfo.lastSeen) <= retention
        let isReachable = peerInfo.isConnected ? true : (withinRetention && meshAttached)

        var peer = BitchatPeer(
            peerID: peerInfo.peerID,
            noisePublicKey: peerInfo.noisePublicKey ?? Data(),
            nickname: peerInfo.nickname,
            lastSeen: peerInfo.lastSeen,
            isConnected: peerInfo.isConnected,
            isReachable: isReachable,
            localPetname: localPetname(forFingerprint: fingerprint)
        )

        if !contactBlocked {
            if let favoriteStatus {
                peer.favoriteStatus = favoriteStatus
                peer.nostrPublicKey = favoriteStatus.peerNostrPublicKey
            }
            if let route {
                peer.nostrPublicKey = peer.nostrPublicKey ?? route.nostrPubkeyHex
                peer.hasDirectNostrRoute = true
            }
        }

        return peer
    }
    
    private func buildPeerFromFavorite(
        favorite: FavoritesPersistenceService.FavoriteRelationship,
        contactRoute: NostrPeerRouteStore.Route?,
        peerID: PeerID,
        fingerprint: String
    ) -> BitchatPeer {
        var peer = BitchatPeer(
            peerID: peerID,
            noisePublicKey: favorite.peerNoisePublicKey,
            nickname: favorite.peerNickname,
            lastSeen: favorite.lastUpdated,
            isConnected: false,
            isReachable: false,
            localPetname: localPetname(forFingerprint: fingerprint)
        )
        
        peer.favoriteStatus = favorite
        peer.nostrPublicKey = favorite.peerNostrPublicKey ?? contactRoute?.nostrPubkeyHex
        peer.hasDirectNostrRoute = contactRoute != nil || (favorite.isMutual && favorite.hasValidNostrPublicKey)
        
        return peer
    }

    private func buildPeerFromContactRoute(
        route: NostrPeerRouteStore.Route,
        peerID: PeerID,
        fingerprint: String
    ) -> BitchatPeer {
        var peer = BitchatPeer(
            peerID: peerID,
            noisePublicKey: route.peerNoisePublicKey,
            nickname: route.peerNickname,
            lastSeen: route.updatedAt,
            isConnected: false,
            isReachable: false,
            localPetname: localPetname(forFingerprint: fingerprint)
        )
        peer.nostrPublicKey = route.nostrPubkeyHex
        peer.hasDirectNostrRoute = true
        return peer
    }
    
    /// Rebuild peer rows after a social-identity write (local alias, etc.) so
    /// display names update without waiting for a mesh event.
    func refreshPeers() {
        updatePeers()
    }

    private func localPetname(forFingerprint fingerprint: String?) -> String? {
        guard let fingerprint,
              let petname = identityManager.getSocialIdentity(for: fingerprint)?.localPetname,
              !petname.isEmpty else {
            return nil
        }
        return petname
    }

    // MARK: - Public Methods
    
    /// Get peer by ID
    func getPeer(by peerID: PeerID) -> BitchatPeer? {
        return peerIndex[peerID]
    }
    
    /// Get peer ID for nickname.
    ///
    /// An unsuffixed name is accepted only when it identifies exactly one peer.
    /// Colliding nicknames must be disambiguated with the people-list `#xxxx`
    /// suffix (first four hex characters of the peer ID).
    func getPeerID(for nickname: String) -> PeerID? {
        guard let id = NicknameLookup.uniquePeerIDString(
            for: nickname,
            peers: peers.map { peer in
                (id: peer.peerID.id, nickname: peer.nickname, displayName: peer.displayName)
            }
        ) else {
            return nil
        }
        return peers.first(where: { $0.peerID.id == id })?.peerID
    }
    
    private func isFingerprintBlocked(_ fingerprint: String) -> Bool {
        identityManager.isBlocked(fingerprint: fingerprint)
            || identityManager.getSocialIdentity(for: fingerprint)?.isBlocked == true
    }

    private static func isNostrBlocked(_ rawPubkey: String?, in blockedNostrPubkeys: Set<String>) -> Bool {
        guard let hex = FavoritesPersistenceService.nostrPubkeyHex(from: rawPubkey) else {
            return false
        }
        return blockedNostrPubkeys.contains(hex)
    }

    private func isContactBlocked(
        peerID: PeerID? = nil,
        fingerprint: String?,
        favorite: FavoritesPersistenceService.FavoriteRelationship?,
        contactRoute: NostrPeerRouteStore.Route?,
        blockedNostrPubkeys: Set<String>,
        verifiedNostrBindings: VerifiedNostrBindingSnapshot?
    ) -> Bool {
        if let fingerprint, isFingerprintBlocked(fingerprint) {
            return true
        }
        guard !blockedNostrPubkeys.isEmpty else {
            return false
        }
        if Self.isNostrBlocked(favorite?.peerNostrPublicKey, in: blockedNostrPubkeys) {
            return true
        }
        if Self.isNostrBlocked(contactRoute?.nostrPubkeyHex, in: blockedNostrPubkeys) {
            return true
        }
        let groupPubkeys: [String]
        if let verifiedNostrBindings {
            groupPubkeys = verifiedNostrBindings.pubkeys(for: peerID, fingerprint: fingerprint)
        } else if let peerID {
            groupPubkeys = additionalVerifiedNostrPubkeys?(peerID, fingerprint) ?? []
        } else {
            groupPubkeys = []
        }
        if groupPubkeys.contains(where: { Self.isNostrBlocked($0, in: blockedNostrPubkeys) }) {
            return true
        }
        return false
    }

    /// Check if peer is blocked
    func isBlocked(_ peerID: PeerID) -> Bool {
        if let fingerprint = getFingerprint(for: peerID) {
            return isFingerprintBlocked(fingerprint)
        }

        if (peerID.prefix == .empty || peerID.prefix == .noise),
           peerID.isNoiseKeyHex,
           let noiseKey = peerID.noiseKey,
           noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return isFingerprintBlocked(cachedFingerprint(forNoiseKey: noiseKey))
        }

        if peerID.prefix == .empty, peerID.isShort {
            if identityManager.getCryptoIdentitiesByPeerIDPrefix(peerID)
                .contains(where: { isFingerprintBlocked($0.fingerprint) }) {
                return true
            }
            if let route = nostrPeerRouteStore?.route(forPeerID: peerID),
               isFingerprintBlocked(cachedFingerprint(forNoiseKey: route.peerNoisePublicKey)) {
                return true
            }
            if let favorite = favoritesService.getFavoriteStatus(forPeerID: peerID),
               favorite.peerNoisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
               isFingerprintBlocked(cachedFingerprint(forNoiseKey: favorite.peerNoisePublicKey)) {
                return true
            }
        }

        return false
    }

    /// Block or unblock a mesh peer by its stable Noise identity.
    ///
    /// The block is keyed by the peer's fingerprint, resolved from `peerID`
    /// (cache / mesh session / known-peer Noise key). This works even when the
    /// peer is offline — including offline favorites — so the exact tapped peer
    /// is (un)blocked unambiguously instead of being re-resolved by a
    /// display-name string that two peers could share.
    /// - Returns: the resolved fingerprint, or `nil` if the identity is unknown.
    @discardableResult
    func setBlocked(_ peerID: PeerID, blocked: Bool) -> String? {
        guard let fingerprint = resolveFingerprintForBlockAction(for: peerID) else {
            SecureLogger.warning(
                "⚠️ Cannot \(blocked ? "block" : "unblock") - unknown identity for peer: \(peerID)",
                category: .session
            )
            return nil
        }
        let matchingFavorite = resolveFavoriteRelationship(for: peerID, fingerprint: fingerprint)
        let matchingRoute = nostrPeerRouteStore?.route(forFingerprint: fingerprint)
        let verifiedPeer = getPeer(by: peerID).flatMap { peer in
            peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength
                && cachedFingerprint(forNoiseKey: peer.noisePublicKey) == fingerprint
                ? peer
                : nil
        }
        let noiseKeyToClear = matchingFavorite?.peerNoisePublicKey
            ?? fallbackNoiseKey(for: peerID, fingerprint: fingerprint, verifiedPeer: verifiedPeer)
        let resolvedNickname = [
            matchingFavorite?.peerNickname,
            matchingRoute?.peerNickname,
            verifiedPeer?.nickname
        ].compactMap { candidate -> String? in
            guard let trimmed = candidate?.trimmedOrNilIfEmpty, trimmed != "Unknown" else {
                return nil
            }
            return trimmed
        }.first

        let blockedNostrBefore = blocked ? nil : identityManager.getBlockedNostrPubkeys()
        identityManager.setBlocked(fingerprint, isBlocked: blocked)
        let didClearAssociatedNostrOnSetBlocked = !blocked
            && blockedNostrBefore != nil
            && identityManager.getBlockedNostrPubkeys() != blockedNostrBefore

        // Keep favorites and Nostr blocks aligned with Noise identity blocks.
        // Never send a network [UNFAVORITED] signal on block (no liveness leak).
        // Record the fingerprint->Nostr link and durable lookup metadata in
        // `identityManager` before removing the favorite so unblocking a
        // previously favorited peer still resolves its nickname and clears
        // every linked Nostr block cleanly.
        if blocked {
            persistDurableBlockLookup(
                fingerprint: fingerprint,
                noiseKey: noiseKeyToClear,
                nickname: resolvedNickname
            )
        }

        var candidateNostrKeys: [String?] = [
            matchingFavorite?.peerNostrPublicKey,
            matchingRoute?.nostrPubkeyHex,
            verifiedPeer?.nostrPublicKey
        ]
        if let groupPubkeys = additionalVerifiedNostrPubkeys?(peerID, fingerprint) {
            candidateNostrKeys.append(contentsOf: groupPubkeys.map(Optional.some))
        }
        var associatedNostrHexes: [String] = []
        for candidate in candidateNostrKeys {
            if let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: candidate),
               !associatedNostrHexes.contains(nostrHex) {
                associatedNostrHexes.append(nostrHex)
            }
        }
        for nostrHex in associatedNostrHexes {
            if blocked {
                identityManager.setAssociatedNostrBlock(forFingerprint: fingerprint, nostrPubkeyHex: nostrHex)
            } else {
                identityManager.setNostrBlocked(nostrHex, isBlocked: false)
            }
        }
        if didClearAssociatedNostrOnSetBlocked {
            NotificationCenter.default.post(
                name: SecureIdentityStateManager.blockedUsersDidChangeNotification,
                object: nil
            )
        }

        if blocked {
            if let noiseKeyToClear {
                favoritesService.clearFavoriteRelationship(peerNoisePublicKey: noiseKeyToClear)
                messageRouter?.cancelPendingFavoriteNotification(for: PeerID(hexData: noiseKeyToClear))
                messageRouter?.cancelPendingFavoriteNotification(for: PeerID(publicKey: noiseKeyToClear))
            }
            messageRouter?.cancelPendingFavoriteNotification(for: peerID)
            // Purge while the fingerprint↔peerID mapping is still known: the
            // archived-echo seed filter can't resolve offline strangers, so
            // scrub their carried messages now rather than at relaunch.
            (meshService as? MeshPublicArchiving)?.purgeArchivedPublicMessages(from: peerID)
        }
        updatePeers()
        return fingerprint
    }

    private func handleDeferredRelationshipCleared(_ relationship: FavoritesPersistenceService.FavoriteRelationship) {
        let noiseKey = relationship.peerNoisePublicKey
        guard noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength else { return }
        let fingerprint = cachedFingerprint(forNoiseKey: noiseKey)
        guard identityManager.isBlocked(fingerprint: fingerprint) else { return }

        persistDurableBlockLookup(
            fingerprint: fingerprint,
            noiseKey: noiseKey,
            nickname: relationship.peerNickname
        )

        if let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: relationship.peerNostrPublicKey) {
            let blockedNostrBefore = identityManager.getBlockedNostrPubkeys()
            identityManager.setAssociatedNostrBlock(forFingerprint: fingerprint, nostrPubkeyHex: nostrHex)
            if identityManager.getBlockedNostrPubkeys() != blockedNostrBefore {
                NotificationCenter.default.post(
                    name: SecureIdentityStateManager.blockedUsersDidChangeNotification,
                    object: nil
                )
            }
        }
    }

    private func persistDurableBlockLookup(
        fingerprint: String,
        noiseKey: Data?,
        nickname: String?
    ) {
        if let noiseKey,
           noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
           cachedFingerprint(forNoiseKey: noiseKey) == fingerprint {
            let shortPeerID = PeerID(publicKey: noiseKey)
            if !identityManager.getCryptoIdentitiesByPeerIDPrefix(shortPeerID).contains(where: { $0.fingerprint == fingerprint }) {
                identityManager.upsertCryptographicIdentity(
                    fingerprint: fingerprint,
                    noisePublicKey: noiseKey,
                    signingPublicKey: nil,
                    claimedNickname: nil
                )
            }
        }
        if let validNickname = nickname?.trimmedOrNilIfEmpty,
           validNickname != "Unknown",
           var social = identityManager.getSocialIdentity(for: fingerprint),
           social.claimedNickname.trimmedOrNilIfEmpty == nil || social.claimedNickname == "Unknown" {
            social.claimedNickname = validNickname
            identityManager.updateSocialIdentity(social)
        }
    }

    private func fallbackNoiseKey(
        for peerID: PeerID,
        fingerprint: String,
        verifiedPeer: BitchatPeer?
    ) -> Data? {
        if let noiseKey = peerID.noiseKey,
           noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
           cachedFingerprint(forNoiseKey: noiseKey) == fingerprint {
            return noiseKey
        }
        if let verifiedPeer {
            return verifiedPeer.noisePublicKey
        }
        if let route = nostrPeerRouteStore?.route(forFingerprint: fingerprint),
           route.peerNoisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
           cachedFingerprint(forNoiseKey: route.peerNoisePublicKey) == fingerprint {
            return route.peerNoisePublicKey
        }
        return identityManager.getCryptoIdentitiesByPeerIDPrefix(peerID).first { identity in
            identity.fingerprint == fingerprint
                && identity.publicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength
                && cachedFingerprint(forNoiseKey: identity.publicKey) == fingerprint
        }?.publicKey
    }

    private func resolveFavoriteRelationship(
        for peerID: PeerID,
        fingerprint: String
    ) -> FavoritesPersistenceService.FavoriteRelationship? {
        if let noiseKey = peerID.noiseKey,
           let rel = favoritesService.getFavoriteStatus(for: noiseKey) {
            return rel
        }
        if let peer = getPeer(by: peerID),
           peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
           let rel = favoritesService.getFavoriteStatus(for: peer.noisePublicKey) {
            return rel
        }
        if let rel = favoritesService.getFavoriteStatus(forPeerID: peerID) {
            return rel
        }
        return favoritesService.favorite(forFingerprint: fingerprint)?.relationship
    }

    /// Toggle favorite status. Returns `true` when the favorite state changed.
    @discardableResult
    func toggleFavorite(_ peerID: PeerID) -> Bool {
        guard let peer = getPeer(by: peerID) else {
            SecureLogger.warning("⚠️ Cannot toggle favorite - peer not found: \(peerID)", category: .session)
            return false
        }
        guard peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength else {
            SecureLogger.warning("⚠️ Cannot toggle favorite - missing valid Noise key for peer: \(peerID)", category: .security)
            return false
        }
        
        let wasFavorite = peer.isFavorite
        
        // Get the actual nickname for logging and saving
        var actualNickname = peer.nickname
        
        // Debug logging to understand the issue
        SecureLogger.debug("🔍 Toggle favorite - peer.nickname: '\(peer.nickname)', peer.displayName: '\(peer.displayName)', peerID: \(peerID)", category: .session)
        
        if actualNickname.isEmpty {
            // Try to get from mesh service's current peer list
            if let meshPeerNickname = meshService.peerNickname(peerID: peerID) {
                actualNickname = meshPeerNickname
                SecureLogger.debug("🔍 Got nickname from mesh service: '\(actualNickname)'", category: .session)
            }
        }
        
        // Use displayName as fallback (which shows ID prefix if nickname is empty)
        let finalNickname = actualNickname.isEmpty ? peer.displayName : actualNickname
        
        if wasFavorite {
            // Send [UNFAVORITED] BEFORE removing so NostrTransport can still
            // resolve the peer's npub (even for one-sided favorites).
            if let router = messageRouter {
                router.sendFavoriteNotification(to: peerID, isFavorite: false)
            } else {
                meshService.sendFavoriteNotification(to: peerID, isFavorite: false)
            }
            favoritesService.removeFavorite(peerNoisePublicKey: peer.noisePublicKey)
        } else {
            guard favoritesService.addFavorite(
                peerNoisePublicKey: peer.noisePublicKey,
                peerNostrPublicKey: peer.nostrPublicKey,
                peerNickname: finalNickname
            ) else {
                return false
            }
            if let router = messageRouter {
                router.sendFavoriteNotification(to: peerID, isFavorite: true)
            } else {
                meshService.sendFavoriteNotification(to: peerID, isFavorite: true)
            }
        }
        
        // Log the final nickname being saved
        SecureLogger.debug("⭐️ Toggled favorite for '\(finalNickname)' (peerID: \(peerID), was: \(wasFavorite), now: \(!wasFavorite))", category: .session)
        
        // Force update of peers to reflect the change
        updatePeers()
        return true
    }
    
    func getFingerprint(for peerID: PeerID) -> String? {
        // Check cache first
        if let cached = fingerprintCache[peerID] {
            return cached
        }
        
        // Try to get from mesh service
        if let fingerprint = meshService.getFingerprint(for: peerID) {
            fingerprintCache[peerID] = fingerprint
            return fingerprint
        }
        
        // Try to get from peer's public key
        if let peer = getPeer(by: peerID),
           peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            let fingerprint = peer.noisePublicKey.sha256Fingerprint()
            fingerprintCache[peerID] = fingerprint
            return fingerprint
        }
        
        return nil
    }

    private func resolveFingerprintForBlockAction(for peerID: PeerID) -> String? {
        if let fingerprint = getFingerprint(for: peerID) {
            return fingerprint
        }
        if let noiseKey = peerID.noiseKey,
           noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return cachedFingerprint(forNoiseKey: noiseKey)
        }
        if peerID.isShort {
            let matches = identityManager.getCryptoIdentitiesByPeerIDPrefix(peerID)
            if matches.count == 1 {
                return matches.first?.fingerprint
            }
        }
        return nil
    }
    
    // MARK: - Compatibility Methods (for easy migration)

    var blockedUsers: Set<String> {
        Set(peers.compactMap { peer in
            isBlocked(peer.peerID) ? getFingerprint(for: peer.peerID) : nil
        })
    }
}
