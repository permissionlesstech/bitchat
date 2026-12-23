import Foundation

enum BLEScheduledRelayPriority: Int, Comparable, Sendable {
    /// Broadcast floods, announces, gossip, and ephemeral public traffic.
    case low = 0
    /// Directed traffic (encrypted DMs/acks, directed fragments, courier envelopes, diagnostics).
    case normal = 1
    /// Session-critical Noise handshakes that unblock directed encrypted traffic.
    case high = 2

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct BLEScheduledRelayStore {
    static let defaultCapacity = 512

    private struct Entry {
        let workItem: DispatchWorkItem
        let priority: BLEScheduledRelayPriority
        let sequence: UInt64
    }

    private let maxCapacity: Int
    private var relays: [String: Entry] = [:]
    private var nextSequence: UInt64 = 0

    init(maxCapacity: Int = defaultCapacity) {
        self.maxCapacity = max(0, maxCapacity)
    }

    var count: Int {
        relays.count
    }

    var isEmpty: Bool {
        relays.isEmpty
    }

    func contains(messageID: String) -> Bool {
        relays[messageID] != nil
    }

    /// Admits `workItem` while enforcing `maxCapacity`. When full, evicts and
    /// cancels the oldest pending item in the lowest priority tier `<= priority`.
    /// If every pending item has strictly higher priority than `priority`,
    /// cancels `workItem` and returns `false` without disturbing existing relays.
    @discardableResult
    mutating func schedule(
        _ workItem: DispatchWorkItem,
        messageID: String,
        priority: BLEScheduledRelayPriority = .low
    ) -> Bool {
        guard maxCapacity > 0 else {
            workItem.cancel()
            return false
        }

        if let existing = relays.removeValue(forKey: messageID) {
            existing.workItem.cancel()
        } else if relays.count >= maxCapacity {
            guard let victimKey = evictionCandidateKey(forIncomingPriority: priority) else {
                workItem.cancel()
                return false
            }
            if let evicted = relays.removeValue(forKey: victimKey) {
                evicted.workItem.cancel()
            }
        }

        let sequence = nextSequence
        nextSequence &+= 1
        relays[messageID] = Entry(
            workItem: workItem,
            priority: priority,
            sequence: sequence
        )
        return true
    }

    @discardableResult
    mutating func remove(messageID: String) -> DispatchWorkItem? {
        relays.removeValue(forKey: messageID)?.workItem
    }

    @discardableResult
    mutating func cancel(messageID: String) -> Bool {
        guard let entry = relays.removeValue(forKey: messageID) else {
            return false
        }

        entry.workItem.cancel()
        return true
    }

    mutating func cancelAll() {
        relays.values.forEach { $0.workItem.cancel() }
        relays.removeAll()
    }

    private func evictionCandidateKey(forIncomingPriority incomingPriority: BLEScheduledRelayPriority) -> String? {
        var victimKey: String?
        var victimPriority: BLEScheduledRelayPriority?
        var victimSequence: UInt64 = 0

        for (key, entry) in relays {
            guard entry.priority <= incomingPriority else { continue }
            if let currentPriority = victimPriority {
                if entry.priority < currentPriority
                    || (entry.priority == currentPriority && entry.sequence < victimSequence) {
                    victimKey = key
                    victimPriority = entry.priority
                    victimSequence = entry.sequence
                }
            } else {
                victimKey = key
                victimPriority = entry.priority
                victimSequence = entry.sequence
            }
        }
        return victimKey
    }
}
