//
// PublicChatSearch.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Observation

/// Search belongs to a window. A Places feed consumes the query directly,
/// while a timeline also has a chronological list of navigable matches.
@MainActor
@Observable
final class PublicChatSearch {
    var query = ""
    private(set) var isPresented = false
    private(set) var activeIndex: Int?
    private(set) var jumpRequestID = 0

    private var matches: [String] = []
    @ObservationIgnored private(set) nonisolated(unsafe) var pendingRefresh: Task<Void, Never>?

    deinit {
        pendingRefresh?.cancel()
    }

    var matchCount: Int { matches.count }

    var activeMessageID: String? {
        guard isPresented, let activeIndex, matches.indices.contains(activeIndex) else { return nil }
        return matches[activeIndex]
    }

    func open() {
        isPresented = true
    }

    func close() {
        isPresented = false
        query = ""
        clearMatches()
    }

    func previous() {
        guard !matches.isEmpty else { return }
        activeIndex = ((activeIndex ?? 0) + matches.count - 1) % matches.count
        jumpRequestID &+= 1
    }

    func next() {
        guard !matches.isEmpty else { return }
        activeIndex = ((activeIndex ?? -1) + 1) % matches.count
        jumpRequestID &+= 1
    }

    /// Debounce typing. Incoming messages share the pending refresh so a
    /// busy conversation can't postpone results indefinitely.
    func scheduleRefresh(in timeline: PublicChatModel, queryChanged: Bool) {
        guard isPresented, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            clearMatches()
            return
        }
        guard queryChanged || pendingRefresh == nil else { return }
        pendingRefresh?.cancel()
        let requestedQuery = query
        pendingRefresh = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self else { return }
            self.pendingRefresh = nil
            guard self.isPresented, self.query == requestedQuery else { return }
            let latest = MessageInteractionCodec.matchingMessageIDs(in: timeline.messages, query: requestedQuery)
            self.apply(latest, jumpToNewest: queryChanged)
        }
    }

    private func clearMatches() {
        pendingRefresh?.cancel()
        pendingRefresh = nil
        matches = []
        activeIndex = nil
    }

    private func apply(_ latest: [String], jumpToNewest: Bool) {
        let previousID = activeMessageID
        matches = latest
        if latest.isEmpty {
            activeIndex = nil
        } else if jumpToNewest {
            activeIndex = latest.count - 1
            jumpRequestID &+= 1
        } else if let previousID, let index = latest.firstIndex(of: previousID) {
            activeIndex = index
        } else {
            activeIndex = min(activeIndex ?? (latest.count - 1), latest.count - 1)
        }
    }
}
