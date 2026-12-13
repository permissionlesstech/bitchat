import BitFoundation
import CryptoKit
import Foundation
import os
import Testing
@testable import bitchat

struct BLEPrivateMediaSessionStoreTests {
    private let peer = PeerID(str: "aaaaaaaaaaaaaaaa")
    private let fingerprint = "ABCDEF0123456789"

    @Test func presenceRequiresLiveProofAndExpiresWithSession() throws {
        let date = Date(timeIntervalSince1970: 360000)
        let alice = Curve25519.KeyAgreement.PrivateKey()
        let bob = Curve25519.KeyAgreement.PrivateKey()
        let signer = Curve25519.Signing.PrivateKey()
        let key = signer.publicKey.rawRepresentation
        let binding = try RotatingPresence.binding(local: alice, signing: signer, at: date)
        let offer = AuthenticatedPeerStatePacket(
            capabilities: .privateMedia, signingPublicKey: key, rotationBinding: binding
        )
        let bytes = try #require(offer.encode())
        #expect(AuthenticatedPeerStatePacket.decode(from: bytes) == offer)
        #expect(AuthenticatedPeerStatePacket.decode(from: bytes + Data([3, 76]) + binding) == nil)
        #expect(AuthenticatedPeerStatePacket.decode(from: bytes.dropLast()) == nil)
        let incoming = try #require(RotatingPresence(
            binding: binding, remoteStatic: alice.publicKey.rawRepresentation,
            signingKey: key, local: bob, at: date
        ))
        let reply = try RotatingPresence.binding(local: bob, signing: signer, at: date)
        let sender = try #require(RotatingPresence(
            binding: reply, remoteStatic: bob.publicKey.rawRepresentation,
            signingKey: key, local: alice, at: date
        ))
        let store = BLEPrivateMediaSessionStore()
        let generation = UUID()
        _ = store.beginAuthenticatedGeneration(for: peer, fingerprint: fingerprint, generation: generation)
        #expect(store.installPresence(incoming, for: peer, generation: generation) == .ignored)
        _ = store.applyAuthenticatedPeerState(
            for: peer, fingerprint: fingerprint, generation: generation, capabilities: .privateMedia
        )
        #expect(store.installPresence(incoming, for: peer, generation: generation) == .installed(shouldSendHint: true))
        #expect(store.installPresence(incoming, for: peer, generation: generation) == .ignored)
        #expect(store.observePresence(sender.outgoing, for: peer, generation: UUID(), at: date) == .noBinding)
        #expect(store.observePresence(sender.outgoing, for: peer, generation: generation, at: date) == .accepted)
        #expect(store.observePresence(sender.outgoing, for: peer, generation: generation, at: date) == .duplicate)
        let link = BLEIngressLinkID.central("confirmed")
        store.notePresenceOffer(for: peer, generation: generation, epoch: 100, link: link, accepted: false)
        #expect(store.presenceOfferLink(for: peer, generation: generation, epoch: 100) == nil)
        store.notePresenceOffer(for: peer, generation: generation, epoch: 100, link: link, accepted: true)
        // Admitting the proof is independent of admitting the hint.
        store.notePresenceSent(for: peer, generation: generation, epoch: 100, link: .central("other"))
        #expect(store.presenceRefreshesDue(epoch: 100).count == 1)
        store.notePresenceSent(for: peer, generation: generation, epoch: 100, link: link)
        #expect(store.presenceRefreshesDue(epoch: 100).isEmpty)
        // Receiving their next proof first must not mark our next offer as sent.
        let next = date.addingTimeInterval(3600)
        let binding101 = try RotatingPresence.binding(local: alice, signing: signer, at: next)
        let early = try #require(RotatingPresence(
            binding: binding101, remoteStatic: alice.publicKey.rawRepresentation,
            signingKey: key, local: bob, at: date
        ))
        let installed = store.installPresence(early, for: peer, generation: generation)
        #expect(installed == .installed(shouldSendHint: false))
        let nextHint = try #require(sender.refreshed(local: alice, at: next))
        #expect(store.observePresence(nextHint.outgoing, for: peer, generation: generation, at: date) == .accepted)
        #expect(store.presenceRefreshesDue(epoch: 100).isEmpty)
        let newer = try #require(RotatingPresence(
            binding: binding101, remoteStatic: alice.publicKey.rawRepresentation,
            signingKey: key, local: bob, at: next
        ))
        #expect(store.installPresence(newer, for: peer, generation: generation) == .installed(shouldSendHint: true))
        #expect(store.presenceRefreshesDue(epoch: 101).first?.1 == generation)
        store.notePresenceOffer(for: peer, generation: UUID(), epoch: 101, link: link, accepted: true)
        #expect(store.presenceRefreshesDue(epoch: 101).first?.1 == generation)
        store.notePresenceOffer(for: peer, generation: generation, epoch: 101, link: link, accepted: true)
        store.notePresenceSent(for: peer, generation: generation, epoch: 101, link: link)
        #expect(store.presenceRefreshesDue(epoch: 101).isEmpty)
        // If the remote clock leads ours, the same accepted proof must
        // still allow exactly one new local alias on our next tick.
        let previous = try #require(store.presenceRefreshesDue(epoch: 102).first?.2)
        let refreshed = try #require(previous.refreshed(local: bob, at: next.addingTimeInterval(3600)))
        #expect(store.installPresence(refreshed, for: peer, generation: generation) == .installed(shouldSendHint: true))
        #expect(store.installPresence(refreshed, for: peer, generation: generation) == .ignored)
        _ = store.beginAuthenticatedGeneration(for: peer, fingerprint: fingerprint, generation: UUID())
        #expect(store.presenceRefreshesDue(epoch: 102).isEmpty)
        #expect(store.installPresence(incoming, for: peer, generation: generation) == .ignored)
    }

    @Test func sameGenerationReconciliationDoesNotRearmProofMachinery() {
        let store = BLEPrivateMediaSessionStore()
        let generation = UUID()
        let fresh = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: generation
        )
        #expect(fresh != nil)
        // A quarantine-restore of the same generation is a reconciliation,
        // not a new session: no new watchdog, no waiter churn.
        let again = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: generation
        )
        #expect(again == nil)
        // The original watchdog identity survives.
        #expect(store.proofTimeoutTarget(for: peer)?.nonce == fresh?.watchdogNonce)
    }

    @Test func freshGenerationRejectsFingerprintMismatchedWaiters() {
        let store = BLEPrivateMediaSessionStore()
        let completed = OSAllocatedUnfairLock(initialState: 0)
        _ = store.registerPolicyResolution(
            for: peer, fingerprint: fingerprint, requestID: UUID(),
            completion: { _ in completed.withLock { $0 += 1 } }
        )
        // The replacement session authenticates a DIFFERENT identity: the
        // old waiters must come back for rejection instead of riding along.
        let fresh = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: "FEDCBA9876543210", generation: UUID()
        )
        #expect(fresh?.rejected.count == 1)
        #expect(completed.withLock { $0 } == 0)
        #expect(!store.hasPendingPolicyResolution(for: peer))
    }

    @Test func applyPeerStateRequiresTheCurrentGenerationAndReleasesWaiters() {
        let store = BLEPrivateMediaSessionStore()
        let generation = UUID()
        _ = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: generation
        )
        _ = store.registerPolicyResolution(
            for: peer, fingerprint: fingerprint, requestID: UUID(),
            completion: { _ in }
        )

        // A proof bound to a superseded generation must not classify the
        // replacement session.
        let stale = store.applyAuthenticatedPeerState(
            for: peer, fingerprint: fingerprint, generation: UUID(),
            capabilities: [.privateMedia]
        )
        #expect(stale == nil)

        let released = store.applyAuthenticatedPeerState(
            for: peer, fingerprint: fingerprint, generation: generation,
            capabilities: [.privateMedia]
        )
        #expect(released?.count == 1)
        // Proof landed: the watchdog is retired, so nothing can time out.
        #expect(store.proofTimeoutTarget(for: peer) == nil)
    }

    @Test func expiryRequiresTheLiveDeadlineIdentityAndPinsTheMarker() {
        let store = BLEPrivateMediaSessionStore()
        let generation = UUID()
        let fresh = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: generation
        )
        let nonce = fresh?.watchdogNonce ?? UUID()

        // A stale nonce (superseded deadline) must not expire anything.
        let stale = store.expireProofDeadline(
            for: peer, fingerprint: fingerprint,
            sessionGeneration: generation, nonce: UUID()
        )
        #expect(!stale.expired)

        let expired = store.expireProofDeadline(
            for: peer, fingerprint: fingerprint,
            sessionGeneration: generation, nonce: nonce
        )
        #expect(expired.expired)
        #expect(!expired.deferredOutbound)
        // The timeout marker now classifies this generation as unproven.
        #expect(store.policyInputs(for: peer).timedOut != nil)
    }

    @Test func expiryReportsTheConvergenceDeferralSoDrainsStayParked() {
        let store = BLEPrivateMediaSessionStore()
        let generation = UUID()
        let fresh = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: generation
        )
        store.setOutboundDeferredUntilConvergence(peer)

        let expired = store.expireProofDeadline(
            for: peer, fingerprint: fingerprint,
            sessionGeneration: generation, nonce: fresh?.watchdogNonce ?? UUID()
        )
        #expect(expired.expired)
        #expect(expired.deferredOutbound)

        store.clearOutboundDeferredUntilConvergence(peer)
        // Deferral is per-peer state, not per-deadline: once convergence
        // clears it, a later expiry may drain.
        _ = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: UUID()
        )
        let next = store.proofTimeoutTarget(for: peer)
        let afterClear = store.expireProofDeadline(
            for: peer, fingerprint: fingerprint,
            sessionGeneration: next?.generation ?? nil, nonce: next?.nonce ?? UUID()
        )
        #expect(afterClear.expired)
        #expect(!afterClear.deferredOutbound)
    }

    @Test func policyWaitersReuseTheLiveWatchdogDeadline() {
        let store = BLEPrivateMediaSessionStore()
        let generation = UUID()
        let fresh = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: generation
        )

        // First waiter piggybacks on the watchdog's deadline (case-insensitive
        // fingerprint match): no second timeout gets scheduled.
        let first = store.registerPolicyResolution(
            for: peer, fingerprint: fingerprint.lowercased(), requestID: UUID(),
            completion: { _ in }
        )
        #expect(first.registered)
        #expect(!first.shouldSchedule)
        #expect(first.nonce == fresh?.watchdogNonce)

        // Later waiters join the existing set.
        let second = store.registerPolicyResolution(
            for: peer, fingerprint: fingerprint, requestID: UUID(),
            completion: { _ in }
        )
        #expect(second.registered)
        #expect(!second.shouldSchedule)
    }

    @Test func clearSessionRebasesWaitersOntoANilGenerationDeadline() {
        let store = BLEPrivateMediaSessionStore()
        let generation = UUID()
        _ = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: generation
        )
        _ = store.registerPolicyResolution(
            for: peer, fingerprint: fingerprint, requestID: UUID(),
            completion: { _ in }
        )
        store.setOutboundDeferredUntilConvergence(peer)

        let rearm = store.clearSession(for: peer)

        // Waiters survive the clear but their deadline is rebased so the
        // old generation's timeout can no longer claim them.
        #expect(rearm != nil)
        #expect(store.currentGeneration(for: peer) == nil)
        #expect(store.hasPendingPolicyResolution(for: peer))
        let target = store.proofTimeoutTarget(for: peer)
        #expect(target?.generation == nil)
        #expect(target?.nonce == rearm?.nonce)
    }

    @Test func peerStateSendsAreOncePerGenerationPerKind() {
        let store = BLEPrivateMediaSessionStore()
        _ = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: UUID()
        )
        #expect(store.markPeerStateSend(for: peer, echo: false))
        #expect(!store.markPeerStateSend(for: peer, echo: false))
        #expect(store.markPeerStateSend(for: peer, echo: true))
        #expect(!store.markPeerStateSend(for: peer, echo: true))

        // A fresh generation resets both slots.
        _ = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: UUID()
        )
        #expect(store.markPeerStateSend(for: peer, echo: false))
    }

    @Test func peerStateProbesAndExtraEchoesAreRateLimitedAndBounded() {
        let store = BLEPrivateMediaSessionStore()
        let generation = UUID()
        let base = Date(timeIntervalSince1970: 1_000)
        _ = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: generation
        )
        #expect(store.markPeerStateSend(for: peer, echo: false, now: base))

        // Within minInterval, probes defer instead of spamming.
        let throttled = store.markPeerStateProbe(
            for: peer, expectedGeneration: generation, now: base.addingTimeInterval(0.3), minInterval: 1.0, maxProbes: 2
        )
        if case .retryAfter(let delay) = throttled {
            #expect(delay >= 0.65 && delay <= 0.75)
        } else {
            Issue.record("Expected throttled retryAfter decision, got \(throttled)")
        }

        // After minInterval, bounded probes succeed up to maxProbes.
        #expect(store.markPeerStateProbe(
            for: peer, expectedGeneration: generation, now: base.addingTimeInterval(1.1), minInterval: 1.0, maxProbes: 2
        ) == .sendNow)
        #expect(store.markPeerStateProbe(
            for: peer, expectedGeneration: generation, now: base.addingTimeInterval(2.2), minInterval: 1.0, maxProbes: 2
        ) == .sendNow)
        #expect(!store.canProbePeerState(for: peer, maxProbes: 2))
        #expect(store.markPeerStateProbe(
            for: peer, expectedGeneration: generation, now: base.addingTimeInterval(5.0), minInterval: 1.0, maxProbes: 2
        ) == .skip)

        // First echo reply is immediate; extra echoes are rate-limited and capped.
        #expect(store.markPeerStateEchoReply(
            for: peer, now: base.addingTimeInterval(2.3), minInterval: 1.0, maxExtraEchoes: 1
        ))
        #expect(!store.markPeerStateEchoReply(
            for: peer, now: base.addingTimeInterval(2.8), minInterval: 1.0, maxExtraEchoes: 1
        ))
        #expect(store.markPeerStateEchoReply(
            for: peer, now: base.addingTimeInterval(3.4), minInterval: 1.0, maxExtraEchoes: 1
        ))
        #expect(!store.markPeerStateEchoReply(
            for: peer, now: base.addingTimeInterval(10.0), minInterval: 1.0, maxExtraEchoes: 1
        ))

        // Once authenticated peer state arrives, probes are skipped permanently for this generation.
        _ = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: UUID()
        )
        let secondGen = store.currentGeneration(for: peer)!
        _ = store.applyAuthenticatedPeerState(
            for: peer, fingerprint: fingerprint, generation: secondGen, capabilities: [.privateMedia]
        )
        #expect(store.hasAuthenticatedState(for: peer, generation: secondGen))
        #expect(!store.canProbePeerState(for: peer))
        #expect(store.markPeerStateProbe(for: peer, expectedGeneration: secondGen) == .skip)
    }

    @Test func passiveTimeoutCanClearForActiveProbeWhileActiveWaiterTimeoutStaysPinned() {
        let store = BLEPrivateMediaSessionStore()
        let passiveGen = UUID()
        let freshPassive = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: passiveGen
        )
        #expect(store.markPeerStateSend(for: peer, echo: false, now: Date()))

        // Idle watchdog expiry records hadActiveWaiter == false and can clear for an active re-probe.
        let passiveExpired = store.expireProofDeadline(
            for: peer, fingerprint: fingerprint,
            sessionGeneration: passiveGen, nonce: freshPassive?.watchdogNonce ?? UUID()
        )
        #expect(passiveExpired.expired)
        #expect(store.policyInputs(for: peer).timedOut?.hadActiveWaiter == false)
        #expect(store.clearPassiveTimeoutForProbe(
            for: peer, fingerprint: fingerprint, currentNoiseGeneration: passiveGen
        ))
        #expect(store.policyInputs(for: peer).timedOut == nil)
        // Clearing passive timeout resets lastOutboundAt so the active probe fires immediately.
        #expect(store.markPeerStateProbe(for: peer, expectedGeneration: passiveGen) == .sendNow)

        // Active waiter timeout records hadActiveWaiter == true and must NOT clear via clearPassiveTimeoutForProbe.
        let activeGen = UUID()
        let freshActive = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: activeGen
        )
        _ = store.registerPolicyResolution(
            for: peer, fingerprint: fingerprint, requestID: UUID(), completion: { _ in }
        )
        let activeExpired = store.expireProofDeadline(
            for: peer, fingerprint: fingerprint,
            sessionGeneration: activeGen, nonce: freshActive?.watchdogNonce ?? UUID()
        )
        #expect(activeExpired.expired)
        #expect(activeExpired.completions.count == 1)
        #expect(store.policyInputs(for: peer).timedOut?.hadActiveWaiter == true)
        #expect(!store.clearPassiveTimeoutForProbe(
            for: peer, fingerprint: fingerprint, currentNoiseGeneration: activeGen
        ))
        #expect(store.policyInputs(for: peer).timedOut?.hadActiveWaiter == true)
    }
}
