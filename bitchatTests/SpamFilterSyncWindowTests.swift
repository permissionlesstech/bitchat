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
        var nextID = 0
        lazy var filter = SpamFilter(clock: { [unowned self] in self.now })

        func send(_ content: String, sender: String = "noise:alice", minutesAgo: Double) -> SpamVerdict {
            defer { nextID += 1 }
            // A sync response arrives as one burst, 100 ms apart.
            now = now.addingTimeInterval(0.1)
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
        "sunset from the hill is really worth the walk",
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
