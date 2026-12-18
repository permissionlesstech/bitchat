import BitFoundation
import Foundation

struct BLEAuthenticatedPeerStateObservation {
    let fingerprint: String
    let sessionGeneration: UUID
    let capabilities: PeerCapabilities
}

struct BLEPrivateMediaProofTimeoutMarker {
    let fingerprint: String
    let sessionGeneration: UUID?
    /// True when at least one active media send/retry waiter timed out; false
    /// when only the idle post-handshake watchdog expired before any media send.
    let hadActiveWaiter: Bool
}

struct BLEPrivateMediaProofWatchdog {
    let fingerprint: String
    let sessionGeneration: UUID
    let timeoutNonce: UUID
}

struct BLEPendingPrivateMediaPolicyResolution {
    let fingerprint: String
    var sessionGeneration: UUID?
    var timeoutNonce: UUID
    var completions: [UUID: @MainActor @Sendable (PrivateMediaSendPolicy) -> Void]
}

enum BLEPeerStateProbeDecision: Equatable {
    case sendNow
    case retryAfter(TimeInterval)
    case skip
}

struct BLEAuthenticatedPeerStateSendProgress {
    let sessionGeneration: UUID
    var sentInitial = false
    var sentEcho = false
    var probeCount = 0
    var extraEchoCount = 0
    var lastOutboundAt: Date?
}

/// Lock-backed private-media session state: which Noise generation each
/// peer's capability proof, peer-state exchange, and policy waiters are
/// bound to. A fresh Noise authentication rotates the generation UUID, so
/// stale proof timers and proof packets cannot classify a replacement
/// session.
///
/// Lock-backed rather than engine-confined for two reasons: the send
/// policy is answered synchronously on the main actor, and several
/// transitions run inside noise-manager critical sections that the engine
/// is sync-waiting on (where re-entering the engine would self-deadlock,
/// but taking a leaf lock is safe). Every method is one whole transition
/// under the lock, so no caller can observe a torn intermediate state.
final class BLEPrivateMediaSessionStore: @unchecked Sendable {
    private struct PeerSessionState {
        var sessionGeneration: UUID?
        var authenticatedState: BLEAuthenticatedPeerStateObservation?
        var presence: RotatingPresence?
        var observedPresence = false
        var offer: (epoch: UInt32, link: BLEIngressLinkID)?
        var retryOffer: (epoch: UInt32, link: BLEIngressLinkID)?
        var sentEpoch: UInt32?
        var proofTimeoutMarker: BLEPrivateMediaProofTimeoutMarker?
        var proofWatchdog: BLEPrivateMediaProofWatchdog?
        var pendingPolicyResolution: BLEPendingPrivateMediaPolicyResolution?
        var stateSendProgress: BLEAuthenticatedPeerStateSendProgress?
        /// Parked outbound queues must stay parked until the convergence retry
        /// re-authenticates: a timeout-restore brings back keys the counterpart
        /// may have already discarded, so nothing — not even the capability-
        /// proof watchdog — may drain the queues under them.
        var outboundConvergenceDeferred = false

        var isEmpty: Bool {
            sessionGeneration == nil
                && authenticatedState == nil
                && proofTimeoutMarker == nil
                && proofWatchdog == nil
                && pendingPolicyResolution == nil
                && stateSendProgress == nil
                && !outboundConvergenceDeferred
        }
    }

    private let lock = NSLock()
    private var peers: [PeerID: PeerSessionState] = [:]

    private func pruneIfEmpty(_ peerID: PeerID) {
        if peers[peerID]?.isEmpty == true {
            peers.removeValue(forKey: peerID)
        }
    }

    // MARK: Reads

    func currentGeneration(for peerID: PeerID) -> UUID? {
        lock.withLock { peers[peerID]?.sessionGeneration }
    }

    /// The exact current generation iff it authenticated both encrypted
    /// private media (bit 8) and durable receipts/retry (bit 9).
    func receiptSessionGeneration(for peerID: PeerID, currentNoiseGeneration: UUID?) -> UUID? {
        lock.withLock {
            guard let state = peers[peerID],
                  let generation = state.sessionGeneration,
                  generation == currentNoiseGeneration,
                  let authenticated = state.authenticatedState,
                  authenticated.sessionGeneration == generation,
                  authenticated.capabilities.contains(.privateMedia),
                  authenticated.capabilities.contains(.privateMediaReceipts) else {
                return nil
            }
            return generation
        }
    }

