//
// NostrPeerInteropStore.swift
// bitchat
//
// Tracks Nostr peer interoperability capabilities (BitChat embedded `bitchat1:`
// envelopes vs. standard NIP-17/NIP-44 plaintext clients like Damus, Amethyst,
// and Primal) plus optional NIP-17 kind-10050 DM relay hints.
//
// In-memory + panic-wipeable; never persists clearnet metadata in Stealth Mode.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Synchronization

/// Detected or preferred wire mode for a remote Nostr public key.
enum NostrPeerWireMode: String, Codable, Equatable, Sendable {
    /// BitChat-native `bitchat1:` packet inside BitChat `v2:` envelope.
    case bitchatLegacyV2
    /// BitChat-native `bitchat1:` packet inside standard NIP-44 v2 / NIP-17 envelope.
    case bitchatNIP44v2
    /// Standard NIP-17 / NIP-44 v2 plaintext DM (Damus, Amethyst, Primal, 0xchat, etc.).
    case standardNIP17Plaintext

    var usesStandardNIP44: Bool {
        self == .bitchatNIP44v2 || self == .standardNIP17Plaintext
    }

    var expectsPlaintextRumor: Bool {
        self == .standardNIP17Plaintext
    }
}

/// Thread-safe registry of per-pubkey Nostr DM wire compatibility and kind-10050 DM relays.
final class NostrPeerInteropStore: Sendable {
    static let shared = NostrPeerInteropStore()

    /// A contact's relay list and the `created_at` they signed it with.
    private struct DMRelayList {
        let relays: [String]
        let createdAt: Int
    }

    private struct State {
        var modesByPubkey: [String: NostrPeerWireMode] = [:]
        var dmRelaysByPubkey: [String: DMRelayList] = [:]
    }

    private let state = Mutex(State())
    private static let maxTrackedPeers = 1024
    private static let maxRelaysPerPeer = 8

    init() {}

    func recordMode(_ mode: NostrPeerWireMode, forPubkeyHex pubkeyHex: String) {
        let normalized = pubkeyHex.lowercased()
        guard normalized.count == 64 else { return }
        state.withLock { state in
            if state.modesByPubkey.count >= Self.maxTrackedPeers && state.modesByPubkey[normalized] == nil {
                if let firstKey = state.modesByPubkey.keys.first {
                    state.modesByPubkey.removeValue(forKey: firstKey)
                }
            }
            state.modesByPubkey[normalized] = mode
        }
    }

    func mode(forPubkeyHex pubkeyHex: String) -> NostrPeerWireMode? {
        let normalized = pubkeyHex.lowercased()
        return state.withLock { $0.modesByPubkey[normalized] }
    }

    /// A virtual peer is an account DM when its full key was learned on the
    /// account mailbox and the conversation has no location identity.
    func accountDMMode(for peerID: PeerID, mappedPubkey: String?, geohash: String?) -> NostrPeerWireMode? {
        guard geohash == nil, let mappedPubkey, peerID == PeerID(nostr_: mappedPubkey) else { return nil }
        return mode(forPubkeyHex: mappedPubkey)
    }

    func allModes() -> [String: NostrPeerWireMode] {
        state.withLock { $0.modesByPubkey }
    }

    /// Keeps the newest list: relays can hold different versions of it. An
    /// empty list is kept as well, so an older one cannot come back.
    func recordDMRelays(_ relays: [String], createdAt: Int, forPubkeyHex pubkeyHex: String) {
        let normalized = pubkeyHex.lowercased()
        guard normalized.count == 64 else { return }
        let list = DMRelayList(relays: Array(relays.prefix(Self.maxRelaysPerPeer)), createdAt: createdAt)
        state.withLock { state in
            if let known = state.dmRelaysByPubkey[normalized] {
                guard known.createdAt < createdAt else { return }
            } else if state.dmRelaysByPubkey.count >= Self.maxTrackedPeers,
                      let firstKey = state.dmRelaysByPubkey.keys.first {
                state.dmRelaysByPubkey.removeValue(forKey: firstKey)
            }
            state.dmRelaysByPubkey[normalized] = list
        }
    }

    func dmRelays(forPubkeyHex pubkeyHex: String) -> [String] {
        let normalized = pubkeyHex.lowercased()
        return state.withLock { $0.dmRelaysByPubkey[normalized]?.relays ?? [] }
    }

    func resetForPanic() {
        state.withLock { state in
            state.modesByPubkey.removeAll(keepingCapacity: false)
            state.dmRelaysByPubkey.removeAll(keepingCapacity: false)
        }
    }
}
