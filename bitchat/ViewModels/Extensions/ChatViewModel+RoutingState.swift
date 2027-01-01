//
// ChatViewModel+RoutingState.swift
// bitchat
//

import BitFoundation
import Foundation

extension ChatViewModel {
    // MARK: - Single-Writer Intent Operations
    // Owner-side mutation paths for state the coordinator contexts may read
    // but not write directly. Each op is the sole way to mutate its backing
    // state, so check-then-mutate races between coordinators cannot occur.

    /// Records the Nostr pubkey behind a (possibly virtual) peer ID.
    @MainActor
    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID) {
        registerNostrKeyMapping(pubkey, for: peerID, syncRoutes: true)
    }

    @MainActor
    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID, syncRoutes: Bool) {
        let lowercased = pubkey.lowercased()
        var invalidatedAcceptedNoisePeer = false
        if let previous = nostrKeyMapping[peerID] {
            let previousLower = previous.lowercased()
            if previousLower != lowercased {
                nostrPeerIDsByLowercasedPubkey[previousLower]?.remove(peerID)
                if nostrPeerIDsByLowercasedPubkey[previousLower]?.isEmpty == true {
                    nostrPeerIDsByLowercasedPubkey.removeValue(forKey: previousLower)
                }
                invalidatedAcceptedNoisePeer = acceptedDirectNostrNoisePeerIDs.remove(peerID) != nil
            }
        }
        nostrKeyMapping[peerID] = pubkey
        nostrPeerIDsByLowercasedPubkey[lowercased, default: []].insert(peerID)
        if invalidatedAcceptedNoisePeer {
            schedulePersistPrivateHistory()
        }
        if syncRoutes,
           invalidatedAcceptedNoisePeer
               || NostrPeerInteropStore.shared.accountDMMode(
                   for: peerID, mappedPubkey: pubkey, geohash: geoDMGeohashByPeerID[peerID]
               ) != nil {
            syncDirectNostrRoutes()
        }
    }

    /// Marks a canonical full 64-hex Noise peer as having accepted a real 1:1
    /// account Nostr DM and refreshes direct Nostr routes.
    @MainActor
    func recordAcceptedDirectNostrNoisePeer(_ peerID: PeerID, pubkey: String) {
        guard peerID.prefix == .empty,
              let noiseKey = peerID.noiseKey,
              let normalizedPubkey = FavoritesPersistenceService.nostrPubkeyHex(from: pubkey),
              !identityManager.isNostrBlocked(pubkeyHexLowercased: normalizedPubkey),
              !identityManager.isBlocked(fingerprint: noiseKey.sha256Fingerprint()) else {
            return
        }
        let favorite = FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey)
        let isMutualFavorite = favorite.map { $0.isMutual && $0.hasValidNostrPublicKey } ?? false
        let storedRoute = nostrPeerRouteStore.routes[noiseKey]
        if let favPubkey = FavoritesPersistenceService.nostrPubkeyHex(from: favorite?.peerNostrPublicKey),
           favPubkey != normalizedPubkey {
            return
        }
        if let storedRoute,
           FavoritesPersistenceService.nostrPubkeyHex(from: storedRoute.nostrPubkeyHex) != normalizedPubkey {
            return
        }
        if let favoriteOwner = FavoritesPersistenceService.shared.noisePublicKey(forNostrPubkey: normalizedPubkey),
           favoriteOwner != noiseKey {
            return
        }
        if let routeOwner = nostrPeerRouteStore.noisePublicKey(forNostrPubkey: normalizedPubkey),
           routeOwner != noiseKey {
            return
        }
        let previousPubkey = nostrKeyMapping[peerID]?.lowercased()
        let mappingChanged = previousPubkey != normalizedPubkey
        if mappingChanged {
            registerNostrKeyMapping(normalizedPubkey, for: peerID, syncRoutes: false)
        }
        // Mutual favorites and learned routes own their own revocation
        // lifecycle (unfavorite / Stealth Mode / block) and must not be shadowed.
        guard !isMutualFavorite, storedRoute == nil else {
            if mappingChanged && previousPubkey != nil {
                syncDirectNostrRoutes()
            }
            return
        }
        if acceptedDirectNostrNoisePeerIDs.insert(peerID).inserted || mappingChanged {
            syncDirectNostrRoutes()
        }
    }

    /// Associates mapped Nostr pubkeys with a blocked fingerprint and removes
    /// matching accepted direct-Nostr Noise peers.
    @MainActor
    func removeAcceptedDirectNostrNoisePeers(forFingerprint fingerprint: String) {
        let lower = fingerprint.lowercased()
        let matched = acceptedDirectNostrNoisePeerIDs.filter {
            $0.noiseKey?.sha256Fingerprint().lowercased() == lower
        }
        guard !matched.isEmpty else { return }
        for peerID in matched {
            if let mapped = nostrKeyMapping[peerID],
               let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: mapped) {
                identityManager.setAssociatedNostrBlock(forFingerprint: fingerprint, nostrPubkeyHex: nostrHex)
            }
        }
        acceptedDirectNostrNoisePeerIDs.subtract(matched)
        dropQueuedDMsToBlockedPeers()
        schedulePersistPrivateHistory()
    }

    /// Binds a GeoDM conversation key to the geohash whose derived identity owns it.
    /// The first binding stays: another geohash would sign the thread's next
    /// reply with a different location identity.
    @MainActor
    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID) {
        registerGeoDMGeohash(geohash, for: peerID, syncRoutes: true)
    }

    @MainActor
    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID, syncRoutes: Bool) {
        guard peerID.isGeoDM, !geohash.isEmpty, geoDMGeohashByPeerID[peerID] == nil else { return }
        geoDMGeohashByPeerID[peerID] = geohash
        if syncRoutes,
           let pubkey = nostrKeyMapping[peerID],
           NostrPeerInteropStore.shared.accountDMMode(for: peerID, mappedPubkey: pubkey, geohash: nil) != nil {
            syncDirectNostrRoutes()
        }
    }

    @MainActor
    func geohashForGeoDM(_ peerID: PeerID) -> String? {
        geoDMGeohashByPeerID[peerID]
    }

    @MainActor
    func removeGeoDMGeohash(for peerID: PeerID) {
        geoDMGeohashByPeerID.removeValue(forKey: peerID)
    }

    @MainActor
    func removeNostrKeyMapping(for peerID: PeerID) {
        if let previous = nostrKeyMapping.removeValue(forKey: peerID) {
            let lower = previous.lowercased()
            nostrPeerIDsByLowercasedPubkey[lower]?.remove(peerID)
            if nostrPeerIDsByLowercasedPubkey[lower]?.isEmpty == true {
                nostrPeerIDsByLowercasedPubkey.removeValue(forKey: lower)
            }
        }
        if acceptedDirectNostrNoisePeerIDs.remove(peerID) != nil {
            syncDirectNostrRoutes()
            schedulePersistPrivateHistory()
        }
    }

    @MainActor
    func clearNostrKeyMappingsForPanic() {
        nostrKeyMapping.removeAll()
        nostrPeerIDsByLowercasedPubkey.removeAll()
        geoDMGeohashByPeerID.removeAll()
        acceptedDirectNostrNoisePeerIDs.removeAll()
    }

    /// Drops every key mapping that resolves to the given (lowercased) Nostr pubkey.
    @MainActor
    func removeNostrKeyMappings(matchingPubkeyHexLowercased hex: String) {
        guard let matchedPeerIDs = nostrPeerIDsByLowercasedPubkey.removeValue(forKey: hex) else {
            return
        }
        for key in matchedPeerIDs {
            nostrKeyMapping.removeValue(forKey: key)
            geoDMGeohashByPeerID.removeValue(forKey: key)
        }
        if !acceptedDirectNostrNoisePeerIDs.isDisjoint(with: matchedPeerIDs) {
            acceptedDirectNostrNoisePeerIDs.subtract(matchedPeerIDs)
            syncDirectNostrRoutes()
            schedulePersistPrivateHistory()
        }
    }

    /// O(1) lookup of all peer IDs mapped to a lowercased Nostr pubkey hex.
    @MainActor
    func mappedPeerIDs(forNostrPubkeyHexLowercased hex: String) -> Set<PeerID> {
        nostrPeerIDsByLowercasedPubkey[hex] ?? []
    }


    @MainActor
    func setGeoChatSubscriptionID(_ id: String?) {
        geoSubscriptionID = id
    }

    @MainActor
    func setGeoDmSubscriptionID(_ id: String?) {
        geoDmSubscriptionID = id
    }

    @MainActor
    func addGeoSamplingSub(_ subID: String, forGeohash geohash: String) {
        geoSamplingSubs[subID] = geohash
    }

    @MainActor
    func removeGeoSamplingSub(_ subID: String) {
        geoSamplingSubs.removeValue(forKey: subID)
    }

    /// Clears all sampling subscriptions and returns the removed subscription IDs
    /// so the caller can unsubscribe them from the relay manager.
    @MainActor
    func clearGeoSamplingSubs() -> [String] {
        let subIDs = Array(geoSamplingSubs.keys)
        geoSamplingSubs.removeAll()
        return subIDs
    }

    /// Moves the open private chat to `newPeerID` when the current selection is
    /// one of the peer IDs being migrated away (side-effectful: re-targets the
    /// private chat session — fingerprint refresh, read receipts).
    ///
    /// Note: when this runs after a store `migrateConversation`, the store has
    /// already handed the selection itself off to `newPeerID` (and the manager
    /// mirrors it), so a selection that reads `newPeerID` is also re-targeted
    /// to run the session side effects. Selections on unrelated peers are
    /// untouched.
    @MainActor
    func handOffSelectedPrivateChat(from oldPeerIDs: [PeerID], to newPeerID: PeerID) {
        guard oldPeerIDs.contains(where: { selectedPrivateChatPeer == $0 })
                || selectedPrivateChatPeer == newPeerID else { return }
        selectedPrivateChatPeer = newPeerID
    }
}
