import BitFoundation
import Foundation

struct GossipStoredPacket {
    let packet: BitchatPacket
    let hash64: UInt64
}

/// Broadcast packets retained for gossip sync, oldest-first.
///
/// Count and payload-byte caps both apply. A refresh of an id already in the
/// store used to update that id's size and then evict from the head. The
/// refreshed id is often the oldest one, so the write deleted the packet it
/// had just stored and the sync round no longer had it to offer.
struct GossipPacketStore {
    private(set) var packets: [String: GossipStoredPacket] = [:]
    private var order: [String] = []
    private var orderHead: Int = 0
    private(set) var payloadBytes = 0

    private var activeOrderCount: Int { order.count - orderHead }

    /// Evicts oldest-first until both caps hold. `idHex`, the packet just
    /// written, is kept while any other packet can be dropped instead.
    mutating func insert(idHex: String, hash64: UInt64, packet: BitchatPacket, capacity: Int, byteBudget: Int) {
        guard capacity > 0, byteBudget > 0, packet.payload.count <= byteBudget else { return }
        let entry = GossipStoredPacket(packet: packet, hash64: hash64)
        let refreshing = packets[idHex] != nil
        if let existing = packets[idHex] {
            payloadBytes += packet.payload.count - existing.packet.payload.count
            packets[idHex] = entry
        } else {
            packets[idHex] = entry
            order.append(idHex)
            payloadBytes += packet.payload.count
        }
        let overCap = activeOrderCount > capacity || payloadBytes > byteBudget
        guard overCap else { return }
        if refreshing {
            evictOverflow(protecting: idHex, capacity: capacity, byteBudget: byteBudget)
        } else {
            evictOldestUntilWithinCaps(capacity: capacity, byteBudget: byteBudget)
        }
    }

    func freshCount(isFresh: (BitchatPacket) -> Bool) -> Int {
        var count = 0
        for key in order[orderHead...] {
            guard let entry = packets[key], isFresh(entry.packet) else { continue }
            count &+= 1
        }
        return count
    }

    func forEachFreshEntry(isFresh: (BitchatPacket) -> Bool, _ body: (GossipStoredPacket) -> Void) {
        for key in order[orderHead...] {
            guard let entry = packets[key], isFresh(entry.packet) else { continue }
            body(entry)
        }
    }

    func allEntries(isFresh: (BitchatPacket) -> Bool) -> [GossipStoredPacket] {
        var result: [GossipStoredPacket] = []
        result.reserveCapacity(activeOrderCount)
        for key in order[orderHead...] {
            guard let entry = packets[key], isFresh(entry.packet) else { continue }
            result.append(entry)
        }
        return result
    }

    func allPackets(isFresh: (BitchatPacket) -> Bool) -> [BitchatPacket] {
        allEntries(isFresh: isFresh).map(\.packet)
    }

    mutating func remove(where shouldRemove: (BitchatPacket) -> Bool) {
        var nextOrder: [String] = []
        nextOrder.reserveCapacity(activeOrderCount)
        for key in order[orderHead...] {
            guard let entry = packets[key] else { continue }
            if shouldRemove(entry.packet) {
                packets.removeValue(forKey: key)
                payloadBytes -= entry.packet.payload.count
            } else {
                nextOrder.append(key)
            }
        }
        order = nextOrder
        orderHead = 0
    }

    mutating func removeExpired(isFresh: (BitchatPacket) -> Bool) {
        remove { !isFresh($0) }
    }

    /// New ids sit at the tail, so dropping the head is enough and stays
    /// amortized constant time. A refresh that grows past the budget still
    /// uses the protecting scan, because that id may be the oldest one.
    private mutating func evictOldestUntilWithinCaps(capacity: Int, byteBudget: Int) {
        while activeOrderCount > capacity || payloadBytes > byteBudget {
            guard orderHead < order.count else { break }
            let key = order[orderHead]
            orderHead += 1
            if let entry = packets.removeValue(forKey: key) {
                payloadBytes -= entry.packet.payload.count
            }
        }
        if orderHead > 64 && orderHead * 2 > order.count {
            order.removeFirst(orderHead)
            orderHead = 0
        }
    }

    private mutating func evictOverflow(protecting protected: String, capacity: Int, byteBudget: Int) {
        var oldestFirst: [String] = []
        oldestFirst.reserveCapacity(activeOrderCount)
        var seen = Set<String>()
        for key in order[orderHead...] where packets[key] != nil && seen.insert(key).inserted {
            oldestFirst.append(key)
        }

        var drop = Set<String>()
        var liveBytes = payloadBytes
        var liveCount = oldestFirst.count
        var cursor = 0
        while (liveCount > capacity || liveBytes > byteBudget) && cursor < oldestFirst.count {
            let key = oldestFirst[cursor]
            cursor += 1
            if key == protected { continue }
            guard let entry = packets[key] else { continue }
            drop.insert(key)
            liveBytes -= entry.packet.payload.count
            liveCount -= 1
        }

        for key in drop {
            if let entry = packets.removeValue(forKey: key) {
                payloadBytes -= entry.packet.payload.count
            }
        }
        order = oldestFirst.filter { packets[$0] != nil }
        orderHead = 0
    }
}
