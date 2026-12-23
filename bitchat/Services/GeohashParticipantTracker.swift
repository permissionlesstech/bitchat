//
// GeohashParticipantTracker.swift
// bitchat
//
// Tracks participants in geohash-based location channels.
// This is free and unencumbered software released into the public domain.
//

import Foundation
import Observation

/// Represents a participant in a geohash channel
struct GeoPerson: Identifiable, Equatable, Sendable {
    let id: String        // pubkey hex (lowercased)
    let displayName: String
    let lastSeen: Date

    init(id: String, displayName: String, lastSeen: Date) {
        self.id = id
        self.displayName = displayName
        self.lastSeen = lastSeen
    }
}

/// Protocol for resolving display names and checking block status
@MainActor
protocol GeohashParticipantContext: AnyObject {
    /// Returns display name for a Nostr pubkey (e.g., "alice#a1b2" or "anon#c3d4")
    func displayNameForPubkey(_ pubkeyHex: String) -> String
    /// Returns true if the pubkey is blocked
    func isBlocked(_ pubkeyHexLowercased: String) -> Bool
}

/// Tracks participants across multiple geohash channels
@Observable
@MainActor
final class GeohashParticipantTracker {

    /// Maximum tracked participants per geohash to bound memory and roster
    /// rebuild cost under spoofed ephemeral pubkey floods.
    static let maxParticipantsPerGeohash = TransportConfig.geoNicknameParticipantsCap

    /// Activity cutoff duration (defaults to 5 minutes)
    @ObservationIgnored let activityCutoff: TimeInterval

    /// Per-geohash participant map: [geohash: [pubkeyHex: lastSeen]]
    @ObservationIgnored private var participants: [String: [String: Date]] = [:]

    /// Currently visible people for the active geohash
    private(set) var visiblePeople: [GeoPerson] = []

    /// Bumps once per coalesced batch whenever either the active roster or
    /// sampled geohash participant counts change, so SwiftUI views and
    /// `PeerListModel` reading `participantCount(for:)` update without
    /// re-running on every timestamp-only heartbeat.
    private(set) var participantCountsRevision: UInt64 = 0

    /// Synchronous hook invoked right after `visiblePeople` updates so
    /// callers like `ChatViewModelBootstrapper` can prune teleported markers
    /// before subsequent channel-switch events arrive.
    @ObservationIgnored var onVisiblePeopleChanged: (@MainActor ([GeoPerson]) -> Void)?

    /// Bumps whenever the set of ids in `visiblePeople` changes, so derived
    /// per-roster state (the sender color palette) is rebuilt only when
    /// membership changes — not on every activity timestamp update.
    @ObservationIgnored private(set) var visibleMembershipRevision: UInt64 = 0
    /// Bumps whenever `visiblePeople` membership OR any participant's display
    /// name changes, so sender-name lookup indexes never retain stale nicknames.
    @ObservationIgnored private(set) var visibleDisplayNameRevision: UInt64 = 0
    @ObservationIgnored private var visibleMemberIDs: Set<String> = []
    @ObservationIgnored private var visibleDisplayNameByID: [String: String] = [:]

    /// The currently active geohash (if any)
    @ObservationIgnored private var activeGeohash: String?

    /// Context for display name resolution and block checking
    @ObservationIgnored private weak var context: GeohashParticipantContext?

    /// Timer for periodic refresh (armed automatically whenever at least one
    /// participant is tracked, including while on `.mesh` so sampled geohashes
    /// stay bounded and expire promptly).
    @ObservationIgnored private nonisolated(unsafe) var refreshTimer: Timer?
    @ObservationIgnored private var configuredRefreshInterval: TimeInterval? = 30.0

    /// Snapshot this task and await its value to observe a completed batch,
    /// even if a channel switch or clear cancels it before it runs.
    @ObservationIgnored private(set) var pendingRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRefreshIncludesActive = false

