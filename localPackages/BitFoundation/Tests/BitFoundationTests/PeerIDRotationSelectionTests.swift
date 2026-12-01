import Foundation
import Testing
@testable import BitFoundation

struct PeerIDRotationSelectionTests {
    private func peer(_ byte: UInt8) -> Data {
        Data(repeating: byte, count: 8)
    }

    private func roster(count: Int) -> [Data] {
        (0..<count).map { peer(UInt8($0 + 1)) }
    }

    @Test func anEmptyRosterSelectsNobody() {
        let selected = PeerIDRotation.peersForAnnounce(peerIDs: [], announceIndex: 0)
        #expect(selected.isEmpty)
    }

    @Test func emptyIdsAreDropped() {
        let selected = PeerIDRotation.peersForAnnounce(
            peerIDs: [Data(), peer(1), Data()],
            announceIndex: 0
        )
        #expect(selected == [peer(1)])
    }

    @Test func aRepeatedIdKeepsItsFirstPlace() {
        let selected = PeerIDRotation.peersForAnnounce(
            peerIDs: [peer(1), peer(2), peer(1), peer(3)],
            announceIndex: 4
        )
        #expect(selected == [peer(1), peer(2), peer(3)])
    }

    @Test func fewerFavouritesThanSlotsAreAllCarriedEveryAnnounce() {
        let peers = roster(count: 3)
        let first = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 0)
        let later = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 50)
        #expect(first == peers)
        #expect(later == peers)
    }

    @Test func exactlyEightFavouritesFillTheBlockWithoutRotating() {
        let peers = roster(count: PeerIDRotation.tagSlots)
        let selected = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 9)
        #expect(selected == peers)
        #expect(selected.count == PeerIDRotation.tagSlots)
    }

    @Test func theFirstAnnounceTakesTheFirstWindow() {
        let peers = roster(count: 20)
        let selected = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 0)
        #expect(selected == Array(peers.prefix(PeerIDRotation.tagSlots)))
    }

    @Test func theNextAnnounceContinuesAroundTheRoster() {
        let peers = roster(count: 20)
        let selected = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 1)
        #expect(selected == Array(peers[8..<16]))
    }

    @Test func aWindowWrapsToTheFront() {
        let peers = roster(count: 10)
        // start = (1 * 8) % 10 = 8, then 8,9,0,1,2,3,4,5
        let selected = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 1)
        #expect(selected == [peers[8], peers[9]] + Array(peers[0..<6]))
    }

    @Test func theSameIndexAlwaysSelectsTheSamePeers() {
        let peers = roster(count: 23)
        let first = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 11)
        let second = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 11)
        #expect(first == second)
        #expect(first.count == PeerIDRotation.tagSlots)
    }

    @Test func aFullCycleReturnsToTheFirstWindow() {
        let peers = roster(count: 20)
        let start = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 0)
        let again = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 20)
        #expect(again == start)
    }

    @Test func oneSeatPerPeerInsideASingleAnnounce() {
        let peers = roster(count: 13)
        for index in UInt64(0)..<13 {
            let selected = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: index)
            #expect(Set(selected).count == selected.count)
            #expect(selected.count == PeerIDRotation.tagSlots)
        }
    }

    @Test func everyFavouriteAppearsInsideTheConvergenceWindow() {
        for count in 1...40 {
            let peers = roster(count: count)
            let window = (count + PeerIDRotation.tagSlots - 1) / PeerIDRotation.tagSlots
            for start in 0..<count {
                var seen = Set<Data>()
                for step in 0..<window {
                    let selected = PeerIDRotation.peersForAnnounce(
                        peerIDs: peers,
                        announceIndex: UInt64(start + step)
                    )
                    seen.formUnion(selected)
                }
                #expect(seen.count == count, "count \(count) starting at announce \(start)")
            }
        }
    }

    @Test func aLargeAnnounceIndexDoesNotChangeThePeriod() {
        let peers = roster(count: 15)
        let base = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 3)
        let wrapped = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 3 + 15 * 100)
        #expect(wrapped == base)
    }

    @Test func theMaximumAnnounceIndexStillSelectsEightDistinctPeers() {
        let peers = roster(count: 17)
        let selected = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: UInt64.max)
        #expect(selected.count == PeerIDRotation.tagSlots)
        #expect(Set(selected).count == PeerIDRotation.tagSlots)
        #expect(selected.allSatisfy { peers.contains($0) })
    }

    @Test func reorderingTheRosterChangesTheWindow() {
        let forward = roster(count: 12)
        let reversed = Array(forward.reversed())
        let fromFront = PeerIDRotation.peersForAnnounce(peerIDs: forward, announceIndex: 0)
        let fromBack = PeerIDRotation.peersForAnnounce(peerIDs: reversed, announceIndex: 0)
        #expect(fromFront != fromBack)
        #expect(fromFront == Array(forward.prefix(8)))
        #expect(fromBack == Array(reversed.prefix(8)))
    }

    @Test func selectedPeersAreAcceptedByTheTagBlock() {
        let peers = roster(count: 12)
        let selected = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 2)
        let block = PeerIDRotation.tagBlock(tags: selected, randomBytes: { Data(repeating: 0x5A, count: $0) })
        #expect(block.count == PeerIDRotation.tagSlots * PeerIDRotation.idLength)
        let slots = PeerIDRotation.tags(fromBlock: block)
        #expect(slots?.count == PeerIDRotation.tagSlots)
        for peer in selected {
            #expect(slots?.contains(peer) == true)
        }
    }

    @Test func paddingDoesNotHaveToContainARealPeer() {
        let peers = roster(count: 3)
        let selected = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 0)
        let block = PeerIDRotation.tagBlock(tags: selected, randomBytes: { Data(repeating: 0x11, count: $0) })
        let slots = PeerIDRotation.tags(fromBlock: block) ?? []
        let padding = slots.filter { !selected.contains($0) }
        #expect(padding.count == PeerIDRotation.tagSlots - selected.count)
        #expect(padding.allSatisfy { $0 == Data(repeating: 0x11, count: 8) })
    }

    @Test func nineFavouritesCoverEveryoneInTwoAnnounces() {
        let peers = roster(count: 9)
        let first = Set(PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 0))
        let second = Set(PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 1))
        #expect(first.union(second) == Set(peers))
        #expect(first.count == 8)
        #expect(second.count == 8)
    }

    @Test func shortAndLongIdsAreKeptAsTheCallerSpelledThem() {
        let short = Data([0x01, 0x02])
        let long = Data(repeating: 0xAB, count: 16)
        let selected = PeerIDRotation.peersForAnnounce(peerIDs: [short, long], announceIndex: 7)
        #expect(selected == [short, long])
    }

    @Test func announceTwoAndThreeOfATenPeerRoster() {
        let peers = roster(count: 10)
        // start = (2 * 8) % 10 = 6
        let second = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 2)
        #expect(second == Array(peers[6..<10]) + Array(peers[0..<4]))
        // start = (3 * 8) % 10 = 4
        let third = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 3)
        #expect(third == Array(peers[4..<10]) + Array(peers[0..<2]))
    }

    @Test func overAFullPeriodEachPeerIsCarriedAboutEquallyOften() {
        let count = 20
        let peers = roster(count: count)
        var hits = [Data: Int](uniqueKeysWithValues: peers.map { ($0, 0) })
        for index in 0..<count {
            for peer in PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: UInt64(index)) {
                hits[peer, default: 0] += 1
            }
        }
        let values = hits.values
        let low = values.min() ?? 0
        let high = values.max() ?? 0
        #expect(low >= 1)
        #expect(high - low <= 1)
    }

    @Test func removingAFavouriteDoesNotResurrectADroppedId() {
        let peers = roster(count: 12)
        let withoutLast = Array(peers.dropLast())
        let full = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 0)
        let trimmed = PeerIDRotation.peersForAnnounce(peerIDs: withoutLast, announceIndex: 0)
        #expect(full.contains(peers[11]) == false || full.count == 8)
        #expect(trimmed.allSatisfy { $0 != peers[11] })
        #expect(trimmed.count == PeerIDRotation.tagSlots)
    }

    @Test func everySelectedWindowFitsInTheShuffledTagBlock() {
        let peers = roster(count: 18)
        for index in UInt64(0)..<18 {
            let selected = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: index)
            let block = PeerIDRotation.tagBlock(tags: selected) { count in
                Data(repeating: UInt8(index + 1), count: count)
            }
            #expect(block.count == 64)
            let slots = PeerIDRotation.tags(fromBlock: block) ?? []
            #expect(slots.count == PeerIDRotation.tagSlots)
            for peer in selected {
                #expect(slots.contains(peer))
            }
        }
    }

    @Test func spelledWindowsMatchTheStrideForRostersJustAboveEight() {
        let spelled: [Int: [[Int]]] = [
            9: [[0, 1, 2, 3, 4, 5, 6, 7], [8, 0, 1, 2, 3, 4, 5, 6], [7, 8, 0, 1, 2, 3, 4, 5], [6, 7, 8, 0, 1, 2, 3, 4]],
            10: [[0, 1, 2, 3, 4, 5, 6, 7], [8, 9, 0, 1, 2, 3, 4, 5], [6, 7, 8, 9, 0, 1, 2, 3], [4, 5, 6, 7, 8, 9, 0, 1]],
            11: [[0, 1, 2, 3, 4, 5, 6, 7], [8, 9, 10, 0, 1, 2, 3, 4], [5, 6, 7, 8, 9, 10, 0, 1], [2, 3, 4, 5, 6, 7, 8, 9]],
            12: [[0, 1, 2, 3, 4, 5, 6, 7], [8, 9, 10, 11, 0, 1, 2, 3], [4, 5, 6, 7, 8, 9, 10, 11], [0, 1, 2, 3, 4, 5, 6, 7]],
            13: [[0, 1, 2, 3, 4, 5, 6, 7], [8, 9, 10, 11, 12, 0, 1, 2], [3, 4, 5, 6, 7, 8, 9, 10], [11, 12, 0, 1, 2, 3, 4, 5]],
            14: [[0, 1, 2, 3, 4, 5, 6, 7], [8, 9, 10, 11, 12, 13, 0, 1], [2, 3, 4, 5, 6, 7, 8, 9], [10, 11, 12, 13, 0, 1, 2, 3]],
            15: [[0, 1, 2, 3, 4, 5, 6, 7], [8, 9, 10, 11, 12, 13, 14, 0], [1, 2, 3, 4, 5, 6, 7, 8], [9, 10, 11, 12, 13, 14, 0, 1]],
            16: [[0, 1, 2, 3, 4, 5, 6, 7], [8, 9, 10, 11, 12, 13, 14, 15], [0, 1, 2, 3, 4, 5, 6, 7], [8, 9, 10, 11, 12, 13, 14, 15]]
        ]
        for (count, announces) in spelled {
            let peers = roster(count: count)
            for (index, expected) in announces.enumerated() {
                let selected = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: UInt64(index))
                let indexes = selected.map { peers.firstIndex(of: $0) ?? -1 }
                #expect(indexes == expected, "roster \(count) announce \(index)")
            }
        }
    }

    @Test func aPeerMissingFromThisAnnounceIsPresentInTheNextWindow() {
        let peers = roster(count: 10)
        let first = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 0)
        let leftOut = Set(peers).subtracting(first)
        #expect(leftOut.count == 2)
        let second = Set(PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 1))
        #expect(leftOut.isSubset(of: second))
    }

    @Test func eachRosterSizeReturnsToItsFirstWindowAfterOnePeriod() {
        for count in 9...32 {
            let peers = roster(count: count)
            let first = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: 0)
            let period = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: UInt64(count))
            #expect(period == first, "count \(count)")
            let mid = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: UInt64(count / 2))
            #expect(mid.count == PeerIDRotation.tagSlots)
            #expect(Set(mid).isSubset(of: Set(peers)))
        }
    }

    @Test func successiveWindowsShiftByEightSeatsModuloTheRoster() {
        for count in 9...24 {
            let peers = roster(count: count)
            for index in 0..<6 {
                let selected = PeerIDRotation.peersForAnnounce(peerIDs: peers, announceIndex: UInt64(index))
                let start = (index * PeerIDRotation.tagSlots) % count
                var expected: [Data] = []
                for offset in 0..<PeerIDRotation.tagSlots {
                    expected.append(peers[(start + offset) % count])
                }
                #expect(selected == expected, "count \(count) announce \(index)")
            }
        }
    }


}
