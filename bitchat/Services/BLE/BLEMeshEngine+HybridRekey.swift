import BitFoundation
import BitLogger
import Foundation

/// The initiator's progress through the one hybrid post-quantum upgrade
/// attempt a Noise session gets, keyed to that session's generation so a
/// replaced session never inherits retries from the old one.
struct BLEHybridRekeyAttempt {
    let sessionGeneration: UUID
    var initsSent = 0
    var responseReceived = false
    var confirmsSent = 0
    /// The attempt ended without new keys: no answer arrived, a step failed,
    /// or the user turned the offer off. The session stays classical until
    /// its next handshake.
    var abandoned = false
    /// The keys switched; nothing is left to do for this generation.
    var finished = false
}

/// Lock-backed because session teardown (`noteNoiseSessionCleared`) can run
/// off the engine queue; every method is one whole transition.
final class BLEHybridRekeyAttemptStore: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts: [PeerID: BLEHybridRekeyAttempt] = [:]

    func attempt(for peerID: PeerID) -> BLEHybridRekeyAttempt? {
        lock.withLock { attempts[peerID] }
    }

    /// Starts tracking `generation`. Returns false if this generation
    /// already had its attempt, so each session tries at most once.
    func begin(for peerID: PeerID, generation: UUID) -> Bool {
        lock.withLock {
            if attempts[peerID]?.sessionGeneration == generation { return false }
            attempts[peerID] = BLEHybridRekeyAttempt(sessionGeneration: generation)
            return true
        }
    }

    /// Applies `body` only if the stored attempt is still for `generation`.
    @discardableResult
    func update(
        for peerID: PeerID,
        generation: UUID,
        _ body: (inout BLEHybridRekeyAttempt) -> Bool
    ) -> Bool {
        lock.withLock {
            guard var attempt = attempts[peerID],
                  attempt.sessionGeneration == generation else {
                return false
            }
            let result = body(&attempt)
            attempts[peerID] = attempt
            return result
        }
    }

    func remove(for peerID: PeerID) {
        lock.withLock { _ = attempts.removeValue(forKey: peerID) }
    }

    func removeAll() {
        lock.withLock { attempts.removeAll() }
    }
}

// MARK: - Hybrid Post-Quantum Session Upgrade

extension BLEMeshEngine {
    /// The KEM to use for the upgrade, or nil when the user has not opted in
    /// or this OS has no X-Wing implementation.
    var offeredHybridRekeyKEM: NoiseHybridKEM? {
        hybridRekeyKEMProvider()
    }

    /// Starts the session's one upgrade attempt once the peer has proven,
    /// inside this exact Noise session, that it offers the upgrade. Only the
    /// session's Noise initiator starts, so the two sides never race.
    func startHybridRekeyIfEligible(
        with peerID: PeerID,
        sessionGeneration generation: UUID,
        peerCapabilities: PeerCapabilities
    ) {
        let peerID = peerID.toShort()
        guard peerCapabilities.contains(.hybridPQRekey),
              let kem = offeredHybridRekeyKEM,
              noiseService.sessionRole(for: peerID, sessionGeneration: generation) == .initiator,
              noiseService.hybridRekeyStatus(for: peerID) == .classical,
              hybridRekeyAttempts.begin(for: peerID, generation: generation) else {
            return
        }
        SecureLogger.info(
            "🛡️ Starting hybrid post-quantum upgrade with \(peerID.id.prefix(8))…",
            category: .noise
        )
        sendHybridRekeyInit(to: peerID, sessionGeneration: generation, using: kem)
    }

