import Foundation
import Testing
@testable import bitchat

@MainActor
struct GroupOutboxBookTests {
    private let groupA = Data(repeating: 0xA1, count: 8)
    private let groupB = Data(repeating: 0xB2, count: 8)
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func limits(
        perGroup: Int = 3,
        total: Int = 5,
        ttl: TimeInterval = 100,
        attempts: Int = 3
    ) -> GroupOutboxBook.Limits {
        GroupOutboxBook.Limits(
            maxMessagesPerGroup: perGroup,
            maxTotalMessages: total,
            messageTTLSeconds: ttl,
            maxSendAttempts: attempts
        )
    }

    private func entry(
        group: Data,
        id: String,
        members: Set<String>,
        mesh: Bool = false,
        confirmed: Bool = false,
        createdAt: Date? = nil,
        attempts: [String: Int] = [:]
    ) -> GroupOutboxStore.Entry {
        GroupOutboxStore.Entry(
            groupID: group,
            messageID: id,
            payload: Data(id.utf8),
            pendingMemberFingerprints: members,
            hadMeshDeliveryAtSend: mesh,
            hadAnyNostrConfirmation: confirmed,
            createdAt: createdAt ?? now,
            attemptsByMember: attempts
        )
    }

    @Test func emptyPendingIsNotQueued() {
        var book = GroupOutboxBook(limits: limits())
        let evicted = book.enqueue(entry(group: groupA, id: "m1", members: []))
        #expect(evicted.isEmpty)
        #expect(book.entries.isEmpty)
    }

    @Test func aRepeatMessageReplacesTheQueuedCopy() {
        var book = GroupOutboxBook(limits: limits())
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice"]))
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice", "bob"]))
        #expect(book.entries.count == 1)
        #expect(book.entries[0].pendingMemberFingerprints == ["alice", "bob"])
    }

    @Test func thePerGroupCapDropsTheOldestInThatGroup() {
        var book = GroupOutboxBook(limits: limits(perGroup: 2, total: 10))
        _ = book.enqueue(entry(group: groupA, id: "a1", members: ["alice"]))
        _ = book.enqueue(entry(group: groupA, id: "a2", members: ["alice"]))
        let evicted = book.enqueue(entry(group: groupA, id: "a3", members: ["alice"]))
        #expect(evicted.map(\.messageID) == ["a1"])
        #expect(book.entries.map(\.messageID) == ["a2", "a3"])
    }

    @Test func anotherGroupDoesNotCountTowardThePerGroupCap() {
        var book = GroupOutboxBook(limits: limits(perGroup: 1, total: 10))
        _ = book.enqueue(entry(group: groupA, id: "a1", members: ["alice"]))
        let evicted = book.enqueue(entry(group: groupB, id: "b1", members: ["bob"]))
        #expect(evicted.isEmpty)
        #expect(book.entries.map(\.messageID) == ["a1", "b1"])
    }

    @Test func theGlobalCapDropsTheOldestAcrossGroups() {
        var book = GroupOutboxBook(limits: limits(perGroup: 10, total: 2))
        _ = book.enqueue(entry(group: groupA, id: "a1", members: ["alice"]))
        _ = book.enqueue(entry(group: groupB, id: "b1", members: ["bob"]))
        let evicted = book.enqueue(entry(group: groupA, id: "a2", members: ["alice"]))
        #expect(evicted.map(\.messageID) == ["a1"])
        #expect(book.entries.map(\.messageID) == ["b1", "a2"])
    }

    @Test func confirmingOneMemberLeavesTheOthersPending() {
        var book = GroupOutboxBook(limits: limits())
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice", "bob"]))
        let result = book.markDelivered(messageID: "m1", groupID: groupA, memberFingerprint: "alice")
        #expect(result.shouldMarkSent)
        #expect(result.remainingEntry?.pendingMemberFingerprints == ["bob"])
        #expect(result.remainingEntry?.hadAnyNostrConfirmation == true)
        #expect(book.entries.count == 1)
    }

    @Test func theLastConfirmationRemovesTheMessage() {
        var book = GroupOutboxBook(limits: limits())
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice"], confirmed: true))
        let result = book.markDelivered(messageID: "m1", groupID: groupA, memberFingerprint: "alice")
        #expect(result.remainingEntry == nil)
        #expect(result.shouldMarkSent == false)
        #expect(book.entries.isEmpty)
    }

    @Test func confirmingAnUnknownMemberDoesNotMarkSent() {
        var book = GroupOutboxBook(limits: limits())
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice"]))
        let result = book.markDelivered(messageID: "m1", groupID: groupA, memberFingerprint: "carol")
        #expect(result.shouldMarkSent == false)
        #expect(result.remainingEntry?.pendingMemberFingerprints == ["alice"])
    }

    @Test func oneMembersFailuresDoNotExhaustAnotherMember() {
        var book = GroupOutboxBook(limits: limits(attempts: 2))
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice", "bob"]))
        let first = book.recordRelayAttemptFailure(messageID: "m1", groupID: groupA, memberFingerprint: "alice")
        #expect(first == nil)
        #expect(book.entries[0].attemptsByMember["alice"] == 1)
        #expect(book.entries[0].pendingMemberFingerprints.contains("bob"))
        let dropped = book.recordRelayAttemptFailure(messageID: "m1", groupID: groupA, memberFingerprint: "alice")
        #expect(dropped == nil)
        #expect(book.entries[0].pendingMemberFingerprints == ["bob"])
        #expect(book.entries[0].attemptsByMember["alice"] == nil)
    }

