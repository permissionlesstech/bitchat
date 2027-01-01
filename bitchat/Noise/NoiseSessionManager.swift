//
// NoiseSessionManager.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import CryptoKit
import Foundation
import BitFoundation
import Synchronization

struct NoiseHandshakeProcessingResult {
    let response: Data?
    let didEstablishAuthenticatedSession: Bool
}

struct NoiseHandshakeInitiation: Equatable, Sendable {
    let payload: Data
    let attemptID: UUID
}

struct NoiseHandshakeRecoveryRequest: Equatable, Sendable {
    let peerID: PeerID
    fileprivate let recoveryID: UUID
}

enum NoiseHandshakeRecoveryPreparation {
    case ordinary(NoiseHandshakeInitiation)
    case transferred
}

/// Why a quarantined transport became the active session again.
enum NoiseSessionRestoreReason: Equatable, Sendable {
    /// The replacement attempt completed without proving the claimed static
    /// key, or its message 1 was rejected, and no earlier initiation was
    /// answered in its rollback window. The counterpart never finished
    /// replacement keys, so the restored generation is immediately valid for
    /// outbound traffic.
    case terminal
    /// Every other rollback: the responder window expired, the attempt
    /// failed some other way, or an earlier initiation in the same window
    /// was answered before the attempt that failed. This manager owns one
    /// mandatory convergence retry. The counterpart may already hold
    /// replacement keys that discarded the restored ones, so outbound queue
    /// drains must wait for the retry to conclude. They also wait when a
    /// recovery was already pending before message 1 was rejected, and when
    /// the retry itself got no answer and is tried again later.
    case pendingConvergence
}

final class NoiseSessionManager: @unchecked Sendable {
    private struct QuarantinedTransport {
        let session: NoiseSession
        let generation: UUID
        /// Duplicate message 1 packets replace the incomplete responder but
        /// never extend the original rollback window indefinitely.
        let rollbackDeadline: DispatchTime
        /// Set when a duplicate message 1 replaces a responder that had
        /// already answered. An XX initiator finishes on that answer, so the
        /// peer may hold replacement keys even when the attempt that finally
        /// fails in this window is a forgery. Also set for a session that a
        /// recovery's own handshake keeps: that handshake exists because the
        /// peer may be on other keys.
        var peerMayHoldReplacementKeys = false
    }

    /// All per-peer session, timer, quarantine, and handshake-recovery state
    /// consolidated into one value so cleanup and teardown never leave
    /// orphaned entries across parallel tables.
    private struct PeerSessionSlot {
        var session: NoiseSession?
        /// Opaque identity for `session`, created and cleared on the serial
        /// manager queue so callers never authenticate data with one session
        /// and lease another.
        var generation: UUID?
        /// One-time handoff token preventing a prepared XX message 1 from
        /// leaving after an inbound collision changed this peer's role.
        var ordinaryInitiationID: UUID?
        var ordinaryInitiatorTimeout: DispatchWorkItem?
        var ordinaryInitiatorTimeoutID: UUID?
        var ordinaryInitiatorRetryNotification = false
        var ordinaryResponderTimeout: DispatchWorkItem?
        var ordinaryResponderTimeoutID: UUID?
        var ordinaryResponderDeadline: DispatchTime?
        var ordinaryResponderRetryNotification = false
        var ordinaryResponderCreatedByYield = false
        var recentOrdinaryInitiatorCompletion: Date?
        /// Receive-only rollback state while an unauthenticated inbound
        /// message 1 proves the claimed static identity, or while a
        /// recovery's own handshake waits for its answer.
        var quarantinedTransport: QuarantinedTransport?
        var quarantineRollbackCooldownUntil: Date?
        var suppressedInitiationRecoveryTimeout: DispatchWorkItem?
        var suppressedInitiationRecoveryTimeoutID: UUID?
        var delayedHandshakeRecoveryWorkItem: DispatchWorkItem?
        var handshakeRecoveryCallbackID: UUID?
        var pendingHandshakeRecoveryID: UUID?

        var isEmpty: Bool {
            session == nil
                && generation == nil
                && ordinaryInitiationID == nil
                && ordinaryInitiatorTimeout == nil
                && ordinaryInitiatorTimeoutID == nil
                && !ordinaryInitiatorRetryNotification
                && ordinaryResponderTimeout == nil
                && ordinaryResponderTimeoutID == nil
                && ordinaryResponderDeadline == nil
                && !ordinaryResponderRetryNotification
                && !ordinaryResponderCreatedByYield
                && recentOrdinaryInitiatorCompletion == nil
                && quarantinedTransport == nil
                && quarantineRollbackCooldownUntil == nil
                && suppressedInitiationRecoveryTimeout == nil
                && suppressedInitiationRecoveryTimeoutID == nil
                && delayedHandshakeRecoveryWorkItem == nil
                && handshakeRecoveryCallbackID == nil
                && pendingHandshakeRecoveryID == nil
        }

        mutating func cancelOrdinaryInitiatorTimeout() {
            ordinaryInitiatorTimeout?.cancel()
            ordinaryInitiatorTimeout = nil
            ordinaryInitiatorTimeoutID = nil
            ordinaryInitiatorRetryNotification = false
        }

        mutating func cancelOrdinaryResponderTimeout(preserveDeadline: Bool = false) {
            ordinaryResponderTimeout?.cancel()
            ordinaryResponderTimeout = nil
            ordinaryResponderTimeoutID = nil
            if !preserveDeadline {
                ordinaryResponderDeadline = nil
            }
            ordinaryResponderRetryNotification = false
            ordinaryResponderCreatedByYield = false
        }

        mutating func cancelSuppressedInitiationRecovery() {
            suppressedInitiationRecoveryTimeout?.cancel()
            suppressedInitiationRecoveryTimeout = nil
            suppressedInitiationRecoveryTimeoutID = nil
        }

        mutating func cancelDelayedHandshakeRecovery() {
            delayedHandshakeRecoveryWorkItem?.cancel()
            delayedHandshakeRecoveryWorkItem = nil
            handshakeRecoveryCallbackID = nil
            pendingHandshakeRecoveryID = nil
        }

        mutating func resetAll() {
            session?.reset()
            quarantinedTransport?.session.reset()
            cancelOrdinaryInitiatorTimeout()
            cancelOrdinaryResponderTimeout()
            cancelSuppressedInitiationRecovery()
            cancelDelayedHandshakeRecovery()
            self = PeerSessionSlot()
        }
    }

    private var slots: [PeerID: PeerSessionSlot] = [:]
    private let sessionFactory: (PeerID, NoiseRole) -> NoiseSession
    private let localPeerID: PeerID
    private let ordinaryHandshakeTimeout: TimeInterval
    private let ordinaryResponderHandshakeTimeout: TimeInterval
    private let recentInitiatorCompletionGracePeriod: TimeInterval
    private let ordinaryReconnectRollbackCooldown: TimeInterval
    private let managerQueue = DispatchQueue(label: "chat.bitchat.noise.manager")
    private let callbackQueue = DispatchQueue(label: "chat.bitchat.noise.callbacks")

    private struct UncheckedSendable<Value>: @unchecked Sendable {
        let value: Value
    }

    private struct Callbacks: @unchecked Sendable {
        var onSessionEstablished: ((PeerID, Curve25519.KeyAgreement.PublicKey, UUID) -> Void)?
        var onSessionRestored: ((PeerID, UUID, NoiseSessionRestoreReason) -> Void)?
        var onSessionFailed: ((PeerID, Error) -> Void)?
        var onHandshakeRecoveryRequired: (@Sendable (NoiseHandshakeRecoveryRequest) -> Void)?
    }

    private let callbacks = Mutex(Callbacks())