    /// Applies a change to the post-quantum preference to live sessions.
    /// Each one gets our authenticated state again, so the peer learns
    /// whether we offer the upgrade now; where we are the responder, that
    /// is what lets the initiator start. Where we are the initiator,
    /// turning it on starts the upgrade if this session has not tried yet,
    /// and turning it off stops an attempt that has not exchanged keys yet.
    /// A session that already tried keeps its result until its next
    /// handshake.
    func refreshHybridRekeyPreference() {
        messageQueue.async { [weak self] in
            guard let self, !self.isPanicSuspended else { return }
            let offered = self.offeredHybridRekeyKEM != nil
            for entry in self.privateMediaSessions.currentAuthenticatedStates() {
                let peerID = entry.peerID
                let generation = entry.state.sessionGeneration
                guard self.noiseService.sessionGeneration(for: peerID) == generation,
                      let role = self.noiseService.sessionRole(for: peerID, sessionGeneration: generation) else {
                    continue
                }
                self.emitAuthenticatedPeerStatePacket(to: peerID)
                guard role == .initiator else { continue }
                if offered {
                    self.startHybridRekeyIfEligible(
                        with: peerID,
                        sessionGeneration: generation,
                        peerCapabilities: entry.state.capabilities
                    )
                } else {
                    self.withdrawHybridRekeyAttempt(with: peerID, sessionGeneration: generation)
                }
            }
        }
    }

    /// Consumes a decrypted hybrid rekey control payload. Engine-only. The
    /// payload is bound to the session generation that authenticated it.
    func handleHybridRekeyControl(
        _ type: NoisePayloadType,
        payload: Data,
        from peerID: PeerID,
        sessionGeneration generation: UUID
    ) {
        #if DEBUG
        dispatchPrecondition(condition: .onQueue(messageQueue))
        #endif
        let peerID = peerID.toShort()
        // Only the current established generation sends upgrade replies. A
        // quarantined (receive-only) transport may still promote pending keys
        // while decrypting, which is safe because promotion needs proof that
        // the peer holds them. A reply skipped here is not queued: a later
        // confirmation copy or ordinary traffic finishes the switch, or the
        // session stays classical.
        guard noiseService.sessionGeneration(for: peerID) == generation else { return }

        switch type {
        case .hybridRekeyInit:
            handleHybridRekeyInit(payload, from: peerID, sessionGeneration: generation)
        case .hybridRekeyResponse:
            handleHybridRekeyResponse(payload, from: peerID, sessionGeneration: generation)
        case .hybridRekeyConfirm:
            handleHybridRekeyConfirm(payload, from: peerID, sessionGeneration: generation)
        default:
            return
        }
    }

    // MARK: - Initiator Steps

    private func sendHybridRekeyInit(
        to peerID: PeerID,
        sessionGeneration generation: UUID,
        using kem: NoiseHybridKEM
    ) {
        var initsSent = 0
        let mayAttempt = hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            guard !attempt.responseReceived,
                  !attempt.abandoned,
                  !attempt.finished,
                  attempt.initsSent < TransportConfig.hybridRekeyMaxInitAttempts else {
                return false
            }
            attempt.initsSent += 1
            initsSent = attempt.initsSent
            return true
        }
        guard mayAttempt else { return }

        do {
            let packet = try noiseService.beginHybridRekey(
                with: peerID,
                sessionGeneration: generation,
                using: kem
            )
            sendHybridRekeyControl(.hybridRekeyInit, packet, to: peerID, sessionGeneration: generation)
        } catch {
            SecureLogger.warning(
                "Could not start hybrid upgrade with \(peerID.id.prefix(8))…: \(error)",
                category: .noise
            )
            abandonHybridRekey(with: peerID, sessionGeneration: generation)
            return
        }

