//
// BitchatProtocol.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

///
/// # BitchatProtocol
///
/// Defines the application-layer protocol for BitChat mesh networking, including
/// message types, packet structures, and encoding/decoding logic.
///
/// ## Overview
/// BitchatProtocol implements a binary protocol optimized for Bluetooth LE's
/// constrained bandwidth and MTU limitations. It provides:
/// - Efficient binary message encoding
/// - Message fragmentation for large payloads
/// - TTL-based routing for mesh networks
/// - Privacy features: message padding and randomized relay jitter
/// - Integration points for end-to-end encryption
///
/// ## Protocol Design
/// The protocol uses a compact binary format to minimize overhead:
/// - 1-byte message type identifier
/// - Variable-length fields with length prefixes
/// - Network byte order (big-endian) for multi-byte values
/// - PKCS#7-style padding for privacy
///
/// ## Message Flow
/// 1. **Creation**: Messages are created with type, content, and metadata
/// 2. **Encoding**: Converted to binary format with proper field ordering
/// 3. **Fragmentation**: Split if larger than BLE MTU (512 bytes)
/// 4. **Transmission**: Sent via BLEService
/// 5. **Routing**: Relayed by intermediate nodes (TTL decrements)
/// 6. **Reassembly**: Fragments collected and reassembled
/// 7. **Decoding**: Binary data parsed back to message objects
///
/// ## Security Considerations
/// - Noise frames are padded (to 256/512/1024/2048-byte blocks) to obscure
///   content length; other packet types are not padded, so their payload
///   length is observable
/// - Randomized relay jitter reduces the traffic-analysis signal; there is no
///   cover traffic or per-message timing obfuscation
/// - Integration with Noise Protocol for E2E encryption
/// - The 8-byte sender ID in every header IS a persistent identifier: it is
///   derived from the long-lived Noise static key and rotates only on a panic
///   wipe. Treat headers as linkable across sessions.
///
/// ## Message Types
/// - **Announce/Leave**: Peer presence notifications
/// - **Message**: Public chat messages
/// - **Fragment**: Multi-part message handling
/// - **NoiseHandshake/NoiseEncrypted**: Encrypted channel establishment and
///   all private payloads (messages, delivery acks, read receipts)
/// - **CourierEnvelope**: Sealed store-and-forward mail
/// - **RequestSync/FileTransfer**: Gossip history sync and media transfer
///
/// ## Future Extensions
/// The protocol is designed to be extensible:
/// - Reserved message type ranges for future use
/// - Version field for protocol evolution
/// - Optional fields for new features
///

import Foundation

// MARK: - Noise Payload Types

/// Types of payloads embedded within noiseEncrypted messages.
/// The first byte of decrypted Noise payload indicates the type.
/// This provides privacy - observers can't distinguish message types.
enum NoisePayloadType: UInt8, Sendable {
    // Messages and status
    case privateMessage = 0x01      // Private chat message
    case readReceipt = 0x02         // Message was read
    case delivered = 0x03           // Message was delivered
    // Private groups (0x04/0x05 reserved by other features)
    case groupInvite = 0x06         // Creator-signed group state (invite)
    case groupKeyUpdate = 0x07      // Creator-signed group state (key rotation / roster update)
    // Live voice (push-to-talk)
    case voiceFrame = 0x08          // One live voice-burst packet (see VoiceBurstPacket)
    // Finalized private media. `0x20` is the value already deployed by the
    // Android client. The complete BitchatFilePacket is encrypted inside
    // Noise before the outer noiseEncrypted packet is fragmented.
    case privateFile = 0x20
    // Versioned peer state authenticated by the surrounding Noise session.
    // This is intentionally distinct from the public announce: announce
    // capabilities are discovery hints, while this payload proves possession
    // of the advertised Noise static key before downgrade state is pinned.
    case authenticatedPeerState = 0x21
    // Signed Nostr routing key exchange sent automatically over an established
    // Noise session once both sides have exchanged a 1:1 DM (mutual consent),
    // enabling seamless mesh ↔ Nostr 1:1 DM handoff without manual starring.
    case nostrRouteExchange = 0x22
    // Tri-Band Radio signaling (authenticated inside an established Noise XX session):
    // UWB NearbyInteraction discovery token + proximity-verify challenge exchange.
    case uwbHandshake = 0x23
    // P2P Wi-Fi bulk transfer offer (ephemeral AWDL/Bonjour rendezvous + ChaChaPoly key).
    case wifiBulkOffer = 0x24
    // P2P Wi-Fi bulk transfer accept/decline response.
    case wifiBulkAccept = 0x25
    // Opt-in hybrid post-quantum session upgrade (X-Wing / ML-KEM-768 +
    // X25519) inside an established Noise XX session. Consumed by the
    // transport only; see NoiseHybridRekey.swift.
    case hybridRekeyInit = 0x26
    case hybridRekeyResponse = 0x27
    case hybridRekeyConfirm = 0x28
    // Verification (QR-based OOB binding)
    case verifyChallenge = 0x10     // Verification challenge
    case verifyResponse  = 0x11     // Verification response
    // Transitive verification (web of trust)
    case vouch = 0x12               // Batch of vouch attestations

