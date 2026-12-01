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
        if let existing = packets[idHex] {
            payloadBytes += packet.payload.count - existing.packet.payload.count
            packets[idHex] = entry
        } else {
            packets[idHex] = entry
            order.append(idHex)
            payloadBytes += packet.payload.count
        }
        evictOverflow(protecting: idHex, capacity: capacity, byteBudget: byteBudget)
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
