//
// UWBRangingService.swift
// bitchat
//
// Band 1 (Centimeter Precision): Ultra Wideband (`NearbyInteraction`) service
// powering two hardware-grounded features:
// 1. Indoor, zero-GPS centimeter distance & directional bearing for Offline
//    Crew Radar (`CrewRadarSheetView`).
// 2. Speed-of-light "Point-to-Verify" physical proximity verification bound to
//    an authenticated Noise XX session.
//
// Privacy & security invariants:
// - `NIDiscoveryToken` bytes ONLY travel inside an established Noise XX session
//   (`NoisePayloadType.uwbHandshake`, 0x23) — never in cleartext BLE announces.
// - Measurements live strictly in RAM with automatic 10-second staleness expiry.
// - Hard-disabled in Stealth Mode and torn down synchronously on panic wipe.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import CryptoKit
import Foundation
import Observation
import Security
#if canImport(NearbyInteraction) && os(iOS)
import NearbyInteraction
#endif

// MARK: - Value Models

struct UWBDirectionVector: Equatable, Sendable {
    let x: Float
    let z: Float

    /// Horizontal pointing angle relative to phone's forward axis (`-z`), in radians `[-pi, pi]`.
    /// `0` = straight ahead, `+pi/2` = right, `-pi/2` = left.
    var azimuthRadians: Float {
        atan2(x, -z)
    }

    /// Horizontal pointing angle in degrees `[-180, 180]`.
    var azimuthDegrees: Double {
        Double(azimuthRadians) * 180.0 / .pi
    }
}

struct UWBRangingSample: Equatable, Identifiable, Sendable {
    var id: PeerID { peerID }

    let peerID: PeerID
    let distanceMeters: Float
    let direction: UWBDirectionVector?
    let timestamp: Date

    var formattedDistance: String {
        if distanceMeters < 1.0 {
            let cm = max(1, Int((distanceMeters * 100.0).rounded()))
            return "\(cm) cm"
        }
        return String(format: "%.1f m", distanceMeters)
    }
}

enum UWBProximityVerificationState: Equatable, Sendable {
    case idle
    case awaitingToken(peerID: PeerID)
    case ranging(peerID: PeerID, distanceMeters: Float?, consecutiveCloseSamples: Int, requiredSamples: Int)
    /// Proximity (`<= 35 cm`) converged AND both peers exchanged Noise-bound
    /// nonces and discovery tokens. The user MUST confirm `sasCode` matches
    /// on both phones before marking the Noise identity verified (defeats
    /// token-forwarding MITM attacks).
    case readyToConfirm(peerID: PeerID, fingerprint: String, measuredDistanceMeters: Float, sasCode: String)
    case failed(reason: String)
}

enum UWBProximityVerificationPolicy {
    /// Maximum physical separation (35 cm) required to prove two phones are
    /// physically held together via UWB time-of-flight physics.
    static let maxVerificationDistanceMeters: Float = 0.35
    /// Consecutive close readings needed to filter multipath jitter.
    static let requiredConsecutiveSamples = 3
    /// Maximum time window spanning the consecutive close samples.
    static let convergenceWindowSeconds: TimeInterval = 4.0
    /// Maximum allowed age for a UWB reading before it is considered stale.
    static let sampleTTLSeconds: TimeInterval = 10.0

    private static let sasDomainSeparator = Data("bitchat-uwb-sas-v1".utf8)

    /// Derives a symmetric 6-digit Short Authentication String (SAS) bound to
    /// BOTH peers' Noise static fingerprints, BOTH ephemeral nonces, and BOTH
    /// UWB discovery tokens. Order-independent so initiator and responder
    /// compute the exact same code iff they share the same Noise identities;
    /// a token-forwarding MITM causes the two phones to show mismatched codes.
    static func deriveShortAuthCode(
        localFingerprint: String,
        remoteFingerprint: String,
        localNonce: Data,
        remoteNonce: Data,
        localTokenData: Data,
        remoteTokenData: Data
    ) -> String {
        let fpA = Data(localFingerprint.lowercased().utf8)
        let fpB = Data(remoteFingerprint.lowercased().utf8)
        let (fpLo, fpHi) = fpA.lexicographicallyPrecedes(fpB) ? (fpA, fpB) : (fpB, fpA)

        let (nonceLo, nonceHi) = localNonce.lexicographicallyPrecedes(remoteNonce)
            ? (localNonce, remoteNonce)
            : (remoteNonce, localNonce)

        let tokHashA = Data(SHA256.hash(data: localTokenData))
        let tokHashB = Data(SHA256.hash(data: remoteTokenData))
        let (tokLo, tokHi) = tokHashA.lexicographicallyPrecedes(tokHashB)
            ? (tokHashA, tokHashB)
            : (tokHashB, tokHashA)

        var preimage = Data()
        preimage.append(sasDomainSeparator)
        preimage.append(0x00)
        preimage.append(fpLo)
        preimage.append(0x00)
        preimage.append(fpHi)
        preimage.append(0x00)
        preimage.append(nonceLo)
        preimage.append(nonceHi)
        preimage.append(tokLo)
        preimage.append(tokHi)

        let digest = Data(SHA256.hash(data: preimage))
        let raw = digest.prefix(4).readBigEndian(UInt32.self) ?? 0
        let code = raw % 1_000_000
        return String(format: "%03u %03u", code / 1000, code % 1000)
    }
}

// MARK: - Hardware Backend Abstraction

@MainActor
protocol UWBSessionBackend: AnyObject {
    var isHardwareSupported: Bool { get }
    var supportsDirectionMeasurement: Bool { get }

    /// Allocates an `NISession` for `peerID` and returns the secure-archived
    /// local `NIDiscoveryToken` bytes, or `nil` if UWB is unsupported.
    func createSession(
        for peerID: PeerID,
        onUpdate: @escaping @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void,
        onInvalidated: @escaping @MainActor @Sendable (String) -> Void
    ) -> Data?

    /// Feeds the peer's archived `NIDiscoveryToken` into the session and starts ranging.
    @discardableResult
    func runSession(for peerID: PeerID, remoteTokenData: Data) -> Bool

    func invalidateSession(for peerID: PeerID)
    func invalidateAll()
}

#if canImport(NearbyInteraction) && os(iOS)
@MainActor
final class LiveNearbyInteractionBackend: UWBSessionBackend {
    private final class SessionDelegateBridge: NSObject, NISessionDelegate, @unchecked Sendable {
        let onUpdate: @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void
        let onInvalidated: @MainActor @Sendable (String) -> Void

        init(
            onUpdate: @escaping @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void,
            onInvalidated: @escaping @MainActor @Sendable (String) -> Void
        ) {
            self.onUpdate = onUpdate
            self.onInvalidated = onInvalidated
        }

        func session(_ session: NISession, didUpdate nearbyObjects: [NINearbyObject]) {
            guard let first = nearbyObjects.first else { return }
            let distance = first.distance
            let direction: UWBDirectionVector? = first.direction.map {
                UWBDirectionVector(x: $0.x, z: $0.z)
            }
            Task { @MainActor in
                self.onUpdate(distance, direction)
            }
        }

        func sessionWasSuspended(_ session: NISession) {
            Task { @MainActor in
                self.onInvalidated(String(
                    localized: "verification.uwb.error.session_suspended",
                    defaultValue: "UWB session suspended",
                    comment: "Error message when iOS suspends an active NearbyInteraction UWB session"
                ))
            }
        }

        func session(_ session: NISession, didInvalidateWith error: Error) {
            let reason = error.localizedDescription
            Task { @MainActor in
                self.onInvalidated(reason)
            }
        }
    }

    private struct ActiveHandle {
        let session: NISession
        let delegate: SessionDelegateBridge
    }

    private var handles: [PeerID: ActiveHandle] = [:]

    var isHardwareSupported: Bool {
        NISession.deviceCapabilities.supportsPreciseDistanceMeasurement
    }

    var supportsDirectionMeasurement: Bool {
        NISession.deviceCapabilities.supportsDirectionMeasurement
    }

    func createSession(
        for peerID: PeerID,
        onUpdate: @escaping @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void,
        onInvalidated: @escaping @MainActor @Sendable (String) -> Void
    ) -> Data? {
        guard isHardwareSupported else { return nil }
        invalidateSession(for: peerID)

        let session = NISession()
        let bridge = SessionDelegateBridge(onUpdate: onUpdate, onInvalidated: onInvalidated)
        session.delegate = bridge
        guard let token = session.discoveryToken,
              let archived = try? NSKeyedArchiver.archivedData(
                withRootObject: token,
                requiringSecureCoding: true
              ),
              archived.count <= UWBHandshakePayload.maxDiscoveryTokenBytes else {
            session.invalidate()
            return nil
        }
        handles[peerID] = ActiveHandle(session: session, delegate: bridge)
        return archived
    }

