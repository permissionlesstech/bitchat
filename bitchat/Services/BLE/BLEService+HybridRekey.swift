import BitFoundation
import BitLogger
import Foundation

/// Per-peer progress of the opt-in hybrid post-quantum session upgrade on
/// the initiator, keyed to one Noise session generation so a replaced
/// session never inherits retries or retransmissions from the old one.
struct BLEHybridRekeyAttempt {
    let sessionGeneration: UUID
    var initsSent = 0
    var responseReceived = false
    var confirmsSent = 0
    /// Every init went unanswered; the session reads as classical again.
    var abandoned = false
    var restarts = 0
    /// The back-off restart came due while the peer had withdrawn its
    /// offer. The next authenticated peer state that offers it again runs
    /// that restart (still within the restart budget).
    var restartAwaitingOffer = false
    /// The keys switched; nothing is left to do for this generation.
    var finished = false
    /// A scheduled step found the peer unreachable or the session
    /// quarantined and stopped. Peer traffic or a rollback resumes it.
    var paused = false
    /// Names the one live timer chain; a timer from an older chain finds a
    /// different token and stops, so chains never double up.
    var timerToken = UUID()
    /// Set while a confirmation went out recently; peer traffic nudges a
    /// re-send only after the cooldown timer for this token clears it.
    var confirmCooldownToken: UUID?
}

