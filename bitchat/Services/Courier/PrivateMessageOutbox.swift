import BitFoundation
import Foundation

/// In-memory queues for the router. Mutations address the current entry by
/// peer and ID so a synchronous receipt cannot be undone by an older snapshot.
/// The router owns delivery decisions, cancellation and when to commit.
struct PrivateMessageOutbox {
    typealias Message = MessageOutboxStore.QueuedMessage
    private(set) var snapshot: MessageOutboxStore.Snapshot

    init(_ snapshot: MessageOutboxStore.Snapshot = [:]) {
        self.snapshot = snapshot
    }

    func message(_ id: String, for peer: PeerID) -> Message? {
        snapshot[peer]?.first { $0.messageID == id }
    }

    /// The caller retires the evicted entry after this mutation completes.
    mutating func enqueue(_ message: Message, for peer: PeerID) -> Message? {
        var message = message
        var queue = snapshot[peer] ?? []
        if let index = queue.firstIndex(where: { $0.messageID == message.messageID }) {
            let previous = queue.remove(at: index)
            if previous.content == message.content {
                message.inheritDeliveryState(from: previous)
            }
        }
        queue.append(message)
        let evicted = queue.count > PrivateMessageRetention.maxMessagesPerPeer ? queue.removeFirst() : nil
        snapshot[peer] = queue
        return evicted
    }

    mutating func merge(_ recovered: MessageOutboxStore.Snapshot) -> [(PeerID, Message)] {
        snapshot = MessageOutboxStore.merge(snapshot, recovered)
        var evictions: [(PeerID, Message)] = []
        for (peer, queue) in snapshot {
            let overflow = queue.count - PrivateMessageRetention.maxMessagesPerPeer
            guard overflow > 0 else { continue }
            evictions += queue.prefix(overflow).map { (peer, $0) }
            snapshot[peer] = Array(queue.dropFirst(overflow))
        }
        return evictions
    }

    mutating func remove(_ id: String, for peer: PeerID) -> Bool {
        guard var queue = snapshot[peer] else { return false }
        let count = queue.count
        queue.removeAll { $0.messageID == id }
        guard count != queue.count else { return false }
        snapshot[peer] = queue.isEmpty ? nil : queue
        return true
    }

    mutating func removeExpired(at now: Date) -> [(PeerID, Message)] {
        var expired: [(PeerID, Message)] = []
        for peer in Array(snapshot.keys) {
            snapshot[peer]?.removeAll { message in
                guard now.timeIntervalSince(message.timestamp) > PrivateMessageRetention.lifetime else { return false }
                expired.append((peer, message))
                return true
            }
            if snapshot[peer]?.isEmpty == true { snapshot[peer] = nil }
        }
        return expired
    }

    mutating func update(_ id: String, for peer: PeerID, _ edit: (inout Message) -> Void) -> Bool {
        guard let index = snapshot[peer]?.firstIndex(where: { $0.messageID == id }) else { return false }
        edit(&snapshot[peer, default: []][index])
        return true
    }

    mutating func recordAttempt(_ id: String, for peer: PeerID) -> Bool {
        update(id, for: peer) { $0.sendAttempts += 1 }
    }

    /// A transport-owned handshake counts as a handoff, but waiting on
    /// that same handshake again must not consume the retry budget.
    mutating func markHandoff(_ id: String, for peer: PeerID) -> Bool {
        guard message(id, for: peer)?.sendAttempts == 0 else { return false }
        return update(id, for: peer) { $0.sendAttempts = 1 }
    }

    /// Returns all outbox keys representing the same peer as `peerID` (exact
    /// match first, followed by any 16-hex/64-hex alias sharing `toShort()`).
    func aliases(for peerID: PeerID) -> [PeerID] {
        let targetShort = peerID.toShort()
        var matched: [PeerID] = []
        if snapshot[peerID] != nil {
            matched.append(peerID)
        }
        let otherAliases = snapshot.keys
            .filter { $0 != peerID && $0.toShort() == targetShort }
            .sorted()
        matched.append(contentsOf: otherAliases)
        return matched
    }

    struct Entry {
        let peerID: PeerID
        let message: Message
        let aliasOrder: Int
        let queueOrder: Int
    }

    func expandedAliases(for peerIDAliases: [PeerID]) -> [PeerID] {
        var expanded: [PeerID] = []
        var seen = Set<PeerID>()
        for alias in peerIDAliases {
            for candidateAlias in aliases(for: alias) where seen.insert(candidateAlias).inserted {
                expanded.append(candidateAlias)
            }
        }
        return expanded
    }

    /// Merges queued messages across all `aliases` into a single chronological
    /// stream so reconnect, failover, and auth-retry never reorder DMs split
    /// across ephemeral 16-hex and stable 64-hex keys.
    func entries(
        for aliases: [PeerID],
        where predicate: (PeerID, Message) -> Bool = { _, _ in true }
    ) -> [Entry] {
        var entries: [Entry] = []
        for (aliasOrder, alias) in aliases.enumerated() {
            guard let queued = snapshot[alias], !queued.isEmpty else { continue }
            for (queueOrder, message) in queued.enumerated() where predicate(alias, message) {
                entries.append(Entry(
                    peerID: alias,
                    message: message,
                    aliasOrder: aliasOrder,
                    queueOrder: queueOrder
                ))
            }
        }
        entries.sort { lhs, rhs in
            if lhs.message.timestamp != rhs.message.timestamp {
                return lhs.message.timestamp < rhs.message.timestamp
            }
            if lhs.aliasOrder != rhs.aliasOrder {
                return lhs.aliasOrder < rhs.aliasOrder
            }
            if lhs.queueOrder != rhs.queueOrder {
                return lhs.queueOrder < rhs.queueOrder
            }
            return lhs.message.messageID < rhs.message.messageID
        }
        return entries
    }
}
