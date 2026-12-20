//
// NoiseSessionConcurrencyTests.swift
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

struct NoiseSessionConcurrencyTests {

    private func makeEstablishedPair() throws -> (initiator: NoiseSession, responder: NoiseSession) {
        let aliceKey = Curve25519.KeyAgreement.PrivateKey()
        let bobKey = Curve25519.KeyAgreement.PrivateKey()
        let keychain = MockKeychain()

        let alice = NoiseSession(
            peerID: PeerID(publicKey: bobKey.publicKey.rawRepresentation),
            role: .initiator,
            keychain: keychain,
            localStaticKey: aliceKey
        )
        let bob = NoiseSession(
            peerID: PeerID(publicKey: aliceKey.publicKey.rawRepresentation),
            role: .responder,
            keychain: keychain,
            localStaticKey: bobKey
        )

        let msg1 = try alice.startHandshake()
        let msg2 = try #require(try bob.processHandshakeMessage(msg1))
        let msg3 = try #require(try alice.processHandshakeMessage(msg2))
        _ = try bob.processHandshakeMessage(msg3)

        #expect(alice.getState() == .established)
        #expect(bob.getState() == .established)
        return (alice, bob)
    }

    @Test func concurrentEncryptDecryptAndRenegotiationCheckAreThreadSafe() throws {
        let (alice, bob) = try makeEstablishedPair()
        let iterations = 200
        let encryptionState = OSAllocatedUnfairLock(initialState: (ciphertexts: [Data](), errors: [any Error]()))

        DispatchQueue.concurrentPerform(iterations: iterations) { index in
            do {
                let payload = Data("msg-\(index)".utf8)
                let encrypted = try alice.encrypt(payload)
                _ = alice.needsRenegotiation()
                encryptionState.withLock { $0.ciphertexts.append(encrypted) }
            } catch {
                encryptionState.withLock { $0.errors.append(error) }
            }
        }

        let (ciphertexts, encryptionErrors) = encryptionState.withLock { $0 }
        #expect(encryptionErrors.isEmpty)
        #expect(ciphertexts.count == iterations)

        let decryptionState = OSAllocatedUnfairLock(initialState: (payloads: Set<String>(), errors: [any Error]()))

        DispatchQueue.concurrentPerform(iterations: ciphertexts.count) { index in
            do {
                let plaintext = try bob.decrypt(ciphertexts[index])
                _ = bob.needsRenegotiation()
                if let text = String(data: plaintext, encoding: .utf8) {
                    _ = decryptionState.withLock { $0.payloads.insert(text) }
                }
            } catch {
                decryptionState.withLock { $0.errors.append(error) }
            }
        }

        let (decryptedPayloads, decryptionErrors) = decryptionState.withLock { $0 }
        #expect(decryptionErrors.isEmpty)
        #expect(decryptedPayloads.count == iterations)
    }

    @Test func renegotiationThresholdTriggersUnderConcurrentIncrements() throws {
        let (alice, _) = try makeEstablishedPair()
        let threshold = UInt64(Double(NoiseSecurityConstants.maxMessagesPerSession) * 0.9)
        let batch = 50
        alice.setMessageCountForTesting(threshold - UInt64(batch))
        #expect(!alice.needsRenegotiation())

        let errors = OSAllocatedUnfairLock(initialState: [any Error]())

        DispatchQueue.concurrentPerform(iterations: batch) { index in
            do {
                _ = try alice.encrypt(Data("rekey-\(index)".utf8))
            } catch {
                errors.withLock { $0.append(error) }
            }
        }

        #expect(errors.withLock { $0.isEmpty })
        #expect(alice.needsRenegotiation())
    }

