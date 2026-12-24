//
// SpamFilterSyncWindowTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import bitchat

/// Gossip sync serves public mesh messages up to 6 hours old, so the filter
/// must judge that history on its own timestamps, not as one burst.
@Suite struct SpamFilterSyncWindowTests {

    private final class Harness {
        var now = Date(timeIntervalSince1970: 2_000_000)
        var arrival = ContinuousClock.now
        var nextID = 0
        lazy var filter = SpamFilter(
            clock: { [unowned self] in self.now },
            arrivalClock: { [unowned self] in self.arrival }
        )

        func send(_ content: String, sender: String = "noise:alice", minutesAgo: Double) -> SpamVerdict {
            defer { nextID += 1 }
            // A sync response arrives as one burst, 100 ms apart.
            now = now.addingTimeInterval(0.1)
            arrival = arrival.advanced(by: .milliseconds(100))
            return filter.check(
                senderKey: sender,
                messageID: "m\(nextID)",
                content: content,
                timestamp: now.addingTimeInterval(-minutesAgo * 60)
            )
        }
    }

    /// Distinct lines, so only the rule under test can fire.
    private static let lines: [String] = [
        "anyone near the north gate right now",
        "the coffee truck by stage two is open again",
        "lost a blue jacket somewhere near the food court",
        "battery at ten percent, heading to the charging tent",
        "rain is starting, bring a poncho if you have one",
        "who is going to the late set tonight",
        "the shuttle back to town leaves every half hour",
        "found some keys on a red lanyard, at the info desk",
        "water refill station near camp b is working",
        "great show, the drummer was amazing",
        "meeting my friends by the big tree at six",
        "toilets near the east field are way less busy",
        "does anyone have a spare phone cable",
        "wifi is dead but this mesh thing works fine",
        "sunset from the hill is really worth the walk"
    ]

    @Test func trustWindowCoversTheMeshSyncWindow() {
        #expect(SpamFilterConfig().maxBackdate >= TransportConfig.syncPublicMessageMaxAgeSeconds)
    }

    @Test func syncedHistoryUpToSixHoursOldIsShown() {
        let h = Harness()
        // 15 lines, one every 20 minutes, from 350 to 70 minutes ago.
        let verdicts = Self.lines.indices.map { i in
            h.send(Self.lines[i], minutesAgo: 350 - Double(i) * 20)
        }
        #expect(verdicts.allSatisfy { $0 == .allowed })
    }

    @Test func aBurstInsideOldHistoryIsStillRateLimited() {
        let h = Harness()
        // 10 lines sent within 9 seconds, three hours ago.
        let verdicts = (0..<10).map { i in
            h.send(Self.lines[i], minutesAgo: 180 - Double(i) * 0.015)
        }
        #expect(verdicts.filter { $0 == .allowed }.count == 6)
        #expect(verdicts.filter { $0 == .messageRate }.count == 4)
    }

    @Test func historyOlderThanTheSyncWindowIsStillClamped() {
        let h = Harness()
        // 10 lines from 7 to 16 hours ago: all land at the window's edge.
        let verdicts = (0..<10).map { i in
            h.send(Self.lines[i], minutesAgo: Double(16 - i) * 60)
        }
        #expect(verdicts.filter { $0 == .allowed }.count == 6)
    }

    @Test func longPostsHoursApartAreShown() {
        let h = Harness()
        let long = { (seed: Int) in
            (0..<10).map { Self.lines[(seed + $0) % Self.lines.count] }.joined(separator: ". ")
        }
        let verdicts = [300.0, 200.0, 100.0].enumerated().map { i, ago in
            h.send(long(i * 5), sender: "noise:bob", minutesAgo: ago)
        }
        #expect(verdicts.allSatisfy { $0 == .allowed })
    }

    @Test func aQuestionRepeatedHoursApartIsShown() {
        let h = Harness()
        let verdicts = [300.0, 200.0, 100.0].map { ago in
            h.send("is anyone around the camp tonight", sender: "noise:carol", minutesAgo: ago)
        }
        #expect(verdicts.allSatisfy { $0 == .allowed })
    }

