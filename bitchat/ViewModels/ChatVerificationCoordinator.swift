import BitFoundation
import BitLogger
import Foundation
import Security

/// The narrow surface `ChatVerificationCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` / `ChatMediaTransferContext` exemplar:
/// the coordinator depends on the minimal context it actually uses instead of
/// holding an `unowned` back-ref to the whole `ChatViewModel`. Held `weak` so
/// async Noise callbacks can never trap on owner teardown (see
/// `ChatVerificationCoordinatorContextTests`).
@MainActor
protocol ChatVerificationContext: AnyObject {
    // MARK: Fingerprints & verification state
    func getFingerprint(for peerID: PeerID) -> String?
    /// The UI-facing verified-fingerprint set (peer identity store backed).
    var verifiedFingerprints: Set<String> { get set }
    /// The persisted verified-fingerprint set from the identity manager.
    func persistedVerifiedFingerprints() -> Set<String>
    /// Persists the verified flag in the identity manager.
    func setIdentityVerified(fingerprint: String, verified: Bool)
    /// Updates the UI-facing verified flag in the peer identity store.
    func setStoredVerified(_ fingerprint: String, verified: Bool)
    func isVerifiedFingerprint(_ fingerprint: String) -> Bool
    func isPeerBlocked(_ peerID: PeerID) -> Bool
    func isBlockedFingerprint(_ fingerprint: String) -> Bool
    func saveIdentityState()
    /// After a fingerprint becomes verified, run a transitive-vouch pass over
    /// currently connected peers (so verifying a peer you're already connected
    /// to sends vouches immediately, and the new identity propagates onward).
    func vouchToConnectedVerifiedPeers()

    // MARK: Encryption status
    func setEncryptionStatus(_ status: EncryptionStatus?, for peerID: PeerID)
    func updateEncryptionStatus(for peerID: PeerID)
    func invalidateEncryptionCache(for peerID: PeerID?)

    // MARK: Peers
    var unifiedPeers: [BitchatPeer] { get }
    var unifiedFavorites: [BitchatPeer] { get }
    /// The peer's current entry in the unified peer service, if known.
    func unifiedPeer(for peerID: PeerID) -> BitchatPeer?
    func unifiedFingerprint(for peerID: PeerID) -> String?
    func resolveNickname(for peerID: PeerID) -> String
    func cachedStablePeerID(for shortPeerID: PeerID) -> PeerID?
    func cacheStablePeerID(_ stablePeerID: PeerID, for shortPeerID: PeerID)

    // MARK: Noise sessions & verification transport
    /// Installs the Noise service's session callbacks (single registration point).
    func installNoiseSessionCallbacks(
        onPeerAuthenticated: @escaping (PeerID, String) -> Void,
        onHandshakeRequired: @escaping (PeerID) -> Void
    )
    /// Resolves the peer's Noise static key from the active Noise session, if any.
    func noiseSessionPublicKeyData(for peerID: PeerID) -> Data?
    /// Our own Noise static public key.
    func noiseStaticPublicKeyData() -> Data
    func hasEstablishedNoiseSession(with peerID: PeerID) -> Bool
    func triggerHandshake(with peerID: PeerID)
    func privateMediaPeerDidAuthenticate(_ peerID: PeerID)
    /// Retries only private messages previously transmitted through a secure
    /// session and still pending an ack. Both ephemeral and stable aliases
    /// are supplied because either can own the outbox entry.
    func retrySecurePrivateMessagesAfterAuthentication(for peerIDAliases: [PeerID])
    /// Re-runs the read-receipt scan if the user is actively viewing one of
    /// the newly authenticated peer's conversation aliases (recovering any
    /// receipts evicted from the pre-handshake queue).
    func retryPendingReadReceiptsIfViewing(peerIDAliases: [PeerID])
    func sendVerifyChallenge(to peerID: PeerID, noiseKeyHex: String, nonceA: Data)
    func sendVerifyResponse(to peerID: PeerID, noiseKeyHex: String, nonceA: Data)

    // MARK: Notifications (shared with `ChatNostrContext`)
    /// Posts a generic local user notification.
    func postLocalNotification(title: String, body: String, identifier: String)
    /// Posts a peer-routable verification notification.
    func postLocalNotification(title: String, body: String, identifier: String, peerID: PeerID?)
}

extension ChatVerificationContext {
    func isPeerBlocked(_ peerID: PeerID) -> Bool {
        false
    }

