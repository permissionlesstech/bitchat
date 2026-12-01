import Foundation

/// Oldest-first record of Nostr event ids that have already been handled.
///
/// A relaunch used to trust the file as a unique list. A duplicated id in
/// that file made the set and the array disagree: trimming the first copy
/// forgot the id, and the next append stored it again. The extra copy then
/// pushed a newer id out of the cap. This log keeps one copy, in first-seen
/// order, and forgets an id only when no copy remains.
struct ProcessedEventLog: Equatable {
    private(set) var ids: [String] = []
    private(set) var known: Set<String> = []

    init(ids: [String] = []) {
        _ = append(ids, cap: Int.max)
    }

    /// Adds ids that are not already present. Empty ids are ignored.
    /// Returns whether at least one new id was stored before trimming.
    @discardableResult
    mutating func append(_ newIDs: [String], cap: Int) -> Bool {
        guard cap > 0 else { return false }
        var added = false
        for id in newIDs where !id.isEmpty && known.insert(id).inserted {
            ids.append(id)
            added = true
        }
        trim(to: cap)
        return added
    }

    func contains(_ id: String) -> Bool {
        known.contains(id)
    }

    private mutating func trim(to cap: Int) {
        guard cap >= 0, ids.count > cap else { return }
        let overflow = ids.count - cap
        ids.removeFirst(overflow)
        known = Set(ids)
    }
}