    /// One consistent view of the state the send-policy calculus needs.
    func policyInputs(for peerID: PeerID) -> (
        sessionGeneration: UUID?,
        authenticatedState: BLEAuthenticatedPeerStateObservation?,
        timedOut: BLEPrivateMediaProofTimeoutMarker?
    ) {
        lock.withLock {
            let state = peers[peerID]
            return (
                state?.sessionGeneration,
                state?.authenticatedState,
                state?.proofTimeoutMarker
            )
        }
    }

    func hasPendingPolicyResolution(for peerID: PeerID) -> Bool {
        lock.withLock { peers[peerID]?.pendingPolicyResolution != nil }
    }

    func hasAuthenticatedState(for peerID: PeerID, generation: UUID) -> Bool {
        lock.withLock {
            guard let state = peers[peerID],
                  state.sessionGeneration == generation,
                  let authenticated = state.authenticatedState else {
                return false
            }
            return authenticated.sessionGeneration == generation
        }
    }

    func canProbePeerState(
        for peerID: PeerID,
        maxProbes: Int = TransportConfig.privateMediaCapabilityProofMaxProbesPerGeneration
    ) -> Bool {
        lock.withLock {
            guard let state = peers[peerID],
                  let generation = state.sessionGeneration,
                  state.authenticatedState == nil,
                  !state.outboundConvergenceDeferred,
                  let progress = state.stateSendProgress,
                  progress.sessionGeneration == generation else {
                return false
            }
            return progress.probeCount < maxProbes
        }
    }

    /// The live proof-timeout identity for a peer (watchdog first, then a
    /// registered waiter) — what a forced/expired timeout must present.
    func proofTimeoutTarget(for peerID: PeerID) -> (fingerprint: String, generation: UUID?, nonce: UUID)? {
        lock.withLock {
            if let watchdog = peers[peerID]?.proofWatchdog {
                return (watchdog.fingerprint, watchdog.sessionGeneration, watchdog.timeoutNonce)
            }
            if let pending = peers[peerID]?.pendingPolicyResolution {
                return (pending.fingerprint, pending.sessionGeneration, pending.timeoutNonce)
            }
            return nil
        }
    }

    // MARK: Ephemeral direct presence (shares the exact proof lifecycle)

    enum PresenceInstallation: Equatable {
        case ignored
        case installed(shouldSendHint: Bool)
    }

    /// Install the peer's signed alias independently of our own radio admission.
    /// Duplicate echoes never reset observation or trigger an immediate retry.
    func installPresence(
        _ offer: RotatingPresence, for peer: PeerID, generation: UUID
    ) -> PresenceInstallation {
        lock.withLock {
            guard var state = peers[peer], state.sessionGeneration == generation,
                  state.authenticatedState?.sessionGeneration == generation else { return .ignored }
            let epoch = UInt32(offer.outgoing.timestamp / 3_600_000)
            if let previous = state.presence {
                guard previous.epoch <= offer.epoch else { return .ignored }
                if previous.epoch == offer.epoch,
                   previous.outgoing.timestamp / 3_600_000 >= UInt64(epoch) { return .ignored }
            }
            if state.presence?.epoch != offer.epoch { state.observedPresence = false }
            state.presence = offer
            // A fast peer may roll over before us. Updating its binding must
            // neither suppress our next offer nor resend our old alias.
            peers[peer] = state
            return .installed(shouldSendHint: state.sentEpoch.map { epoch > $0 } ?? true)
        }
    }

    enum PresenceObservation: String {
        case accepted = "hint-accepted"
        case noBinding = "hint-no-binding"
        case duplicate = "hint-duplicate"
        case invalid = "hint-invalid"
    }

    func observePresence(
        _ packet: BitchatPacket, for peer: PeerID, generation: UUID, at date: Date
    ) -> PresenceObservation {
        lock.withLock {
            guard let state = peers[peer], state.sessionGeneration == generation,
                  let presence = state.presence else { return .noBinding }
            guard !state.observedPresence else { return .duplicate }
            guard presence.matches(packet, at: date) else { return .invalid }
            peers[peer]?.observedPresence = true
            return .accepted
        }
    }

