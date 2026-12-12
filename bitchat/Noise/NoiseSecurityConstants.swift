//
// NoiseSecurityConstants.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

enum NoiseSecurityConstants {
    // Maximum message size to prevent memory exhaustion
    static let maxMessageSize = 65535 // 64KB as per Noise spec

    /// The extracted transport nonce (4 bytes) and Poly1305 tag (16 bytes)
    /// added by `NoiseCipherState` around every transport plaintext.
    static let transportCiphertextOverhead = 20

    /// Private files are an explicit BitChat extension to the ordinary Noise
    /// message-size ceiling. They remain bounded by the same framed-file cap
    /// used by the binary and fragment decoders. Only the `.privateFile`
    /// typed-payload path is allowed to use this larger budget.
    private static let privateFileOuterPacketOverhead =
        (BinaryProtocol.v1HeaderSize + 2) // v2 adds two length bytes
        + BinaryProtocol.senderIDSize
        + BinaryProtocol.recipientIDSize
    static let maxPrivateFilePlaintextSize = FileTransferLimits.maxFramedFileBytes
        - privateFileOuterPacketOverhead
        - transportCiphertextOverhead
    static let maxPrivateFileCiphertextSize =
        maxPrivateFilePlaintextSize + transportCiphertextOverhead
    
    // Maximum handshake message size
    static let maxHandshakeMessageSize = 2048 // 2KB to accommodate XX pattern

    // Noise XX message 1 contains only the initiator's 32-byte ephemeral key.
    static let xxInitialMessageSize = 32

    // Bounds an ordinary initiator whose message 1 or 2 is lost.
    static let ordinaryHandshakeTimeout: TimeInterval = 10

    // Bounds the receive-only rollback quarantine created by an unauthenticated
    // inbound message 1. A lost message 3 must not strand outbound traffic.
    static let ordinaryResponderHandshakeTimeout: TimeInterval = 20

    // A released client may immediately retry after both crossed initiators
    // yielded. Give that unilateral retry a brief head start before the
    // patched side spends its one bounded recovery.
    static let handshakeCollisionRecoveryDelay: TimeInterval = 0.2

    // Rate-limited recovery remains actionable without spinning.
    static let handshakeRateLimitRecoveryDelay: TimeInterval = 60

    // Covers only reordering between a winning message 3 and the losing
    // crossed message 1.
    static let recentInitiatorCompletionGracePeriod: TimeInterval = 1

    // After unauthenticated responder rollback, reject another attempt long
    // enough that paced message 1 traffic cannot keep outbound paused. A
    // legitimate peer converges through the one manager-owned local retry.
    static let ordinaryReconnectRollbackCooldown: TimeInterval = 60
    
    // After a hybrid post-quantum rekey, the replaced receive keys stay valid
    // for this long once the peer proves it sends only on the new keys, and
    // each successful old-key decryption extends the window again. A private
    // file is one ciphertext that opens only after its last fragment lands,
    // and a ~1.1 MiB file needs about a minute of fragments (longer when
    // queued behind others or relayed), so the window is generous.
    static let hybridRekeyRetiredReceiveGrace: TimeInterval = 600

    // Session timeout - sessions older than this should be renegotiated
    static let sessionTimeout: TimeInterval = 86400 // 24 hours
    
    // Maximum number of messages before rekey (2^64 - 1 is the nonce limit)
    static let maxMessagesPerSession: UInt64 = 1_000_000_000 // 1 billion messages
    
    // Rate limiting
    static let handshakeRateLimitWindow: TimeInterval = 60
    static let messageRateLimitWindow: TimeInterval = 1
    static let maxHandshakesPerMinute = 10
    static let maxMessagesPerSecond = 100
    
    // Global rate limiting (across all peers)
    static let maxGlobalHandshakesPerMinute = 30
    static let maxGlobalMessagesPerSecond = 500
}

enum NoiseSecurityError: Error {
    case sessionExpired
    case sessionExhausted
    case messageTooLarge
    case invalidPeerID
    case rateLimitExceeded
}

struct NoiseSecurityValidator {
    static func validateMessageSize(_ data: Data) -> Bool {
        data.count <= NoiseSecurityConstants.maxMessageSize
    }

    static func validateCiphertextSize(_ data: Data) -> Bool {
        data.count <= NoiseSecurityConstants.maxMessageSize
            + NoiseSecurityConstants.transportCiphertextOverhead
    }

    static func validatePrivateFileMessageSize(_ data: Data) -> Bool {
        data.count <= NoiseSecurityConstants.maxPrivateFilePlaintextSize
    }

    static func validatePrivateFileCiphertextSize(_ data: Data) -> Bool {
        data.count <= NoiseSecurityConstants.maxPrivateFileCiphertextSize
    }

    static func validateHandshakeMessageSize(_ data: Data) -> Bool {
        data.count <= NoiseSecurityConstants.maxHandshakeMessageSize
    }
}
