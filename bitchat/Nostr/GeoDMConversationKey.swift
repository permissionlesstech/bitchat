//
// GeoDMConversationKey.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

extension PeerID {
    /// The conversation key of a location-channel DM thread with `pubkey` in
    /// `geohash`. An account DM thread with the same pubkey uses
    /// `PeerID(nostr_: pubkey)`. The keys differ, so one thread never holds
    /// two of our identities, and a reply is signed only by its own thread's
    /// identity.
    init(nostr_ pubkey: String, geohash: String) {
        let seed = "bitchat-geodm-v1|\(geohash.lowercased())|\(pubkey.lowercased())"
        self.init(nostr_: Data(seed.utf8).sha256Fingerprint())
    }
}
