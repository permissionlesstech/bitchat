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
import os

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
    private var state: NoiseSessionState = .uninitialized
    private var handshakeState: NoiseHandshakeState?
    private var sendCipher: NoiseCipherState?
    private var receiveCipher: NoiseCipherState?

    // Lifecycle & security limits (confined to sessionQueue)
    private var messageCount: UInt64 = 0
    private var sessionStartTime = Date()
    private var lastActivityTime = Date()

    // Keys
    private let localStaticKey: Curve25519.KeyAgreement.PrivateKey
    private var remoteStaticPublicKey: Curve25519.KeyAgreement.PublicKey?

    // Hybrid post-quantum rekey (confined to sessionLock). See
    // NoiseHybridRekey.swift for the protocol and key schedule.
    private struct HybridInitiatorAttempt {
        let attempt: UInt32
        let rekeyID: Data
        let suite: UInt8
        let ciphertextSize: Int
        let publicKey: Data
        let keyPair: NoiseHybridKEMKeyPair
    }
    /// Root secret for the hybrid rekey: the third XX `Split()` output.
    /// Wiped when the upgraded keys are promoted (one upgrade per session).
    private var hybridRekeyRoot: SymmetricKey?
    private var handshakeHash = Data()
    private var hybridInitiatorAttempt: HybridInitiatorAttempt?
    private var lastHybridAttempt: UInt32 = 0
    /// New keys not yet proven by the peer. The first ciphertext that
    /// authenticates under `pendingReceiveCipher` promotes both.
    private var pendingSendCipher: NoiseCipherState?
    private var pendingReceiveCipher: NoiseCipherState?
    /// Rekey ID of the pending round, and of the last promoted round.
    private var pendingRekeyID: Data?
    private var lastPromotedRekeyID: Data?
    /// The replaced receive keys, kept briefly for reordered mesh packets.
    private var retiredReceiveCipher: NoiseCipherState?
    private var retiredReceiveDeadline = Date.distantPast
    private var sendUsesHybridKeys = false
    private var receiveUsesHybridKeys = false
    /// The peer proved it sends only on the current (hybrid) keys: it sent
    /// ordinary traffic or a `switched` confirmation under them.
    private var peerSwitchedToHybridKeys = false
    /// Clock for the retired-key grace window (injectable for tests).
    private let clock: () -> Date
    #if DEBUG
    /// Known-answer tests pin the next handshake ephemeral and rekey ID.
    private var predeterminedEphemeralKeyForTesting: Curve25519.KeyAgreement.PrivateKey?
    private var nextRekeyIDForTesting: Data?
    #endif

    // Thread safety: OSAllocatedUnfairLock (~15ns vs ~250-500ns for DispatchQueue.sync(.barrier))
    private let sessionLock = OSAllocatedUnfairLock()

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
        self.remoteStaticPublicKey = remoteStaticKey
        self.clock = clock
    }

    // MARK: - Handshake

    func startHandshake() throws -> Data {
        return try sessionLock.withLock {
            guard case .uninitialized = state else {
                throw NoiseSessionError.invalidState
            }

            // For XX pattern, we don't need remote static key upfront
            handshakeState = NoiseHandshakeState(
                role: role,
                pattern: .XX,
                keychain: keychain,
                localStaticKey: localStaticKey,
                remoteStaticKey: nil,
                predeterminedEphemeralKey: takePredeterminedEphemeralKeyLocked()
            )

            state = .handshaking

            // Only initiator writes the first message
            if role == .initiator {
                guard let handshake = handshakeState else {
                    throw NoiseSessionError.invalidState
                }
                let message = try handshake.writeMessage()
                return message
            } else {
                // Responder doesn't send first message in XX pattern
                return Data()
            }
        }
    }

    func processHandshakeMessage(_ message: Data) throws -> Data? {
        return try sessionLock.withLock {
            SecureLogger.debug("NoiseSession[\(peerID)]: Processing handshake message, current state: \(state), role: \(role)")

            // Initialize handshake state if needed (for responders)
            if state == .uninitialized && role == .responder {
                handshakeState = NoiseHandshakeState(
                    role: role,
                    pattern: .XX,
                    keychain: keychain,
                    localStaticKey: localStaticKey,
                    remoteStaticKey: nil,
                    predeterminedEphemeralKey: takePredeterminedEphemeralKeyLocked()
                )
                state = .handshaking
                SecureLogger.debug("NoiseSession[\(peerID)]: Initialized handshake state for responder")
            }

            guard case .handshaking = state, let handshake = handshakeState else {
                throw NoiseSessionError.invalidState
            }

            // Process incoming message
            _ = try handshake.readMessage(message)
            SecureLogger.debug("NoiseSession[\(peerID)]: Read handshake message, checking if complete")

            // Check if handshake is complete
            if handshake.isHandshakeComplete() {
                try completeHandshake(handshake)
                return nil
            } else {
                // Generate response
                let response = try handshake.writeMessage()
                SecureLogger.debug("NoiseSession[\(peerID)]: Generated handshake response of size \(response.count)")

                // Check if handshake is complete after writing
                if handshake.isHandshakeComplete() {
                    try completeHandshake(handshake)
                }

                return response
            }
        }
    }

    private func completeHandshake(_ handshake: NoiseHandshakeState) throws {
        let transport = try handshake.getTransportCiphersWithRekeyRoot(useExtractedNonce: true)
        sendCipher = transport.send
        receiveCipher = transport.receive
        hybridRekeyRoot = transport.rekeyRoot
        handshakeHash = transport.handshakeHash
        remoteStaticPublicKey = handshake.getRemoteStaticPublicKey()
        state = .established
        handshakeState = nil
        SecureLogger.debug("NoiseSession[\(peerID)]: Handshake complete, transitioning to established")
        SecureLogger.info(.handshakeCompleted(peerID: peerID.id))
    }

    // MARK: - Transport

    func encrypt(_ plaintext: Data) throws -> Data {
        return try sessionLock.withLock {
            let now = Date()
            if now.timeIntervalSince(sessionStartTime) > NoiseSecurityConstants.sessionTimeout {
                throw NoiseSecurityError.sessionExpired
            }
            if messageCount >= NoiseSecurityConstants.maxMessagesPerSession {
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

            guard case .established = state, let cipher = sendCipher else {
                throw NoiseSessionError.notEstablished
            }

            let encrypted = try cipher.encrypt(plaintext: plaintext)
            messageCount += 1
            lastActivityTime = now
            return encrypted
        }
    }

    func decrypt(_ ciphertext: Data) throws -> Data {
        return try sessionLock.withLock {
            let now = Date()
            if now.timeIntervalSince(sessionStartTime) > NoiseSecurityConstants.sessionTimeout {
                throw NoiseSecurityError.sessionExpired
            }

            // The payload type is encrypted, so a large candidate can only be
            // bounded here; `NoiseEncryptionService.decrypt` authenticates it and
            // then requires the resulting type to be `.privateFile`.
            guard NoiseSecurityValidator.validateCiphertextSize(ciphertext)
                    || NoiseSecurityValidator.validatePrivateFileCiphertextSize(ciphertext) else {
                throw NoiseSecurityError.messageTooLarge
            }

            guard case .established = state, let cipher = receiveCipher else {
                throw NoiseSessionError.notEstablished
            }

            let decrypted = try decryptAcrossHybridTransitionLocked(
                ciphertext,
                current: cipher
            )
            lastActivityTime = now
            return decrypted
        }
    }

    func needsRenegotiation() -> Bool {
        sessionLock.withLock {
            let messageThreshold = UInt64(Double(NoiseSecurityConstants.maxMessagesPerSession) * 0.9)
            if messageCount >= messageThreshold {
                return true
            }

            let now = Date()
            if now.timeIntervalSince(lastActivityTime) > NoiseSecurityConstants.sessionTimeout {
                return true
            }

            // A session that never goes idle keeps refreshing lastActivityTime forever,
            // so check sessionStartTime at 90% of sessionTimeout to give the periodic
            // rekey check room to rotate keys before encrypt/decrypt start throwing
            // sessionExpired.
            if now.timeIntervalSince(sessionStartTime) > NoiseSecurityConstants.sessionTimeout * 0.9 {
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
        try sessionLock.withLock {
            try checkHybridRekeyAllowedLocked()
            guard role == .initiator else { throw NoiseHybridRekeyError.wrongRole }
            guard pendingSendCipher == nil, pendingReceiveCipher == nil else {
                throw NoiseHybridRekeyError.transitionInProgress
            }
            guard lastHybridAttempt < UInt32.max else {
                throw NoiseHybridRekeyError.staleAttempt
            }

            let keyPair = try kem.generateKeyPair()
            guard keyPair.publicKey.count == kem.publicKeySize else {
                throw NoiseHybridRekeyError.malformedPacket
            }
            let id = takeRekeyIDLocked()

            lastHybridAttempt += 1
            hybridInitiatorAttempt = HybridInitiatorAttempt(
                attempt: lastHybridAttempt,
                rekeyID: id,
                suite: kem.suite,
                ciphertextSize: kem.ciphertextSize,
                publicKey: keyPair.publicKey,
                keyPair: keyPair
            )
            return NoiseHybridRekeyInitPacket(
                suite: kem.suite,
                attempt: lastHybridAttempt,
                rekeyID: id,
                publicKey: keyPair.publicKey
            ).encode()
        }
    }

    /// Responder step: encapsulates to the initiator's key, stages the new
    /// keys as pending, and returns the `hybridRekeyResponse` packet. The
    /// caller must encrypt the response with the ordinary (old) send keys.
    func respondToHybridRekey(_ packetData: Data, using kem: NoiseHybridKEM) throws -> Data {
        try sessionLock.withLock {
            let root = try checkHybridRekeyAllowedLocked()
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
            guard packet.attempt > lastHybridAttempt else {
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
                handshakeHash: handshakeHash
            )
            let keys = NoiseHybridRekeyKDF.derive(
                rekeyRoot: root,
                sharedSecret: encapsulation.sharedSecret,
                transcriptHash: transcript
            )

            // An unanswered earlier attempt in this round is superseded.
            discardPendingHybridKeysLocked()
            pendingSendCipher = NoiseCipherState(
                key: keys.responderToInitiator,
                useExtractedNonce: true
            )
            pendingReceiveCipher = NoiseCipherState(
                key: keys.initiatorToResponder,
                useExtractedNonce: true
            )
            pendingRekeyID = packet.rekeyID
            lastHybridAttempt = packet.attempt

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
        try sessionLock.withLock {
            let root = try checkHybridRekeyAllowedLocked()
            guard role == .initiator else { throw NoiseHybridRekeyError.wrongRole }
            guard let attempt = hybridInitiatorAttempt else {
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
                handshakeHash: handshakeHash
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
            let confirmation = try encryptHybridConfirmLocked(
                rekeyID: attempt.rekeyID,
                phase: .keysReady,
                with: pendingSend
            )

            hybridInitiatorAttempt = nil
            discardPendingHybridKeysLocked()
            pendingSendCipher = pendingSend
            pendingReceiveCipher = NoiseCipherState(
                key: keys.responderToInitiator,
                useExtractedNonce: true
            )
            pendingRekeyID = attempt.rekeyID
            return confirmation
        }
    }

    /// Initiator: forgets an attempt that never got a response, so the
    /// session reads as classical again and a later attempt can start.
    /// Has no effect once a response was processed.
    func abandonHybridRekeyAttempt() {
        sessionLock.withLock {
            hybridInitiatorAttempt = nil
        }
    }

    /// Re-encrypts the initiator's confirmation under the pending send key
    /// (fresh nonce). Returns nil once the upgrade has been promoted.
    func retransmitHybridConfirm() throws -> Data? {
        try sessionLock.withLock {
            guard case .established = state,
                  role == .initiator,
                  let pendingSend = pendingSendCipher,
                  let rekeyID = pendingRekeyID else {
                return nil
            }
            return try encryptHybridConfirmLocked(rekeyID: rekeyID, phase: .keysReady, with: pendingSend)
        }
    }

    /// True when a decrypted `hybridRekeyConfirm` names the round that is
    /// now active. Peers answer only those, so stale confirmations from an
    /// earlier round never trigger a reply.
    func hybridConfirmMatchesActiveRound(_ packetData: Data) -> Bool {
        sessionLock.withLock {
            guard let packet = NoiseHybridRekeyConfirmPacket.decode(packetData) else {
                return false
            }
            return packet.rekeyID == lastPromotedRekeyID
        }
    }

    func hybridRekeyStatus() -> NoiseHybridRekeyStatus {
        sessionLock.withLock {
            if hybridInitiatorAttempt != nil
                || pendingSendCipher != nil
                || pendingReceiveCipher != nil {
                return .upgrading
            }
            if sendUsesHybridKeys && receiveUsesHybridKeys && peerSwitchedToHybridKeys {
                return .hybrid
            }
            if sendUsesHybridKeys || receiveUsesHybridKeys {
                return .upgrading
            }
            return .classical
        }
    }

    private func encryptHybridConfirmLocked(
        rekeyID: Data,
        phase: NoiseHybridRekeyConfirmPacket.Phase,
        with cipher: NoiseCipherState
    ) throws -> Data {
        guard !isPastLifetimeLocked() else { throw NoiseSecurityError.sessionExpired }
        guard messageCount < NoiseSecurityConstants.maxMessagesPerSession else {
            throw NoiseSecurityError.sessionExhausted
        }
        var plaintext = Data([NoisePayloadType.hybridRekeyConfirm.rawValue])
        plaintext.append(NoiseHybridRekeyConfirmPacket(phase: phase, rekeyID: rekeyID).encode())
        let ciphertext = try cipher.encrypt(plaintext: plaintext)
        messageCount += 1
        lastActivityTime = Date()
        return ciphertext
    }

    /// Trial decryption across an upgrade: current keys, then the pending
    /// keys (whose first success promotes them), then the retired keys.
    /// Failed AEAD attempts do not change any cipher state.
    private func decryptAcrossHybridTransitionLocked(
        _ ciphertext: Data,
        current: NoiseCipherState
    ) throws -> Data {
        expireRetiredReceiveKeysIfDueLocked()
        guard pendingReceiveCipher != nil || retiredReceiveCipher != nil else {
            return try current.decrypt(ciphertext: ciphertext)
        }

        let primaryError: Error
        do {
            let plaintext = try current.decrypt(ciphertext: ciphertext)
            noteCurrentKeyTrafficLocked(plaintext)
            return plaintext
        } catch {
            primaryError = error
        }

        if let pending = pendingReceiveCipher,
           let plaintext = try? pending.decrypt(ciphertext: ciphertext) {
            promotePendingHybridKeysLocked()
            noteCurrentKeyTrafficLocked(plaintext)
            return plaintext
        }

        if let retired = retiredReceiveCipher,
           let plaintext = try? retired.decrypt(ciphertext: ciphertext) {
            // Old-key traffic is still draining (for example a large file
            // whose last fragment just landed): keep the window open.
            if retiredReceiveDeadline != .distantFuture {
                retiredReceiveDeadline = max(
                    retiredReceiveDeadline,
                    clock().addingTimeInterval(NoiseSecurityConstants.hybridRekeyRetiredReceiveGrace)
                )
            }
            return plaintext
        }

        throw primaryError
    }

    private func expireRetiredReceiveKeysIfDueLocked() {
        guard let retired = retiredReceiveCipher,
              clock() >= retiredReceiveDeadline else {
            return
        }
        retired.clearSensitiveData()
        retiredReceiveCipher = nil
    }

    /// Until the peer proves it sends only on the new keys, it may still be
    /// using the old ones, so the retired keys stay valid with no deadline.
    /// Ordinary traffic or a `switched` confirmation is that proof, and
    /// starts the grace window for old-key packets still in flight.
    private func noteCurrentKeyTrafficLocked(_ plaintext: Data) {
        guard !peerSwitchedToHybridKeys, receiveUsesHybridKeys else { return }
        if plaintext.first == NoisePayloadType.hybridRekeyConfirm.rawValue {
            guard let confirm = NoiseHybridRekeyConfirmPacket.decode(Data(plaintext.dropFirst())),
                  confirm.phase == .switched else {
                return
            }
        }
        peerSwitchedToHybridKeys = true
        if retiredReceiveCipher != nil {
            retiredReceiveDeadline = clock().addingTimeInterval(
                NoiseSecurityConstants.hybridRekeyRetiredReceiveGrace
            )
        }
    }

    private func promotePendingHybridKeysLocked() {
        guard let pendingReceive = pendingReceiveCipher else { return }

        retiredReceiveCipher?.clearSensitiveData()
        retiredReceiveCipher = receiveCipher
        retiredReceiveDeadline = .distantFuture
        receiveCipher = pendingReceive
        pendingReceiveCipher = nil
        receiveUsesHybridKeys = true
        peerSwitchedToHybridKeys = false

        if let pendingSend = pendingSendCipher {
            sendCipher?.clearSensitiveData()
            sendCipher = pendingSend
            pendingSendCipher = nil
            sendUsesHybridKeys = true
        }
        // One upgrade per session: the root has done its job.
        hybridRekeyRoot = nil
        lastPromotedRekeyID = pendingRekeyID
        pendingRekeyID = nil
        SecureLogger.info(
            "🛡️ NoiseSession[\(peerID)]: hybrid post-quantum keys active",
            category: .noise
        )
    }

    private func discardPendingHybridKeysLocked() {
        pendingSendCipher?.clearSensitiveData()
        pendingReceiveCipher?.clearSensitiveData()
        pendingSendCipher = nil
        pendingReceiveCipher = nil
        pendingRekeyID = nil
    }

    private func clearHybridRekeyStateLocked() {
        discardPendingHybridKeysLocked()
        retiredReceiveCipher?.clearSensitiveData()
        retiredReceiveCipher = nil
        retiredReceiveDeadline = .distantPast
        hybridInitiatorAttempt = nil
        hybridRekeyRoot = nil
        handshakeHash = Data()
        lastHybridAttempt = 0
        lastPromotedRekeyID = nil
        sendUsesHybridKeys = false
        receiveUsesHybridKeys = false
        peerSwitchedToHybridKeys = false
    }

    /// Shared preconditions for every exchange step. Returns the root.
    @discardableResult
    private func checkHybridRekeyAllowedLocked() throws -> SymmetricKey {
        guard case .established = state else { throw NoiseHybridRekeyError.notEstablished }
        guard !isPastLifetimeLocked() else { throw NoiseHybridRekeyError.sessionExpired }
        guard !sendUsesHybridKeys, !receiveUsesHybridKeys else {
            throw NoiseHybridRekeyError.alreadyUpgraded
        }
        guard let root = hybridRekeyRoot else { throw NoiseHybridRekeyError.notEstablished }
        return root
    }

    /// Mirrors the lifetime check in `encrypt`, so an expired session never
    /// seals upgrade traffic the peer would reject.
    private func isPastLifetimeLocked() -> Bool {
        Date().timeIntervalSince(sessionStartTime) > NoiseSecurityConstants.sessionTimeout
    }

    private func takeRekeyIDLocked() -> Data {
        #if DEBUG
        if let fixed = nextRekeyIDForTesting {
            nextRekeyIDForTesting = nil
            return fixed
        }
        #endif
        return SymmetricKey(size: SymmetricKeySize(bitCount: NoiseHybridRekeyInitPacket.rekeyIDLength * 8))
            .withUnsafeBytes { Data($0) }
    }

    private func takePredeterminedEphemeralKeyLocked() -> Curve25519.KeyAgreement.PrivateKey? {
        #if DEBUG
        defer { predeterminedEphemeralKeyForTesting = nil }
        return predeterminedEphemeralKeyForTesting
        #else
        return nil
        #endif
    }

    // MARK: - State Management

    func getState() -> NoiseSessionState {
        return sessionLock.withLock {
            return state
        }
    }

    func isEstablished() -> Bool {
        return sessionLock.withLock {
            if case .established = state {
                return true
            }
            return false
        }
    }

    func getRemoteStaticPublicKey() -> Curve25519.KeyAgreement.PublicKey? {
        return sessionLock.withLock {
            return remoteStaticPublicKey
        }
    }

    func reset() {
        sessionLock.withLock {
            let wasEstablished = state == .established
            state = .uninitialized
            handshakeState = nil
            messageCount = 0
            let now = Date()
            sessionStartTime = now
            lastActivityTime = now

            // Clear sensitive cipher states
            sendCipher?.clearSensitiveData()
            receiveCipher?.clearSensitiveData()
            sendCipher = nil
            receiveCipher = nil
            clearHybridRekeyStateLocked()

            if wasEstablished {
                SecureLogger.info(.sessionExpired(peerID: peerID.id))
            }
        }
    }

    // MARK: - Testing Support
    #if DEBUG
    func setLastActivityTimeForTesting(_ date: Date) {
        sessionLock.withLock {
            lastActivityTime = date
        }
    }

    func setMessageCountForTesting(_ count: UInt64) {
        sessionLock.withLock {
            messageCount = count
        }
    }

    func setSessionStartTimeForTesting(_ date: Date) {
        sessionLock.withLock {
            sessionStartTime = date
        }
    }

    func setPredeterminedEphemeralKeyForTesting(_ key: Curve25519.KeyAgreement.PrivateKey) {
        sessionLock.withLock {
            predeterminedEphemeralKeyForTesting = key
        }
    }

    func setNextHybridRekeyIDForTesting(_ rekeyID: Data) {
        sessionLock.withLock {
            nextRekeyIDForTesting = rekeyID
        }
    }

    func hybridRekeyRootForTesting() -> Data? {
        sessionLock.withLock {
            hybridRekeyRoot?.withUnsafeBytes { Data($0) }
        }
    }

    func handshakeHashForTesting() -> Data {
        sessionLock.withLock { handshakeHash }
    }
    #endif
}