    @discardableResult
    func runSession(for peerID: PeerID, remoteTokenData: Data) -> Bool {
        guard let handle = handles[peerID],
              remoteTokenData.count <= UWBHandshakePayload.maxDiscoveryTokenBytes,
              let peerToken = try? NSKeyedUnarchiver.unarchivedObject(
                ofClass: NIDiscoveryToken.self,
                from: remoteTokenData
              ) else {
            return false
        }
        let config = NINearbyPeerConfiguration(peerToken: peerToken)
        handle.session.run(config)
        return true
    }

    func invalidateSession(for peerID: PeerID) {
        guard let handle = handles.removeValue(forKey: peerID) else { return }
        handle.session.invalidate()
    }

    func invalidateAll() {
        for handle in handles.values {
            handle.session.invalidate()
        }
        handles.removeAll()
    }
}
#else
@MainActor
final class UnsupportedUWBBackend: UWBSessionBackend {
    var isHardwareSupported: Bool { false }
    var supportsDirectionMeasurement: Bool { false }

    func createSession(
        for peerID: PeerID,
        onUpdate: @escaping @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void,
        onInvalidated: @escaping @MainActor @Sendable (String) -> Void
    ) -> Data? {
        nil
    }

    @discardableResult
    func runSession(for peerID: PeerID, remoteTokenData: Data) -> Bool {
        false
    }

    func invalidateSession(for peerID: PeerID) {}
    func invalidateAll() {}
}
#endif

// MARK: - Service

@Observable
@MainActor
final class UWBRangingService {
    static let shared = UWBRangingService()

    static let maxActiveSessions = 6
    static let maxTrackedLegacyPeers = 64
    static let defaultTokenExchangeTimeoutSeconds: TimeInterval = 8.0
    static let defaultPostConfirmSessionGraceSeconds: TimeInterval = 5.0
    static let defaultCrewRadarRetryDelaySeconds: TimeInterval = 1.5

    private struct PeerSessionMeta {
        var purpose: UWBRangingPurpose
        let localTokenData: Data
        var localNonce: Data?
        var groupID: Data?
        /// Single-use pre-rotation initiation nonce. If a legacy peer without
        /// timestamp fencing processes a reordered obsolete initiation after
        /// our retry and replies echoing this nonce, we send at most one
        /// bounded repair to restore convergence.
        var supersededRetryNonce: Data?
        /// Lower-generation initiation nonce for the same `localTokenData`
        /// when re-sending an unacknowledged `.proximityVerify` retry with a
        /// fresh `localNonce`. Accepted only until `localNonce` matches, after
        /// which it is retired so obsolete responder replies cannot overwrite
        /// the higher-generation responder nonce.
        var priorSameTokenNonce: Data?
        /// True once a reciprocal reply echoing our current `localNonce` has
        /// been accepted, proving the peer already processed our active initiation.
        var remoteMatchedLocalNonce: Bool
        var remoteTokenData: Data?
        var remoteTimestampMs: UInt64
        var remoteHasMonotonicTimestamp: Bool
        let startedAt: Date
    }

    private struct VerificationProgress {
        let peerID: PeerID
        let localFingerprint: String
        let remoteFingerprint: String
        var localNonce: Data
        var remoteNonce: Data?
        let localTokenData: Data
        var remoteTokenData: Data?
        var closeSampleTimestamps: [Date]
    }

    private struct PostConfirmContext {
        let localFingerprint: String
        let remoteFingerprint: String
        let localNonce: Data
        var confirmedRemoteNonce: Data
        let localTokenData: Data
        let remoteTokenData: Data
        let measuredDistanceMeters: Float
        var awaitingReconciliation: Bool
        var reconciledSASCode: String?
    }

    private(set) var isEnabled: Bool
    private(set) var activeSamples: [PeerID: UWBRangingSample] = [:]
    private(set) var activeSessionPeers: Set<PeerID> = []
    private(set) var verificationState: UWBProximityVerificationState = .idle

    @ObservationIgnored private let backend: any UWBSessionBackend
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let tokenExchangeTimeoutSeconds: TimeInterval
    @ObservationIgnored private let postConfirmSessionGraceSeconds: TimeInterval
    @ObservationIgnored private let crewRadarRetryDelaySeconds: TimeInterval
    @ObservationIgnored private var sessions: [PeerID: PeerSessionMeta] = [:]
    @ObservationIgnored private var lastCrewRadarPublishByPeer: [PeerID: Date] = [:]
    private static let crewRadarPublishMinInterval: TimeInterval = 0.10
    @ObservationIgnored private var verificationProgress: VerificationProgress?
    @ObservationIgnored private var authorizedProximityVerifyPeer: PeerID?
    @ObservationIgnored private var tokenExchangeTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var postConfirmCleanupTasks: [PeerID: Task<Void, Never>] = [:]
    @ObservationIgnored private var postConfirmContexts: [PeerID: PostConfirmContext] = [:]
    @ObservationIgnored private var crewRadarRetryTasks: [PeerID: Task<Void, Never>] = [:]
    @ObservationIgnored private var retiredAttemptNonces: [PeerID: Set<Data>] = [:]
    /// Short peer IDs observed sending a pre-nonce-recovery `.crewRadar`
    /// initiation (`challengeNonce == nil && inReplyToNonce == nil`). Only
    /// these peers need the bounded legacy Subcase A→B compatibility retry.
    @ObservationIgnored private var legacyCrewRadarPeers: Set<PeerID> = []
    @ObservationIgnored private var lastOutboundTimestampMs: UInt64 = 0

    // MARK: - Wiring (closure-injected for zero-hardware testing)

    /// Sends a serialized `UWBHandshakePayload` inside an established Noise session.
    @ObservationIgnored var sendHandshakePayload: (@MainActor (_ payload: Data, _ peerID: PeerID) -> Void)?
    /// Resolves our own Noise static key fingerprint (required for SAS binding).
    @ObservationIgnored var localFingerprintProvider: (@MainActor () -> String?)?
    /// Resolves a peer's authenticated Noise static key fingerprint.
    @ObservationIgnored var peerFingerprintProvider: (@MainActor (_ peerID: PeerID) -> String?)?
    /// Checks whether a peer has an active Noise XX session right now.
    @ObservationIgnored var hasEstablishedNoiseSession: (@MainActor (_ peerID: PeerID) -> Bool)?
    /// Checks whether a peer advertises `.uwbRanging` in its mesh capabilities.
    /// Fails closed (`false`) when unwired.
    @ObservationIgnored var peerSupportsUWB: (@MainActor (_ peerID: PeerID) -> Bool)?
    /// Checks whether the peer is blocked.
    @ObservationIgnored var isPeerBlocked: (@MainActor (_ peerID: PeerID) -> Bool)?
    /// Fail-closed authorization gate for inbound `.crewRadar` handshakes: verifies
    /// the peer is a non-blocked active member of `groupID` and that local consent
    /// or sender trust holds.
    @ObservationIgnored var isPeerAuthorizedForCrewRanging: (@MainActor (_ peerID: PeerID, _ groupID: Data) -> Bool)?
    /// Optional explicit authorization hook for inbound `.proximityVerify` handshakes.
    @ObservationIgnored var isPeerAuthorizedForProximityVerify: (@MainActor (_ peerID: PeerID) -> Bool)?
    /// Fired when `isEnabled` or capability advertisement state changes.
    @ObservationIgnored var onAvailabilityChanged: (@MainActor (_ advertised: Bool) -> Void)?
    /// Fired when a peer's UWB ranging sample updates (feeds Crew Radar).
    @ObservationIgnored var onRangingSampleUpdated: (@MainActor (_ sample: UWBRangingSample) -> Void)?

    var isHardwareSupported: Bool { backend.isHardwareSupported }
    var supportsDirectionMeasurement: Bool { backend.supportsDirectionMeasurement }

    /// True only when hardware supports UWB, user opted in, and Stealth Mode is off.
    var shouldAdvertiseCapability: Bool {
        isHardwareSupported && isEnabled && PrivacyModeSettings.currentMode(in: userDefaults) != .stealth
    }

    init(
        backend: (any UWBSessionBackend)? = nil,
        now: @escaping () -> Date = Date.init,
        userDefaults: UserDefaults = .standard,
        tokenExchangeTimeoutSeconds: TimeInterval = UWBRangingService.defaultTokenExchangeTimeoutSeconds,
        postConfirmSessionGraceSeconds: TimeInterval = UWBRangingService.defaultPostConfirmSessionGraceSeconds,
        crewRadarRetryDelaySeconds: TimeInterval = UWBRangingService.defaultCrewRadarRetryDelaySeconds
    ) {
        if let backend {
            self.backend = backend
        } else {
            #if canImport(NearbyInteraction) && os(iOS)
            self.backend = LiveNearbyInteractionBackend()
            #else
            self.backend = UnsupportedUWBBackend()
            #endif
        }
        self.now = now
        self.userDefaults = userDefaults
        self.tokenExchangeTimeoutSeconds = tokenExchangeTimeoutSeconds
        self.postConfirmSessionGraceSeconds = postConfirmSessionGraceSeconds
        self.crewRadarRetryDelaySeconds = crewRadarRetryDelaySeconds
        self.isEnabled = TriBandRadioSettings.isUWBEnabled(in: userDefaults)
    }