    func notePresenceOffer(
        for peer: PeerID, generation: UUID, epoch: UInt32, link: BLEIngressLinkID, accepted: Bool
    ) {
        lock.withLock {
            guard let state = peers[peer], state.sessionGeneration == generation else { return }
            if let last = state.offer, last.epoch > epoch { return }
            if accepted {
                peers[peer]?.offer = (epoch, link)
                peers[peer]?.retryOffer = nil
            } else if state.offer?.epoch != epoch {
                peers[peer]?.retryOffer = (epoch, link)
            }
        }
    }

    func presenceOfferLink(for peer: PeerID, generation: UUID, epoch: UInt32) -> BLEIngressLinkID? {
        lock.withLock {
            guard let state = peers[peer], state.sessionGeneration == generation,
                  let offer = state.offer, offer.epoch == epoch else { return nil }
            return offer.link
        }
    }

    /// Commit only a successful hint on the exact link that accepted this epoch's proof.
    func notePresenceSent(for peer: PeerID, generation: UUID, epoch: UInt32, link: BLEIngressLinkID) {
        lock.withLock {
            guard let state = peers[peer], state.sessionGeneration == generation, state.presence != nil,
                  state.offer?.epoch == epoch, state.offer?.link == link else { return }
            peers[peer]?.sentEpoch = epoch
        }
    }

    /// A first offer may be blocked before either side has advertised support.
    /// Retry the failed direct write, never a successful one to a legacy peer.
    func failedInitialOffers(epoch: UInt32) -> [(PeerID, UUID, BLEIngressLinkID)] {
        lock.withLock {
            peers.compactMap { peer, state in
                guard !state.outboundConvergenceDeferred, state.presence == nil,
                      let generation = state.sessionGeneration,
                      let retry = state.retryOffer, retry.epoch <= epoch else { return nil }
                return (peer, generation, retry.link)
            }
        }
    }

    /// This read never consumes an offer. A temporarily unavailable link
    /// can still participate on a later tick of the same epoch.
    func presenceRefreshesDue(epoch: UInt32) -> [(PeerID, UUID, RotatingPresence)] {
        lock.withLock {
            peers.compactMap { peer, state in
                guard !state.outboundConvergenceDeferred, let generation = state.sessionGeneration,
                      let presence = state.presence else { return nil }
                if let last = state.sentEpoch, last >= epoch { return nil }
                if let offer = state.offer, offer.epoch > epoch { return nil }
                return (peer, generation, presence)
            }
        }
    }

    // MARK: Generation transitions

    /// Installs a freshly authenticated generation: rotates the proof
    /// watchdog, resets peer-state send progress, and re-binds any pending
    /// policy waiters whose fingerprint still matches (mismatched waiters
    /// are rejected and returned for completion). Returns nil when the
    /// generation is already current — the same-generation reconciliation
    /// path, which must not re-arm proof machinery.
    func beginAuthenticatedGeneration(
        for peerID: PeerID,
        fingerprint: String,
        generation: UUID
    ) -> (watchdogNonce: UUID, rejected: [@MainActor @Sendable (PrivateMediaSendPolicy) -> Void])? {
        lock.withLock {
            var state = peers[peerID] ?? PeerSessionState()
            guard state.sessionGeneration != generation else { return nil }
            let watchdogNonce = UUID()
            state.sessionGeneration = generation
            state.authenticatedState = nil
            state.presence = nil
            state.observedPresence = false
            state.offer = nil
            state.retryOffer = nil
            state.sentEpoch = nil
            state.proofTimeoutMarker = nil
            state.proofWatchdog = BLEPrivateMediaProofWatchdog(
                fingerprint: fingerprint,
                sessionGeneration: generation,
                timeoutNonce: watchdogNonce
            )
            state.stateSendProgress =
                BLEAuthenticatedPeerStateSendProgress(sessionGeneration: generation)

            guard var pending = state.pendingPolicyResolution else {
                peers[peerID] = state
                return (watchdogNonce, [])
            }
            guard pending.fingerprint.caseInsensitiveCompare(fingerprint) == .orderedSame else {
                state.pendingPolicyResolution = nil
                peers[peerID] = state
                return (watchdogNonce, Array(pending.completions.values))
            }
            pending.sessionGeneration = generation
            pending.timeoutNonce = watchdogNonce
            state.pendingPolicyResolution = pending
            peers[peerID] = state
            return (watchdogNonce, [])
        }
    }