    // Callbacks
    var onSessionEstablished: ((PeerID, Curve25519.KeyAgreement.PublicKey, UUID) -> Void)? {
        get { callbacks.withLock { UncheckedSendable(value: $0.onSessionEstablished) }.value }
        set { setCallback(\.onSessionEstablished, to: newValue) }
    }
    var onSessionRestored: ((PeerID, UUID, NoiseSessionRestoreReason) -> Void)? {
        get { callbacks.withLock { UncheckedSendable(value: $0.onSessionRestored) }.value }
        set { setCallback(\.onSessionRestored, to: newValue) }
    }
    var onSessionFailed: ((PeerID, Error) -> Void)? {
        get { callbacks.withLock { UncheckedSendable(value: $0.onSessionFailed) }.value }
        set { setCallback(\.onSessionFailed, to: newValue) }
    }
    var onHandshakeRecoveryRequired: (@Sendable (NoiseHandshakeRecoveryRequest) -> Void)? {
        get { callbacks.withLock { $0.onHandshakeRecoveryRequired } }
        set { setCallback(\.onHandshakeRecoveryRequired, to: newValue) }
    }

    private func setCallback<T>(
        _ keyPath: WritableKeyPath<Callbacks, T>,
        to newValue: T
    ) {
        let boxedNew = UncheckedSendable(value: newValue)
        let previous = callbacks.withLock { state -> UncheckedSendable<T> in
            let old = state[keyPath: keyPath]
            state[keyPath: keyPath] = boxedNew.value
            return UncheckedSendable(value: old)
        }
        withExtendedLifetime(previous) {}
    }

    init(
        localStaticKey: Curve25519.KeyAgreement.PrivateKey,
        keychain: KeychainManagerProtocol,
        ordinaryHandshakeTimeout: TimeInterval =
            NoiseSecurityConstants.ordinaryHandshakeTimeout,
        ordinaryResponderHandshakeTimeout: TimeInterval =
            NoiseSecurityConstants.ordinaryResponderHandshakeTimeout,
        recentInitiatorCompletionGracePeriod: TimeInterval =
            NoiseSecurityConstants.recentInitiatorCompletionGracePeriod,
        ordinaryReconnectRollbackCooldown: TimeInterval =
            NoiseSecurityConstants.ordinaryReconnectRollbackCooldown
    ) {
        self.localPeerID = PeerID(publicKey: localStaticKey.publicKey.rawRepresentation)
        self.ordinaryHandshakeTimeout = ordinaryHandshakeTimeout
        self.ordinaryResponderHandshakeTimeout = ordinaryResponderHandshakeTimeout
        self.recentInitiatorCompletionGracePeriod =
            recentInitiatorCompletionGracePeriod
        self.ordinaryReconnectRollbackCooldown =
            ordinaryReconnectRollbackCooldown
        self.sessionFactory = { peerID, role in
            NoiseSession(
                peerID: peerID,
                role: role,
                keychain: keychain,
                localStaticKey: localStaticKey
            )
        }
    }

    #if DEBUG
    init(
        localStaticKey: Curve25519.KeyAgreement.PrivateKey,
        keychain _: KeychainManagerProtocol,
        ordinaryHandshakeTimeout: TimeInterval =
            NoiseSecurityConstants.ordinaryHandshakeTimeout,
        ordinaryResponderHandshakeTimeout: TimeInterval =
            NoiseSecurityConstants.ordinaryResponderHandshakeTimeout,
        recentInitiatorCompletionGracePeriod: TimeInterval =
            NoiseSecurityConstants.recentInitiatorCompletionGracePeriod,
        ordinaryReconnectRollbackCooldown: TimeInterval =
            NoiseSecurityConstants.ordinaryReconnectRollbackCooldown,
        sessionFactory: @escaping (PeerID, NoiseRole) -> NoiseSession
    ) {
        self.localPeerID = PeerID(publicKey: localStaticKey.publicKey.rawRepresentation)
        self.ordinaryHandshakeTimeout = ordinaryHandshakeTimeout
        self.ordinaryResponderHandshakeTimeout = ordinaryResponderHandshakeTimeout
        self.recentInitiatorCompletionGracePeriod =
            recentInitiatorCompletionGracePeriod
        self.ordinaryReconnectRollbackCooldown =
            ordinaryReconnectRollbackCooldown
        self.sessionFactory = sessionFactory
    }
    #endif

    // MARK: - Slot Helpers (must run on managerQueue)

    /// Normalizes 64-hex Noise static key IDs to their 16-hex short routing ID
    /// so every alias for the same peer shares one session slot, while leaving
    /// short wire IDs and non-64-hex identifiers intact.
    private func slotKey(for peerID: PeerID) -> PeerID {
        peerID.toShort()
    }

    @discardableResult
    private func mutateSlot<T>(for peerID: PeerID, _ body: (inout PeerSessionSlot) -> T) -> T {
        let peerID = slotKey(for: peerID)
        var slot = slots[peerID] ?? PeerSessionSlot()
        let result = body(&slot)
        if slot.isEmpty {
            slots.removeValue(forKey: peerID)
        } else {
            slots[peerID] = slot
        }
        return result
    }

    // MARK: - Session Management

    func getSession(for peerID: PeerID) -> NoiseSession? {
        let peerID = slotKey(for: peerID)
        return managerQueue.sync {
            return slots[peerID]?.session
        }
    }

    /// Whether this peer has an inbound ordinary XX responder that still
    /// needs message 3 before its receive keys can become authoritative.
    func isAwaitingResponderHandshakeCompletion(for peerID: PeerID) -> Bool {
        let peerID = slotKey(for: peerID)
        return managerQueue.sync {
            guard let session = slots[peerID]?.session else { return false }
            return session.role == .responder
                && session.getState() == .handshaking
        }
    }

    /// Transfers one bounded recovery generation to whatever ordinary XX
    /// handshake currently owns the peer, or starts the generation's single
    /// retry. The request token prevents stale transport callbacks from
    /// creating additional attempts.
    ///
    /// The retry does not delete an established session. Every reason for a
    /// recovery can be produced by unauthenticated packets, and a peer in its
    /// rollback cooldown answers no message 1, so the session stays behind
    /// as receive-only rollback state until the retry completes.
    func prepareHandshakeRecovery(
        _ request: NoiseHandshakeRecoveryRequest,
        authorizeAttempt: () throws -> Void
    ) throws -> NoiseHandshakeRecoveryPreparation? {
        try managerQueue.sync {
            let peerID = slotKey(for: request.peerID)
            guard slots[peerID]?.pendingHandshakeRecoveryID == request.recoveryID else {
                return nil
            }

            if let current = slots[peerID]?.session,
               current.getState() == .handshaking {
                if current.role == .initiator {
                    scheduleOrdinaryInitiatorTimeoutLocked(
                        current,
                        for: peerID,
                        notifyOnTimeout: true
                    )
                } else {
                    // A recovery may transfer to a responder that raced ahead
                    // of the callback. Preserve an existing quarantine deadline
                    // so duplicate unauthenticated message 1 packets cannot
                    // extend the outbound pause.
                    scheduleOrdinaryResponderTimeoutLocked(
                        current,
                        for: peerID,
                        notifyOnTimeout: true,
                        createdByYield: true,
                        rearmDeadline: slots[peerID]?.quarantinedTransport == nil
                    )
                }
                return .transferred
            }

            do {
                try authorizeAttempt()
            } catch {
                redispatchHandshakeRecoveryLocked(
                    request,
                    after: NoiseSecurityConstants.handshakeRateLimitRecoveryDelay
                )
                throw error
            }

            let next = sessionFactory(peerID, .initiator)
            let payload: Data
            do {
                payload = try next.startHandshake()
            } catch {
                next.reset()
                redispatchHandshakeRecoveryLocked(
                    request,
                    after: NoiseSecurityConstants.handshakeCollisionRecoveryDelay
                )
                throw error
            }

            let attemptID = UUID()
            // Start before setting a working transport aside. If preparation
            // fails, the established session and its generation are untouched.
            mutateSlot(for: peerID) { slot in
                slot.quarantinedTransport?.session.reset(reason: .replaced)
                slot.quarantinedTransport = nil
                if let established = slot.session,
                   established.isEstablished(),
                   let generation = slot.generation {
                    slot.quarantinedTransport = QuarantinedTransport(
                        session: established,
                        generation: generation,
                        rollbackDeadline: .now()
                            + ordinaryResponderHandshakeTimeout,
                        peerMayHoldReplacementKeys: true
                    )
                } else {
                    slot.session?.reset(reason: .replaced)
                }
                slot.cancelOrdinaryInitiatorTimeout()
                slot.cancelOrdinaryResponderTimeout()
                slot.cancelSuppressedInitiationRecovery()
                slot.recentOrdinaryInitiatorCompletion = nil
                if let until = slot.quarantineRollbackCooldownUntil, until <= Date() {
                    slot.quarantineRollbackCooldownUntil = nil
                }
                slot.session = next
                slot.generation = UUID()
                slot.ordinaryInitiationID = attemptID
            }
            // This is the one retry owned by `request`. Without a session
            // to go back to it may time out but must not recursively mint
            // another generation. With one, its timeout restores the session
            // and asks again after the rollback cooldown.
            scheduleOrdinaryInitiatorTimeoutLocked(
                next,
                for: peerID,
                notifyOnTimeout: false
            )
            consumeHandshakeRecoveryLocked(request)
            return .ordinary(
                NoiseHandshakeInitiation(
                    payload: payload,
                    attemptID: attemptID
                )
            )
        }
    }

