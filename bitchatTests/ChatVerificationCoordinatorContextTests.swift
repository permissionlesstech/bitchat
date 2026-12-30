//
// ChatVerificationCoordinatorContextTests.swift
// bitchatTests
//
// Exercises `ChatVerificationCoordinator` against a mock
// `ChatVerificationContext` — proving the coordinator works without a
// `ChatViewModel`, following the `ChatDeliveryCoordinatorContextTests` /
// `ChatPrivateConversationCoordinatorContextTests` exemplars.
//
// Scope note: `handleVerifyResponsePayload` requires a real Ed25519
// signature; here it is covered for contacts without a mesh row, and
// otherwise by the full view-model/integration tests.
// Challenge handling, QR kickoff, fingerprint verification, verified-set
// loading, and the mutual-verification notification (posted through the
// injected context) are covered here (`VerificationService.shared` is only
// used for pure payload build/parse).
//

import Testing
import Foundation
import BitFoundation
@testable import bitchat

// MARK: - Mock Context

/// Lightweight stand-in for `ChatVerificationContext` proving that
/// `ChatVerificationCoordinator` is testable without a `ChatViewModel`.
@MainActor
private final class MockChatVerificationContext: ChatVerificationContext {
    // Fingerprints & verification state
    var fingerprintsByPeerID: [PeerID: String] = [:]
    var verifiedFingerprints: Set<String> = []
    var blockedPeerIDs: Set<PeerID> = []
    var blockedFingerprints: Set<String> = []
    var persistedFingerprints: Set<String> = []
    private(set) var identityVerifiedCalls: [(fingerprint: String, verified: Bool)] = []
    private(set) var storedVerifiedCalls: [(fingerprint: String, verified: Bool)] = []
    private(set) var saveIdentityStateCount = 0

    func getFingerprint(for peerID: PeerID) -> String? { fingerprintsByPeerID[peerID] }
    func persistedVerifiedFingerprints() -> Set<String> { persistedFingerprints }

    func setIdentityVerified(fingerprint: String, verified: Bool) {
        identityVerifiedCalls.append((fingerprint, verified))
    }

    func setStoredVerified(_ fingerprint: String, verified: Bool) {
        storedVerifiedCalls.append((fingerprint, verified))
    }

    func isVerifiedFingerprint(_ fingerprint: String) -> Bool {
        verifiedFingerprints.contains(fingerprint)
    }

    func isPeerBlocked(_ peerID: PeerID) -> Bool {
        blockedPeerIDs.contains(peerID)
    }

    func isBlockedFingerprint(_ fingerprint: String) -> Bool {
        blockedFingerprints.contains(fingerprint)
    }

    func saveIdentityState() { saveIdentityStateCount += 1 }

    private(set) var vouchToConnectedVerifiedPeersCount = 0
    func vouchToConnectedVerifiedPeers() { vouchToConnectedVerifiedPeersCount += 1 }

    // Encryption status
    private(set) var encryptionStatuses: [PeerID: EncryptionStatus?] = [:]
    private(set) var updatedEncryptionStatusPeers: [PeerID] = []
    private(set) var invalidatedEncryptionCachePeers: [PeerID?] = []

    func setEncryptionStatus(_ status: EncryptionStatus?, for peerID: PeerID) {
        encryptionStatuses[peerID] = status
    }

    func updateEncryptionStatus(for peerID: PeerID) {
        updatedEncryptionStatusPeers.append(peerID)
    }

    func invalidateEncryptionCache(for peerID: PeerID?) {
        invalidatedEncryptionCachePeers.append(peerID)
    }


    // Peers
    var unifiedPeers: [BitchatPeer] = []
    var unifiedFavorites: [BitchatPeer] = []
    private(set) var stablePeerIDCache: [PeerID: PeerID] = [:]

    func unifiedPeer(for peerID: PeerID) -> BitchatPeer? {
        unifiedPeers.first { $0.peerID == peerID }
    }

    func unifiedFingerprint(for peerID: PeerID) -> String? { fingerprintsByPeerID[peerID] }
    func resolveNickname(for peerID: PeerID) -> String { "anon\(peerID.id.prefix(4))" }
    func cachedStablePeerID(for shortPeerID: PeerID) -> PeerID? { stablePeerIDCache[shortPeerID] }

    func cacheStablePeerID(_ stablePeerID: PeerID, for shortPeerID: PeerID) {
        stablePeerIDCache[shortPeerID] = stablePeerID
    }