    func isBlockedFingerprint(_ fingerprint: String) -> Bool {
        false
    }

    func postLocalNotification(title: String, body: String, identifier: String, peerID: PeerID?) {
        postLocalNotification(title: title, body: body, identifier: identifier)
    }
}

extension ChatViewModel: ChatVerificationContext {
    // `getFingerprint(for:)`, `verifiedFingerprints`, `saveIdentityState()`,
    // `updateEncryptionStatus(for:)`, `invalidateEncryptionCache(for:)`,
    // `unifiedPeer(for:)`, `unifiedFingerprint(for:)`,
    // `isVerifiedFingerprint(_:)`, `setEncryptionStatus(_:for:)`,
    // `resolveNickname(for:)`, `cachedStablePeerID(for:)`,
    // `cacheStablePeerID(_:for:)`, `noiseSessionPublicKeyData(for:)`,
    // `hasEstablishedNoiseSession(with:)`, and `triggerHandshake(with:)` are
    // shared requirements with the other contexts or satisfied by existing
    // `ChatViewModel` members. The members below flatten nested service
    // accesses into intent-named calls.

    func persistedVerifiedFingerprints() -> Set<String> {
        identityManager.getVerifiedFingerprints()
    }

    func setIdentityVerified(fingerprint: String, verified: Bool) {
        identityManager.setVerified(fingerprint: fingerprint, verified: verified)
    }

    func setStoredVerified(_ fingerprint: String, verified: Bool) {
        peerIdentityStore.setVerified(fingerprint, verified: verified)
    }

    func vouchToConnectedVerifiedPeers() {
        vouchCoordinator.vouchToConnectedVerifiedPeers()
    }

    var unifiedPeers: [BitchatPeer] {
        unifiedPeerService.peers
    }

    var unifiedFavorites: [BitchatPeer] {
        unifiedPeerService.favorites
    }

    func installNoiseSessionCallbacks(
        onPeerAuthenticated: @escaping (PeerID, String) -> Void,
        onHandshakeRequired: @escaping (PeerID) -> Void
    ) {
        meshService.installNoiseSessionCallbacks(
            onPeerAuthenticated: onPeerAuthenticated,
            onHandshakeRequired: onHandshakeRequired
        )
    }

    func noiseStaticPublicKeyData() -> Data {
        meshService.noiseStaticPublicKeyData()
    }

    func privateMediaPeerDidAuthenticate(_ peerID: PeerID) {
        mediaTransferCoordinator.peerDidAuthenticate(peerID.toShort())
    }

    func retrySecurePrivateMessagesAfterAuthentication(for peerIDAliases: [PeerID]) {
        messageRouter.retrySecurePrivateMessagesAfterAuthentication(for: peerIDAliases)
    }

    // `retryPendingReadReceiptsIfViewing(peerIDAliases:)` is shared with
    // `ChatTransportEventContext` and implemented in `ChatTransportEventCoordinator.swift`.

    /// QR verification rides the mesh's Noise sessions only.
    private var verifyTransport: MeshVerifying? { meshService as? MeshVerifying }

    func sendVerifyChallenge(to peerID: PeerID, noiseKeyHex: String, nonceA: Data) {
        verifyTransport?.sendVerifyChallenge(to: peerID, noiseKeyHex: noiseKeyHex, nonceA: nonceA)
    }

    func sendVerifyResponse(to peerID: PeerID, noiseKeyHex: String, nonceA: Data) {
        verifyTransport?.sendVerifyResponse(to: peerID, noiseKeyHex: noiseKeyHex, nonceA: nonceA)
    }

    func postLocalNotification(title: String, body: String, identifier: String) {
        NotificationService.shared.sendVerificationNotification(title: title, body: body, identifier: identifier)
    }

    func postLocalNotification(title: String, body: String, identifier: String, peerID: PeerID?) {
        NotificationService.shared.sendVerificationNotification(
            title: title,
            body: body,
            identifier: identifier,
            peerID: peerID
        )
    }
}

extension ChatVerificationContext {
    func privateMediaPeerDidAuthenticate(_ peerID: PeerID) {}
}

@MainActor
final class ChatVerificationCoordinator {
    nonisolated static let defaultPendingVerificationTimeout: TimeInterval = 20.0

    struct PendingVerification {
        let id: UUID
        let noiseKeyHex: String
        let signKeyHex: String
        let nonceA: Data
        let createdAt: Date
        var sent: Bool
    }

