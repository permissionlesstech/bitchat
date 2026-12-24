import Foundation
import Testing
@testable import bitchat

struct NostrRelayPolicyTests {

    // MARK: - NostrRelayEOSETracker

    @Test func eoseTrackerCompletesOnceSubscribedRelaysAnswerIgnoringUnconnectedTargets() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example", "wss://b.example"],
            epoch: 1,
            allowsGrace: false,
            callback: {}
        )
        #expect(!tracker.isComplete)
        let firstSubscribed = tracker.markSubscribed(relayURL: "wss://a.example")
        #expect(firstSubscribed)
        let duplicateSubscribed = tracker.markSubscribed(relayURL: "wss://a.example")
        #expect(!duplicateSubscribed)
        #expect(!tracker.isComplete)

        tracker.recordEOSE(from: "wss://a.example")
        #expect(tracker.isComplete)
    }

    @Test func eoseTrackerThatAwaitsEveryTargetAlsoWaitsForUnconnectedOnes() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example", "wss://b.example", "wss://c.example"],
            epoch: 1,
            allowsGrace: false,
            callback: {}
        )
        tracker.awaitsEveryTarget = true
        tracker.markSubscribed(relayURL: "wss://a.example")
        tracker.recordEOSE(from: "wss://a.example")
        #expect(!tracker.isComplete)
        tracker.dropRelay("wss://b.example")
        #expect(!tracker.isComplete)
        tracker.markSubscribed(relayURL: "wss://c.example")
        #expect(!tracker.isComplete)
        tracker.recordEOSE(from: "wss://c.example")
        #expect(tracker.isComplete)
    }

    @Test func eoseTrackerCompletesWhenAllTargetsDropBeforeSending() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example", "wss://b.example"],
            epoch: 2,
            allowsGrace: false,
            callback: {}
        )
        tracker.dropRelay("wss://a.example")
        #expect(!tracker.isComplete)
        tracker.dropRelay("wss://b.example")
        #expect(tracker.isComplete)
    }

    @Test func eoseTrackerAcceptsEOSEWithoutPriorMarkSubscribed() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example"],
            epoch: 3,
            allowsGrace: true,
            callback: {}
        )
        tracker.recordEOSE(from: "wss://a.example")
        #expect(tracker.didSend)
        #expect(tracker.receivedEOSE)
        #expect(tracker.isComplete)
        let shouldScheduleGrace = tracker.consumeGraceSchedule()
        #expect(!shouldScheduleGrace)
    }

    @Test func eoseTrackerSchedulesGraceOnceWhenStragglerRemains() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example", "wss://b.example", "wss://c.example"],
            epoch: 4,
            allowsGrace: true,
            callback: {}
        )
        tracker.markSubscribed(relayURL: "wss://a.example")
        tracker.markSubscribed(relayURL: "wss://b.example")
        tracker.markSubscribed(relayURL: "wss://c.example")
        let graceBeforeEOSE = tracker.consumeGraceSchedule()
        #expect(!graceBeforeEOSE)

        tracker.recordEOSE(from: "wss://a.example")
        #expect(!tracker.isComplete)
        let firstGrace = tracker.consumeGraceSchedule()
        #expect(firstGrace)
        let duplicateGrace = tracker.consumeGraceSchedule()
        #expect(!duplicateGrace)

        tracker.recordEOSE(from: "wss://b.example")
        #expect(!tracker.isComplete)
        let graceAfterSecondEOSE = tracker.consumeGraceSchedule()
        #expect(!graceAfterSecondEOSE)
    }

    @Test func eoseTrackerNeverSchedulesGraceWithoutOptIn() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example", "wss://b.example"],
            epoch: 7,
            allowsGrace: false,
            callback: {}
        )
        tracker.markSubscribed(relayURL: "wss://a.example")
        tracker.markSubscribed(relayURL: "wss://b.example")
        tracker.recordEOSE(from: "wss://a.example")
        #expect(!tracker.isComplete)
        let grace = tracker.consumeGraceSchedule()
        #expect(!grace)
        #expect(!tracker.graceScheduled)

        tracker.recordEOSE(from: "wss://b.example")
        #expect(tracker.isComplete)
    }

    @Test func eoseTrackerFailedSendClearsDidSendWhileOtherTargetsConnect() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example", "wss://b.example"],
            epoch: 5,
            allowsGrace: false,
            callback: {}
        )
        tracker.markSubscribed(relayURL: "wss://a.example")
        tracker.markSendFailed(relayURL: "wss://a.example")
        #expect(!tracker.didSend)
        #expect(!tracker.isComplete)

        tracker.markSubscribed(relayURL: "wss://b.example")
        tracker.recordEOSE(from: "wss://b.example")
        #expect(tracker.isComplete)
    }

    @Test func eoseTrackerIgnoresUnsolicitedEOSEFromUntrackedRelay() {
        var tracker = NostrRelayEOSETracker(
            relayURLs: ["wss://a.example"],
            epoch: 6,
            allowsGrace: false,
            callback: {}
        )
        tracker.recordEOSE(from: "wss://rogue.example")
        #expect(!tracker.didSend)
        #expect(!tracker.receivedEOSE)
        #expect(!tracker.isComplete)
    }

    // MARK: - NostrRelayBackoffPolicy

    @Test func backoffPolicyAppliesExponentialCapAndSymmetricJitter() {
        let policy = NostrRelayBackoffPolicy(
            initialBackoffInterval: 2.0,
            maxBackoffInterval: 10.0,
            backoffMultiplier: 2.0,
            maxReconnectAttempts: 5,
            jitterRatio: 0.25,
            failureCooldownSeconds: 300
        )

        let firstLow = policy.backoffInterval(forAttempt: 1, jitterUnit: 0.0)
        #expect(firstLow.base == 2.0)
        #expect(firstLow.jittered == 1.5)

        let firstHigh = policy.backoffInterval(forAttempt: 1, jitterUnit: 1.0)
        #expect(firstHigh.base == 2.0)
        #expect(firstHigh.jittered == 2.5)

        let capped = policy.backoffInterval(forAttempt: 10, jitterUnit: 0.5)
        #expect(capped.base == 10.0)
        #expect(capped.jittered == 10.0)
    }

    @Test func backoffPolicyClassifiesPermanentErrorsAndDecaysAfterCooldown() {
        let policy = NostrRelayBackoffPolicy.default
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let badServer = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)

        #expect(policy.isPermanentDisconnectError(badServer))
        #expect(!policy.isPermanentDisconnectError(timeout))

        #expect(
            policy.isPermanentlyFailed(
                reconnectAttempts: 1,
                lastError: badServer,
                lastDisconnectedAt: now.addingTimeInterval(-10),
                now: now
            )
        )

        // Past cooldown, failure decays so the relay gets another chance.
        #expect(
            !policy.isPermanentlyFailed(
                reconnectAttempts: policy.maxReconnectAttempts,
                lastError: badServer,
                lastDisconnectedAt: now.addingTimeInterval(-policy.failureCooldownSeconds),
                now: now
            )
        )
    }

    @Test func backoffPolicyRetriesBadServerResponseOverTorWhileKeepingDNSPermanent() {
        let policy = NostrRelayBackoffPolicy.default
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let badServer = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let cannotFindHost = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)

        // Over Tor, a single exit node returning -1011 must retry with backoff instead of instant ban.
        #expect(!policy.isPermanentDisconnectError(badServer, viaTor: true))
        #expect(
            !policy.isPermanentlyFailed(
                reconnectAttempts: 1,
                lastError: badServer,
                lastDisconnectedAt: now.addingTimeInterval(-10),
                now: now,
                viaTor: true
            )
        )

        // DNS host-not-found stays permanent even over Tor.
        #expect(
            policy.isPermanentlyFailed(
                reconnectAttempts: 1,
                lastError: cannotFindHost,
                lastDisconnectedAt: now.addingTimeInterval(-10),
                now: now,
                viaTor: true
            )
        )
    }

    @Test func diagnosticDescriptionClarifiesTorSOCKS5BadURL() {
        let badURL = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL)
        let torMessage = NostrRelayManager.diagnosticDescription(for: badURL, viaTor: true)
        #expect(torMessage.contains("SOCKS5"))
        #expect(torMessage.contains("-1000"))

        let directMessage = NostrRelayManager.diagnosticDescription(for: badURL, viaTor: false)
        #expect(directMessage == badURL.localizedDescription)
    }
}
