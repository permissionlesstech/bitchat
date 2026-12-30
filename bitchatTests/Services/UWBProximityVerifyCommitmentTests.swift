//
// UWBProximityVerifyCommitmentTests.swift
// bitchatTests
//
// Point-to-Verify ends with the same 6-digit code on both phones. The code
// only means something if neither side can pick its nonce after it has seen
// the other side's.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

// MARK: - Test Doubles

@MainActor
private final class RangingBackendStub: UWBSessionBackend {
    let isHardwareSupported = true
    let supportsDirectionMeasurement = true
    let token: Data
    private(set) var ranTokens: [Data] = []
    private var updateHandlers: [PeerID: @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void] = [:]

    init(token: Data) {
        self.token = token
    }

    func createSession(
        for peerID: PeerID,
        onUpdate: @escaping @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void,
        onInvalidated: @escaping @MainActor @Sendable (String) -> Void
    ) -> Data? {
        updateHandlers[peerID] = onUpdate
        return token
    }

    @discardableResult
    func runSession(for peerID: PeerID, remoteTokenData: Data) -> Bool {
        ranTokens.append(remoteTokenData)
        return true
    }

    func invalidateSession(for peerID: PeerID) {
        updateHandlers.removeValue(forKey: peerID)
    }

    func invalidateAll() {
        updateHandlers.removeAll()
    }

    func emitSample(for peerID: PeerID, distance: Float) {
        updateHandlers[peerID]?(distance, nil)
    }
}

/// One phone running the real `UWBRangingService`. Whatever it sends is kept
/// in `sent`, so a test decides what the other side answers and when.
@MainActor
private final class Phone {
    let backend: RangingBackendStub
    let service: UWBRangingService
    private(set) var sent: [Data] = []

    var token: Data { backend.token }

    init(fingerprint: String, token: Data, peerFingerprint: String, tokenExchangeTimeoutSeconds: TimeInterval? = nil) {
        let suite = "chat.bitchat.uwb.commitment.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        PrivacyModeSettings.setMode(.everyday, in: defaults)

        let backend = RangingBackendStub(token: token)
        let fixedNow = Date(timeIntervalSince1970: 1_765_000_000)
        self.backend = backend
        service = UWBRangingService(
            backend: backend,
            now: { fixedNow },
            userDefaults: defaults,
            tokenExchangeTimeoutSeconds: tokenExchangeTimeoutSeconds
                ?? UWBRangingService.defaultTokenExchangeTimeoutSeconds
        )
        service.setEnabled(true)
        service.localFingerprintProvider = { fingerprint }
        service.peerFingerprintProvider = { _ in peerFingerprint }
        service.hasEstablishedNoiseSession = { _ in true }
        service.peerSupportsUWB = { _ in true }
        service.sendHandshakePayload = { [weak self] payload, _ in
            self?.sent.append(payload)
        }
    }

    func receive(_ payload: UWBHandshakePayload, from peerID: PeerID) {
        service.handleInboundHandshakePayload(payload.encode(), from: peerID)
    }

    /// Enough close readings to finish the distance check.
    func holdClose(to peerID: PeerID) {
        for _ in 0..<UWBProximityVerificationPolicy.requiredConsecutiveSamples {
            backend.emitSample(for: peerID, distance: 0.20)
        }
    }

    /// The code this phone asks its user to compare, if it shows one.
    var codeOnScreen: String? {
        guard case let .readyToConfirm(_, _, _, code) = service.verificationState else { return nil }
        return code
    }

    var hasFailed: Bool {
        if case .failed = service.verificationState { return true }
        return false
    }

    var sentPurposes: [UWBRangingPurpose] {
        sent.compactMap { UWBHandshakePayload.decode($0)?.purpose }
    }

    var sentVerifySteps: [UWBProximityVerifyStep] {
        sent.compactMap { UWBHandshakePayload.decode($0)?.proximityVerifyStep }
    }
}

/// Carries every message each phone has sent to the other, in order, until
/// neither has anything left to deliver. `lostFromFirst` leading messages of
/// the first phone never arrive.
@MainActor
private func deliverAll(
    between first: Phone,
    as firstID: PeerID,
    and second: Phone,
    as secondID: PeerID,
    lostFromFirst: Int = 0
) {
    var deliveredFromFirst = lostFromFirst
    var deliveredFromSecond = 0
    while deliveredFromFirst < first.sent.count || deliveredFromSecond < second.sent.count {
        while deliveredFromFirst < first.sent.count {
            second.service.handleInboundHandshakePayload(first.sent[deliveredFromFirst], from: firstID)
            deliveredFromFirst += 1
        }
        while deliveredFromSecond < second.sent.count {
            first.service.handleInboundHandshakePayload(second.sent[deliveredFromSecond], from: secondID)
            deliveredFromSecond += 1
        }
    }
}

// MARK: - Tests

@Suite("UWB Point-to-Verify nonce commitment")
@MainActor
struct UWBProximityVerifyCommitmentTests {
    private static let aliceFingerprint = String(repeating: "a1", count: 32)
    private static let bobFingerprint = String(repeating: "b2", count: 32)
    private static let relayFingerprint = String(repeating: "c3", count: 32)
    private static let aliceID = PeerID(str: "aaaaaaaaaaaaaaaa")
    private static let bobID = PeerID(str: "bbbbbbbbbbbbbbbb")
    private static let relayID = PeerID(str: "cccccccccccccccc")
    private static let aliceToken = Data("alice-uwb-token".utf8)
    private static let bobToken = Data("bob-uwb-token".utf8)