    private weak var context: (any ChatVerificationContext)?
    private let now: () -> Date
    private let pendingVerificationTimeout: TimeInterval
    /// Pending scans and their timeouts, keyed by short peer ID. A contact with
    /// no mesh row is listed under its full Noise-key ID, but Noise sessions
    /// and their payloads always use the short one.
    private var pendingQRVerifications: [PeerID: PendingVerification] = [:]
    private var pendingTimeoutTasks: [PeerID: Task<Void, Never>] = [:]
    private var lastVerifyNonceByPeer: [PeerID: Data] = [:]
    private var lastInboundVerifyChallengeAt: [String: Date] = [:]
    private var lastMutualToastAt: [String: Date] = [:]

    init(
        context: any ChatVerificationContext,
        now: @escaping () -> Date = Date.init,
        pendingVerificationTimeout: TimeInterval = ChatVerificationCoordinator.defaultPendingVerificationTimeout
    ) {
        self.context = context
        self.now = now
        self.pendingVerificationTimeout = max(1.0, pendingVerificationTimeout)
    }

    deinit {
        for task in pendingTimeoutTasks.values {
            task.cancel()
        }
    }

    func resetForPanic() {
        for task in pendingTimeoutTasks.values {
            task.cancel()
        }
        pendingTimeoutTasks.removeAll(keepingCapacity: false)
        pendingQRVerifications.removeAll(keepingCapacity: false)
        lastVerifyNonceByPeer.removeAll(keepingCapacity: false)
        lastInboundVerifyChallengeAt.removeAll(keepingCapacity: false)
        lastMutualToastAt.removeAll(keepingCapacity: false)
    }

    /// Clears any stale pending QR verification state for a peer that disconnected
    /// so a lost challenge/response packet on the dropped link cannot wedge re-scans.
    func handlePeerDisconnected(_ peerID: PeerID) {
        let shortPeerID = peerID.toShort()
        pendingQRVerifications.removeValue(forKey: shortPeerID)
        pendingTimeoutTasks.removeValue(forKey: shortPeerID)?.cancel()
    }

    private func pruneExpiredPendingVerifications(at currentDate: Date) {
        let expired = pendingQRVerifications.compactMap { peerID, pending in
            currentDate.timeIntervalSince(pending.createdAt) >= pendingVerificationTimeout ? peerID : nil
        }
        for peerID in expired {
            pendingQRVerifications.removeValue(forKey: peerID)
            pendingTimeoutTasks.removeValue(forKey: peerID)?.cancel()
        }
    }

    func verifyFingerprint(for peerID: PeerID) {
        guard let context, let fingerprint = context.getFingerprint(for: peerID) else { return }

        context.setIdentityVerified(fingerprint: fingerprint, verified: true)
        context.saveIdentityState()
        context.setStoredVerified(fingerprint, verified: true)
        context.updateEncryptionStatus(for: peerID)
        // Verifying a peer is a vouch trigger: push attestations to my other
        // connected verified peers (and to this one if already connected).
        context.vouchToConnectedVerifiedPeers()
    }

    /// Commits out-of-band physical proximity verification (e.g. UWB SAS) only
    /// when `peerID` still holds an active Noise session whose static public
    /// key matches `expectedFingerprint`, preventing short-ID cache confusion.
    @discardableResult
    func verifyAuthenticatedFingerprint(_ expectedFingerprint: String, for peerID: PeerID) -> Bool {
        let shortPeer = peerID.toShort()
        guard let context,
              !expectedFingerprint.isEmpty,
              context.hasEstablishedNoiseSession(with: shortPeer),
              let livePublicKey = context.noiseSessionPublicKeyData(for: shortPeer) else {
            return false
        }
        let liveFingerprint = livePublicKey.sha256Fingerprint()
        guard liveFingerprint.caseInsensitiveCompare(expectedFingerprint) == .orderedSame else {
            SecureLogger.warning(
                "Refusing UWB verification commit for \(shortPeer.id.prefix(8))…: live Noise key differs from SAS-bound fingerprint",
                category: .security
            )
            return false
        }

        context.setIdentityVerified(fingerprint: liveFingerprint, verified: true)
        context.saveIdentityState()
        context.setStoredVerified(liveFingerprint, verified: true)
        context.updateEncryptionStatus(for: shortPeer)
        context.vouchToConnectedVerifiedPeers()
        return true
    }

