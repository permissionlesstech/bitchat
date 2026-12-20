import Foundation

/// Bounded FIFO tracker for outbound kind-1059 gift-wrap event IDs so relay
/// `OK` acknowledgements can be logged at info level without unbounded growth.
@MainActor
final class NostrPendingGiftWrapTracker {
    private var cache: BoundedCache<String, Void>

    var ids: Set<String> { cache.keySet }
    var order: [String] { cache.orderedKeys }

    init(capacity: Int = 512) {
        self.cache = BoundedCache(capacity: max(1, capacity))
    }

    func register(id: String) {
        cache.set(id, value: (), refreshOrder: false)
    }

    @discardableResult
    func remove(id: String) -> Bool {
        cache.remove(id) != nil
    }

    func clear() {
        cache.removeAll()
    }
}
