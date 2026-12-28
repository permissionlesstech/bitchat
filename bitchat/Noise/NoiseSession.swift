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

    // Hybrid post-quantum rekey. See NoiseHybridRekey.swift for the protocol
    // and key schedule.
    private struct HybridInitiatorAttempt {
        let attempt: UInt32
        let rekeyID: Data
        let suite: UInt8
        let ciphertextSize: Int
        let publicKey: Data
        let keyPair: NoiseHybridKEMKeyPair
    }

    private struct SessionState {
        var state: NoiseSessionState = .uninitialized
        var handshakeState: NoiseHandshakeState?
        var sendCipher: NoiseCipherState?
        var receiveCipher: NoiseCipherState?
        var messageCount: UInt64 = 0
        var sessionStartTime = Date()
        var lastActivityTime = Date()
        var remoteStaticPublicKey: Curve25519.KeyAgreement.PublicKey?

        // MARK: Hybrid post-quantum rekey

        /// Root secret for the hybrid rekey: the third XX `Split()` output.
        /// Wiped when the upgraded keys are promoted (one upgrade per session).
        var hybridRekeyRoot: SymmetricKey?
        var handshakeHash = Data()
        var hybridInitiatorAttempt: HybridInitiatorAttempt?
        var lastHybridAttempt: UInt32 = 0
        /// New keys not yet proven by the peer. The first ciphertext that
        /// authenticates under `pendingReceiveCipher` promotes both.
        var pendingSendCipher: NoiseCipherState?
        var pendingReceiveCipher: NoiseCipherState?
        /// Rekey ID of the pending round, and of the last promoted round.
        var pendingRekeyID: Data?
        var lastPromotedRekeyID: Data?
        /// The replaced receive keys, kept briefly for reordered mesh packets.
        var retiredReceiveCipher: NoiseCipherState?
        var retiredReceiveDeadline = Date.distantPast
        /// Both directions use the promoted hybrid keys. The pending keys are
        /// staged, promoted and cleared as a pair, so one flag covers both.
        var usesHybridKeys = false
        /// The peer proved it sends only on the current (hybrid) keys: it sent
        /// ordinary traffic or a `switched` confirmation under them.
        var peerSwitchedToHybridKeys = false
        #if DEBUG
        /// Known-answer tests pin the next handshake ephemeral and rekey ID.
        var predeterminedEphemeralKeyForTesting: Curve25519.KeyAgreement.PrivateKey?
        var nextRekeyIDForTesting: Data?
        #endif
    }

    // Keys
    private let localStaticKey: Curve25519.KeyAgreement.PrivateKey
    /// Clock for the retired-key grace window (injectable for tests).
    private let clock: () -> Date

    // Thread safety: Synchronization.Mutex (~15ns vs ~250-500ns for DispatchQueue.sync(.barrier))
    private let sessionState: Mutex<SessionState>

    init(
        peerID: PeerID,
        role: NoiseRole,
        keychain: KeychainManagerProtocol,
        localStaticKey: Curve25519.KeyAgreement.PrivateKey,
        remoteStaticKey: Curve25519.KeyAgreement.PublicKey? = nil,
        clock: @escaping () -> Date = Date.init
    ) {
        self.peerID = peerID
        self.role = role
        self.keychain = keychain
        self.localStaticKey = localStaticKey
        self.clock = clock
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
                remoteStaticKey: nil,
                predeterminedEphemeralKey: takePredeterminedEphemeralKey(session: &session)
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
                    remoteStaticKey: nil,
                    predeterminedEphemeralKey: takePredeterminedEphemeralKey(session: &session)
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
        let transport = try handshake.getTransportCiphers(useExtractedNonce: true)
        session.sendCipher = transport.send
        session.receiveCipher = transport.receive
        session.hybridRekeyRoot = transport.rekeyRoot
        session.handshakeHash = transport.handshakeHash
        session.remoteStaticPublicKey = handshake.getRemoteStaticPublicKey()
        session.state = .established
        session.handshakeState = nil
        SecureLogger.debug("NoiseSession[\(peerID)]: Handshake complete, transitioning to established")
        SecureLogger.info(.handshakeCompleted(peerID: peerID.id))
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

            let decrypted = try decryptAcrossHybridTransition(
                ciphertext,
                current: cipher,
                session: &session
            )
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

    // MARK: - Hybrid Post-Quantum Rekey

    /// Initiator step 1: creates a fresh ephemeral KEM key pair and returns
    /// the `hybridRekeyInit` packet (without its Noise payload type byte).
    /// Calling again before a response arrives replaces the attempt, so a
    /// lost init or response can be retried.
    func beginHybridRekey(using kem: NoiseHybridKEM) throws -> Data {
        try sessionState.withLock { session in
            try checkHybridRekeyAllowed(session: session)
            guard role == .initiator else { throw NoiseHybridRekeyError.wrongRole }
            guard session.pendingSendCipher == nil, session.pendingReceiveCipher == nil else {
                throw NoiseHybridRekeyError.transitionInProgress
            }
            guard session.lastHybridAttempt < UInt32.max else {
                throw NoiseHybridRekeyError.staleAttempt
            }

            let keyPair = try kem.generateKeyPair()
            guard keyPair.publicKey.count == kem.publicKeySize else {
                throw NoiseHybridRekeyError.malformedPacket
            }
            let id = takeRekeyID(session: &session)

            session.lastHybridAttempt += 1
            session.hybridInitiatorAttempt = HybridInitiatorAttempt(
                attempt: session.lastHybridAttempt,
                rekeyID: id,
                suite: kem.suite,
                ciphertextSize: kem.ciphertextSize,
                publicKey: keyPair.publicKey,
                keyPair: keyPair
            )
            return NoiseHybridRekeyInitPacket(
                suite: kem.suite,
                attempt: session.lastHybridAttempt,
                rekeyID: id,
                publicKey: keyPair.publicKey
            ).encode()
        }
    }

    /// Responder step: encapsulates to the initiator's key, stages the new
    /// keys as pending, and returns the `hybridRekeyResponse` packet. The
    /// caller must encrypt the response with the ordinary (old) send keys.
    func respondToHybridRekey(_ packetData: Data, using kem: NoiseHybridKEM) throws -> Data {
        try sessionState.withLock { session in
            let root = try checkHybridRekeyAllowed(session: session)
            guard role == .responder else { throw NoiseHybridRekeyError.wrongRole }
            guard let suite = NoiseHybridRekeyInitPacket.peekSuite(packetData) else {
                throw NoiseHybridRekeyError.malformedPacket
            }
            guard suite == kem.suite else { throw NoiseHybridRekeyError.unsupportedSuite }
            guard let packet = NoiseHybridRekeyInitPacket.decode(
                packetData,
                expectedPublicKeySize: kem.publicKeySize
            ) else {
                throw NoiseHybridRekeyError.malformedPacket
            }
            // Reordered retries must not replace keys the initiator may
            // already be using: answer each attempt number once, in order.
            guard packet.attempt > session.lastHybridAttempt else {
                throw NoiseHybridRekeyError.staleAttempt
            }

            let encapsulation = try kem.encapsulate(to: packet.publicKey)
            guard encapsulation.ciphertext.count == kem.ciphertextSize else {
                throw NoiseHybridRekeyError.malformedPacket
            }
            let transcript = NoiseHybridRekeyKDF.transcriptHash(
                suite: suite,
                attempt: packet.attempt,
                rekeyID: packet.rekeyID,
                publicKey: packet.publicKey,
                ciphertext: encapsulation.ciphertext,
                handshakeHash: session.handshakeHash
            )
            let keys = NoiseHybridRekeyKDF.derive(
                rekeyRoot: root,
                sharedSecret: encapsulation.sharedSecret,
                transcriptHash: transcript
            )

            // An unanswered earlier attempt in this round is superseded.
            discardPendingHybridKeys(session: &session)
            session.pendingSendCipher = NoiseCipherState(
                key: keys.responderToInitiator,
                useExtractedNonce: true
            )
            session.pendingReceiveCipher = NoiseCipherState(
                key: keys.initiatorToResponder,
                useExtractedNonce: true
            )
            session.pendingRekeyID = packet.rekeyID
            session.lastHybridAttempt = packet.attempt

            return NoiseHybridRekeyResponsePacket(
                suite: suite,
                rekeyID: packet.rekeyID,
                ciphertext: encapsulation.ciphertext
            ).encode()
        }
    }

    /// Initiator step 2: decapsulates the response, stages the new keys as
    /// pending, and returns a complete Noise transport ciphertext of the
    /// typed `hybridRekeyConfirm` payload, encrypted under the *new* send
    /// key. Ordinary traffic keeps using the old keys until the responder
    /// proves it holds the new ones, so a failed upgrade never loses data.
    func completeHybridRekey(_ packetData: Data) throws -> Data {
        try sessionState.withLock { session in
            let root = try checkHybridRekeyAllowed(session: session)
            guard role == .initiator else { throw NoiseHybridRekeyError.wrongRole }
            guard let attempt = session.hybridInitiatorAttempt else {
                throw NoiseHybridRekeyError.unexpectedRekeyID
            }
            guard let packet = NoiseHybridRekeyResponsePacket.decode(
                packetData,
                expectedCiphertextSize: attempt.ciphertextSize
            ) else {
                throw NoiseHybridRekeyError.malformedPacket
            }
            guard packet.suite == attempt.suite,
                  packet.rekeyID == attempt.rekeyID else {
                throw NoiseHybridRekeyError.unexpectedRekeyID
            }

            let sharedSecret = try attempt.keyPair.decapsulate(packet.ciphertext)
            let transcript = NoiseHybridRekeyKDF.transcriptHash(
                suite: attempt.suite,
                attempt: attempt.attempt,
                rekeyID: attempt.rekeyID,
                publicKey: attempt.publicKey,
                ciphertext: packet.ciphertext,
                handshakeHash: session.handshakeHash
            )
            let keys = NoiseHybridRekeyKDF.derive(
                rekeyRoot: root,
                sharedSecret: sharedSecret,
                transcriptHash: transcript
            )

            let pendingSend = NoiseCipherState(
                key: keys.initiatorToResponder,
                useExtractedNonce: true
            )
            // Seal the confirmation before committing anything, so a failure
            // here leaves the attempt intact for a retry.
            let confirmation = try encryptHybridConfirm(
                rekeyID: attempt.rekeyID,
                phase: .keysReady,
                with: pendingSend,
                session: &session
            )

            session.hybridInitiatorAttempt = nil
            discardPendingHybridKeys(session: &session)
            session.pendingSendCipher = pendingSend
            session.pendingReceiveCipher = NoiseCipherState(
                key: keys.responderToInitiator,
                useExtractedNonce: true
            )
            session.pendingRekeyID = attempt.rekeyID
            return confirmation
        }
    }

    /// Initiator: forgets an attempt that never got a response, so the
    /// session reads as classical again and a later attempt can start.
    /// Has no effect once a response was processed.
    func abandonHybridRekeyAttempt() {
        sessionState.withLock { session in
            session.hybridInitiatorAttempt = nil
        }
    }

    /// Re-encrypts the initiator's confirmation under the pending send key
    /// (fresh nonce). Returns nil once the upgrade has been promoted.
    func retransmitHybridConfirm() throws -> Data? {
        try sessionState.withLock { session in
            guard case .established = session.state,
                  role == .initiator,
                  let pendingSend = session.pendingSendCipher,
                  let rekeyID = session.pendingRekeyID else {
                return nil
            }
            return try encryptHybridConfirm(
                rekeyID: rekeyID,
                phase: .keysReady,
                with: pendingSend,
                session: &session
            )
        }
    }

    /// True when a decrypted `hybridRekeyConfirm` names the round that is
    /// now active. Peers answer only those, so stale confirmations from an
    /// earlier round never trigger a reply.
    func hybridConfirmMatchesActiveRound(_ packetData: Data) -> Bool {
        sessionState.withLock { session in
            guard let packet = NoiseHybridRekeyConfirmPacket.decode(packetData) else {
                return false
            }
            return packet.rekeyID == session.lastPromotedRekeyID
        }
    }

    func hybridRekeyStatus() -> NoiseHybridRekeyStatus {
        sessionState.withLock { session in
            if session.hybridInitiatorAttempt != nil
                || session.pendingSendCipher != nil
                || session.pendingReceiveCipher != nil {
                return .upgrading
            }
            if session.usesHybridKeys {
                return session.peerSwitchedToHybridKeys ? .hybrid : .upgrading
            }
            return .classical
        }
    }

    private func encryptHybridConfirm(
        rekeyID: Data,
        phase: NoiseHybridRekeyConfirmPacket.Phase,
        with cipher: NoiseCipherState,
        session: inout SessionState
    ) throws -> Data {
        guard !isPastLifetime(session: session) else { throw NoiseSecurityError.sessionExpired }
        guard session.messageCount < NoiseSecurityConstants.maxMessagesPerSession else {
            throw NoiseSecurityError.sessionExhausted
        }
        var plaintext = Data([NoisePayloadType.hybridRekeyConfirm.rawValue])
        plaintext.append(NoiseHybridRekeyConfirmPacket(phase: phase, rekeyID: rekeyID).encode())
        let ciphertext = try cipher.encrypt(plaintext: plaintext)
        session.messageCount += 1
        session.lastActivityTime = Date()
        return ciphertext
    }

    /// Trial decryption across an upgrade: current keys, then the pending
    /// keys (whose first success promotes them), then the retired keys.
    /// Failed AEAD attempts do not change any cipher state.
    private func decryptAcrossHybridTransition(
        _ ciphertext: Data,
        current: NoiseCipherState,
        session: inout SessionState
    ) throws -> Data {
        expireRetiredReceiveKeysIfDue(session: &session)
        guard session.pendingReceiveCipher != nil || session.retiredReceiveCipher != nil else {
            return try current.decrypt(ciphertext: ciphertext)
        }

        let primaryError: Error
        do {
            let plaintext = try current.decrypt(ciphertext: ciphertext)
            noteCurrentKeyTraffic(plaintext, session: &session)
            return plaintext
        } catch {
            primaryError = error
        }

        if let pending = session.pendingReceiveCipher,
           let plaintext = try? pending.decrypt(ciphertext: ciphertext) {
            promotePendingHybridKeys(session: &session)
            noteCurrentKeyTraffic(plaintext, session: &session)
            return plaintext
        }

        if let retired = session.retiredReceiveCipher,
           let plaintext = try? retired.decrypt(ciphertext: ciphertext) {
            // Old-key traffic is still draining (for example a large file
            // whose last fragment just landed): keep the window open.
            if session.retiredReceiveDeadline != .distantFuture {
                session.retiredReceiveDeadline = max(
                    session.retiredReceiveDeadline,
                    clock().addingTimeInterval(NoiseSecurityConstants.hybridRekeyRetiredReceiveGrace)
                )
            }
            return plaintext
        }

        throw primaryError
    }

    private func expireRetiredReceiveKeysIfDue(session: inout SessionState) {
        guard let retired = session.retiredReceiveCipher,
              clock() >= session.retiredReceiveDeadline else {
            return
        }
        retired.clearSensitiveData()
        session.retiredReceiveCipher = nil
    }

    /// Until the peer proves it sends only on the new keys, it may still be
    /// using the old ones, so the retired keys stay valid with no deadline.
    /// Ordinary traffic or a `switched` confirmation is that proof, and
    /// starts the grace window for old-key packets still in flight.
    private func noteCurrentKeyTraffic(_ plaintext: Data, session: inout SessionState) {
        guard !session.peerSwitchedToHybridKeys, session.usesHybridKeys else { return }
        if plaintext.first == NoisePayloadType.hybridRekeyConfirm.rawValue {
            guard let confirm = NoiseHybridRekeyConfirmPacket.decode(Data(plaintext.dropFirst())),
                  confirm.phase == .switched else {
                return
            }
        }
        session.peerSwitchedToHybridKeys = true
        if session.retiredReceiveCipher != nil {
            session.retiredReceiveDeadline = clock().addingTimeInterval(
                NoiseSecurityConstants.hybridRekeyRetiredReceiveGrace
            )
        }
    }

    private func promotePendingHybridKeys(session: inout SessionState) {
        guard let pendingReceive = session.pendingReceiveCipher,
              let pendingSend = session.pendingSendCipher else {
            return
        }

        session.retiredReceiveCipher?.clearSensitiveData()
        session.retiredReceiveCipher = session.receiveCipher
        session.retiredReceiveDeadline = .distantFuture
        session.receiveCipher = pendingReceive
        session.pendingReceiveCipher = nil
        session.sendCipher?.clearSensitiveData()
        session.sendCipher = pendingSend
        session.pendingSendCipher = nil
        session.usesHybridKeys = true
        session.peerSwitchedToHybridKeys = false
        // One upgrade per session: the root has done its job.
        session.hybridRekeyRoot = nil
        session.lastPromotedRekeyID = session.pendingRekeyID
        session.pendingRekeyID = nil
        SecureLogger.info(
            "🛡️ NoiseSession[\(peerID)]: hybrid post-quantum keys active",
            category: .noise
        )
    }

    private func discardPendingHybridKeys(session: inout SessionState) {
        session.pendingSendCipher?.clearSensitiveData()
        session.pendingReceiveCipher?.clearSensitiveData()
        session.pendingSendCipher = nil
        session.pendingReceiveCipher = nil
        session.pendingRekeyID = nil
    }

    private func clearHybridRekeyState(session: inout SessionState) {
        discardPendingHybridKeys(session: &session)
        session.retiredReceiveCipher?.clearSensitiveData()
        session.retiredReceiveCipher = nil
        session.retiredReceiveDeadline = .distantPast
        session.hybridInitiatorAttempt = nil
        session.hybridRekeyRoot = nil
        session.handshakeHash = Data()
        session.lastHybridAttempt = 0
        session.lastPromotedRekeyID = nil
        session.usesHybridKeys = false
        session.peerSwitchedToHybridKeys = false
    }

    /// Shared preconditions for every exchange step. Returns the root.
    @discardableResult
    private func checkHybridRekeyAllowed(session: SessionState) throws -> SymmetricKey {
        guard case .established = session.state else { throw NoiseHybridRekeyError.notEstablished }
        guard !isPastLifetime(session: session) else { throw NoiseHybridRekeyError.sessionExpired }
        guard !session.usesHybridKeys else {
            throw NoiseHybridRekeyError.alreadyUpgraded
        }
        guard let root = session.hybridRekeyRoot else { throw NoiseHybridRekeyError.notEstablished }
        return root
    }

    /// Mirrors the lifetime check in `encrypt`, so an expired session never
    /// seals upgrade traffic the peer would reject.
    private func isPastLifetime(session: SessionState) -> Bool {
        Date().timeIntervalSince(session.sessionStartTime) > NoiseSecurityConstants.sessionTimeout
    }

    private func takeRekeyID(session: inout SessionState) -> Data {
        #if DEBUG
        if let fixed = session.nextRekeyIDForTesting {
            session.nextRekeyIDForTesting = nil
            return fixed
        }
        #endif
        return SymmetricKey(size: SymmetricKeySize(bitCount: NoiseHybridRekeyInitPacket.rekeyIDLength * 8))
            .withUnsafeBytes { Data($0) }
    }

    private func takePredeterminedEphemeralKey(
        session: inout SessionState
    ) -> Curve25519.KeyAgreement.PrivateKey? {
        #if DEBUG
        defer { session.predeterminedEphemeralKeyForTesting = nil }
        return session.predeterminedEphemeralKeyForTesting
        #else
        return nil
        #endif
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
            clearHybridRekeyState(session: &session)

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

    func setPredeterminedEphemeralKeyForTesting(_ key: Curve25519.KeyAgreement.PrivateKey) {
        sessionState.withLock {
            $0.predeterminedEphemeralKeyForTesting = key
        }
    }

    func setNextHybridRekeyIDForTesting(_ rekeyID: Data) {
        sessionState.withLock {
            $0.nextRekeyIDForTesting = rekeyID
        }
    }

    func hybridRekeyRootForTesting() -> Data? {
        sessionState.withLock {
            $0.hybridRekeyRoot?.withUnsafeBytes { Data($0) }
        }
    }

    func handshakeHashForTesting() -> Data {
        sessionState.withLock { $0.handshakeHash }
    }
    #endif
}
