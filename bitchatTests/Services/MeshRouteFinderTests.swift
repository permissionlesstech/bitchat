import Foundation
import Testing
@testable import bitchat

struct MeshRouteFinderTests {
    private let now = Date(timeIntervalSince1970: 10_000)
    private let freshness: TimeInterval = 60

    private struct Graph {
        var claims: [UInt64: Set<UInt64>] = [:]
        var lastSeen: [UInt64: Date] = [:]
        var versions: [UInt64: MeshRouteFinder.VersionStamp] = [:]

        mutating func see(_ node: UInt64, at date: Date) {
            lastSeen[node] = date
        }

        mutating func claim(_ from: UInt64, _ to: UInt64) {
            claims[from, default: []].insert(to)
        }

        mutating func link(_ a: UInt64, _ b: UInt64, at date: Date) {
            claim(a, b)
            claim(b, a)
            see(a, at: date)
            see(b, at: date)
        }

        mutating func version(_ node: UInt64, _ version: UInt8, at date: Date) {
            versions[node] = MeshRouteFinder.VersionStamp(version: version, seenAt: date)
        }

        func route(
            from source: UInt64,
            to target: UInt64,
            maxHops: Int = 10,
            requiringVersion: UInt8? = nil,
            now: Date,
            freshness: TimeInterval
        ) -> [UInt64]? {
            MeshRouteFinder.route(
                from: source,
                to: target,
                claims: claims,
                lastSeen: lastSeen,
                observedVersions: versions,
                maxHops: maxHops,
                requiringVersion: requiringVersion,
                now: now,
                freshness: freshness
            )
        }
    }

    @Test func sameNodeNeedsNoHops() {
        var graph = Graph()
        graph.see(1, at: now)
        let route = graph.route(from: 1, to: 1, now: now, freshness: freshness)
        #expect(route == [])
    }

