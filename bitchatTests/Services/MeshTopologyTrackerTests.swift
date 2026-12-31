//
// MeshTopologyTrackerTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Testing
import Foundation
@testable import bitchat

struct MeshTopologyTrackerTests {
    private func hex(_ value: String) throws -> Data {
        try #require(Data(hexString: value))
    }

    @Test func directLinkProducesRoute() throws {
        let tracker = MeshTopologyTracker()
        let a = try hex("0102030405060708")
        let b = try hex("1112131415161718")

        // Bidirectional announcement
        tracker.updateNeighbors(for: a, neighbors: [b])
        tracker.updateNeighbors(for: b, neighbors: [a])
        
        let route = try #require(tracker.computeRoute(from: a, to: b))
        // Direct connection returns empty route (no intermediate hops)
        #expect(route == [])
    }

    @Test func multiHopRouteComputation() throws {
        let tracker = MeshTopologyTracker()
        let a = try hex("0001020304050607")
        let b = try hex("1011121314151617")
        let c = try hex("2021222324252627")
        let d = try hex("3031323334353637")

        // Bidirectional announcements for A-B, B-C, C-D
        tracker.updateNeighbors(for: a, neighbors: [b])
        tracker.updateNeighbors(for: b, neighbors: [a, c])
        tracker.updateNeighbors(for: c, neighbors: [b, d])
        tracker.updateNeighbors(for: d, neighbors: [c])

        let route = try #require(tracker.computeRoute(from: a, to: d))
        // Route should only contain intermediate hops (b, c), excluding start (a) and end (d)
        #expect(route == [b, c])
    }

    @Test func unconfirmedEdgeDoesNotRoute() throws {
        let tracker = MeshTopologyTracker()
        let a = try hex("0101010101010101")
        let b = try hex("0202020202020202")
        let c = try hex("0303030303030303")

        // A announces B (confirmed)
        // B announces A, C (confirmed A-B, unconfirmed B-C)
        // C does NOT announce B
        tracker.updateNeighbors(for: a, neighbors: [b])
        tracker.updateNeighbors(for: b, neighbors: [a, c])
        // C is silent or announces empty

        // Should NOT find route A->C because B->C is unconfirmed (C didn't announce B)
        #expect(tracker.computeRoute(from: a, to: c) == nil)
        
        // Now C announces B
        tracker.updateNeighbors(for: c, neighbors: [b])
        // Should find route
        let route = try #require(tracker.computeRoute(from: a, to: c))
        #expect(route == [b])
    }

    @Test func removingPeerClearsEdges() throws {
        let tracker = MeshTopologyTracker()
        let a = try hex("0F0E0D0C0B0A0908")
        let b = try hex("0A0B0C0D0E0F0001")
        let c = try hex("0011223344556677")

        tracker.updateNeighbors(for: a, neighbors: [b])
        tracker.updateNeighbors(for: b, neighbors: [a, c])
        tracker.updateNeighbors(for: c, neighbors: [b])

        let initialRoute = try #require(tracker.computeRoute(from: a, to: c))
        #expect(initialRoute == [b])

        tracker.removePeer(b)
        #expect(tracker.computeRoute(from: a, to: c) == nil)
    }

    @Test func sameStartAndEndReturnsEmptyRoute() throws {
        let tracker = MeshTopologyTracker()
        let a = try hex("0102030405060708")
        let b = try hex("1112131415161718")

        tracker.updateNeighbors(for: a, neighbors: [b])
        tracker.updateNeighbors(for: b, neighbors: [a])

        // When start == end, route should be empty (no intermediate hops needed)
        let route = try #require(tracker.computeRoute(from: a, to: a))
        #expect(route == [])
    }

    @Test func noPathReturnsNil() throws {
        let tracker = MeshTopologyTracker()
        let a = try hex("0101010101010101")
        let b = try hex("0202020202020202")
        let c = try hex("0303030303030303")
        let d = try hex("0404040404040404")

        // Two disconnected islands: A-B and C-D
        tracker.updateNeighbors(for: a, neighbors: [b])
        tracker.updateNeighbors(for: b, neighbors: [a])
        tracker.updateNeighbors(for: c, neighbors: [d])
        tracker.updateNeighbors(for: d, neighbors: [c])

        #expect(tracker.computeRoute(from: a, to: d) == nil)
    }