    private func makeManager(
        key: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey(),
        keychain: MockKeychain = MockKeychain(),
        ordinaryHandshakeTimeout: TimeInterval = TestConstants.unlosableInterval,
        ordinaryResponderHandshakeTimeout: TimeInterval = TestConstants.unlosableInterval,
        recentInitiatorCompletionGracePeriod: TimeInterval = TestConstants.unlosableInterval,
        ordinaryReconnectRollbackCooldown: TimeInterval = TestConstants.unlosableInterval
    ) -> (manager: NoiseSessionManager, peerID: PeerID, key: Curve25519.KeyAgreement.PrivateKey) {
        let manager = NoiseSessionManager(
            localStaticKey: key,
            keychain: keychain,
            ordinaryHandshakeTimeout: ordinaryHandshakeTimeout,
            ordinaryResponderHandshakeTimeout: ordinaryResponderHandshakeTimeout,
            recentInitiatorCompletionGracePeriod: recentInitiatorCompletionGracePeriod,
            ordinaryReconnectRollbackCooldown: ordinaryReconnectRollbackCooldown
        )
        return (manager, PeerID(publicKey: key.publicKey.rawRepresentation), key)
    }

    private func establishPair(
        initiator: NoiseSessionManager,
        initiatorPeerID: PeerID,
        responder: NoiseSessionManager,
        responderPeerID: PeerID
    ) throws {
        let msg1 = try initiator.initiateHandshake(with: responderPeerID)
        let msg2 = try #require(
            try responder.handleIncomingHandshake(from: initiatorPeerID, message: msg1)
        )
        let msg3 = try #require(
            try initiator.handleIncomingHandshake(from: responderPeerID, message: msg2)
        )
        #expect(try responder.handleIncomingHandshake(from: initiatorPeerID, message: msg3) == nil)
    }

    private func runConcurrently(
        iterations: Int,
        _ body: @escaping @Sendable (Int) -> Void
    ) async {
        // Keep `concurrentPerform` off Swift Concurrency's cooperative pool
        // so blocking manager sync calls cannot starve 3-core CI runners.
        let driver = DispatchQueue(label: "chat.bitchat.tests.noise-concurrency-driver")
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            driver.async {
                DispatchQueue.concurrentPerform(iterations: iterations, execute: body)
                continuation.resume()
            }
        }
    }

    private func exerciseReads(
        on manager: NoiseSessionManager,
        peers: [PeerID],
        iterations: Int
    ) {
        for index in 0..<iterations {
            let peerID = peers[index % peers.count]
            _ = manager.getSession(for: peerID)
            _ = manager.isAwaitingResponderHandshakeCompletion(for: peerID)
            _ = manager.sessionGeneration(for: peerID)
            _ = manager.hasReceiveSession(for: peerID)
            _ = manager.getSessionsNeedingRekey()
            _ = manager.getRemoteStaticKey(for: peerID)
            if let generation = manager.sessionGeneration(for: peerID) {
                _ = manager.withCurrentSessionGeneration(for: peerID, expected: generation) { true }
            }
            _ = try? manager.encrypt(Data("probe".utf8), for: peerID)
            _ = try? manager.decryptWithSessionGeneration(Data(repeating: 0, count: 24), from: peerID)
        }
    }

    private func exerciseConcurrentReads(
        on manager: NoiseSessionManager,
        peers: [PeerID],
        iterations: Int = 24
    ) async {
        await runConcurrently(iterations: iterations) { index in
            exerciseReads(on: manager, peers: [peers[index % peers.count]], iterations: 1)
        }
    }

    @Test func timerPathsAreThreadSafeUnderConcurrentManagerAccess() async throws {
        // 1. Ordinary initiator timeout + recovery callback racing with concurrent readers/writers.
        let initRecorder = ManagerCallbackRecorder()
        let (stableInitiator, stablePeerID, _) = makeManager()
        let (timedInitiator, timedPeerID, _) = makeManager(
            // test-timing-ok: exercises real DispatchQueue.asyncAfter initiator timeout under concurrent access.
            ordinaryHandshakeTimeout: 0.002,
            ordinaryResponderHandshakeTimeout: TestConstants.unlosableInterval
        )
        timedInitiator.onHandshakeRecoveryRequired = { [weak timedInitiator] request in
            initRecorder.recordRecovery(request)
            timedInitiator?.cancelHandshakeRecovery(request)
        }
        try establishPair(
            initiator: stableInitiator,
            initiatorPeerID: stablePeerID,
            responder: timedInitiator,
            responderPeerID: timedPeerID
        )

        let peers = [stablePeerID] + (0..<6).map { _ in makeManager().peerID }
        await runConcurrently(iterations: 20) { index in
            let target = peers[1 + (index % (peers.count - 1))]
            if let attempt = try? timedInitiator.initiateHandshakeIfAbsent(
                with: target, notifyOnTimeout: true, authorize: {}
            ), index.isMultiple(of: 2) {
                _ = timedInitiator.claimHandshakeInitiation(attempt, for: target)
            }
            exerciseReads(on: timedInitiator, peers: peers, iterations: 4)
            if index.isMultiple(of: 5) { timedInitiator.removeSession(for: target) }
        }
        let finalPeer = makeManager().peerID
        _ = try timedInitiator.initiateHandshakeIfAbsent(with: finalPeer, notifyOnTimeout: true, authorize: {})
        await exerciseConcurrentReads(on: timedInitiator, peers: peers + [finalPeer], iterations: 12)
        #expect(await TestHelpers.waitUntil({ initRecorder.recoveryCount >= 1 }, timeout: TestConstants.settleTimeout))
        #expect(initRecorder.overlapCount == 0)
        withExtendedLifetime(timedInitiator) {}

        // 2. Ordinary responder timeout (with quarantine restore) + recovery callback under concurrent access.
        let respRecorder = ManagerCallbackRecorder()
        let (responderManager, responderPeerID, _) = makeManager(
            ordinaryHandshakeTimeout: TestConstants.unlosableInterval,
            // test-timing-ok: exercises real DispatchQueue.asyncAfter responder timeout under concurrent access.
            ordinaryResponderHandshakeTimeout: 0.002,
            recentInitiatorCompletionGracePeriod: 0,
            ordinaryReconnectRollbackCooldown: 0
        )
        responderManager.onSessionRestored = { _, gen, reason in respRecorder.recordRestored(generation: gen, reason: reason) }
        responderManager.onHandshakeRecoveryRequired = { [weak responderManager] req in
            respRecorder.recordRecovery(req)
            responderManager?.cancelHandshakeRecovery(req)
        }
        var remoteMsg1s: [(PeerID, Data)] = []
        for _ in 0..<4 {
            let (remote, remotePeerID, _) = makeManager()
            try establishPair(
                initiator: responderManager, initiatorPeerID: responderPeerID,
                responder: remote, responderPeerID: remotePeerID
            )
            remoteMsg1s.append((remotePeerID, try makeManager().manager.initiateHandshake(with: responderPeerID)))
        }
        let incomingMsg1s = remoteMsg1s
        await runConcurrently(iterations: incomingMsg1s.count) { index in
            _ = try? responderManager.handleIncomingHandshake(from: incomingMsg1s[index].0, message: incomingMsg1s[index].1)
        }
        await exerciseConcurrentReads(on: responderManager, peers: incomingMsg1s.map(\.0), iterations: 24)
        #expect(await TestHelpers.waitUntil(
            { respRecorder.restoredCount >= 1 && respRecorder.recoveryCount >= 1 },
            timeout: TestConstants.settleTimeout
        ))
        #expect(respRecorder.overlapCount == 0)
        withExtendedLifetime(responderManager) {}

        // 3. Suppressed initiation recovery timer + recovery callback under concurrent reads.
        let supRecorder = ManagerCallbackRecorder()
        var retainedGrace: (manager: NoiseSessionManager, higherPeerID: PeerID)?
        for gracePeriod in [0.15, 0.5, 2.0, 5.0] {
            let first = makeManager()
            let second = makeManager()
            let (lower, higher) = first.peerID < second.peerID ? (first, second) : (second, first)
            let crossedMsg1 = try makeManager(key: higher.key).manager.initiateHandshake(with: lower.peerID)
            let (graceLower, graceLowerPeerID, _) = makeManager(
                key: lower.key,
                ordinaryHandshakeTimeout: TestConstants.unlosableInterval,
                ordinaryResponderHandshakeTimeout: TestConstants.unlosableInterval,
                // test-timing-ok: exercises real DispatchQueue.asyncAfter suppressed-initiation recovery timer with stall-resilient fallback ladder.
                recentInitiatorCompletionGracePeriod: gracePeriod
            )
            graceLower.onHandshakeRecoveryRequired = { [weak graceLower] req in
                supRecorder.recordRecovery(req)
                graceLower?.cancelHandshakeRecovery(req)
            }
            try establishPair(
                initiator: graceLower, initiatorPeerID: graceLowerPeerID,
                responder: higher.manager, responderPeerID: higher.peerID
            )
            if try graceLower.handleIncomingHandshake(from: higher.peerID, message: crossedMsg1) == nil {
                retainedGrace = (graceLower, higher.peerID)
                await exerciseConcurrentReads(on: graceLower, peers: [higher.peerID], iterations: 12)
                break
            }
        }
        let activeGrace = try #require(retainedGrace)
        #expect(await TestHelpers.waitUntil({ supRecorder.recoveryCount >= 1 }, timeout: TestConstants.settleTimeout))
        #expect(supRecorder.overlapCount == 0)
        #expect(activeGrace.manager.getSession(for: activeGrace.higherPeerID)?.isEstablished() == true)
    }

    @Test func cancelledAndRearmedTimersLeaveNoStaleStateUnderRaces() async throws {
        let (manager, managerPeerID, _) = makeManager(
            // test-timing-ok: stresses cancel and rearm races against real DispatchQueue.asyncAfter timers.
            ordinaryHandshakeTimeout: 0.005,
            // test-timing-ok: stresses cancel and rearm races against real DispatchQueue.asyncAfter timers.
            ordinaryResponderHandshakeTimeout: 0.005
        )
        let peers = (0..<10).map { _ in makeManager().peerID }
        let remoteMsg1 = try makeManager().manager.initiateHandshake(with: managerPeerID)

        await runConcurrently(iterations: 30) { index in
            let peerID = peers[index % peers.count]
            if let attempt = try? manager.initiateHandshakeIfAbsent(with: peerID, notifyOnTimeout: true, authorize: {}) {
                _ = manager.claimHandshakeInitiation(attempt, for: peerID)
            }
            _ = try? manager.handleIncomingHandshake(from: peerID, message: remoteMsg1)
            _ = try? manager.handleIncomingHandshake(from: peerID, message: remoteMsg1)
            if index.isMultiple(of: 3) { manager.removeSession(for: peerID) }
        }

        manager.removeAllSessions()
        for peerID in peers {
            #expect(manager.getSession(for: peerID) == nil)
            #expect(!manager._test_hasPendingHandshakeRecovery(for: peerID))
            #expect(!manager._test_fireOrdinaryInitiatorTimeout(for: peerID))
            #expect(!manager._test_fireOrdinaryResponderTimeout(for: peerID))
        }
    }

    /// The claim re-arms the timeout for the same session, so only the
    /// cancelled work item stops the first timer from ending the handshake
    /// before the peer has its full response window.
    @Test func rearmedInitiatorTimeoutCancelsTheEarlierTimer() throws {
        let (manager, _, _) = makeManager()
        let peerID = makeManager().peerID
        let attempt = try #require(
            try manager.initiateHandshakeIfAbsent(with: peerID, notifyOnTimeout: true, authorize: {})
        )
        let first = try #require(manager._test_ordinaryInitiatorTimeoutWorkItem(for: peerID))
        #expect(manager.claimHandshakeInitiation(attempt, for: peerID) != nil)
        let second = try #require(manager._test_ordinaryInitiatorTimeoutWorkItem(for: peerID))

        #expect(first !== second)
        #expect(first.isCancelled)
        #expect(!second.isCancelled)

        // Safe outside the manager queue: a cancelled item returns at once.
        first.perform()
        #expect(manager.getSession(for: peerID)?.getState() == .handshaking)
        #expect(manager._test_fireOrdinaryInitiatorTimeout(for: peerID))
        #expect(manager.getSession(for: peerID) == nil)
    }

    @Test func debugTimeoutHooksFireSynchronously() async throws {
        let recorder = ManagerCallbackRecorder()
        let first = makeManager()
        let second = makeManager()
        let (lower, higher) = first.peerID < second.peerID ? (first, second) : (second, first)
        lower.manager.onSessionRestored = { _, gen, reason in recorder.recordRestored(generation: gen, reason: reason) }
        lower.manager.onHandshakeRecoveryRequired = { request in recorder.recordRecovery(request) }

        // 1. Initiator hook + delayed recovery cancel path (via authorization failure redispatch).
        let attempt = try #require(
            try lower.manager.initiateHandshakeIfAbsent(with: higher.peerID, notifyOnTimeout: true, authorize: {})
        )
        #expect(lower.manager.claimHandshakeInitiation(attempt, for: higher.peerID) != nil)
        #expect(lower.manager._test_fireOrdinaryInitiatorTimeout(for: higher.peerID))
        #expect(lower.manager.getSession(for: higher.peerID) == nil)
        #expect(lower.manager._test_hasPendingHandshakeRecovery(for: higher.peerID))
        #expect(!lower.manager._test_fireOrdinaryInitiatorTimeout(for: higher.peerID))
        #expect(await TestHelpers.waitUntil({ recorder.recoveryCount == 1 }, timeout: TestConstants.settleTimeout))
        let initReq = try #require(recorder.requests.last)
        #expect(throws: NoiseSecurityError.rateLimitExceeded) {
            try lower.manager.prepareHandshakeRecovery(initReq) { throw NoiseSecurityError.rateLimitExceeded }
        }
        lower.manager.cancelHandshakeRecovery(initReq)
        #expect(!lower.manager._test_hasPendingHandshakeRecovery(for: higher.peerID))

        // 2. Responder hook preserves deadline on duplicate msg1, restores quarantine, and clears timer.
        try establishPair(
            initiator: higher.manager, initiatorPeerID: higher.peerID,
            responder: lower.manager, responderPeerID: lower.peerID
        )
        let spoofedMsg1 = try makeManager(key: higher.key).manager.initiateHandshake(with: lower.peerID)
        _ = try #require(try lower.manager.handleIncomingHandshake(from: higher.peerID, message: spoofedMsg1))
        let initialDeadline = try #require(lower.manager._test_ordinaryResponderDeadline(for: higher.peerID))
        _ = try #require(try lower.manager.handleIncomingHandshake(from: higher.peerID, message: spoofedMsg1))
        #expect(lower.manager._test_ordinaryResponderDeadline(for: higher.peerID) == initialDeadline)

        #expect(lower.manager._test_fireOrdinaryResponderTimeout(for: higher.peerID))
        #expect(lower.manager.getSession(for: higher.peerID)?.isEstablished() == true)
        #expect(lower.manager._test_hasPendingHandshakeRecovery(for: higher.peerID))
        #expect(!lower.manager._test_fireOrdinaryResponderTimeout(for: higher.peerID))
        #expect(await TestHelpers.waitUntil(
            { recorder.restoredCount == 1 && recorder.recoveryCount == 2 },
            timeout: TestConstants.settleTimeout
        ))
        lower.manager.cancelHandshakeRecovery(try #require(recorder.requests.last))

        // 3. Suppressed initiation recovery hook fires synchronously and clears pending timer.
        lower.manager.removeSession(for: higher.peerID)
        try establishPair(
            initiator: lower.manager, initiatorPeerID: lower.peerID,
            responder: makeManager(key: higher.key).manager, responderPeerID: higher.peerID
        )
        let crossedMsg1 = try makeManager(key: higher.key).manager.initiateHandshake(with: lower.peerID)
        #expect(try lower.manager.handleIncomingHandshake(from: higher.peerID, message: crossedMsg1) == nil)
        lower.manager._test_fireSuppressedInitiationRecovery(for: higher.peerID)
        #expect(lower.manager._test_hasPendingHandshakeRecovery(for: higher.peerID))
        #expect(await TestHelpers.waitUntil({ recorder.recoveryCount == 3 }, timeout: TestConstants.settleTimeout))
        lower.manager.cancelHandshakeRecovery(try #require(recorder.requests.last))
        lower.manager._test_fireSuppressedInitiationRecovery(for: higher.peerID)
        #expect(!lower.manager._test_hasPendingHandshakeRecovery(for: higher.peerID))
    }

    @Test func callbacksSerializeOnCallbackQueueAndHandleConcurrentMutation() async throws {
        let recorder = ManagerCallbackRecorder(sleepDuration: 0.002)
        let (bob, bobPeerID, _) = makeManager(
            recentInitiatorCompletionGracePeriod: 0,
            ordinaryReconnectRollbackCooldown: 0
        )
        let (alice, alicePeerID, _) = makeManager()
        bob.onSessionRestored = { _, gen, reason in recorder.recordRestored(generation: gen, reason: reason) }
        bob.onSessionFailed = { _, _ in recorder.recordFailed() }
        bob.onHandshakeRecoveryRequired = { request in recorder.recordRecovery(request) }

        try establishPair(
            initiator: bob, initiatorPeerID: bobPeerID,
            responder: alice, responderPeerID: alicePeerID
        )
        let originalGeneration = try #require(bob.sessionGeneration(for: alicePeerID))
        let spoofedMsg1 = try makeManager().manager.initiateHandshake(with: bobPeerID)
        _ = try #require(try bob.handleIncomingHandshake(from: alicePeerID, message: spoofedMsg1))
        #expect(throws: (any Error).self) {
            try bob.handleIncomingHandshake(from: alicePeerID, message: Data(repeating: 0xAB, count: 64))
        }
        _ = try #require(try bob.handleIncomingHandshake(from: alicePeerID, message: spoofedMsg1))
        #expect(bob._test_fireOrdinaryResponderTimeout(for: alicePeerID))

        #expect(await TestHelpers.waitUntil({ recorder.events.count == 4 }, timeout: TestConstants.settleTimeout))
        #expect(recorder.overlapCount == 0)
        #expect(recorder.events == [
            "restored:\(originalGeneration):terminal",
            "failed",
            "restored:\(originalGeneration):pendingConvergence",
            "recovery"
        ])
        withExtendedLifetime(bob) {}

        let (raceManager, _, _) = makeManager()
        let testPeerID = makeManager().peerID
        await runConcurrently(iterations: 20) { index in
            if index.isMultiple(of: 2) {
                raceManager.onSessionEstablished = { _, _, _ in }
                raceManager.onSessionRestored = { _, _, _ in }
                raceManager.onSessionFailed = { _, _ in }
                raceManager.onHandshakeRecoveryRequired = { _ in }
            } else {
                _ = try? raceManager.handleIncomingHandshake(from: testPeerID, message: Data(repeating: 0xCD, count: 48))
            }
        }
    }
}