    deinit {
        tokenExchangeTimeoutTask?.cancel()
        for task in postConfirmCleanupTasks.values {
            task.cancel()
        }
        for task in crewRadarRetryTasks.values {
            task.cancel()
        }
    }

    // MARK: - Controls

    func setEnabled(_ enabled: Bool) {
        let effective = enabled && PrivacyModeSettings.currentMode(in: userDefaults) != .stealth
        TriBandRadioSettings.setUWBEnabled(enabled, in: userDefaults)
        guard isEnabled != effective else {
            onAvailabilityChanged?(shouldAdvertiseCapability)
            return
        }
        isEnabled = effective
        if !effective {
            stopAllSessions(notifyPeers: true)
        }
        onAvailabilityChanged?(shouldAdvertiseCapability)
    }

    func refreshForPrivacyMode() {
        let effective = TriBandRadioSettings.isUWBEnabled(in: userDefaults)
        if !effective {
            isEnabled = false
            stopAllSessions(notifyPeers: false)
        } else {
            isEnabled = true
        }
        onAvailabilityChanged?(shouldAdvertiseCapability)
    }

    // MARK: - Starting Ranging (Crew Radar & Proximity Verification)

    /// Starts centimeter-precision UWB ranging with a nearby crew peer.
    @discardableResult
    func startCrewRanging(with peerID: PeerID, groupID: Data) -> Bool {
        let shortPeer = peerID.toShort()
        guard shouldAdvertiseCapability else { return false }
        guard !(isPeerBlocked?(shortPeer) ?? false) else { return false }
        guard peerSupportsUWB?(shortPeer) ?? false else { return false }
        guard hasEstablishedNoiseSession?(shortPeer) ?? true else { return false }

        // Attach a fresh 16-byte initiation nonce so reciprocal replies echo it
        // in `inReplyToNonce`. That lets an already-awaiting peer recover a
        // dropped/refused initial offer when this side opens Crew Radar later
        // (without caching refused tokens) while preventing echo loops or
        // delayed replies from reopening stopped sessions.
        let previousAwaitingNonce: Data? = {
            guard let existing = sessions[shortPeer],
                  existing.purpose == .crewRadar,
                  existing.remoteTokenData == nil else {
                return nil
            }
            return existing.localNonce
        }()
        let localNonce = Self.randomNonce()
        guard let prepared = prepareSession(
            for: shortPeer,
            purpose: .crewRadar,
            groupID: groupID,
            challengeNonce: localNonce
        ) else {
            return false
        }
        if let previousAwaitingNonce {
            sessions[shortPeer]?.supersededRetryNonce = previousAwaitingNonce
            recordRetiredNonce(previousAwaitingNonce, for: shortPeer)
        }
        sendHandshakePayload?(prepared.handshakeData, shortPeer)
        // Only schedule the bounded legacy retry when this peer was observed
        // sending a pre-nonce-recovery `.crewRadar` offer (which can leave its
        // awaiting Subcase A consuming our first token without replying).
        if legacyCrewRadarPeers.contains(shortPeer),
           sessions[shortPeer]?.purpose == .crewRadar,
           sessions[shortPeer]?.remoteTokenData == nil,
           sessions[shortPeer]?.localNonce == localNonce {
            scheduleCrewRadarRetry(for: shortPeer, groupID: groupID, awaitingNonce: localNonce)
        }
        return true
    }

    /// Starts a speed-of-light physical proximity verification session with `peerID`.
    @discardableResult
    func startProximityVerification(with peerID: PeerID) -> Bool {
        let shortPeer = peerID.toShort()
        guard shouldAdvertiseCapability else {
            verificationState = .failed(reason: String(
                localized: "verification.uwb.error.disabled_or_unsupported",
                defaultValue: "UWB is disabled or unsupported on this device.",
                comment: "Error message when attempting UWB verification while UWB is disabled or unavailable"
            ))
            return false
        }
        guard !(isPeerBlocked?(shortPeer) ?? false) else {
            verificationState = .failed(reason: String(
                localized: "verification.uwb.error.blocked_peer",
                defaultValue: "Cannot verify a blocked peer.",
                comment: "Error message when attempting UWB verification with a blocked peer"
            ))
            return false
        }
        guard hasEstablishedNoiseSession?(shortPeer) ?? true else {
            verificationState = .failed(reason: String(
                localized: "verification.uwb.error.need_ble_session",
                defaultValue: "Establish an encrypted BLE session with this peer first.",
                comment: "Error message when UWB verification is attempted without an active Noise BLE session"
            ))
            return false
        }
        guard peerSupportsUWB?(shortPeer) ?? false else {
            verificationState = .failed(reason: String(
                localized: "verification.uwb.error.peer_unavailable",
                defaultValue: "Peer declined or does not have Ultra Wideband enabled.",
                comment: "Error message when the remote peer declines or has UWB disabled during proximity verification"
            ))
            return false
        }
        guard let localFingerprint = localFingerprintProvider?(), !localFingerprint.isEmpty,
              let remoteFingerprint = peerFingerprintProvider?(shortPeer), !remoteFingerprint.isEmpty else {
            verificationState = .failed(reason: String(
                localized: "verification.uwb.error.fingerprints_not_ready",
                defaultValue: "Cryptographic fingerprints are not ready yet.",
                comment: "Error message when UWB verification cannot start because static fingerprints are unavailable"
            ))
            return false
        }

        stashReconciledPostConfirmIfReplacing(for: shortPeer)

        let localNonce = Self.randomNonce()
        verificationState = .awaitingToken(peerID: shortPeer)

        guard let prepared = prepareSession(
            for: shortPeer,
            purpose: .proximityVerify,
            groupID: nil,
            challengeNonce: localNonce
        ) else {
            verificationProgress = nil
            verificationState = .failed(reason: String(
                localized: "verification.uwb.error.init_failed",
                defaultValue: "Unable to initialize Ultra Wideband session.",
                comment: "Error message when creating an iOS NearbyInteraction session fails"
            ))
            return false
        }
        // Install verificationProgress BEFORE sending the handshake so even a
        // fast/synchronous reply populates `remoteNonce` and `remoteTokenData`.
        verificationProgress = VerificationProgress(
            peerID: shortPeer,
            localFingerprint: localFingerprint,
            remoteFingerprint: remoteFingerprint,
            localNonce: localNonce,
            remoteNonce: nil,
            localTokenData: prepared.localToken,
            remoteTokenData: nil,
            closeSampleTimestamps: []
        )
        tokenExchangeTimeoutTask?.cancel()
        tokenExchangeTimeoutTask = nil
        sendHandshakePayload?(prepared.handshakeData, shortPeer)
        if case .awaitingToken(shortPeer) = verificationState {
            scheduleTokenExchangeTimeout(for: shortPeer)
            // Only schedule the bounded legacy retry when this peer previously
            // sent a pre-nonce-recovery `.crewRadar` offer (leaving its awaiting
            // Subcase A ready to consume our first `.proximityVerify` silently).
            // Updated peers never trigger this retry, avoiding simultaneous
            // verification rotation races.
            if legacyCrewRadarPeers.contains(shortPeer),
               crewRadarRetryDelaySeconds < tokenExchangeTimeoutSeconds,
               sessions[shortPeer]?.purpose == .proximityVerify,
               sessions[shortPeer]?.remoteTokenData == nil,
               sessions[shortPeer]?.localNonce == localNonce {
                scheduleProximityVerifyRetry(for: shortPeer, awaitingNonce: localNonce)
            }
        }
        return true
    }

    func cancelProximityVerification() {
        tokenExchangeTimeoutTask?.cancel()
        tokenExchangeTimeoutTask = nil
        let activePeer: PeerID? = verificationProgress?.peerID ?? {
            if case .readyToConfirm(let peerID, _, _, _) = verificationState {
                return peerID
            }
            return nil
        }()
        if let peerID = activePeer {
            if let cancelledNonce = sessions[peerID]?.localNonce {
                recordRetiredNonce(cancelledNonce, for: peerID)
            }
            if let priorNonce = sessions[peerID]?.priorSameTokenNonce {
                recordRetiredNonce(priorNonce, for: peerID)
            }
            stopSession(for: peerID, notifyPeer: true)
        }
        verificationProgress = nil
        verificationState = .idle
        surfacePendingPostConfirmReconciliationIfIdle()
    }

