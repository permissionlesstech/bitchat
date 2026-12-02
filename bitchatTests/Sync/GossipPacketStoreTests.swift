import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct GossipPacketStoreTests {
    private func packet(bytes: Int, marker: UInt8) -> BitchatPacket {
        BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(repeating: marker, count: 8),
            recipientID: nil,
            timestamp: UInt64(marker),
            payload: Data(repeating: marker, count: bytes),
            signature: nil,
            ttl: 3
        )
    }

    private func ids(_ store: GossipPacketStore) -> [String] {
        store.allPackets { _ in true }.map { String($0.payload.first ?? 0) }
    }

    @Test func aPacketLargerThanTheBudgetIsRefused() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 50, marker: 1), capacity: 4, byteBudget: 40)
        #expect(store.packets.isEmpty)
        #expect(store.payloadBytes == 0)
    }

    @Test func aZeroCapacityStoreKeepsNothing() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 4, marker: 1), capacity: 0, byteBudget: 100)
        #expect(store.packets.isEmpty)
    }

    @Test func countCapDropsTheOldest() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 4, marker: 1), capacity: 2, byteBudget: 100)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 4, marker: 2), capacity: 2, byteBudget: 100)
        store.insert(idHex: "c", hash64: 3, packet: packet(bytes: 4, marker: 3), capacity: 2, byteBudget: 100)
        #expect(store.packets["a"] == nil)
        #expect(store.packets["b"] != nil)
        #expect(store.packets["c"] != nil)
        #expect(store.payloadBytes == 8)
    }

    @Test func byteBudgetDropsOldestUntilItFits() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 30, marker: 1), capacity: 10, byteBudget: 50)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 20, marker: 2), capacity: 10, byteBudget: 50)
        store.insert(idHex: "c", hash64: 3, packet: packet(bytes: 40, marker: 3), capacity: 10, byteBudget: 50)
        #expect(store.packets["a"] == nil)
        #expect(store.packets["b"] == nil)
        #expect(store.packets["c"] != nil)
        #expect(store.payloadBytes == 40)
    }

    @Test func refreshingTheOldestPacketDoesNotDeleteIt() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 40, marker: 1), capacity: 2, byteBudget: 100)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 40, marker: 2), capacity: 2, byteBudget: 100)
        store.insert(idHex: "a", hash64: 3, packet: packet(bytes: 70, marker: 9), capacity: 2, byteBudget: 100)

        #expect(store.packets["a"] != nil)
        #expect(store.packets["b"] == nil)
        #expect(store.packets["a"]?.packet.payload.first == 9)
        #expect(store.payloadBytes == 70)
        #expect(ids(store) == ["9"])
    }

    @Test func aSameSizeRefreshLeavesTheOtherPackets() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 10, marker: 1), capacity: 2, byteBudget: 100)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 10, marker: 2), capacity: 2, byteBudget: 100)
        store.insert(idHex: "a", hash64: 3, packet: packet(bytes: 10, marker: 7), capacity: 2, byteBudget: 100)
        #expect(store.packets.count == 2)
        #expect(store.packets["a"]?.packet.payload.first == 7)
        #expect(store.payloadBytes == 20)
    }

    @Test func shrinkingARefreshFreesBudgetForWhatIsAlreadyThere() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 80, marker: 1), capacity: 4, byteBudget: 100)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 10, marker: 2), capacity: 4, byteBudget: 100)
        store.insert(idHex: "a", hash64: 3, packet: packet(bytes: 20, marker: 5), capacity: 4, byteBudget: 100)
        #expect(store.packets.count == 2)
        #expect(store.payloadBytes == 30)
    }

    @Test func afterARefreshTheOldIdIsStillTheFirstToGo() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 10, marker: 1), capacity: 2, byteBudget: 1_000)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 10, marker: 2), capacity: 2, byteBudget: 1_000)
        store.insert(idHex: "a", hash64: 3, packet: packet(bytes: 10, marker: 1), capacity: 2, byteBudget: 1_000)
        store.insert(idHex: "c", hash64: 4, packet: packet(bytes: 10, marker: 3), capacity: 2, byteBudget: 1_000)
        #expect(store.packets["a"] == nil)
        #expect(store.packets["b"] != nil)
        #expect(store.packets["c"] != nil)
    }

    @Test func aNewPacketStillEvictsTheOldestWhenTheCountIsFull() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 8, marker: 1), capacity: 2, byteBudget: 1_000)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 8, marker: 2), capacity: 2, byteBudget: 1_000)
        store.insert(idHex: "c", hash64: 3, packet: packet(bytes: 8, marker: 3), capacity: 2, byteBudget: 1_000)
        #expect(Array(store.packets.keys).sorted() == ["b", "c"])
    }

    @Test func manyInsertsStayInsideBothCaps() {
        var store = GossipPacketStore()
        for index in 0..<30 {
            let marker = UInt8(index + 1)
            store.insert(
                idHex: "id-\(index)",
                hash64: UInt64(index),
                packet: packet(bytes: 25, marker: marker),
                capacity: 4,
                byteBudget: 80
            )
        }
        #expect(store.packets.count <= 4)
        #expect(store.payloadBytes <= 80)
        #expect(store.payloadBytes == store.packets.values.reduce(0) { $0 + $1.packet.payload.count })
    }

    @Test func removeDropsMatchingPacketsAndFixesTheByteSum() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 10, marker: 1), capacity: 4, byteBudget: 100)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 15, marker: 2), capacity: 4, byteBudget: 100)
        store.insert(idHex: "c", hash64: 3, packet: packet(bytes: 12, marker: 3), capacity: 4, byteBudget: 100)
        store.remove { $0.payload.first == 2 }
        #expect(store.packets["b"] == nil)
        #expect(store.payloadBytes == 22)
        #expect(store.allPackets { _ in true }.count == 2)
    }

    @Test func removeExpiredKeepsOnlyTheFreshPredicate() {
        var store = GossipPacketStore()
        store.insert(idHex: "old", hash64: 1, packet: packet(bytes: 6, marker: 1), capacity: 4, byteBudget: 100)
        store.insert(idHex: "new", hash64: 2, packet: packet(bytes: 6, marker: 2), capacity: 4, byteBudget: 100)
        store.removeExpired { $0.payload.first == 2 }
        #expect(store.packets.count == 1)
        #expect(store.packets["new"] != nil)
        #expect(store.payloadBytes == 6)
    }

    @Test func freshCountSkipsPacketsThePredicateRejects() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 4, marker: 1), capacity: 4, byteBudget: 100)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 4, marker: 2), capacity: 4, byteBudget: 100)
        let fresh = store.freshCount { $0.payload.first == 2 }
        #expect(fresh == 1)
    }

    @Test func forEachFreshEntryWalksOldestFirst() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 4, marker: 1), capacity: 4, byteBudget: 100)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 4, marker: 2), capacity: 4, byteBudget: 100)
        store.insert(idHex: "c", hash64: 3, packet: packet(bytes: 4, marker: 3), capacity: 4, byteBudget: 100)
        var seen: [UInt8] = []
        store.forEachFreshEntry(isFresh: { _ in true }) { entry in
            seen.append(entry.packet.payload.first ?? 0)
        }
        #expect(seen == [1, 2, 3])
    }

    @Test func aRefreshThatForcesTwoEvictionsKeepsTheRefreshedId() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 20, marker: 1), capacity: 4, byteBudget: 50)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 15, marker: 2), capacity: 4, byteBudget: 50)
        store.insert(idHex: "c", hash64: 3, packet: packet(bytes: 10, marker: 3), capacity: 4, byteBudget: 50)
        store.insert(idHex: "a", hash64: 4, packet: packet(bytes: 45, marker: 8), capacity: 4, byteBudget: 50)
        #expect(store.packets.count == 1)
        #expect(store.packets["a"]?.packet.payload.first == 8)
        #expect(store.payloadBytes == 45)
    }

    @Test func hashIsReplacedOnRefresh() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 11, packet: packet(bytes: 4, marker: 1), capacity: 2, byteBudget: 100)
        store.insert(idHex: "a", hash64: 22, packet: packet(bytes: 4, marker: 1), capacity: 2, byteBudget: 100)
        #expect(store.packets["a"]?.hash64 == 22)
        #expect(store.packets.count == 1)
    }

    @Test func removingEverythingZeroesTheByteSum() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 9, marker: 1), capacity: 4, byteBudget: 100)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 8, marker: 2), capacity: 4, byteBudget: 100)
        store.remove { _ in true }
        #expect(store.packets.isEmpty)
        #expect(store.payloadBytes == 0)
        #expect(store.allPackets { _ in true }.isEmpty)
    }

    @Test func byteSumMatchesRetainedPayloadsAcrossMixedEdits() {
        var store = GossipPacketStore()
        let budget = 200
        let capacity = 6
        for step in 0..<40 {
            let marker = UInt8((step % 17) + 1)
            let id = "id-\(step % 9)"
            let bytes = 8 + (step * 3) % 28
            store.insert(
                idHex: id,
                hash64: UInt64(step),
                packet: packet(bytes: bytes, marker: marker),
                capacity: capacity,
                byteBudget: budget
            )
            if step % 5 == 4 {
                store.remove { $0.payload.first == marker }
            }
            let summed = store.packets.values.reduce(0) { $0 + $1.packet.payload.count }
            #expect(store.payloadBytes == summed)
            #expect(store.payloadBytes <= budget)
            #expect(store.packets.count <= capacity)
        }
    }

    @Test func removeThenInsertUsesTheFreedSlot() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 30, marker: 1), capacity: 2, byteBudget: 50)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 20, marker: 2), capacity: 2, byteBudget: 50)
        store.remove { $0.payload.first == 1 }
        store.insert(idHex: "c", hash64: 3, packet: packet(bytes: 20, marker: 3), capacity: 2, byteBudget: 50)
        #expect(store.packets["a"] == nil)
        #expect(store.packets["b"] != nil)
        #expect(store.packets["c"] != nil)
        #expect(store.payloadBytes == 40)
    }

    @Test func theNewestOfThreeSurvivesWhenTheOldestGrows() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 10, marker: 1), capacity: 3, byteBudget: 40)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 10, marker: 2), capacity: 3, byteBudget: 40)
        store.insert(idHex: "c", hash64: 3, packet: packet(bytes: 10, marker: 3), capacity: 3, byteBudget: 40)
        store.insert(idHex: "a", hash64: 4, packet: packet(bytes: 30, marker: 6), capacity: 3, byteBudget: 40)
        #expect(store.packets["a"]?.packet.payload.first == 6)
        #expect(store.packets["b"] == nil)
        #expect(store.packets["c"] != nil)
        #expect(store.payloadBytes == 40)
    }

    @Test func capacityOneKeepsOnlyTheLatestNewId() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 12, marker: 1), capacity: 1, byteBudget: 40)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 12, marker: 2), capacity: 1, byteBudget: 40)
        #expect(store.packets.count == 1)
        #expect(store.packets["b"] != nil)
        #expect(store.payloadBytes == 12)
    }

    @Test func capacityOneRefreshReplacesBytesInPlace() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 10, marker: 1), capacity: 1, byteBudget: 40)
        store.insert(idHex: "a", hash64: 2, packet: packet(bytes: 25, marker: 4), capacity: 1, byteBudget: 40)
        #expect(store.packets.count == 1)
        #expect(store.packets["a"]?.packet.payload.count == 25)
        #expect(store.packets["a"]?.hash64 == 2)
        #expect(store.payloadBytes == 25)
    }

    @Test func freshEntriesAfterAByteEvictionStayOldestFirst() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 20, marker: 1), capacity: 5, byteBudget: 45)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 15, marker: 2), capacity: 5, byteBudget: 45)
        store.insert(idHex: "c", hash64: 3, packet: packet(bytes: 10, marker: 3), capacity: 5, byteBudget: 45)
        store.insert(idHex: "d", hash64: 4, packet: packet(bytes: 30, marker: 4), capacity: 5, byteBudget: 45)
        var seen: [UInt8] = []
        store.forEachFreshEntry(isFresh: { _ in true }) { entry in
            seen.append(entry.packet.payload.first ?? 0)
        }
        #expect(seen == [3, 4])
        #expect(store.payloadBytes == 40)
    }

    @Test func removingAMiddlePacketDoesNotCorruptTheByteSum() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 11, marker: 1), capacity: 5, byteBudget: 200)
        store.insert(idHex: "b", hash64: 2, packet: packet(bytes: 13, marker: 2), capacity: 5, byteBudget: 200)
        store.insert(idHex: "c", hash64: 3, packet: packet(bytes: 17, marker: 3), capacity: 5, byteBudget: 200)
        store.remove { $0.payload.first == 2 }
        let summed = store.packets.values.reduce(0) { $0 + $1.packet.payload.count }
        #expect(summed == 28)
        #expect(store.payloadBytes == summed)
        var seen: [UInt8] = []
        store.forEachFreshEntry(isFresh: { _ in true }) { entry in
            seen.append(entry.packet.payload.first ?? 0)
        }
        #expect(seen == [1, 3])
    }

    @Test func repeatedRefreshOfTheSameIdNeverDuplicatesIt() {
        var store = GossipPacketStore()
        for round in 1...12 {
            store.insert(
                idHex: "only",
                hash64: UInt64(round),
                packet: packet(bytes: 5 + round, marker: UInt8(round)),
                capacity: 3,
                byteBudget: 80
            )
            #expect(store.packets.count == 1)
            #expect(store.payloadBytes == 5 + round)
        }
        #expect(store.packets["only"]?.hash64 == 12)
    }

    @Test func aRejectedOversizePacketDoesNotDisturbWhatIsStored() {
        var store = GossipPacketStore()
        store.insert(idHex: "a", hash64: 1, packet: packet(bytes: 10, marker: 1), capacity: 2, byteBudget: 30)
        store.insert(idHex: "too-big", hash64: 2, packet: packet(bytes: 40, marker: 9), capacity: 2, byteBudget: 30)
        #expect(store.packets.count == 1)
        #expect(store.payloadBytes == 10)
    }
}
