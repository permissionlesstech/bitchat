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

    private struct RetainedMode: Sendable {
        var mode: NostrPeerWireMode?
        var conversations: Set<PeerID>
    }

    private struct State: Sendable {
        /// Temporary modes are bounded independently of modes owned by real
        /// conversations. Learning a sender's format does not give it a pin.
        var recentModes = BoundedCache<String, NostrPeerWireMode>(capacity: NostrPeerInteropStore.maxTrackedPeers)
        var retainedModes: [String: RetainedMode] = [:]
        var dmRelaysByPubkey: [String: [String]] = [:]
    }

    private let state = Mutex(State())
    private static let maxTrackedPeers = 1024
    private static let maxRelaysPerPeer = 8

    init() {}

    func recordMode(_ mode: NostrPeerWireMode, forPubkeyHex pubkeyHex: String) {
        let normalized = pubkeyHex.lowercased()
        guard normalized.count == 64 else { return }
        state.withLock { state in
            if state.retainedModes[normalized] != nil {
                state.retainedModes[normalized]?.mode = mode
            } else {
                state.recentModes.set(normalized, value: mode)
            }
        }
    }

    func setModeRetained(_ retained: Bool, forPubkeyHex pubkeyHex: String, by peerID: PeerID) {
        let normalized = pubkeyHex.lowercased()
        state.withLock { state in
            if retained {
                if state.retainedModes[normalized] != nil {
                    state.retainedModes[normalized]?.conversations.insert(peerID)
                } else {
                    state.retainedModes[normalized] = RetainedMode(
                        mode: state.recentModes.remove(normalized),
                        conversations: [peerID]
                    )
                }
            } else if state.retainedModes[normalized]?.conversations.remove(peerID) != nil,
                      state.retainedModes[normalized]?.conversations.isEmpty == true,
                      let mode = state.retainedModes.removeValue(forKey: normalized)?.mode {
                state.recentModes.set(normalized, value: mode)
            }
        }
    }

    func mode(forPubkeyHex pubkeyHex: String) -> NostrPeerWireMode? {
        let normalized = pubkeyHex.lowercased()
        return state.withLock { state in
            state.retainedModes[normalized]?.mode ?? state.recentModes.value(for: normalized)
        }
    }

    /// A virtual peer is an account DM when its full key was learned on the
    /// account mailbox and the conversation has no location identity.
    func accountDMMode(for peerID: PeerID, mappedPubkey: String?, geohash: String?) -> NostrPeerWireMode? {
        guard geohash == nil, let mappedPubkey, peerID == PeerID(nostr_: mappedPubkey) else { return nil }
        return mode(forPubkeyHex: mappedPubkey)
    }

    func allModes() -> [String: NostrPeerWireMode] {
        state.withLock { state in
            state.recentModes.allValues.merging(state.retainedModes.compactMapValues(\.mode)) { _, retained in
                retained
            }
        }
    }

    func recordDMRelays(_ relays: [String], forPubkeyHex pubkeyHex: String) {
        let normalized = pubkeyHex.lowercased()
        guard normalized.count == 64 else { return }
        let sanitized = Array(relays.prefix(Self.maxRelaysPerPeer))
        state.withLock { state in
            if state.dmRelaysByPubkey.count >= Self.maxTrackedPeers && state.dmRelaysByPubkey[normalized] == nil {
                if let firstKey = state.dmRelaysByPubkey.keys.first {
                    state.dmRelaysByPubkey.removeValue(forKey: firstKey)
                }
            }
            if sanitized.isEmpty {
                state.dmRelaysByPubkey.removeValue(forKey: normalized)
            } else {
                state.dmRelaysByPubkey[normalized] = sanitized
            }
        }
    }

    func dmRelays(forPubkeyHex pubkeyHex: String) -> [String] {
        let normalized = pubkeyHex.lowercased()
        return state.withLock { $0.dmRelaysByPubkey[normalized] ?? [] }
    }

    func resetForPanic() {
        state.withLock { state in
            state.recentModes.removeAll()
            state.retainedModes.removeAll()
            state.dmRelaysByPubkey.removeAll(keepingCapacity: false)
        }
    }
}