    /// Records a verified authenticated-peer-state packet for the current
    /// generation: pins the observation, retires proof timers, and releases
    /// matching policy waiters. Returns nil when the generation is no longer
    /// current (the caller's lease raced a replacement).
    func applyAuthenticatedPeerState(
        for peerID: PeerID,
        fingerprint: String,
        generation: UUID,
        capabilities: PeerCapabilities
    ) -> [@MainActor @Sendable (PrivateMediaSendPolicy) -> Void]? {
        lock.withLock {
            guard var state = peers[peerID], state.sessionGeneration == generation else { return nil }
            state.authenticatedState = BLEAuthenticatedPeerStateObservation(
                fingerprint: fingerprint,
                sessionGeneration: generation,
                capabilities: capabilities
            )
            state.proofTimeoutMarker = nil
            state.proofWatchdog = nil
            let pending = state.pendingPolicyResolution
            state.pendingPolicyResolution = nil
            peers[peerID] = state
            guard let pending,
                  pending.fingerprint.caseInsensitiveCompare(fingerprint) == .orderedSame,
                  pending.sessionGeneration == generation else {
                return []
            }
            return Array(pending.completions.values)
        }
    }

    /// Consumes one peer-state send slot (initial or echo) for the current
    /// generation. Returns whether the packet should actually go out.
    func markPeerStateSend(for peerID: PeerID, echo: Bool, now: Date = Date()) -> Bool {
        lock.withLock {
            guard var state = peers[peerID],
                  let generation = state.sessionGeneration,
                  var progress = state.stateSendProgress,
                  progress.sessionGeneration == generation else { return false }
            if echo {
                guard !progress.sentEcho else { return false }
                progress.sentEcho = true
            } else {
                guard !progress.sentInitial else { return false }
                progress.sentInitial = true
            }
            progress.lastOutboundAt = now
            state.stateSendProgress = progress
            peers[peerID] = state
            return true
        }
    }

    /// Consumes a bounded re-probe slot when an established session still lacks
    /// the peer's authenticated capability proof (e.g. initial `0x21` dropped
    /// in BLE post-handshake congestion).
    func markPeerStateProbe(
        for peerID: PeerID,
        expectedGeneration: UUID? = nil,
        now: Date = Date(),
        minInterval: TimeInterval = TransportConfig.privateMediaCapabilityProofProbeMinIntervalSeconds,
        maxProbes: Int = TransportConfig.privateMediaCapabilityProofMaxProbesPerGeneration
    ) -> BLEPeerStateProbeDecision {
        lock.withLock {
            guard var state = peers[peerID],
                  let generation = state.sessionGeneration,
                  expectedGeneration == nil || expectedGeneration == generation,
                  state.authenticatedState == nil,
                  !state.outboundConvergenceDeferred,
                  var progress = state.stateSendProgress,
                  progress.sessionGeneration == generation,
                  progress.probeCount < maxProbes else {
                return .skip
            }
            if let lastOutbound = progress.lastOutboundAt {
                let elapsed = now.timeIntervalSince(lastOutbound)
                if elapsed < minInterval {
                    return .retryAfter(max(0.05, minInterval - elapsed))
                }
            }
            progress.probeCount += 1
            progress.lastOutboundAt = now
            state.stateSendProgress = progress
            peers[peerID] = state
            return .sendNow
        }
    }

    /// Consumes an echo reply slot on receiving a peer's `0x21`. The first echo
    /// always sends immediately so initiator/responder converge in one RTT;
    /// subsequent echoes are rate-limited and capped so a peer recovering from
    /// a dropped echo can converge without causing echo ping-pong storms.
    func markPeerStateEchoReply(
        for peerID: PeerID,
        now: Date = Date(),
        minInterval: TimeInterval = TransportConfig.privateMediaCapabilityProofProbeMinIntervalSeconds,
        maxExtraEchoes: Int = TransportConfig.privateMediaCapabilityProofMaxProbesPerGeneration
    ) -> Bool {
        lock.withLock {
            guard var state = peers[peerID],
                  let generation = state.sessionGeneration,
                  !state.outboundConvergenceDeferred,
                  var progress = state.stateSendProgress,
                  progress.sessionGeneration == generation else {
                return false
            }
            if !progress.sentEcho {
                progress.sentEcho = true
                progress.lastOutboundAt = now
                state.stateSendProgress = progress
                peers[peerID] = state
                return true
            }
            guard progress.extraEchoCount < maxExtraEchoes else { return false }
            if let lastOutbound = progress.lastOutboundAt,
               now.timeIntervalSince(lastOutbound) < minInterval {
                return false
            }
            progress.extraEchoCount += 1
            progress.lastOutboundAt = now
            state.stateSendProgress = progress
            peers[peerID] = state
            return true
        }
    }

