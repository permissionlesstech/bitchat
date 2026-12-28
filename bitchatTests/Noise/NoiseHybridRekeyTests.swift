//
// NoiseHybridRekeyTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CryptoKit
import Foundation
import os
import Testing
import BitFoundation
@testable import bitchat

/// Mutable test clock for the retired-key grace window.
private final class TestClock: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
    var now: Date { lock.withLock { $0 } }
    func advance(by interval: TimeInterval) {
        lock.withLock { $0 = $0.addingTimeInterval(interval) }
    }
}

struct NoiseHybridRekeyTests {
    private let clock = TestClock()

    private func makeEstablishedPair() throws -> (initiator: NoiseSession, responder: NoiseSession) {
        let aliceKey = Curve25519.KeyAgreement.PrivateKey()
        let bobKey = Curve25519.KeyAgreement.PrivateKey()
        let keychain = MockKeychain()
        let clock = self.clock

        let alice = NoiseSession(
            peerID: PeerID(publicKey: bobKey.publicKey.rawRepresentation),
            role: .initiator,
            keychain: keychain,
            localStaticKey: aliceKey,
            clock: { clock.now }
        )
        let bob = NoiseSession(
            peerID: PeerID(publicKey: aliceKey.publicKey.rawRepresentation),
            role: .responder,
            keychain: keychain,
            localStaticKey: bobKey,
            clock: { clock.now }
        )

        let msg1 = try alice.startHandshake()
        let msg2 = try #require(try bob.processHandshakeMessage(msg1))
        let msg3 = try #require(try alice.processHandshakeMessage(msg2))
        _ = try bob.processHandshakeMessage(msg3)
        return (alice, bob)
    }

    private func typed(_ type: NoisePayloadType, _ body: Data) -> Data {
        Data([type.rawValue]) + body
    }

    private func message(_ text: String) -> Data {
        typed(.privateMessage, Data(text.utf8))
    }

