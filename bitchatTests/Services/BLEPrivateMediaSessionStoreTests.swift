import BitFoundation
import Foundation
import os
import Testing
@testable import bitchat

struct BLEPrivateMediaSessionStoreTests {
    private let peer = PeerID(str: "aaaaaaaaaaaaaaaa")
    private let fingerprint = "ABCDEF0123456789"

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

    @Test func authenticatedCapabilityGateReadsOnlyTheExactCurrentSessionProof() {
        let store = BLEPrivateMediaSessionStore()
        let generation = UUID()
        let capability = PeerCapabilities.privateMessageComposeTime

        // No session record at all.
        #expect(!store.hasAuthenticatedCapability(capability, for: peer, currentNoiseGeneration: generation))

        // Authenticated session, but the peer's `0x21` has not arrived: no proof.
        _ = store.beginAuthenticatedGeneration(
            for: peer, fingerprint: fingerprint, generation: generation
        )
        #expect(!store.hasAuthenticatedCapability(capability, for: peer, currentNoiseGeneration: generation))

        // A proof without the bit (an older build) stays false.
        _ = store.applyAuthenticatedPeerState(
            for: peer, fingerprint: fingerprint, generation: generation,
            capabilities: [.privateMedia, .privateMediaReceipts]
        )
        #expect(!store.hasAuthenticatedCapability(capability, for: peer, currentNoiseGeneration: generation))

        // A proof with the bit is true, but only for the exact current generation.
        _ = store.applyAuthenticatedPeerState(
            for: peer, fingerprint: fingerprint, generation: generation,
            capabilities: [.privateMedia, .privateMessageComposeTime]
        )
        #expect(store.hasAuthenticatedCapability(capability, for: peer, currentNoiseGeneration: generation))
        #expect(!store.hasAuthenticatedCapability(capability, for: peer, currentNoiseGeneration: UUID()))
        #expect(!store.hasAuthenticatedCapability(capability, for: peer, currentNoiseGeneration: nil))
        // Other bits are not implied.
        #expect(!store.hasAuthenticatedCapability(.privateMediaReceipts, for: peer, currentNoiseGeneration: generation))
        // Another peer has no proof.
        #expect(!store.hasAuthenticatedCapability(
            capability, for: PeerID(str: "bbbbbbbbbbbbbbbb"), currentNoiseGeneration: generation
        ))
    }

    @Test func authenticatedCapabilityDoesNotSurviveAReplacementSessionOrClear() {
        let store = BLEPrivateMediaSessionStore()
        let first = UUID()
        let capability = PeerCapabilities.privateMessageComposeTime
        _ = store.beginAuthenticatedGeneration(for: peer, fingerprint: fingerprint, generation: first)
        _ = store.applyAuthenticatedPeerState(
            for: peer, fingerprint: fingerprint, generation: first,
            capabilities: [.privateMessageComposeTime]
        )
        #expect(store.hasAuthenticatedCapability(capability, for: peer, currentNoiseGeneration: first))

        // The replacement session has proved nothing yet, even though the
        // previous one did: a downgraded peer must not inherit the old proof.
        let second = UUID()
        _ = store.beginAuthenticatedGeneration(for: peer, fingerprint: fingerprint, generation: second)
        #expect(!store.hasAuthenticatedCapability(capability, for: peer, currentNoiseGeneration: second))
        #expect(!store.hasAuthenticatedCapability(capability, for: peer, currentNoiseGeneration: first))

        _ = store.applyAuthenticatedPeerState(
            for: peer, fingerprint: fingerprint, generation: second,
            capabilities: [.privateMessageComposeTime]
        )
        #expect(store.hasAuthenticatedCapability(capability, for: peer, currentNoiseGeneration: second))

        _ = store.clearSession(for: peer)
        #expect(!store.hasAuthenticatedCapability(capability, for: peer, currentNoiseGeneration: second))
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