    func unverifyFingerprint(for peerID: PeerID) {
        guard let context, let fingerprint = context.getFingerprint(for: peerID) else { return }
        context.setIdentityVerified(fingerprint: fingerprint, verified: false)
        context.saveIdentityState()
        context.setStoredVerified(fingerprint, verified: false)
        context.updateEncryptionStatus(for: peerID)
    }

    func loadVerifiedFingerprints() {
        guard let context else { return }
        context.verifiedFingerprints = context.persistedVerifiedFingerprints()
        let sample = Array(context.verifiedFingerprints.prefix(TransportConfig.uiFingerprintSampleCount))
            .map { $0.prefix(8) }
            .joined(separator: ", ")
        SecureLogger.info("🔐 Verified loaded: \(context.verifiedFingerprints.count) [\(sample)]", category: .security)

        let offlineFavorites = context.unifiedFavorites.filter { !$0.isConnected }
        for favorite in offlineFavorites {
            let fingerprint = context.unifiedFingerprint(for: favorite.peerID)
            let isVerified = fingerprint.flatMap { context.isVerifiedFingerprint($0) } ?? false
            let shortFingerprint = fingerprint?.prefix(8) ?? "nil"
            SecureLogger.info(
                "⭐️ Favorite offline: \(favorite.nickname) fp=\(shortFingerprint) verified=\(isVerified)",
                category: .security
            )
        }

        context.invalidateEncryptionCache(for: nil)
    }

    func setupNoiseCallbacks() {
        guard let context else { return }
        context.installNoiseSessionCallbacks(
            onPeerAuthenticated: { [weak self] peerID, fingerprint in
                DispatchQueue.main.async { [weak self] in
                    guard let self, let context = self.context else { return }

                    SecureLogger.debug("🔐 Authenticated: \(peerID)", category: .security)
                    context.privateMediaPeerDidAuthenticate(peerID)

                    if context.isVerifiedFingerprint(fingerprint) {
                        context.setEncryptionStatus(.noiseVerified, for: peerID)
                    } else {
                        context.setEncryptionStatus(.noiseSecured, for: peerID)
                    }

                    context.invalidateEncryptionCache(for: peerID)

                    var authenticatedStablePeerID: PeerID?
                    if let keyData = context.noiseSessionPublicKeyData(for: peerID) {
                        let stablePeerID = PeerID(hexData: keyData)
                        authenticatedStablePeerID = stablePeerID
                        if context.cachedStablePeerID(for: peerID) != stablePeerID {
                            // The freshly authenticated Noise key outranks a
                            // stale announce-derived alias.
                            context.cacheStablePeerID(stablePeerID, for: peerID)
                        }
                        SecureLogger.debug(
                            "🗺️ Mapped short peerID to Noise key for header continuity: \(peerID) -> \(stablePeerID.id.prefix(8))…",
                            category: .session
                        )
                    }

                    // A locally established session may have belonged to the
                    // peer's previous app process. The first ciphertext sent
                    // into that stale session is retained by MessageRouter;
                    // retry it now that this newly authenticated/replacement
                    // session can actually decrypt it.
                    var peerIDAliases = [peerID]
                    if let stablePeerID = authenticatedStablePeerID
                        ?? context.cachedStablePeerID(for: peerID),
                       stablePeerID != peerID {
                        // Conversations can migrate from the ephemeral BLE ID
                        // to the authenticated Noise-key ID. Retry both aliases
                        // because either may own the retained outbox entry.
                        peerIDAliases.append(stablePeerID)
                    }
                    context.retrySecurePrivateMessagesAfterAuthentication(for: peerIDAliases)
                    context.retryPendingReadReceiptsIfViewing(peerIDAliases: peerIDAliases)

                    let currentDate = self.now()
                    self.pruneExpiredPendingVerifications(at: currentDate)
                    let shortPeerID = peerID.toShort()
                    if var pending = self.pendingQRVerifications[shortPeerID], pending.sent == false {
                        context.sendVerifyChallenge(
                            to: peerID,
                            noiseKeyHex: pending.noiseKeyHex,
                            nonceA: pending.nonceA
                        )
                        pending.sent = true
                        self.pendingQRVerifications[shortPeerID] = pending
                        SecureLogger.debug("📤 Sent deferred verify challenge to \(peerID) after handshake", category: .security)
                    }
                }
            },
            onHandshakeRequired: { [weak self] peerID in
                DispatchQueue.main.async { [weak self] in
                    guard let self, let context = self.context else { return }
                    self.pruneExpiredPendingVerifications(at: self.now())
                    let shortPeerID = peerID.toShort()
                    if var pending = self.pendingQRVerifications[shortPeerID], pending.sent {
                        pending.sent = false
                        self.pendingQRVerifications[shortPeerID] = pending
                    }
                    context.setEncryptionStatus(.noiseHandshaking, for: peerID)
                    context.invalidateEncryptionCache(for: peerID)
                }
            }
        )
    }