    /// Clears a passive post-handshake timeout marker (never an authenticated
    /// downgrade) when an explicit media send/retry wants to actively re-probe
    /// a previously-capable peer over an established session.
    func clearPassiveTimeoutForProbe(
        for peerID: PeerID,
        fingerprint: String,
        currentNoiseGeneration: UUID?,
        maxProbes: Int = TransportConfig.privateMediaCapabilityProofMaxProbesPerGeneration
    ) -> Bool {
        lock.withLock {
            guard var state = peers[peerID],
                  let generation = state.sessionGeneration,
                  generation == currentNoiseGeneration,
                  state.authenticatedState == nil,
                  !state.outboundConvergenceDeferred,
                  let timedOut = state.proofTimeoutMarker,
                  !timedOut.hadActiveWaiter,
                  timedOut.sessionGeneration == generation,
                  timedOut.fingerprint.caseInsensitiveCompare(fingerprint) == .orderedSame,
                  let progress = state.stateSendProgress,
                  progress.sessionGeneration == generation,
                  progress.probeCount < maxProbes else {
                return false
            }
            state.proofTimeoutMarker = nil
            // Allow the explicit active re-probe to fire immediately without
            // waiting on the idle handshake timestamp while keeping probeCount
            // capped per generation.
            var updatedProgress = progress
            updatedProgress.lastOutboundAt = nil
            state.stateSendProgress = updatedProgress
            peers[peerID] = state
            return true
        }
    }

    // MARK: Outbound convergence deferral

    func setOutboundDeferredUntilConvergence(_ peerID: PeerID) {
        lock.withLock { peers[peerID, default: PeerSessionState()].outboundConvergenceDeferred = true }
    }

    func clearOutboundDeferredUntilConvergence(_ peerID: PeerID) {
        lock.withLock {
            peers[peerID]?.outboundConvergenceDeferred = false
            pruneIfEmpty(peerID)
        }
    }

    // MARK: Proof timeout

    /// Expires a proof deadline if its nonce/generation/fingerprint still
    /// identify the live watchdog or waiter set. On expiry the timeout
    /// marker is pinned and any waiters are returned for completion.
    /// `deferredOutbound` reports whether the peer's parked queues must
    /// stay parked (timeout-restore pending its convergence retry).
    func expireProofDeadline(
        for peerID: PeerID,
        fingerprint: String,
        sessionGeneration: UUID?,
        nonce: UUID
    ) -> (expired: Bool, deferredOutbound: Bool, completions: [@MainActor @Sendable (PrivateMediaSendPolicy) -> Void]) {
        lock.withLock {
            guard var state = peers[peerID] else { return (false, false, []) }
            let pending = state.pendingPolicyResolution
            let pendingMatches = pending?.timeoutNonce == nonce
                && pending?.sessionGeneration == sessionGeneration
                && pending?.fingerprint.caseInsensitiveCompare(fingerprint) == .orderedSame
            let watchdog = state.proofWatchdog
            let watchdogMatches = sessionGeneration != nil
                && watchdog?.timeoutNonce == nonce
                && watchdog?.sessionGeneration == sessionGeneration
                && watchdog?.fingerprint.caseInsensitiveCompare(fingerprint) == .orderedSame
            guard pendingMatches || watchdogMatches else {
                return (false, false, [])
            }
            var completions: [@MainActor @Sendable (PrivateMediaSendPolicy) -> Void] = []
            if pendingMatches, let pending {
                completions = Array(pending.completions.values)
                state.pendingPolicyResolution = nil
            }
            if watchdogMatches {
                state.proofWatchdog = nil
            }
            state.proofTimeoutMarker = BLEPrivateMediaProofTimeoutMarker(
                fingerprint: fingerprint,
                sessionGeneration: sessionGeneration,
                hadActiveWaiter: !completions.isEmpty
            )
            peers[peerID] = state
            return (true, state.outboundConvergenceDeferred, completions)
        }
    }

