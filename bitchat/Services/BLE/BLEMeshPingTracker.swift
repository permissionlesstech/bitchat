import BitFoundation
import Foundation

struct BLEMeshPingProbe: @unchecked Sendable {
    let peerID: PeerID
    let sentAt: Date
    let lifecycleGeneration: UInt64
    let completion: @MainActor @Sendable (MeshPingResult?) -> Void
    let timeout: DispatchWorkItem
}

/// Engine-confined /ping diagnostics state: outstanding probes keyed by
/// their unguessable nonce, plus the inbound response budget.
///
/// The budget is keyed by the physical ingress link (`BLEIngressLinkID`),
/// never a packet-claimed or link-derived `PeerID`: on an unbound BLE link
/// before any verified announce, `receivedFromPeerID` falls back to the outer
/// packet's claimed sender, which an unannounced neighbor could otherwise
/// rotate (or set to an honest peer's ID) across single-frame or fragmented
/// pings to bypass rate limiting or drain another peer's budget.
///
/// Pure state — the transport owns packet I/O, timers, and main-actor
/// completion delivery around it.
struct BLEMeshPingTracker {
    private var pendingProbes: [Data: BLEMeshPingProbe] = [:]
    private var responseLimiter = SlidingWindowResponseLimiter<BLEIngressLinkID>(
        maxResponses: TransportConfig.meshPingInboundMaxPerLink,
        window: TransportConfig.meshPingInboundWindowSeconds
    )

    mutating func register(_ probe: BLEMeshPingProbe, nonce: Data) {
        pendingProbes[nonce] = probe
    }

    /// Resolves a pong against its outstanding probe. The echoed nonce plus
    /// the sender check bind the reply to the probed peer.
    mutating func resolve(nonce: Data, from peerID: PeerID) -> BLEMeshPingProbe? {
        guard pendingProbes[nonce]?.peerID == peerID else { return nil }
        return pendingProbes.removeValue(forKey: nonce)
    }

    /// Removes a timed-out probe so its completion can fire once with nil.
    mutating func expire(nonce: Data) -> BLEMeshPingProbe? {
        pendingProbes.removeValue(forKey: nonce)
    }

    #if DEBUG
    var trackedResponseLinkCount: Int {
        responseLimiter.trackedKeyCount
    }
    #endif

    /// Whether an inbound ping delivered by this physical ingress link is within budget.
    mutating func shouldRespond(toLink link: BLEIngressLinkID, now: ContinuousClock.Instant) -> Bool {
        responseLimiter.shouldRespond(to: link, now: now)
    }

    /// Drops all probes and restores a fresh response budget (panic wipe).
    /// Returns the orphaned timeout work items for the caller to cancel.
    mutating func reset() -> [DispatchWorkItem] {
        let timeouts = pendingProbes.values.map(\.timeout)
        pendingProbes.removeAll()
        responseLimiter = SlidingWindowResponseLimiter<BLEIngressLinkID>(
            maxResponses: TransportConfig.meshPingInboundMaxPerLink,
            window: TransportConfig.meshPingInboundWindowSeconds
        )
        return timeouts
    }
}
