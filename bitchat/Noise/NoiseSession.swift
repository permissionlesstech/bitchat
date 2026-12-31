//
// NoiseSession.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import Foundation
import CryptoKit
import BitFoundation
import Synchronization

enum NoiseSessionState: Equatable {
    case uninitialized
    case handshaking
    case established
}

enum NoiseSessionError: Error, Equatable {
    case invalidState
    case notEstablished
    case sessionNotFound
    case alreadyEstablished
    case peerIdentityMismatch
}

/// The manager owns the exact attempt's one bounded recovery. Packet handling
/// must not launch its historical second, immediate restart for this failure.
struct NoiseManagedHandshakeFailure: Error {
    let underlying: Error
}

class NoiseSession: @unchecked Sendable {
    let peerID: PeerID
    let role: NoiseRole
    private let keychain: KeychainManagerProtocol

    private struct SessionState {
        var state: NoiseSessionState = .uninitialized
        var handshakeState: NoiseHandshakeState?
        var sendCipher: NoiseCipherState?
        var receiveCipher: NoiseCipherState?
        var messageCount: UInt64 = 0
        var sessionStartTime = Date()
        var lastActivityTime = Date()
        var remoteStaticPublicKey: Curve25519.KeyAgreement.PublicKey?
    }

    // Keys
    private let localStaticKey: Curve25519.KeyAgreement.PrivateKey

    // Thread safety: Synchronization.Mutex (~15ns vs ~250-500ns for DispatchQueue.sync(.barrier))
    private let sessionState: Mutex<SessionState>

    init(
        peerID: PeerID,
        role: NoiseRole,
        keychain: KeychainManagerProtocol,
        localStaticKey: Curve25519.KeyAgreement.PrivateKey,
        remoteStaticKey: Curve25519.KeyAgreement.PublicKey? = nil
    ) {
        self.peerID = peerID
        self.role = role
        self.keychain = keychain
        self.localStaticKey = localStaticKey
        self.sessionState = Mutex(SessionState(remoteStaticPublicKey: remoteStaticKey))
    }

    // MARK: - Handshake

    func startHandshake() throws -> Data {
        try sessionState.withLock { session in
            guard case .uninitialized = session.state else {
                throw NoiseSessionError.invalidState
            }

            // For XX pattern, we don't need remote static key upfront
            let handshake = NoiseHandshakeState(
                role: role,
                pattern: .XX,
                keychain: keychain,
                localStaticKey: localStaticKey,
                remoteStaticKey: nil
            )
            session.handshakeState = handshake
            session.state = .handshaking

            // Only initiator writes the first message
            if role == .initiator {
                return try handshake.writeMessage()
            } else {
                // Responder doesn't send first message in XX pattern
                return Data()
            }
        }
    }

    func processHandshakeMessage(_ message: Data) throws -> Data? {
        try sessionState.withLock { session in
            SecureLogger.debug("NoiseSession[\(peerID)]: Processing handshake message, current state: \(session.state), role: \(role)")

            // Initialize handshake state if needed (for responders)
            if session.state == .uninitialized && role == .responder {
                session.handshakeState = NoiseHandshakeState(
                    role: role,
                    pattern: .XX,
                    keychain: keychain,
                    localStaticKey: localStaticKey,
                    remoteStaticKey: nil
                )
                session.state = .handshaking
                SecureLogger.debug("NoiseSession[\(peerID)]: Initialized handshake state for responder")
            }

            guard case .handshaking = session.state, let handshake = session.handshakeState else {
                throw NoiseSessionError.invalidState
            }

            // Process incoming message
            _ = try handshake.readMessage(message)
            SecureLogger.debug("NoiseSession[\(peerID)]: Read handshake message, checking if complete")

            // Check if handshake is complete
            if handshake.isHandshakeComplete() {
                try completeHandshake(handshake, session: &session)
                return nil
            } else {
                // Generate response
                let response = try handshake.writeMessage()
                SecureLogger.debug("NoiseSession[\(peerID)]: Generated handshake response of size \(response.count)")

                // Check if handshake is complete after writing
                if handshake.isHandshakeComplete() {
                    try completeHandshake(handshake, session: &session)
                }

                return response
            }
        }
    }

