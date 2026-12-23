//
// GeohashParticipantTrackerTests.swift
// bitchatTests
//
// Tests for GeohashParticipantTracker.
// This is free and unencumbered software released into the public domain.
//

import Foundation
import Observation
import Testing
@testable import bitchat

@MainActor
private final class SyncObservationCounter {
    private var cancelled = false
    private let track: @MainActor () -> Void
    private(set) var count = 0

    init(_ track: @escaping @MainActor () -> Void) {
        self.track = track
        arm()
    }

    func cancel() {
        cancelled = true
    }

    private func arm() {
        guard !cancelled else { return }
        withObservationTracking {
            track()
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.cancelled else { return }
                self.count += 1
                self.arm()
            }
        }
    }
}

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

        let now = Date()
        tracker.recordParticipant(pubkeyHex: "pubkey1", seenAt: now.addingTimeInterval(-60))
        tracker.recordParticipant(pubkeyHex: "pubkey1", seenAt: now)
        await tracker.pendingRefreshTask?.value

        #expect(tracker.participantCount(for: "abc123") == 1)
        #expect(tracker.visiblePeople.first?.lastSeen == now)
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

        let now = Date()
        tracker.recordParticipant(pubkeyHex: "older", seenAt: now.addingTimeInterval(-60))
        tracker.recordParticipant(pubkeyHex: "newer", seenAt: now)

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
        let tracker = GeohashParticipantTracker(activityCutoff: -300)
        let now = Date()
        tracker.recordParticipant(pubkeyHex: "pubkey1", geohash: "abc123", seenAt: now)
        #expect(tracker.participantCount(for: "abc123", now: now.addingTimeInterval(300)) == 1)
        #expect(tracker.participantCount(for: "abc123", now: now.addingTimeInterval(301)) == 0)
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
        await tracker.pendingRefreshTask?.value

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
        await tracker.pendingRefreshTask?.value

        #expect(tracker.visibleMembershipRevision != before)
    }

    @Test func membershipRevision_staysPutOnRepeatActivity() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")
        tracker.recordParticipant(pubkeyHex: "pubkey1")
        tracker.recordParticipant(pubkeyHex: "pubkey2")
        await tracker.pendingRefreshTask?.value
        let before = tracker.visibleMembershipRevision

        // Heartbeats from people already present only move timestamps.
        tracker.recordParticipant(pubkeyHex: "pubkey1")
        tracker.recordParticipant(pubkeyHex: "pubkey2")
        await tracker.pendingRefreshTask?.value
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
        await tracker.pendingRefreshTask?.value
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

        let counter = SyncObservationCounter { _ = tracker.participantCountsRevision }
        defer { counter.cancel() }
        // Replayed history from ten minutes ago doesn't make its author present
        // (nor announce a count change or rebuild the roster).
        tracker.recordParticipant(pubkeyHex: "pubkey1", seenAt: Date().addingTimeInterval(-600))
        await tracker.pendingRefreshTask?.value

        #expect(tracker.participantCount(for: "abc123") == 0)
        #expect(tracker.visiblePeople.isEmpty)
        #expect(counter.count == 0)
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
        await tracker.pendingRefreshTask?.value

        let counter = SyncObservationCounter { _ = tracker.visiblePeople }
        defer { counter.cancel() }
        // Heartbeats and messages from people already present.
        tracker.recordParticipant(pubkeyHex: "pubkey1")
        tracker.recordParticipant(pubkeyHex: "pubkey2")
        await tracker.pendingRefreshTask?.value
        tracker.refresh()

        #expect(counter.count == 0)
    }

    @Test func displayNameChange_republishesTheRoster() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")
        tracker.recordParticipant(pubkeyHex: "pubkey1")
        await tracker.pendingRefreshTask?.value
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

    @Test func participantCountsRevision_firesOnlyWhenSomeoneNewlyCounts() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)

        let counter = SyncObservationCounter { _ = tracker.participantCountsRevision }
        defer { counter.cancel() }
        tracker.recordParticipant(pubkeyHex: "pubkey1", geohash: "geo1")
        await tracker.pendingRefreshTask?.value
        let afterJoin = counter.count
        tracker.recordParticipant(pubkeyHex: "pubkey1", geohash: "geo1")
        await tracker.pendingRefreshTask?.value

        #expect(afterJoin == 1)
        #expect(counter.count == afterJoin)
    }

    @Test func participantCountsRevision_firesOnceForSingleJoin() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        let counter = SyncObservationCounter { _ = tracker.participantCountsRevision }
        defer { counter.cancel() }
        tracker.recordParticipant(pubkeyHex: "pubkey1")
        await tracker.pendingRefreshTask?.value

        #expect(counter.count == 1)
    }

    // MARK: - Coalesced Refresh

    @Test func mixedJoinBurstPublishesOneCompleteRoster() async throws {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("room")
        var rosters: [[String]] = []
        let notice = SyncObservationCounter { _ = tracker.participantCountsRevision }
        tracker.onVisiblePeopleChanged = { rosters.append($0.map(\.id)) }
        defer {
            notice.cancel()
            tracker.onVisiblePeopleChanged = nil
        }

        tracker.recordParticipant(pubkeyHex: "sample", geohash: "nearby")
        let batch = try #require(tracker.pendingRefreshTask)
        let now = Date()
        for index in 0..<100 {
            tracker.recordParticipant(pubkeyHex: "user-\(index)", seenAt: now.addingTimeInterval(Double(index - 100)))
        }
        tracker.recordParticipant(pubkeyHex: "user-0", seenAt: now)
        tracker.recordParticipant(pubkeyHex: "second", geohash: "nearby")
        #expect(tracker.participantCount(for: "room") == 100)
        #expect(tracker.participantCount(for: "nearby") == 2)
        #expect(notice.count == 0)
        #expect(rosters.isEmpty)

        await batch.value
        let expected = ["user-0"] + (1..<100).reversed().map { "user-\($0)" }
        #expect(rosters == [expected])
        #expect(notice.count == 1)
        #expect(tracker.visibleMembershipRevision == 1)
        #expect(tracker.visibleDisplayNameRevision == 1)
        #expect(tracker.pendingRefreshTask == nil)
    }

    @Test func switchCancelsOldBatchAndPreservesNewJoins() async throws {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("first")
        var rosters: [Set<String>] = []
        tracker.onVisiblePeopleChanged = { rosters.append(Set($0.map(\.id))) }
        defer { tracker.onVisiblePeopleChanged = nil }

        tracker.recordParticipant(pubkeyHex: "old")
        tracker.recordParticipant(pubkeyHex: "sampled", geohash: "next")
        let old = try #require(tracker.pendingRefreshTask)
        tracker.setActiveGeohash("NEXT")
        #expect(old.isCancelled)
        #expect(rosters == [["sampled"]])
        tracker.recordParticipant(pubkeyHex: "new")
        let next = try #require(tracker.pendingRefreshTask)
        await old.value
        await next.value

        #expect(rosters == [["sampled"], ["sampled", "new"]])
        #expect(tracker.participantCount(for: "first") == 1)
        #expect(tracker.pendingRefreshTask == nil)
    }

    @Test func switchingBetweenEmptyRostersStillPublishesSampledCount() async throws {
        let tracker = GeohashParticipantTracker()
        tracker.setActiveGeohash("first")
        let counter = SyncObservationCounter { _ = tracker.participantCountsRevision }
        defer { counter.cancel() }
        tracker.recordParticipant(pubkeyHex: "visitor", geohash: "nearby")
        let pending = try #require(tracker.pendingRefreshTask)
        tracker.setActiveGeohash("second")
        await pending.value

        #expect(pending.isCancelled)
        #expect(counter.count == 1)
        #expect(tracker.participantCount(for: "nearby") == 1)
        #expect(tracker.visiblePeople.isEmpty)
    }

    @Test(arguments: [true, false])
    func clearCancelsQueuedRosterAndAllowsFreshJoins(clearAll: Bool) async throws {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("room")
        let counter = SyncObservationCounter { _ = tracker.participantCountsRevision }
        defer { counter.cancel() }

        tracker.recordParticipant(pubkeyHex: "old")
        tracker.recordParticipant(pubkeyHex: "visitor", geohash: "nearby")
        let pending = try #require(tracker.pendingRefreshTask)
        if clearAll {
            tracker.clear()
        } else {
            tracker.clear(geohash: "ROOM")
        }
        await pending.value
        #expect(pending.isCancelled)
        #expect(counter.count == 1)
        #expect(tracker.visiblePeople.isEmpty)
        #expect(tracker.participantCount(for: "room") == 0)
        #expect(tracker.participantCount(for: "nearby") == (clearAll ? 0 : 1))

        tracker.recordParticipant(pubkeyHex: "new")
        await tracker.pendingRefreshTask?.value
        #expect(counter.count == 2)
        #expect(tracker.visiblePeople.map(\.id) == ["new"])
    }

    @Test func refresh_returnsFalseWhenEmptyOrUnchangedAndTrueWhenClearedByBlocking() async {
        let tracker = GeohashParticipantTracker()
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("abc123")

        // Empty roster stays unpublished.
        #expect(!tracker.refresh())

        tracker.recordParticipant(pubkeyHex: "pubkey1")
        #expect(tracker.refresh())
        #expect(tracker.visiblePeople.map(\.id) == ["pubkey1"])

        // Unchanged roster returns false and does not bump revisions.
        let membershipBefore = tracker.visibleMembershipRevision
        let displayBefore = tracker.visibleDisplayNameRevision
        #expect(!tracker.refresh())
        #expect(tracker.visibleMembershipRevision == membershipBefore)
        #expect(tracker.visibleDisplayNameRevision == displayBefore)

        // Blocking the only visible participant clears visiblePeople on refresh.
        context.blockedPubkeys.insert("pubkey1")
        #expect(tracker.refresh())
        #expect(tracker.visiblePeople.isEmpty)
        #expect(tracker.visibleMembershipRevision != membershipBefore)
        #expect(tracker.visibleDisplayNameRevision != displayBefore)

        // Repeated refresh with only blocked entries remains a no-op.
        #expect(!tracker.refresh())
    }

    @Test func pruneExpired_returnsFalseWhenClean() async {
        let tracker = GeohashParticipantTracker(activityCutoff: -300)
        let now = Date()
        tracker.recordParticipant(pubkeyHex: "pubkey1", geohash: "geo1", seenAt: now)
        tracker.recordParticipant(pubkeyHex: "pubkey2", geohash: "geo2", seenAt: now)

        #expect(!tracker.pruneExpired(now: now.addingTimeInterval(60)))
        #expect(tracker.participantCount(for: "geo1", now: now.addingTimeInterval(60)) == 1)
        #expect(tracker.participantCount(for: "geo2", now: now.addingTimeInterval(60)) == 1)
    }

    @Test func enforceParticipantCap_evictsOldestAndPreservesNewest() async {
        let tracker = GeohashParticipantTracker(activityCutoff: -300)
        let context = MockParticipantContext()
        tracker.configure(context: context)
        tracker.setActiveGeohash("caproom")

        let now = Date()
        let cap = GeohashParticipantTracker.maxParticipantsPerGeohash
        for index in 0..<(cap + 10) {
            let pubkey = String(format: "%064x", index + 1)
            tracker.recordParticipant(
                pubkeyHex: pubkey,
                geohash: "caproom",
                seenAt: now.addingTimeInterval(Double(index - (cap + 10)) * 0.1)
            )
        }

        let newest = String(format: "%064x", cap + 10)
        let oldestEvicted = String(format: "%064x", 1)
        let visibleIDs = Set(tracker.getVisiblePeople().map(\.id))
        #expect(tracker.participantCount(for: "caproom") == cap)
        #expect(visibleIDs.contains(newest))
        #expect(!visibleIDs.contains(oldestEvicted))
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
