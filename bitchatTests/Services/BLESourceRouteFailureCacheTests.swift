//
// BLESourceRouteFailureCacheTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Testing
import Foundation
import BitFoundation
@testable import bitchat

struct BLESourceRouteFailureCacheTests {
    private let recipient = PeerID(str: "0102030405060708")
    private let firstMessage = BLESourceRouteConfirmation.receipt(messageID: "first")
    private let secondMessage = BLESourceRouteConfirmation.receipt(messageID: "second")
    private let config = BLESourceRouteFailureCache.Config(
        confirmationWindowSeconds: 10,
        suppressionSeconds: 60
    )

    private func attempts(_ cache: inout BLESourceRouteFailureCache, at instant: ContinuousClock.Instant) -> Bool {
        cache.shouldAttemptRoute(to: recipient, now: instant)
    }

    private func after(_ start: ContinuousClock.Instant, _ seconds: Double) -> ContinuousClock.Instant {
        start.advanced(by: .seconds(seconds))
    }

    @Test func allowsRoutingByDefault() {
        var cache = BLESourceRouteFailureCache(config: config)
        #expect(attempts(&cache, at: ContinuousClock.now))
    }

    @Test func unconfirmedRoutedSendSuppressesRouting() {
        var cache = BLESourceRouteFailureCache(config: config)
        let t0 = ContinuousClock.now

        cache.noteRoutedSend(to: recipient, awaiting: firstMessage, now: t0)
        // Inside the confirmation window: keep routing.
        #expect(attempts(&cache, at: after(t0, 5)))
        // Past the window with no receipt: route failed, flood.
        #expect(!attempts(&cache, at: after(t0, 11)))
        // Still suppressed for the suppression TTL.
        #expect(!attempts(&cache, at: after(t0, 40)))
        // Suppression lapses: routing may be attempted again.
        #expect(attempts(&cache, at: after(t0, 11 + 61)))
    }

    @Test func recipientReceiptConfirmsRoutedSend() {
        var cache = BLESourceRouteFailureCache(config: config)
        let t0 = ContinuousClock.now

        cache.noteRoutedSend(to: recipient, awaiting: firstMessage, now: t0)
        cache.stopAwaiting(firstMessage, from: recipient)
        // Confirmed: no suppression even long after the window.
        #expect(attempts(&cache, at: after(t0, 30)))
    }

    @Test func receiptForAnotherMessageDoesNotConfirm() {
        var cache = BLESourceRouteFailureCache(config: config)
        let t0 = ContinuousClock.now

        cache.noteRoutedSend(to: recipient, awaiting: firstMessage, now: t0)
        cache.stopAwaiting(secondMessage, from: recipient)
        cache.stopAwaiting(.handshake, from: recipient)
        #expect(!attempts(&cache, at: after(t0, 11)))
    }

    @Test func receiptFromAnotherPeerDoesNotConfirm() {
        var cache = BLESourceRouteFailureCache(config: config)
        let t0 = ContinuousClock.now

        cache.noteRoutedSend(to: recipient, awaiting: firstMessage, now: t0)
        cache.stopAwaiting(firstMessage, from: PeerID(str: "1112131415161718"))
        #expect(!attempts(&cache, at: after(t0, 11)))
    }

    @Test func everyRoutedMessageNeedsItsOwnReceipt() {
        var cache = BLESourceRouteFailureCache(config: config)
        let t0 = ContinuousClock.now

        cache.noteRoutedSend(to: recipient, awaiting: firstMessage, now: t0)
        cache.noteRoutedSend(to: recipient, awaiting: secondMessage, now: after(t0, 4))
        cache.stopAwaiting(firstMessage, from: recipient)
        // The second message has its own window, counted from its own send.
        #expect(attempts(&cache, at: after(t0, 11)))
        #expect(!attempts(&cache, at: after(t0, 15)))
    }

    @Test func completedHandshakeConfirmsRoutedHandshakeOnly() {
        var cache = BLESourceRouteFailureCache(config: config)
        let t0 = ContinuousClock.now

        cache.noteRoutedSend(to: recipient, awaiting: .handshake, now: t0)
        cache.stopAwaiting(.handshake, from: recipient)
        #expect(attempts(&cache, at: after(t0, 30)))

        cache.noteRoutedSend(to: recipient, awaiting: firstMessage, now: after(t0, 30))
        cache.stopAwaiting(.handshake, from: recipient)
        #expect(!attempts(&cache, at: after(t0, 41)))
    }

    @Test func receiptDoesNotLiftActiveSuppression() {
        var cache = BLESourceRouteFailureCache(config: config)
        let t0 = ContinuousClock.now

        cache.noteRoutedSend(to: recipient, awaiting: firstMessage, now: t0)
        // Trip the failure → suppression starts at t0+15.
        #expect(!attempts(&cache, at: after(t0, 15)))
        // The receipt may answer a flooded copy; suppression holds.
        cache.stopAwaiting(firstMessage, from: recipient)
        #expect(!attempts(&cache, at: after(t0, 20)))
        #expect(attempts(&cache, at: after(t0, 15 + 61)))
    }

    @Test func resendOfAnUnconfirmedMessageKeepsItsDeadline() {
        var cache = BLESourceRouteFailureCache(config: config)
        let t0 = ContinuousClock.now

        cache.noteRoutedSend(to: recipient, awaiting: firstMessage, now: t0)
        cache.noteRoutedSend(to: recipient, awaiting: firstMessage, now: after(t0, 8))
        // Deadline runs from the first unconfirmed send.
        #expect(!attempts(&cache, at: after(t0, 11)))
    }

    @Test func sendsBeyondTheCapStartNoWaitOfTheirOwn() {
        var cache = BLESourceRouteFailureCache(config: config)
        let t0 = ContinuousClock.now

        for index in 0..<(BLESourceRouteFailureCache.maxAwaitedPerRecipient + 8) {
            cache.noteRoutedSend(to: recipient, awaiting: .receipt(messageID: "burst-\(index)"), now: t0)
        }
        for index in 0..<BLESourceRouteFailureCache.maxAwaitedPerRecipient {
            cache.stopAwaiting(.receipt(messageID: "burst-\(index)"), from: recipient)
        }
        // Every tracked send was confirmed; the untracked ones start no wait.
        #expect(attempts(&cache, at: after(t0, 11)))
    }

    @Test func pruneDropsExpiredEntries() {
        var cache = BLESourceRouteFailureCache(config: config)
        let t0 = ContinuousClock.now

        cache.noteRoutedSend(to: recipient, awaiting: firstMessage, now: t0)
        // Past confirmation + suppression: the entry can no longer matter.
        cache.prune(now: after(t0, 75))
        #expect(attempts(&cache, at: after(t0, 76)))
    }

    @Test func pruneKeepsEntriesThatStillMatter() {
        var cache = BLESourceRouteFailureCache(config: config)
        let t0 = ContinuousClock.now

        cache.noteRoutedSend(to: recipient, awaiting: firstMessage, now: t0)
        cache.prune(now: after(t0, 30))
        // The unconverted pending entry survives pruning and still converts
        // into a suppression on the next routing decision.
        #expect(!attempts(&cache, at: after(t0, 31)))
    }
}
