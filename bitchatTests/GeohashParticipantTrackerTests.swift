//
// GeohashParticipantTrackerTests.swift
// bitchatTests
//
// Tests for GeohashParticipantTracker.
// This is free and unencumbered software released into the public domain.
//

import Combine
import Testing
import Foundation
@testable import bitchat

/// Mock context for testing
@MainActor
final class MockParticipantContext: GeohashParticipantContext {
    var blockedPubkeys: Set<String> = []
    var nicknameMap: [String: String] = [:]
    var selfPubkey: String?

    func displayNameForPubkey(_ pubkeyHex: String) -> String {
        let suffix = String(pubkeyHex.suffix(4))
        if let self = selfPubkey, pubkeyHex.lowercased() == self.lowercased() {
            return "me#\(suffix)"
        }
        if let nick = nicknameMap[pubkeyHex.lowercased()] {
            return "\(nick)#\(suffix)"
        }
        return "anon#\(suffix)"
    }

    func isBlocked(_ pubkeyHexLowercased: String) -> Bool {
        blockedPubkeys.contains(pubkeyHexLowercased.lowercased())
    }
}

@MainActor
struct GeohashParticipantTrackerTests {

    @Test func aLastSeenAheadOfTheClockCanExpire() {
        let tracker = GeohashParticipantTracker(activityCutoff: -300)
        let future = Date(timeIntervalSince1970: 10_000)
        let stepped = Date(timeIntervalSince1970: 9_000)
        let recorded = tracker.recordParticipant(pubkeyHex: "ab", geohash: "u4pruy", seenAt: future, now: future)
        let moved = tracker.recordParticipant(pubkeyHex: "ab", geohash: "u4pruy", seenAt: stepped, now: stepped)
        let pruned = tracker.pruneExpired(now: stepped.addingTimeInterval(301))
        #expect(recorded)
        #expect(moved)
        #expect(pruned)
    }

    @Test func anOlderReplayDoesNotShrinkLastSeen() {
        let tracker = GeohashParticipantTracker(activityCutoff: -300)
        let now = Date(timeIntervalSince1970: 10_000)
        let first = tracker.recordParticipant(pubkeyHex: "ab", geohash: "u4pruy", seenAt: now, now: now)
        let replay = tracker.recordParticipant(
            pubkeyHex: "ab",
            geohash: "u4pruy",
            seenAt: now.addingTimeInterval(-50),
            now: now
        )
        let pruned = tracker.pruneExpired(now: now.addingTimeInterval(290))
        #expect(first)
        #expect(replay)
        #expect(!pruned)
    }

    // MARK: - Basic Recording Tests

    @Test func recordParticipant_addsToActiveGeohash() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        tracker.recordParticipant(pubkeyHex: "deadbeef1234")