private final class ManagerCallbackRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let sleepDuration: TimeInterval
    private var activeCallbacks = 0
    private var storedOverlapCount = 0
    private var storedEvents: [String] = []
    private var storedRestoredCount = 0
    private var storedRecoveryRequests: [NoiseHandshakeRecoveryRequest] = []

    init(sleepDuration: TimeInterval = 0) {
        self.sleepDuration = sleepDuration
    }

    var overlapCount: Int { lock.withLock { storedOverlapCount } }
    var events: [String] { lock.withLock { storedEvents } }
    var restoredCount: Int { lock.withLock { storedRestoredCount } }
    var recoveryCount: Int { lock.withLock { storedRecoveryRequests.count } }
    var requests: [NoiseHandshakeRecoveryRequest] { lock.withLock { storedRecoveryRequests } }

    func recordRestored(generation: UUID, reason: NoiseSessionRestoreReason) {
        withCallbackGuard {
            let label = reason == .terminal ? "terminal" : "pendingConvergence"
            storedRestoredCount += 1
            storedEvents.append("restored:\(generation):\(label)")
        }
    }

    func recordFailed() {
        withCallbackGuard {
            storedEvents.append("failed")
        }
    }

    func recordRecovery(_ request: NoiseHandshakeRecoveryRequest) {
        withCallbackGuard {
            storedRecoveryRequests.append(request)
            storedEvents.append("recovery")
        }
    }

    private func withCallbackGuard(_ body: () -> Void) {
        lock.withLock {
            if activeCallbacks > 0 {
                storedOverlapCount += 1
            }
            activeCallbacks += 1
            body()
        }
        if sleepDuration > 0 {
            Thread.sleep(forTimeInterval: sleepDuration)
        }
        lock.withLock {
            activeCallbacks -= 1
        }
    }
}
