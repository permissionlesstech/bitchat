//
// NoiseHandshakeInterferenceTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

/// Handshake packets carry no authentication until message 3 proves the
/// sender's static key, so any mesh participant can send bytes that claim to
/// come from a peer. These tests hold that such bytes can neither end a
/// handshake that is in flight nor leave two peers on different keys.
@Suite("Noise handshake interference")
struct NoiseHandshakeInterferenceTests {

    @Test("Unreadable handshake bytes do not end a responder that waits for message three")
    func unreadableBytesDoNotEndAResponderWaitingForMessageThree() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let aliceID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobID = PeerID(publicKey: bob.getStaticPublicKeyData())
        try establish(initiator: bob, bobID, responder: alice, aliceID)
        let inFlight = try bob.encrypt(Data("sent before the re-handshake".utf8), for: aliceID)

        let message1 = try bob.initiateReconnectHandshake(with: aliceID).payload
        let message2 = try #require(
            try alice.processHandshakeMessage(from: bobID, message: message1)
        )

        // Bytes that claim to come from Bob reach Alice before his message 3,
        // in the sizes of message 3, of message 2, and of neither.
        for size in [64, 96, 33] {
            _ = try? alice.processHandshakeMessage(
                from: bobID,
                message: Data(repeating: 0x42, count: size)
            )
        }

        // Alice still waits for Bob, and still reads what he sent on the
        // keys they shared before.
        #expect(alice.isAwaitingResponderHandshakeCompletion(with: bobID))
        #expect(
            (try? alice.decrypt(inFlight, from: bobID))
                == Data("sent before the re-handshake".utf8)
        )

        let message3 = try #require(
            try bob.processHandshakeMessage(from: aliceID, message: message2)
        )
        _ = try? alice.processHandshakeMessage(from: bobID, message: message3)

        try expectSharedKeys(alice, aliceID, bob, bobID)
    }

    @Test("Unreadable handshake bytes do not end an initiator that waits for message two")
    func unreadableBytesDoNotEndAnInitiatorWaitingForMessageTwo() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let aliceID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobID = PeerID(publicKey: bob.getStaticPublicKeyData())
        try establish(initiator: bob, bobID, responder: alice, aliceID)

        let message1 = try bob.initiateReconnectHandshake(with: aliceID).payload
        let message2 = try #require(
            try alice.processHandshakeMessage(from: bobID, message: message1)
        )

        // A well-formed ephemeral key takes a forged message 2 as far as the
        // first authenticated field, after the initiator has already mixed
        // the key into its transcript.
        let wellFormedEphemeral =
            Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        for forged in [
            wellFormedEphemeral + Data(repeating: 0x42, count: 64),
            Data(repeating: 0x42, count: 64)
        ] {
            _ = try? bob.processHandshakeMessage(from: aliceID, message: forged)
        }

        let message3 = try #require(
            try? bob.processHandshakeMessage(from: aliceID, message: message2)
        )
        #expect(bob.hasEstablishedSession(with: aliceID))
        _ = try? alice.processHandshakeMessage(from: bobID, message: message3)

        try expectSharedKeys(alice, aliceID, bob, bobID)
    }

    /// How an attempt that claims to come from Bob ends at Alice, who holds
    /// an established session with him and has answered his genuine
    /// re-handshake.
    enum FailedAttempt: CaseIterable, CustomTestStringConvertible {
        /// A message 1 whose ephemeral key is rejected.
        case rejectedMessageOneAfterAnAnswer
        /// A complete handshake by someone who cannot prove Bob's key.
        case anotherStaticKeyAfterAnAnswer

        var testDescription: String {
            switch self {
            case .rejectedMessageOneAfterAnAnswer: "a rejected message one after an answer"
            case .anotherStaticKeyAfterAnAnswer: "another static key after an answer"
            }
        }
    }

    @Test(
        "A rollback starts the handshake that brings the peers back together",
        arguments: FailedAttempt.allCases
    )
    func aRollbackStartsTheHandshakeThatBringsThePeersBackTogether(
        after failedAttempt: FailedAttempt
    ) async throws {
        // Bob holds the higher ID, so the grace period after a handshake he
        // completes does not defer the one that Alice starts below.
        let pair = orderedServices()
        let alice = pair.lower, aliceID = pair.lowerPeerID
        let bob = pair.higher, bobID = pair.higherPeerID
        try establish(initiator: bob, bobID, responder: alice, aliceID)

        let recovery = CallbackRecorder<NoiseHandshakeRecoveryRequest>()
        alice.onHandshakeRecoveryRequired = recovery.record(_:)

        let message1 = try bob.initiateReconnectHandshake(with: aliceID).payload
        let genuineMessage2 = try #require(
            try alice.processHandshakeMessage(from: bobID, message: message1)
        )

        // An initiation in Bob's name first replaces the responder that
        // wrote the genuine answer, and then fails.
        switch failedAttempt {
        case .rejectedMessageOneAfterAnAnswer:
            _ = try? alice.processHandshakeMessage(
                from: bobID,
                message: Data(count: NoiseSecurityConstants.xxInitialMessageSize)
            )
        case .anotherStaticKeyAfterAnAnswer:
            let mallory = makeNoiseService()
            let forged1 = try mallory.initiateHandshake(with: aliceID)
            let forged2 = try #require(
                try alice.processHandshakeMessage(from: bobID, message: forged1)
            )
            let forged3 = try #require(
                try mallory.processHandshakeMessage(from: aliceID, message: forged2)
            )
            _ = try? alice.processHandshakeMessage(from: bobID, message: forged3)
        }

        // Bob finishes on the answer he was sent, so he holds new keys.
        // His message 3 no longer finds the responder that wrote it.
        let message3 = try #require(
            try bob.processHandshakeMessage(from: aliceID, message: genuineMessage2)
        )
        _ = try? alice.processHandshakeMessage(from: bobID, message: message3)

        // Alice is back on her old keys and now turns Bob's initiations
        // away for the rollback cooldown, so the rollback owns the retry. A
        // request is recorded before its callback is dispatched, so its
        // absence shows at once.
        try #require(alice._test_hasPendingHandshakeRecovery(for: bobID))
        let requested = await TestHelpers.waitUntil(
            { recovery.values.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(requested)

        let request = try #require(recovery.values.first)
        let preparation = try #require(try alice.prepareHandshakeRecovery(request))
        guard case .ordinary(let initiation) = preparation else {
            Issue.record("Expected the rollback to start its own handshake")
            return
        }
        let retry1 = try #require(
            alice.claimHandshakeInitiation(initiation, for: bobID)
        )
        let retry2 = try #require(
            try bob.processHandshakeMessage(from: aliceID, message: retry1)
        )
        let retry3 = try #require(
            try alice.processHandshakeMessage(from: bobID, message: retry2)
        )
        #expect(try bob.processHandshakeMessage(from: aliceID, message: retry3) == nil)

        try expectSharedKeys(alice, aliceID, bob, bobID)
    }

    @Test("A handshake that fails identity proof with no earlier answer rolls back without a retry")
    func aLoneIdentityMismatchRollsBackWithoutARetry() throws {
        let alice = makeNoiseService()
        let bob = makeNoiseService()
        let mallory = makeNoiseService()
        let aliceID = PeerID(publicKey: alice.getStaticPublicKeyData())
        let bobID = PeerID(publicKey: bob.getStaticPublicKeyData())
        try establish(initiator: bob, bobID, responder: alice, aliceID)

        let forged1 = try mallory.initiateHandshake(with: aliceID)
        let forged2 = try #require(
            try alice.processHandshakeMessage(from: bobID, message: forged1)
        )
        let forged3 = try #require(
            try mallory.processHandshakeMessage(from: aliceID, message: forged2)
        )
        #expect(throws: NoiseSessionError.peerIdentityMismatch) {
            try alice.processHandshakeMessage(from: bobID, message: forged3)
        }

        // Only the forger saw the answer, so Bob still holds the keys that
        // Alice rolled back to, and nothing is left to converge.
        #expect(!alice._test_hasPendingHandshakeRecovery(for: bobID))
        try expectSharedKeys(alice, aliceID, bob, bobID)
    }

    @Test("A rejected message one at both peers changes neither their session nor a later handshake")
    func aRejectedMessageOneAtBothPeersChangesNothing() throws {
        // Bob holds the higher ID, so the grace period after his completed
        // handshake does not defer the message 1 in Alice's name.
        let pair = orderedServices()
        let alice = pair.lower, aliceID = pair.lowerPeerID
        let bob = pair.higher, bobID = pair.higherPeerID
        try establish(initiator: bob, bobID, responder: alice, aliceID)

        let rejected = Data(count: NoiseSecurityConstants.xxInitialMessageSize)
        #expect(throws: (any Error).self) {
            try alice.processHandshakeMessage(from: bobID, message: rejected)
        }
        #expect(throws: (any Error).self) {
            try bob.processHandshakeMessage(from: aliceID, message: rejected)
        }

        // Nobody was answered, so both peers keep the keys they share and
        // start no handshake that would replace them.
        #expect(!alice._test_hasPendingHandshakeRecovery(for: bobID))
        #expect(!bob._test_hasPendingHandshakeRecovery(for: aliceID))
        try expectSharedKeys(alice, aliceID, bob, bobID)

        // Bob then really loses his session, and Alice answers him at once.
        bob.clearSession(for: aliceID)
        try establish(initiator: bob, bobID, responder: alice, aliceID)
        try expectSharedKeys(alice, aliceID, bob, bobID)
    }

    @Test("A rejected message one does not release queued messages while a recovery is pending")
    func aRejectedMessageOneKeepsAPendingRecovery() async throws {
        // Alice completes as the initiator and holds the lower ID, so she
        // defers a crossed message 1 and owes Bob a handshake of her own.
        let pair = orderedServices()
        let alice = pair.lower, aliceID = pair.lowerPeerID
        let bob = pair.higher, bobID = pair.higherPeerID
        try establish(initiator: alice, aliceID, responder: bob, bobID)
        let crossed = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        #expect(try alice.processHandshakeMessage(from: bobID, message: crossed) == nil)
        alice._test_fireSuppressedInitiationRecovery(for: bobID)
        try #require(alice._test_hasPendingHandshakeRecovery(for: bobID))

        let restores = CallbackRecorder<NoiseSessionRestoreReason>()
        alice.onSessionRestoredWithGeneration = { _, _, reason in
            restores.record(reason)
        }
        #expect(throws: (any Error).self) {
            try alice.processHandshakeMessage(
                from: bobID,
                message: Data(count: NoiseSecurityConstants.xxInitialMessageSize)
            )
        }

        // The pending handshake still replaces the restored keys, so the
        // restore does not let queued messages out under them.
        let restored = await TestHelpers.waitUntil(
            { restores.values.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(restored)
        #expect(restores.values == [.pendingConvergence])
        #expect(alice._test_hasPendingHandshakeRecovery(for: bobID))
    }

    /// What makes Alice start a handshake of her own while she holds an
    /// established session with Bob. Nothing in any of them is authenticated.
    enum HandshakeCause: CaseIterable, CustomTestStringConvertible {
        /// A message 1 that Alice answers, and then one that she rejects.
        case aRejectedMessageOneAfterAnAnswer
        /// A message 1 that Alice answers and that nobody completes.
        case anAnswerThatNobodyCompletes
        /// A message 1 that Alice defers, because she has just completed a
        /// handshake as the initiator.
        case aDeferredMessageOne

        var testDescription: String {
            switch self {
            case .aRejectedMessageOneAfterAnAnswer: "a rejected message one after an answer"
            case .anAnswerThatNobodyCompletes: "an answer that nobody completes"
            case .aDeferredMessageOne: "a deferred message one"
            }
        }
    }

    @Test(
        "A handshake that the peer does not answer leaves the session they share in use",
        arguments: HandshakeCause.allCases
    )
    func aHandshakeThePeerDoesNotAnswerKeepsTheSharedSession(
        startedBy cause: HandshakeCause
    ) async throws {
        let pair = orderedServices()
        let alice = pair.lower, aliceID = pair.lowerPeerID
        let bob = pair.higher, bobID = pair.higherPeerID
        if cause == .aDeferredMessageOne {
            // Alice holds the lower ID and completes as the initiator, so
            // the grace period after it defers a message 1 in Bob's name.
            try establish(initiator: alice, aliceID, responder: bob, bobID)
        } else {
            // Bob completes as the initiator and holds the higher ID, so
            // neither of them defers a message 1 to a grace period.
            try establish(initiator: bob, bobID, responder: alice, aliceID)
        }

        // A handshake in Alice's name that cannot prove her key puts Bob
        // into his rollback cooldown. He keeps the session, and until the
        // cooldown ends he answers no message 1 that claims to be hers.
        let mallory = makeNoiseService()
        let forged1 = try mallory.initiateHandshake(with: bobID)
        let forged2 = try #require(
            try bob.processHandshakeMessage(from: aliceID, message: forged1)
        )
        let forged3 = try #require(
            try mallory.processHandshakeMessage(from: bobID, message: forged2)
        )
        #expect(throws: NoiseSessionError.peerIdentityMismatch) {
            try bob.processHandshakeMessage(from: aliceID, message: forged3)
        }

        let recovery = CallbackRecorder<NoiseHandshakeRecoveryRequest>()
        alice.onHandshakeRecoveryRequired = recovery.record(_:)
        let wellFormedMessage1 =
            Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        switch cause {
        case .aRejectedMessageOneAfterAnAnswer, .anAnswerThatNobodyCompletes:
            let answer = try #require(
                try alice.processHandshakeMessage(from: bobID, message: wellFormedMessage1)
            )
            // Bob started no handshake, so the answer means nothing to him.
            #expect(try bob.processHandshakeMessage(from: aliceID, message: answer) == nil)
            if cause == .aRejectedMessageOneAfterAnAnswer {
                #expect(throws: (any Error).self) {
                    try alice.processHandshakeMessage(
                        from: bobID,
                        message: Data(count: NoiseSecurityConstants.xxInitialMessageSize)
                    )
                }
            } else {
                #expect(alice._test_fireOrdinaryResponderTimeout(for: bobID))
            }
        case .aDeferredMessageOne:
            #expect(
                try alice.processHandshakeMessage(from: bobID, message: wellFormedMessage1) == nil
            )
            alice._test_fireSuppressedInitiationRecovery(for: bobID)
        }

        // Alice now owes Bob a handshake of her own. A request is recorded
        // before its callback is dispatched, so its absence shows at once.
        try #require(alice._test_hasPendingHandshakeRecovery(for: bobID))
        let requested = await TestHelpers.waitUntil(
            { recovery.values.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(requested)
        let request = try #require(recovery.values.first)
        let preparation = try #require(try alice.prepareHandshakeRecovery(request))
        guard case .ordinary(let initiation) = preparation else {
            Issue.record("Expected Alice to start her own handshake")
            return
        }
        let message1 = try #require(
            alice.claimHandshakeInitiation(initiation, for: bobID)
        )
        #expect(try bob.processHandshakeMessage(from: aliceID, message: message1) == nil)

        // Bob still holds the keys he shared with Alice, and she reads what
        // he sends on them while her handshake waits for him.
        let sentMeanwhile = try bob.encrypt(Data("while the handshake waits".utf8), for: aliceID)
        #expect(
            (try? alice.decrypt(sentMeanwhile, from: bobID))
                == Data("while the handshake waits".utf8)
        )

        // The handshake runs into its deadline without an answer. Nothing
        // has replaced the session, so both of them go on using it.
        #expect(alice._test_fireOrdinaryInitiatorTimeout(for: bobID))
        try expectSharedKeys(alice, aliceID, bob, bobID)
    }

    @Test("A handshake that got no answer is tried again until the peers share keys")
    func aHandshakeThatGotNoAnswerIsTriedAgain() async throws {
        // Bob holds the higher ID, so the grace period after a handshake he
        // completes does not defer the ones that Alice starts below.
        let pair = orderedServices()
        let alice = pair.lower, aliceID = pair.lowerPeerID
        let bob = pair.higher, bobID = pair.higherPeerID
        try establish(initiator: bob, bobID, responder: alice, aliceID)

        let recovery = CallbackRecorder<NoiseHandshakeRecoveryRequest>()
        alice.onHandshakeRecoveryRequired = recovery.record(_:)

        // Bob really re-handshakes and finishes on Alice's answer, so he
        // holds new keys. A rejected message 1 in his name has replaced the
        // responder that wrote the answer, and his message 3 finds nothing.
        let message1 = try bob.initiateReconnectHandshake(with: aliceID).payload
        let message2 = try #require(
            try alice.processHandshakeMessage(from: bobID, message: message1)
        )
        _ = try? alice.processHandshakeMessage(
            from: bobID,
            message: Data(count: NoiseSecurityConstants.xxInitialMessageSize)
        )
        let message3 = try #require(
            try bob.processHandshakeMessage(from: aliceID, message: message2)
        )
        _ = try? alice.processHandshakeMessage(from: bobID, message: message3)

        // The handshake that Alice starts is lost on the way to Bob.
        let firstRequested = await TestHelpers.waitUntil(
            { recovery.values.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        try #require(firstRequested)
        let firstRequest = try #require(recovery.values.last)
        _ = try startHandshake(alice, with: bobID, for: firstRequest)
        #expect(alice._test_fireOrdinaryInitiatorTimeout(for: bobID))

        // Alice is back on the session she kept, which Bob no longer holds.
        // She still owes the handshake, and it waits out the cooldown that
        // may have made Bob ignore the first one.
        #expect(alice.hasEstablishedSession(with: bobID))
        #expect(alice._test_fireDelayedHandshakeRecovery(for: bobID))
        let secondRequested = await TestHelpers.waitUntil(
            { recovery.values.count == 2 },
            timeout: TestConstants.settleTimeout
        )
        try #require(secondRequested)

        let secondRequest = try #require(recovery.values.last)
        let retry1 = try startHandshake(alice, with: bobID, for: secondRequest)
        let retry2 = try #require(
            try bob.processHandshakeMessage(from: aliceID, message: retry1)
        )
        let retry3 = try #require(
            try alice.processHandshakeMessage(from: bobID, message: retry2)
        )
        #expect(try bob.processHandshakeMessage(from: aliceID, message: retry3) == nil)

        try expectSharedKeys(alice, aliceID, bob, bobID)
        #expect(!alice._test_hasPendingHandshakeRecovery(for: bobID))
    }

    /// The same interference at the real engine. Two nodes re-handshake
    /// while a third link delivers bytes in the name of one of them, as a
    /// relay several hops from the sender would.
    @Test("A re-handshake across the mesh survives handshake bytes forged in its sender's name")
    func aReHandshakeAcrossTheMeshSurvivesForgedHandshakeBytes() throws {
        let injector = FrameInjector()
        let mesh = SimulatedMesh(packetTransform: { packet in
            injector.beforeDelivery?(packet)
            return packet
        })
        let first = mesh.addNode(nickname: "alice")
        let second = mesh.addNode(nickname: "bob")
        _ = mesh.addNode(nickname: "mallory")
        mesh.connect(0, 1)
        // The node with the lower ID re-handshakes. The other one never
        // defers its message 1 to a completion grace period, whichever of
        // them started the first handshake.
        let rekeyerIndex = first.service.myPeerID < second.service.myPeerID ? 0 : 1
        let waiterIndex = 1 - rekeyerIndex
        let rekeyer = mesh.nodes[rekeyerIndex].service
        let waiter = mesh.nodes[waiterIndex].service
        mesh.connect(waiterIndex, 2)
        mesh.announceAll()
        let bothSecure = {
            rekeyer.canDeliverSecurely(to: waiter.myPeerID)
                && waiter.canDeliverSecurely(to: rekeyer.myPeerID)
        }
        mesh.settleUntil(bothSecure)
        try #require(bothSecure())

        // When the re-handshake's message 3 is about to reach the waiting
        // node, bytes of the same size and claimed sender arrive first on
        // the third node's link.
        let rekeyerID = try #require(Data(hexString: rekeyer.myPeerID.id))
        let waiterID = try #require(Data(hexString: waiter.myPeerID.id))
        let foreignLink = BLEIngressLinkID.central(mesh.linkUUID(from: 2, at: waiterIndex))
        injector.beforeDelivery = { packet in
            guard injector.injectedCount == 0,
                  packet.type == MessageType.noiseHandshake.rawValue,
                  packet.senderID == rekeyerID,
                  packet.recipientID == waiterID,
                  packet.payload.count == 64 else {
                return
            }
            injector.injectedCount += 1
            waiter._test_ingestFrame(
                BitchatPacket(
                    type: MessageType.noiseHandshake.rawValue,
                    senderID: rekeyerID,
                    recipientID: waiterID,
                    timestamp: packet.timestamp,
                    payload: Data(repeating: 0x42, count: 64),
                    signature: nil,
                    ttl: 3
                ),
                link: foreignLink
            )
        }

        rekeyer.onEngine {
            rekeyer.engine.initiateNoiseReconnectHandshake(with: waiter.myPeerID)
        }
        mesh.pump()
        mesh.settleUntil(bothSecure)
        injector.beforeDelivery = nil

        #expect(injector.injectedCount == 1)
        try expectSharedKeys(
            waiter.noiseService, waiter.myPeerID,
            rekeyer.noiseService, rekeyer.myPeerID
        )
    }

    // MARK: - Helpers

    private func establish(
        initiator: NoiseEncryptionService, _ initiatorID: PeerID,
        responder: NoiseEncryptionService, _ responderID: PeerID
    ) throws {
        let message1 = try initiator.initiateHandshake(with: responderID)
        let message2 = try #require(
            try responder.processHandshakeMessage(from: initiatorID, message: message1)
        )
        let message3 = try #require(
            try initiator.processHandshakeMessage(from: responderID, message: message2)
        )
        #expect(try responder.processHandshakeMessage(from: initiatorID, message: message3) == nil)
    }

    /// Starts the handshake that a recovery request asks for and returns
    /// its message 1.
    private func startHandshake(
        _ service: NoiseEncryptionService,
        with peerID: PeerID,
        for request: NoiseHandshakeRecoveryRequest
    ) throws -> Data {
        let preparation = try #require(try service.prepareHandshakeRecovery(request))
        guard case .ordinary(let initiation) = preparation else {
            throw NoiseSessionError.invalidState
        }
        return try #require(service.claimHandshakeInitiation(initiation, for: peerID))
    }

    /// Both ends report an established session, so each must read the other.
    private func expectSharedKeys(
        _ alice: NoiseEncryptionService, _ aliceID: PeerID,
        _ bob: NoiseEncryptionService, _ bobID: PeerID
    ) throws {
        #expect(alice.hasEstablishedSession(with: bobID))
        #expect(bob.hasEstablishedSession(with: aliceID))

        let fromBob = try? bob.encrypt(Data("bob to alice".utf8), for: aliceID)
        #expect(
            fromBob.flatMap { try? alice.decrypt($0, from: bobID) }
                == Data("bob to alice".utf8),
            "Alice cannot read Bob"
        )
        let fromAlice = try? alice.encrypt(Data("alice to bob".utf8), for: bobID)
        #expect(
            fromAlice.flatMap { try? bob.decrypt($0, from: aliceID) }
                == Data("alice to bob".utf8),
            "Bob cannot read Alice"
        )
    }
}