    /// Registers a policy-resolution waiter for a peer still awaiting its
    /// capability proof. Joins the existing waiter set when fingerprints
    /// match (bounded), otherwise starts one, reusing the live watchdog's
    /// deadline identity when it covers the same fingerprint/generation so
    /// only one timeout is ever in flight. `shouldSchedule` tells the
    /// caller to arm a fresh deadline.
    func registerPolicyResolution(
        for peerID: PeerID,
        fingerprint: String,
        requestID: UUID,
        completion: @escaping @MainActor @Sendable (PrivateMediaSendPolicy) -> Void
    ) -> (registered: Bool, shouldSchedule: Bool, nonce: UUID, generation: UUID?) {
        lock.withLock {
            var state = peers[peerID] ?? PeerSessionState()
            let generation = state.sessionGeneration
            if var pending = state.pendingPolicyResolution {
                guard pending.fingerprint.caseInsensitiveCompare(fingerprint) == .orderedSame,
                      pending.completions.count
                        < TransportConfig.privateMediaCapabilityProofWaitersPerPeerCap else {
                    return (false, false, UUID(), generation)
                }
                pending.completions[requestID] = completion
                state.pendingPolicyResolution = pending
                peers[peerID] = state
                return (true, false, pending.timeoutNonce, pending.sessionGeneration)
            }

            let pendingPeerCount = peers.values.reduce(0) { $0 + ($1.pendingPolicyResolution != nil ? 1 : 0) }
            guard pendingPeerCount
                    < TransportConfig.privateMediaCapabilityProofPendingPeerCap else {
                return (false, false, UUID(), generation)
            }
            let currentWatchdog = state.proofWatchdog
            let reusesWatchdog = currentWatchdog?.fingerprint
                .caseInsensitiveCompare(fingerprint) == .orderedSame
                && currentWatchdog?.sessionGeneration == generation
            let nonce: UUID = (reusesWatchdog ? currentWatchdog?.timeoutNonce : nil) ?? UUID()
            state.pendingPolicyResolution =
                BLEPendingPrivateMediaPolicyResolution(
                    fingerprint: fingerprint,
                    sessionGeneration: generation,
                    timeoutNonce: nonce,
                    completions: [requestID: completion]
                )
            peers[peerID] = state
            return (true, !reusesWatchdog, nonce, generation)
        }
    }

    // MARK: Teardown

    /// A session clear retires every generation-bound record. Waiters are
    /// kept but rebased onto a nil generation with a fresh deadline nonce,
    /// returned so the caller re-arms their timeout.
    func clearSession(for peerID: PeerID) -> (fingerprint: String, nonce: UUID)? {
        lock.withLock {
            guard var state = peers[peerID] else { return nil }
            state.sessionGeneration = nil
            state.authenticatedState = nil
            state.presence = nil
            state.observedPresence = false
            state.offer = nil
            state.retryOffer = nil
            state.sentEpoch = nil
            state.proofTimeoutMarker = nil
            state.proofWatchdog = nil
            state.stateSendProgress = nil
            state.outboundConvergenceDeferred = false
            guard var pending = state.pendingPolicyResolution else {
                peers.removeValue(forKey: peerID)
                return nil
            }
            let nonce = UUID()
            pending.sessionGeneration = nil
            pending.timeoutNonce = nonce
            state.pendingPolicyResolution = pending
            peers[peerID] = state
            return (pending.fingerprint, nonce)
        }
    }

    /// Panic wipe: these records belong to pre-panic transfer state, and
    /// invoking their callbacks would let queued UI work recreate or resend
    /// wiped media — drop everything.
    func panicReset() {
        lock.withLock {
            peers.removeAll()
        }
    }
}

extension BLEPrivateMediaSessionStore {
    /// The current generation iff its authenticated peer state proved the
    /// private-media capability (and, when required, durable receipts).
    func provenGeneration(for peerID: PeerID, requireReceipts: Bool) -> UUID? {
        let inputs = policyInputs(for: peerID)
        guard let generation = inputs.sessionGeneration,
              let authenticated = inputs.authenticatedState,
              authenticated.sessionGeneration == generation,
              authenticated.capabilities.contains(.privateMedia) else { return nil }
        if requireReceipts {
            guard authenticated.capabilities.contains(.privateMediaReceipts) else { return nil }
        }
        return generation
    }
}