    @Test func theSamePhraseFromFourPeopleHoursApartIsShown() {
        let h = Harness()
        let verdicts = [300.0, 240.0, 180.0, 120.0].enumerated().map { i, ago in
            h.send("good morning everyone, how is it going", sender: "noise:person\(i)", minutesAgo: ago)
        }
        #expect(verdicts.allSatisfy { $0 == .allowed })
    }

    // MARK: - Arrival-time cap on synced history

    /// Unrelated made-up words, so no two lines are near-copies.
    private static func prose(_ count: Int) -> [String] {
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func letter() -> Character {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Character(Unicode.Scalar(UInt8(97 + Int((seed >> 33) % 26))))
        }
        return (0..<count).map { _ in
            var text = ""
            while text.count < 40 {
                if !text.isEmpty { text.append(" ") }
                for _ in 0..<(2 + Int((seed >> 40) % 6)) { text.append(letter()) }
            }
            return String(text.prefix(40))
        }
    }

    @Test func syncedHistoryIsCappedPerSenderOnArrival() {
        let h = Harness()
        let lines = Self.prose(80)
        // 40 lines per sender, one every 7 minutes, from 350 to 77 minutes ago, in one burst.
        let alice = (0..<40).map { h.send(lines[$0], minutesAgo: 350 - Double($0) * 7) }
        let bob = (0..<40).map { h.send(lines[40 + $0], sender: "noise:bob", minutesAgo: 350 - Double($0) * 7) }
        #expect(alice.filter { $0 == .allowed }.count == 30)
        #expect(alice.suffix(10).allSatisfy { $0 == .messageRate })
        #expect(bob.filter { $0 == .allowed }.count == 30)
    }

    @Test func wallClockStepDoesNotRefillTheSyncedHistoryBudget() {
        let h = Harness()
        let lines = Self.prose(32)
        // 30 lines, one every 7 minutes, from 350 to 147 minutes ago: the whole budget.
        let burst = (0..<30).map { h.send(lines[$0], minutesAgo: 350 - Double($0) * 7) }
        let overBudget = h.send(lines[30], minutesAgo: 100)
        // The wall clock jumps 10 minutes ahead; no real time passes.
        h.now = h.now.addingTimeInterval(600)
        let afterStep = h.send(lines[31], minutesAgo: 100)
        #expect(burst.allSatisfy { $0 == .allowed })
        #expect(overBudget == .messageRate)
        #expect(afterStep == .messageRate)
    }

    @Test func aSenderWhoBackdatesGainsLittleOverTheLiveRate() {
        var now = Date(timeIntervalSince1970: 2_000_000)
        var arrival = ContinuousClock.now
        let filter = SpamFilter(clock: { now }, arrivalClock: { arrival })
        let lines = Self.prose(600)
        // One message per second for 10 minutes, each claiming to be 10 s after the last,
        // starting 6 hours back: on message time alone, every one would pass.
        let start = now.addingTimeInterval(-6 * 60 * 60 + 60)
        var allowed = 0
        for (i, line) in lines.enumerated() {
            now = now.addingTimeInterval(1)
            arrival = arrival.advanced(by: .seconds(1))
            let verdict = filter.check(
                senderKey: "noise:mallory",
                messageID: "b\(i)",
                content: line,
                timestamp: start.addingTimeInterval(Double(i) * 10)
            )
            if verdict == .allowed { allowed += 1 }
        }
        // 30 at once, then 30 every 10 minutes: about 60, close to the live 6 + 60.
        #expect((55...61).contains(allowed))
    }

    // MARK: - Geohash keeps one hour

    @Test func geohashJudgedTime_clampsIntoTheLastHour() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let hour = SpamFilterConfig.geohashMaxBackdate
        #expect(hour == 60 * 60)
        #expect(SpamFilterConfig.geohashJudgedTime(now.addingTimeInterval(-3 * hour), now: now) == now.addingTimeInterval(-hour))
        #expect(SpamFilterConfig.geohashJudgedTime(now.addingTimeInterval(-600), now: now) == now.addingTimeInterval(-600))
        #expect(SpamFilterConfig.geohashJudgedTime(now.addingTimeInterval(600), now: now) == now)
    }
}
