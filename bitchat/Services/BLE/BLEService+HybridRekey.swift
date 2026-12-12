import BitFoundation
import BitLogger
import Foundation

/// Per-peer progress of the opt-in hybrid post-quantum session upgrade,
/// keyed to one Noise session generation so a replaced session never
/// inherits retries or retransmissions from the old one.
struct BLEHybridRekeyAttempt {
    let sessionGeneration: UUID
    var initsSent = 0
    var responseReceived = false
    var confirmsSent = 0
    /// Every init went unanswered; the session reads as classical again.
    var abandoned = false
    var restarts = 0
}

/// Lock-backed because session teardown (`noteNoiseSessionCleared`) can run
/// off the engine queue; every method is one whole transition.
final class BLEHybridRekeyAttemptStore: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts: [PeerID: BLEHybridRekeyAttempt] = [:]

    func attempt(for peerID: PeerID) -> BLEHybridRekeyAttempt? {
        lock.withLock { attempts[peerID] }
    }

    /// Starts tracking `generation`. Returns false while an attempt for this
    /// generation is live, so repeated peer-state echoes start one upgrade.
    /// An abandoned attempt may start again (keeping its restart count).
    func begin(for peerID: PeerID, generation: UUID) -> Bool {
        lock.withLock {
            var next = BLEHybridRekeyAttempt(sessionGeneration: generation)
            if let existing = attempts[peerID], existing.sessionGeneration == generation {
                guard existing.abandoned else { return false }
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

/// Lets the app layer re-evaluate live sessions when the user toggles the
/// post-quantum preference.
protocol HybridPostQuantumTransport: AnyObject {
    func refreshHybridRekeyPreference()
}

// MARK: - Hybrid Post-Quantum Session Upgrade

extension BLEService: HybridPostQuantumTransport {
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

    /// Re-evaluates every authenticated session after the user changes the
    /// post-quantum preference. As initiator we can start right away; as
    /// responder we re-send our authenticated state so the initiator learns
    /// that we now offer the upgrade.
    func refreshHybridRekeyPreference() {
        messageQueue.async { [weak self] in
            guard let self, !self.isPanicSuspended, self.offeredHybridRekeyKEM != nil else { return }
            for entry in self.privateMediaSessions.currentAuthenticatedStates() {
                let peerID = entry.peerID
                let generation = entry.state.sessionGeneration
                guard self.noiseService.sessionGeneration(for: peerID) == generation else { continue }
                switch self.noiseService.sessionRole(for: peerID, sessionGeneration: generation) {
                case .initiator:
                    self.startHybridRekeyIfEligible(
                        with: peerID,
                        sessionGeneration: generation,
                        peerCapabilities: entry.state.capabilities
                    )
                case .responder:
                    if self.noiseService.hybridRekeyStatus(for: peerID) == .classical {
                        self.emitAuthenticatedPeerStatePacket(to: peerID)
                    }
                case nil:
                    continue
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
        // the peer holds them; after a rollback, ordinary traffic converges.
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

    /// A rolled-back quarantine restores the same session generation, but
    /// its retry timers stopped while the transport was receive-only.
    /// Engine-only.
    func resumeHybridRekeyAfterRestore(for peerID: PeerID, sessionGeneration generation: UUID) {
        let peerID = peerID.toShort()
        guard let attempt = hybridRekeyAttempts.attempt(for: peerID),
              attempt.sessionGeneration == generation,
              !attempt.abandoned else {
            return
        }
        if attempt.responseReceived {
            scheduleHybridConfirmRetransmit(to: peerID, sessionGeneration: generation)
        } else {
            continueHybridRekeyInit(to: peerID, sessionGeneration: generation)
        }
    }

    // MARK: - Steps

    private func sendHybridRekeyInit(
        to peerID: PeerID,
        sessionGeneration generation: UUID,
        using kem: NoiseHybridKEM
    ) {
        let mayAttempt = hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            guard !attempt.responseReceived,
                  !attempt.abandoned,
                  attempt.initsSent < TransportConfig.hybridRekeyMaxInitAttempts else {
                return false
            }
            attempt.initsSent += 1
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
            return
        }

        engineScheduler.schedule(after: TransportConfig.hybridRekeyInitRetryIntervalSeconds) { [weak self] in
            guard let self, !self.isPanicSuspended else { return }
            self.continueHybridRekeyInit(to: peerID, sessionGeneration: generation)
        }
    }

    /// Retries an unanswered init, or abandons the attempt once the retry
    /// budget is spent.
    private func continueHybridRekeyInit(to peerID: PeerID, sessionGeneration generation: UUID) {
        guard let attempt = hybridRekeyAttempts.attempt(for: peerID),
              attempt.sessionGeneration == generation,
              !attempt.responseReceived,
              !attempt.abandoned,
              // Quarantined or replaced: a rollback resumes via
              // `resumeHybridRekeyAfterRestore`.
              noiseService.sessionGeneration(for: peerID) == generation else {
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
        let mayRestart = hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
            attempt.abandoned = true
            return attempt.restarts < TransportConfig.hybridRekeyMaxRestartsPerSession
        }
        SecureLogger.info(
            "Hybrid upgrade with \(peerID.id.prefix(8))… got no response; session stays classical",
            category: .noise
        )
        guard mayRestart else { return }
        engineScheduler.schedule(after: TransportConfig.hybridRekeyRestartBackoffSeconds) { [weak self] in
            guard let self,
                  !self.isPanicSuspended,
                  self.noiseService.sessionGeneration(for: peerID) == generation,
                  let kem = self.offeredHybridRekeyKEM,
                  self.noiseService.hybridRekeyStatus(for: peerID) == .classical else {
                return
            }
            let restarted = self.hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
                guard attempt.abandoned,
                      attempt.restarts < TransportConfig.hybridRekeyMaxRestartsPerSession else {
                    return false
                }
                attempt.restarts += 1
                attempt.abandoned = false
                attempt.initsSent = 0
                return true
            }
            guard restarted else { return }
            self.sendHybridRekeyInit(to: peerID, sessionGeneration: generation, using: kem)
        }
    }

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

    private func handleHybridRekeyResponse(
        _ payload: Data,
        from peerID: PeerID,
        sessionGeneration generation: UUID
    ) {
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
        case (.responder, .keysReady), (.initiator, .switched):
            let reply = NoiseHybridRekeyConfirmPacket(phase: .switched, rekeyID: confirm.rekeyID)
            sendHybridRekeyControl(.hybridRekeyConfirm, reply.encode(), to: peerID, sessionGeneration: generation)
        default:
            break
        }
        logHybridRekeyStatus(for: peerID)
    }

    private func scheduleHybridConfirmRetransmit(
        to peerID: PeerID,
        sessionGeneration generation: UUID
    ) {
        engineScheduler.schedule(after: TransportConfig.hybridRekeyConfirmRetryIntervalSeconds) { [weak self] in
            guard let self,
                  !self.isPanicSuspended,
                  self.noiseService.sessionGeneration(for: peerID) == generation else {
                return
            }
            let mayRetransmit = self.hybridRekeyAttempts.update(for: peerID, generation: generation) { attempt in
                guard attempt.confirmsSent < TransportConfig.hybridRekeyMaxConfirmTransmissions else {
                    return false
                }
                attempt.confirmsSent += 1
                return true
            }
            guard mayRetransmit else { return }
            do {
                // nil once the responder's answer promoted our keys.
                guard let confirmation = try self.noiseService.retransmitHybridConfirm(
                    to: peerID,
                    sessionGeneration: generation
                ) else {
                    return
                }
                self.broadcastPacket(self.noiseEncryptedPacket(confirmation, to: peerID))
                self.scheduleHybridConfirmRetransmit(to: peerID, sessionGeneration: generation)
            } catch {
                SecureLogger.warning(
                    "Could not retransmit hybrid confirmation to \(peerID.id.prefix(8))…: \(error)",
                    category: .noise
                )
            }
        }
    }

    // MARK: - Helpers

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

    private func noiseEncryptedPacket(_ ciphertext: Data, to peerID: PeerID) -> BitchatPacket {
        BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: myPeerIDData,
            recipientID: Data(hexString: peerID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: ciphertext,
            signature: nil,
            ttl: messageTTL
        )
    }

    private func logHybridRekeyStatus(for peerID: PeerID) {
        guard noiseService.hybridRekeyStatus(for: peerID) == .hybrid else { return }
        SecureLogger.info(
            "🛡️ Hybrid post-quantum session active with \(peerID.id.prefix(8))…",
            category: .noise
        )
    }
}