    func cancelHandshakeRecovery(_ request: NoiseHandshakeRecoveryRequest) {
        managerQueue.sync {
            consumeHandshakeRecoveryLocked(request)
        }
    }

    func removeSession(for peerID: PeerID) {
        let peerID = slotKey(for: peerID)
        managerQueue.sync {
            removeSessionLocked(for: peerID)
        }
    }

    private func removeSessionLocked(for peerID: PeerID) {
        if var slot = slots.removeValue(forKey: slotKey(for: peerID)) {
            slot.resetAll()
        }
    }

    func removeAllSessions() {
        managerQueue.sync {
            for var slot in slots.values {
                slot.resetAll()
            }
            slots.removeAll()
        }
    }

    // MARK: - Handshake Helpers

    func initiateHandshake(with peerID: PeerID) throws -> Data {
        let peerID = slotKey(for: peerID)
        return try managerQueue.sync {
            // Check if we already have an established session
            if let existingSession = slots[peerID]?.session, existingSession.isEstablished() {
                // Session already established, don't recreate
                throw NoiseSessionError.alreadyEstablished
            }

            // Remove any existing non-established session
            if let existingSession = slots[peerID]?.session, !existingSession.isEstablished() {
                removeSessionLocked(for: peerID)
            }

            // Create new initiator session
            let session = sessionFactory(peerID, .initiator)
            mutateSlot(for: peerID) { slot in
                slot.recentOrdinaryInitiatorCompletion = nil
                slot.session = session
                slot.generation = UUID()
            }

            do {
                let handshakeData = try session.startHandshake()
                scheduleOrdinaryInitiatorTimeoutLocked(
                    session,
                    for: peerID,
                    notifyOnTimeout: false
                )
                mutateSlot(for: peerID) { $0.cancelDelayedHandshakeRecovery() }
                return handshakeData
            } catch {
                // Clean up failed session
                mutateSlot(for: peerID) { slot in
                    slot.session = nil
                    slot.generation = nil
                    slot.ordinaryInitiationID = nil
                    slot.cancelOrdinaryInitiatorTimeout()
                }
                session.reset()
                SecureLogger.error(.handshakeFailed(peerID: peerID.id, error: String(describing: error)))
                throw error
            }
        }
    }

    /// Atomically starts an ordinary initiator only when no other session
    /// already owns the peer. BLE discovery can report the same peer on
    /// multiple links; combining the absence check, authorization, creation,
    /// and handoff token prevents two different message 1 packets escaping.
    func initiateHandshakeIfAbsent(
        with peerID: PeerID,
        notifyOnTimeout: Bool,
        authorize: () throws -> Void
    ) throws -> NoiseHandshakeInitiation? {
        let peerID = slotKey(for: peerID)
        return try managerQueue.sync {
            guard slots[peerID]?.session == nil,
                  slots[peerID]?.quarantinedTransport == nil else {
                return nil
            }
            try authorize()

            let session = sessionFactory(peerID, .initiator)
            do {
                let payload = try session.startHandshake()
                let attemptID = UUID()
                mutateSlot(for: peerID) { slot in
                    slot.session = session
                    slot.generation = UUID()
                    slot.ordinaryInitiationID = attemptID
                    slot.recentOrdinaryInitiatorCompletion = nil
                    slot.quarantineRollbackCooldownUntil = nil
                    slot.cancelDelayedHandshakeRecovery()
                }
                scheduleOrdinaryInitiatorTimeoutLocked(
                    session,
                    for: peerID,
                    notifyOnTimeout: notifyOnTimeout
                )
                return NoiseHandshakeInitiation(
                    payload: payload,
                    attemptID: attemptID
                )
            } catch {
                session.reset()
                SecureLogger.error(
                    .handshakeFailed(
                        peerID: peerID.id,
                        error: String(describing: error)
                    )
                )
                throw error
            }
        }
    }

    /// Prepares an ordinary reconnect before atomically retiring the current
    /// transport. Authorization and handshake-start failure leave the working
    /// session untouched. Once this returns, encryption observes only the new
    /// handshaking session and must queue until it establishes.
    func initiateReconnectHandshake(
        with peerID: PeerID,
        notifyOnTimeout: Bool,
        resetReason: NoiseSession.ResetReason = .replaced,
        authorize: () throws -> Void
    ) throws -> NoiseHandshakeInitiation {
        let peerID = slotKey(for: peerID)
        return try managerQueue.sync {
            guard let established = slots[peerID]?.session,
                  established.isEstablished() else {
                throw NoiseSessionError.notEstablished
            }
            try authorize()

            let next = sessionFactory(peerID, .initiator)
            let payload: Data
            do {
                payload = try next.startHandshake()
            } catch {
                next.reset()
                SecureLogger.error(
                    .handshakeFailed(
                        peerID: peerID.id,
                        error: String(describing: error)
                    )
                )
                throw error
            }

            let attemptID = UUID()
            // Retire only after the replacement initiator has successfully
            // produced message 1. Do not use the broad removal helper here:
            // this transition owns the exact new session installed below.
            mutateSlot(for: peerID) { slot in
                slot.cancelOrdinaryInitiatorTimeout()
                slot.cancelOrdinaryResponderTimeout()
                slot.cancelSuppressedInitiationRecovery()
                slot.cancelDelayedHandshakeRecovery()
                slot.recentOrdinaryInitiatorCompletion = nil
                if let until = slot.quarantineRollbackCooldownUntil, until <= Date() {
                    slot.quarantineRollbackCooldownUntil = nil
                }
                slot.session = next
                slot.generation = UUID()
                slot.ordinaryInitiationID = attemptID
            }
            established.reset(reason: resetReason)
            scheduleOrdinaryInitiatorTimeoutLocked(
                next,
                for: peerID,
                notifyOnTimeout: notifyOnTimeout
            )
            return NoiseHandshakeInitiation(
                payload: payload,
                attemptID: attemptID
            )
        }
    }

    /// Claims a prepared message 1 exactly once. A crossed inbound initiation
    /// that already made this peer a responder invalidates the token.
    func claimHandshakeInitiation(
        _ initiation: NoiseHandshakeInitiation,
        for peerID: PeerID
    ) -> Data? {
        let peerID = slotKey(for: peerID)
        return managerQueue.sync {
            guard let slot = slots[peerID],
                  slot.ordinaryInitiationID == initiation.attemptID,
                  let session = slot.session,
                  session.role == .initiator,
                  session.getState() == .handshaking else {
                return nil
            }
            let notifyOnTimeout = slot.ordinaryInitiatorRetryNotification
            mutateSlot(for: peerID) { $0.ordinaryInitiationID = nil }
            // Preparation and on-wire exchange have independent bounds. Once
            // BLE owns these exact bytes, give the peer the full response
            // window without changing retry ownership.
            scheduleOrdinaryInitiatorTimeoutLocked(
                session,
                for: peerID,
                notifyOnTimeout: notifyOnTimeout
            )
            return initiation.payload
        }
    }