/// No time window may close while a test steps through the state it guards,
/// so every one is longer than a test run. See `TestConstants.unlosableInterval`.
private func makeNoiseService() -> NoiseEncryptionService {
    NoiseEncryptionService(
        keychain: MockKeychain(),
        ordinaryHandshakeTimeout: TestConstants.unlosableInterval,
        ordinaryResponderHandshakeTimeout: TestConstants.unlosableInterval,
        recentInitiatorCompletionGracePeriod: TestConstants.unlosableInterval,
        ordinaryReconnectRollbackCooldown: TestConstants.unlosableInterval
    )
}

private func orderedServices() -> (
    lower: NoiseEncryptionService,
    lowerPeerID: PeerID,
    higher: NoiseEncryptionService,
    higherPeerID: PeerID
) {
    let first = makeNoiseService()
    let second = makeNoiseService()
    let firstPeerID = PeerID(publicKey: first.getStaticPublicKeyData())
    let secondPeerID = PeerID(publicKey: second.getStaticPublicKeyData())
    if firstPeerID < secondPeerID {
        return (first, firstPeerID, second, secondPeerID)
    }
    return (second, secondPeerID, first, firstPeerID)
}

/// Lets a test put a frame on a mesh link right before a chosen packet is
/// delivered. Only the test thread touches it, inside `SimulatedMesh.pump`.
private final class FrameInjector: @unchecked Sendable {
    var beforeDelivery: ((BitchatPacket) -> Void)?
    var injectedCount = 0
}

/// Collects what a service callback reports from its own queue.
private final class CallbackRecorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []

    var values: [Value] {
        lock.withLock { stored }
    }

    func record(_ value: Value) {
        lock.withLock { stored.append(value) }
    }
}