    // Noise sessions & verification transport
    var myNoiseStaticKey = Data(repeating: 0x42, count: 32)
    var establishedNoiseSessions: Set<PeerID> = []
    var noiseSessionKeysByPeerID: [PeerID: Data] = [:]
    private(set) var installedCallbacks: (onPeerAuthenticated: (PeerID, String) -> Void, onHandshakeRequired: (PeerID) -> Void)?
    private(set) var triggeredHandshakes: [PeerID] = []
    private(set) var privateMediaAuthenticatedPeers: [PeerID] = []
    private(set) var securePrivateMessageRetryAliases: [[PeerID]] = []
    private(set) var readReceiptRetryAliases: [[PeerID]] = []
    private(set) var sentChallenges: [(peerID: PeerID, noiseKeyHex: String, nonceA: Data)] = []
    private(set) var sentResponses: [(peerID: PeerID, noiseKeyHex: String, nonceA: Data)] = []

    func installNoiseSessionCallbacks(
        onPeerAuthenticated: @escaping (PeerID, String) -> Void,
        onHandshakeRequired: @escaping (PeerID) -> Void
    ) {
        installedCallbacks = (onPeerAuthenticated, onHandshakeRequired)
    }

    func noiseSessionPublicKeyData(for peerID: PeerID) -> Data? { noiseSessionKeysByPeerID[peerID] }
    func noiseStaticPublicKeyData() -> Data { myNoiseStaticKey }
    func hasEstablishedNoiseSession(with peerID: PeerID) -> Bool {
        establishedNoiseSessions.contains(peerID)
    }
    func triggerHandshake(with peerID: PeerID) { triggeredHandshakes.append(peerID) }
    func privateMediaPeerDidAuthenticate(_ peerID: PeerID) {
        privateMediaAuthenticatedPeers.append(peerID)
    }

    func retrySecurePrivateMessagesAfterAuthentication(for peerIDAliases: [PeerID]) {
        securePrivateMessageRetryAliases.append(peerIDAliases)
    }

    func retryPendingReadReceiptsIfViewing(peerIDAliases: [PeerID]) {
        readReceiptRetryAliases.append(peerIDAliases)
    }

    func sendVerifyChallenge(to peerID: PeerID, noiseKeyHex: String, nonceA: Data) {
        sentChallenges.append((peerID, noiseKeyHex, nonceA))
    }

    func sendVerifyResponse(to peerID: PeerID, noiseKeyHex: String, nonceA: Data) {
        sentResponses.append((peerID, noiseKeyHex, nonceA))
    }

    // Notifications
    private(set) var postedLocalNotifications: [(title: String, body: String, identifier: String)] = []

    func postLocalNotification(title: String, body: String, identifier: String) {
        postedLocalNotifications.append((title, body, identifier))
    }
}

// MARK: - Helpers

/// Builds the raw verify-challenge TLV as it arrives at the coordinator
/// (i.e. with the `NoisePayload` type byte already stripped).
private func makeVerifyChallengeTLV(noiseKeyHex: String, nonceA: Data) -> Data {
    var tlv = Data()
    tlv.append(0x01)
    tlv.append(UInt8(noiseKeyHex.count))
    tlv.append(Data(noiseKeyHex.utf8))
    tlv.append(0x02)
    tlv.append(UInt8(nonceA.count))
    tlv.append(nonceA)
    return tlv
}

private func makeVerificationQR(
    noiseKeyHex: String,
    signKeyHex: String = "00" + String(repeating: "ab", count: 31)
) -> VerificationService.VerificationQR {
    VerificationService.VerificationQR(
        v: 1,
        noiseKeyHex: noiseKeyHex,
        signKeyHex: signKeyHex,
        npub: nil,
        nickname: "alice",
        ts: 0,
        nonceB64: "",
        sigHex: ""
    )
}

/// A contact with no live mesh row, as `UnifiedPeerService` lists one: the row
/// and its fingerprint exist only under the full Noise-key ID, while the Noise
/// session and its payloads use the short ID.
@MainActor
private struct ContactWithoutMeshRow {
    let transport = MockTransport()
    let context = MockChatVerificationContext()
    let noiseKey: Data
    let rowID: PeerID
    let shortID: PeerID
    let qr: VerificationService.VerificationQR

    var fingerprint: String { noiseKey.sha256Fingerprint() }