    func handleIncomingHandshake(from peerID: PeerID, message: Data) throws -> Data? {
        try handleIncomingHandshakeWithResult(
            from: peerID,
            message: message
        ).response
    }

    /// Processes one exact handshake candidate and reports whether that
    /// candidate completed authenticated establishment. The peer's retained
    /// session may already be established while a replacement is only on
    /// message one, so callers must not infer candidate completion from the
    /// peer-level session table.
    ///
    /// `authorizeResponder` runs once, before any session state changes, and
    /// only when the message makes this manager answer as a responder or plan
    /// a handshake of its own. A message that is ignored or that continues a
    /// handshake in flight never reaches it.
    ///
    /// `authorizeEndingHandshakeInFlight` runs when a message for a handshake
    /// in flight did not authenticate, before that ends the handshake or
    /// starts a recovery. If it throws, the handshake is put back exactly as
    /// the message found it and keeps waiting, and the error is rethrown. A
    /// message that completes the handshake never reaches it.
    func handleIncomingHandshakeWithResult(
        from peerID: PeerID,
        message: Data,
        authorizeResponder: () throws -> Void = {},
        authorizeEndingHandshakeInFlight: () throws -> Void = {}
    ) throws -> NoiseHandshakeProcessingResult {
        let claimedPeerID = peerID
        let peerID = slotKey(for: claimedPeerID)
        // Process everything within the synchronized block to prevent race conditions.
        // Return establishment metadata and publish the callback only after the
        // manager queue lock is released, avoiding both a deadlock and a window in
        // which `processHandshakeMessage` returns before authentication state.
        let result: (
            response: Data?,
            establishedSession: (
                remoteKey: Curve25519.KeyAgreement.PublicKey,
                generation: UUID
            )?
        ) = try managerQueue.sync {
            var yieldedInitiatorShouldRetry = false
            var didYieldLocalInitiator = false
            var inheritedResponderShouldRetry = false
            var inheritedResponderWasCreatedByYield = false
            let existingAtIngress = slots[peerID]?.session
            let isFreshInitiation =
                message.count == NoiseSecurityConstants.xxInitialMessageSize
                || existingAtIngress == nil

            if isFreshInitiation {
                if let cooldownUntil = slots[peerID]?.quarantineRollbackCooldownUntil {
                    // Trade-off: keeping the cooldown active while a quarantined transport is held
                    // also drops a real message 1 if a session-less lower peer starts simultaneously.
                    // Both sides ignore each other until the higher peer's delayed recovery retry
                    // (`ordinaryHandshakeTimeout` + `ordinaryReconnectRollbackCooldown`, ~70 s by
                    // default), unless the lower peer initiates again after the rollback cooldown ends.
                    if cooldownUntil > Date(),
                       existingAtIngress?.isEstablished() == true
                        || slots[peerID]?.quarantinedTransport != nil {
                        SecureLogger.debug(
                            "Ignoring unauthenticated reconnect initiation during rollback cooldown for \(peerID)",
                            category: .session
                        )
                        return (nil, nil)
                    }
                    mutateSlot(for: peerID) { $0.quarantineRollbackCooldownUntil = nil }
                }

                if slots[peerID]?.suppressedInitiationRecoveryTimeout != nil,
                   localPeerID < peerID.toShort(),
                   slots[peerID]?.session?.isEstablished() == true {
                    SecureLogger.debug(
                        "Coalescing duplicate initiation while convergence recovery is pending for \(peerID)",
                        category: .session
                    )
                    return (nil, nil)
                }

                if let completedAt = slots[peerID]?.recentOrdinaryInitiatorCompletion {
                    let stillInGrace = Date().timeIntervalSince(completedAt)
                        < recentInitiatorCompletionGracePeriod
                    if stillInGrace,
                       localPeerID < peerID.toShort(),
                       let established = slots[peerID]?.session,
                       established.isEstablished() {
                        // The deferred initiation plans a handshake of this
                        // device, so it is admitted like an answered one.
                        try authorizeResponder()
                        mutateSlot(for: peerID) { $0.recentOrdinaryInitiatorCompletion = nil }
                        scheduleSuppressedInitiationRecoveryLocked(
                            established,
                            completedAt: completedAt,
                            for: peerID
                        )
                        SecureLogger.debug(
                            "Deferring delayed crossed initiation from \(peerID) after initiator completion",
                            category: .session
                        )
                        return (nil, nil)
                    }
                    mutateSlot(for: peerID) { $0.recentOrdinaryInitiatorCompletion = nil }
                }

                if let ordinaryInitiator = slots[peerID]?.session,
                   ordinaryInitiator.role == .initiator,
                   ordinaryInitiator.getState() == .handshaking {
                    if localPeerID < peerID.toShort() {
                        SecureLogger.debug(
                            "Ignoring crossed ordinary initiation from \(peerID); keeping deterministic initiator role",
                            category: .session
                        )
                        return (nil, nil)
                    }
                    // Yielding gives up a local attempt, so admit the
                    // responder that replaces it first.
                    try authorizeResponder()
                    yieldedInitiatorShouldRetry =
                        slots[peerID]?.ordinaryInitiatorRetryNotification ?? false
                    didYieldLocalInitiator = true
                    mutateSlot(for: peerID) { slot in
                        slot.session = nil
                        slot.generation = nil
                        slot.ordinaryInitiationID = nil
                        slot.cancelOrdinaryInitiatorTimeout()
                        slot.cancelOrdinaryResponderTimeout()
                    }
                    ordinaryInitiator.reset()
                } else {
                    try authorizeResponder()
                }
            }

            let session: NoiseSession

            if let existing = slots[peerID]?.session {
                if existing.isEstablished(),
                   !isFreshInitiation {
                    // An established ordinary XX transport has no remaining
                    // handshake messages to consume. Unauthenticated garbage
                    // must not tear down its working keys.
                    SecureLogger.debug(
                        "Ignoring non-initial handshake bytes for established peer \(peerID)",
                        category: .session
                    )
                    return (nil, nil)
                }
                if isFreshInitiation {
                    let replacement = sessionFactory(peerID, .responder)
                    if existing.isEstablished(),
                       let generation = slots[peerID]?.generation {
                        // Message 1 is unauthenticated. Remove the old
                        // transport from every outbound/generation API now,
                        // retaining it only as receive-only rollback state.
                        let priorQuarantined = mutateSlot(for: peerID) { slot -> QuarantinedTransport? in
                            slot.ordinaryInitiationID = nil
                            slot.cancelOrdinaryInitiatorTimeout()
                            slot.cancelOrdinaryResponderTimeout()
                            let prior = slot.quarantinedTransport
                            slot.quarantinedTransport = QuarantinedTransport(
                                session: existing,
                                generation: generation,
                                rollbackDeadline: .now()
                                    + ordinaryResponderHandshakeTimeout
                            )
                            slot.session = replacement
                            slot.generation = UUID()
                            return prior
                        }
                        priorQuarantined?.session.reset(reason: .replaced)
                    } else {
                        inheritedResponderShouldRetry =
                            slots[peerID]?.ordinaryResponderRetryNotification ?? false
                        inheritedResponderWasCreatedByYield =
                            slots[peerID]?.ordinaryResponderCreatedByYield ?? false
                        mutateSlot(for: peerID) { slot in
                            slot.ordinaryInitiationID = nil
                            // Keep the first responder/quarantine deadline. A
                            // repeated message 1 may refresh message 2, but never
                            // refreshes the attacker's outbound-pause budget.
                            slot.cancelOrdinaryResponderTimeout(preserveDeadline: true)
                            if existing.role == .responder {
                                // A responder in the slot has sent message 2.
                                slot.quarantinedTransport?
                                    .peerMayHoldReplacementKeys = true
                            }
                            slot.session = replacement
                            slot.generation = UUID()
                        }
                        existing.reset(reason: .replaced)
                    }
                    session = replacement
                } else {
                    session = existing
                }
            } else {
                let newSession = sessionFactory(peerID, .responder)
                mutateSlot(for: peerID) { slot in
                    slot.session = newSession
                    slot.generation = UUID()
                }
                session = newSession
            }

            // Nothing authenticates a message for a handshake in flight
            // until it completes that handshake. The handshake is recorded
            // first, so it can be put back if ending it is refused below.
            var handshakeInFlight = isFreshInitiation
                ? nil
                : session.handshakeCheckpoint()

            do {
                if isFreshInitiation,
                   session.role == .responder {
                    scheduleOrdinaryResponderTimeoutLocked(
                        session,
                        for: peerID,
                        notifyOnTimeout:
                            yieldedInitiatorShouldRetry
                            || inheritedResponderShouldRetry,
                        createdByYield:
                            didYieldLocalInitiator
                            || inheritedResponderWasCreatedByYield
                    )
                }

                // A session that was already handshaking waits for one
                // particular message, and nothing authenticates the packets
                // that claim to be it. Bytes it cannot read are dropped: the
                // read changed nothing, so the genuine message still
                // completes the handshake, and the existing deadline bounds
                // the wait. A responder that owns a retry keeps failing over
                // to it at once, which is how a released peer that also
                // yielded is recovered without waiting out that deadline.
                let awaitedProgress = isFreshInitiation
                    ? nil
                    : session.handshakeProgress()
                let response: Data?
                do {
                    response = try session.processHandshakeMessage(message)
                } catch {
                    let failsOverToOwnRetry = session.role == .responder
                        && slots[peerID]?.ordinaryResponderRetryNotification == true
                    if let awaitedProgress,
                       session.handshakeProgress() == awaitedProgress,
                       !failsOverToOwnRetry {
                        SecureLogger.debug(
                            "Ignoring unreadable handshake bytes for \(peerID) while its handshake is in flight",
                            category: .session
                        )
                        return (nil, nil)
                    }
                    throw error
                }

                // Check the exact session that processed this message. A
                // preserved peer-level session can remain established while a
                // replacement candidate is still unauthenticated.
                var establishedSession: (
                    remoteKey: Curve25519.KeyAgreement.PublicKey,
                    generation: UUID
                )?
                if session.isEstablished() {
                    guard let remoteKey = session.getRemoteStaticPublicKey(),
                          authenticatedRemoteKey(remoteKey, matches: claimedPeerID) else {
                        throw NoiseSessionError.peerIdentityMismatch
                    }
                    // Authenticated: nothing is left to undo.
                    handshakeInFlight = nil

                    let (quarantined, generation) = mutateSlot(for: peerID) { slot -> (QuarantinedTransport?, UUID?) in
                        let quarantined = slot.quarantinedTransport
                        slot.quarantinedTransport = nil
                        slot.ordinaryInitiationID = nil
                        slot.cancelOrdinaryInitiatorTimeout()
                        slot.cancelOrdinaryResponderTimeout()
                        if let until = slot.quarantineRollbackCooldownUntil, until <= Date() {
                            slot.quarantineRollbackCooldownUntil = nil
                        }
                        slot.recentOrdinaryInitiatorCompletion =
                            session.role == .initiator ? Date() : nil
                        slot.cancelSuppressedInitiationRecovery()
                        slot.cancelDelayedHandshakeRecovery()
                        return (quarantined, slot.generation)
                    }
                    quarantined?.session.reset(reason: .replaced)
                    guard let generation else {
                        throw NoiseEncryptionError.sessionNotEstablished
                    }
                    establishedSession = (remoteKey, generation)
                }

                return (response, establishedSession)
            } catch {
                // The message did not authenticate, so its sender is
                // unknown. Ending the handshake it was aimed at, and the
                // recovery that may follow, is charged to where the message
                // arrived. When that is refused, the message has no effect.
                if let handshakeInFlight {
                    do {
                        try authorizeEndingHandshakeInFlight()
                    } catch let refusal {
                        session.restoreHandshake(from: handshakeInFlight)
                        throw refusal
                    }
                }

                let isIdentityMismatch =
                    (error as? NoiseSessionError) == .peerIdentityMismatch

                let (
                    shouldRequestRecovery,
                    initialSuppressRestart,
                    restoredGeneration,
                    pendingRecoveryID,
                    peerMayHoldReplacementKeys
                ) = mutateSlot(for: peerID) { slot -> (Bool, Bool, UUID?, UUID?, Bool) in
                    let shouldRetry: Bool
                    let suppressRestart: Bool
                    if session.role == .initiator {
                        shouldRetry = slot.ordinaryInitiatorRetryNotification
                        suppressRestart = true
                    } else {
                        shouldRetry = slot.ordinaryResponderRetryNotification
                        suppressRestart = slot.ordinaryResponderCreatedByYield
                    }

                    if let storedSession = slot.session,
                       storedSession === session {
                        slot.session = nil
                        slot.generation = nil
                    }
                    slot.ordinaryInitiationID = nil
                    slot.cancelOrdinaryInitiatorTimeout()
                    slot.cancelOrdinaryResponderTimeout()
                    slot.recentOrdinaryInitiatorCompletion = nil

                    let restoredGen: UUID?
                    let peerMayHoldReplacementKeys: Bool
                    if let quarantined = slot.quarantinedTransport {
                        slot.quarantinedTransport = nil
                        slot.session = quarantined.session
                        slot.generation = quarantined.generation
                        restoredGen = quarantined.generation
                        peerMayHoldReplacementKeys =
                            quarantined.peerMayHoldReplacementKeys
                        // A rejected message 1 paused nothing. A cooldown
                        // would only turn away a peer that lost its session.
                        if !isFreshInitiation || peerMayHoldReplacementKeys {
                            slot.quarantineRollbackCooldownUntil =
                                Date().addingTimeInterval(ordinaryReconnectRollbackCooldown)
                        }
                    } else {
                        restoredGen = nil
                        peerMayHoldReplacementKeys = false
                    }
                    return (
                        shouldRetry,
                        suppressRestart,
                        restoredGen,
                        slot.pendingHandshakeRecoveryID,
                        peerMayHoldReplacementKeys
                    )
                }
                session.reset()

                let shouldSuppressImmediateHandlerRestart =
                    initialSuppressRestart || pendingRecoveryID != nil

                // Two failures are terminal, because the counterpart cannot
                // have finished keys that replace the restored ones: it failed
                // to prove the claimed static key, or its message 1 was
                // rejected and got no answer. That reasoning covers only the
                // attempt that failed: when an earlier initiation in the same
                // rollback window was answered, the peer may have finished on
                // that answer.
                //
                // Every other rollback owns one convergence retry and keeps
                // transport queues parked until it concludes. The counterpart
                // may already have discarded the restored sending keys, and
                // the rollback cooldown that starts here turns away its next
                // initiation, so it converges through this retry.
                let peerStillHoldsRestoredKeys =
                    (isIdentityMismatch || isFreshInitiation)
                    && !peerMayHoldReplacementKeys
                let restoreNeedsConvergence = restoredGeneration != nil
                    && !peerStillHoldsRestoredKeys
                // A recovery that was already pending still replaces the
                // restored keys, so queue drains wait for it.
                let recoveryIsPending = !isIdentityMismatch && pendingRecoveryID != nil
                let restoreReason: NoiseSessionRestoreReason =
                    restoreNeedsConvergence || recoveryIsPending
                    ? .pendingConvergence
                    : .terminal

                let sessionRestoredHandler = UncheckedSendable(value: onSessionRestored)
                let sessionFailedHandler = UncheckedSendable(value: onSessionFailed)
                // Schedule callback outside the synchronized block to prevent deadlock
                callbackQueue.async {
                    if let restoredGeneration {
                        sessionRestoredHandler.value?(peerID, restoredGeneration, restoreReason)
                    }
                    sessionFailedHandler.value?(peerID, error)
                }
                if restoreNeedsConvergence
                    || (shouldRequestRecovery && !isIdentityMismatch) {
                    requestHandshakeRecovery(
                        for: peerID,
                        after: NoiseSecurityConstants
                            .handshakeCollisionRecoveryDelay
                    )
                } else if isIdentityMismatch,
                          let recoveryID = pendingRecoveryID {
                    redispatchHandshakeRecoveryLocked(
                        NoiseHandshakeRecoveryRequest(
                            peerID: peerID,
                            recoveryID: recoveryID
                        ),
                        after: NoiseSecurityConstants
                            .handshakeCollisionRecoveryDelay
                    )
                }

                // Not `localizedDescription`: its first call loads Foundation's
                // strings, which held this queue and the BLE engine for seconds on CI.
                SecureLogger.error(.handshakeFailed(peerID: peerID.id, error: String(describing: error)))
                if shouldSuppressImmediateHandlerRestart, !isIdentityMismatch {
                    throw NoiseManagedHandshakeFailure(underlying: error)
                }
                throw error
            }
        }

        if let established = result.establishedSession {
            onSessionEstablished?(peerID, established.remoteKey, established.generation)
        }
        return NoiseHandshakeProcessingResult(
            response: result.response,
            didEstablishAuthenticatedSession: result.establishedSession != nil
        )
    }