    @Test func theLastMemberToExhaustAttemptsDropsTheMessage() {
        var book = GroupOutboxBook(limits: limits(attempts: 2))
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice"]))
        #expect(book.recordRelayAttemptFailure(messageID: "m1", groupID: groupA, memberFingerprint: "alice") == nil)
        let dropped = book.recordRelayAttemptFailure(messageID: "m1", groupID: groupA, memberFingerprint: "alice")
        #expect(dropped?.messageID == "m1")
        #expect(book.entries.isEmpty)
    }

    @Test func aFailureForSomeoneNotPendingIsIgnored() {
        var book = GroupOutboxBook(limits: limits())
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice"]))
        let dropped = book.recordRelayAttemptFailure(messageID: "m1", groupID: groupA, memberFingerprint: "zoe")
        #expect(dropped == nil)
        #expect(book.entries[0].attemptsByMember.isEmpty)
    }

    @Test func anExpiredUndeliveredMessageIsReported() {
        var book = GroupOutboxBook(limits: limits(ttl: 10))
        _ = book.enqueue(entry(group: groupA, id: "old", members: ["alice"], createdAt: now))
        let failed = book.prune(
            now: now.addingTimeInterval(11),
            validMembersByGroupID: [groupA: ["alice"]]
        )
        #expect(failed.map(\.messageID) == ["old"])
        #expect(book.entries.isEmpty)
    }

    @Test func anExpiredMessageThatAlreadyReachedTheMeshIsNotAFailure() {
        var book = GroupOutboxBook(limits: limits(ttl: 10))
        _ = book.enqueue(entry(group: groupA, id: "old", members: ["alice"], mesh: true, createdAt: now))
        let failed = book.prune(
            now: now.addingTimeInterval(11),
            validMembersByGroupID: [groupA: ["alice"]]
        )
        #expect(failed.isEmpty)
        #expect(book.entries.isEmpty)
    }

    @Test func aMessageInsideTheTtlStaysQueued() {
        var book = GroupOutboxBook(limits: limits(ttl: 10))
        _ = book.enqueue(entry(group: groupA, id: "fresh", members: ["alice"], createdAt: now))
        let failed = book.prune(
            now: now.addingTimeInterval(10),
            validMembersByGroupID: [groupA: ["alice"]]
        )
        #expect(failed.isEmpty)
        #expect(book.entries.map(\.messageID) == ["fresh"])
    }

    @Test func deletingTheGroupReportsAnUndeliveredMessage() {
        var book = GroupOutboxBook(limits: limits())
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice"]))
        _ = book.enqueue(entry(group: groupB, id: "m2", members: ["bob"], mesh: true))
        let failed = book.prune(now: now, validMembersByGroupID: [groupB: ["bob"]])
        #expect(failed.map(\.messageID) == ["m1"])
        #expect(book.entries.map(\.messageID) == ["m2"])
    }

    @Test func aDeliveredMessageInADeletedGroupIsDroppedQuietly() {
        var book = GroupOutboxBook(limits: limits())
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice"], confirmed: true))
        let failed = book.prune(now: now, validMembersByGroupID: [:])
        #expect(failed.isEmpty)
        #expect(book.entries.isEmpty)
    }

    @Test func membersWhoLeftAreRemovedWithoutFailingTheRest() {
        var book = GroupOutboxBook(limits: limits())
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice", "bob"], attempts: ["bob": 2]))
        let failed = book.prune(now: now, validMembersByGroupID: [groupA: ["alice"]])
        #expect(failed.isEmpty)
        #expect(book.entries[0].pendingMemberFingerprints == ["alice"])
        #expect(book.entries[0].attemptsByMember["bob"] == nil)
    }

    @Test func aMessageWhoseRecipientsHaveAllLeftIsAFailure() {
        var book = GroupOutboxBook(limits: limits())
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice", "bob"]))
        let failed = book.prune(now: now, validMembersByGroupID: [groupA: ["carol"]])
        #expect(failed.map(\.messageID) == ["m1"])
        #expect(book.entries.isEmpty)
    }

    @Test func aMeshDeliveredMessageWhoseRecipientsLeftIsNotAFailure() {
        var book = GroupOutboxBook(limits: limits())
        _ = book.enqueue(entry(group: groupA, id: "m1", members: ["alice"], mesh: true))
        let failed = book.prune(now: now, validMembersByGroupID: [groupA: []])
        #expect(failed.isEmpty)
        #expect(book.entries.isEmpty)
    }

    @Test func removeGroupDropsOnlyThatGroup() {
        var book = GroupOutboxBook(limits: limits())
        _ = book.enqueue(entry(group: groupA, id: "a1", members: ["alice"]))
        _ = book.enqueue(entry(group: groupB, id: "b1", members: ["bob"]))
        book.removeGroup(withID: groupA)
        #expect(book.entries.map(\.messageID) == ["b1"])
    }

    @Test func replacingAMessageMakesItTheNewestForTheGlobalCap() {
        var book = GroupOutboxBook(limits: limits(perGroup: 10, total: 2))
        _ = book.enqueue(entry(group: groupA, id: "a1", members: ["alice"]))
        _ = book.enqueue(entry(group: groupB, id: "b1", members: ["bob"]))
        let replaced = book.enqueue(entry(group: groupA, id: "a1", members: ["alice", "carol"]))
        #expect(replaced.isEmpty)
        #expect(book.entries.map(\.messageID) == ["b1", "a1"])
        let evicted = book.enqueue(entry(group: groupB, id: "c1", members: ["carol"]))
        #expect(evicted.map(\.messageID) == ["b1"])
        #expect(book.entries.map(\.messageID) == ["a1", "c1"])
        #expect(book.entries[0].pendingMemberFingerprints == ["alice", "carol"])
    }
}