    @Test func hasRemoteNodesIgnoresSelfEntry() throws {
        let tracker = MeshTopologyTracker()
        let local = try hex("0102030405060708")
        let remote = try hex("1112131415161718")

        #expect(!tracker.hasRemoteNodes(excluding: local))

        // Only our own local topology entry should not keep idle reconciliation active.
        tracker.updateNeighbors(for: local, neighbors: [])
        #expect(!tracker.hasRemoteNodes(excluding: local))

        // A remote peer makes it true until removed/pruned.
        tracker.updateNeighbors(for: remote, neighbors: [local])
        #expect(tracker.hasRemoteNodes(excluding: local))

        tracker.removePeer(remote)
        #expect(!tracker.hasRemoteNodes(excluding: local))
    }

    /// Build a confirmed line topology n0 - n1 - ... - n(count-1).
    private func makeLine(_ tracker: MeshTopologyTracker, count: Int) throws -> [Data] {
        let nodes = try (0..<count).map { try hex(String(format: "%016x", $0 + 1)) }
        for i in 0..<count {
            var neighbors: [Data] = []
            if i > 0 { neighbors.append(nodes[i - 1]) }
            if i < count - 1 { neighbors.append(nodes[i + 1]) }
            tracker.updateNeighbors(for: nodes[i], neighbors: neighbors)
        }
        return nodes
    }

    @Test func maxHopsCapsIntermediateHopCount() throws {
        let tracker = MeshTopologyTracker()
        // 7 nodes: source + 5 intermediates + target
        let nodes = try makeLine(tracker, count: 7)

        // 5 intermediates exceed a 4-hop cap
        #expect(tracker.computeRoute(from: nodes[0], to: nodes[6], maxHops: 4) == nil)
        // 4 intermediates fit exactly
        let route = try #require(tracker.computeRoute(from: nodes[0], to: nodes[5], maxHops: 4))
        #expect(route == Array(nodes[1...4]))
    }

    @Test func staleNeighborBlocksRoute() throws {
        let tracker = MeshTopologyTracker()
        let a = try hex("0101010101010101")
        let b = try hex("0202020202020202")
        let c = try hex("0303030303030303")

        let staleDate = Date().addingTimeInterval(-120) // past 60s freshness
        tracker.updateNeighbors(for: a, neighbors: [b])
        tracker.updateNeighbors(for: b, neighbors: [a, c], at: staleDate)
        tracker.updateNeighbors(for: c, neighbors: [b])

        #expect(tracker.computeRoute(from: a, to: c) == nil)

        // Refreshing B restores the route.
        tracker.updateNeighbors(for: b, neighbors: [a, c])
        let route = try #require(tracker.computeRoute(from: a, to: c))
        #expect(route == [b])
    }

    @Test func versionGateBlocksV1AndUnknownHops() throws {
        let tracker = MeshTopologyTracker()
        let a = try hex("0101010101010101")
        let b = try hex("0202020202020202")
        let c = try hex("0303030303030303")

        tracker.updateNeighbors(for: a, neighbors: [b])
        tracker.updateNeighbors(for: b, neighbors: [a, c])
        tracker.updateNeighbors(for: c, neighbors: [b])

        // Without the gate the route exists.
        #expect(tracker.computeRoute(from: a, to: c) == [b])
        // Version-unknown hops are assumed v1-only and block gated routes.
        #expect(tracker.computeRoute(from: a, to: c, requiringVersion: 2) == nil)

        // A v1 observation does not unlock the gate.
        tracker.recordObservedVersion(1, for: b)
        tracker.recordObservedVersion(2, for: c)
        #expect(tracker.computeRoute(from: a, to: c, requiringVersion: 2) == nil)

        // Once the hop is observed speaking v2 the route opens.
        tracker.recordObservedVersion(2, for: b)
        let route = try #require(tracker.computeRoute(from: a, to: c, requiringVersion: 2))
        #expect(route == [b])
    }

    @Test func versionGateRequiresV2Target() throws {
        let tracker = MeshTopologyTracker()
        let a = try hex("0101010101010101")
        let b = try hex("0202020202020202")
        let c = try hex("0303030303030303")

        tracker.updateNeighbors(for: a, neighbors: [b])
        tracker.updateNeighbors(for: b, neighbors: [a, c])
        tracker.updateNeighbors(for: c, neighbors: [b])
        tracker.recordObservedVersion(2, for: b)

        // The recipient must decode the v2 frame too.
        #expect(tracker.computeRoute(from: a, to: c, requiringVersion: 2) == nil)

        tracker.recordObservedVersion(2, for: c)
        #expect(tracker.computeRoute(from: a, to: c, requiringVersion: 2) == [b])
    }

