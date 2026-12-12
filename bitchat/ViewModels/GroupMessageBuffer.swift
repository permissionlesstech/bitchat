import Foundation

/// Ciphertexts can arrive before an invitation or a rotated key. Unknown
/// groups share one bounded queue. After joining, each group has its own
/// budget so a busy group cannot evict another group's pending messages.
struct GroupMessageBuffer {
    struct Entry {
        let groupID: Data
        let payload: Data
        let messageTimestamp: Date
        let receivedAt: Date
        let observedEpoch: UInt32
    }

    private static let capacity = 32
    private static let maxPayloadBytes = 65_536
    private var awaitingInvite: [Entry] = []
    private var awaitingKey: [Data: [Entry]] = [:]

    var hasPendingInvites: Bool { !awaitingInvite.isEmpty }

    var groupsAwaitingKeys: [Data] { Array(awaitingKey.keys) }

    func newestEpoch(for groupID: Data) -> UInt32? {
        awaitingKey[groupID]?.map(\.observedEpoch).max()
    }

    /// A duplicate is already retained. Only an oversized payload is final.
    mutating func waitForInvite(_ entry: Entry) -> Bool {
        guard entry.payload.count <= Self.maxPayloadBytes else { return false }
        Self.insert(entry, into: &awaitingInvite)
        return true
    }

    mutating func waitForKey(_ entry: Entry) {
        guard entry.payload.count <= Self.maxPayloadBytes else { return }
        Self.insert(entry, into: &awaitingKey[entry.groupID, default: []])
    }

    private static func insert(_ entry: Entry, into queue: inout [Entry]) {
        guard !queue.contains(where: { $0.payload == entry.payload }) else { return }
        if queue.count >= capacity { queue.removeFirst() }
        queue.append(entry)
    }

    /// Detach the batch before delivering it. A newly learned route may
    /// synchronously trigger another flush while handling the first message.
    mutating func takeJoined(_ groupIDs: Set<Data>) -> [Entry] {
        let ready = awaitingInvite.filter { groupIDs.contains($0.groupID) }
        awaitingInvite.removeAll { groupIDs.contains($0.groupID) }
        return ready
    }

    mutating func takeReady(for groupID: Data, epoch: UInt32) -> [Entry] {
        guard let queue = awaitingKey[groupID] else { return [] }
        let future = queue.filter { $0.observedEpoch > epoch }
        awaitingKey[groupID] = future.isEmpty ? nil : future
        return queue.filter { $0.observedEpoch == epoch }
    }

    mutating func removeExpired(at now: Date) {
        let ttl = ChatGroupCoordinator.bufferedMessageTTLSeconds
        awaitingInvite.removeAll { now.timeIntervalSince($0.receivedAt) > ttl }
        for groupID in groupsAwaitingKeys {
            awaitingKey[groupID]?.removeAll { now.timeIntervalSince($0.receivedAt) > ttl }
            if awaitingKey[groupID]?.isEmpty == true {
                awaitingKey.removeValue(forKey: groupID)
            }
        }
    }

    mutating func removeGroup(_ groupID: Data) {
        awaitingKey.removeValue(forKey: groupID)
        awaitingInvite.removeAll { $0.groupID == groupID }
    }
}