        #expect(tracker.participantCount(for: "abc123") == 1)
    }

    @Test func recordParticipant_noActiveGeohash_noOp() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        // No active geohash set

        tracker.recordParticipant(pubkeyHex: "deadbeef1234")

        // Should not throw or crash
        #expect(tracker.participantCount(for: "abc123") == 0)
    }

    @Test func recordParticipant_specificGeohash() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)

        tracker.recordParticipant(pubkeyHex: "pubkey1", geohash: "geo1")
        tracker.recordParticipant(pubkeyHex: "pubkey2", geohash: "geo2")

        #expect(tracker.participantCount(for: "geo1") == 1)
        #expect(tracker.participantCount(for: "geo2") == 1)
    }

    @Test func recordParticipant_updatesLastSeen() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        tracker.recordParticipant(pubkeyHex: "pubkey1")
        // Small delay and record again
        try? await Task.sleep(nanoseconds: 10_000_000) // 10ms
        tracker.recordParticipant(pubkeyHex: "pubkey1")

        // Should still count as 1 participant (updated, not duplicated)
        #expect(tracker.participantCount(for: "abc123") == 1)
    }

    @Test func recordParticipant_lowercasesPubkey() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        tracker.recordParticipant(pubkeyHex: "DEADBEEF")
        tracker.recordParticipant(pubkeyHex: "deadbeef")

        // Should be treated as same participant
        #expect(tracker.participantCount(for: "abc123") == 1)
    }

    // MARK: - Visible People Tests

    @Test func getVisiblePeople_returnsActiveGeohashParticipants() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        tracker.recordParticipant(pubkeyHex: "pubkey1")
        tracker.recordParticipant(pubkeyHex: "pubkey2")

        let people = tracker.getVisiblePeople()
        #expect(people.count == 2)
    }

    @Test func getVisiblePeople_excludesBlockedParticipants() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        context.blockedPubkeys = ["pubkey2"]
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        tracker.recordParticipant(pubkeyHex: "pubkey1")
        tracker.recordParticipant(pubkeyHex: "pubkey2")

        let people = tracker.getVisiblePeople()
        #expect(people.count == 1)
        #expect(people.first?.id == "pubkey1")
    }

    @Test func getVisiblePeople_usesDisplayNameFromContext() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        context.nicknameMap = ["pubkey1234": "alice"]
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        tracker.recordParticipant(pubkeyHex: "pubkey1234")

        let people = tracker.getVisiblePeople()
        #expect(people.count == 1)
        #expect(people.first?.displayName == "alice#1234")
    }

    @Test func getVisiblePeople_sortedByLastSeen() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        tracker.recordParticipant(pubkeyHex: "older")
        try? await Task.sleep(nanoseconds: 10_000_000) // 10ms
        tracker.recordParticipant(pubkeyHex: "newer")

        let people = tracker.getVisiblePeople()
        #expect(people.count == 2)
        #expect(people.first?.id == "newer")
        #expect(people.last?.id == "older")
    }

    @Test func getVisiblePeople_emptyWhenNoActiveGeohash() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)

        tracker.recordParticipant(pubkeyHex: "pubkey1", geohash: "abc123")

        let people = tracker.getVisiblePeople()
        #expect(people.isEmpty)
    }

    // MARK: - Activity Cutoff Tests

    @Test func participantCount_excludesExpiredEntries() async {
        // Use a very short cutoff for testing
        let tracker = GeohashParticipantTracker(activityCutoff: -0.05) // 50ms cutoff
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        tracker.recordParticipant(pubkeyHex: "pubkey1")

        // Should be counted immediately
        #expect(tracker.participantCount(for: "abc123") == 1)

        // Wait for expiry
        try? await Task.sleep(nanoseconds: 100_000_000) // 100ms

        // Should be expired now
        #expect(tracker.participantCount(for: "abc123") == 0)
    }

    // MARK: - Remove Participant Tests

    @Test func removeParticipant_removesFromAllGeohashes() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)

        tracker.recordParticipant(pubkeyHex: "pubkey1", geohash: "geo1")
        tracker.recordParticipant(pubkeyHex: "pubkey1", geohash: "geo2")
        tracker.recordParticipant(pubkeyHex: "pubkey2", geohash: "geo1")

        tracker.removeParticipant(pubkeyHex: "pubkey1")

        #expect(tracker.participantCount(for: "geo1") == 1)
        #expect(tracker.participantCount(for: "geo2") == 0)
    }

    @Test func participantCount_excludesBlockedParticipantsEvenAfterRecording() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)

        context.blockedPubkeys.insert("blocked1")
        #expect(!tracker.recordParticipant(pubkeyHex: "blocked1", geohash: "geo1"))
        #expect(tracker.participantCount(for: "geo1") == 0)

        #expect(tracker.recordParticipant(pubkeyHex: "laterblocked", geohash: "geo1"))
        #expect(tracker.participantCount(for: "geo1") == 1)

        // Blocking after recording must exclude them from counts defensively.
        context.blockedPubkeys.insert("laterblocked")
        #expect(tracker.participantCount(for: "geo1") == 0)
    }

    // MARK: - Clear Tests

    @Test func clear_removesAllData() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        tracker.recordParticipant(pubkeyHex: "pubkey1")
        tracker.recordParticipant(pubkeyHex: "pubkey2", geohash: "other")

        tracker.clear()

        #expect(tracker.participantCount(for: "abc123") == 0)
        #expect(tracker.participantCount(for: "other") == 0)
        #expect(tracker.visiblePeople.isEmpty)
    }

    @Test func clearGeohash_removesOnlySpecificGeohash() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)

        tracker.recordParticipant(pubkeyHex: "pubkey1", geohash: "geo1")
        tracker.recordParticipant(pubkeyHex: "pubkey2", geohash: "geo2")

        tracker.clear(geohash: "geo1")

        #expect(tracker.participantCount(for: "geo1") == 0)
        #expect(tracker.participantCount(for: "geo2") == 1)
    }

    // MARK: - Set Active Geohash Tests

    @Test func setActiveGeohash_clearsVisiblePeopleWhenNil() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")
        tracker.recordParticipant(pubkeyHex: "pubkey1")

        #expect(!tracker.visiblePeople.isEmpty)

        tracker.setActiveGeohash(nil)

        #expect(tracker.visiblePeople.isEmpty)
    }

    @Test func setActiveGeohash_refreshesVisiblePeople() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)

        // Pre-populate a geohash
        tracker.recordParticipant(pubkeyHex: "pubkey1", geohash: "abc123")

        // Set it as active
        tracker.setActiveGeohash("abc123")

        #expect(tracker.visiblePeople.count == 1)
    }

    // MARK: - Membership Revision Tests

    @Test func membershipRevision_bumpsWhenSomeoneJoins() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")
        let before = tracker.visibleMembershipRevision

        tracker.recordParticipant(pubkeyHex: "pubkey1")

        #expect(tracker.visibleMembershipRevision != before)
    }

    @Test func membershipRevision_staysPutOnRepeatActivity() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")
        tracker.recordParticipant(pubkeyHex: "pubkey1")
        tracker.recordParticipant(pubkeyHex: "pubkey2")
        let before = tracker.visibleMembershipRevision

        // Heartbeats from people already present only move timestamps.
        tracker.recordParticipant(pubkeyHex: "pubkey1")
        tracker.recordParticipant(pubkeyHex: "pubkey2")
        tracker.refresh()

        #expect(tracker.visibleMembershipRevision == before)
    }

    @Test func membershipRevision_bumpsWhenSomeoneLeaves() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")
        tracker.recordParticipant(pubkeyHex: "pubkey1")
        tracker.recordParticipant(pubkeyHex: "pubkey2")
        let afterJoins = tracker.visibleMembershipRevision

        tracker.removeParticipant(pubkeyHex: "pubkey1")
        #expect(tracker.visibleMembershipRevision != afterJoins)

        let afterRemoval = tracker.visibleMembershipRevision
        tracker.setActiveGeohash(nil)
        #expect(tracker.visibleMembershipRevision != afterRemoval)
    }

    // MARK: - Activity Semantics

    @Test func recordParticipant_ignoresActivityOlderThanTheWindow() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        var changes = 0
        let cancellable = tracker.objectWillChange.sink { _ in changes += 1 }
        // Replayed history from ten minutes ago doesn't make its author present
        // (nor announce a count change or rebuild the roster).
        tracker.recordParticipant(pubkeyHex: "pubkey1", seenAt: Date().addingTimeInterval(-600))

        #expect(tracker.participantCount(for: "abc123") == 0)
        #expect(tracker.visiblePeople.isEmpty)
        #expect(changes == 0)
        _ = cancellable
    }

    /// The inbound pipeline marks a teleport tag only when the activity
    /// carrying it counted. Activity that makes no one present must report
    /// false, or its tag leaves a marker the roster never prunes; activity
    /// from someone already present must report true, or their live teleport
    /// tags would stop marking them.
    @Test func recordParticipant_reportsWhetherTheActivityCounted() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        let now = Date()

        // No channel open: nothing is recorded.
        #expect(!tracker.recordParticipant(pubkeyHex: "pubkey1"))

        tracker.setActiveGeohash("abc123")
        #expect(!tracker.recordParticipant(pubkeyHex: "pubkey1", seenAt: now.addingTimeInterval(-600)))
        // Arriving, then a heartbeat from someone already present.
        #expect(tracker.recordParticipant(pubkeyHex: "pubkey1", seenAt: now.addingTimeInterval(-60)))
        #expect(tracker.recordParticipant(pubkeyHex: "pubkey1"))
        // A late copy of earlier activity that is still inside the window.
        #expect(tracker.recordParticipant(pubkeyHex: "pubkey1", seenAt: now.addingTimeInterval(-200)))
        #expect(tracker.participantCount(for: "abc123") == 1)
    }

    @Test func recordParticipant_neverMovesActivityBackwards() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")
        let now = Date()

        tracker.recordParticipant(pubkeyHex: "older", seenAt: now.addingTimeInterval(-120))
        tracker.recordParticipant(pubkeyHex: "newer", seenAt: now.addingTimeInterval(-60))
        // A late copy of an earlier event from "newer" must not demote them.
        tracker.recordParticipant(pubkeyHex: "newer", seenAt: now.addingTimeInterval(-200))

        #expect(tracker.getVisiblePeople().map(\.id) == ["newer", "older"])
    }

    @Test func recordParticipant_clampsFutureTimestampsToNow() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        tracker.recordParticipant(pubkeyHex: "skewed", seenAt: Date().addingTimeInterval(3600))

        #expect(tracker.getVisiblePeople().first.map { $0.lastSeen <= Date() } == true)
    }

    @Test func repeatActivity_doesNotRepublishTheRoster() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")
        tracker.recordParticipant(pubkeyHex: "pubkey1")
        tracker.recordParticipant(pubkeyHex: "pubkey2")

        var publishes = 0
        let cancellable = tracker.$visiblePeople.dropFirst().sink { _ in publishes += 1 }
        // Heartbeats and messages from people already present.
        tracker.recordParticipant(pubkeyHex: "pubkey1")
        tracker.recordParticipant(pubkeyHex: "pubkey2")
        tracker.refresh()

        #expect(publishes == 0)
        _ = cancellable
    }

    @Test func displayNameChange_republishesTheRoster() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")
        tracker.recordParticipant(pubkeyHex: "pubkey1")
        #expect(tracker.visiblePeople.first?.displayName.hasPrefix("anon#") == true)

        context.nicknameMap["pubkey1"] = "alice"
        tracker.noteDisplayNameChanged(pubkeyHex: "pubkey1")

        #expect(tracker.visiblePeople.first?.displayName.hasPrefix("alice#") == true)
    }

    @Test func pruneExpired_dropsEntriesThatAgedOut() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        let now = Date()
        tracker.recordParticipant(pubkeyHex: "quiet", geohash: "geo1", seenAt: now.addingTimeInterval(-200))
        tracker.recordParticipant(pubkeyHex: "chatty", geohash: "geo1", seenAt: now)
        tracker.recordParticipant(pubkeyHex: "gone", geohash: "geo2", seenAt: now.addingTimeInterval(-200))

        // Two minutes on, "quiet" and "gone" are past the five-minute window.
        tracker.pruneExpired(now: now.addingTimeInterval(120))

        #expect(tracker.participantCount(for: "geo1") == 1)
        #expect(tracker.participantCount(for: "geo2") == 0)
    }

    @Test func objectWillChange_firesOnlyWhenSomeoneNewlyCounts() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)

        var changes = 0
        let cancellable = tracker.objectWillChange.sink { _ in changes += 1 }
        tracker.recordParticipant(pubkeyHex: "pubkey1", geohash: "geo1")
        let afterJoin = changes
        tracker.recordParticipant(pubkeyHex: "pubkey1", geohash: "geo1")

        #expect(afterJoin >= 1)
        #expect(changes == afterJoin)
        _ = cancellable
    }

    @Test func objectWillChange_firesOncePerNewActiveParticipant() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        var changes = 0
        let cancellable = tracker.objectWillChange.sink { _ in changes += 1 }
        tracker.recordParticipant(pubkeyHex: "pubkey1")

        #expect(changes == 1)
        _ = cancellable
    }

    // MARK: - GeoPerson Tests

    @Test func geoPerson_identifiable() async {
        let person1 = GeoPerson(id: "abc", displayName: "alice", lastSeen: Date())
        let person2 = GeoPerson(id: "abc", displayName: "alice", lastSeen: Date())
        let person3 = GeoPerson(id: "xyz", displayName: "bob", lastSeen: Date())

        #expect(person1.id == person2.id)
        #expect(person1.id != person3.id)
    }

    @Test func geoPerson_equatable() async {
        let date = Date()
        let person1 = GeoPerson(id: "abc", displayName: "alice", lastSeen: date)
        let person2 = GeoPerson(id: "abc", displayName: "alice", lastSeen: date)

        #expect(person1 == person2)
    }
}