    init(activityCutoff: TimeInterval = -300) { // default 5 minutes
        self.activityCutoff = activityCutoff
    }

    deinit {
        refreshTimer?.invalidate()
    }

    /// Configure with a context provider
    func configure(context: GeohashParticipantContext) {
        self.context = context
    }

    /// Set the currently active geohash
    func setActiveGeohash(_ geohash: String?) {
        let hadPendingChanges = pendingRefreshTask != nil
        cancelPendingRefresh()
        activeGeohash = geohash?.lowercased()
        if activeGeohash == nil {
            publishEmptyVisiblePeople()
        } else if !refresh(), hadPendingChanges {
            // A switch can leave the roster unchanged while sampled counts
            // still need the notification from the cancelled batch.
            participantCountsRevision &+= 1
        }
    }

    /// Record activity from a participant in the current active geohash.
    /// Returns `false`, recording nothing, when no geohash is active.
    @discardableResult
    func recordParticipant(pubkeyHex: String, seenAt: Date = Date()) -> Bool {
        guard let gh = activeGeohash else { return false }
        return recordParticipant(pubkeyHex: pubkeyHex, geohash: gh, seenAt: seenAt)
    }

    /// Record activity from a participant in a specific geohash.
    ///
    /// `seenAt` is when the activity happened, clamped to now: arrival time
    /// for live events, the event's own timestamp for history relays replay
    /// on subscribe. Replayed history older than the activity window must
    /// not make its authors count as present. Returns whether the activity
    /// counted, i.e. fell inside the window.
    ///
    /// Runs for every inbound geohash event, so the common case — someone
    /// already present sending a heartbeat or message — only moves their
    /// timestamp. The roster is republished only when someone becomes
    /// visible; departures are picked up by the refresh timer.
    @discardableResult
    func recordParticipant(pubkeyHex: String, geohash: String, seenAt: Date = Date()) -> Bool {
        let now = Date()
        let cutoff = now.addingTimeInterval(activityCutoff)
        let stamp = min(seenAt, now)
        guard stamp >= cutoff else { return false }

        let gh = geohash.lowercased()
        let key = pubkeyHex.lowercased()
        if context?.isBlocked(key) == true { return false }
        let previous = participants[gh]?[key]
        if let previous, previous >= stamp { return true }
        participants[gh, default: [:]][key] = stamp
        if let count = participants[gh]?.count, count > Self.maxParticipantsPerGeohash {
            enforceParticipantCap(for: gh, cutoff: cutoff, preserving: key)
        }
        armRefreshTimerIfNeeded()

        let wasActive = previous.map { $0 >= cutoff } ?? false
        guard !wasActive else { return true }
        // Counts change immediately. Publish a burst of joins together
        // so each batch needs at most one roster sort.
        scheduleCoalescedRefresh(includesActive: activeGeohash == gh)
        return true
    }

    private func enforceParticipantCap(for geohash: String, cutoff: Date, preserving newestKey: String) {
        guard let existingCount = participants[geohash]?.count,
              existingCount > Self.maxParticipantsPerGeohash,
              var map = participants.removeValue(forKey: geohash) else {
            return
        }
        _ = Self.removeExpiredEntries(from: &map, cutoff: cutoff, preserving: newestKey)
        if map.count > Self.maxParticipantsPerGeohash {
            let excess = map.count - Self.maxParticipantsPerGeohash
            var candidates: [(key: String, seen: Date)] = []
            candidates.reserveCapacity(map.count)
            for (key, seen) in map where key != newestKey {
                candidates.append((key, seen))
            }
            candidates.sort { $0.seen < $1.seen }
            for victim in candidates.prefix(excess) {
                map.removeValue(forKey: victim.key)
            }
        }
        participants[geohash] = map
    }

