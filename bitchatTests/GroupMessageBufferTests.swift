import Foundation
import Testing
@testable import bitchat

struct GroupMessageBufferTests {
    private let start = Date(timeIntervalSince1970: 1_000)
    private let first = Data([1])
    private let second = Data([2])

    private func entry(
        _ id: UInt8,
        group: Data,
        epoch: UInt32 = 1,
        receivedAfter seconds: TimeInterval = 0,
        size: Int = 1
    ) -> GroupMessageBuffer.Entry {
        .init(
            groupID: group,
            payload: Data(repeating: id, count: size),
            messageTimestamp: start.addingTimeInterval(-120),
            receivedAt: start.addingTimeInterval(seconds),
            observedEpoch: epoch
        )
    }

    @Test
    func invitationsShareOneLimitAndReleaseOnlyJoinedGroupsOnce() {
        var buffer = GroupMessageBuffer()
        for id in UInt8(0)...32 {
            let item = entry(id, group: id.isMultiple(of: 2) ? first : second)
            let accepted = buffer.waitForInvite(item)
            #expect(accepted)
        }
        let duplicate = buffer.waitForInvite(entry(1, group: second))
        #expect(duplicate)
        let firstBatch = buffer.takeJoined([first])
        let repeated = buffer.takeJoined([first])
        let secondBatch = buffer.takeJoined([second])
        #expect(firstBatch.map(\.payload) == stride(from: 2, through: 32, by: 2).map { Data([UInt8($0)]) })
        #expect(repeated.isEmpty)
        #expect(secondBatch.map(\.payload) == stride(from: 1, through: 31, by: 2).map { Data([UInt8($0)]) })
        #expect(!buffer.hasPendingInvites)
    }

    @Test
    func keyQueuesAreIndependentAndReplayOnlyTheInstalledEpoch() {
        var buffer = GroupMessageBuffer()
        buffer.waitForKey(entry(41, group: second, epoch: 1))
        buffer.waitForKey(entry(42, group: second, epoch: 3))
        buffer.waitForKey(entry(43, group: second, epoch: 2))
        buffer.waitForKey(entry(43, group: second, epoch: 2))
        for id in UInt8(0)...32 {
            buffer.waitForKey(entry(id, group: first))
        }

        let current = buffer.takeReady(for: second, epoch: 2)
        #expect(current.map(\.payload) == [Data([43])])
        #expect(buffer.newestEpoch(for: second) == 3)
        let stale = buffer.takeReady(for: second, epoch: 1)
        let next = buffer.takeReady(for: second, epoch: 3)
        #expect(stale.isEmpty)
        #expect(next.map(\.payload) == [Data([42])])
        let other = buffer.takeReady(for: first, epoch: 1)
        #expect(other.map(\.payload) == (1...32).map { Data([UInt8($0)]) })
        #expect(buffer.groupsAwaitingKeys.isEmpty)
    }

    @Test
    func ttlUsesFirstReceiptTimeAndDuplicatesDoNotExtendIt() {
        var buffer = GroupMessageBuffer()
        for delay in [0.0, 30.0] {
            _ = buffer.waitForInvite(entry(1, group: first, receivedAfter: delay))
            buffer.waitForKey(entry(2, group: second, receivedAfter: delay))
        }
        buffer.removeExpired(at: start.addingTimeInterval(60))
        #expect(buffer.hasPendingInvites)
        #expect(buffer.newestEpoch(for: second) == 1)
        buffer.removeExpired(at: start.addingTimeInterval(61))
        #expect(!buffer.hasPendingInvites)
        #expect(buffer.groupsAwaitingKeys.isEmpty)
    }

    @Test
    func payloadLimitsAndGroupRemovalApplyToBothQueues() {
        var buffer = GroupMessageBuffer()
        let oversized = entry(1, group: first, size: 65_537)
        let accepted = buffer.waitForInvite(oversized)
        buffer.waitForKey(oversized)
        #expect(!accepted)
        #expect(!buffer.hasPendingInvites)
        #expect(buffer.groupsAwaitingKeys.isEmpty)

        for group in [first, second] {
            let item = entry(group == first ? 2 : 3, group: group, size: 65_536)
            _ = buffer.waitForInvite(item)
            buffer.waitForKey(item)
        }
        buffer.removeGroup(first)
        let joined = buffer.takeJoined([first, second])
        #expect(joined.map(\.groupID) == [second])
        #expect(buffer.groupsAwaitingKeys == [second])
    }
}
