import Foundation

/// Bounded FIFO tracker for outbound kind-1059 gift-wrap event IDs so relay
/// `OK` acknowledgements can be logged at info level without unbounded growth.
@MainActor
final class NostrPendingGiftWrapTracker {
    private let capacity: Int
    private(set) var ids = Set<String>()
    private var ring: [String] = []
    private var head: Int = 0

    /// Live ids in insertion order. Tombstones from `remove` stay in `ring`
    /// until compaction so an ack does not shift the whole buffer.
    var order: [String] {
        guard head < ring.count else { return [] }
        return ring[head...].filter { ids.contains($0) }
    }

    init(capacity: Int = 512) {
        self.capacity = max(1, capacity)
    }

    func register(id: String) {
        guard ids.insert(id).inserted else { return }
        ring.append(id)
        evictOverflow()
    }

    @discardableResult
    func remove(id: String) -> Bool {
        ids.remove(id) != nil
    }

    func clear() {
        ids.removeAll()
        ring.removeAll()
        head = 0
    }

    private func evictOverflow() {
        while ids.count > capacity, head < ring.count {
            let oldest = ring[head]
            head += 1
            ids.remove(oldest)
        }
        if head >= 32, head &* 2 >= ring.count {
            ring.removeFirst(head)
            head = 0
        }
    }
}