    @Test func directConfirmedEdgeHasNoIntermediate() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        let route = graph.route(from: 1, to: 2, now: now, freshness: freshness)
        #expect(route == [])
    }

    @Test func lineUsesEveryIntermediate() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(2, 3, at: now)
        graph.link(3, 4, at: now)
        let route = graph.route(from: 1, to: 4, now: now, freshness: freshness)
        #expect(route == [2, 3])
    }

    @Test func oneWayClaimIsNotARoute() {
        var graph = Graph()
        graph.claim(1, 2)
        graph.see(1, at: now)
        graph.see(2, at: now)
        let route = graph.route(from: 1, to: 2, now: now, freshness: freshness)
        #expect(route == nil)
    }

    @Test func reverseClaimAloneIsNotARoute() {
        var graph = Graph()
        graph.claim(2, 1)
        graph.see(1, at: now)
        graph.see(2, at: now)
        let route = graph.route(from: 1, to: 2, now: now, freshness: freshness)
        #expect(route == nil)
    }

    @Test func confirmingTheReturnEdgeOpensTheRoute() {
        var graph = Graph()
        graph.claim(1, 2)
        graph.see(1, at: now)
        graph.see(2, at: now)
        #expect(graph.route(from: 1, to: 2, now: now, freshness: freshness) == nil)
        graph.claim(2, 1)
        #expect(graph.route(from: 1, to: 2, now: now, freshness: freshness) == [])
    }

    @Test func selfClaimDoesNotCreateAHop() {
        var graph = Graph()
        graph.claim(1, 1)
        graph.link(1, 2, at: now)
        let route = graph.route(from: 1, to: 2, now: now, freshness: freshness)
        #expect(route == [])
    }

    @Test func disconnectedIslandsDoNotRoute() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(3, 4, at: now)
        #expect(graph.route(from: 1, to: 4, now: now, freshness: freshness) == nil)
        #expect(graph.route(from: 2, to: 3, now: now, freshness: freshness) == nil)
    }

    @Test func aCycleDoesNotRevisitANode() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(2, 3, at: now)
        graph.link(3, 1, at: now)
        graph.link(3, 4, at: now)
        let route = graph.route(from: 1, to: 4, now: now, freshness: freshness)
        #expect(route == [2, 3])
    }

    @Test func staleSourceBlocksEveryEdge() {
        var graph = Graph()
        graph.link(1, 2, at: now.addingTimeInterval(-120))
        graph.link(2, 3, at: now)
        graph.see(1, at: now.addingTimeInterval(-120))
        let route = graph.route(from: 1, to: 3, now: now, freshness: freshness)
        #expect(route == nil)
    }

    @Test func staleMiddleDropsThatPath() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(2, 3, at: now)
        graph.see(2, at: now.addingTimeInterval(-120))
        let route = graph.route(from: 1, to: 3, now: now, freshness: freshness)
        #expect(route == nil)
    }

    @Test func aFreshParallelPathSurvivesAStaleOne() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(2, 4, at: now)
        graph.see(2, at: now.addingTimeInterval(-120))
        graph.link(1, 3, at: now)
        graph.link(3, 4, at: now)
        let route = graph.route(from: 1, to: 4, now: now, freshness: freshness)
        #expect(route == [3])
    }

    @Test func exactlyTheFreshnessDeadlineIsStale() {
        var graph = Graph()
        graph.link(1, 2, at: now.addingTimeInterval(-freshness))
        let route = graph.route(from: 1, to: 2, now: now, freshness: freshness)
        #expect(route == nil)
    }

    @Test func oneSecondInsideTheFreshnessWindowIsUsable() {
        var graph = Graph()
        graph.link(1, 2, at: now.addingTimeInterval(-(freshness - 1)))
        let route = graph.route(from: 1, to: 2, now: now, freshness: freshness)
        #expect(route == [])
    }

    @Test func missingVersionBlocksARequiredHop() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(2, 3, at: now)
        graph.version(3, 2, at: now)
        let route = graph.route(from: 1, to: 3, requiringVersion: 2, now: now, freshness: freshness)
        #expect(route == nil)
    }

    @Test func missingVersionOnTheTargetBlocksTheRoute() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.version(2, 1, at: now)
        let route = graph.route(from: 1, to: 2, requiringVersion: 2, now: now, freshness: freshness)
        #expect(route == nil)
    }

    @Test func theSourceDoesNotNeedTheRequiredVersion() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.version(2, 2, at: now)
        let route = graph.route(from: 1, to: 2, requiringVersion: 2, now: now, freshness: freshness)
        #expect(route == [])
    }

    @Test func anEqualVersionIsEnough() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(2, 3, at: now)
        graph.version(2, 2, at: now)
        graph.version(3, 2, at: now)
        let route = graph.route(from: 1, to: 3, requiringVersion: 2, now: now, freshness: freshness)
        #expect(route == [2])
    }

    @Test func aHigherVersionStillPasses() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.version(2, 3, at: now)
        let route = graph.route(from: 1, to: 2, requiringVersion: 2, now: now, freshness: freshness)
        #expect(route == [])
    }

    @Test func withoutAVersionRequirementV1HopsAreUsed() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(2, 3, at: now)
        let route = graph.route(from: 1, to: 3, now: now, freshness: freshness)
        #expect(route == [2])
    }

    @Test func maxHopsAllowsTheExactIntermediateCount() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(2, 3, at: now)
        graph.link(3, 4, at: now)
        let route = graph.route(from: 1, to: 4, maxHops: 2, now: now, freshness: freshness)
        #expect(route == [2, 3])
    }

    @Test func oneHopUnderTheLimitFails() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(2, 3, at: now)
        graph.link(3, 4, at: now)
        let route = graph.route(from: 1, to: 4, maxHops: 1, now: now, freshness: freshness)
        #expect(route == nil)
    }

    @Test func zeroIntermediatesStillAllowsADirectEdge() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(2, 3, at: now)
        #expect(graph.route(from: 1, to: 2, maxHops: 0, now: now, freshness: freshness) == [])
        #expect(graph.route(from: 1, to: 3, maxHops: 0, now: now, freshness: freshness) == nil)
    }

    @Test func aNegativeHopLimitFindsNothing() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        let route = graph.route(from: 1, to: 2, maxHops: -1, now: now, freshness: freshness)
        #expect(route == nil)
    }

    @Test func equalLengthPathsPickTheLowerHopId() {
        var graph = Graph()
        // 1—9—4 and 1—3—4. 3 is the smaller intermediate.
        graph.link(1, 9, at: now)
        graph.link(9, 4, at: now)
        graph.link(1, 3, at: now)
        graph.link(3, 4, at: now)
        let first = graph.route(from: 1, to: 4, now: now, freshness: freshness)
        let second = graph.route(from: 1, to: 4, now: now, freshness: freshness)
        #expect(first == [3])
        #expect(second == first)
    }

    @Test func threeEqualPathsPickTheLowestSequence() {
        var graph = Graph()
        graph.link(1, 8, at: now)
        graph.link(8, 4, at: now)
        graph.link(1, 5, at: now)
        graph.link(5, 4, at: now)
        graph.link(1, 2, at: now)
        graph.link(2, 4, at: now)
        let route = graph.route(from: 1, to: 4, now: now, freshness: freshness)
        #expect(route == [2])
    }

    @Test func aShorterHigherIdBeatsALongerLowerId() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(2, 3, at: now)
        graph.link(3, 9, at: now)
        graph.link(1, 8, at: now)
        graph.link(8, 9, at: now)
        let route = graph.route(from: 1, to: 9, now: now, freshness: freshness)
        #expect(route == [8])
    }

    @Test func theSecondHopIsAlsoTheLowerId() {
        var graph = Graph()
        // 1—2—7—9 and 1—2—4—9. Both length 3. 4 < 7, so the second hop is 4.
        graph.link(1, 2, at: now)
        graph.link(2, 7, at: now)
        graph.link(7, 9, at: now)
        graph.link(2, 4, at: now)
        graph.link(4, 9, at: now)
        let route = graph.route(from: 1, to: 9, now: now, freshness: freshness)
        #expect(route == [2, 4])
    }

    @Test func aLowerFirstHopWinsEvenIfItsSecondHopIsHigher() {
        var graph = Graph()
        // 1—3—8—9 versus 1—6—2—9. Compare (3, 8) with (6, 2). 3 < 6.
        graph.link(1, 3, at: now)
        graph.link(3, 8, at: now)
        graph.link(8, 9, at: now)
        graph.link(1, 6, at: now)
        graph.link(6, 2, at: now)
        graph.link(2, 9, at: now)
        let route = graph.route(from: 1, to: 9, now: now, freshness: freshness)
        #expect(route == [3, 8])
    }

    @Test func aLongLinePastTheDefaultHopCapFails() {
        var graph = Graph()
        for node in UInt64(1)...12 {
            graph.link(node, node + 1, at: now)
        }
        #expect(graph.route(from: 1, to: 13, maxHops: 10, now: now, freshness: freshness) == nil)
        let allowed = graph.route(from: 1, to: 12, maxHops: 10, now: now, freshness: freshness)
        #expect(allowed == Array(UInt64(2)...11))
    }

    @Test func anUnseenNeighborIsNotFresh() {
        var graph = Graph()
        graph.claim(1, 2)
        graph.claim(2, 1)
        graph.see(1, at: now)
        let route = graph.route(from: 1, to: 2, now: now, freshness: freshness)
        #expect(route == nil)
    }

    @Test func repeatedSearchesStayOnTheSameRoute() {
        var graph = Graph()
        for node in [UInt64(1), 4, 6, 8] {
            graph.link(1, node, at: now)
            graph.link(node, 20, at: now)
        }
        let routes = (0..<5).map { _ in
            graph.route(from: 1, to: 20, now: now, freshness: freshness)
        }
        #expect(routes.allSatisfy { $0 == [4] })
    }

    @Test func aVersionedDetourIsUsedWhenTheShortHopIsV1() {
        var graph = Graph()
        graph.link(1, 2, at: now)
        graph.link(2, 9, at: now)
        graph.link(1, 3, at: now)
        graph.link(3, 4, at: now)
        graph.link(4, 9, at: now)
        graph.version(3, 2, at: now)
        graph.version(4, 2, at: now)
        graph.version(9, 2, at: now)
        let open = graph.route(from: 1, to: 9, now: now, freshness: freshness)
        let gated = graph.route(from: 1, to: 9, requiringVersion: 2, now: now, freshness: freshness)
        #expect(open == [2])
        #expect(gated == [3, 4])
    }

    @Test func theTrackerPicksTheLowerDataHop() throws {
        let tracker = MeshTopologyTracker()
        let source = Data([0, 0, 0, 0, 0, 0, 0, 1])
        let low = Data([0, 0, 0, 0, 0, 0, 0, 3])
        let high = Data([0, 0, 0, 0, 0, 0, 0, 9])
        let target = Data([0, 0, 0, 0, 0, 0, 0, 4])
        tracker.updateNeighbors(for: source, neighbors: [low, high])
        tracker.updateNeighbors(for: low, neighbors: [source, target])
        tracker.updateNeighbors(for: high, neighbors: [source, target])
        tracker.updateNeighbors(for: target, neighbors: [low, high])
        let first = try #require(tracker.computeRoute(from: source, to: target))
        let second = try #require(tracker.computeRoute(from: source, to: target))
        #expect(first == [low])
        #expect(second == first)
    }
}
