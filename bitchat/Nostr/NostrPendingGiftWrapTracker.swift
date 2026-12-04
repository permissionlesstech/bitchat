import Foundation

/// Bounded FIFO tracker for outbound kind-1059 gift-wrap event IDs so relay
/// `OK` acknowledgements can be logged at info level without unbounded growth.
@MainActor
final class NostrPendingGiftWrapTracker {
    private struct Slot {
        let id: String
        let generation: UInt64
    }

    private let capacity: Int
    private(set) var ids = Set<String>()
    private var ring: [Slot] = []
    private var head: Int = 0
    private var generationByID: [String: UInt64] = [:]
    private var nextGeneration: UInt64 = 1

    /// Live ids in insertion order. An ack leaves a tombstone, and registering
    /// the same id again gets a new generation so the old slot stays dead.
    var order: [String] {
        guard head < ring.count else { return [] }
        return ring[head...].compactMap { slot in
            generationByID[slot.id] == slot.generation ? slot.id : nil
        }
    }

    init(capacity: Int = 512) {
        self.capacity = max(1, capacity)
    }

    func register(id: String) {
        guard ids.insert(id).inserted else { return }
        let generation = nextGeneration
        nextGeneration &+= 1
        generationByID[id] = generation
        ring.append(Slot(id: id, generation: generation))
        evictOverflow()
        reclaimTombstones()
    }

    @discardableResult
    func remove(id: String) -> Bool {
        guard ids.remove(id) != nil else { return false }
        generationByID.removeValue(forKey: id)
        reclaimTombstones()
        return true
    }

    func clear() {
        ids.removeAll()
        ring.removeAll()
        generationByID.removeAll()
        head = 0
    }

    private func evictOverflow() {
        while ids.count > capacity, head < ring.count {
            let slot = ring[head]
            head += 1
            if generationByID[slot.id] == slot.generation {
                ids.remove(slot.id)
                generationByID.removeValue(forKey: slot.id)
            }
        }
    }

    /// Acks that arrive before the cap is full never enter `evictOverflow`,
    /// so the dead prefix has to be dropped here or the ring grows forever.
    private func reclaimTombstones() {
        while head < ring.count {
            let slot = ring[head]
            if generationByID[slot.id] == slot.generation { break }
            head += 1
        }
        guard head > 0, head &* 2 >= ring.count else { return }
        ring.removeFirst(head)
        head = 0
    }
}