    func beginQRVerification(with qr: VerificationService.VerificationQR) -> Bool {
        guard let context else { return false }
        let currentDate = now()
        pruneExpiredPendingVerifications(at: currentDate)

        let targetNoise = qr.noiseKeyHex.lowercased()
        guard let peer = context.unifiedPeers.first(where: {
            $0.noisePublicKey.hexEncodedString().lowercased() == targetNoise
        }) else {
            return false
        }

        let peerID = peer.peerID.toShort()
        let hasSession = context.hasEstablishedNoiseSession(with: peerID)
        if let existing = pendingQRVerifications[peerID] {
            // Keep an already-queued pre-handshake verification intact while
            // its handshake is still fresh and in progress; replace and resend
            // whenever a challenge was already sent (e.g. lost BLE packet),
            // when a session is now established, or when the scanned key changed.
            if !existing.sent,
               !hasSession,
               existing.noiseKeyHex.lowercased() == targetNoise,
               existing.signKeyHex.lowercased() == qr.signKeyHex.lowercased() {
                return true
            }
            pendingTimeoutTasks.removeValue(forKey: peerID)?.cancel()
            pendingQRVerifications.removeValue(forKey: peerID)
        }

        var nonce = Data(count: 16)
        let status = nonce.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard status == errSecSuccess else { return false }
        let pendingID = UUID()
        var pending = PendingVerification(
            id: pendingID,
            noiseKeyHex: qr.noiseKeyHex,
            signKeyHex: qr.signKeyHex,
            nonceA: nonce,
            createdAt: currentDate,
            sent: false
        )
        pendingQRVerifications[peerID] = pending

        if hasSession {
            context.sendVerifyChallenge(to: peerID, noiseKeyHex: qr.noiseKeyHex, nonceA: nonce)
            pending.sent = true
            pendingQRVerifications[peerID] = pending
        } else {
            context.triggerHandshake(with: peerID)
        }

        let timeoutNs = UInt64(pendingVerificationTimeout * 1_000_000_000)
        pendingTimeoutTasks[peerID] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled,
                  let self,
                  self.pendingQRVerifications[peerID]?.id == pendingID else { return }
            self.pendingQRVerifications.removeValue(forKey: peerID)
            self.pendingTimeoutTasks.removeValue(forKey: peerID)
            SecureLogger.debug("⏱️ Expired pending QR verification for \(peerID)", category: .security)
        }