    /// Consumes a completed `.readyToConfirm` proximity proof ONLY when the
    /// caller confirms the exact Noise-bound 6-digit SAS code displayed on both
    /// phones, returning `(peerID, fingerprint)` for verification persistence.
    func consumeConfirmedProximityVerification(confirmedSASCode: String) -> (peerID: PeerID, fingerprint: String)? {
        guard case let .readyToConfirm(peerID, fingerprint, measuredDistance, expectedSAS) = verificationState,
              confirmedSASCode == expectedSAS else {
            return nil
        }
        let shortPeer = peerID.toShort()
        guard !(isPeerBlocked?(shortPeer) ?? false) else {
            handlePeerBlocked(shortPeer)
            return nil
        }
        tokenExchangeTimeoutTask?.cancel()
        tokenExchangeTimeoutTask = nil
        activeSamples.removeValue(forKey: shortPeer)
        if let progress = verificationProgress,
           progress.peerID == shortPeer,
           let confirmedRemoteNonce = progress.remoteNonce,
           let confirmedRemoteToken = progress.remoteTokenData {
            postConfirmContexts[shortPeer] = PostConfirmContext(
                localFingerprint: progress.localFingerprint,
                remoteFingerprint: progress.remoteFingerprint,
                localNonce: progress.localNonce,
                confirmedRemoteNonce: confirmedRemoteNonce,
                localTokenData: progress.localTokenData,
                remoteTokenData: confirmedRemoteToken,
                measuredDistanceMeters: measuredDistance,
                awaitingReconciliation: false,
                reconciledSASCode: nil
            )
        } else {
            postConfirmContexts[shortPeer]?.awaitingReconciliation = false
            postConfirmContexts[shortPeer]?.reconciledSASCode = nil
        }
        verificationProgress = nil
        verificationState = .idle
        // Keep the underlying NISession alive briefly so a slower peer phone
        // (e.g. still at 2/3 sub-35 cm readings) continues receiving U1/U2
        // ranging responses to reach 3/3 before bounded teardown.
        schedulePostConfirmSessionCleanup(for: shortPeer)
        surfacePendingPostConfirmReconciliationIfIdle()
        return (peerID, fingerprint)
    }

    func stopSession(for peerID: PeerID, notifyPeer: Bool = true) {
        let shortPeer = peerID.toShort()
        postConfirmCleanupTasks.removeValue(forKey: shortPeer)?.cancel()
        postConfirmContexts.removeValue(forKey: shortPeer)
        crewRadarRetryTasks.removeValue(forKey: shortPeer)?.cancel()
        let existed = sessions.removeValue(forKey: shortPeer) != nil
        backend.invalidateSession(for: shortPeer)
        activeSessionPeers.remove(shortPeer)
        activeSamples.removeValue(forKey: shortPeer)
        lastCrewRadarPublishByPeer.removeValue(forKey: shortPeer)
        if verificationProgress?.peerID == shortPeer {
            tokenExchangeTimeoutTask?.cancel()
            tokenExchangeTimeoutTask = nil
            verificationProgress = nil
            if case .readyToConfirm = verificationState {
                // Keep ready state until UI dismisses or consumes it.
            } else {
                verificationState = .idle
                surfacePendingPostConfirmReconciliationIfIdle()
            }
        }
        if existed && notifyPeer,
           let stopPayload = UWBHandshakePayload(
               purpose: .stop,
               discoveryTokenData: Data(),
               timestampMs: nextOutboundTimestampMs()
           ) {
            sendHandshakePayload?(stopPayload.encode(), shortPeer)
        }
    }

    func stopAllSessions(notifyPeers: Bool) {
        tokenExchangeTimeoutTask?.cancel()
        tokenExchangeTimeoutTask = nil
        for task in postConfirmCleanupTasks.values {
            task.cancel()
        }
        postConfirmCleanupTasks.removeAll()
        postConfirmContexts.removeAll()
        for task in crewRadarRetryTasks.values {
            task.cancel()
        }
        crewRadarRetryTasks.removeAll()
        let peers = Array(sessions.keys)
        for peer in peers {
            stopSession(for: peer, notifyPeer: notifyPeers)
        }
        backend.invalidateAll()
        sessions.removeAll()
        activeSessionPeers.removeAll()
        activeSamples.removeAll()
        lastCrewRadarPublishByPeer.removeAll()
        verificationProgress = nil
        verificationState = .idle
    }

    func handlePeerDisconnected(_ peerID: PeerID) {
        let shortPeer = peerID.toShort()
        legacyCrewRadarPeers.remove(shortPeer)
        stopSession(for: shortPeer, notifyPeer: false)
    }

    func setProximityVerifySheetPeer(_ peerID: PeerID) {
        authorizedProximityVerifyPeer = peerID.toShort()
    }

    func clearProximityVerifySheetPeer(_ peerID: PeerID) {
        if authorizedProximityVerifyPeer == peerID.toShort() {
            authorizedProximityVerifyPeer = nil
        }
    }

    func handlePeerBlocked(_ peerID: PeerID) {
        let shortPeer = peerID.toShort()
        legacyCrewRadarPeers.remove(shortPeer)
        if authorizedProximityVerifyPeer == shortPeer {
            authorizedProximityVerifyPeer = nil
        }
        stopSession(for: shortPeer, notifyPeer: false)
        switch verificationState {
        case .awaitingToken(let activePeer),
             .ranging(let activePeer, _, _, _),
             .readyToConfirm(let activePeer, _, _, _):
            if activePeer == shortPeer {
                verificationProgress = nil
                verificationState = .idle
                surfacePendingPostConfirmReconciliationIfIdle()
            }
        case .idle, .failed:
            break
        }
    }

    // MARK: - Inbound Noise Payload (0x23)

