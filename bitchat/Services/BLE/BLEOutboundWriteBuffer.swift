import Foundation

struct BLEOutboundWritePriority: Comparable {
    let level: Int
    let suborder: Int

    static let high = BLEOutboundWritePriority(level: 0, suborder: 0)

    static func fragment(totalFragments: Int) -> BLEOutboundWritePriority {
        BLEOutboundWritePriority(level: 1, suborder: max(1, min(totalFragments, Int(UInt16.max))))
    }

    static let fileTransfer = BLEOutboundWritePriority(level: 2, suborder: Int.max - 1)
    static let low = BLEOutboundWritePriority(level: 2, suborder: Int.max)

    static func < (lhs: BLEOutboundWritePriority, rhs: BLEOutboundWritePriority) -> Bool {
        if lhs.level != rhs.level { return lhs.level < rhs.level }
        return lhs.suborder < rhs.suborder
    }
}

struct BLEPendingWrite {
    let priority: BLEOutboundWritePriority
    let data: Data
}

struct BLEOutboundWriteBuffer {
    enum EnqueueResult {
        case enqueued(trimmedBytes: Int, remainingBytes: Int)
        case oversized(bytes: Int)
    }

    private struct PeripheralWriteQueue {
        var items: [BLEPendingWrite] = []
        var head: Int = 0
        var totalBytes: Int = 0

        var activeCount: Int { items.count &- head }
        var isEmpty: Bool { head >= items.count }

        mutating func compactIfNeeded() {
            guard head > 0 else { return }
            if head >= items.count {
                items.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= 32 && head &* 2 >= items.count {
                items.removeFirst(head)
                head = 0
            }
        }
    }

    private var queuesByPeripheralID: [String: PeripheralWriteQueue] = [:]

    var isEmpty: Bool {
        queuesByPeripheralID.isEmpty
    }

    var peripheralIDs: [String] {
        Array(queuesByPeripheralID.keys)
    }

    mutating func removeAll() {
        queuesByPeripheralID.removeAll()
    }

    mutating func enqueue(
        data: Data,
        for peripheralID: String,
        priority: BLEOutboundWritePriority,
        capBytes: Int
    ) -> EnqueueResult {
        enqueueReportingAcceptance(
            data: data,
            for: peripheralID,
            priority: priority,
            capBytes: capBytes
        ).result
    }

    /// Enqueues while also reporting whether the newly offered write survived
    /// priority trimming. `EnqueueResult.enqueued` alone cannot express that:
    /// a full queue may immediately trim the new lowest-priority item.
    mutating func enqueueReportingAcceptance(
        data: Data,
        for peripheralID: String,
        priority: BLEOutboundWritePriority,
        capBytes: Int
    ) -> (result: EnqueueResult, accepted: Bool) {
        guard data.count <= capBytes else {
            return (.oversized(bytes: data.count), false)
        }

        // Pop before mutating so `entry.items` stays uniquely referenced (no COW copy).
        var entry = queuesByPeripheralID.removeValue(forKey: peripheralID) ?? PeripheralWriteQueue()
        let item = BLEPendingWrite(priority: priority, data: data)

        // Fast path: append when empty or priority >= tail (common case for fragment trains).
        let insertIndex: Int
        if entry.isEmpty || !(item.priority < entry.items[entry.items.count - 1].priority) {
            insertIndex = entry.items.count
            entry.items.append(item)
        } else {
            // Binary search for the first element with `item.priority < elem.priority`
            // preserving FIFO order among equal-priority items.
            var lo = entry.head
            var hi = entry.items.count
            while lo < hi {
                let mid = (lo &+ hi) &>> 1
                if item.priority < entry.items[mid].priority {
                    hi = mid
                } else {
                    lo = mid &+ 1
                }
            }
            insertIndex = lo
            entry.items.insert(item, at: insertIndex)
        }
        entry.totalBytes += data.count

        var trimmedBytes = 0
        while entry.totalBytes > capBytes && !entry.isEmpty {
            let removed = entry.items.removeLast()
            trimmedBytes += removed.data.count
            entry.totalBytes -= removed.data.count
        }
        let accepted = insertIndex < entry.items.count

        if !entry.isEmpty {
            entry.compactIfNeeded()
            queuesByPeripheralID[peripheralID] = entry
        }
        return (.enqueued(trimmedBytes: trimmedBytes, remainingBytes: entry.totalBytes), accepted)
    }

    /// Drains pending writes in place from `head` in O(sent) without removing
    /// and re-prepending unsent items under backpressure.
    @discardableResult
    mutating func drain(for peripheralID: String, while send: (BLEPendingWrite) -> Bool) -> Int {
        guard var entry = queuesByPeripheralID.removeValue(forKey: peripheralID) else {
            return 0
        }
        var sent = 0
        while entry.head < entry.items.count {
            let item = entry.items[entry.head]
            guard send(item) else { break }
            entry.totalBytes -= item.data.count
            entry.head &+= 1
            sent &+= 1
        }
        if !entry.isEmpty {
            entry.compactIfNeeded()
            queuesByPeripheralID[peripheralID] = entry
        }
        return sent
    }

    mutating func takeAll(for peripheralID: String) -> [BLEPendingWrite] {
        guard let entry = queuesByPeripheralID.removeValue(forKey: peripheralID), !entry.isEmpty else {
            return []
        }
        return entry.head == 0 ? entry.items : Array(entry.items[entry.head...])
    }

    /// Drops link-specific ciphertext when that physical link is gone. Keeping
    /// the dictionary entry would let rotating peripheral UUIDs accumulate a
    /// fresh per-link byte cap indefinitely.
    mutating func discardAll(for peripheralID: String) {
        queuesByPeripheralID[peripheralID] = nil
    }

    mutating func prepend(_ items: [BLEPendingWrite], for peripheralID: String) {
        guard !items.isEmpty else { return }
        var entry = queuesByPeripheralID.removeValue(forKey: peripheralID) ?? PeripheralWriteQueue()
        let addedBytes = items.reduce(0) { $0 + $1.data.count }
        if entry.head > 0 {
            entry.items.removeFirst(entry.head)
            entry.head = 0
        }
        entry.items.insert(contentsOf: items, at: 0)
        entry.totalBytes += addedBytes
        queuesByPeripheralID[peripheralID] = entry
    }
}