    /// The `switched` confirmation that answers a decrypted confirmation.
    private func switched(answering confirmPlaintext: Data) throws -> Data {
        let confirm = try #require(
            NoiseHybridRekeyConfirmPacket.decode(Data(confirmPlaintext.dropFirst()))
        )
        return typed(
            .hybridRekeyConfirm,
            NoiseHybridRekeyConfirmPacket(phase: .switched, rekeyID: confirm.rekeyID).encode()
        )
    }

    /// Steps 4 and 5: Bob answers Alice's `keysReady` with `switched`, which
    /// promotes Alice, and Alice answers with `switched` of her own.
    private func finishSwitch(
        _ alice: NoiseSession,
        _ bob: NoiseSession,
        confirmAtBob: Data
    ) throws {
        let bobSwitchedAtAlice = try alice.decrypt(try bob.encrypt(try switched(answering: confirmAtBob)))
        _ = try bob.decrypt(try alice.encrypt(try switched(answering: bobSwitchedAtAlice)))
    }

    /// Runs the full four-message upgrade and returns both sessions.
    @discardableResult
    private func upgrade(
        _ alice: NoiseSession,
        _ bob: NoiseSession,
        kem: NoiseHybridKEM = X25519TestKEM()
    ) throws -> (alice: NoiseSession, bob: NoiseSession) {
        let initPacket = try alice.beginHybridRekey(using: kem)
        let initCiphertext = try alice.encrypt(typed(.hybridRekeyInit, initPacket))
        let initPlaintext = try bob.decrypt(initCiphertext)
        #expect(initPlaintext.first == NoisePayloadType.hybridRekeyInit.rawValue)

        let responsePacket = try bob.respondToHybridRekey(Data(initPlaintext.dropFirst()), using: kem)
        let responseCiphertext = try bob.encrypt(typed(.hybridRekeyResponse, responsePacket))
        let responsePlaintext = try alice.decrypt(responseCiphertext)

        let aliceConfirm = try alice.completeHybridRekey(Data(responsePlaintext.dropFirst()))
        let confirmPlaintext = try bob.decrypt(aliceConfirm)
        #expect(confirmPlaintext.first == NoisePayloadType.hybridRekeyConfirm.rawValue)
        #expect(bob.hybridConfirmMatchesActiveRound(Data(confirmPlaintext.dropFirst())))

        try finishSwitch(alice, bob, confirmAtBob: confirmPlaintext)
        return (alice, bob)
    }

    // MARK: - Packets

    @Test func packetsRoundTripAndRejectMalformedInput() {
        let rekeyID = Data(repeating: 0x11, count: 16)
        let initPacket = NoiseHybridRekeyInitPacket(
            suite: 0x01,
            attempt: 0x01020304,
            rekeyID: rekeyID,
            publicKey: Data(repeating: 0xAB, count: 1216)
        )
        let encodedInit = initPacket.encode()
        #expect(encodedInit.count == NoiseHybridRekeyInitPacket.headerLength + 1216)
        #expect(NoiseHybridRekeyInitPacket.decode(encodedInit, expectedPublicKeySize: 1216) == initPacket)
        #expect(NoiseHybridRekeyInitPacket.decode(encodedInit + Data([0]), expectedPublicKeySize: 1216) == nil)
        #expect(NoiseHybridRekeyInitPacket.decode(encodedInit.dropLast(), expectedPublicKeySize: 1216) == nil)
        var wrongVersion = encodedInit
        wrongVersion[0] = 0x02
        #expect(NoiseHybridRekeyInitPacket.decode(wrongVersion, expectedPublicKeySize: 1216) == nil)
        // Decoding a non-zero-based slice must still read the right fields.
        let sliced = (Data([0xFF]) + encodedInit).dropFirst()
        #expect(NoiseHybridRekeyInitPacket.decode(sliced, expectedPublicKeySize: 1216) == initPacket)

        let response = NoiseHybridRekeyResponsePacket(
            suite: 0x01,
            rekeyID: rekeyID,
            ciphertext: Data(repeating: 0xCD, count: 1120)
        )
        #expect(NoiseHybridRekeyResponsePacket.decode(response.encode(), expectedCiphertextSize: 1120) == response)
        #expect(NoiseHybridRekeyResponsePacket.decode(response.encode(), expectedCiphertextSize: 1119) == nil)

        let confirm = NoiseHybridRekeyConfirmPacket(phase: .switched, rekeyID: rekeyID)
        #expect(NoiseHybridRekeyConfirmPacket.decode(confirm.encode()) == confirm)
        #expect(NoiseHybridRekeyConfirmPacket.decode(confirm.encode() + Data([0])) == nil)
        var unknownPhase = confirm.encode()
        unknownPhase[1] = 0x07
        #expect(NoiseHybridRekeyConfirmPacket.decode(unknownPhase) == nil)
    }

    // MARK: - State machine

    @Test func fullUpgradeSwitchesBothDirectionsAndKeepsTrafficFlowing() throws {
        let (alice, bob) = try makeEstablishedPair()
        #expect(alice.hybridRekeyStatus() == .classical)
        #expect(bob.hybridRekeyStatus() == .classical)

        try upgrade(alice, bob)

        #expect(alice.hybridRekeyStatus() == .hybrid)
        #expect(bob.hybridRekeyStatus() == .hybrid)
        for index in 0..<5 {
            #expect(try bob.decrypt(alice.encrypt(message("a\(index)"))) == message("a\(index)"))
            #expect(try alice.decrypt(bob.encrypt(message("b\(index)"))) == message("b\(index)"))
        }
    }

    @Test(.enabled(if: XWingNoiseHybridKEM.isSupported, "needs CryptoKit X-Wing (iOS / macOS 26+)"))
    func realXWingUpgradeCompletes() throws {
        let kem = try #require(XWingNoiseHybridKEM.makeIfSupported())
        #expect(kem.publicKeySize == 1216)
        #expect(kem.ciphertextSize == 1120)
        let keyPair = try kem.generateKeyPair()
        #expect(keyPair.publicKey.count == 1216)
        let encapsulation = try kem.encapsulate(to: keyPair.publicKey)
        #expect(encapsulation.ciphertext.count == 1120)
        let recovered = try keyPair.decapsulate(encapsulation.ciphertext)
        #expect(recovered == encapsulation.sharedSecret)

        let (alice, bob) = try makeEstablishedPair()
        try upgrade(alice, bob, kem: kem)
        #expect(alice.hybridRekeyStatus() == .hybrid)
        #expect(bob.hybridRekeyStatus() == .hybrid)
        #expect(try bob.decrypt(alice.encrypt(message("pq"))) == message("pq"))
    }

    @Test func ordinaryTrafficStaysOnOldKeysUntilResponderAnswers() throws {
        let kem = X25519TestKEM()
        let (alice, bob) = try makeEstablishedPair()

        let initPacket = try alice.beginHybridRekey(using: kem)
        let responsePacket = try bob.respondToHybridRekey(
            Data(try bob.decrypt(alice.encrypt(typed(.hybridRekeyInit, initPacket))).dropFirst()),
            using: kem
        )
        // Bob's own traffic stays on old keys until Alice proves the new ones.
        let bobOldKeyMessage = try bob.encrypt(message("bob-before"))
        let responseCiphertext = try bob.encrypt(typed(.hybridRekeyResponse, responsePacket))
        let aliceConfirm = try alice.completeHybridRekey(
            Data(try alice.decrypt(responseCiphertext).dropFirst())
        )
        #expect(alice.hybridRekeyStatus() == .upgrading)

        // Alice's ordinary messages keep using the old keys meanwhile.
        let aliceOldKeyMessage = try alice.encrypt(message("alice-before"))
        #expect(try bob.decrypt(aliceOldKeyMessage) == message("alice-before"))

        // Bob promotes on the confirmation; reordered old-key traffic from
        // Alice still opens through the retired keys.
        let lateAliceMessage = try alice.encrypt(message("alice-late"))
        let confirmPlaintext = try bob.decrypt(aliceConfirm)
        #expect(try bob.decrypt(lateAliceMessage) == message("alice-late"))
        // Bob switched, but Alice may still be sending on the old keys.
        #expect(bob.hybridRekeyStatus() == .upgrading)

        // Alice promotes on Bob's `switched` answer, and Bob's reordered
        // old-key message still opens through Alice's retired keys.
        let bobSwitchedAtAlice = try alice.decrypt(try bob.encrypt(try switched(answering: confirmPlaintext)))
        #expect(alice.hybridRekeyStatus() == .hybrid)
        #expect(try alice.decrypt(bobOldKeyMessage) == message("bob-before"))

        // Alice's own `switched` proves her side, so Bob reports hybrid too.
        _ = try bob.decrypt(try alice.encrypt(try switched(answering: bobSwitchedAtAlice)))
        #expect(bob.hybridRekeyStatus() == .hybrid)
    }

    @Test func divergedKeyAgreementNeverLosesMessages() throws {
        var aliceKEM = X25519TestKEM()
        aliceKEM.corruptDecapsulation = true
        let bobKEM = X25519TestKEM()
        let (alice, bob) = try makeEstablishedPair()

        let initPacket = try alice.beginHybridRekey(using: aliceKEM)
        let responsePacket = try bob.respondToHybridRekey(
            Data(try bob.decrypt(alice.encrypt(typed(.hybridRekeyInit, initPacket))).dropFirst()),
            using: bobKEM
        )
        let aliceConfirm = try alice.completeHybridRekey(
            Data(try alice.decrypt(bob.encrypt(typed(.hybridRekeyResponse, responsePacket))).dropFirst())
        )

        // The confirmation was sealed with keys Bob does not hold.
        #expect(throws: (any Error).self) { try bob.decrypt(aliceConfirm) }
        let retransmit = try #require(try alice.retransmitHybridConfirm())
        #expect(throws: (any Error).self) { try bob.decrypt(retransmit) }

        // Neither side switched, so ordinary traffic still works both ways.
        #expect(bob.hybridRekeyStatus() == .upgrading)
        #expect(alice.hybridRekeyStatus() == .upgrading)
        for index in 0..<3 {
            #expect(try bob.decrypt(alice.encrypt(message("a\(index)"))) == message("a\(index)"))
            #expect(try alice.decrypt(bob.encrypt(message("b\(index)"))) == message("b\(index)"))
        }
    }

    @Test func retiredKeysExpireOnlyAfterPeerUsesNewKeys() throws {
        let kem = X25519TestKEM()
        let (alice, bob) = try makeEstablishedPair()

        let initPacket = try alice.beginHybridRekey(using: kem)
        let responsePacket = try bob.respondToHybridRekey(
            Data(try bob.decrypt(alice.encrypt(typed(.hybridRekeyInit, initPacket))).dropFirst()),
            using: kem
        )
        let aliceConfirm = try alice.completeHybridRekey(
            Data(try alice.decrypt(bob.encrypt(typed(.hybridRekeyResponse, responsePacket))).dropFirst())
        )
        let straggler1 = try alice.encrypt(message("straggler-1"))
        let straggler2 = try alice.encrypt(message("straggler-2"))
        let confirmPlaintext = try bob.decrypt(aliceConfirm)

        // No new-key ordinary traffic from Alice yet: no deadline, so even a
        // long delay keeps her old-key messages readable.
        clock.advance(by: NoiseSecurityConstants.hybridRekeyRetiredReceiveGrace * 3)
        #expect(try bob.decrypt(straggler1) == message("straggler-1"))

        // Alice switches and sends ordinary traffic; the grace window starts.
        _ = try alice.decrypt(try bob.encrypt(try switched(answering: confirmPlaintext)))
        #expect(try bob.decrypt(alice.encrypt(message("new-key"))) == message("new-key"))
        clock.advance(by: NoiseSecurityConstants.hybridRekeyRetiredReceiveGrace + 1)
        #expect(throws: (any Error).self) { try bob.decrypt(straggler2) }
        #expect(try bob.decrypt(alice.encrypt(message("after"))) == message("after"))
    }

    @Test func reorderedRetryInitIsIgnoredAndUpgradeConverges() throws {
        let kem = X25519TestKEM()
        let (alice, bob) = try makeEstablishedPair()

        let firstInit = try alice.encrypt(typed(.hybridRekeyInit, try alice.beginHybridRekey(using: kem)))
        let retryInit = try alice.encrypt(typed(.hybridRekeyInit, try alice.beginHybridRekey(using: kem)))

        // The retry overtakes the first attempt on the mesh.
        let retryResponse = try bob.respondToHybridRekey(Data(try bob.decrypt(retryInit).dropFirst()), using: kem)
        #expect(throws: NoiseHybridRekeyError.staleAttempt) {
            try bob.respondToHybridRekey(Data(try bob.decrypt(firstInit).dropFirst()), using: kem)
        }

        let aliceConfirm = try alice.completeHybridRekey(
            Data(try alice.decrypt(bob.encrypt(typed(.hybridRekeyResponse, retryResponse))).dropFirst())
        )
        try finishSwitch(alice, bob, confirmAtBob: try bob.decrypt(aliceConfirm))
        #expect(alice.hybridRekeyStatus() == .hybrid)
        #expect(bob.hybridRekeyStatus() == .hybrid)
    }

    @Test func responseToSupersededAttemptIsRejected() throws {
        let kem = X25519TestKEM()
        let (alice, bob) = try makeEstablishedPair()

        let firstInit = try alice.encrypt(typed(.hybridRekeyInit, try alice.beginHybridRekey(using: kem)))
        let firstResponse = try bob.respondToHybridRekey(Data(try bob.decrypt(firstInit).dropFirst()), using: kem)
        // Alice retries before the first response arrives.
        let retryInit = try alice.encrypt(typed(.hybridRekeyInit, try alice.beginHybridRekey(using: kem)))
        let retryResponse = try bob.respondToHybridRekey(Data(try bob.decrypt(retryInit).dropFirst()), using: kem)

        let lateFirst = try alice.decrypt(bob.encrypt(typed(.hybridRekeyResponse, firstResponse)))
        #expect(throws: NoiseHybridRekeyError.unexpectedRekeyID) {
            try alice.completeHybridRekey(Data(lateFirst.dropFirst()))
        }

        let aliceConfirm = try alice.completeHybridRekey(
            Data(try alice.decrypt(bob.encrypt(typed(.hybridRekeyResponse, retryResponse))).dropFirst())
        )
        try finishSwitch(alice, bob, confirmAtBob: try bob.decrypt(aliceConfirm))
        #expect(alice.hybridRekeyStatus() == .hybrid)
        #expect(bob.hybridRekeyStatus() == .hybrid)
    }

    @Test func rolesAreEnforced() throws {
        let kem = X25519TestKEM()
        let (alice, bob) = try makeEstablishedPair()
        #expect(throws: NoiseHybridRekeyError.wrongRole) { try bob.beginHybridRekey(using: kem) }

        let initPacket = try alice.beginHybridRekey(using: kem)
        #expect(throws: NoiseHybridRekeyError.wrongRole) {
            try alice.respondToHybridRekey(initPacket, using: kem)
        }
        let response = try bob.respondToHybridRekey(initPacket, using: kem)
        #expect(throws: NoiseHybridRekeyError.wrongRole) { try bob.completeHybridRekey(response) }
    }

    @Test func unknownSuiteIsRejected() throws {
        let (alice, bob) = try makeEstablishedPair()
        var otherSuite = X25519TestKEM()
        otherSuite.suite = 0x55
        let initPacket = try alice.beginHybridRekey(using: otherSuite)
        #expect(throws: NoiseHybridRekeyError.unsupportedSuite) {
            try bob.respondToHybridRekey(initPacket, using: X25519TestKEM())
        }
    }

    @Test func upgradeBlocksWhileInFlightAndRunsOncePerSession() throws {
        let kem = X25519TestKEM()
        let (alice, bob) = try makeEstablishedPair()

        let initPacket = try alice.beginHybridRekey(using: kem)
        let response = try bob.respondToHybridRekey(
            Data(try bob.decrypt(alice.encrypt(typed(.hybridRekeyInit, initPacket))).dropFirst()),
            using: kem
        )
        let aliceConfirm = try alice.completeHybridRekey(
            Data(try alice.decrypt(bob.encrypt(typed(.hybridRekeyResponse, response))).dropFirst())
        )
        #expect(throws: NoiseHybridRekeyError.transitionInProgress) {
            try alice.beginHybridRekey(using: kem)
        }
        try finishSwitch(alice, bob, confirmAtBob: try bob.decrypt(aliceConfirm))

        // The root is gone, so a second round is refused on both sides; the
        // next Noise handshake starts a fresh session that upgrades again.
        #expect(throws: NoiseHybridRekeyError.alreadyUpgraded) {
            try alice.beginHybridRekey(using: kem)
        }
        #expect(throws: NoiseHybridRekeyError.alreadyUpgraded) {
            try bob.respondToHybridRekey(initPacket, using: kem)
        }
        #expect(try bob.decrypt(alice.encrypt(message("after"))) == message("after"))
    }

    @Test func expiredSessionRefusesEveryUpgradeStep() throws {
        let kem = X25519TestKEM()
        let (alice, bob) = try makeEstablishedPair()
        let expired = Date().addingTimeInterval(-NoiseSecurityConstants.sessionTimeout - 60)

        let initPacket = try alice.beginHybridRekey(using: kem)
        let response = try bob.respondToHybridRekey(initPacket, using: kem)
        alice.setSessionStartTimeForTesting(expired)
        #expect(throws: NoiseHybridRekeyError.sessionExpired) {
            try alice.completeHybridRekey(response)
        }
        #expect(throws: NoiseHybridRekeyError.sessionExpired) {
            try alice.beginHybridRekey(using: kem)
        }
        bob.setSessionStartTimeForTesting(expired)
        #expect(throws: NoiseHybridRekeyError.sessionExpired) {
            try bob.respondToHybridRekey(initPacket, using: kem)
        }
    }

    @Test func confirmRetransmissionStopsAfterPromotion() throws {
        let kem = X25519TestKEM()
        let (alice, bob) = try makeEstablishedPair()

        let initPacket = try alice.beginHybridRekey(using: kem)
        let response = try bob.respondToHybridRekey(
            Data(try bob.decrypt(alice.encrypt(typed(.hybridRekeyInit, initPacket))).dropFirst()),
            using: kem
        )
        // The first confirmation is lost; the retransmission still works.
        _ = try alice.completeHybridRekey(
            Data(try alice.decrypt(bob.encrypt(typed(.hybridRekeyResponse, response))).dropFirst())
        )
        let retransmit = try #require(try alice.retransmitHybridConfirm())
        let confirmPlaintext = try bob.decrypt(retransmit)
        #expect(bob.hybridConfirmMatchesActiveRound(Data(confirmPlaintext.dropFirst())))

        try finishSwitch(alice, bob, confirmAtBob: confirmPlaintext)
        #expect(try alice.retransmitHybridConfirm() == nil)
    }

    @Test func resetClearsHybridStateSoTheNextSessionUpgradesAgain() throws {
        let (alice, bob) = try makeEstablishedPair()
        try upgrade(alice, bob)
        alice.reset()
        bob.reset()
        #expect(alice.hybridRekeyStatus() == .classical)
        #expect(bob.hybridRekeyStatus() == .classical)

        // Re-handshake the same objects: stale attempt counters or switched
        // flags would make this second upgrade fail.
        let msg1 = try alice.startHandshake()
        let msg2 = try #require(try bob.processHandshakeMessage(msg1))
        let msg3 = try #require(try alice.processHandshakeMessage(msg2))
        _ = try bob.processHandshakeMessage(msg3)
        #expect(alice.hybridRekeyStatus() == .classical)
        try upgrade(alice, bob)
        #expect(alice.hybridRekeyStatus() == .hybrid)
        #expect(bob.hybridRekeyStatus() == .hybrid)
    }

    @Test func controlEncryptionAcceptsOnlyUpgradePayloads() {
        let service = NoiseEncryptionService(keychain: MockKeychain())
        let peerID = PeerID(str: "0011223344556677")
        // An ordinary payload is refused before any session lookup.
        #expect(throws: NoiseHybridRekeyError.malformedPacket) {
            try service.encryptHybridRekeyControl(
                Data([NoisePayloadType.privateMessage.rawValue, 0x01]),
                for: peerID,
                sessionGeneration: UUID()
            )
        }
        // A control payload passes the type guard and only then fails on the
        // missing session.
        #expect(throws: NoiseEncryptionError.sessionNotEstablished) {
            try service.encryptHybridRekeyControl(
                Data([NoisePayloadType.hybridRekeyConfirm.rawValue, 0x01]),
                for: peerID,
                sessionGeneration: UUID()
            )
        }
    }

    @Test func rekeyIsUnavailableBeforeHandshake() {
        let session = NoiseSession(
            peerID: PeerID(str: "0011223344556677"),
            role: .initiator,
            keychain: MockKeychain(),
            localStaticKey: Curve25519.KeyAgreement.PrivateKey()
        )
        #expect(throws: NoiseHybridRekeyError.notEstablished) {
            try session.beginHybridRekey(using: X25519TestKEM())
        }
    }

    @Test func lateOldKeyTrafficKeepsRetiredKeysAlive() throws {
        let kem = X25519TestKEM()
        let (alice, bob) = try makeEstablishedPair()

        let initPacket = try alice.beginHybridRekey(using: kem)
        let response = try bob.respondToHybridRekey(
            Data(try bob.decrypt(alice.encrypt(typed(.hybridRekeyInit, initPacket))).dropFirst()),
            using: kem
        )
        let aliceConfirm = try alice.completeHybridRekey(
            Data(try alice.decrypt(bob.encrypt(typed(.hybridRekeyResponse, response))).dropFirst())
        )
        // Two large files sealed under the old keys are still fragmenting.
        let firstFile = try alice.encrypt(message("file-1"))
        let secondFile = try alice.encrypt(message("file-2"))
        try finishSwitch(alice, bob, confirmAtBob: try bob.decrypt(aliceConfirm))

        let grace = NoiseSecurityConstants.hybridRekeyRetiredReceiveGrace
        clock.advance(by: grace - 10)
        #expect(try bob.decrypt(firstFile) == message("file-1"))
        // The first file's arrival extended the window for the second.
        clock.advance(by: grace - 10)
        #expect(try bob.decrypt(secondFile) == message("file-2"))
    }

    @Test func abandonedAttemptReadsClassicalAndCanRestart() throws {
        let kem = X25519TestKEM()
        let (alice, bob) = try makeEstablishedPair()

        _ = try alice.beginHybridRekey(using: kem)
        #expect(alice.hybridRekeyStatus() == .upgrading)
        alice.abandonHybridRekeyAttempt()
        #expect(alice.hybridRekeyStatus() == .classical)

        try upgrade(alice, bob, kem: kem)
        #expect(alice.hybridRekeyStatus() == .hybrid)
        #expect(bob.hybridRekeyStatus() == .hybrid)
    }
}