    func handleInboundHandshakePayload(_ rawData: Data, from peerID: PeerID) {
        let shortPeer = peerID.toShort()
        guard !(isPeerBlocked?(shortPeer) ?? false) else { return }
        guard let payload = UWBHandshakePayload.decode(rawData) else {
            SecureLogger.warning("UWB: dropped malformed handshake payload from \(shortPeer.id.prefix(8))…", category: .ble)
            return
        }

        if payload.purpose == .stop {
            let wasAwaitingToken = (verificationState == .awaitingToken(peerID: shortPeer))
            stopSession(for: shortPeer, notifyPeer: false)
            if wasAwaitingToken {
                verificationState = .failed(reason: String(
                    localized: "verification.uwb.error.peer_unavailable",
                    defaultValue: "Peer declined or does not have Ultra Wideband enabled.",
                    comment: "Error message when the remote peer declines or has UWB disabled during proximity verification"
                ))
            }
            return
        }

        if payload.purpose == .crewRadar,
           payload.groupID != nil,
           PrivacyModeSettings.currentMode(in: userDefaults) != .stealth {
            if payload.challengeNonce != nil {
                legacyCrewRadarPeers.remove(shortPeer)
            } else if payload.inReplyToNonce == nil {
                recordLegacyCrewRadarPeer(shortPeer)
            }
        }

        guard shouldAdvertiseCapability else {
            // In Everyday Mode, reply `.stop` so an initiator does not wait out
            // the token-exchange timeout when UWB is off or unsupported here.
            // Stay silent in Stealth Mode so UWB handshakes cannot probe state.
            if payload.purpose == .proximityVerify,
               PrivacyModeSettings.currentMode(in: userDefaults) != .stealth,
               let stopPayload = UWBHandshakePayload(
                   purpose: .stop,
                   discoveryTokenData: Data(),
                   timestampMs: nextOutboundTimestampMs()
               ) {
                sendHandshakePayload?(stopPayload.encode(), shortPeer)
            }
            return
        }

        switch payload.purpose {
        case .crewRadar:
            guard let groupID = payload.groupID else {
                SecureLogger.warning("UWB: dropped crewRadar handshake missing groupID from \(shortPeer.id.prefix(8))…", category: .security)
                return
            }
            guard isPeerAuthorizedForCrewRanging?(shortPeer, groupID) == true else {
                SecureLogger.warning("UWB: dropped unauthorized crewRadar handshake from \(shortPeer.id.prefix(8))…", category: .security)
                return
            }
        case .proximityVerify:
            guard payload.challengeNonce != nil else {
                SecureLogger.warning("UWB: dropped proximityVerify handshake missing challenge nonce from \(shortPeer.id.prefix(8))…", category: .security)
                return
            }
            let hasAuthorizedExistingSession = sessions[shortPeer] != nil
            let hasExplicitUIAuthorization = authorizedProximityVerifyPeer == shortPeer
                || (isPeerAuthorizedForProximityVerify?(shortPeer) ?? false)
            guard hasAuthorizedExistingSession || hasExplicitUIAuthorization else {
                SecureLogger.warning("UWB: dropped unsolicited proximityVerify handshake from \(shortPeer.id.prefix(8))…", category: .security)
                return
            }
        case .stop:
            return
        }

        // Reciprocal replies echo `inReplyToNonce`: accept only if that exact
        // local initiation is still live and awaiting/matching this peer. A
        // delayed reply arriving after timeout or cancellation must never reopen
        // a brand-new responder session or overwrite a terminal failure state.
        if let replyTo = payload.inReplyToNonce {
            let matchesCurrentNonce = sessions[shortPeer]?.localNonce == replyTo
            let matchesPriorSameTokenNonce = sessions[shortPeer]?.remoteMatchedLocalNonce == false
                && sessions[shortPeer]?.priorSameTokenNonce == replyTo
            let matchesLiveSession = (matchesCurrentNonce || matchesPriorSameTokenNonce)
                && !(retiredAttemptNonces[shortPeer]?.contains(replyTo) ?? false)
            if !matchesLiveSession {
                // If a legacy peer without timestamp fencing processed a superseded
                // pre-rotation initiation out of order after our retry, it replies
                // echoing `supersededRetryNonce`. Send at most one bounded repair so
                // both sides converge on a live token (and matching SAS nonces for
                // `.proximityVerify`).
                if payload.purpose == .crewRadar,
                   var existing = sessions[shortPeer],
                   existing.purpose == .crewRadar,
                   existing.supersededRetryNonce == replyTo,
                   let liveGroupID = existing.groupID,
                   isPeerAuthorizedForCrewRanging?(shortPeer, liveGroupID) == true {
                    existing.supersededRetryNonce = nil
                    sessions[shortPeer] = existing
                    if let repair = UWBHandshakePayload(
                        purpose: .crewRadar,
                        discoveryTokenData: existing.localTokenData,
                        challengeNonce: existing.localNonce,
                        inReplyToNonce: nil,
                        groupID: liveGroupID,
                        timestampMs: nextOutboundTimestampMs()
                    ) {
                        sendHandshakePayload?(repair.encode(), shortPeer)
                    }
                } else if payload.purpose == .proximityVerify,
                          var existing = sessions[shortPeer],
                          existing.purpose == .proximityVerify,
                          existing.supersededRetryNonce == replyTo,
                          shouldAdvertiseCapability,
                          !(isPeerBlocked?(shortPeer) ?? false),
                          peerSupportsUWB?(shortPeer) ?? false,
                          hasEstablishedNoiseSession?(shortPeer) ?? true {
                    if let currentProgress = verificationProgress,
                       currentProgress.peerID == shortPeer {
                        if !existing.remoteMatchedLocalNonce {
                            // Our active retry (`M2`) has not yet been acknowledged by
                            // a reply echoing `existing.localNonce`, so `M2` may still
                            // be in flight. Re-send the same `localTokenData` once with
                            // a fresh higher-generation `repairNonce`, retaining the
                            // prior nonce in `priorSameTokenNonce` only until `repairNonce`
                            // matches. If `M2` was still in flight, the peer drops the
                            // duplicate token; if `M1` overwrote `M2` out of order,
                            // `repairNonce` strictly outranks `priorSameTokenNonce` so an
                            // obsolete `R2` arriving out of order cannot overwrite it.
                            let repairNonce = Self.randomNonce()
                            existing.priorSameTokenNonce = existing.localNonce
                            existing.localNonce = repairNonce
                            existing.supersededRetryNonce = nil
                            sessions[shortPeer] = existing
                            if var progress = verificationProgress, progress.peerID == shortPeer {
                                progress.localNonce = repairNonce
                                if case .readyToConfirm(shortPeer, _, _, _) = verificationState {
                                    progress.closeSampleTimestamps.removeAll()
                                    verificationState = .ranging(
                                        peerID: shortPeer,
                                        distanceMeters: nil,
                                        consecutiveCloseSamples: 0,
                                        requiredSamples: UWBProximityVerificationPolicy.requiredConsecutiveSamples
                                    )
                                }
                                verificationProgress = progress
                            }
                            if let repair = UWBHandshakePayload(
                                purpose: .proximityVerify,
                                discoveryTokenData: existing.localTokenData,
                                challengeNonce: repairNonce,
                                inReplyToNonce: nil,
                                groupID: nil,
                                timestampMs: nextOutboundTimestampMs()
                            ) {
                                sendHandshakePayload?(repair.encode(), shortPeer)
                            }
                        } else {
                            // `remoteMatchedLocalNonce == true` proves the peer already
                            // processed our active retry (`M2`) as well as `M1`, so
                            // neither initiation is still in flight. Rotate once to a
                            // fresh token/nonce so both sides converge with matching SAS.
                            let repairNonce = Self.randomNonce()
                            guard let prepared = prepareSession(
                                for: shortPeer,
                                purpose: .proximityVerify,
                                groupID: nil,
                                challengeNonce: repairNonce
                            ) else {
                                return
                            }
                            if let previousNonce = existing.localNonce {
                                recordRetiredNonce(previousNonce, for: shortPeer)
                            }
                            verificationProgress = VerificationProgress(
                                peerID: shortPeer,
                                localFingerprint: currentProgress.localFingerprint,
                                remoteFingerprint: currentProgress.remoteFingerprint,
                                localNonce: repairNonce,
                                remoteNonce: nil,
                                localTokenData: prepared.localToken,
                                remoteTokenData: nil,
                                closeSampleTimestamps: []
                            )
                            verificationState = .awaitingToken(peerID: shortPeer)
                            tokenExchangeTimeoutTask?.cancel()
                            tokenExchangeTimeoutTask = nil
                            sendHandshakePayload?(prepared.handshakeData, shortPeer)
                            if case .awaitingToken(shortPeer) = verificationState {
                                scheduleTokenExchangeTimeout(for: shortPeer)
                            }
                        }
                    } else if postConfirmCleanupTasks[shortPeer] != nil {
                        // We already confirmed on `M2` and dismissed our sheet, keeping
                        // `existing.localTokenData` alive through the post-confirm grace
                        // window so the slower peer can finish ranging. If obsolete `M1`
                        // overwrote the legacy peer during this grace window, re-send
                        // our still-live token once (and refresh the grace window) and
                        // mark `awaitingReconciliation` so if the peer replies with a
                        // new responder nonce we reconcile the replacement SAS; if `R1`
                        // was merely delayed while the peer still holds `M2`, the peer
                        // drops the identical token silently and we remain `.idle`.
                        existing.supersededRetryNonce = nil
                        sessions[shortPeer] = existing
                        postConfirmContexts[shortPeer]?.awaitingReconciliation = true
                        schedulePostConfirmSessionCleanup(for: shortPeer)
                        if let repair = UWBHandshakePayload(
                            purpose: .proximityVerify,
                            discoveryTokenData: existing.localTokenData,
                            challengeNonce: existing.localNonce,
                            inReplyToNonce: nil,
                            groupID: nil,
                            timestampMs: nextOutboundTimestampMs()
                        ) {
                            sendHandshakePayload?(repair.encode(), shortPeer)
                        }
                    }
                }
                return
            }
        }

        if var existing = sessions[shortPeer] {
            // Protect active Point-to-Verify sessions from background/reordered
            // Crew Radar handshakes while still allowing a genuinely newer Crew
            // Radar session to recover if the peer's `.stop` was dropped on BLE
            // (or during the post-confirm grace window after we already confirmed).
            if existing.purpose == .proximityVerify && payload.purpose == .crewRadar {
                let isReadyToConfirm: Bool = {
                    if case .readyToConfirm(shortPeer, _, _, _) = verificationState {
                        return true
                    }
                    return false
                }()
                let isAwaitingReply = existing.remoteTokenData == nil
                // Only apply the timestamp fence when the incoming `.crewRadar`
                // initiation carries `challengeNonce` (updated senders guaranteeing
                // monotonic `nextOutboundTimestampMs()` across purposes). Legacy
                // (`18cfe41`) peers omit `challengeNonce` on `.crewRadar` and use raw
                // wall-clock timestamps that can roll back before a dropped-`.stop`
                // recovery; same-token, awaiting, and readyToConfirm guards still hold.
                let isStaleOrSameToken = existing.remoteTokenData == payload.discoveryTokenData
                    || (payload.challengeNonce != nil && payload.timestampMs < existing.remoteTimestampMs)
                if isAwaitingReply || isReadyToConfirm || isStaleOrSameToken {
                    return
                }
            }

            // Subcase A: We initiated or replaced this session (`remoteTokenData == nil`)
            // and the peer sent a matching-purpose token -> run our session.
            // Require matching purpose so an awaiting Crew Radar session does not
            // swallow an inbound Point-to-Verify upgrade.
            // When the peer's `.crewRadar` message is a fresh initiation (`inReplyToNonce == nil`)
            // (e.g. our earlier offer was refused before consent, dropped on BLE,
            // cleared across UWB/privacy toggles, sent by a legacy peer, or both
            // sides started simultaneously), send one reciprocal reply echoing
            // `payload.challengeNonce` (if present) and `payload.groupID` so the peer
            // converges on a mutually authorized group. Reciprocal replies carry
            // `inReplyToNonce != nil` and terminate without further echoing (and a
            // legacy peer that already holds our token drops duplicates in Subcase B).
            if existing.remoteTokenData == nil, existing.purpose == payload.purpose {
                guard backend.runSession(for: shortPeer, remoteTokenData: payload.discoveryTokenData) else {
                    SecureLogger.warning("UWB: failed to run NISession with remote token from \(shortPeer.id.prefix(8))…", category: .ble)
                    stopSession(for: shortPeer, notifyPeer: false)
                    return
                }
                crewRadarRetryTasks.removeValue(forKey: shortPeer)?.cancel()
                existing.remoteTokenData = payload.discoveryTokenData
                existing.remoteTimestampMs = payload.timestampMs
                existing.remoteHasMonotonicTimestamp = (payload.purpose == .crewRadar && payload.challengeNonce != nil)
                let matchedReplyNonce = payload.inReplyToNonce
                if let replyTo = matchedReplyNonce, replyTo == existing.localNonce {
                    existing.remoteMatchedLocalNonce = true
                    if let prior = existing.priorSameTokenNonce {
                        recordRetiredNonce(prior, for: shortPeer)
                        existing.priorSameTokenNonce = nil
                    }
                }
                sessions[shortPeer] = existing
                activeSessionPeers.insert(shortPeer)

                if existing.purpose == .proximityVerify,
                   let remoteNonce = payload.challengeNonce,
                   var progress = verificationProgress,
                   progress.peerID == shortPeer {
                    if let replyTo = matchedReplyNonce,
                       replyTo == existing.localNonce || replyTo == existing.priorSameTokenNonce {
                        progress.localNonce = replyTo
                    }
                    progress.remoteNonce = remoteNonce
                    progress.remoteTokenData = payload.discoveryTokenData
                    verificationProgress = progress
                    tokenExchangeTimeoutTask?.cancel()
                    tokenExchangeTimeoutTask = nil
                    if case .awaitingToken(shortPeer) = verificationState {
                        verificationState = .ranging(
                            peerID: shortPeer,
                            distanceMeters: nil,
                            consecutiveCloseSamples: 0,
                            requiredSamples: UWBProximityVerificationPolicy.requiredConsecutiveSamples
                        )
                    }
                } else if existing.purpose == .crewRadar,
                          payload.inReplyToNonce == nil,
                          let reply = UWBHandshakePayload(
                              purpose: .crewRadar,
                              discoveryTokenData: existing.localTokenData,
                              challengeNonce: nil,
                              inReplyToNonce: payload.challengeNonce,
                              groupID: payload.groupID,
                              timestampMs: nextOutboundTimestampMs()
                          ) {
                    sendHandshakePayload?(reply.encode(), shortPeer)
                }
                return
            }

            // Subcase B: Session already had a peer token (e.g. Crew Radar was active,
            // and the peer replaced its NISession to start Point-to-Verify).
            // First, if this is a live `localNonce`-matched `.proximityVerify` reply
            // whose token matches what we already installed (e.g. a legacy peer updated
            // its responder nonce after a simultaneous retry or higher-generation repair),
            // retire any lower-generation `priorSameTokenNonce`, sync `(localNonce, remoteNonce)`,
            // and recompute a ready SAS if 3 close samples already locked in — without
            // replying or looping.
            if payload.purpose == .proximityVerify,
               existing.purpose == .proximityVerify,
               let replyTo = payload.inReplyToNonce,
               replyTo == existing.localNonce,
               existing.remoteTokenData == payload.discoveryTokenData,
               let remoteNonce = payload.challengeNonce {
                existing.remoteMatchedLocalNonce = true
                if let prior = existing.priorSameTokenNonce {
                    recordRetiredNonce(prior, for: shortPeer)
                    existing.priorSameTokenNonce = nil
                }
                sessions[shortPeer] = existing
                if var progress = verificationProgress, progress.peerID == shortPeer {
                    if progress.localNonce != replyTo || progress.remoteNonce != remoteNonce {
                        progress.localNonce = replyTo
                        progress.remoteNonce = remoteNonce
                        verificationProgress = progress
                        if case let .readyToConfirm(shortPeer, _, measuredDistance, _) = verificationState,
                           let remoteTokenData = progress.remoteTokenData {
                            let recomputedSAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
                                localFingerprint: progress.localFingerprint,
                                remoteFingerprint: progress.remoteFingerprint,
                                localNonce: progress.localNonce,
                                remoteNonce: remoteNonce,
                                localTokenData: progress.localTokenData,
                                remoteTokenData: remoteTokenData
                            )
                            verificationState = .readyToConfirm(
                                peerID: shortPeer,
                                fingerprint: progress.remoteFingerprint,
                                measuredDistanceMeters: measuredDistance,
                                sasCode: recomputedSAS
                            )
                        }
                    }
                } else if postConfirmCleanupTasks[shortPeer] != nil,
                          var postConfirm = postConfirmContexts[shortPeer],
                          postConfirm.awaitingReconciliation,
                          postConfirm.localNonce == replyTo,
                          postConfirm.remoteTokenData == payload.discoveryTokenData,
                          postConfirm.confirmedRemoteNonce != remoteNonce {
                    postConfirm.awaitingReconciliation = false
                    postConfirm.confirmedRemoteNonce = remoteNonce
                    let reconciledSAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
                        localFingerprint: postConfirm.localFingerprint,
                        remoteFingerprint: postConfirm.remoteFingerprint,
                        localNonce: replyTo,
                        remoteNonce: remoteNonce,
                        localTokenData: postConfirm.localTokenData,
                        remoteTokenData: postConfirm.remoteTokenData
                    )
                    let anotherPeerVerificationActive: Bool = {
                        if let activeProgress = verificationProgress, activeProgress.peerID != shortPeer {
                            return true
                        }
                        switch verificationState {
                        case .awaitingToken(let activePeer),
                             .ranging(let activePeer, _, _, _),
                             .readyToConfirm(let activePeer, _, _, _):
                            return activePeer != shortPeer
                        case .idle, .failed:
                            return false
                        }
                    }()
                    if anotherPeerVerificationActive {
                        postConfirm.reconciledSASCode = reconciledSAS
                        postConfirmContexts[shortPeer] = postConfirm
                    } else {
                        postConfirm.reconciledSASCode = nil
                        postConfirmContexts[shortPeer] = postConfirm
                        verificationState = .readyToConfirm(
                            peerID: shortPeer,
                            fingerprint: postConfirm.remoteFingerprint,
                            measuredDistanceMeters: postConfirm.measuredDistanceMeters,
                            sasCode: reconciledSAS
                        )
                    }
                }
                return
            }
            // Only reciprocate when the peer's discovery token or purpose actually changed
            // (a fresh NISession or mode upgrade), never on a reciprocal reply,
            // out-of-order obsolete initiation, or nonce-only update for the same token —
            // preventing both stale-token regressions and unbounded nonce ping-pong.
            guard payload.inReplyToNonce == nil else { return }
            // Only fence same-purpose `.crewRadar` initiations when both the active remote
            // token and the incoming initiation carry `challengeNonce` (updated senders
            // guaranteeing monotonic `nextOutboundTimestampMs()`). Legacy (`18cfe41`) peers
            // omit `challengeNonce` on `.crewRadar` and send raw wall-clock timestamps that
            // can step backwards on NTP correction, so their replacements must not be dropped.
            if existing.purpose == .crewRadar,
               payload.purpose == .crewRadar,
               existing.remoteHasMonotonicTimestamp,
               payload.challengeNonce != nil,
               payload.timestampMs < existing.remoteTimestampMs {
                return
            }
            let tokenOrPurposeChanged = existing.remoteTokenData != payload.discoveryTokenData
                || existing.purpose != payload.purpose
            guard tokenOrPurposeChanged else { return }