    private static func code(
        on localFingerprint: String,
        with remoteFingerprint: String,
        localNonce: Data,
        remoteNonce: Data,
        localToken: Data,
        remoteToken: Data
    ) -> String {
        UWBProximityVerificationPolicy.deriveShortAuthCode(
            localFingerprint: localFingerprint,
            remoteFingerprint: remoteFingerprint,
            localNonce: localNonce,
            remoteNonce: remoteNonce,
            localTokenData: localToken,
            remoteTokenData: remoteToken
        )
    }

    /// Alice with a session to Bob, after she has started and sent her opening message.
    private func aliceAfterStarting() throws -> (phone: Phone, commitment: Data) {
        let alice = Phone(
            fingerprint: Self.aliceFingerprint,
            token: Self.aliceToken,
            peerFingerprint: Self.bobFingerprint
        )
        #expect(alice.service.startProximityVerification(with: Self.bobID))
        guard case let .commit(commitment)? = alice.sentVerifySteps.first else {
            throw UnexpectedMessage(alice.sentVerifySteps.first)
        }
        return (alice, commitment)
    }

    /// Bob with the verification card open for Alice, after he has answered a
    /// commitment to `aliceNonce`.
    private func bobAfterAnswering(
        aliceNonce: Data,
        tokenExchangeTimeoutSeconds: TimeInterval? = nil
    ) throws -> (phone: Phone, nonce: Data) {
        let bob = Phone(
            fingerprint: Self.bobFingerprint,
            token: Self.bobToken,
            peerFingerprint: Self.aliceFingerprint,
            tokenExchangeTimeoutSeconds: tokenExchangeTimeoutSeconds
        )
        bob.service.setProximityVerifySheetPeer(Self.aliceID)
        let commitment = UWBProximityVerificationPolicy.nonceCommitment(
            nonce: aliceNonce,
            tokenData: Self.aliceToken
        )
        bob.receive(
            try #require(UWBHandshakePayload(
                proximityVerify: .commit(nonceCommitment: commitment),
                discoveryTokenData: Self.aliceToken
            )),
            from: Self.aliceID
        )
        guard case let .answer(bobNonce, answeredCommitment)? = bob.sentVerifySteps.first else {
            throw UnexpectedMessage(bob.sentVerifySteps.first)
        }
        #expect(answeredCommitment == commitment)
        #expect(bob.backend.ranTokens == [Self.aliceToken])
        return (bob, bobNonce)
    }

    private struct UnexpectedMessage: Error, CustomStringConvertible {
        let step: UWBProximityVerifyStep?
        var description: String { "Unexpected message: \(String(describing: step))" }
        init(_ step: UWBProximityVerifyStep?) { self.step = step }
    }

    /// When the peer sends its answer in the tests that care about message order.
    private static let answerSentAtMs: UInt64 = 1_765_000_000_000

    private static func commit(
        _ commitment: Data,
        token: Data,
        sentAtMs: UInt64 = answerSentAtMs
    ) throws -> UWBHandshakePayload {
        try #require(UWBHandshakePayload(
            proximityVerify: .commit(nonceCommitment: commitment),
            discoveryTokenData: token,
            timestampMs: sentAtMs
        ))
    }

    private static func answer(_ nonce: Data, to commitment: Data, token: Data) throws -> UWBHandshakePayload {
        try #require(UWBHandshakePayload(
            proximityVerify: .answer(nonce: nonce, inReplyToCommitment: commitment),
            discoveryTokenData: token,
            timestampMs: answerSentAtMs
        ))
    }

    private static func reveal(_ nonce: Data, answering answeredNonce: Data) throws -> UWBHandshakePayload {
        try #require(UWBHandshakePayload(proximityVerify: .reveal(nonce: nonce, inReplyToNonce: answeredNonce)))
    }

    private static func filled(_ byte: UInt8, count: Int) -> Data {
        Data(repeating: byte, count: count)
    }

    @Test("A peer in the middle that picks its nonce last cannot make both phones show the same code")
    func peerInTheMiddlePickingItsNonceLastCannotMatchTheCodes() throws {
        // Alice and Bob hold their phones together, but each phone's encrypted
        // session is with a relay that passes their UWB tokens on unchanged.
        let alice = Phone(
            fingerprint: Self.aliceFingerprint,
            token: Data("alice-uwb-token".utf8),
            peerFingerprint: Self.relayFingerprint
        )
        let bob = Phone(
            fingerprint: Self.bobFingerprint,
            token: Data("bob-uwb-token".utf8),
            peerFingerprint: Self.relayFingerprint
        )
        #expect(alice.service.startProximityVerification(with: Self.relayID))
        #expect(bob.service.startProximityVerification(with: Self.relayID))
        let fromAlice = try #require(alice.sent.first.flatMap(UWBHandshakePayload.decode))
        let fromBob = try #require(bob.sent.first.flatMap(UWBHandshakePayload.decode))

        // The relay answers Bob, which settles the code on Bob's phone.
        let nonceForBob = Data(repeating: 0x5A, count: UWBHandshakePayload.nonceBytes)
        bob.receive(
            try #require(UWBHandshakePayload(
                purpose: .proximityVerify,
                discoveryTokenData: alice.token,
                challengeNonce: nonceForBob,
                inReplyToNonce: fromBob.challengeNonce
            )),
            from: Self.relayID
        )

        // It answers Alice last. It can aim its nonce at Bob's code only if the
        // phones have already told it every other value the code is made from.
        var nonceForAlice = Data(repeating: 0xA5, count: UWBHandshakePayload.nonceBytes)
        if let nonceAlice = fromAlice.challengeNonce, let nonceBob = fromBob.challengeNonce {
            let codeOnBobsPhone = UWBProximityVerificationPolicy.deriveShortAuthCode(
                localFingerprint: Self.bobFingerprint,
                remoteFingerprint: Self.relayFingerprint,
                localNonce: nonceBob,
                remoteNonce: nonceForBob,
                localTokenData: bob.token,
                remoteTokenData: alice.token
            )
            var candidate = Data(count: UWBHandshakePayload.nonceBytes)
            for attempt in 1...UInt64(8_000_000) {
                withUnsafeBytes(of: attempt.bigEndian) { candidate.replaceSubrange(8..<16, with: $0) }
                let codeOnAlicesPhone = UWBProximityVerificationPolicy.deriveShortAuthCode(
                    localFingerprint: Self.aliceFingerprint,
                    remoteFingerprint: Self.relayFingerprint,
                    localNonce: nonceAlice,
                    remoteNonce: candidate,
                    localTokenData: alice.token,
                    remoteTokenData: bob.token
                )
                if codeOnAlicesPhone == codeOnBobsPhone {
                    nonceForAlice = candidate
                    break
                }
            }
        }
        alice.receive(
            try #require(UWBHandshakePayload(
                purpose: .proximityVerify,
                discoveryTokenData: bob.token,
                challengeNonce: nonceForAlice,
                inReplyToNonce: fromAlice.challengeNonce
            )),
            from: Self.relayID
        )

        alice.holdClose(to: Self.relayID)
        bob.holdClose(to: Self.relayID)

        let codeOnAlicesPhone = alice.codeOnScreen
        #expect(
            codeOnAlicesPhone == nil || codeOnAlicesPhone != bob.codeOnScreen,
            "Both phones show \(codeOnAlicesPhone ?? "") although neither one's session is with the other phone"
        )
    }

    // MARK: The side that starts

    @Test("The side that starts sends only a commitment until the peer has answered")
    func startingSideKeepsItsNonceBackUntilThePeerHasAnswered() throws {
        let (alice, commitment) = try aliceAfterStarting()
        let opening = try #require(alice.sent.first.flatMap(UWBHandshakePayload.decode))
        #expect(opening.version == UWBHandshakePayload.committedVerifyVersion)
        #expect(opening.challengeNonce == nil)
        #expect(opening.discoveryTokenData == Self.aliceToken)

        // An answer to some other commitment is not an answer to this attempt.
        let bobNonce = Data(repeating: 0x5A, count: UWBHandshakePayload.nonceBytes)
        alice.receive(
            try #require(UWBHandshakePayload(
                proximityVerify: .answer(
                    nonce: bobNonce,
                    inReplyToCommitment: Data(repeating: 0xEE, count: UWBHandshakePayload.nonceCommitmentBytes)
                ),
                discoveryTokenData: Self.bobToken
            )),
            from: Self.bobID
        )
        #expect(alice.sent.count == 1)
        #expect(alice.service.verificationState == .awaitingToken(peerID: Self.bobID))

        alice.receive(
            try #require(UWBHandshakePayload(
                proximityVerify: .answer(nonce: bobNonce, inReplyToCommitment: commitment),
                discoveryTokenData: Self.bobToken
            )),
            from: Self.bobID
        )

        // Only now does Alice show her nonce, and it is the one she committed to.
        #expect(alice.sent.count == 2)
        guard case let .reveal(aliceNonce, answeredNonce)? = alice.sentVerifySteps.last else {
            Issue.record("Expected the reveal after the answer, got \(alice.sentVerifySteps)")
            return
        }
        #expect(answeredNonce == bobNonce)
        #expect(
            UWBProximityVerificationPolicy.nonceCommitment(nonce: aliceNonce, tokenData: Self.aliceToken) == commitment
        )

        alice.holdClose(to: Self.bobID)
        #expect(alice.codeOnScreen == Self.code(
            on: Self.aliceFingerprint,
            with: Self.bobFingerprint,
            localNonce: aliceNonce,
            remoteNonce: bobNonce,
            localToken: Self.aliceToken,
            remoteToken: Self.bobToken
        ))
    }

    @Test("A second answer cannot replace the one the starting side has revealed its nonce for")
    func secondAnswerAfterTheRevealIsIgnored() throws {
        let (alice, commitment) = try aliceAfterStarting()
        let firstNonce = Data(repeating: 0x11, count: UWBHandshakePayload.nonceBytes)
        alice.receive(
            try #require(UWBHandshakePayload(
                proximityVerify: .answer(nonce: firstNonce, inReplyToCommitment: commitment),
                discoveryTokenData: Self.bobToken
            )),
            from: Self.bobID
        )
        guard case let .reveal(aliceNonce, _)? = alice.sentVerifySteps.last else {
            Issue.record("Expected the reveal after the answer, got \(alice.sentVerifySteps)")
            return
        }

        // The peer now knows Alice's nonce and answers again with a different one.
        alice.receive(
            try #require(UWBHandshakePayload(
                proximityVerify: .answer(
                    nonce: Data(repeating: 0x22, count: UWBHandshakePayload.nonceBytes),
                    inReplyToCommitment: commitment
                ),
                discoveryTokenData: Data("another-uwb-token".utf8)
            )),
            from: Self.bobID
        )

        #expect(alice.sent.count == 2)
        #expect(alice.backend.ranTokens == [Self.bobToken])
        alice.holdClose(to: Self.bobID)
        #expect(alice.codeOnScreen == Self.code(
            on: Self.aliceFingerprint,
            with: Self.bobFingerprint,
            localNonce: aliceNonce,
            remoteNonce: firstNonce,
            localToken: Self.aliceToken,
            remoteToken: Self.bobToken
        ))
    }

    // MARK: The side that answers

    @Test("The side that answers shows no code until the reveal has opened the commitment")
    func answeringSideWaitsForTheRevealBeforeShowingACode() throws {
        let aliceNonce = Data(repeating: 0x11, count: UWBHandshakePayload.nonceBytes)
        let (bob, bobNonce) = try bobAfterAnswering(aliceNonce: aliceNonce)

        bob.holdClose(to: Self.aliceID)
        #expect(bob.codeOnScreen == nil)
        #expect(bob.service.verificationState == .awaitingToken(peerID: Self.aliceID))

        bob.receive(
            try #require(UWBHandshakePayload(proximityVerify: .reveal(nonce: aliceNonce, inReplyToNonce: bobNonce))),
            from: Self.aliceID
        )
        bob.holdClose(to: Self.aliceID)
        #expect(bob.codeOnScreen == Self.code(
            on: Self.bobFingerprint,
            with: Self.aliceFingerprint,
            localNonce: bobNonce,
            remoteNonce: aliceNonce,
            localToken: Self.bobToken,
            remoteToken: Self.aliceToken
        ))
        #expect(bob.sent.count == 1)
    }

    @Test("A reveal that does not open the commitment ends the check without a code")
    func revealThatDoesNotOpenTheCommitmentEndsWithoutACode() throws {
        let aliceNonce = Data(repeating: 0x11, count: UWBHandshakePayload.nonceBytes)
        let (bob, bobNonce) = try bobAfterAnswering(aliceNonce: aliceNonce)

        // The peer has seen Bob's nonce and shows a different nonce than it committed to.
        let otherNonce = Data(repeating: 0x99, count: UWBHandshakePayload.nonceBytes)
        bob.receive(
            try #require(UWBHandshakePayload(proximityVerify: .reveal(nonce: otherNonce, inReplyToNonce: bobNonce))),
            from: Self.aliceID
        )

        #expect(bob.hasFailed)
        #expect(bob.sentPurposes.last == .stop)
        #expect(bob.service.activeSessionPeers.isEmpty)
        bob.holdClose(to: Self.aliceID)
        #expect(bob.codeOnScreen == nil)
        let codeOfTheOtherNonce = Self.code(
            on: Self.bobFingerprint,
            with: Self.aliceFingerprint,
            localNonce: bobNonce,
            remoteNonce: otherNonce,
            localToken: Self.bobToken,
            remoteToken: Self.aliceToken
        )
        #expect(bob.service.consumeConfirmedProximityVerification(confirmedSASCode: codeOfTheOtherNonce) == nil)

        // The exchange is over: the committed nonce no longer revives it.
        bob.receive(
            try #require(UWBHandshakePayload(proximityVerify: .reveal(nonce: aliceNonce, inReplyToNonce: bobNonce))),
            from: Self.aliceID
        )
        bob.holdClose(to: Self.aliceID)
        #expect(bob.codeOnScreen == nil)
        #expect(bob.hasFailed)
    }

    @Test("A peer that never reveals leaves the answering side failed, with no code")
    func answeringSideGivesUpWhenTheRevealNeverComes() async throws {
        let (bob, _) = try bobAfterAnswering(
            aliceNonce: Data(repeating: 0x11, count: UWBHandshakePayload.nonceBytes),
            tokenExchangeTimeoutSeconds: 0.05
        )
        #expect(bob.service.verificationState == .awaitingToken(peerID: Self.aliceID))

        #expect(await TestHelpers.waitUntil { bob.hasFailed })
        #expect(bob.service.activeSessionPeers.isEmpty)
        #expect(bob.sentPurposes.last == .stop)
        bob.holdClose(to: Self.aliceID)
        #expect(bob.codeOnScreen == nil)
    }

    @Test("A handshake that shows its nonce without committing to it first is refused")
    func handshakeWithoutACommitmentIsRefused() throws {
        let bob = Phone(
            fingerprint: Self.bobFingerprint,
            token: Self.bobToken,
            peerFingerprint: Self.aliceFingerprint
        )
        bob.service.setProximityVerifySheetPeer(Self.aliceID)

        // What a build from before the commitment sends to start a verification.
        bob.receive(
            try #require(UWBHandshakePayload(
                purpose: .proximityVerify,
                discoveryTokenData: Self.aliceToken,
                challengeNonce: Data(repeating: 0x11, count: UWBHandshakePayload.nonceBytes)
            )),
            from: Self.aliceID
        )

        // Bob answers `.stop` so that peer stops waiting, starts no session and tells his user.
        #expect(bob.sentPurposes == [.stop])
        #expect(bob.backend.ranTokens.isEmpty)
        #expect(bob.service.activeSessionPeers.isEmpty)
        #expect(bob.hasFailed)
        bob.holdClose(to: Self.aliceID)
        #expect(bob.codeOnScreen == nil)
    }

    @Test("A peer that keeps opening new exchanges is answered only a few times until the user acts")
    func repeatedOpeningsAreAnsweredOnlyAFewTimesUntilTheUserActs() throws {
        let bob = Phone(
            fingerprint: Self.bobFingerprint,
            token: Self.bobToken,
            peerFingerprint: Self.aliceFingerprint
        )
        bob.service.setProximityVerifySheetPeer(Self.aliceID)
        let limit = UWBProximityVerificationPolicy.maxAnsweredOpeningsPerUserAction
        var answers: Int {
            bob.sentVerifySteps.filter { step in
                if case .answer = step { return true }
                return false
            }.count
        }
        func open(_ commitmentByte: UInt8) throws {
            bob.receive(
                try #require(UWBHandshakePayload(
                    proximityVerify: .commit(nonceCommitment: Data(
                        repeating: commitmentByte,
                        count: UWBHandshakePayload.nonceCommitmentBytes
                    )),
                    discoveryTokenData: Self.aliceToken
                )),
                from: Self.aliceID
            )
        }

        // Each opening replaces the one before it without ever being revealed,
        // and each is answered with a nonce of its own.
        for attempt in 1...limit {
            try open(UInt8(0x10 + attempt))
        }
        #expect(answers == limit)
        let answerNonces = bob.sentVerifySteps.compactMap { step -> Data? in
            if case let .answer(nonce, _) = step { return nonce }
            return nil
        }
        #expect(Set(answerNonces).count == limit)
        try open(0x20)
        #expect(answers == limit)
        #expect(bob.sentPurposes.last == .stop)

        // Nothing the peer does gets it another answer: not a stop, not dropping the link.
        bob.receive(
            try #require(UWBHandshakePayload(purpose: .stop, discoveryTokenData: Data())),
            from: Self.aliceID
        )
        try open(0x26)
        bob.service.handlePeerDisconnected(Self.aliceID)
        try open(0x27)
        #expect(answers == limit)

        // Bob cancelling is his own action, so the peer is answered again.
        bob.service.cancelProximityVerification()
        try open(0x21)
        #expect(answers == limit + 1)
        try open(0x22)
        try open(0x23)
        try open(0x24)
        #expect(answers == 2 * limit)

        // So is Bob starting a check himself. His own opening is then the one
        // in play, and an all-zero commitment sorts before it, so he answers.
        #expect(bob.service.startProximityVerification(with: Self.aliceID))
        try open(0x00)
        #expect(answers == 2 * limit + 1)
    }

    @Test("The phone that started answers no more openings than one that did not")
    func startingSideAlsoStopsAnsweringRepeatedOpenings() throws {
        let (alice, commitment) = try aliceAfterStarting()
        alice.receive(
            try Self.answer(Self.filled(0x11, count: UWBHandshakePayload.nonceBytes), to: commitment, token: Self.bobToken),
            from: Self.bobID
        )
        let limit = UWBProximityVerificationPolicy.maxAnsweredOpeningsPerUserAction

        // The peer has Alice's reveal and keeps opening exchanges of its own.
        for attempt in 0...limit {
            alice.receive(
                try Self.commit(
                    Self.filled(UInt8(0x30 + attempt), count: UWBHandshakePayload.nonceCommitmentBytes),
                    token: Self.bobToken
                ),
                from: Self.bobID
            )
        }

        var answers = 0
        for step in alice.sentVerifySteps {
            if case .answer = step { answers += 1 }
        }
        #expect(answers == limit)
        #expect(alice.sentPurposes.last == .stop)
    }

    @Test("A failed exchange the user is not looking at leaves nothing on screen")
    func failureWithoutTheCardOpenReturnsToIdle() throws {
        // Bob has a Crew Radar session with the peer and no verification card open.
        let bob = Phone(
            fingerprint: Self.bobFingerprint,
            token: Self.bobToken,
            peerFingerprint: Self.aliceFingerprint
        )
        bob.service.isPeerAuthorizedForCrewRanging = { _, _ in true }
        bob.receive(
            try #require(UWBHandshakePayload(
                purpose: .crewRadar,
                discoveryTokenData: Self.aliceToken,
                groupID: Self.filled(0x09, count: 16)
            )),
            from: Self.aliceID
        )
        let aliceNonce = Self.filled(0x11, count: UWBHandshakePayload.nonceBytes)
        bob.receive(
            try Self.commit(
                UWBProximityVerificationPolicy.nonceCommitment(nonce: aliceNonce, tokenData: Self.aliceToken),
                token: Self.aliceToken
            ),
            from: Self.aliceID
        )
        guard case let .answer(bobNonce, _)? = bob.sentVerifySteps.last else {
            Issue.record("Expected Bob to answer over the Crew Radar session, got \(bob.sentVerifySteps)")
            return
        }

        bob.receive(
            try Self.reveal(Self.filled(0x99, count: UWBHandshakePayload.nonceBytes), answering: bobNonce),
            from: Self.aliceID
        )

        // `.failed` names no peer and would show on whichever card opens next.
        #expect(bob.service.verificationState == .idle)
        #expect(bob.service.activeSessionPeers.isEmpty)
        bob.holdClose(to: Self.aliceID)
        #expect(bob.codeOnScreen == nil)
    }

    // MARK: Both sides opening

    @Test("When both sides have opened, the smaller commitment keeps the first move")
    func smallerCommitmentKeepsTheFirstMoveWhenBothSidesOpened() throws {
        let (alice, commitment) = try aliceAfterStarting()
        let commitmentBytes = UWBHandshakePayload.nonceCommitmentBytes

        // Her own commitment coming back at her changes nothing.
        alice.receive(try Self.commit(commitment, token: Self.bobToken), from: Self.bobID)
        #expect(alice.sent.count == 1)

        // A larger one is not answered. Alice sends her opening again instead,
        // in case the peer never took it.
        alice.receive(try Self.commit(Self.filled(0xFF, count: commitmentBytes), token: Self.bobToken), from: Self.bobID)
        #expect(alice.sentVerifySteps == [
            .commit(nonceCommitment: commitment),
            .commit(nonceCommitment: commitment)
        ])
        #expect(alice.backend.ranTokens.isEmpty)

        // A smaller one takes the first move. Alice answers it with a new
        // nonce, not the one her own commitment was made from.
        let smaller = Self.filled(0x00, count: commitmentBytes)
        alice.receive(try Self.commit(smaller, token: Self.bobToken), from: Self.bobID)
        guard case let .answer(answerNonce, answeredCommitment)? = alice.sentVerifySteps.last else {
            Issue.record("Expected Alice to answer the smaller commitment, got \(alice.sentVerifySteps)")
            return
        }
        #expect(answeredCommitment == smaller)
        #expect(
            UWBProximityVerificationPolicy.nonceCommitment(nonce: answerNonce, tokenData: Self.aliceToken) != commitment
        )

        // Her own opening is out of play: an answer to it gets no reveal and no code.
        alice.receive(
            try Self.answer(Self.filled(0x5A, count: UWBHandshakePayload.nonceBytes), to: commitment, token: Self.bobToken),
            from: Self.bobID
        )
        #expect(alice.sent.count == 3)
        alice.holdClose(to: Self.bobID)
        #expect(alice.codeOnScreen == nil)
        #expect(alice.service.verificationState == .awaitingToken(peerID: Self.bobID))
    }

    @Test("An opening that never reached the peer does not strand the phone that sent it")
    func openingThatNeverArrivedIsSentAgainWhenThePeerOpens() {
        let alice = Phone(
            fingerprint: Self.aliceFingerprint,
            token: Self.aliceToken,
            peerFingerprint: Self.bobFingerprint
        )
        let bob = Phone(
            fingerprint: Self.bobFingerprint,
            token: Self.bobToken,
            peerFingerprint: Self.aliceFingerprint
        )

        // Alice's opening is lost. Bob, who never saw it, starts as well.
        #expect(alice.service.startProximityVerification(with: Self.bobID))
        #expect(bob.service.startProximityVerification(with: Self.aliceID))
        deliverAll(between: alice, as: Self.aliceID, and: bob, as: Self.bobID, lostFromFirst: 1)

        alice.holdClose(to: Self.bobID)
        bob.holdClose(to: Self.aliceID)
        let code = alice.codeOnScreen
        #expect(code != nil)
        #expect(code == bob.codeOnScreen)
    }

    /// Alice after Bob has answered her opening and she has revealed her nonce.
    private func aliceAfterBobAnswered() throws -> (phone: Phone, code: String) {
        let (alice, commitment) = try aliceAfterStarting()
        let bobNonce = Self.filled(0x5A, count: UWBHandshakePayload.nonceBytes)
        alice.receive(try Self.answer(bobNonce, to: commitment, token: Self.bobToken), from: Self.bobID)
        guard case let .reveal(aliceNonce, _)? = alice.sentVerifySteps.last else {
            throw UnexpectedMessage(alice.sentVerifySteps.last)
        }
        let code = Self.code(
            on: Self.aliceFingerprint,
            with: Self.bobFingerprint,
            localNonce: aliceNonce,
            remoteNonce: bobNonce,
            localToken: Self.aliceToken,
            remoteToken: Self.bobToken
        )
        return (alice, code)
    }

    @Test("An opening that arrives after the same peer's later answer does not replace the exchange")
    func lateOpeningDoesNotReplaceTheAnsweredExchange() throws {
        let (alice, code) = try aliceAfterBobAnswered()
        let lateOpening = try Self.commit(
            Self.filled(0x30, count: UWBHandshakePayload.nonceCommitmentBytes),
            token: Self.bobToken,
            sentAtMs: Self.answerSentAtMs - 50
        )

        alice.receive(lateOpening, from: Self.bobID)
        #expect(alice.sent.count == 2)
        #expect(alice.backend.ranTokens == [Self.bobToken])
        alice.holdClose(to: Self.bobID)
        #expect(alice.codeOnScreen == code)

        // The code stays while the user compares it.
        alice.receive(lateOpening, from: Self.bobID)
        #expect(alice.sent.count == 2)
        #expect(alice.codeOnScreen == code)
    }

    @Test("A peer that starts again after its answer gets a new answer")
    func newOpeningAfterTheAnswerIsAnswered() throws {
        let (alice, _) = try aliceAfterBobAnswered()
        let newCommitment = Self.filled(0x30, count: UWBHandshakePayload.nonceCommitmentBytes)

        alice.receive(
            try Self.commit(newCommitment, token: Self.bobToken, sentAtMs: Self.answerSentAtMs + 1),
            from: Self.bobID
        )
        guard case let .answer(_, answeredCommitment)? = alice.sentVerifySteps.last else {
            throw UnexpectedMessage(alice.sentVerifySteps.last)
        }
        #expect(answeredCommitment == newCommitment)
    }

    @Test("A peer whose clock went back loses at most one try")
    func peerWhoseClockWentBackIsAnsweredAfterItStops() throws {
        let (alice, _) = try aliceAfterBobAnswered()
        let newCommitment = Self.filled(0x30, count: UWBHandshakePayload.nonceCommitmentBytes)
        let opening = try Self.commit(
            newCommitment,
            token: Self.bobToken,
            sentAtMs: Self.answerSentAtMs - 60 * 60 * 1000
        )
        alice.receive(opening, from: Self.bobID)
        #expect(alice.sent.count == 2)

        // Bob's phone gives up and sends `.stop`. Alice still has the card open.
        alice.receive(
            try #require(UWBHandshakePayload(purpose: .stop, discoveryTokenData: Data())),
            from: Self.bobID
        )
        alice.service.setProximityVerifySheetPeer(Self.bobID)
        alice.receive(opening, from: Self.bobID)
        guard case let .answer(_, answeredCommitment)? = alice.sentVerifySteps.last else {
            throw UnexpectedMessage(alice.sentVerifySteps.last)
        }
        #expect(answeredCommitment == newCommitment)
    }

    // MARK: Two phones

    @Test("Two phones that run the exchange with each other show the same code")
    func twoPhonesShowTheSameCodeAfterCommitAnswerAndReveal() {
        let alice = Phone(
            fingerprint: Self.aliceFingerprint,
            token: Self.aliceToken,
            peerFingerprint: Self.bobFingerprint
        )
        let bob = Phone(
            fingerprint: Self.bobFingerprint,
            token: Self.bobToken,
            peerFingerprint: Self.aliceFingerprint
        )
        bob.service.setProximityVerifySheetPeer(Self.aliceID)

        #expect(alice.service.startProximityVerification(with: Self.bobID))
        deliverAll(between: alice, as: Self.aliceID, and: bob, as: Self.bobID)

        #expect(alice.sentVerifySteps.count == 2)
        #expect(bob.sentVerifySteps.count == 1)
        alice.holdClose(to: Self.bobID)
        bob.holdClose(to: Self.aliceID)
        let code = alice.codeOnScreen
        #expect(code != nil)
        #expect(code == bob.codeOnScreen)
    }

    @Test("A relay that passes the exchange on cannot move either phone's code once it knows the nonces")
    func relayedExchangeLeavesTheRelayNothingToChoose() throws {
        // As in the first test, each phone's session is with the relay. This
        // relay passes commit, answer and reveal on unchanged.
        let alice = Phone(
            fingerprint: Self.aliceFingerprint,
            token: Self.aliceToken,
            peerFingerprint: Self.relayFingerprint
        )
        let bob = Phone(
            fingerprint: Self.bobFingerprint,
            token: Self.bobToken,
            peerFingerprint: Self.relayFingerprint
        )
        bob.service.setProximityVerifySheetPeer(Self.relayID)
        #expect(alice.service.startProximityVerification(with: Self.relayID))
        deliverAll(between: alice, as: Self.relayID, and: bob, as: Self.relayID)
        guard case let .commit(commitment)? = alice.sentVerifySteps.first,
              case let .reveal(aliceNonce, bobNonce)? = alice.sentVerifySteps.last else {
            Issue.record("Expected Alice to commit and reveal, got \(alice.sentVerifySteps)")
            return
        }
        alice.holdClose(to: Self.relayID)
        bob.holdClose(to: Self.relayID)

        // Each code is tied to that phone's own session, which is with the relay.
        let codeOnAlicesPhone = Self.code(
            on: Self.aliceFingerprint,
            with: Self.relayFingerprint,
            localNonce: aliceNonce,
            remoteNonce: bobNonce,
            localToken: Self.aliceToken,
            remoteToken: Self.bobToken
        )
        let codeOnBobsPhone = Self.code(
            on: Self.bobFingerprint,
            with: Self.relayFingerprint,
            localNonce: bobNonce,
            remoteNonce: aliceNonce,
            localToken: Self.bobToken,
            remoteToken: Self.aliceToken
        )
        #expect(alice.codeOnScreen == codeOnAlicesPhone)
        #expect(bob.codeOnScreen == codeOnBobsPhone)

        // The relay now knows both nonces. A different answer for Alice or a
        // different reveal for Bob comes too late to count.
        let late = Self.filled(0x77, count: UWBHandshakePayload.nonceBytes)
        alice.receive(try Self.answer(late, to: commitment, token: Self.bobToken), from: Self.relayID)
        bob.receive(try Self.reveal(late, answering: bobNonce), from: Self.relayID)
        #expect(alice.codeOnScreen == codeOnAlicesPhone)
        #expect(bob.codeOnScreen == codeOnBobsPhone)
        #expect(alice.sent.count == 2)
        #expect(bob.sent.count == 1)
    }

    @Test("Two phones that both start at the same moment still settle on one exchange and one code")
    func twoPhonesStartingAtOnceShowTheSameCode() {
        let alice = Phone(
            fingerprint: Self.aliceFingerprint,
            token: Self.aliceToken,
            peerFingerprint: Self.bobFingerprint
        )
        let bob = Phone(
            fingerprint: Self.bobFingerprint,
            token: Self.bobToken,
            peerFingerprint: Self.aliceFingerprint
        )

        // Each phone's opening message is on its way before the other's arrives.
        #expect(alice.service.startProximityVerification(with: Self.bobID))
        #expect(bob.service.startProximityVerification(with: Self.aliceID))
        deliverAll(between: alice, as: Self.aliceID, and: bob, as: Self.bobID)

        // Two openings and one repeat of the smaller one, then one phone
        // answers and the other reveals.
        var openings = 0
        var answers = 0
        var reveals = 0
        for step in alice.sentVerifySteps + bob.sentVerifySteps {
            switch step {
            case .commit: openings += 1
            case .answer: answers += 1
            case .reveal: reveals += 1
            }
        }
        #expect(openings == 3)
        #expect(answers == 1)
        #expect(reveals == 1)
        #expect(alice.sent.count + bob.sent.count == 5)
        alice.holdClose(to: Self.bobID)
        bob.holdClose(to: Self.aliceID)
        let code = alice.codeOnScreen
        #expect(code != nil)
        #expect(code == bob.codeOnScreen)
    }
}

