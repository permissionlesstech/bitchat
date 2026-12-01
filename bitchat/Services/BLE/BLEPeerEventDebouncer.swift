import BitFoundation
import Foundation

struct BLEPeerEventDebouncer {
    private static let maxTrackedPeers = 512
    private var lastEmitByPeer = BoundedCache<PeerID, Date>(capacity: maxTrackedPeers)

    var count: Int {
        lastEmitByPeer.count
    }

    @discardableResult
    mutating func shouldEmit(peerID: PeerID, now: Date, minimumInterval: TimeInterval) -> Bool {
        if let lastEmit = lastEmitByPeer.value(for: peerID) {
            let elapsed = now.timeIntervalSince(lastEmit)
            if elapsed >= 0 && elapsed < minimumInterval {
                return false
            }
        }

        lastEmitByPeer.set(peerID, value: now, refreshOrder: true)
        return true
    }

    mutating func removeAll() {
        lastEmitByPeer.removeAll()
    }
}
