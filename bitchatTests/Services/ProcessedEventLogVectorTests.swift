import Foundation
import Testing
@testable import bitchat

struct ProcessedEventLogVectorTests {
    @Test func cap1Width1() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0"], cap: 1)
        _ = log.append(["e1-0", "e0-0"], cap: 1)
        _ = log.append(["e2-0", "e1-0"], cap: 1)
        _ = log.append(["e3-0", "e2-0"], cap: 1)
        #expect(log.ids == ["e3-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap1Width2() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1"], cap: 1)
        _ = log.append(["e1-0", "e1-1", "e0-0"], cap: 1)
        _ = log.append(["e2-0", "e2-1", "e1-0"], cap: 1)
        _ = log.append(["e3-0", "e3-1", "e2-0"], cap: 1)
        #expect(log.ids == ["e2-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap1Width3() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2"], cap: 1)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e0-0"], cap: 1)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e1-0"], cap: 1)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e2-0"], cap: 1)
        #expect(log.ids == ["e2-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap1Width4() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2", "e0-3"], cap: 1)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e1-3", "e0-0"], cap: 1)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e2-3", "e1-0"], cap: 1)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e3-3", "e2-0"], cap: 1)
        #expect(log.ids == ["e2-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap2Width1() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0"], cap: 2)
        _ = log.append(["e1-0", "e0-0"], cap: 2)
        _ = log.append(["e2-0", "e1-0"], cap: 2)
        _ = log.append(["e3-0", "e2-0"], cap: 2)
        #expect(log.ids == ["e2-0", "e3-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap2Width2() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1"], cap: 2)
        _ = log.append(["e1-0", "e1-1", "e0-0"], cap: 2)
        _ = log.append(["e2-0", "e2-1", "e1-0"], cap: 2)
        _ = log.append(["e3-0", "e3-1", "e2-0"], cap: 2)
        #expect(log.ids == ["e3-0", "e3-1"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap2Width3() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2"], cap: 2)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e0-0"], cap: 2)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e1-0"], cap: 2)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e2-0"], cap: 2)
        #expect(log.ids == ["e3-2", "e2-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap2Width4() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2", "e0-3"], cap: 2)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e1-3", "e0-0"], cap: 2)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e2-3", "e1-0"], cap: 2)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e3-3", "e2-0"], cap: 2)
        #expect(log.ids == ["e3-3", "e2-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap3Width1() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0"], cap: 3)
        _ = log.append(["e1-0", "e0-0"], cap: 3)
        _ = log.append(["e2-0", "e1-0"], cap: 3)
        _ = log.append(["e3-0", "e2-0"], cap: 3)
        #expect(log.ids == ["e1-0", "e2-0", "e3-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap3Width2() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1"], cap: 3)
        _ = log.append(["e1-0", "e1-1", "e0-0"], cap: 3)
        _ = log.append(["e2-0", "e2-1", "e1-0"], cap: 3)
        _ = log.append(["e3-0", "e3-1", "e2-0"], cap: 3)
        #expect(log.ids == ["e2-1", "e3-0", "e3-1"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap3Width3() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2"], cap: 3)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e0-0"], cap: 3)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e1-0"], cap: 3)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e2-0"], cap: 3)
        #expect(log.ids == ["e3-0", "e3-1", "e3-2"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap3Width4() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2", "e0-3"], cap: 3)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e1-3", "e0-0"], cap: 3)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e2-3", "e1-0"], cap: 3)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e3-3", "e2-0"], cap: 3)
        #expect(log.ids == ["e3-2", "e3-3", "e2-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap4Width1() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0"], cap: 4)
        _ = log.append(["e1-0", "e0-0"], cap: 4)
        _ = log.append(["e2-0", "e1-0"], cap: 4)
        _ = log.append(["e3-0", "e2-0"], cap: 4)
        #expect(log.ids == ["e0-0", "e1-0", "e2-0", "e3-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap4Width2() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1"], cap: 4)
        _ = log.append(["e1-0", "e1-1", "e0-0"], cap: 4)
        _ = log.append(["e2-0", "e2-1", "e1-0"], cap: 4)
        _ = log.append(["e3-0", "e3-1", "e2-0"], cap: 4)
        #expect(log.ids == ["e2-0", "e2-1", "e3-0", "e3-1"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap4Width3() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2"], cap: 4)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e0-0"], cap: 4)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e1-0"], cap: 4)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e2-0"], cap: 4)
        #expect(log.ids == ["e2-2", "e3-0", "e3-1", "e3-2"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap4Width4() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2", "e0-3"], cap: 4)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e1-3", "e0-0"], cap: 4)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e2-3", "e1-0"], cap: 4)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e3-3", "e2-0"], cap: 4)
        #expect(log.ids == ["e3-0", "e3-1", "e3-2", "e3-3"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap5Width1() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0"], cap: 5)
        _ = log.append(["e1-0", "e0-0"], cap: 5)
        _ = log.append(["e2-0", "e1-0"], cap: 5)
        _ = log.append(["e3-0", "e2-0"], cap: 5)
        #expect(log.ids == ["e0-0", "e1-0", "e2-0", "e3-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap5Width2() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1"], cap: 5)
        _ = log.append(["e1-0", "e1-1", "e0-0"], cap: 5)
        _ = log.append(["e2-0", "e2-1", "e1-0"], cap: 5)
        _ = log.append(["e3-0", "e3-1", "e2-0"], cap: 5)
        #expect(log.ids == ["e1-1", "e2-0", "e2-1", "e3-0", "e3-1"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap5Width3() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2"], cap: 5)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e0-0"], cap: 5)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e1-0"], cap: 5)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e2-0"], cap: 5)
        #expect(log.ids == ["e2-1", "e2-2", "e3-0", "e3-1", "e3-2"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap5Width4() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2", "e0-3"], cap: 5)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e1-3", "e0-0"], cap: 5)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e2-3", "e1-0"], cap: 5)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e3-3", "e2-0"], cap: 5)
        #expect(log.ids == ["e2-3", "e3-0", "e3-1", "e3-2", "e3-3"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap6Width1() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0"], cap: 6)
        _ = log.append(["e1-0", "e0-0"], cap: 6)
        _ = log.append(["e2-0", "e1-0"], cap: 6)
        _ = log.append(["e3-0", "e2-0"], cap: 6)
        #expect(log.ids == ["e0-0", "e1-0", "e2-0", "e3-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap6Width2() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1"], cap: 6)
        _ = log.append(["e1-0", "e1-1", "e0-0"], cap: 6)
        _ = log.append(["e2-0", "e2-1", "e1-0"], cap: 6)
        _ = log.append(["e3-0", "e3-1", "e2-0"], cap: 6)
        #expect(log.ids == ["e1-0", "e1-1", "e2-0", "e2-1", "e3-0", "e3-1"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap6Width3() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2"], cap: 6)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e0-0"], cap: 6)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e1-0"], cap: 6)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e2-0"], cap: 6)
        #expect(log.ids == ["e2-0", "e2-1", "e2-2", "e3-0", "e3-1", "e3-2"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap6Width4() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2", "e0-3"], cap: 6)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e1-3", "e0-0"], cap: 6)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e2-3", "e1-0"], cap: 6)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e3-3", "e2-0"], cap: 6)
        #expect(log.ids == ["e2-2", "e2-3", "e3-0", "e3-1", "e3-2", "e3-3"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap7Width1() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0"], cap: 7)
        _ = log.append(["e1-0", "e0-0"], cap: 7)
        _ = log.append(["e2-0", "e1-0"], cap: 7)
        _ = log.append(["e3-0", "e2-0"], cap: 7)
        #expect(log.ids == ["e0-0", "e1-0", "e2-0", "e3-0"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap7Width2() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1"], cap: 7)
        _ = log.append(["e1-0", "e1-1", "e0-0"], cap: 7)
        _ = log.append(["e2-0", "e2-1", "e1-0"], cap: 7)
        _ = log.append(["e3-0", "e3-1", "e2-0"], cap: 7)
        #expect(log.ids == ["e0-1", "e1-0", "e1-1", "e2-0", "e2-1", "e3-0", "e3-1"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap7Width3() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2"], cap: 7)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e0-0"], cap: 7)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e1-0"], cap: 7)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e2-0"], cap: 7)
        #expect(log.ids == ["e1-2", "e2-0", "e2-1", "e2-2", "e3-0", "e3-1", "e3-2"])
        #expect(Set(log.ids).count == log.ids.count)
    }

    @Test func cap7Width4() {
        var log = ProcessedEventLog()
        _ = log.append(["e0-0", "e0-1", "e0-2", "e0-3"], cap: 7)
        _ = log.append(["e1-0", "e1-1", "e1-2", "e1-3", "e0-0"], cap: 7)
        _ = log.append(["e2-0", "e2-1", "e2-2", "e2-3", "e1-0"], cap: 7)
        _ = log.append(["e3-0", "e3-1", "e3-2", "e3-3", "e2-0"], cap: 7)
        #expect(log.ids == ["e2-1", "e2-2", "e2-3", "e3-0", "e3-1", "e3-2", "e3-3"])
        #expect(Set(log.ids).count == log.ids.count)
    }

}
