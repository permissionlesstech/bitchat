import Foundation

/// Pure state machine for tracking NIP-01 EOSE completion across the set of
/// relays targeted by a subscription.
///
/// Completion is scoped to relays the REQ actually reached: targets still
/// mid-connect must not hold the callback hostage until the fallback timer.
struct NostrRelayEOSETracker {
    /// Targets the REQ has not been delivered to yet (still connecting).
    var awaitingSend: Set<String>
    /// Relays that received the REQ and have not sent EOSE yet.
    var awaitingEOSE: Set<String>
    /// True once any relay received the REQ (or answered with EOSE) —
    /// completion with zero sends would mean "done" without ever asking.
    var didSend: Bool
    /// True once at least one relay has answered with EOSE.
    var receivedEOSE: Bool
    /// True once the post-first-EOSE grace timer has been scheduled for stragglers.
    var graceScheduled: Bool
    /// Opt-in for the post-first-EOSE grace deadline; without it, completion
    /// waits for every relay that got the REQ, or the fallback timer.
    let allowsGrace: Bool
    /// Set for a callback parked until Tor was ready: its tracker starts
    /// before any relay connects. Until one REQ write succeeds, a relay that
    /// fails or drops stays a target, because it may reconnect and get the
    /// REQ. The fallback timer limits the wait.
    var keepsTargetsUntilFirstSend = false
    /// Set for a caller that needs the answer of every relay: a target that is
    /// still connecting holds the completion until it answers or drops out.
    /// The fallback timer limits the wait.
    var awaitsEveryTarget = false
    /// True once a REQ write succeeded or a relay answered with EOSE.
    /// `didSend` is already true while a write is still pending.
    var hasSentREQ = false
    var callback: () -> Void
    let epoch: Int

    init(
        relayURLs: Set<String>,
        epoch: Int,
        allowsGrace: Bool,
        callback: @escaping () -> Void
    ) {
        self.awaitingSend = relayURLs
        self.awaitingEOSE = []
        self.didSend = false
        self.receivedEOSE = false
        self.graceScheduled = false
        self.allowsGrace = allowsGrace
        self.callback = callback
        self.epoch = epoch
    }

    /// Done when every relay that got the REQ has resolved, provided at least
    /// one did — or when every target dropped out entirely.
    var isComplete: Bool {
        guard awaitingEOSE.isEmpty else { return false }
        return awaitingSend.isEmpty || (didSend && !awaitsEveryTarget)
    }

    func tracks(relayURL: String) -> Bool {
        awaitingSend.contains(relayURL) || awaitingEOSE.contains(relayURL)
    }

    /// Marks the REQ as delivered to `relayURL`: EOSE completion now waits on
    /// this relay instead of the never-connected remainder.
    /// Returns `true` when state changed.
    @discardableResult
    mutating func markSubscribed(relayURL: String) -> Bool {
        guard awaitingSend.remove(relayURL) != nil else { return false }
        awaitingEOSE.insert(relayURL)
        didSend = true
        return true
    }

    /// Records an EOSE frame from `relayURL`. An EOSE proves the relay
    /// received the REQ even if the local send completion hasn't run yet.
    /// Untracked relays are ignored so an unsolicited EOSE cannot complete the tracker.
    mutating func recordEOSE(from relayURL: String) {
        guard tracks(relayURL: relayURL) else { return }
        awaitingSend.remove(relayURL)
        awaitingEOSE.remove(relayURL)
        didSend = true
        receivedEOSE = true
        hasSentREQ = true
    }

    /// Returns `true` once when at least one relay answered with EOSE while
    /// straggler relays are still pending, so the caller can schedule a short
    /// grace deadline instead of waiting the full fallback timeout. Always
    /// `false` unless the subscriber opted in (`allowsGrace`).
    mutating func consumeGraceSchedule() -> Bool {
        guard allowsGrace, receivedEOSE, !isComplete, !graceScheduled else { return false }
        graceScheduled = true
        return true
    }

    /// Drops a relay whose REQ write failed before reaching the wire. Resets
    /// `didSend` if no other relay has an in-flight REQ or answered EOSE so
    /// remaining connecting targets still get a chance to reply.
    mutating func markSendFailed(relayURL: String) {
        if holdsTargets { return awaitSendAgain(relayURL: relayURL) }
        awaitingSend.remove(relayURL)
        awaitingEOSE.remove(relayURL)
        if awaitingEOSE.isEmpty && !receivedEOSE {
            didSend = false
        }
    }

    /// Drops a relay that disconnected or failed before sending EOSE so it
    /// cannot stall initial-load callbacks.
    mutating func dropRelay(_ relayURL: String) {
        if holdsTargets { return awaitSendAgain(relayURL: relayURL) }
        awaitingSend.remove(relayURL)
        awaitingEOSE.remove(relayURL)
    }

    private var holdsTargets: Bool {
        keepsTargetsUntilFirstSend && !hasSentREQ
    }

    /// Takes back the mark of a REQ write that did not succeed.
    private mutating func awaitSendAgain(relayURL: String) {
        guard awaitingEOSE.remove(relayURL) != nil else { return }
        awaitingSend.insert(relayURL)
        didSend = !awaitingEOSE.isEmpty
    }
}