        return true
    }

    func handleVerifyChallengePayload(from peerID: PeerID, payload: Data) {
        guard let context,
              !context.isPeerBlocked(peerID) else { return }
        if let fingerprint = context.getFingerprint(for: peerID),
           context.isBlockedFingerprint(fingerprint) {
            return
        }
        guard let challenge = VerificationService.shared.parseVerifyChallenge(payload) else { return }

        let myNoiseHex = context.noiseStaticPublicKeyData()
            .hexEncodedString()
            .lowercased()
        guard challenge.noiseKeyHex.lowercased() == myNoiseHex else { return }
        guard lastVerifyNonceByPeer[peerID] != challenge.nonceA else { return }

        lastVerifyNonceByPeer[peerID] = challenge.nonceA

        if let fingerprint = context.getFingerprint(for: peerID) {
            lastInboundVerifyChallengeAt[fingerprint] = Date()

            if context.isVerifiedFingerprint(fingerprint) {
                maybeSendMutualVerificationNotification(
                    fingerprint: fingerprint,
                    peerID: peerID,
                    title: String(
                        localized: "notification.verification.mutual.title",
                        defaultValue: "Mutual verification",
                        comment: "Notification title when both peers have verified each other"
                    ),
                    bodyName: context.unifiedPeer(for: peerID)?.nickname
                        ?? context.resolveNickname(for: peerID),
                    notificationPrefix: "verify-mutual"
                )
            }
        }

        context.sendVerifyResponse(
            to: peerID,
            noiseKeyHex: challenge.noiseKeyHex,
            nonceA: challenge.nonceA
        )
    }

    func handleVerifyResponsePayload(from peerID: PeerID, payload: Data) {
        guard let context,
              !context.isPeerBlocked(peerID) else { return }
        if let fingerprint = context.getFingerprint(for: peerID),
           context.isBlockedFingerprint(fingerprint) {
            return
        }
        let currentDate = now()
        pruneExpiredPendingVerifications(at: currentDate)

        guard let response = VerificationService.shared.parseVerifyResponse(payload),
              let pending = pendingQRVerifications[peerID.toShort()],
              response.noiseKeyHex.lowercased() == pending.noiseKeyHex.lowercased(),
              response.nonceA == pending.nonceA else { return }

        let isValid = VerificationService.shared.verifyResponseSignature(
            noiseKeyHex: response.noiseKeyHex,
            nonceA: response.nonceA,
            signature: response.signature,
            signerPublicKeyHex: pending.signKeyHex
        )
        guard isValid else { return }

        pendingQRVerifications.removeValue(forKey: peerID.toShort())
        pendingTimeoutTasks.removeValue(forKey: peerID.toShort())?.cancel()

        // A contact with no mesh row has no fingerprint under its short ID;
        // use the Noise key of the session that carried this response.
        guard let fingerprint = context.getFingerprint(for: peerID)
                ?? context.noiseSessionPublicKeyData(for: peerID)?.sha256Fingerprint(),
              let scannedNoiseKey = Data(hexString: pending.noiseKeyHex),
              scannedNoiseKey.sha256Fingerprint().lowercased() == fingerprint.lowercased() else {
            SecureLogger.warning(
                "🔐 Rejecting verify response from \(peerID): session fingerprint does not match scanned QR Noise key",
                category: .security
            )
            return
        }

        let shortFingerprint = fingerprint.prefix(8)
        SecureLogger.info("🔐 Marking verified fingerprint: \(shortFingerprint)", category: .security)
        context.setIdentityVerified(fingerprint: fingerprint, verified: true)
        context.saveIdentityState()
        context.setStoredVerified(fingerprint, verified: true)

        let peerName = (context.unifiedPeer(for: peerID)
            ?? context.unifiedPeer(for: PeerID(hexData: scannedNoiseKey)))?.nickname
            ?? context.resolveNickname(for: peerID)
        context.postLocalNotification(
            title: String(
                localized: "notification.verification.verified.title",
                defaultValue: "Verified",
                comment: "Notification title when you verify a peer"
            ),
            body: String(
                format: String(
                    localized: "notification.verification.verified.body",
                    defaultValue: "You verified %@",
                    comment: "Notification body when you verify a peer; placeholder is the peer nickname"
                ),
                locale: .current,
                peerName
            ),
            identifier: "verify-success-\(peerID)-\(UUID().uuidString)",
            peerID: peerID
        )

        if let challengeTime = lastInboundVerifyChallengeAt[fingerprint],
           Date().timeIntervalSince(challengeTime) < 600 {
            maybeSendMutualVerificationNotification(
                fingerprint: fingerprint,
                peerID: peerID,
                title: String(
                    localized: "notification.verification.mutual.title",
                    defaultValue: "Mutual verification",
                    comment: "Notification title when both peers have verified each other"
                ),
                bodyName: peerName,
                notificationPrefix: "verify-mutual"
            )
        }

        context.updateEncryptionStatus(for: peerID)
        // QR verification just completed — same vouch trigger as manual verify.
        context.vouchToConnectedVerifiedPeers()
    }
}

private extension ChatVerificationCoordinator {
    func maybeSendMutualVerificationNotification(
        fingerprint: String,
        peerID: PeerID,
        title: String,
        bodyName: String,
        notificationPrefix: String
    ) {
        guard let context else { return }
        let now = Date()
        let lastToast = lastMutualToastAt[fingerprint] ?? .distantPast
        guard now.timeIntervalSince(lastToast) > 60 else { return }

        lastMutualToastAt[fingerprint] = now
        context.postLocalNotification(
            title: title,
            body: String(
                format: String(
                    localized: "notification.verification.mutual.body",
                    defaultValue: "You and %@ verified each other",
                    comment: "Notification body when both peers verified each other; placeholder is the peer nickname"
                ),
                locale: .current,
                bodyName
            ),
            identifier: "\(notificationPrefix)-\(peerID)-\(UUID().uuidString)",
            peerID: peerID
        )
    }
}