            var replyNonce: Data?
            var nextProgress: VerificationProgress?
            if payload.purpose == .proximityVerify {
                if let active = verificationProgress, active.peerID != shortPeer {
                    return
                }
                guard let remoteNonce = payload.challengeNonce,
                      let localFP = localFingerprintProvider?(), !localFP.isEmpty,
                      let remoteFP = peerFingerprintProvider?(shortPeer), !remoteFP.isEmpty else {
                    return
                }
                let freshLocalNonce = Self.randomNonce()
                replyNonce = freshLocalNonce
                nextProgress = VerificationProgress(
                    peerID: shortPeer,
                    localFingerprint: localFP,
                    remoteFingerprint: remoteFP,
                    localNonce: freshLocalNonce,
                    remoteNonce: remoteNonce,
                    localTokenData: existing.localTokenData,
                    remoteTokenData: payload.discoveryTokenData,
                    closeSampleTimestamps: []
                )
            }

            guard backend.runSession(for: shortPeer, remoteTokenData: payload.discoveryTokenData) else {
                SecureLogger.warning("UWB: failed to run replacement NISession with remote token from \(shortPeer.id.prefix(8))…", category: .ble)
                stopSession(for: shortPeer, notifyPeer: false)
                return
            }

            postConfirmCleanupTasks.removeValue(forKey: shortPeer)?.cancel()
            postConfirmContexts.removeValue(forKey: shortPeer)
            crewRadarRetryTasks.removeValue(forKey: shortPeer)?.cancel()
            existing.purpose = payload.purpose
            existing.localNonce = replyNonce
            existing.groupID = payload.groupID
            existing.supersededRetryNonce = nil
            existing.priorSameTokenNonce = nil
            existing.remoteMatchedLocalNonce = false
            existing.remoteTokenData = payload.discoveryTokenData
            existing.remoteTimestampMs = payload.timestampMs
            existing.remoteHasMonotonicTimestamp = (payload.purpose == .crewRadar && payload.challengeNonce != nil)
            sessions[shortPeer] = existing
            activeSessionPeers.insert(shortPeer)