    @Test func pruneDropsStaleObservedVersions() throws {
        let tracker = MeshTopologyTracker()
        let a = try hex("0101010101010101")
        let b = try hex("0202020202020202")
        let c = try hex("0303030303030303")

        tracker.updateNeighbors(for: a, neighbors: [b])
        tracker.updateNeighbors(for: b, neighbors: [a, c])
        tracker.updateNeighbors(for: c, neighbors: [b])
        let old = Date().addingTimeInterval(-120)
        tracker.recordObservedVersion(2, for: b, at: old)
        tracker.recordObservedVersion(2, for: c, at: old)

        #expect(tracker.computeRoute(from: a, to: c, requiringVersion: 2) == [b])
        tracker.prune(olderThan: 60)
        // Claims are fresh but the version observations aged out.
        #expect(tracker.computeRoute(from: a, to: c, requiringVersion: 2) == nil)
    }

    @Test func capacityCapPreservesFreshPeersAndAdmitsAfterStalePrune() throws {
        let tracker = MeshTopologyTracker(maxTrackedNodes: 3)
        let a = try hex("0101010101010101")
        let b = try hex("0202020202020202")
        let c = try hex("0303030303030303")
        let d = try hex("0404040404040404")
        let t0 = Date(timeIntervalSince1970: 1_000)

        tracker.updateNeighbors(for: a, neighbors: [b], at: t0)
        tracker.updateNeighbors(for: b, neighbors: [a, c], at: t0)
        tracker.updateNeighbors(for: c, neighbors: [b], at: t0)
        tracker.recordObservedVersion(2, for: a, at: t0)
        tracker.recordObservedVersion(2, for: b, at: t0)
        tracker.recordObservedVersion(2, for: c, at: t0)

        // While all 3 tracked nodes are fresh, a 4th peer is rejected instead of evicting active peers.
        let t1 = t0.addingTimeInterval(10)
        tracker.updateNeighbors(for: d, neighbors: [c], at: t1)
        tracker.recordObservedVersion(2, for: d, at: t1)
        #expect(tracker.adjacencySnapshot().count == 3)
        #expect(tracker.adjacencySnapshot()[d] == nil)
        #expect(tracker.computeRoute(from: a, to: c, requiringVersion: 2, now: t1) == [b])

        // Existing tracked peers can still refresh their claims while at capacity.
        tracker.updateNeighbors(for: c, neighbors: [b, d], at: t1)
        #expect(tracker.adjacencySnapshot()[c] == Set([b, d]))

        // Once the older entries expire (>60s), inserting a new peer prunes stale entries first.
        let t2 = t0.addingTimeInterval(65)
        tracker.updateNeighbors(for: d, neighbors: [c], at: t2)
        #expect(tracker.adjacencySnapshot()[d] == Set([c]))
        #expect(tracker.adjacencySnapshot()[a] == nil)
        #expect(tracker.adjacencySnapshot()[b] == nil)
    }

    @Test func observedVersionCapDisplacesUnclaimedBeforeRejectingClaimed() throws {
        let tracker = MeshTopologyTracker(maxTrackedNodes: 2)
        let a = try hex("0101010101010101")
        let b = try hex("0202020202020202")
        let unclaimed1 = try hex("0a0a0a0a0a0a0a0a")
        let unclaimed2 = try hex("0b0b0b0b0b0b0b0b")
        let t0 = Date(timeIntervalSince1970: 2_000)

        // Fill observedVersions with 2 unclaimed peers (no topology claims).
        tracker.recordObservedVersion(2, for: unclaimed1, at: t0)
        tracker.recordObservedVersion(2, for: unclaimed2, at: t0.addingTimeInterval(1))

        // Add confirmed claims for A <-> B.
        tracker.updateNeighbors(for: a, neighbors: [b], at: t0.addingTimeInterval(2))
        tracker.updateNeighbors(for: b, neighbors: [a], at: t0.addingTimeInterval(2))

        // Claimed peer B can displace the oldest unclaimed entry so v2 routing activates.
        tracker.recordObservedVersion(2, for: b, at: t0.addingTimeInterval(3))
        #expect(tracker.computeRoute(from: a, to: b, requiringVersion: 2, now: t0.addingTimeInterval(3)) == [])

        // Another unclaimed peer cannot evict claimed peer B.
        let unclaimed3 = try hex("0c0c0c0c0c0c0c0c")
        tracker.recordObservedVersion(2, for: unclaimed3, at: t0.addingTimeInterval(4))
        #expect(tracker.computeRoute(from: a, to: b, requiringVersion: 2, now: t0.addingTimeInterval(4)) == [])
    }

