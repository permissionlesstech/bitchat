import Foundation
import Testing
@testable import bitchat

struct TokenBucketScheduleTests {
    @Test func anOldEntryFoldsIntoTheCheckpointAndALaterMessageIsAllowed() {
        var schedule = TokenBucketSchedule(buckets: [
            TokenBucketConfig(capacity: 1, refillPerSecond: 1)
        ])
        #expect(schedule.tryAdmit(at: 0, costs: [1]) == nil)
        #expect(schedule.tryAdmit(at: 0, costs: [1]) != nil)
        schedule.prune(before: 5)
        #expect(schedule.tryAdmit(at: 5, costs: [1]) == nil)
    }

    @Test func aMessageOlderThanTheCheckpointIsStillJudgedAfterIt() {
        var schedule = TokenBucketSchedule(buckets: [
            TokenBucketConfig(capacity: 2, refillPerSecond: 0)
        ])
        #expect(schedule.tryAdmit(at: 10, costs: [1]) == nil)
        schedule.prune(before: 5)
        #expect(schedule.tryAdmit(at: 4, costs: [1]) == nil)
        #expect(schedule.tryAdmit(at: 11, costs: [1]) != nil)
    }
}