/// Lock-backed because session teardown (`noteNoiseSessionCleared`) can run
/// off the engine queue; every method is one whole transition.
final class BLEHybridRekeyAttemptStore: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts: [PeerID: BLEHybridRekeyAttempt] = [:]

    func attempt(for peerID: PeerID) -> BLEHybridRekeyAttempt? {
        lock.withLock { attempts[peerID] }
    }

    /// Starts tracking `generation`. Returns false while this generation has
    /// an attempt, so repeated peer-state packets start one upgrade. Only a
    /// user action (`allowRestartingAbandoned`) revives an abandoned attempt
    /// outside the bounded restart back-off; its restart count is kept.
    func begin(for peerID: PeerID, generation: UUID, allowRestartingAbandoned: Bool) -> Bool {
        lock.withLock {
            var next = BLEHybridRekeyAttempt(sessionGeneration: generation)
            if let existing = attempts[peerID], existing.sessionGeneration == generation {
                guard existing.abandoned, allowRestartingAbandoned else { return false }
                next.restarts = existing.restarts
            }
            attempts[peerID] = next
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

extension BLEService {
    /// The KEM to use for the upgrade, or nil when the user has not opted in
    /// or this OS has no X-Wing implementation.
    var offeredHybridRekeyKEM: NoiseHybridKEM? {
        hybridRekeyKEMProvider()
    }

    /// Starts the upgrade once the peer has proven, inside this exact Noise
    /// session, that it offers it. Only the session's Noise initiator starts,
    /// so the two sides never race to begin.
    func startHybridRekeyIfEligible(
        with peerID: PeerID,
        sessionGeneration generation: UUID,
        peerCapabilities: PeerCapabilities,
        allowRestartingAbandoned: Bool = false
    ) {
        let peerID = peerID.toShort()
        guard peerCapabilities.contains(.hybridPQRekey),
              let kem = offeredHybridRekeyKEM,
              noiseService.sessionRole(for: peerID, sessionGeneration: generation) == .initiator,
              noiseService.hybridRekeyStatus(for: peerID) == .classical else {
            return
        }
        if !allowRestartingAbandoned,
           let existing = hybridRekeyAttempts.attempt(for: peerID),
           existing.sessionGeneration == generation,
           existing.abandoned,
           existing.restartAwaitingOffer {
            // The peer offers the upgrade again after its back-off restart
            // found the offer withdrawn: run that restart now.
            restartHybridRekey(with: peerID, sessionGeneration: generation)
            return
        }
        guard hybridRekeyAttempts.begin(
                for: peerID,
                generation: generation,
                allowRestartingAbandoned: allowRestartingAbandoned
              ) else {
            return
        }
        SecureLogger.info(
            "🛡️ Starting hybrid post-quantum upgrade with \(peerID.id.prefix(8))…",
            category: .noise
        )
        sendHybridRekeyInit(to: peerID, sessionGeneration: generation, using: kem)
    }

    /// Re-evaluates every authenticated session after the user changes the
    /// post-quantum preference. Turning it on starts the upgrade where we are
    /// the initiator and re-sends our authenticated state where we are the
    /// responder, so the initiator learns the offer. Turning it off re-sends
    /// the state without the offer and stops attempts that have not
    /// exchanged keys yet. Sessions that already switched keep their keys.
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
                let status = self.noiseService.hybridRekeyStatus(for: peerID)
                if offered {
                    switch role {
                    case .initiator:
                        self.startHybridRekeyIfEligible(
                            with: peerID,
                            sessionGeneration: generation,
                            peerCapabilities: entry.state.capabilities,
                            allowRestartingAbandoned: true
                        )
                    case .responder:
                        // Also while pending keys from an unanswered round
                        // remain: the initiator may still hold our earlier
                        // withdrawal and refuse to restart without this.
                        if status != .hybrid {
                            self.emitAuthenticatedPeerStatePacket(to: peerID)
                        }
                    }
                } else {
                    if role == .initiator {
                        self.withdrawHybridRekeyAttempt(with: peerID, sessionGeneration: generation)
                    }
                    if status != .hybrid {
                        self.emitAuthenticatedPeerStatePacket(to: peerID)
                    }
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
        // the peer holds them. After a rollback the initiator's confirmation
        // retransmits and nudges reach the restored session and converge.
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

    /// Called after a ciphertext from `peerID` authenticated and was
    /// dispatched. Traffic proves the link works, so a paused step resumes,
    /// and an initiator still waiting for the responder's answer re-sends
    /// its confirmation (throttled). Engine-only.
    func noteHybridRekeyPeerTraffic(from peerID: PeerID, sessionGeneration generation: UUID) {
        let peerID = peerID.toShort()
        guard let attempt = hybridRekeyAttempts.attempt(for: peerID),
              attempt.sessionGeneration == generation,
              !attempt.finished else {
            return
        }
        if attempt.paused {
            resumeHybridRekey(with: peerID, sessionGeneration: generation)
        } else if attempt.responseReceived, !attempt.abandoned {
            nudgeHybridConfirm(to: peerID, sessionGeneration: generation)
        }
    }

    /// A rolled-back quarantine restores the same session generation; any
    /// step that came due while the transport was receive-only resumes.
    /// Engine-only.
    func resumeHybridRekeyAfterRestore(for peerID: PeerID, sessionGeneration generation: UUID) {
        resumeHybridRekey(with: peerID.toShort(), sessionGeneration: generation)
    }

    /// A verified announce from a peer whose upgrade step paused while it
    /// was out of reach resumes that step. Engine-only and cheap otherwise.
    func resumeHybridRekeyAfterPeerReturned(_ peerID: PeerID) {
        let peerID = peerID.toShort()
        guard let attempt = hybridRekeyAttempts.attempt(for: peerID),
              attempt.paused,
              !attempt.finished,
              attempt.sessionGeneration == noiseService.sessionGeneration(for: peerID) else {
            return
        }
        resumeHybridRekey(with: peerID, sessionGeneration: attempt.sessionGeneration)
    }

    // MARK: - Initiator Steps

    private func sendHybridRekeyInit(
        to peerID: PeerID,
        sessionGeneration generation: UUID,
        using kem: NoiseHybridKEM
    ) {
        var token: UUID?
        let mayAttempt = hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            guard !attempt.responseReceived,
                  !attempt.abandoned,
                  !attempt.finished,
                  attempt.initsSent < TransportConfig.hybridRekeyMaxInitAttempts else {
                return false
            }
            attempt.initsSent += 1
            token = attempt.timerToken
            return true
        }
        guard mayAttempt, let token else { return }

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

        engineScheduler.schedule(after: TransportConfig.hybridRekeyInitRetryIntervalSeconds) { [weak self] in
            guard let self,
                  self.hybridRekeyTimerGate(for: peerID, generation: generation, token: token) != nil else {
                return
            }
            self.continueHybridRekeyInit(to: peerID, sessionGeneration: generation)
        }
    }

    /// Retries an unanswered init, or abandons the attempt once the retry
    /// budget is spent or the user withdrew the offer.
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
        var restartToken: UUID?
        hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            attempt.abandoned = true
            attempt.paused = false
            attempt.timerToken = UUID()
            if attempt.restarts < TransportConfig.hybridRekeyMaxRestartsPerSession {
                restartToken = attempt.timerToken
            }
            return true
        }
        SecureLogger.info(
            "Hybrid upgrade with \(peerID.id.prefix(8))… got no response; session stays classical",
            category: .noise
        )
        guard let restartToken, offeredHybridRekeyKEM != nil else { return }
        engineScheduler.schedule(after: TransportConfig.hybridRekeyRestartBackoffSeconds) { [weak self] in
            guard let self,
                  self.hybridRekeyTimerGate(for: peerID, generation: generation, token: restartToken) != nil else {
                return
            }
            self.restartHybridRekey(with: peerID, sessionGeneration: generation)
        }
    }

    /// The user turned the offer off: stop an attempt that has not exchanged
    /// keys yet, with no automatic restart.
    private func withdrawHybridRekeyAttempt(with peerID: PeerID, sessionGeneration generation: UUID) {
        let withdrawn = hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            guard !attempt.responseReceived, !attempt.finished else { return false }
            attempt.abandoned = true
            attempt.paused = false
            attempt.restarts = TransportConfig.hybridRekeyMaxRestartsPerSession
            attempt.timerToken = UUID()
            return true
        }
        if withdrawn {
            noiseService.abandonHybridRekeyAttempt(with: peerID, sessionGeneration: generation)
        }
    }

    private func restartHybridRekey(with peerID: PeerID, sessionGeneration generation: UUID) {
        guard let kem = offeredHybridRekeyKEM,
              noiseService.sessionRole(for: peerID, sessionGeneration: generation) == .initiator,
              noiseService.hybridRekeyStatus(for: peerID) == .classical else {
            return
        }
        guard privateMediaSessions.authenticatedCapabilities(for: peerID, generation: generation)?
                .contains(.hybridPQRekey) == true else {
            // Withdrawn for now: keep the restart (and its budget) until the
            // peer's authenticated state offers the upgrade again.
            hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
                guard attempt.abandoned,
                      attempt.restarts < TransportConfig.hybridRekeyMaxRestartsPerSession else {
                    return false
                }
                attempt.restartAwaitingOffer = true
                return true
            }
            return
        }
        let restarted = hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            guard attempt.abandoned,
                  attempt.restarts < TransportConfig.hybridRekeyMaxRestartsPerSession else {
                return false
            }
            attempt.restarts += 1
            attempt.abandoned = false
            attempt.restartAwaitingOffer = false
            attempt.initsSent = 0
            attempt.timerToken = UUID()
            return true
        }
        guard restarted else { return }
        sendHybridRekeyInit(to: peerID, sessionGeneration: generation, using: kem)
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
            var token: UUID?
            hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
                attempt.responseReceived = true
                attempt.confirmsSent = 1
                attempt.paused = false
                attempt.timerToken = UUID()
                token = attempt.timerToken
                return true
            }
            broadcastPacket(noiseEncryptedPacket(confirmation, to: peerID))
            startHybridConfirmCooldown(for: peerID, sessionGeneration: generation)
            if let token {
                scheduleHybridConfirmRetransmit(to: peerID, sessionGeneration: generation, token: token)
            }
        } catch {
            SecureLogger.warning(
                "Rejected hybrid upgrade response from \(peerID.id.prefix(8))…: \(error)",
                category: .noise
            )
        }
    }

    private func scheduleHybridConfirmRetransmit(
        to peerID: PeerID,
        sessionGeneration generation: UUID,
        token: UUID
    ) {
        engineScheduler.schedule(after: TransportConfig.hybridRekeyConfirmRetryIntervalSeconds) { [weak self] in
            guard let self,
                  let attempt = self.hybridRekeyTimerGate(for: peerID, generation: generation, token: token),
                  attempt.confirmsSent < TransportConfig.hybridRekeyMaxConfirmTransmissions else {
                return
            }
            guard self.retransmitHybridConfirm(to: peerID, sessionGeneration: generation, countsTowardBudget: true) else {
                return
            }
            self.scheduleHybridConfirmRetransmit(to: peerID, sessionGeneration: generation, token: token)
        }
    }

    private func nudgeHybridConfirm(to peerID: PeerID, sessionGeneration generation: UUID) {
        guard noiseService.sessionGeneration(for: peerID) == generation else { return }
        let due = hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            attempt.responseReceived
                && !attempt.finished
                && !attempt.paused
                && attempt.confirmCooldownToken == nil
        }
        guard due else { return }
        retransmitHybridConfirm(to: peerID, sessionGeneration: generation, countsTowardBudget: false)
    }

    /// Blocks nudged re-sends for one nudge interval after any confirmation.
    private func startHybridConfirmCooldown(for peerID: PeerID, sessionGeneration generation: UUID) {
        let cooldown = UUID()
        hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            attempt.confirmCooldownToken = cooldown
            return true
        }
        engineScheduler.schedule(after: TransportConfig.hybridRekeyConfirmNudgeIntervalSeconds) { [weak self] in
            self?.hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
                guard attempt.confirmCooldownToken == cooldown else { return false }
                attempt.confirmCooldownToken = nil
                return true
            }
        }
    }

    /// Re-sends the initiator's confirmation under the pending key. Returns
    /// false when nothing was sent (keys already switched, or an error).
    @discardableResult
    private func retransmitHybridConfirm(
        to peerID: PeerID,
        sessionGeneration generation: UUID,
        countsTowardBudget: Bool
    ) -> Bool {
        do {
            guard let confirmation = try noiseService.retransmitHybridConfirm(
                to: peerID,
                sessionGeneration: generation
            ) else {
                markHybridRekeyFinished(for: peerID, sessionGeneration: generation)
                return false
            }
            if countsTowardBudget {
                hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
                    attempt.confirmsSent += 1
                    return true
                }
            }
            broadcastPacket(noiseEncryptedPacket(confirmation, to: peerID))
            startHybridConfirmCooldown(for: peerID, sessionGeneration: generation)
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

    /// Common gate for every scheduled step: returns the attempt when the
    /// step should run now. A quarantined session or an unreachable peer
    /// pauses the attempt instead of spending its budget; a replaced session
    /// or a newer timer chain simply ends this one.
    private func hybridRekeyTimerGate(
        for peerID: PeerID,
        generation: UUID,
        token: UUID
    ) -> BLEHybridRekeyAttempt? {
        guard !isPanicSuspended,
              let attempt = hybridRekeyAttempts.attempt(for: peerID),
              attempt.sessionGeneration == generation,
              attempt.timerToken == token,
              !attempt.finished else {
            return nil
        }
        let currentGeneration = noiseService.sessionGeneration(for: peerID)
        if currentGeneration == generation, isPeerReachable(peerID) {
            return attempt
        }
        if currentGeneration == nil || currentGeneration == generation {
            hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
                guard attempt.timerToken == token else { return false }
                attempt.paused = true
                return true
            }
        }
        return nil
    }

    private func resumeHybridRekey(with peerID: PeerID, sessionGeneration generation: UUID) {
        guard !isPanicSuspended,
              noiseService.sessionGeneration(for: peerID) == generation,
              isPeerReachable(peerID) else {
            return
        }
        enum Step { case restart, confirm, initiate }
        var step: Step?
        var token: UUID?
        hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            guard attempt.paused, !attempt.finished else { return false }
            attempt.paused = false
            attempt.timerToken = UUID()
            token = attempt.timerToken
            if attempt.abandoned {
                step = attempt.restarts < TransportConfig.hybridRekeyMaxRestartsPerSession ? .restart : nil
            } else if attempt.responseReceived {
                step = .confirm
            } else {
                step = .initiate
            }
            return true
        }
        switch step {
        case .restart:
            restartHybridRekey(with: peerID, sessionGeneration: generation)
        case .confirm:
            if retransmitHybridConfirm(to: peerID, sessionGeneration: generation, countsTowardBudget: false),
               let token {
                scheduleHybridConfirmRetransmit(to: peerID, sessionGeneration: generation, token: token)
            }
        case .initiate:
            continueHybridRekeyInit(to: peerID, sessionGeneration: generation)
        case nil:
            return
        }
    }

    private func markHybridRekeyFinished(for peerID: PeerID, sessionGeneration generation: UUID) {
        hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            attempt.finished = true
            attempt.paused = false
            attempt.timerToken = UUID()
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
