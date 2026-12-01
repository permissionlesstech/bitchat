//
// GeohashChatActivityTracker.swift
// bitchat
//
// Tracks actual chat-message activity per sampled geohash so the empty mesh
// timeline can point at a nearby channel where a conversation is happening —
// not merely where participants are present.
// This is free and unencumbered software released into the public domain.
//

import Foundation

/// A recent chat message observed in a sampled geohash channel.
struct GeohashChatPreview: Equatable, Sendable {
    let senderName: String
    let content: String
    let timestamp: Date
}

/// The liveliest nearby conversation, resolved against the user's regional
/// channels.
struct NearbyConversation: Equatable, Sendable {
    let channel: GeohashChannel
    /// Chat messages seen within the activity window.
    let messageCount: Int
    let lastMessage: GeohashChatPreview
}

/// Records kind-20000 chat events seen by the background geohash sampling
/// subscriptions (blocked and self senders are filtered by the caller) and
/// answers "where nearby is a conversation actually happening?".
@MainActor
final class GeohashChatActivityTracker: ObservableObject {
    static let shared = GeohashChatActivityTracker()

    /// How far back a message still counts as "a conversation is happening".
    private let window: TimeInterval
    /// Per-geohash recent message timestamps (pruned to the window).
    private var messageTimes: [String: [Date]] = [:]
    /// Per-geohash newest message preview.
    private var lastMessages: [String: GeohashChatPreview] = [:]
    private let now: () -> Date

    #if DEBUG
    /// Number of distinct geohashes currently held in memory; exposed only
    /// for regression tests verifying stale entries get evicted.
    var _trackedGeohashCountForTesting: Int { messageTimes.count }
    #endif

    init(
        window: TimeInterval = TransportConfig.uiGeohashChatActivityWindowSeconds,
        now: @escaping () -> Date = { Date() }
    ) {
        self.window = window
        self.now = now
    }

    func recordChatMessage(
        geohash: String,
        senderName: String,
        content: String,
        timestamp: Date
    ) {
        let gh = geohash.lowercased()
        let currentNow = now()
        let clamped = min(timestamp, currentNow)
        let cutoff = currentNow.addingTimeInterval(-window)
        guard currentNow.timeIntervalSince(clamped) < window else { return }

        var times = messageTimes[gh] ?? []
        times.append(clamped)
        times.removeAll { !Self.inWindow($0, cutoff: cutoff, now: currentNow) }
        messageTimes[gh] = times

        if let existing = lastMessages[gh], existing.timestamp <= currentNow, existing.timestamp > clamped {
            // Keep the newer preview. A preview ahead of the clock is not
            // newer: it was stamped before a backward step, and keeping it
            // makes the channel look active until wall time catches up.
        } else {
            lastMessages[gh] = GeohashChatPreview(senderName: senderName, content: content, timestamp: clamped)
        }

        // A geohash's timestamp array only ever gets pruned down to empty —
        // its dictionary entry (and the paired lastMessages entry) is never
        // dropped, so roaming across many regions over a long session leaks
        // one entry per distinct geohash ever observed. Sweep other geohashes
        // here so activity that has fully aged out gets evicted instead of
        // sitting in memory for the rest of the process's lifetime.
        pruneStaleGeohashes(except: gh, cutoff: cutoff, now: currentNow)

        objectWillChange.send()
    }

    /// Messages seen in the window for one geohash.
    func messageCount(for geohash: String) -> Int {
        guard let times = messageTimes[geohash.lowercased()], !times.isEmpty else { return 0 }
        let cutoff = now().addingTimeInterval(-window)
        let currentNow = now()
        return times.reduce(0) { Self.inWindow($1, cutoff: cutoff, now: currentNow) ? $0 + 1 : $0 }
    }

    func lastMessage(for geohash: String) -> GeohashChatPreview? {
        let gh = geohash.lowercased()
        guard messageCount(for: gh) > 0 else { return nil }
        return lastMessages[gh]
    }

    /// The busiest channel with at least one chat message in the window.
    /// Ties go to the more local (higher-precision) channel, so a lone
    /// message on your block beats a lone message across the region.
    func mostActiveConversation(among channels: [GeohashChannel]) -> NearbyConversation? {
        let currentNow = now()
        let cutoff = currentNow.addingTimeInterval(-window)
        var best: NearbyConversation?
        for channel in channels {
            let gh = channel.geohash.lowercased()
            guard let times = messageTimes[gh], !times.isEmpty else { continue }
            let count = times.reduce(0) { Self.inWindow($1, cutoff: cutoff, now: currentNow) ? $0 + 1 : $0 }
            guard count > 0, let last = lastMessages[gh] else { continue }
            let candidate = NearbyConversation(channel: channel, messageCount: count, lastMessage: last)
            if let current = best {
                let better = count > current.messageCount
                    || (count == current.messageCount
                        && channel.level.precision > current.channel.level.precision)
                if better { best = candidate }
            } else {
                best = candidate
            }
        }
        return best
    }

    /// Snapshot of currently active geohashes and their recent message counts
    /// within the activity window (used by the 3D globe live activity layer).
    func activeGeohashCounts() -> [String: Int] {
        let currentNow = now()
        let cutoff = currentNow.addingTimeInterval(-window)
        var counts: [String: Int] = [:]
        for (gh, times) in messageTimes {
            let activeCount = times.reduce(0) { Self.inWindow($1, cutoff: cutoff, now: currentNow) ? $0 + 1 : $0 }
            if activeCount > 0 {
                counts[gh] = activeCount
            }
        }
        return counts
    }

    func clear() {
        messageTimes.removeAll()
        lastMessages.removeAll()
        objectWillChange.send()
    }

    /// Drops any tracked geohash (other than `keep`) whose messages have all
    /// aged out of the window, so the maps stay bounded to recently-active
    /// geohashes instead of growing for the life of the process.
    private static func inWindow(_ time: Date, cutoff: Date, now: Date) -> Bool {
        time >= cutoff && time <= now
    }

    private func pruneStaleGeohashes(except keep: String, cutoff: Date, now: Date) {
        var stale: [String] = []
        for (gh, times) in messageTimes where gh != keep {
            // `lastMessages[gh]` tracks the newest timestamp recorded for `gh`,
            // so checking it avoids allocating a filtered `[Date]` per geohash.
            if let newest = lastMessages[gh]?.timestamp {
                if !Self.inWindow(newest, cutoff: cutoff, now: now) {
                    stale.append(gh)
                }
            } else if !times.contains(where: { Self.inWindow($0, cutoff: cutoff, now: now) }) {
                stale.append(gh)
            }
        }
        for gh in stale {
            messageTimes.removeValue(forKey: gh)
            lastMessages.removeValue(forKey: gh)
        }
    }
}