            if let nextProgress {
                stashReconciledPostConfirmIfReplacing(for: shortPeer)
                verificationProgress = nextProgress
                verificationState = .ranging(
                    peerID: shortPeer,
                    distanceMeters: nil,
                    consecutiveCloseSamples: 0,
                    requiredSamples: UWBProximityVerificationPolicy.requiredConsecutiveSamples
                )
            } else if verificationProgress?.peerID == shortPeer {
                verificationProgress = nil
                verificationState = .idle
                surfacePendingPostConfirmReconciliationIfIdle()
            }

            if let reply = UWBHandshakePayload(
                purpose: payload.purpose,
                discoveryTokenData: existing.localTokenData,
                challengeNonce: replyNonce,
                inReplyToNonce: payload.challengeNonce,
                groupID: payload.groupID,
                timestampMs: nextOutboundTimestampMs()
            ) {
                sendHandshakePayload?(reply.encode(), shortPeer)
            }
            return
        }

        // Fresh inbound session: create a local session and reciprocate our token
        // (plus a fresh responder nonce when `purpose == .proximityVerify`).
        var responderNonce: Data?
        var localFPForVerify: String?
        var remoteFPForVerify: String?
        if payload.purpose == .proximityVerify {
            if let active = verificationProgress, active.peerID != shortPeer {
                return
            }
            guard payload.challengeNonce != nil,
                  let localFP = localFingerprintProvider?(), !localFP.isEmpty,
                  let remoteFP = peerFingerprintProvider?(shortPeer), !remoteFP.isEmpty else {
                return
            }
            responderNonce = Self.randomNonce()
            localFPForVerify = localFP
            remoteFPForVerify = remoteFP
        }

        guard let prepared = prepareSession(
            for: shortPeer,
            purpose: payload.purpose,
            groupID: payload.groupID,
            challengeNonce: responderNonce,
            inReplyToNonce: payload.challengeNonce
        ) else {
            return
        }

        guard var meta = sessions[shortPeer] else { return }
        guard backend.runSession(for: shortPeer, remoteTokenData: payload.discoveryTokenData) else {
            SecureLogger.warning("UWB: failed to run NISession with remote token from \(shortPeer.id.prefix(8))…", category: .ble)
            stopSession(for: shortPeer, notifyPeer: false)
            return
        }
        meta.remoteTokenData = payload.discoveryTokenData
        meta.remoteTimestampMs = payload.timestampMs
        meta.remoteHasMonotonicTimestamp = (payload.purpose == .crewRadar && payload.challengeNonce != nil)
        sessions[shortPeer] = meta
        activeSessionPeers.insert(shortPeer)

        if payload.purpose == .proximityVerify,
           let localNonce = responderNonce,
           let remoteNonce = payload.challengeNonce,
           let localFP = localFPForVerify,
           let remoteFP = remoteFPForVerify {
            stashReconciledPostConfirmIfReplacing(for: shortPeer)
            verificationProgress = VerificationProgress(
                peerID: shortPeer,
                localFingerprint: localFP,
                remoteFingerprint: remoteFP,
                localNonce: localNonce,
                remoteNonce: remoteNonce,
                localTokenData: prepared.localToken,
                remoteTokenData: payload.discoveryTokenData,
                closeSampleTimestamps: []
            )
            verificationState = .ranging(
                peerID: shortPeer,
                distanceMeters: nil,
                consecutiveCloseSamples: 0,
                requiredSamples: UWBProximityVerificationPolicy.requiredConsecutiveSamples
            )
        }
        sendHandshakePayload?(prepared.handshakeData, shortPeer)
    }

    // MARK: - Identity Replacement & Panic Wipe

    /// Tears down active UWB ranging and verification sessions bound to a
    /// replaced local identity without altering the user's UWB preference.
    func resetForIdentityChange() {
        legacyCrewRadarPeers.removeAll()
        stopAllSessions(notifyPeers: false)
    }

    func resetForPanic() {
        retiredAttemptNonces.removeAll()
        legacyCrewRadarPeers.removeAll()
        lastOutboundTimestampMs = 0
        stopAllSessions(notifyPeers: false)
        authorizedProximityVerifyPeer = nil
        TriBandRadioSettings.resetForPanic(in: userDefaults)
        isEnabled = false
        onAvailabilityChanged?(false)
    }

    // MARK: - Internal Session Orchestration

    private func recordLegacyCrewRadarPeer(_ peerID: PeerID) {
        if legacyCrewRadarPeers.count >= Self.maxTrackedLegacyPeers,
           !legacyCrewRadarPeers.contains(peerID) {
            legacyCrewRadarPeers.removeAll()
        }
        legacyCrewRadarPeers.insert(peerID)
    }

    private func recordRetiredNonce(_ nonce: Data, for peerID: PeerID) {
        var set = retiredAttemptNonces[peerID, default: []]
        if set.count >= 16 {
            set.removeAll()
        }
        set.insert(nonce)
        retiredAttemptNonces[peerID] = set
    }

    private func stashReconciledPostConfirmIfReplacing(for shortPeer: PeerID) {
        if case let .readyToConfirm(readyPeer, _, _, readySAS) = verificationState,
           readyPeer != shortPeer,
           postConfirmContexts[readyPeer] != nil {
            postConfirmContexts[readyPeer]?.reconciledSASCode = readySAS
        }
    }

    private func surfacePendingPostConfirmReconciliationIfIdle() {
        guard verificationProgress == nil, case .idle = verificationState else { return }
        for (peerID, var context) in postConfirmContexts {
            guard postConfirmCleanupTasks[peerID] != nil,
                  let reconciledSAS = context.reconciledSASCode else {
                continue
            }
            context.reconciledSASCode = nil
            postConfirmContexts[peerID] = context
            verificationState = .readyToConfirm(
                peerID: peerID,
                fingerprint: context.remoteFingerprint,
                measuredDistanceMeters: context.measuredDistanceMeters,
                sasCode: reconciledSAS
            )
            return
        }
    }

    private func schedulePostConfirmSessionCleanup(for shortPeer: PeerID) {
        postConfirmCleanupTasks.removeValue(forKey: shortPeer)?.cancel()
        guard sessions[shortPeer]?.purpose == .proximityVerify else { return }
        let graceNs = UInt64(max(0.02, postConfirmSessionGraceSeconds) * 1_000_000_000)
        postConfirmCleanupTasks[shortPeer] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: graceNs)
            guard !Task.isCancelled, let self else { return }
            self.postConfirmCleanupTasks.removeValue(forKey: shortPeer)
            guard self.sessions[shortPeer]?.purpose == .proximityVerify,
                  self.verificationProgress?.peerID != shortPeer else {
                return
            }
            let notify = PrivacyModeSettings.currentMode(in: self.userDefaults) != .stealth
            self.stopSession(for: shortPeer, notifyPeer: notify)
        }
    }

    private func scheduleTokenExchangeTimeout(for shortPeer: PeerID) {
        tokenExchangeTimeoutTask?.cancel()
        let timeoutNs = UInt64(max(0.02, tokenExchangeTimeoutSeconds) * 1_000_000_000)
        tokenExchangeTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled,
                  let self,
                  case .awaitingToken(shortPeer) = self.verificationState else {
                return
            }
            if let timedOutNonce = self.sessions[shortPeer]?.localNonce {
                self.recordRetiredNonce(timedOutNonce, for: shortPeer)
            }
            if let priorNonce = self.sessions[shortPeer]?.priorSameTokenNonce {
                self.recordRetiredNonce(priorNonce, for: shortPeer)
            }
            let notify = PrivacyModeSettings.currentMode(in: self.userDefaults) != .stealth
            self.stopSession(for: shortPeer, notifyPeer: notify)
            self.verificationState = .failed(reason: String(
                localized: "verification.uwb.error.token_timeout",
                defaultValue: "Peer did not respond to Ultra Wideband verification (UWB may be off on their device).",
                comment: "Error message when a peer does not respond to a UWB verification token exchange before timeout"
            ))
        }
    }

    private func scheduleProximityVerifyRetry(for shortPeer: PeerID, awaitingNonce: Data) {
        crewRadarRetryTasks.removeValue(forKey: shortPeer)?.cancel()
        let delayNs = UInt64(max(0.02, crewRadarRetryDelaySeconds) * 1_000_000_000)
        crewRadarRetryTasks[shortPeer] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            self.crewRadarRetryTasks.removeValue(forKey: shortPeer)
            guard case .awaitingToken(shortPeer) = self.verificationState,
                  let session = self.sessions[shortPeer],
                  session.purpose == .proximityVerify,
                  session.remoteTokenData == nil,
                  session.localNonce == awaitingNonce,
                  let currentProgress = self.verificationProgress,
                  currentProgress.peerID == shortPeer,
                  currentProgress.localNonce == awaitingNonce else {
                return
            }
            guard self.shouldAdvertiseCapability,
                  !(self.isPeerBlocked?(shortPeer) ?? false),
                  self.peerSupportsUWB?(shortPeer) ?? false,
                  self.hasEstablishedNoiseSession?(shortPeer) ?? true else {
                return
            }
            let retryNonce = Self.randomNonce()
            guard let prepared = self.prepareSession(
                for: shortPeer,
                purpose: .proximityVerify,
                groupID: nil,
                challengeNonce: retryNonce
            ) else {
                return
            }
            self.sessions[shortPeer]?.supersededRetryNonce = awaitingNonce
            self.recordRetiredNonce(awaitingNonce, for: shortPeer)
            self.verificationProgress = VerificationProgress(
                peerID: shortPeer,
                localFingerprint: currentProgress.localFingerprint,
                remoteFingerprint: currentProgress.remoteFingerprint,
                localNonce: retryNonce,
                remoteNonce: nil,
                localTokenData: prepared.localToken,
                remoteTokenData: nil,
                closeSampleTimestamps: []
            )
            self.sendHandshakePayload?(prepared.handshakeData, shortPeer)
        }
    }

    private func scheduleCrewRadarRetry(for shortPeer: PeerID, groupID: Data, awaitingNonce: Data) {
        crewRadarRetryTasks.removeValue(forKey: shortPeer)?.cancel()
        let delayNs = UInt64(max(0.02, crewRadarRetryDelaySeconds) * 1_000_000_000)
        crewRadarRetryTasks[shortPeer] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            self.crewRadarRetryTasks.removeValue(forKey: shortPeer)
            guard let session = self.sessions[shortPeer],
                  session.purpose == .crewRadar,
                  session.remoteTokenData == nil,
                  session.localNonce == awaitingNonce else {
                return
            }
            guard self.shouldAdvertiseCapability,
                  !(self.isPeerBlocked?(shortPeer) ?? false),
                  self.peerSupportsUWB?(shortPeer) ?? false,
                  self.hasEstablishedNoiseSession?(shortPeer) ?? true,
                  self.isPeerAuthorizedForCrewRanging?(shortPeer, groupID) ?? true else {
                return
            }
            let retryNonce = Self.randomNonce()
            guard let prepared = self.prepareSession(
                for: shortPeer,
                purpose: .crewRadar,
                groupID: groupID,
                challengeNonce: retryNonce
            ) else {
                return
            }
            self.sessions[shortPeer]?.supersededRetryNonce = awaitingNonce
            self.recordRetiredNonce(awaitingNonce, for: shortPeer)
            self.sendHandshakePayload?(prepared.handshakeData, shortPeer)
        }
    }

    private func nextOutboundTimestampMs() -> UInt64 {
        let wallMs = UInt64(max(0, now().timeIntervalSince1970) * 1000)
        let monotonic = max(wallMs, lastOutboundTimestampMs &+ 1)
        lastOutboundTimestampMs = monotonic
        return monotonic
    }

    private func prepareSession(
        for peerID: PeerID,
        purpose: UWBRangingPurpose,
        groupID: Data?,
        challengeNonce: Data?,
        inReplyToNonce: Data? = nil
    ) -> (localToken: Data, handshakeData: Data)? {
        postConfirmCleanupTasks.removeValue(forKey: peerID)?.cancel()
        postConfirmContexts.removeValue(forKey: peerID)
        crewRadarRetryTasks.removeValue(forKey: peerID)?.cancel()
        // Bound concurrent UWB sessions to preserve battery and U1/U2 slots.
        if sessions[peerID] == nil, sessions.count >= Self.maxActiveSessions {
            if let oldest = sessions.min(by: { $0.value.startedAt < $1.value.startedAt })?.key {
                stopSession(for: oldest, notifyPeer: true)
            }
        }

        guard let localToken = backend.createSession(
            for: peerID,
            onUpdate: { [weak self] distance, direction in
                self?.handleMeasurement(peerID: peerID, distanceMeters: distance, direction: direction)
            },
            onInvalidated: { [weak self] reason in
                SecureLogger.debug("UWB session invalidated for \(peerID.id.prefix(8))…: \(reason)", category: .ble)
                self?.stopSession(for: peerID, notifyPeer: false)
            }
        ) else {
            return nil
        }

        guard let handshake = UWBHandshakePayload(
            purpose: purpose,
            discoveryTokenData: localToken,
            challengeNonce: challengeNonce,
            inReplyToNonce: inReplyToNonce,
            groupID: groupID,
            timestampMs: nextOutboundTimestampMs()
        ) else {
            backend.invalidateSession(for: peerID)
            return nil
        }

        sessions[peerID] = PeerSessionMeta(
            purpose: purpose,
            localTokenData: localToken,
            localNonce: challengeNonce,
            groupID: groupID,
            supersededRetryNonce: nil,
            priorSameTokenNonce: nil,
            remoteMatchedLocalNonce: false,
            remoteTokenData: nil,
            remoteTimestampMs: 0,
            remoteHasMonotonicTimestamp: false,
            startedAt: now()
        )
        activeSessionPeers.insert(peerID)
        return (localToken, handshake.encode())
    }

    private func handleMeasurement(
        peerID: PeerID,
        distanceMeters: Float?,
        direction: UWBDirectionVector?
    ) {
        let shortPeer = peerID.toShort()
        guard !(isPeerBlocked?(shortPeer) ?? false) else {
            handlePeerBlocked(shortPeer)
            return
        }
        guard postConfirmCleanupTasks[shortPeer] == nil,
              let meta = sessions[shortPeer],
              let distance = distanceMeters,
              distance.isFinite,
              distance >= 0 else {
            return
        }
        let timestamp = now()
        let sample = UWBRangingSample(
            peerID: shortPeer,
            distanceMeters: distance,
            direction: direction,
            timestamp: timestamp
        )
        if meta.purpose == .proximityVerify {
            activeSamples[shortPeer] = sample
            onRangingSampleUpdated?(sample)
            evaluateProximityVerificationSample(peerID: shortPeer, distanceMeters: distance, timestamp: timestamp)
        } else {
            // Throttle Crew Radar UI/store fan-out to ~10 Hz per peer (U1/U2
            // delivers 30–60 Hz per active peer) while publishing the first
            // measurement immediately.
            let shouldPublish: Bool
            if let lastPublished = lastCrewRadarPublishByPeer[shortPeer] {
                let delta = timestamp.timeIntervalSince(lastPublished)
                shouldPublish = delta >= Self.crewRadarPublishMinInterval || delta < 0
            } else {
                shouldPublish = true
            }
            if shouldPublish {
                lastCrewRadarPublishByPeer[shortPeer] = timestamp
                activeSamples[shortPeer] = sample
                onRangingSampleUpdated?(sample)
            }
        }
    }

    private func evaluateProximityVerificationSample(
        peerID: PeerID,
        distanceMeters: Float,
        timestamp: Date
    ) {
        guard var progress = verificationProgress, progress.peerID == peerID else { return }
        // Don't regress once proximity has locked in and awaits user tap.
        if case .readyToConfirm = verificationState { return }

        if distanceMeters <= UWBProximityVerificationPolicy.maxVerificationDistanceMeters {
            progress.closeSampleTimestamps.append(timestamp)
            // Keep only samples within the sliding convergence window.
            progress.closeSampleTimestamps = progress.closeSampleTimestamps.filter {
                timestamp.timeIntervalSince($0) <= UWBProximityVerificationPolicy.convergenceWindowSeconds
            }
        } else {
            // Moving apart resets the consecutive counter.
            progress.closeSampleTimestamps.removeAll()
        }
        verificationProgress = progress

        let count = progress.closeSampleTimestamps.count
        let required = UWBProximityVerificationPolicy.requiredConsecutiveSamples
        if count >= required,
           let remoteNonce = progress.remoteNonce,
           let remoteTokenData = progress.remoteTokenData {
            let sasCode = UWBProximityVerificationPolicy.deriveShortAuthCode(
                localFingerprint: progress.localFingerprint,
                remoteFingerprint: progress.remoteFingerprint,
                localNonce: progress.localNonce,
                remoteNonce: remoteNonce,
                localTokenData: progress.localTokenData,
                remoteTokenData: remoteTokenData
            )
            verificationState = .readyToConfirm(
                peerID: peerID,
                fingerprint: progress.remoteFingerprint,
                measuredDistanceMeters: distanceMeters,
                sasCode: sasCode
            )
        } else {
            verificationState = .ranging(
                peerID: peerID,
                distanceMeters: distanceMeters,
                consecutiveCloseSamples: count,
                requiredSamples: required
            )
        }
    }

    private static func randomNonce() -> Data {
        var bytes = Data(count: UWBHandshakePayload.nonceBytes)
        let status = bytes.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, UWBHandshakePayload.nonceBytes, ptr.baseAddress!)
        }
        if status != errSecSuccess {
            return Data((0..<UWBHandshakePayload.nonceBytes).map { _ in UInt8.random(in: 0...255) })
        }
        return bytes
    }
}
