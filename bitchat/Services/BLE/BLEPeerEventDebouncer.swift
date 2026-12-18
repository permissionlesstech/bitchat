import BitFoundation
import Foundation

/// Times come from `ContinuousClock`, not the wall clock, so a backward
/// wall-clock step (NTP or manual change) cannot suppress disconnect or
/// reconnect notifications until wall time catches up.
struct BLEPeerEventDebouncer {
    private static let maxTrackedPeers = 512
    private var lastEmitByPeer = BoundedCache<PeerID, ContinuousClock.Instant>(capacity: maxTrackedPeers)

    var count: Int {
        lastEmitByPeer.count
    }

    @discardableResult
    mutating func shouldEmit(
        peerID: PeerID,
        now: ContinuousClock.Instant = ContinuousClock.now,
        minimumInterval: TimeInterval
    ) -> Bool {
        if let lastEmit = lastEmitByPeer.value(for: peerID),
           lastEmit.duration(to: now) < .seconds(minimumInterval) {
            return false
        }

        lastEmitByPeer.set(peerID, value: now, refreshOrder: true)
        return true
    }

    mutating func removeAll() {
        lastEmitByPeer.removeAll()
    }
}