    init() {
        noiseKey = transport.noiseStaticPublicKeyData()
        rowID = PeerID(hexData: noiseKey)
        shortID = rowID.toShort()
        qr = makeVerificationQR(
            noiseKeyHex: noiseKey.hexEncodedString(),
            signKeyHex: transport.noiseSigningPublicKeyData().hexEncodedString()
        )
        context.unifiedPeers = [BitchatPeer(peerID: rowID, noisePublicKey: noiseKey, nickname: "alice")]
        context.fingerprintsByPeerID[rowID] = fingerprint
    }

    /// A fixed clock and a long timeout keep the scan pending however long a
    /// busy test run holds up the main actor between steps.
    func makeCoordinator() -> ChatVerificationCoordinator {
        let scanTime = Date()
        let coordinator = ChatVerificationCoordinator(
            context: context,
            now: { scanTime },
            pendingVerificationTimeout: 3_600
        )
        coordinator.setupNoiseCallbacks()
        return coordinator
    }

    /// Establishes the session and reports it the way the Noise service does.
    func authenticate(sessionKey: Data? = nil) async throws {
        let callbacks = try #require(context.installedCallbacks)
        let sessionKey = sessionKey ?? noiseKey
        context.establishedNoiseSessions.insert(shortID)
        context.noiseSessionKeysByPeerID[shortID] = sessionKey
        callbacks.onPeerAuthenticated(shortID, sessionKey.sha256Fingerprint())
        await waitForMainQueue()
    }

    /// The contact's signed answer to a challenge, without the type byte.
    func signedResponse(to nonceA: Data) throws -> Data {
        // A separate instance signs, so a parallel test that reconfigures
        // `VerificationService.shared` cannot swap the signing key.
        let signer = VerificationService()
        signer.configure(with: transport)
        VerificationService.shared.configure(with: transport)
        let encoded = try #require(signer.buildVerifyResponse(noiseKeyHex: qr.noiseKeyHex, nonceA: nonceA))
        return try #require(NoisePayload.decode(encoded)).data
    }
}

// MARK: - Coordinator Tests Against Mock Context

/// Exercises `ChatVerificationCoordinator` against
/// `MockChatVerificationContext` with no `ChatViewModel`.
struct ChatVerificationCoordinatorContextTests {

    @Test @MainActor
    func verifyAndUnverifyFingerprint_updateBothStoresAndStatus() async {
        let context = MockChatVerificationContext()
        let coordinator = ChatVerificationCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")

        // Unknown fingerprint: nothing happens.
        coordinator.verifyFingerprint(for: peerID)
        #expect(context.identityVerifiedCalls.isEmpty)

        context.fingerprintsByPeerID[peerID] = "fp"
        coordinator.verifyFingerprint(for: peerID)
        coordinator.unverifyFingerprint(for: peerID)

        #expect(context.identityVerifiedCalls.map(\.fingerprint) == ["fp", "fp"])
        #expect(context.identityVerifiedCalls.map(\.verified) == [true, false])
        #expect(context.storedVerifiedCalls.map(\.verified) == [true, false])
        #expect(context.saveIdentityStateCount == 2)
        #expect(context.updatedEncryptionStatusPeers == [peerID, peerID])
    }

    @Test @MainActor
    func beginQRVerification_sendsChallengeOrTriggersHandshake() async {
        let context = MockChatVerificationContext()
        let coordinator = ChatVerificationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xCD, count: 32)
        let peerID = PeerID(str: "1122334455667788")
        let qr = makeVerificationQR(noiseKeyHex: noiseKey.hexEncodedString())

        // No matching peer -> not started.
        #expect(!coordinator.beginQRVerification(with: qr))

        // Matching peer without an established session -> handshake first.
        context.unifiedPeers = [BitchatPeer(peerID: peerID, noisePublicKey: noiseKey, nickname: "alice")]
        #expect(coordinator.beginQRVerification(with: qr))
        #expect(context.triggeredHandshakes == [peerID])
        #expect(context.sentChallenges.isEmpty)

        // Already pending -> short-circuits without re-triggering.
        #expect(coordinator.beginQRVerification(with: qr))
        #expect(context.triggeredHandshakes == [peerID])