    private func scheduleOrdinaryInitiatorTimeoutLocked(
        _ session: NoiseSession,
        for peerID: PeerID,
        notifyOnTimeout: Bool
    ) {
        let timeoutID = UUID()
        let timeout = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session else { return }
            self.fireOrdinaryInitiatorTimeoutLocked(
                session,
                for: peerID,
                expectedTimeoutID: timeoutID
            )
        }
        mutateSlot(for: peerID) { slot in
            slot.cancelOrdinaryInitiatorTimeout()
            slot.ordinaryInitiatorRetryNotification = notifyOnTimeout
            slot.ordinaryInitiatorTimeoutID = timeoutID
            slot.ordinaryInitiatorTimeout = timeout
        }
        managerQueue.asyncAfter(
            deadline: .now() + ordinaryHandshakeTimeout,
            execute: timeout
        )
    }

    private func fireOrdinaryInitiatorTimeoutLocked(
        _ session: NoiseSession,
        for peerID: PeerID,
        expectedTimeoutID: UUID
    ) {
        guard let slot = slots[peerID],
              slot.ordinaryInitiatorTimeoutID == expectedTimeoutID,
              slot.ordinaryInitiatorTimeout?.isCancelled == false else {
            return
        }
        guard let current = slot.session,
              current === session,
              current.role == .initiator,
              current.getState() == .handshaking else {
            mutateSlot(for: peerID) { $0.cancelOrdinaryInitiatorTimeout() }
            return
        }

        let (restored, notifyOnTimeout) = mutateSlot(
            for: peerID
        ) { slot -> (QuarantinedTransport?, Bool) in
            let shouldNotify = slot.ordinaryInitiatorRetryNotification
            slot.session = nil
            slot.generation = nil
            slot.ordinaryInitiationID = nil
            slot.cancelOrdinaryInitiatorTimeout()
            slot.recentOrdinaryInitiatorCompletion = nil

            if let quarantined = slot.quarantinedTransport {
                slot.quarantinedTransport = nil
                slot.session = quarantined.session
                slot.generation = quarantined.generation
                return (quarantined, shouldNotify)
            }
            return (nil, shouldNotify)
        }
        session.reset()
        SecureLogger.debug(
            restored == nil
                ? "Ordinary initiator handshake with \(peerID) timed out"
                : "Ordinary initiator handshake with \(peerID) timed out; restored quarantined transport",
            category: .session
        )

        guard let restored else {
            if notifyOnTimeout {
                requestHandshakeRecovery(for: peerID)
            }
            return
        }

        // A recovery's handshake kept the session it was to replace, and no
        // answer does not show which keys the peer holds. It may have turned
        // message 1 away during its own rollback cooldown and still be on
        // the restored keys, so they go back into use. It may as well be on
        // replacement keys and have missed message 1, so the handshake is
        // tried again once such a cooldown has passed, and queue drains wait
        // for it.
        let restoredGeneration = restored.generation
        let sessionRestoredHandler = UncheckedSendable(value: onSessionRestored)
        callbackQueue.async {
            sessionRestoredHandler.value?(
                peerID,
                restoredGeneration,
                .pendingConvergence
            )
        }
        requestHandshakeRecovery(
            for: peerID,
            after: ordinaryReconnectRollbackCooldown
        )
    }

    private func scheduleOrdinaryResponderTimeoutLocked(
        _ session: NoiseSession,
        for peerID: PeerID,
        notifyOnTimeout: Bool,
        createdByYield: Bool,
        rearmDeadline: Bool = false
    ) {
        let deadline: DispatchTime
        if let rollbackDeadline = slots[peerID]?.quarantinedTransport?.rollbackDeadline {
            deadline = rollbackDeadline
        } else if !rearmDeadline, let previousDeadline = slots[peerID]?.ordinaryResponderDeadline {
            deadline = previousDeadline
        } else {
            deadline = .now() + ordinaryResponderHandshakeTimeout
        }

        let timeoutID = UUID()
        let timeout = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session else { return }
            self.fireOrdinaryResponderTimeoutLocked(
                session,
                for: peerID,
                expectedTimeoutID: timeoutID
            )
        }
        mutateSlot(for: peerID) { slot in
            slot.cancelOrdinaryResponderTimeout(preserveDeadline: true)
            slot.ordinaryResponderRetryNotification = notifyOnTimeout
            slot.ordinaryResponderCreatedByYield = createdByYield
            slot.ordinaryResponderDeadline = deadline
            slot.ordinaryResponderTimeoutID = timeoutID
            slot.ordinaryResponderTimeout = timeout
        }
        managerQueue.asyncAfter(deadline: deadline, execute: timeout)
    }

    private func fireOrdinaryResponderTimeoutLocked(
        _ session: NoiseSession,
        for peerID: PeerID,
        expectedTimeoutID: UUID
    ) {
        guard let slot = slots[peerID],
              slot.ordinaryResponderTimeoutID == expectedTimeoutID,
              slot.ordinaryResponderTimeout?.isCancelled == false else {
            return
        }
        guard let current = slot.session,
              current === session,
              current.role == .responder,
              current.getState() == .handshaking else {
            mutateSlot(for: peerID) { $0.cancelOrdinaryResponderTimeout() }
            return
        }

        let (restored, notifyOnTimeout) = mutateSlot(
            for: peerID
        ) { slot -> (QuarantinedTransport?, Bool) in
            let shouldNotify = slot.ordinaryResponderRetryNotification
            slot.session = nil
            slot.generation = nil
            slot.ordinaryInitiationID = nil
            slot.cancelOrdinaryResponderTimeout()
            slot.recentOrdinaryInitiatorCompletion = nil

            if let quarantined = slot.quarantinedTransport {
                slot.quarantinedTransport = nil
                slot.session = quarantined.session
                slot.generation = quarantined.generation
                slot.quarantineRollbackCooldownUntil =
                    Date().addingTimeInterval(ordinaryReconnectRollbackCooldown)
                return (quarantined, shouldNotify)
            }
            return (nil, shouldNotify)
        }
        session.reset()

        SecureLogger.debug(
            restored == nil
                ? "Ordinary responder handshake with \(peerID) timed out"
                : "Ordinary responder handshake with \(peerID) timed out; restored quarantined transport",
            category: .session
        )
        if let restored {
            // The mandatory convergence retry below owns the outbound
            // resume: the timed-out counterpart may hold replacement keys
            // that already discarded the restored generation's, so queue
            // drains under it would be silently undecryptable.
            let restoredGeneration = restored.generation
            let sessionRestoredHandler = UncheckedSendable(value: onSessionRestored)
            callbackQueue.async {
                sessionRestoredHandler.value?(
                    peerID,
                    restoredGeneration,
                    .pendingConvergence
                )
            }
        }

        // A rollback always owns one local convergence attempt. The retry
        // sets the restored session aside atomically, so an attacker cannot
        // pace unauthenticated message 1 packets to pause outbound forever.
        if notifyOnTimeout || restored != nil {
            requestHandshakeRecovery(for: peerID)
        }
    }

    private func scheduleSuppressedInitiationRecoveryLocked(
        _ establishedSession: NoiseSession,
        completedAt: Date,
        for peerID: PeerID
    ) {
        let elapsed = max(0, Date().timeIntervalSince(completedAt))
        let remainingGrace = max(
            0,
            recentInitiatorCompletionGracePeriod - elapsed
        )
        let timeoutID = UUID()
        let timeout = DispatchWorkItem { [weak self, weak establishedSession] in
            guard let self, let establishedSession else { return }
            self.fireSuppressedInitiationRecoveryLocked(
                establishedSession,
                for: peerID,
                expectedTimeoutID: timeoutID
            )
        }
        mutateSlot(for: peerID) { slot in
            slot.cancelSuppressedInitiationRecovery()
            slot.suppressedInitiationRecoveryTimeoutID = timeoutID
            slot.suppressedInitiationRecoveryTimeout = timeout
        }
        managerQueue.asyncAfter(
            deadline: .now() + remainingGrace,
            execute: timeout
        )
    }

    private func fireSuppressedInitiationRecoveryLocked(
        _ establishedSession: NoiseSession,
        for peerID: PeerID,
        expectedTimeoutID: UUID
    ) {
        guard let slot = slots[peerID],
              slot.suppressedInitiationRecoveryTimeoutID == expectedTimeoutID,
              slot.suppressedInitiationRecoveryTimeout?.isCancelled == false else {
            return
        }
        mutateSlot(for: peerID) { $0.cancelSuppressedInitiationRecovery() }
        guard let current = slots[peerID]?.session,
              current === establishedSession,
              current.isEstablished() else {
            return
        }
        requestHandshakeRecovery(for: peerID)
    }

    #if DEBUG
    private func firePendingTimer(
        for peerID: PeerID,
        workItem workItemKeyPath: KeyPath<PeerSessionSlot, DispatchWorkItem?>,
        id idKeyPath: KeyPath<PeerSessionSlot, UUID?>,
        fire: (NoiseSession, UUID) -> Void
    ) -> Bool {
        let peerID = slotKey(for: peerID)
        return managerQueue.sync {
            guard let slot = slots[peerID],
                  let pending = slot[keyPath: workItemKeyPath],
                  !pending.isCancelled,
                  let timeoutID = slot[keyPath: idKeyPath],
                  let session = slot.session else {
                return false
            }
            defer { pending.cancel() }
            fire(session, timeoutID)
            return true
        }
    }

    /// Fires a pending suppressed-initiation recovery immediately instead of
    /// waiting out the completion-grace timer, so tests can inject a grace
    /// period too large to lose against a starved runner and still exercise
    /// the recovery path deterministically.
    func _test_fireSuppressedInitiationRecovery(for peerID: PeerID) {
        let peerID = slotKey(for: peerID)
        _ = firePendingTimer(
            for: peerID,
            workItem: \.suppressedInitiationRecoveryTimeout,
            id: \.suppressedInitiationRecoveryTimeoutID
        ) { session, timeoutID in
            fireSuppressedInitiationRecoveryLocked(
                session,
                for: peerID,
                expectedTimeoutID: timeoutID
            )
        }
    }

    /// Fires a pending ordinary initiator handshake timeout immediately
    /// instead of waiting out the real timer. A test stepping a handshake
    /// through consecutive synchronous calls loses to any short timeout the
    /// moment a starved runner stalls between two of them, so tests inject a
    /// timeout no run can outlive and expire the handshake here.
    ///
    /// Returns whether a timeout was armed, so a test can also assert that
    /// none is.
    func _test_fireOrdinaryInitiatorTimeout(for peerID: PeerID) -> Bool {
        let peerID = slotKey(for: peerID)
        return firePendingTimer(
            for: peerID,
            workItem: \.ordinaryInitiatorTimeout,
            id: \.ordinaryInitiatorTimeoutID
        ) { session, timeoutID in
            fireOrdinaryInitiatorTimeoutLocked(
                session,
                for: peerID,
                expectedTimeoutID: timeoutID
            )
        }
    }

    /// Responder counterpart of `_test_fireOrdinaryInitiatorTimeout`. Also
    /// expires the rollback quarantine, which shares the responder deadline.
    func _test_fireOrdinaryResponderTimeout(for peerID: PeerID) -> Bool {
        let peerID = slotKey(for: peerID)
        return firePendingTimer(
            for: peerID,
            workItem: \.ordinaryResponderTimeout,
            id: \.ordinaryResponderTimeoutID
        ) { session, timeoutID in
            fireOrdinaryResponderTimeoutLocked(
                session,
                for: peerID,
                expectedTimeoutID: timeoutID
            )
        }
    }

    /// The deadline the pending ordinary responder timeout is scheduled for,
    /// so tests can assert it is preserved rather than wait it out.
    func _test_ordinaryResponderDeadline(for peerID: PeerID) -> DispatchTime? {
        let peerID = slotKey(for: peerID)
        return managerQueue.sync {
            slots[peerID]?.ordinaryResponderDeadline
        }
    }

    /// Delivers a recovery request that is waiting out a delay, as its
    /// timer would. A retry that is repeated after the rollback cooldown
    /// waits that long, and tests inject a cooldown no run can outlive.
    ///
    /// Returns whether such a request was waiting.
    func _test_fireDelayedHandshakeRecovery(for peerID: PeerID) -> Bool {
        let peerID = slotKey(for: peerID)
        return firePendingTimer(
            for: peerID,
            workItem: \.delayedHandshakeRecoveryWorkItem,
            id: \.handshakeRecoveryCallbackID
        ) { _, callbackID in
            guard let recoveryID = slots[peerID]?.pendingHandshakeRecoveryID else {
                return
            }
            deliverHandshakeRecoveryCallbackLocked(
                NoiseHandshakeRecoveryRequest(
                    peerID: peerID,
                    recoveryID: recoveryID
                ),
                expectedCallbackID: callbackID
            )
        }
    }

    /// Whether a recovery has been requested and not yet prepared or
    /// cancelled. The request is recorded before its callback is dispatched,
    /// so a test can assert "no further retry" without waiting for one.
    func _test_hasPendingHandshakeRecovery(for peerID: PeerID) -> Bool {
        let peerID = slotKey(for: peerID)
        return managerQueue.sync {
            slots[peerID]?.pendingHandshakeRecoveryID != nil
        }
    }
    #endif

    private func requestHandshakeRecovery(
        for peerID: PeerID,
        after delay: TimeInterval = 0
    ) {
        let request = NoiseHandshakeRecoveryRequest(
            peerID: peerID,
            recoveryID: UUID()
        )
        mutateSlot(for: peerID) { slot in
            slot.cancelDelayedHandshakeRecovery()
            slot.pendingHandshakeRecoveryID = request.recoveryID
        }
        scheduleHandshakeRecoveryCallbackLocked(request, after: delay)
    }

    private func redispatchHandshakeRecoveryLocked(
        _ request: NoiseHandshakeRecoveryRequest,
        after delay: TimeInterval
    ) {
        let peerID = slotKey(for: request.peerID)
        guard slots[peerID]?.pendingHandshakeRecoveryID
                == request.recoveryID else {
            return
        }
        scheduleHandshakeRecoveryCallbackLocked(request, after: delay)
    }

    private func scheduleHandshakeRecoveryCallbackLocked(
        _ request: NoiseHandshakeRecoveryRequest,
        after delay: TimeInterval
    ) {
        let peerID = slotKey(for: request.peerID)
        guard slots[peerID]?.pendingHandshakeRecoveryID == request.recoveryID else {
            return
        }

        let callbackID = UUID()
        let callback = DispatchWorkItem { [weak self] in
            self?.deliverHandshakeRecoveryCallbackLocked(
                request,
                expectedCallbackID: callbackID
            )
        }
        mutateSlot(for: peerID) { slot in
            slot.delayedHandshakeRecoveryWorkItem?.cancel()
            slot.handshakeRecoveryCallbackID = callbackID
            slot.delayedHandshakeRecoveryWorkItem = callback
        }
        managerQueue.asyncAfter(
            deadline: .now() + max(0, delay),
            execute: callback
        )
    }

    private func deliverHandshakeRecoveryCallbackLocked(
        _ request: NoiseHandshakeRecoveryRequest,
        expectedCallbackID: UUID
    ) {
        let peerID = slotKey(for: request.peerID)
        guard let slot = slots[peerID],
              slot.pendingHandshakeRecoveryID == request.recoveryID,
              slot.handshakeRecoveryCallbackID == expectedCallbackID,
              slot.delayedHandshakeRecoveryWorkItem?.isCancelled == false else {
            return
        }
        mutateSlot(for: peerID) { slot in
            slot.delayedHandshakeRecoveryWorkItem = nil
            slot.handshakeRecoveryCallbackID = nil
        }
        let handler = onHandshakeRecoveryRequired
        callbackQueue.async {
            handler?(request)
        }
    }

    private func consumeHandshakeRecoveryLocked(
        _ request: NoiseHandshakeRecoveryRequest
    ) {
        let peerID = slotKey(for: request.peerID)
        guard slots[peerID]?.pendingHandshakeRecoveryID == request.recoveryID else {
            return
        }
        mutateSlot(for: peerID) { $0.cancelDelayedHandshakeRecovery() }
    }

    /// Mesh handshakes normally use a 16-hex wire ID. Full Noise-key IDs are
    /// also accepted by internal callers when they exactly match the static
    /// key. Anything else fails closed: an identifier that can't be checked
    /// against the remote static key must never complete a handshake.
    private func authenticatedRemoteKey(
        _ remoteKey: Curve25519.KeyAgreement.PublicKey,
        matches claimedPeerID: PeerID
    ) -> Bool {
        let rawKey = remoteKey.rawRepresentation
        if claimedPeerID.isShort {
            return PeerID(publicKey: rawKey) == claimedPeerID
        }
        if let claimedNoiseKey = claimedPeerID.noiseKey {
            return claimedNoiseKey == rawKey
        }
        return false
    }

    // MARK: - Encryption/Decryption

    func encrypt(_ plaintext: Data, for peerID: PeerID) throws -> Data {
        let peerID = slotKey(for: peerID)
        return try managerQueue.sync {
            guard let session = slots[peerID]?.session else {
                throw NoiseSessionError.sessionNotFound
            }
            return try session.encrypt(plaintext)
        }
    }

    /// Encrypts only if `expected` still names the current established entry.
    /// A rekey between capability proof and media encryption therefore fails
    /// closed instead of sending on an unproven reconnect session.
    func encrypt(
        _ plaintext: Data,
        for peerID: PeerID,
        expectedSessionGeneration expected: UUID
    ) throws -> Data {
        let peerID = slotKey(for: peerID)
        return try managerQueue.sync {
            guard let slot = slots[peerID],
                  let session = slot.session,
                  session.isEstablished(),
                  slot.generation == expected else {
                throw NoiseEncryptionError.sessionNotEstablished
            }
            return try session.encrypt(plaintext)
        }
    }

    func decrypt(_ ciphertext: Data, from peerID: PeerID) throws -> Data {
        try decryptWithSessionGeneration(ciphertext, from: peerID).plaintext
    }

    func sessionGeneration(for peerID: PeerID) -> UUID? {
        let peerID = slotKey(for: peerID)
        return managerQueue.sync {
            guard let slot = slots[peerID],
                  slot.session?.isEstablished() == true else { return nil }
            return slot.generation
        }
    }

    /// Decrypts while holding the serial manager queue lock. Session promotion and
    /// removal serialize on the same queue, so the returned generation always names
    /// the exact session object that authenticated these bytes.
    func decryptWithSessionGeneration(
        _ ciphertext: Data,
        from peerID: PeerID,
        establishedGenerationIsReady: (UUID) -> Bool = { _ in true },
        authorizeDecrypt: () throws -> Void = {}
    ) throws -> (plaintext: Data, sessionGeneration: UUID) {
        let peerID = slotKey(for: peerID)
        return try managerQueue.sync {
            let slot = slots[peerID]
            if let session = slot?.session,
               session.isEstablished(),
               let generation = slot?.generation {
                // Keep the generation lock across the transport-readiness
                // check and decrypt. Promotion/restoration serializes on this
                // queue, so no new receive nonce can be consumed before BLE
                // installs state for the exact generation.
                guard establishedGenerationIsReady(generation) else {
                    throw NoiseEncryptionError.transportGenerationNotReady
                }
                try authorizeDecrypt()
                return (try session.decrypt(ciphertext), generation)
            }

            // Quarantine is receive-only: old keys cannot encrypt, advertise
            // an established generation, or authorize outbound state, but
            // legitimate in-flight ciphertext from the retained peer may
            // still advance and later resume on rollback. That holds next to
            // a responder and next to a recovery's own initiator.
            if let handshaking = slot?.session,
               handshaking.getState() == .handshaking,
               let quarantined = slot?.quarantinedTransport {
                try authorizeDecrypt()
                return (
                    try quarantined.session.decrypt(ciphertext),
                    quarantined.generation
                )
            }

            if slot?.session == nil, slot?.quarantinedTransport == nil {
                throw NoiseSessionError.sessionNotFound
            }
            throw NoiseEncryptionError.sessionNotEstablished
        }
    }

    func hasReceiveSession(for peerID: PeerID) -> Bool {
        let peerID = slotKey(for: peerID)
        return managerQueue.sync {
            guard let slot = slots[peerID] else { return false }
            if slot.session?.isEstablished() == true {
                return true
            }
            guard let handshaking = slot.session,
                  handshaking.getState() == .handshaking else {
                return false
            }
            return slot.quarantinedTransport?.session.isEstablished() == true
        }
    }

    /// Runs a state commit under the serial manager queue lock for the exact
    /// established session. Rekey, reconnect, and removal all serialize on the same queue.
    func withCurrentSessionGeneration<Result>(
        for peerID: PeerID,
        expected: UUID,
        _ body: () -> Result
    ) -> Result? {
        let peerID = slotKey(for: peerID)
        return managerQueue.sync {
            guard let slot = slots[peerID],
                  slot.session?.isEstablished() == true,
                  slot.generation == expected else { return nil }
            return body()
        }
    }

    // MARK: - Key Management

    func getRemoteStaticKey(for peerID: PeerID) -> Curve25519.KeyAgreement.PublicKey? {
        return getSession(for: peerID)?.getRemoteStaticPublicKey()
    }

    // MARK: - Session Rekeying

    func getSessionsNeedingRekey() -> [(peerID: PeerID, needsRekey: Bool)] {
        return managerQueue.sync {
            var needingRekey: [(peerID: PeerID, needsRekey: Bool)] = []

            for (peerID, slot) in slots {
                if let session = slot.session,
                   session.isEstablished(),
                   session.needsRenegotiation() {
                    needingRekey.append((peerID: peerID, needsRekey: true))
                }
            }

            return needingRekey
        }
    }

    func initiateRekey(for peerID: PeerID) throws -> NoiseHandshakeInitiation {
        try initiateReconnectHandshake(
            with: peerID,
            notifyOnTimeout: true,
            resetReason: .expired,
            authorize: {}
        )
    }
}
