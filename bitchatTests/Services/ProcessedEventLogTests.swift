import Foundation
import Testing
@testable import bitchat

struct ProcessedEventLogTests {
    @Test func anEmptyLogContainsNothing() {
        let log = ProcessedEventLog()
        #expect(log.ids.isEmpty)
        #expect(log.contains("evt") == false)
    }

    @Test func idsAreKeptInFirstSeenOrder() {
        var log = ProcessedEventLog()
        let added = log.append(["a", "b", "c"], cap: 10)
        #expect(added)
        #expect(log.ids == ["a", "b", "c"])
    }

    @Test func aRepeatedIdIsNotStoredAgain() {
        var log = ProcessedEventLog()
        _ = log.append(["a", "b"], cap: 10)
        let added = log.append(["b", "c", "a"], cap: 10)
        #expect(added)
        #expect(log.ids == ["a", "b", "c"])
    }

    @Test func aBatchOfOnlyDuplicatesAddsNothing() {
        var log = ProcessedEventLog(ids: ["a", "b"])
        let added = log.append(["b", "a", "b"], cap: 10)
        #expect(added == false)
        #expect(log.ids == ["a", "b"])
    }

    @Test func duplicatesInsideOneBatchCollapse() {
        var log = ProcessedEventLog()
        _ = log.append(["a", "a", "b", "a", "b"], cap: 10)
        #expect(log.ids == ["a", "b"])
    }

    @Test func aFileWithDuplicateIdsLoadsOnceEach() {
        let log = ProcessedEventLog(ids: ["a", "b", "a", "c", "b"])
        #expect(log.ids == ["a", "b", "c"])
        #expect(log.contains("a"))
        #expect(log.contains("b"))
        #expect(log.contains("c"))
    }

    @Test func trimmingForgetsAnIdThatNoLongerRemains() {
        var log = ProcessedEventLog(ids: ["a", "a", "b"])
        _ = log.append(["c"], cap: 2)
        #expect(log.ids == ["b", "c"])
        #expect(log.contains("a") == false)
        let added = log.append(["a"], cap: 2)
        #expect(added)
        #expect(log.ids == ["c", "a"])
    }

    @Test func theCapDropsTheOldestIds() {
        var log = ProcessedEventLog()
        _ = log.append(["a", "b", "c", "d", "e"], cap: 3)
        #expect(log.ids == ["c", "d", "e"])
        #expect(log.contains("a") == false)
        #expect(log.contains("b") == false)
        #expect(log.contains("e"))
    }

    @Test func aLaterAppendStillDropsFromTheFront() {
        var log = ProcessedEventLog(ids: ["a", "b", "c"])
        _ = log.append(["d"], cap: 3)
        #expect(log.ids == ["b", "c", "d"])
    }

    @Test func loweringTheCapOnAnExistingLogTrimsWithoutANewId() {
        var log = ProcessedEventLog(ids: ["a", "b", "c", "d"])
        let added = log.append([], cap: 2)
        #expect(added == false)
        #expect(log.ids == ["c", "d"])
    }

    @Test func raisingTheCapDoesNotBringBackEvictedIds() {
        var log = ProcessedEventLog()
        _ = log.append(["a", "b", "c"], cap: 2)
        _ = log.append([], cap: 10)
        #expect(log.ids == ["b", "c"])
        _ = log.append(["a"], cap: 10)
        #expect(log.ids == ["b", "c", "a"])
    }

    @Test func aCapOfZeroAddsNothing() {
        var log = ProcessedEventLog(ids: ["a"])
        let added = log.append(["b"], cap: 0)
        #expect(added == false)
        #expect(log.ids == ["a"])
    }

    @Test func aNegativeCapAddsNothing() {
        var log = ProcessedEventLog()
        let added = log.append(["a"], cap: -1)
        #expect(added == false)
        #expect(log.ids.isEmpty)
    }

    @Test func emptyIdsDoNotOccupyASlot() {
        var log = ProcessedEventLog()
        let added = log.append(["", "a", ""], cap: 1)
        #expect(added)
        #expect(log.ids == ["a"])
        let onlyEmpty = log.append([""], cap: 1)
        #expect(onlyEmpty == false)
    }

    @Test func aCapOfOneKeepsTheNewestId() {
        var log = ProcessedEventLog()
        _ = log.append(["a"], cap: 1)
        _ = log.append(["b"], cap: 1)
        _ = log.append(["c"], cap: 1)
        #expect(log.ids == ["c"])
        #expect(log.contains("a") == false)
        #expect(log.contains("b") == false)
    }

    @Test func manyAppendsStayInsideTheCapAndStayUnique() {
        var log = ProcessedEventLog()
        for round in 0..<40 {
            let id = "evt-\(round % 7)"
            _ = log.append([id, "fresh-\(round)"], cap: 10)
            #expect(log.ids.count <= 10)
            #expect(Set(log.ids).count == log.ids.count)
            for stored in log.ids {
                #expect(log.contains(stored))
            }
        }
        #expect(log.ids.count == 10)
    }

    @Test func twoLogsWithTheSameIdsAreEqual() {
        let left = ProcessedEventLog(ids: ["a", "b", "a"])
        var right = ProcessedEventLog()
        _ = right.append(["a", "b"], cap: 5)
        #expect(left == right)
    }

    @Test func orderMattersForEquality() {
        let olderFirst = ProcessedEventLog(ids: ["a", "b"])
        let newerFirst = ProcessedEventLog(ids: ["b", "a"])
        #expect(olderFirst != newerFirst)
    }

    @Test func aDuplicateInTheMiddleDoesNotSurviveTheCap() {
        var log = ProcessedEventLog(ids: ["a", "b", "a", "c", "a"])
        #expect(log.ids == ["a", "b", "c"])
        _ = log.append(["d"], cap: 3)
        #expect(log.ids == ["b", "c", "d"])
        #expect(log.contains("a") == false)
        #expect(log.contains("b"))
    }

    @Test func appendingTheNewestIdAgainDoesNotMoveIt() {
        var log = ProcessedEventLog(ids: ["a", "b", "c"])
        let added = log.append(["c"], cap: 3)
        #expect(added == false)
        #expect(log.ids == ["a", "b", "c"])
    }

    @Test func theOldestIdCanBeRelearnedAfterItFallsOut() {
        var log = ProcessedEventLog()
        _ = log.append(["a", "b", "c"], cap: 2)
        #expect(log.contains("a") == false)
        _ = log.append(["a"], cap: 2)
        #expect(log.ids == ["c", "a"])
    }
}