    private static func removeExpiredEntries(
        from map: inout [String: Date],
        cutoff: Date,
        preserving preservedKey: String? = nil
    ) -> Bool {
        var expiredKeys: [String] = []
        for (key, seen) in map where seen < cutoff && key != preservedKey {
            expiredKeys.append(key)
        }
        guard !expiredKeys.isEmpty else { return false }
        for key in expiredKeys {
            map.removeValue(forKey: key)
        }
        return true
    }

    private func scheduleCoalescedRefresh(includesActive: Bool) {
        pendingRefreshIncludesActive = pendingRefreshIncludesActive || includesActive
        guard pendingRefreshTask == nil else { return }
        pendingRefreshTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            self.pendingRefreshTask = nil
            let shouldRefreshActive = self.pendingRefreshIncludesActive
            self.pendingRefreshIncludesActive = false
            // A roster publication already bumps participantCountsRevision,
            // including when the same batch contains updates for sampled channels.
            if !shouldRefreshActive || !self.refresh() {
                self.participantCountsRevision &+= 1
            }
        }
    }

    private func cancelPendingRefresh() {
        pendingRefreshTask?.cancel()
        pendingRefreshTask = nil
        pendingRefreshIncludesActive = false
    }

    /// A participant's display name may have changed (a nickname was learned
    /// or edited). Republishes the roster if they're currently visible.
    func noteDisplayNameChanged(pubkeyHex: String) {
        guard visibleMemberIDs.contains(pubkeyHex.lowercased()) else { return }
        refresh()
    }

    /// Remove a participant from all geohashes (used when blocking)
    func removeParticipant(pubkeyHex: String) {
        let key = pubkeyHex.lowercased()
        var removedAny = false
        for geohash in Array(participants.keys) {
            if participants[geohash]?.removeValue(forKey: key) != nil {
                removedAny = true
                if participants[geohash]?.isEmpty == true {
                    participants.removeValue(forKey: geohash)
                }
            }
        }
        if removedAny { cancelPendingRefresh() }
        if !refresh(), removedAny {
            participantCountsRevision &+= 1
        }
    }

    /// Get participant count for a specific geohash
    func participantCount(for geohash: String, now: Date = Date()) -> Int {
        _ = participantCountsRevision
        let cutoff = now.addingTimeInterval(activityCutoff)
        guard let map = participants[geohash.lowercased()], !map.isEmpty else {
            return 0
        }
        return map.reduce(0) { count, entry in
            guard entry.value >= cutoff else { return count }
            if context?.isBlocked(entry.key) == true { return count }
            return count + 1
        }
    }

    /// Drops entries that aged out of the activity window, in every geohash
    /// (sampled ones included) so a long session doesn't keep every pubkey
    /// it ever saw.
    @discardableResult
    func pruneExpired(now: Date = Date()) -> Bool {
        let cutoff = now.addingTimeInterval(activityCutoff)
        var prunedAny = false
        for geohash in Array(participants.keys) {
            // Fast pre-scan avoids taking mutable ownership / CoW copying
            // clean geohashes on the 30s maintenance timer.
            guard participants[geohash]?.values.contains(where: { $0 < cutoff }) == true,
                  var map = participants.removeValue(forKey: geohash) else {
                continue
            }
            if Self.removeExpiredEntries(from: &map, cutoff: cutoff) {
                prunedAny = true
            }
            if !map.isEmpty {
                participants[geohash] = map
            }
        }
        return prunedAny
    }

    /// Get the visible people list for the active geohash (read-only query)
    func getVisiblePeople() -> [GeoPerson] {
        var people: [GeoPerson] = []
        forEachActiveVisibleParticipant { pub, displayName, seen in
            people.append(GeoPerson(id: pub, displayName: displayName, lastSeen: seen))
        }
        people.sort { $0.lastSeen > $1.lastSeen }
        return people
    }

    /// Refresh the visible people list. Publishes only when what the roster
    /// shows changed — who is present or how they're named — so subscribers
    /// (the people sheet, the bootstrapper's prune) don't rebuild on
    /// activity that only moved timestamps. Returns whether `visiblePeople`
    /// was published.
    @discardableResult
    func refresh() -> Bool {
        var namesByID: [String: String] = [:]
        var people: [GeoPerson] = []
        forEachActiveVisibleParticipant(reserveCapacity: { count in
            namesByID.reserveCapacity(count)
            people.reserveCapacity(count)
        }) { pub, displayName, seen in
            namesByID[pub] = displayName
            people.append(GeoPerson(id: pub, displayName: displayName, lastSeen: seen))
        }
        guard namesByID != visibleDisplayNameByID else { return false }
        people.sort { $0.lastSeen > $1.lastSeen }
        publishVisiblePeople(people, ids: Set(namesByID.keys), namesByID: namesByID)
        return true
    }

    private func forEachActiveVisibleParticipant(
        reserveCapacity: ((Int) -> Void)? = nil,
        _ body: (_ pubkeyHex: String, _ displayName: String, _ lastSeen: Date) -> Void
    ) {
        guard let gh = activeGeohash,
              let context,
              let map = participants[gh],
              !map.isEmpty else {
            return
        }
        let cutoff = Date().addingTimeInterval(activityCutoff)
        reserveCapacity?(map.count)
        for (pub, seen) in map where seen >= cutoff && !context.isBlocked(pub) {
            body(pub, context.displayNameForPubkey(pub), seen)
        }
    }

    private func publishEmptyVisiblePeople() {
        publishVisiblePeople([], ids: [], namesByID: [:])
    }

    private func publishVisiblePeople(
        _ people: [GeoPerson],
        ids: Set<String>,
        namesByID: [String: String]
    ) {
        if ids != visibleMemberIDs {
            visibleMemberIDs = ids
            visibleMembershipRevision &+= 1
        }
        if namesByID != visibleDisplayNameByID {
            visibleDisplayNameByID = namesByID
            visibleDisplayNameRevision &+= 1
        }
        visiblePeople = people
        participantCountsRevision &+= 1
        onVisiblePeopleChanged?(people)
    }

    /// Start the periodic refresh timer: expires people who went quiet.
    /// Automatically pauses when `participants` is empty and re-arms on the
    /// next `recordParticipant` call to avoid idle battery wakeups on mesh.
    func startRefreshTimer(interval: TimeInterval = 30.0) {
        configuredRefreshInterval = interval
        invalidateTimerOnly()
        armRefreshTimerIfNeeded()
    }

    private func armRefreshTimerIfNeeded() {
        guard refreshTimer == nil,
              let interval = configuredRefreshInterval,
              !participants.isEmpty else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let pruned = self.pruneExpired()
                let refreshed = self.refresh()
                if pruned && !refreshed {
                    self.participantCountsRevision &+= 1
                }
                if self.participants.isEmpty {
                    self.invalidateTimerOnly()
                }
            }
        }
        timer.tolerance = min(5.0, interval * 0.2)
        refreshTimer = timer
    }

    private func invalidateTimerOnly() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    /// Stop the periodic refresh timer. If background sampling is still tracking
    /// participants on other geohashes, keep expiry pruning armed so sampled
    /// maps stay bounded; otherwise pause immediately.
    func stopRefreshTimer() {
        if participants.isEmpty {
            invalidateTimerOnly()
        }
    }

    /// Clear all participant data
    func clear() {
        cancelPendingRefresh()
        participants.removeAll()
        invalidateTimerOnly()
        publishEmptyVisiblePeople()
    }

    /// Clear participant data for a specific geohash
    func clear(geohash: String) {
        let gh = geohash.lowercased()
        let removed = participants.removeValue(forKey: gh) != nil
        if participants.isEmpty { invalidateTimerOnly() }
        if activeGeohash == gh {
            cancelPendingRefresh()
            publishEmptyVisiblePeople()
        } else if removed {
            scheduleCoalescedRefresh(includesActive: false)
        }
    }
}