    @Test func localNodeUpdateReclaimsSlotWhenCapacityIsFullOfFreshRemotePeers() throws {
        let tracker = MeshTopologyTracker(maxTrackedNodes: 3)
        let local = try hex("0000000000000001")
        let neighbor = try hex("0101010101010101")
        let remote1 = try hex("0202020202020202")
        let remote2 = try hex("0303030303030303")
        let t0 = Date(timeIntervalSince1970: 3_000)

        // Fill capacity with fresh remote peers; direct neighbor is oldest.
        tracker.updateNeighbors(for: neighbor, neighbors: [local], at: t0)
        tracker.updateNeighbors(for: remote1, neighbors: [remote2], at: t0.addingTimeInterval(1))
        tracker.updateNeighbors(for: remote2, neighbors: [remote1], at: t0.addingTimeInterval(2))

        // Local node insertion succeeds while staying within capacity, and evicts
        // the oldest non-neighbor remote peer rather than our connected neighbor.
        let t1 = t0.addingTimeInterval(3)
        tracker.updateNeighbors(for: local, neighbors: [neighbor], isLocal: true, at: t1)
        let snapshot = tracker.adjacencySnapshot()
        #expect(snapshot.count == 3)
        #expect(snapshot[local] == Set([neighbor]))
        #expect(snapshot[neighbor] == Set([local]))
        #expect(snapshot[remote1] == nil)
        #expect(tracker.computeRoute(from: local, to: neighbor, now: t1) == [])
    }

    @Test func eachPeerNeedsAConfirmedLinkToAHolder() throws {
        let tracker = MeshTopologyTracker()
        let holder1 = try hex("0101010101010101")
        let holder2 = try hex("0202020202020202")
        let peer1 = try hex("0303030303030303")
        let peer2 = try hex("0404040404040404")
        tracker.updateNeighbors(for: holder1, neighbors: [peer1])
        tracker.updateNeighbors(for: holder2, neighbors: [peer2])
        tracker.updateNeighbors(for: peer1, neighbors: [holder1])
        tracker.updateNeighbors(for: peer2, neighbors: [holder2])

        // Different holders may serve different peers.
        #expect(tracker.isEachPeer([peer1, peer2], linkedToAnyOf: [holder1, holder2]))
        // One peer without a link to a holder is enough to say no.
        #expect(!tracker.isEachPeer([peer1, peer2], linkedToAnyOf: [holder1]))
        #expect(!tracker.isEachPeer([peer1], linkedToAnyOf: []))
        // No peer is left to serve.
        #expect(tracker.isEachPeer([], linkedToAnyOf: [holder1]))
        // An ID that cannot be a peer is never served.
        #expect(!tracker.isEachPeer([Data()], linkedToAnyOf: [holder1]))
    }

    /// `nil` means that the node sent no neighbor list.
    @Test(arguments: [
        (holderClaims: true, peerClaims: false as Bool?),
        (holderClaims: true, peerClaims: nil),
        (holderClaims: false, peerClaims: true),
        (holderClaims: nil, peerClaims: true)
    ] as [(holderClaims: Bool?, peerClaims: Bool?)])
    func oneSidedClaimIsNoLink(holderClaims: Bool?, peerClaims: Bool?) throws {
        let tracker = MeshTopologyTracker()
        let holder = try hex("0101010101010101")
        let peer = try hex("0202020202020202")
        if let holderClaims {
            tracker.updateNeighbors(for: holder, neighbors: holderClaims ? [peer] : [])
        }
        if let peerClaims {
            tracker.updateNeighbors(for: peer, neighbors: peerClaims ? [holder] : [])
        }

        #expect(!tracker.isEachPeer([peer], linkedToAnyOf: [holder]))
    }

    @Test(arguments: [(holderAge: 59.0, peerAge: 59.0, linked: true),
                      (holderAge: 60.0, peerAge: 0.0, linked: false),
                      (holderAge: 0.0, peerAge: 60.0, linked: false)])
    func staleNeighborListIsNoLink(holderAge: TimeInterval, peerAge: TimeInterval, linked: Bool) throws {
        let tracker = MeshTopologyTracker()
        let holder = try hex("0101010101010101")
        let peer = try hex("0202020202020202")
        let now = Date(timeIntervalSince1970: 4_000)
        tracker.updateNeighbors(for: holder, neighbors: [peer], at: now.addingTimeInterval(-holderAge))
        tracker.updateNeighbors(for: peer, neighbors: [holder], at: now.addingTimeInterval(-peerAge))

        #expect(tracker.isEachPeer([peer], linkedToAnyOf: [holder], now: now) == linked)
    }

}
