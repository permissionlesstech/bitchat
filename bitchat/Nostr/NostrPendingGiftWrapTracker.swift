import Foundation

/// Bounded FIFO tracker for outbound kind-1059 gift-wrap event IDs so relay
/// `OK` acknowledgements can be logged at info level without unbounded growth.
@MainActor
final class NostrPendingGiftWrapTracker {
    private let capacity: Int
    private(set) var ids = Set<String>()
    private(set) var order: [String] = []

    init(capacity: Int = 512) {
        self.capacity = max(1, capacity)
    }

    func register(id: String) {
        guard ids.insert(id).inserted else { return }
        order.append(id)
        while order.count > capacity {
            let oldest = order.removeFirst()
            ids.remove(oldest)
        }
    }

    @discardableResult
    func remove(id: String) -> Bool {
        let removed = ids.remove(id) != nil
        if removed {
            if ids.isEmpty {
                order.removeAll(keepingCapacity: false)
            } else if let idx = order.firstIndex(of: id) {
                order.remove(at: idx)
            }
        }
        return removed
    }

    func clear() {
        ids.removeAll()
        order.removeAll()
    }
}
