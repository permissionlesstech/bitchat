//
// ChatViewModel+PeerRelationships.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

extension ChatViewModel {
    /// Tells the identity store which peers the favorites, group and
    /// private-chat stores refer to. It keeps the keys of those peers and
    /// treats every other peer it hears as a stranger.
    @MainActor
    func syncPeerRelationshipsToIdentityStore() {
        var remembered = Set<PeerID>()
        var sessionOnly = Set<PeerID>()

        // A favorite is saved in every privacy mode. A record that only says
        // the peer favorited this user is not the user's own choice.
        let favorites = FavoritesPersistenceService.shared
        for (noiseKey, relationship) in favorites.favorites where relationship.isFavorite {
            remembered.insert(PeerID(publicKey: noiseKey))
        }

        // Groups and private chats are saved only while local history is on,
        // and a RAM-only private chat is never saved. A group's timer covers
        // its messages only: the roster is saved with each member's
        // fingerprint, signing key and nickname whatever the timer is, so
        // the members of a RAM-only group are remembered with it.
        let historyIsSaved = PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults)
        for group in groupStore.groups {
            for member in group.members {
                let peerID = PeerID(str: String(member.fingerprint.prefix(16)))
                if historyIsSaved {
                    remembered.insert(peerID)
                } else {
                    sessionOnly.insert(peerID)
                }
            }
        }
        for conversationID in conversations.conversationIDs {
            guard case .direct(let handle) = conversationID else { continue }
            let peerID = handle.routingPeerID
            if historyIsSaved, !isRAMOnlyConversation(for: peerID) {
                remembered.insert(peerID)
            } else {
                sessionOnly.insert(peerID)
            }
        }

        let storesHaveLoaded = favorites.hasLoadedFavorites
            && groupStore.hasCompleteRosterState
            && !isInitialPrivateHistoryRestorePending
            && !encryptedHistoryStore.isLoadInFlight
            && !encryptedHistoryStore.isLoadUnavailable
        identityManager.setPeerRelationships(
            remembered: remembered,
            sessionOnly: sessionOnly,
            isComplete: storesHaveLoaded
        )
    }

    /// Erases the identity store. With everything else it forgets which peers
    /// the other stores refer to, so it is told again on the next main-actor
    /// turn, when the caller has finished with those stores: a panic wipe
    /// has emptied them, a restored identity keeps them.
    @MainActor
    func clearIdentityStore() {
        identityManager.clearAllIdentityData()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.syncPeerRelationshipsToIdentityStore()
            }
        }
    }
}
