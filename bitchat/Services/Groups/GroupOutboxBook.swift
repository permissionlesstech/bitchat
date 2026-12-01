import Foundation

/// In-memory rules for the group Nostr outbox.
///
/// The store keeps encryption and disk. This book decides which pending
/// messages stay, which member is done, and which undelivered messages the
/// UI should mark failed. Caps are arguments so a test can use a handful of
/// slots without changing the production limits.
@MainActor
struct GroupOutboxBook {
    struct Limits: Equatable {
        var maxMessagesPerGroup: Int = 100
        var maxTotalMessages: Int = 400
        var messageTTLSeconds: TimeInterval = 24 * 60 * 60
        var maxSendAttempts: Int = 8

        static let production = Limits()
    }

    private(set) var entries: [GroupOutboxStore.Entry] = []
    let limits: Limits

    init(entries: [GroupOutboxStore.Entry] = [], limits: Limits = .production) {
        self.entries = entries
        self.limits = limits
    }

    /// Replaces any queued copy of the same group message, then drops the
    /// oldest rows past the per-group cap and the global cap. The returned
    /// rows are the ones that no longer fit.
    @discardableResult
    mutating func enqueue(_ entry: GroupOutboxStore.Entry) -> [GroupOutboxStore.Entry] {
        guard !entry.pendingMemberFingerprints.isEmpty else { return [] }
        entries.removeAll { $0.groupID == entry.groupID && $0.messageID == entry.messageID }
        entries.append(entry)

        var evicted: [GroupOutboxStore.Entry] = []
        let groupIndices = entries.indices.filter { entries[$0].groupID == entry.groupID }
        if groupIndices.count > limits.maxMessagesPerGroup {
            let overflowCount = groupIndices.count - limits.maxMessagesPerGroup
            let indicesToDrop = Set(groupIndices.prefix(overflowCount))
            for index in indicesToDrop.sorted() {
                evicted.append(entries[index])
            }
            entries = entries.enumerated().compactMap { indicesToDrop.contains($0.offset) ? nil : $0.element }
        }
        if entries.count > limits.maxTotalMessages {
            let overflow = entries.count - limits.maxTotalMessages
            evicted.append(contentsOf: entries.prefix(overflow))
            entries.removeFirst(overflow)
        }
        return evicted
    }

    /// Confirms one member. The entry is removed once nobody is left.
    /// `shouldMarkSent` is true only for the first relay confirmation.
    mutating func markDelivered(
        messageID: String,
        groupID: Data,
        memberFingerprint: String
    ) -> (remainingEntry: GroupOutboxStore.Entry?, shouldMarkSent: Bool) {
        guard let index = entries.firstIndex(where: { $0.groupID == groupID && $0.messageID == messageID }) else {
            return (nil, false)
        }
        var entry = entries[index]
        guard entry.pendingMemberFingerprints.remove(memberFingerprint) != nil else {
            return (entry, false)
        }
        entry.attemptsByMember.removeValue(forKey: memberFingerprint)
        let wasFirstNostrConfirm = !entry.hadAnyNostrConfirmation
        entry.hadAnyNostrConfirmation = true
        if entry.pendingMemberFingerprints.isEmpty {
            entries.remove(at: index)
            return (nil, wasFirstNostrConfirm)
        }
        entries[index] = entry
        return (entry, wasFirstNostrConfirm)
    }

    /// Counts one confirmed-relay failure for a single member. Other members
    /// keep their own counters. The entry is removed only when that member
    /// was the last one still pending and they have used their attempts.
    @discardableResult
    mutating func recordRelayAttemptFailure(
        messageID: String,
        groupID: Data,
        memberFingerprint: String
    ) -> GroupOutboxStore.Entry? {
        guard let index = entries.firstIndex(where: { $0.groupID == groupID && $0.messageID == messageID }),
              entries[index].pendingMemberFingerprints.contains(memberFingerprint) else {
            return nil
        }
        let nextAttempts = (entries[index].attemptsByMember[memberFingerprint] ?? 0) + 1
        if nextAttempts >= limits.maxSendAttempts {
            entries[index].pendingMemberFingerprints.remove(memberFingerprint)
            entries[index].attemptsByMember.removeValue(forKey: memberFingerprint)
            if entries[index].pendingMemberFingerprints.isEmpty {
                return entries.remove(at: index)
            }
        } else {
            entries[index].attemptsByMember[memberFingerprint] = nextAttempts
        }
        return nil
    }

    /// Drops messages whose group is gone, whose recipients have all left,
    /// or whose age is past the TTL. Undelivered drops are returned so the
    /// composer can stop showing them as still sending. A message that
    /// already reached the mesh or any relay is not reported as a failure.
    mutating func prune(now: Date, validMembersByGroupID: [Data: Set<String>]) -> [GroupOutboxStore.Entry] {
        var failed: [GroupOutboxStore.Entry] = []
        var kept: [GroupOutboxStore.Entry] = []
        kept.reserveCapacity(entries.count)

        for var entry in entries {
            guard let validMembers = validMembersByGroupID[entry.groupID] else {
                if !Self.wasDelivered(entry) {
                    failed.append(entry)
                }
                continue
            }
            if now.timeIntervalSince(entry.createdAt) > limits.messageTTLSeconds {
                if !Self.wasDelivered(entry) {
                    failed.append(entry)
                }
                continue
            }
            let filteredMembers = entry.pendingMemberFingerprints.intersection(validMembers)
            if filteredMembers != entry.pendingMemberFingerprints {
                entry.pendingMemberFingerprints = filteredMembers
                entry.attemptsByMember = entry.attemptsByMember.filter { filteredMembers.contains($0.key) }
            }
            if entry.pendingMemberFingerprints.isEmpty {
                if !Self.wasDelivered(entry) {
                    failed.append(entry)
                }
                continue
            }
            kept.append(entry)
        }
        entries = kept
        return failed
    }

    mutating func removeGroup(withID groupID: Data) {
        entries.removeAll { $0.groupID == groupID }
    }

    private static func wasDelivered(_ entry: GroupOutboxStore.Entry) -> Bool {
        entry.hadMeshDeliveryAtSend || entry.hadAnyNostrConfirmation
    }
}
