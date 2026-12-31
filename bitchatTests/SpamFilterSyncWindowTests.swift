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

        func advance(seconds: Double) {
            now = now.addingTimeInterval(seconds)
            arrival = arrival.advanced(by: .seconds(seconds))
        }

        func send(_ content: String, sender: String = "noise:alice", minutesAgo: Double) -> SpamVerdict {
            // A sync response arrives as one burst, 100 ms apart.
            advance(seconds: 0.1)
            return check(content, sender: sender, timestamp: now.addingTimeInterval(-minutesAgo * 60))
        }

        /// Judges one mesh message that arrives now.
        func check(
            _ content: String,
            sender: String = "noise:alice",
            messageID: String? = nil,
            timestamp: Date
        ) -> SpamVerdict {
            defer { nextID += 1 }
            return filter.check(
                senderKey: sender,
                messageID: messageID ?? "m\(nextID)",
                content: content,
                timestamp: timestamp,
                mayBeSyncedHistory: true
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

    @Test func onlySyncedHistoryIsTrustedOverTheMeshSyncWindow() {
        #expect(SpamFilterConfig().syncedHistoryBackdate >= TransportConfig.syncPublicMessageMaxAgeSeconds)
        #expect(SpamFilterConfig().maxBackdate == 60 * 60)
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
        let h = Harness()
        // One message per second for 10 minutes, each claiming to be 10 s after the last,
        // starting 6 hours back: on message time alone, every one would pass.
        let start = h.now.addingTimeInterval(-6 * 60 * 60 + 60)
        var allowed = 0
        for (i, line) in Self.prose(600).enumerated() {
            h.advance(seconds: 1)
            if h.check(line, timestamp: start.addingTimeInterval(Double(i) * 10)) == .allowed { allowed += 1 }
        }
        // 30 at once, then 30 every 10 minutes: about 60, close to the live 6 + 60.
        #expect((55...61).contains(allowed))
    }

    @Test func madeUpTimesAddAtMostHalfTheLiveRateForSomeoneWhoAlsoWritesLive() {
        let h = Harness()
        let lines = Self.prose(1_200)
        let start = h.now
        var live = 0
        var backdated = 0
        for second in 0..<600 {
            if h.check(lines[2 * second], timestamp: h.now) == .allowed { live += 1 }
            let claimed = start.addingTimeInterval(-5 * 60 * 60 + Double(second) * 10)
            if h.check(lines[2 * second + 1], timestamp: claimed) == .allowed { backdated += 1 }
            h.advance(seconds: 1)
        }
        #expect((65...66).contains(live))
        // The burst of 30, and 30 more in the 10 minutes.
        #expect((58...60).contains(backdated))
    }

    @Test func madeUpTimesDoNotLetOneTextThroughAgainAndAgain() {
        let h = Harness()
        // 25 copies in one burst, each claiming to be 11 minutes after the last,
        // so no two are inside the 10-minute repeat window.
        let copies = (0..<25).map { i in
            h.send(
                "is anyone around the camp tonight" + String(repeating: "!", count: i % 3),
                minutesAgo: 350 - Double(i) * 11
            )
        }
        #expect(copies.filter { $0 == .allowed }.count == 3)
        #expect(copies.dropFirst(3).allSatisfy { $0 == .repeatedMessage })
        // Their other messages are still shown.
        #expect(h.send(Self.lines[0], minutesAgo: 70) == .allowed)
    }

    @Test func longTextsInSyncedHistoryAreCappedOnArrival() {
        let h = Harness()
        // 25 posts of 1,000 characters, 11 minutes apart by their own times.
        let words = Self.prose(25 * 25)
        let posts = (0..<25).map { words[($0 * 25)..<($0 * 25 + 25)].joined() }
        let verdicts = posts.enumerated().map { i, post in h.send(post, minutesAgo: 350 - Double(i) * 11) }
        #expect(posts.allSatisfy { $0.count == 1_000 })
        #expect(verdicts.filter { $0 == .allowed }.count == 12)
        #expect(verdicts.dropFirst(12).allSatisfy { $0 == .characterRate })
    }

    @Test func linksInSyncedHistoryAreCappedOnArrival() {
        let h = Harness()
        let verdicts = Self.prose(25).enumerated().map { i, line in
            h.send("\(line) https://example.com/\(i)", minutesAgo: 350 - Double(i) * 11)
        }
        #expect(verdicts.filter { $0 == .allowed }.count == 10)
        #expect(verdicts.dropFirst(10).allSatisfy { $0 == .linkRate })
    }

    @Test func theArrivalBudgetsBeginJustPastOneHour() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        let arrival = ContinuousClock.now
        // Enough room by message time, so that only arrival can limit a sender.
        let filter = SpamFilter(
            config: SpamFilterConfig(
                messageBucket: TokenBucketConfig(capacity: 100, refillPerSecond: 1),
                characterBucket: TokenBucketConfig(capacity: 100_000, refillPerSecond: 1)
            ),
            clock: { now },
            arrivalClock: { arrival }
        )
        let lines = Self.prose(120)
        func allowed(_ sender: String, lines: ArraySlice<String>, age: TimeInterval) -> Int {
            lines.enumerated().filter { i, line in
                filter.check(
                    senderKey: sender,
                    messageID: "\(sender)\(i)",
                    content: line,
                    timestamp: now.addingTimeInterval(-age),
                    mayBeSyncedHistory: true
                ) == .allowed
            }.count
        }
        #expect(allowed("noise:a", lines: lines[0..<40], age: 60 * 60) == 40)
        #expect(allowed("noise:b", lines: lines[40..<80], age: 60 * 60 + 1) == 30)
        #expect(allowed("noise:c", lines: lines[80..<120], age: 6 * 60 * 60) == 30)
    }

    @Test func historyIsShownNewestFirstTooAndASecondDeliveryCostsNothing() {
        let h = Harness()
        let messages = Self.prose(30).enumerated().map { i, line in
            (id: "n\(i)", line: line, time: h.now.addingTimeInterval(-(350 - Double(i) * 9) * 60))
        }
        for _ in 0..<2 {
            let verdicts = messages.reversed().map { h.check($0.line, messageID: $0.id, timestamp: $0.time) }
            #expect(verdicts.allSatisfy { $0 == .allowed })
        }
    }
}