        // Fresh coordinator with an established session -> immediate challenge.
        let context2 = MockChatVerificationContext()
        context2.unifiedPeers = [BitchatPeer(peerID: peerID, noisePublicKey: noiseKey, nickname: "alice")]
        context2.establishedNoiseSessions = [peerID]
        let coordinator2 = ChatVerificationCoordinator(context: context2)
        #expect(coordinator2.beginQRVerification(with: qr))
        #expect(context2.sentChallenges.count == 1)
        #expect(context2.sentChallenges.first?.noiseKeyHex == qr.noiseKeyHex)
        #expect(context2.triggeredHandshakes.isEmpty)
    }

    @Test @MainActor
    func beginQRVerification_contactWithoutMeshRowIsVerifiedOnFirstScan() async throws {
        let contact = ContactWithoutMeshRow()
        let context = contact.context
        let coordinator = contact.makeCoordinator()
        #expect(contact.rowID != contact.shortID)

        #expect(coordinator.beginQRVerification(with: contact.qr))
        #expect(context.triggeredHandshakes.count == 1)
        #expect(context.sentChallenges.isEmpty)

        // The handshake completes under the short ID: the deferred challenge goes out.
        try await contact.authenticate()
        #expect(context.sentChallenges.count == 1)
        let challenge = try #require(context.sentChallenges.first)
        #expect(challenge.peerID.toShort() == contact.shortID)

        coordinator.handleVerifyResponsePayload(
            from: contact.shortID,
            payload: try contact.signedResponse(to: challenge.nonceA)
        )
        #expect(context.identityVerifiedCalls.map(\.fingerprint) == [contact.fingerprint])
        #expect(context.identityVerifiedCalls.map(\.verified) == [true])
        #expect(context.storedVerifiedCalls.map(\.fingerprint) == [contact.fingerprint])
        #expect(context.postedLocalNotifications.map(\.body) == ["You verified alice"])
    }

    @Test @MainActor
    func handleVerifyResponsePayload_contactWithoutMeshRowRejectsOtherSessionKey() async throws {
        let contact = ContactWithoutMeshRow()
        let context = contact.context
        let coordinator = contact.makeCoordinator()

        #expect(coordinator.beginQRVerification(with: contact.qr))
        try await contact.authenticate(sessionKey: Data(repeating: 0xEE, count: 32))
        let challenge = try #require(context.sentChallenges.first)

        // Correctly signed, but carried by a session with a different Noise key.
        coordinator.handleVerifyResponsePayload(
            from: contact.shortID,
            payload: try contact.signedResponse(to: challenge.nonceA)
        )
        #expect(context.identityVerifiedCalls.isEmpty)
        #expect(context.storedVerifiedCalls.isEmpty)
    }

    @Test @MainActor
    func pendingQRVerification_contactWithoutMeshRowFollowsShortIDEvents() async throws {
        let contact = ContactWithoutMeshRow()
        let context = contact.context
        let coordinator = contact.makeCoordinator()
        let callbacks = try #require(context.installedCallbacks)

        // A replaced session makes the sent challenge due again.
        #expect(coordinator.beginQRVerification(with: contact.qr))
        try await contact.authenticate()
        #expect(context.sentChallenges.count == 1)
        callbacks.onHandshakeRequired(contact.shortID)
        await waitForMainQueue()
        try await contact.authenticate()
        #expect(context.sentChallenges.count == 2)
        #expect(Set(context.sentChallenges.map(\.nonceA)).count == 1)

        // A disconnect drops the pending scan, so its late answer is ignored.
        let nonce = try #require(context.sentChallenges.last?.nonceA)
        coordinator.handlePeerDisconnected(contact.shortID)
        coordinator.handleVerifyResponsePayload(
            from: contact.shortID,
            payload: try contact.signedResponse(to: nonce)
        )
        #expect(context.identityVerifiedCalls.isEmpty)
    }

    @Test @MainActor
    func handleVerifyChallengePayload_respondsOncePerNonceForOurKeyOnly() async {
        let context = MockChatVerificationContext()
        let coordinator = ChatVerificationCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        let myHex = context.myNoiseStaticKey.hexEncodedString()
        let nonce = Data(repeating: 0x07, count: 16)
        let payload = makeVerifyChallengeTLV(noiseKeyHex: myHex, nonceA: nonce)

        coordinator.handleVerifyChallengePayload(from: peerID, payload: payload)
        #expect(context.sentResponses.count == 1)
        #expect(context.sentResponses.first?.noiseKeyHex.lowercased() == myHex)
        #expect(context.sentResponses.first?.nonceA == nonce)

        // Same nonce again: deduplicated, no second response.
        coordinator.handleVerifyChallengePayload(from: peerID, payload: payload)
        #expect(context.sentResponses.count == 1)

        // A challenge for someone else's key is ignored.
        let otherHex = Data(repeating: 0x99, count: 32).hexEncodedString()
        let otherPayload = makeVerifyChallengeTLV(
            noiseKeyHex: otherHex,
            nonceA: Data(repeating: 0x08, count: 16)
        )
        coordinator.handleVerifyChallengePayload(from: peerID, payload: otherPayload)
        #expect(context.sentResponses.count == 1)
    }

    @Test @MainActor
    func loadVerifiedFingerprints_syncsPersistedSetAndRefreshesUI() async {
        let context = MockChatVerificationContext()
        let coordinator = ChatVerificationCoordinator(context: context)
        context.persistedFingerprints = ["fp1", "fp2"]

        coordinator.loadVerifiedFingerprints()

        #expect(context.verifiedFingerprints == ["fp1", "fp2"])
        #expect(context.invalidatedEncryptionCachePeers == [nil])
    }

    @Test @MainActor
    func installedNoiseCallbacks_publishStatusAndStableIDs() async {
        let context = MockChatVerificationContext()
        let coordinator = ChatVerificationCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        let noiseKey = Data(repeating: 0x33, count: 32)
        context.noiseSessionKeysByPeerID[peerID] = noiseKey
        context.cacheStablePeerID(
            PeerID(hexData: Data(repeating: 0x44, count: 32)),
            for: peerID
        )
        context.verifiedFingerprints = ["fp-verified"]

        coordinator.setupNoiseCallbacks()
        let callbacks = context.installedCallbacks

        // Authenticated with a verified fingerprint -> verified status and a
        // cached stable peer ID derived from the session key.
        callbacks?.onPeerAuthenticated(peerID, "fp-verified")
        await waitForMainQueue()
        #expect(context.encryptionStatuses[peerID] == .noiseVerified)
        let stablePeerID = PeerID(hexData: noiseKey)
        #expect(context.stablePeerIDCache[peerID] == stablePeerID)
        #expect(context.invalidatedEncryptionCachePeers.contains(peerID))
        #expect(context.privateMediaAuthenticatedPeers == [peerID])
        #expect(context.securePrivateMessageRetryAliases == [[peerID, stablePeerID]])
        #expect(context.readReceiptRetryAliases == [[peerID, stablePeerID]])

        // Handshake required -> handshaking status.
        callbacks?.onHandshakeRequired(peerID)
        await waitForMainQueue()
        #expect(context.encryptionStatuses[peerID] == .noiseHandshaking)
    }

    @Test @MainActor
    func handleVerifyChallengePayload_postsMutualVerificationToastOncePerMinute() async {
        let context = MockChatVerificationContext()
        let coordinator = ChatVerificationCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        let myHex = context.myNoiseStaticKey.hexEncodedString()
        context.fingerprintsByPeerID[peerID] = "fp-mutual"
        context.verifiedFingerprints = ["fp-mutual"]

        coordinator.handleVerifyChallengePayload(
            from: peerID,
            payload: makeVerifyChallengeTLV(noiseKeyHex: myHex, nonceA: Data(repeating: 0x07, count: 16))
        )

        // Already-verified peer challenging us: mutual-verification toast.
        #expect(context.postedLocalNotifications.count == 1)
        #expect(context.postedLocalNotifications.first?.title == "Mutual verification")
        #expect(context.postedLocalNotifications.first?.body.hasSuffix("verified each other") == true)
        #expect(context.postedLocalNotifications.first?.identifier.hasPrefix("verify-mutual-") == true)

        // A fresh nonce inside the per-fingerprint toast cooldown stays silent.
        coordinator.handleVerifyChallengePayload(
            from: peerID,
            payload: makeVerifyChallengeTLV(noiseKeyHex: myHex, nonceA: Data(repeating: 0x08, count: 16))
        )
        #expect(context.postedLocalNotifications.count == 1)
        #expect(context.sentResponses.count == 2)
    }

    @MainActor
    @Test func noiseCallbacksNoOpAfterContextDeallocates() async throws {
        weak var weakContext: MockChatVerificationContext?
        let coordinator: ChatVerificationCoordinator
        let callbacks: (onPeerAuthenticated: (PeerID, String) -> Void, onHandshakeRequired: (PeerID) -> Void)

        do {
            let context = MockChatVerificationContext()
            weakContext = context
            coordinator = ChatVerificationCoordinator(context: context)
            coordinator.setupNoiseCallbacks()
            callbacks = try #require(context.installedCallbacks)
        }

        #expect(weakContext == nil)
        let peerID = PeerID(str: "1122334455667788")
        callbacks.onPeerAuthenticated(peerID, String(repeating: "f", count: 64))
        callbacks.onHandshakeRequired(peerID)
        await waitForMainQueue()
        _ = coordinator
    }

    @MainActor
    @Test func verifyAuthenticatedFingerprint_pinsLiveNoiseKeyAndRejectsStaleOrRotatedSession() {
        let context = MockChatVerificationContext()
        let coordinator = ChatVerificationCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        let liveKey = Data(repeating: 0xAA, count: 32)
        let liveFingerprint = liveKey.sha256Fingerprint()
        let rotatedKey = Data(repeating: 0xBB, count: 32)
        let staleCachedFingerprint = Data(repeating: 0xEE, count: 32).sha256Fingerprint()

        // Seed unifiedPeerService cache with a stale/different fingerprint for the same short ID.
        context.fingerprintsByPeerID[peerID] = staleCachedFingerprint

        // 1. Without an active Noise session, commit must fail closed.
        #expect(!coordinator.verifyAuthenticatedFingerprint(liveFingerprint, for: peerID))
        #expect(context.identityVerifiedCalls.isEmpty)

        // 2. Active Noise session with a DIFFERENT key (session rotated since SAS) must fail closed.
        context.establishedNoiseSessions = [peerID]
        context.noiseSessionKeysByPeerID[peerID] = rotatedKey
        #expect(!coordinator.verifyAuthenticatedFingerprint(liveFingerprint, for: peerID))
        #expect(context.identityVerifiedCalls.isEmpty)
        #expect(context.vouchToConnectedVerifiedPeersCount == 0)

        // 3. Active Noise session matching the SAS-bound key pins the live session fingerprint
        // (never the stale unifiedPeerService cache entry).
        context.noiseSessionKeysByPeerID[peerID] = liveKey
        #expect(coordinator.verifyAuthenticatedFingerprint(liveFingerprint.uppercased(), for: peerID))
        #expect(context.identityVerifiedCalls.count == 1)
        #expect(context.identityVerifiedCalls.first?.fingerprint == liveFingerprint)
        #expect(context.identityVerifiedCalls.first?.verified == true)
        #expect(context.storedVerifiedCalls.first?.fingerprint == liveFingerprint)
        #expect(context.saveIdentityStateCount == 1)
        #expect(context.updatedEncryptionStatusPeers == [peerID])
        #expect(context.vouchToConnectedVerifiedPeersCount == 1)
    }

    @Test @MainActor
    func blockedPeer_verifyChallengeSendsNoResponseAndNoNotification() {
        let context = MockChatVerificationContext()
        let coordinator = ChatVerificationCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        let fp = String(repeating: "aa", count: 32)
        context.fingerprintsByPeerID[peerID] = fp
        context.verifiedFingerprints.insert(fp)
        context.blockedFingerprints.insert(fp)

        let challenge = makeVerifyChallengeTLV(
            noiseKeyHex: context.myNoiseStaticKey.hexEncodedString(),
            nonceA: Data(repeating: 0x55, count: 16)
        )
        coordinator.handleVerifyChallengePayload(from: peerID, payload: challenge)
        #expect(context.sentResponses.isEmpty)
        #expect(context.postedLocalNotifications.isEmpty)

        // Also blocked by peerID directly even if unverified.
        context.blockedFingerprints.removeAll()
        context.blockedPeerIDs.insert(peerID)
        let challenge2 = makeVerifyChallengeTLV(
            noiseKeyHex: context.myNoiseStaticKey.hexEncodedString(),
            nonceA: Data(repeating: 0x66, count: 16)
        )
        coordinator.handleVerifyChallengePayload(from: peerID, payload: challenge2)
        #expect(context.sentResponses.isEmpty)
        #expect(context.postedLocalNotifications.isEmpty)
    }
}

/// The installed callbacks hop through `DispatchQueue.main.async`; tests must
/// let that queue drain before asserting.
@MainActor
private func waitForMainQueue() async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
}