    /// #1434 briefly used 0x09 before release. Accept it while prerelease
    /// builds age out, but never emit it. Decoders canonicalize both values to
    /// `.privateFile` so the compatibility alias cannot leak into app logic.
    static let prereleasePrivateFileRawValue: UInt8 = 0x09

    static func decoded(rawValue: UInt8) -> NoisePayloadType? {
        rawValue == prereleasePrivateFileRawValue ? .privateFile : Self(rawValue: rawValue)
    }

    /// Transport-internal control payloads for the hybrid post-quantum
    /// session upgrade. They are bound to one Noise session and must never
    /// reach UI, Nostr, or offline queues.
    var isHybridRekeyControl: Bool {
        switch self {
        case .hybridRekeyInit, .hybridRekeyResponse, .hybridRekeyConfirm:
            return true
        default:
            return false
        }
    }

    static func isPrivateFile(rawValue: UInt8?) -> Bool {
        guard let rawValue else { return false }
        return rawValue == privateFile.rawValue || rawValue == prereleasePrivateFileRawValue
    }

    static func isTriBandControl(rawValue: UInt8?) -> Bool {
        guard let rawValue else { return false }
        return rawValue == uwbHandshake.rawValue
            || rawValue == wifiBulkOffer.rawValue
            || rawValue == wifiBulkAccept.rawValue
    }

    var description: String {
        switch self {
        case .privateMessage: return "privateMessage"
        case .readReceipt: return "readReceipt"
        case .delivered: return "delivered"
        case .groupInvite: return "groupInvite"
        case .groupKeyUpdate: return "groupKeyUpdate"
        case .voiceFrame: return "voiceFrame"
        case .privateFile: return "privateFile"
        case .authenticatedPeerState: return "authenticatedPeerState"
        case .nostrRouteExchange: return "nostrRouteExchange"
        case .uwbHandshake: return "uwbHandshake"
        case .wifiBulkOffer: return "wifiBulkOffer"
        case .wifiBulkAccept: return "wifiBulkAccept"
        case .hybridRekeyInit: return "hybridRekeyInit"
        case .hybridRekeyResponse: return "hybridRekeyResponse"
        case .hybridRekeyConfirm: return "hybridRekeyConfirm"
        case .verifyChallenge: return "verifyChallenge"
        case .verifyResponse: return "verifyResponse"
        case .vouch: return "vouch"
        }
    }
}

// MARK: - Handshake State

// Lazy handshake state tracking
enum LazyHandshakeState {
    case none                    // No session, no handshake attempted
    case handshakeQueued        // User action requires handshake
    case handshaking           // Currently in handshake process
    case established           // Session ready for use
    case failed(Error)         // Handshake failed
}
