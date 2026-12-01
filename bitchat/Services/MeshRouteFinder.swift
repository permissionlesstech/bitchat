import Foundation

/// Hop-by-hop route search over confirmed mesh claims.
///
/// The tracker stores neighbor claims in a `Set`. Walking that set makes two
/// equal-length paths race: whichever node the set yields first becomes the
/// source route, and the next call can pick the other one. A source route
/// that flips sends the same packet down a different chain and then falls
/// back to a flood when the first chain does not confirm.
///
/// Neighbors are expanded in ascending routing-id order. The first time BFS
/// reaches the target is then the shortest path, and among shortest paths it
/// is the lexicographically smallest sequence of hop ids. The same graph
/// always produces the same route.
enum MeshRouteFinder {
    struct VersionStamp {
        var version: UInt8
        var seenAt: Date
    }

    /// Intermediate hops from `source` to `target`, excluding both ends.
    /// `[]` means source and target are the same node. `nil` means no
    /// confirmed fresh path within `maxHops` intermediates.
    static func route(
        from source: UInt64,
        to target: UInt64,
        claims: [UInt64: Set<UInt64>],
        lastSeen: [UInt64: Date],
        observedVersions: [UInt64: VersionStamp],
        maxHops: Int,
        requiringVersion: UInt8?,
        now: Date,
        freshness: TimeInterval
    ) -> [UInt64]? {
        if source == target { return [] }
        guard maxHops >= 0 else { return nil }

        let freshnessDeadline = now.addingTimeInterval(-freshness)
        func meetsRequiredVersion(_ peer: UInt64) -> Bool {
            guard let requiringVersion else { return true }
            return (observedVersions[peer]?.version ?? 1) >= requiringVersion
        }
        func isFresh(_ peer: UInt64) -> Bool {
            guard let seen = lastSeen[peer] else { return false }
            return seen > freshnessDeadline
        }

        var visited: Set<UInt64> = [source]
        var parent: [UInt64: UInt64] = [:]
        var queueNodes: [(node: UInt64, depth: Int)] = [(source, 0)]
        var head = 0

        while head < queueNodes.count {
            let (last, depth) = queueNodes[head]
            head += 1
            if depth > maxHops { continue }
            guard let neighbors = claims[last], isFresh(last) else { continue }

            for neighbor in neighbors.sorted() {
                if visited.contains(neighbor) { continue }
                guard meetsRequiredVersion(neighbor) else { continue }
                guard let neighborClaims = claims[neighbor], neighborClaims.contains(last) else { continue }
                guard isFresh(neighbor) else { continue }

                if neighbor == target {
                    var hops: [UInt64] = []
                    hops.reserveCapacity(depth)
                    var current = last
                    while current != source {
                        hops.append(current)
                        guard let previous = parent[current] else { break }
                        current = previous
                    }
                    hops.reverse()
                    return hops
                }

                visited.insert(neighbor)
                if depth < maxHops {
                    parent[neighbor] = last
                    queueNodes.append((neighbor, depth + 1))
                }
            }
        }
        return nil
    }
}
