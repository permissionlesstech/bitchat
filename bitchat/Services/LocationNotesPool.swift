//
// LocationNotesPool.swift
// bitchat
//
// Refcounted pool of LocationNotesManager instances keyed by geohash, so
// surfaces watching the same place (the nearby-notes counter and the notices
// sheet's geo tab) share one relay subscription instead of opening two
// identical 9-cell REQs.
// This is free and unencumbered software released into the public domain.
//

import Foundation

@MainActor
final class LocationNotesPool {
    static let shared = LocationNotesPool()

    private var entries: [String: (manager: LocationNotesManager, refs: Int)] = [:]
    private let makeManager: @MainActor (String) -> LocationNotesManager

    /// The factory is injectable so tests can pool managers built over stub
    /// dependencies; live use derives one real manager per geohash.
    init(makeManager: @escaping @MainActor (String) -> LocationNotesManager = { LocationNotesManager(geohash: $0) }) {
        self.makeManager = makeManager
    }

    /// Returns the shared manager for `geohash` (case-insensitive), creating
    /// it on first acquire and reviving a cancelled one on re-acquire.
    /// Callers must never `cancel` a pooled manager — release it and acquire
    /// the new geohash instead.
    func acquire(_ geohash: String) -> LocationNotesManager {
        let key = geohash.lowercased()
        if let entry = entries[key] {
            entries[key] = (entry.manager, entry.refs + 1)
            if entry.manager.state == .idle {
                entry.manager.refresh()
            }
            return entry.manager
        }
        let manager = makeManager(key)
        entries[key] = (manager, 1)
        return manager
    }

    /// Balances `acquire`: the last release cancels the subscription and
    /// drops the entry. Releasing an instance the pool doesn't own (a
    /// test-injected manager) degrades to a plain `cancel()`.
    func release(_ manager: LocationNotesManager?) {
        guard let manager else { return }
        guard let entry = entries[manager.geohash], entry.manager === manager else {
            manager.cancel()
            return
        }
        if entry.refs <= 1 {
            entries[manager.geohash] = nil
            manager.cancel()
        } else {
            entries[manager.geohash] = (entry.manager, entry.refs - 1)
        }
    }

    /// Delivers a BLE-gateway-carried kind-1 or kind-7 event into any active
    /// pooled manager whose 9-cell grid covers `geohash`.
    func injectCarriedEvent(_ event: NostrEvent, geohash: String) {
        let target = geohash.lowercased()
        for entry in entries.values {
            let manager = entry.manager
            if manager.geohash == target || Geohash.neighbors(of: manager.geohash).contains(target) {
                manager.ingestCarriedEvent(event)
            }
        }
    }

    /// Retracts a locally deleted event ID (e.g. a bridged board post's Nostr
    /// copy) from any active pooled manager whose 9-cell grid covers `geohash`.
    func retractEvent(id eventID: String, geohash: String) {
        let target = geohash.lowercased()
        for entry in entries.values {
            let manager = entry.manager
            if manager.geohash == target || Geohash.neighbors(of: manager.geohash).contains(target) {
                manager.retractLocalEvent(id: eventID)
            }
        }
    }

    /// Snapshot of currently loaded note counts per pooled geohash (used by
    /// the 3D globe activity layer).
    func activeNoteCounts() -> [String: Int] {
        var counts: [String: Int] = [:]
        for (gh, entry) in entries {
            let count = entry.manager.notes.count
            if count > 0 {
                counts[gh] = count
            }
        }
        return counts
    }

    /// Identity-change hook: clears pre-restore notes and re-derives/refreshes
    /// every pooled manager in place so mounted Place/Home views stay live.
    func resetForIdentityChange() {
        for entry in entries.values {
            entry.manager.resetForIdentityChange()
        }
    }

    /// Panic-wipe hook: cancel subscriptions, wipe in-memory notes/identities,
    /// and drop every pooled manager.
    func resetForPanic() {
        for entry in entries.values {
            entry.manager.resetForPanic()
        }
        entries.removeAll(keepingCapacity: false)
    }
}
