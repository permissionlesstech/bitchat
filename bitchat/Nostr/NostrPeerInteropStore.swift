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
final class NostrPeerInteropStore: @unchecked Sendable {
    static let shared = NostrPeerInteropStore()

    private let lock = NSLock()
    private struct RetainedMode {
        var mode: NostrPeerWireMode?
        var conversations: Set<PeerID>
    }

    /// Temporary modes are bounded independently of modes owned by real
    /// conversations. Learning a sender's format does not give it a pin.
    private var recentModes = BoundedCache<String, NostrPeerWireMode>(capacity: maxTrackedPeers)
    private var retainedModes: [String: RetainedMode] = [:]
    private var dmRelaysByPubkey: [String: [String]] = [:]
    private static let maxTrackedPeers = 1024
    private static let maxRelaysPerPeer = 8

    init() {}

    func recordMode(_ mode: NostrPeerWireMode, forPubkeyHex pubkeyHex: String) {
        let normalized = pubkeyHex.lowercased()
        guard normalized.count == 64 else { return }
        lock.withLock {
            if retainedModes[normalized] != nil {
                retainedModes[normalized]?.mode = mode
            } else {
                recentModes.set(normalized, value: mode)
            }
        }
    }

    func setModeRetained(_ retained: Bool, forPubkeyHex pubkeyHex: String, by peerID: PeerID) {
        let normalized = pubkeyHex.lowercased()
        lock.withLock {
            if retained {
                if retainedModes[normalized] != nil {
                    retainedModes[normalized]?.conversations.insert(peerID)
                } else {
                    retainedModes[normalized] = RetainedMode(mode: recentModes.remove(normalized), conversations: [peerID])
                }
            } else if retainedModes[normalized]?.conversations.remove(peerID) != nil,
                      retainedModes[normalized]?.conversations.isEmpty == true,
                      let mode = retainedModes.removeValue(forKey: normalized)?.mode {
                recentModes.set(normalized, value: mode)
            }
        }
    }

    func mode(forPubkeyHex pubkeyHex: String) -> NostrPeerWireMode? {
        let normalized = pubkeyHex.lowercased()
        return lock.withLock { retainedModes[normalized]?.mode ?? recentModes.value(for: normalized) }
    }

    /// A virtual peer is an account DM when its full key was learned on the
    /// account mailbox and the conversation has no location identity.
    func accountDMMode(for peerID: PeerID, mappedPubkey: String?, geohash: String?) -> NostrPeerWireMode? {
        guard geohash == nil, let mappedPubkey, peerID == PeerID(nostr_: mappedPubkey) else { return nil }
        return mode(forPubkeyHex: mappedPubkey)
    }

    func allModes() -> [String: NostrPeerWireMode] {
        lock.withLock { recentModes.allValues.merging(retainedModes.compactMapValues(\.mode)) { _, retained in retained } }
    }

    func recordDMRelays(_ relays: [String], forPubkeyHex pubkeyHex: String) {
        let normalized = pubkeyHex.lowercased()
        guard normalized.count == 64 else { return }
        let sanitized = Array(relays.prefix(Self.maxRelaysPerPeer))
        lock.withLock {
            if dmRelaysByPubkey.count >= Self.maxTrackedPeers && dmRelaysByPubkey[normalized] == nil {
                if let firstKey = dmRelaysByPubkey.keys.first {
                    dmRelaysByPubkey.removeValue(forKey: firstKey)
                }
            }
            if sanitized.isEmpty {
                dmRelaysByPubkey.removeValue(forKey: normalized)
            } else {
                dmRelaysByPubkey[normalized] = sanitized
            }
        }
    }

    func dmRelays(forPubkeyHex pubkeyHex: String) -> [String] {
        let normalized = pubkeyHex.lowercased()
        return lock.withLock { dmRelaysByPubkey[normalized] ?? [] }
    }

    func resetForPanic() {
        lock.withLock {
            recentModes.removeAll()
            retainedModes.removeAll()
            dmRelaysByPubkey.removeAll(keepingCapacity: false)
        }
    }
}
