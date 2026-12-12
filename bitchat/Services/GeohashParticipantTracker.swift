//
// GeohashParticipantTracker.swift
// bitchat
//
// Tracks participants in geohash-based location channels.
// This is free and unencumbered software released into the public domain.
//

import Foundation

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
@MainActor
final class GeohashParticipantTracker: ObservableObject {

    /// Maximum tracked participants per geohash to bound memory and roster
    /// rebuild cost under spoofed ephemeral pubkey floods.
    static let maxParticipantsPerGeohash = TransportConfig.geoNicknameParticipantsCap

    /// Activity cutoff duration (defaults to 5 minutes)
    let activityCutoff: TimeInterval

    /// Per-geohash participant map: [geohash: [pubkeyHex: lastSeen]]
    private var participants: [String: [String: Date]] = [:]

    /// Currently visible people for the active geohash
    @Published private(set) var visiblePeople: [GeoPerson] = []

    /// Bumps whenever the set of ids in `visiblePeople` changes, so derived
    /// per-roster state (the sender color palette) is rebuilt only when
    /// membership changes — not on every activity timestamp update.
    private(set) var visibleMembershipRevision: UInt64 = 0
    /// Bumps whenever `visiblePeople` membership OR any participant's display
    /// name changes, so sender-name lookup indexes never retain stale nicknames.
    private(set) var visibleDisplayNameRevision: UInt64 = 0
    private var visibleMemberIDs: Set<String> = []
    private var visibleDisplayNameByID: [String: String] = [:]

    /// The currently active geohash (if any)
    private var activeGeohash: String?

    /// Context for display name resolution and block checking
    private weak var context: GeohashParticipantContext?

    /// Timer for periodic refresh (armed automatically whenever at least one
    /// participant is tracked, including while on `.mesh` so sampled geohashes
    /// stay bounded and expire promptly).
    private var refreshTimer: Timer?
    private var configuredRefreshInterval: TimeInterval? = 30.0
    private var pendingRefreshTask: Task<Void, Never>?
    private var pendingRefreshIncludesActive = false
    private var pendingRefreshNeedsChangeNotification = false

    init(activityCutoff: TimeInterval = -300) { // default 5 minutes
        self.activityCutoff = activityCutoff
    }

    /// Configure with a context provider
    func configure(context: GeohashParticipantContext) {
        self.context = context
    }

    /// Set the currently active geohash
    func setActiveGeohash(_ geohash: String?) {
        cancelPendingRefresh()
        activeGeohash = geohash?.lowercased()
        if activeGeohash == nil {
            publishVisiblePeople([])
        } else {
            refresh()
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
        // Someone newly counts as present here: participant counts for
        // this geohash changed (sampled channels included). Coalesce rapid
        // join/backfill bursts in production so N distinct authors do one
        // O(N log N) rebuild instead of O(N^2 log N).
        #if DEBUG
        let runSynchronously = TestEnvironment.isRunningTests
        #else
        let runSynchronously = false
        #endif
        if runSynchronously {
            if activeGeohash == gh {
                if !refresh() {
                    objectWillChange.send()
                }
            } else {
                objectWillChange.send()
            }
        } else {
            scheduleCoalescedRefresh(includesActive: activeGeohash == gh)
        }
        return true
    }

    private func enforceParticipantCap(for geohash: String, cutoff: Date, preserving newestKey: String) {
        guard var map = participants[geohash], map.count > Self.maxParticipantsPerGeohash else { return }
        map = map.filter { $0.value >= cutoff || $0.key == newestKey }
        if map.count > Self.maxParticipantsPerGeohash {
            let excess = map.count - Self.maxParticipantsPerGeohash
            let victims = map
                .filter { $0.key != newestKey }
                .sorted { $0.value < $1.value }
                .prefix(excess)
            for (victimKey, _) in victims {
                map.removeValue(forKey: victimKey)
            }
        }
        participants[geohash] = map
    }

    private func scheduleCoalescedRefresh(includesActive: Bool) {
        if includesActive {
            pendingRefreshIncludesActive = true
        } else {
            pendingRefreshNeedsChangeNotification = true
        }
        guard pendingRefreshTask == nil else { return }
        pendingRefreshTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            self.pendingRefreshTask = nil
            let shouldRefreshActive = self.pendingRefreshIncludesActive
            let needsChangeNotice = self.pendingRefreshNeedsChangeNotification
            self.pendingRefreshIncludesActive = false
            self.pendingRefreshNeedsChangeNotification = false
            if shouldRefreshActive {
                if !self.refresh() {
                    self.objectWillChange.send()
                }
            } else if needsChangeNotice {
                self.objectWillChange.send()
            }
        }
    }

    private func cancelPendingRefresh() {
        pendingRefreshTask?.cancel()
        pendingRefreshTask = nil
        pendingRefreshIncludesActive = false
        pendingRefreshNeedsChangeNotification = false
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
        if !refresh(), removedAny {
            objectWillChange.send()
        }
    }

    /// Get participant count for a specific geohash
    func participantCount(for geohash: String) -> Int {
        let cutoff = Date().addingTimeInterval(activityCutoff)
        let map = participants[geohash.lowercased()] ?? [:]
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
        for (geohash, map) in participants {
            let active = map.filter { $0.value >= cutoff }
            if active.isEmpty {
                participants.removeValue(forKey: geohash)
                prunedAny = true
            } else if active.count != map.count {
                participants[geohash] = active
                prunedAny = true
            }
        }
        return prunedAny
    }

    /// Get the visible people list for the active geohash (read-only query)
    func getVisiblePeople() -> [GeoPerson] {
        guard let gh = activeGeohash, let context = context else { return [] }
        let cutoff = Date().addingTimeInterval(activityCutoff)
        let map = (participants[gh] ?? [:])
            .filter { $0.value >= cutoff }
            .filter { !context.isBlocked($0.key) }

        return map
            .map { (pub, seen) in
                GeoPerson(id: pub, displayName: context.displayNameForPubkey(pub), lastSeen: seen)
            }
            .sorted { $0.lastSeen > $1.lastSeen }
    }

    /// Refresh the visible people list. Publishes only when what the roster
    /// shows changed — who is present or how they're named — so subscribers
    /// (the people sheet, the bootstrapper's prune) don't rebuild on
    /// activity that only moved timestamps. Returns whether `visiblePeople`
    /// was published.
    @discardableResult
    func refresh() -> Bool {
        let people = getVisiblePeople()
        guard Self.rosterKey(people) != visibleDisplayNameByID else { return false }
        publishVisiblePeople(people)
        return true
    }

    private static func rosterKey(_ people: [GeoPerson]) -> [String: String] {
        Dictionary(people.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
    }

    private func publishVisiblePeople(_ people: [GeoPerson]) {
        var ids = Set<String>()
        ids.reserveCapacity(people.count)
        var namesByID: [String: String] = [:]
        namesByID.reserveCapacity(people.count)
        for person in people {
            ids.insert(person.id)
            namesByID[person.id] = person.displayName
        }
        if ids != visibleMemberIDs {
            visibleMemberIDs = ids
            visibleMembershipRevision &+= 1
        }
        if namesByID != visibleDisplayNameByID {
            visibleDisplayNameByID = namesByID
            visibleDisplayNameRevision &+= 1
        }
        visiblePeople = people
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
                    self.objectWillChange.send()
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
        publishVisiblePeople([])
    }

    /// Clear participant data for a specific geohash
    func clear(geohash: String) {
        let gh = geohash.lowercased()
        participants.removeValue(forKey: gh)
        if activeGeohash == gh {
            publishVisiblePeople([])
        }
    }
}