    private func completeHandshake(_ handshake: NoiseHandshakeState, session: inout SessionState) throws {
        let (send, receive, _) = try handshake.getTransportCiphers(useExtractedNonce: true)
        session.sendCipher = send
        session.receiveCipher = receive
        session.remoteStaticPublicKey = handshake.getRemoteStaticPublicKey()
        session.state = .established
        session.handshakeState = nil
        SecureLogger.debug("NoiseSession[\(peerID)]: Handshake complete, transitioning to established")
        SecureLogger.info(.handshakeCompleted(peerID: peerID.id))
    }

    /// A handshake in flight as it stood before a message was processed.
    /// It holds a copy of the handshake's secrets, so it is kept only for
    /// that one message, by the owner that serializes access to the session.
    struct HandshakeCheckpoint: @unchecked Sendable {
        fileprivate let handshakeState: NoiseHandshakeState
        fileprivate let remoteStaticPublicKey: Curve25519.KeyAgreement.PublicKey?
    }

    /// Records the handshake in flight, so that a message which then turns
    /// out not to authenticate can be undone with `restoreHandshake(from:)`.
    /// Handshake messages are unauthenticated until one completes the
    /// handshake and proves the expected static key: any other only says
    /// that it was not the awaited message. Nil outside a handshake.
    func handshakeCheckpoint() -> HandshakeCheckpoint? {
        sessionState.withLock { session -> HandshakeCheckpoint? in
            guard case .handshaking = session.state,
                  let handshake = session.handshakeState else {
                return nil
            }
            return HandshakeCheckpoint(
                handshakeState: handshake.copy(),
                remoteStaticPublicKey: session.remoteStaticPublicKey
            )
        }
    }

    /// Puts the handshake back exactly as `checkpoint` recorded it. Whatever
    /// the message in between derived is dropped, transport keys included,
    /// and the session waits for the same message as before.
    func restoreHandshake(from checkpoint: HandshakeCheckpoint) {
        sessionState.withLock { session in
            session.sendCipher?.clearSensitiveData()
            session.receiveCipher?.clearSensitiveData()
            session.sendCipher = nil
            session.receiveCipher = nil
            // The copy was made under this lock and is handed back to the
            // same session; nothing else holds it.
            nonisolated(unsafe) let handshake = checkpoint.handshakeState
            session.handshakeState = handshake
            session.remoteStaticPublicKey = checkpoint.remoteStaticPublicKey
            session.state = .handshaking
        }
    }

    // MARK: - Transport

    func encrypt(_ plaintext: Data) throws -> Data {
        try sessionState.withLock { session in
            let now = Date()
            if now.timeIntervalSince(session.sessionStartTime) > NoiseSecurityConstants.sessionTimeout {
                throw NoiseSecurityError.sessionExpired
            }
            if session.messageCount >= NoiseSecurityConstants.maxMessagesPerSession {
                throw NoiseSecurityError.sessionExhausted
            }

            // Ordinary Noise messages keep the protocol ceiling. Finalized media
            // is the sole typed-payload extension and remains under the framed-file
            // cap enforced again at the service and file-decoder layers.
            let isPrivateFile = NoisePayloadType.isPrivateFile(rawValue: plaintext.first)
                && NoiseSecurityValidator.validatePrivateFileMessageSize(plaintext)
            guard NoiseSecurityValidator.validateMessageSize(plaintext) || isPrivateFile else {
                throw NoiseSecurityError.messageTooLarge
            }

            guard case .established = session.state, let cipher = session.sendCipher else {
                throw NoiseSessionError.notEstablished
            }

            let encrypted = try cipher.encrypt(plaintext: plaintext)
            session.messageCount += 1
            session.lastActivityTime = now
            return encrypted
        }
    }