        // Each init replaces the key pair, so the wait doubles: a slow link
        // still gets a reply to the newest init back before it is replaced.
        let wait = TransportConfig.hybridRekeyInitWaitSeconds(afterInit: initsSent)
        engineScheduler.schedule(after: wait) { [weak self] in
            guard let self,
                  self.liveHybridRekeyAttempt(for: peerID, generation: generation) != nil else {
                return
            }
            self.continueHybridRekeyInit(to: peerID, sessionGeneration: generation)
        }
    }

    /// Retries an unanswered init, or abandons the attempt once every init
    /// went unanswered.
    private func continueHybridRekeyInit(to peerID: PeerID, sessionGeneration generation: UUID) {
        guard let attempt = hybridRekeyAttempts.attempt(for: peerID),
              attempt.sessionGeneration == generation,
              !attempt.responseReceived,
              !attempt.abandoned,
              !attempt.finished else {
            return
        }
        if attempt.initsSent < TransportConfig.hybridRekeyMaxInitAttempts,
           let kem = offeredHybridRekeyKEM {
            sendHybridRekeyInit(to: peerID, sessionGeneration: generation, using: kem)
        } else {
            abandonHybridRekey(with: peerID, sessionGeneration: generation)
        }
    }

    private func abandonHybridRekey(with peerID: PeerID, sessionGeneration generation: UUID) {
        noiseService.abandonHybridRekeyAttempt(with: peerID, sessionGeneration: generation)
        hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            attempt.abandoned = true
            return true
        }
        SecureLogger.info(
            "Hybrid upgrade with \(peerID.id.prefix(8))… got no response; session stays classical",
            category: .noise
        )
    }

    /// The user turned the offer off: stop an attempt that has not exchanged
    /// keys yet.
    private func withdrawHybridRekeyAttempt(with peerID: PeerID, sessionGeneration generation: UUID) {
        let withdrawn = hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            guard !attempt.responseReceived, !attempt.abandoned, !attempt.finished else { return false }
            attempt.abandoned = true
            return true
        }
        if withdrawn {
            noiseService.abandonHybridRekeyAttempt(with: peerID, sessionGeneration: generation)
        }
    }

    private func handleHybridRekeyResponse(
        _ payload: Data,
        from peerID: PeerID,
        sessionGeneration generation: UUID
    ) {
        guard offeredHybridRekeyKEM != nil else {
            // The user withdrew the offer while the init was in flight.
            withdrawHybridRekeyAttempt(with: peerID, sessionGeneration: generation)
            return
        }
        do {
            let confirmation = try noiseService.completeHybridRekey(
                payload,
                from: peerID,
                sessionGeneration: generation
            )
            hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
                attempt.responseReceived = true
                attempt.confirmsSent = 1
                return true
            }
            broadcastPacket(noiseEncryptedPacket(confirmation, to: peerID))
            scheduleHybridConfirmRetransmit(to: peerID, sessionGeneration: generation)
        } catch {
            SecureLogger.warning(
                "Rejected hybrid upgrade response from \(peerID.id.prefix(8))…: \(error)",
                category: .noise
            )
        }
    }

    private func scheduleHybridConfirmRetransmit(to peerID: PeerID, sessionGeneration generation: UUID) {
        engineScheduler.schedule(after: TransportConfig.hybridRekeyConfirmRetryIntervalSeconds) { [weak self] in
            guard let self,
                  let attempt = self.liveHybridRekeyAttempt(for: peerID, generation: generation),
                  attempt.confirmsSent < TransportConfig.hybridRekeyMaxConfirmTransmissions,
                  self.retransmitHybridConfirm(to: peerID, sessionGeneration: generation) else {
                return
            }
            self.scheduleHybridConfirmRetransmit(to: peerID, sessionGeneration: generation)
        }
    }

    /// Re-sends the initiator's confirmation under the pending key. Returns
    /// false when nothing was sent (keys already switched, or an error).
    private func retransmitHybridConfirm(to peerID: PeerID, sessionGeneration generation: UUID) -> Bool {
        do {
            guard let confirmation = try noiseService.retransmitHybridConfirm(
                to: peerID,
                sessionGeneration: generation
            ) else {
                markHybridRekeyFinished(for: peerID, sessionGeneration: generation)
                return false
            }
            hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
                attempt.confirmsSent += 1
                return true
            }
            broadcastPacket(noiseEncryptedPacket(confirmation, to: peerID))
            return true
        } catch {
            SecureLogger.warning(
                "Could not retransmit hybrid confirmation to \(peerID.id.prefix(8))…: \(error)",
                category: .noise
            )
            return false
        }
    }

    // MARK: - Responder and Shared Steps

    private func handleHybridRekeyInit(
        _ payload: Data,
        from peerID: PeerID,
        sessionGeneration generation: UUID
    ) {
        guard let kem = offeredHybridRekeyKEM else {
            // Not opted in: stay silent. The initiator gives up after its
            // bounded retries and the session simply remains classical.
            SecureLogger.debug(
                "Ignoring hybrid upgrade from \(peerID.id.prefix(8))…: not enabled locally",
                category: .noise
            )
            return
        }
        do {
            let response = try noiseService.respondToHybridRekey(
                payload,
                from: peerID,
                sessionGeneration: generation,
                using: kem
            )
            // The response travels under the old keys; the new ones stay
            // pending until the initiator's confirmation authenticates.
            sendHybridRekeyControl(.hybridRekeyResponse, response, to: peerID, sessionGeneration: generation)
        } catch {
            SecureLogger.warning(
                "Rejected hybrid upgrade init from \(peerID.id.prefix(8))…: \(error)",
                category: .noise
            )
        }
    }

    /// Decryption already promoted any pending keys. Each side then answers
    /// with a `switched` confirmation under its new send key: the responder
    /// to the initiator's `keysReady` (which lets the initiator switch), and
    /// the initiator to the responder's `switched` (which tells the
    /// responder the initiator stopped using the old keys). Nobody answers a
    /// `switched` it received as responder, so the exchange cannot loop.
    private func handleHybridRekeyConfirm(
        _ payload: Data,
        from peerID: PeerID,
        sessionGeneration generation: UUID
    ) {
        guard let confirm = NoiseHybridRekeyConfirmPacket.decode(payload),
              noiseService.hybridConfirmMatchesActiveRound(
                payload,
                from: peerID,
                sessionGeneration: generation
              ) else {
            return
        }
        let role = noiseService.sessionRole(for: peerID, sessionGeneration: generation)
        switch (role, confirm.phase) {
        case (.responder, .keysReady):
            sendSwitchedConfirmation(confirm.rekeyID, to: peerID, sessionGeneration: generation)
        case (.initiator, .switched):
            markHybridRekeyFinished(for: peerID, sessionGeneration: generation)
            sendSwitchedConfirmation(confirm.rekeyID, to: peerID, sessionGeneration: generation)
        default:
            break
        }
        if noiseService.hybridRekeyStatus(for: peerID) == .hybrid {
            SecureLogger.info(
                "🛡️ Hybrid post-quantum session active with \(peerID.id.prefix(8))…",
                category: .noise
            )
        }
    }

    // MARK: - Helpers

    /// The attempt a scheduled step belongs to, while that step should still
    /// run: the attempt is open and its session is the current one. A
    /// replaced or quarantined session ends the timer chain, and the
    /// session stays classical.
    private func liveHybridRekeyAttempt(for peerID: PeerID, generation: UUID) -> BLEHybridRekeyAttempt? {
        guard !isPanicSuspended,
              let attempt = hybridRekeyAttempts.attempt(for: peerID),
              attempt.sessionGeneration == generation,
              !attempt.abandoned,
              !attempt.finished,
              noiseService.sessionGeneration(for: peerID) == generation else {
            return nil
        }
        return attempt
    }

    private func markHybridRekeyFinished(for peerID: PeerID, sessionGeneration generation: UUID) {
        hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            attempt.finished = true
            return true
        }
    }

    private func sendSwitchedConfirmation(
        _ rekeyID: Data,
        to peerID: PeerID,
        sessionGeneration generation: UUID
    ) {
        let reply = NoiseHybridRekeyConfirmPacket(phase: .switched, rekeyID: rekeyID)
        sendHybridRekeyControl(.hybridRekeyConfirm, reply.encode(), to: peerID, sessionGeneration: generation)
    }

    private func sendHybridRekeyControl(
        _ type: NoisePayloadType,
        _ packet: Data,
        to peerID: PeerID,
        sessionGeneration generation: UUID
    ) {
        var typedPayload = Data([type.rawValue])
        typedPayload.append(packet)
        do {
            let ciphertext = try noiseService.encryptHybridRekeyControl(
                typedPayload,
                for: peerID,
                sessionGeneration: generation
            )
            broadcastPacket(noiseEncryptedPacket(ciphertext, to: peerID))
        } catch {
            SecureLogger.warning(
                "Could not send \(type.description) to \(peerID.id.prefix(8))…: \(error)",
                category: .noise
            )
        }
    }
}