// MARK: - Wire Format

@Suite("UWB Point-to-Verify handshake payloads")
struct UWBProximityVerifyPayloadTests {
    private let token = Data("opaque-ni-discovery-token".utf8)
    private let nonce = Data(repeating: 0xAB, count: UWBHandshakePayload.nonceBytes)
    private let otherNonce = Data(repeating: 0xBA, count: UWBHandshakePayload.nonceBytes)
    private let commitment = Data(repeating: 0xCD, count: UWBHandshakePayload.nonceCommitmentBytes)

    @Test("Commit, answer and reveal round-trip as version 2")
    func commitAnswerAndRevealRoundTrip() throws {
        let steps: [(UWBProximityVerifyStep, Data)] = [
            (.commit(nonceCommitment: commitment), token),
            (.answer(nonce: nonce, inReplyToCommitment: commitment), token),
            (.reveal(nonce: nonce, inReplyToNonce: otherNonce), Data())
        ]
        for (step, tokenData) in steps {
            let payload = try #require(UWBHandshakePayload(
                proximityVerify: step,
                discoveryTokenData: tokenData,
                timestampMs: 1_765_000_000_000
            ))
            let encoded = payload.encode()
            // The version TLV leads, and a build that only accepts version 1 stops there.
            #expect(encoded.prefix(4) == Data([0x01, 0x00, 0x01, UWBHandshakePayload.committedVerifyVersion]))
            let decoded = try #require(UWBHandshakePayload.decode(encoded))
            #expect(decoded == payload)
            #expect(decoded.proximityVerifyStep == step)
        }

        // A commitment never carries the nonce it commits to.
        let commit = try #require(UWBHandshakePayload(
            proximityVerify: .commit(nonceCommitment: commitment),
            discoveryTokenData: token
        ))
        #expect(commit.challengeNonce == nil)
    }

    @Test("Version 2 accepts only the three shapes of the exchange")
    func versionTwoRejectsEveryOtherShape() {
        let version = UWBHandshakePayload.committedVerifyVersion
        // A nonce in the clear with nothing it answers: the version 1 opening.
        #expect(UWBHandshakePayload(
            version: version, purpose: .proximityVerify, discoveryTokenData: token, challengeNonce: nonce
        ) == nil)
        // A commitment together with the nonce it should be hiding.
        #expect(UWBHandshakePayload(
            version: version, purpose: .proximityVerify, discoveryTokenData: token,
            challengeNonce: nonce, nonceCommitment: commitment
        ) == nil)
        // A reveal that brings a discovery token the commitment never covered.
        #expect(UWBHandshakePayload(
            version: version, purpose: .proximityVerify, discoveryTokenData: token,
            challengeNonce: nonce, inReplyToNonce: otherNonce
        ) == nil)
        // Commit and answer need a discovery token.
        #expect(UWBHandshakePayload(proximityVerify: .commit(nonceCommitment: commitment)) == nil)
        #expect(UWBHandshakePayload(
            proximityVerify: .answer(nonce: nonce, inReplyToCommitment: commitment)
        ) == nil)
        // Wrong commitment length.
        #expect(UWBHandshakePayload(
            proximityVerify: .commit(nonceCommitment: Data(repeating: 0xCD, count: 16)),
            discoveryTokenData: token
        ) == nil)
        // Crew Radar and stop stay on version 1.
        #expect(UWBHandshakePayload(version: version, purpose: .crewRadar, discoveryTokenData: token) == nil)
        #expect(UWBHandshakePayload(version: version, purpose: .stop, discoveryTokenData: Data()) == nil)
        #expect(UWBHandshakePayload(version: 3, purpose: .proximityVerify, discoveryTokenData: token) == nil)
    }

    @Test("A version 1 Point-to-Verify handshake still decodes, as one that carries no step of the exchange")
    func versionOneProximityVerifyDecodesWithoutAStep() throws {
        let legacy = try #require(UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: token,
            challengeNonce: nonce,
            timestampMs: 1_765_000_000_000
        ))
        let decoded = try #require(UWBHandshakePayload.decode(legacy.encode()))
        #expect(decoded.version == UWBHandshakePayload.currentVersion)
        #expect(decoded.proximityVerifyStep == nil)
        // Version 1 has no commitment fields.
        #expect(UWBHandshakePayload(
            purpose: .proximityVerify, discoveryTokenData: token, nonceCommitment: commitment
        ) == nil)
    }

    @Test("The commitment depends on both the nonce and the discovery token")
    func commitmentBindsNonceAndToken() {
        let base = UWBProximityVerificationPolicy.nonceCommitment(nonce: nonce, tokenData: token)
        #expect(base.count == UWBHandshakePayload.nonceCommitmentBytes)
        #expect(base == UWBProximityVerificationPolicy.nonceCommitment(nonce: nonce, tokenData: token))
        #expect(base != UWBProximityVerificationPolicy.nonceCommitment(nonce: otherNonce, tokenData: token))
        #expect(base != UWBProximityVerificationPolicy.nonceCommitment(nonce: nonce, tokenData: Data("other-token".utf8)))
    }
}