    func decrypt(_ ciphertext: Data) throws -> Data {
        try sessionState.withLock { session in
            let now = Date()
            if now.timeIntervalSince(session.sessionStartTime) > NoiseSecurityConstants.sessionTimeout {
                throw NoiseSecurityError.sessionExpired
            }

            // The payload type is encrypted, so a large candidate can only be
            // bounded here; `NoiseEncryptionService.decrypt` authenticates it and
            // then requires the resulting type to be `.privateFile`.
            guard NoiseSecurityValidator.validateCiphertextSize(ciphertext)
                    || NoiseSecurityValidator.validatePrivateFileCiphertextSize(ciphertext) else {
                throw NoiseSecurityError.messageTooLarge
            }

            guard case .established = session.state, let cipher = session.receiveCipher else {
                throw NoiseSessionError.notEstablished
            }

            let decrypted = try cipher.decrypt(ciphertext: ciphertext)
            session.lastActivityTime = now
            return decrypted
        }
    }

    func needsRenegotiation() -> Bool {
        sessionState.withLock { session in
            let messageThreshold = UInt64(Double(NoiseSecurityConstants.maxMessagesPerSession) * 0.9)
            if session.messageCount >= messageThreshold {
                return true
            }

            let now = Date()
            if now.timeIntervalSince(session.lastActivityTime) > NoiseSecurityConstants.sessionTimeout {
                return true
            }

            // A session that never goes idle keeps refreshing lastActivityTime forever,
            // so check sessionStartTime at 90% of sessionTimeout to give the periodic
            // rekey check room to rotate keys before encrypt/decrypt start throwing
            // sessionExpired.
            if now.timeIntervalSince(session.sessionStartTime) > NoiseSecurityConstants.sessionTimeout * 0.9 {
                return true
            }

            return false
        }
    }

    // MARK: - State Management

    func getState() -> NoiseSessionState {
        sessionState.withLock { $0.state }
    }

    func isEstablished() -> Bool {
        sessionState.withLock {
            if case .established = $0.state {
                return true
            }
            return false
        }
    }

    func getRemoteStaticPublicKey() -> Curve25519.KeyAgreement.PublicKey? {
        sessionState.withLock { $0.remoteStaticPublicKey }
    }

    /// Handshake messages read or written so far, or nil outside a handshake.
    /// A message that fails to read is not counted and changes nothing, so a
    /// session whose progress is unchanged after a failure can still take the
    /// message it is waiting for.
    func handshakeProgress() -> Int? {
        sessionState.withLock { session in
            guard case .handshaking = session.state else { return nil }
            return session.handshakeState?.processedMessageCount
        }
    }

    enum ResetReason {
        case expired
        case replaced
        case cleared
    }

    func reset(reason: ResetReason = .cleared) {
        sessionState.withLock { session in
            let wasEstablished = session.state == .established
            session.state = .uninitialized
            session.handshakeState = nil
            session.messageCount = 0
            let now = Date()
            session.sessionStartTime = now
            session.lastActivityTime = now

            // Clear sensitive cipher states
            session.sendCipher?.clearSensitiveData()
            session.receiveCipher?.clearSensitiveData()
            session.sendCipher = nil
            session.receiveCipher = nil

            if wasEstablished {
                switch reason {
                case .expired:
                    SecureLogger.info(.sessionExpired(peerID: peerID.id))
                case .replaced:
                    SecureLogger.debug("NoiseSession[\(peerID)]: Replaced established session", category: .session)
                case .cleared:
                    SecureLogger.debug("NoiseSession[\(peerID)]: Cleared established session", category: .session)
                }
            }
        }
    }

    // MARK: - Testing Support
    #if DEBUG
    func setLastActivityTimeForTesting(_ date: Date) {
        sessionState.withLock {
            $0.lastActivityTime = date
        }
    }

    func setMessageCountForTesting(_ count: UInt64) {
        sessionState.withLock {
            $0.messageCount = count
        }
    }

    func setSessionStartTimeForTesting(_ date: Date) {
        sessionState.withLock {
            $0.sessionStartTime = date
        }
    }
    #endif
}
