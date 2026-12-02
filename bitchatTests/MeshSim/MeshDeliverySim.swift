import BitFoundation
import Foundation

/// A small flooding mesh used to check delivery, hop count, and dedup against
/// the real packet codec.
///
/// Each hop encodes the packet with `BinaryProtocol` and decodes it on the
/// far side, so a frame the codec rejects never enters that node's inbox.
/// Neighbors are visited in sorted order. A node that has already accepted a
/// packet key does not forward it again, which is what collapses the two
/// arms of a diamond into one delivery.
struct MeshDeliverySim {
    struct Hop: Hashable, Sendable {
        var from: String
        var to: String
    }

    struct Delivery: Sendable {
        var node: String
        var packet: BitchatPacket
        var hops: Int
    }

    private(set) var neighbors: [String: [String]] = [:]
    private(set) var inbox: [String: [Delivery]] = [:]
    private var seen: [String: Set<String>] = [:]
    private var blocked: Set<Hop> = []
    private(set) var forwarded = 0
    private(set) var duplicateDrops = 0
    private(set) var ttlDrops = 0
    private(set) var decodeDrops = 0

    init(links: [(String, String)]) {
        for (left, right) in links where left != right {
            neighbors[left, default: []].append(right)
            neighbors[right, default: []].append(left)
        }
        for key in neighbors.keys {
            neighbors[key]?.sort()
        }
    }

    var nodes: [String] {
        neighbors.keys.sorted()
    }

    mutating func block(_ from: String, _ to: String) {
        blocked.insert(Hop(from: from, to: to))
    }

    mutating func unblock(_ from: String, _ to: String) {
        blocked.remove(Hop(from: from, to: to))
    }

    func delivered(to node: String) -> [Delivery] {
        inbox[node] ?? []
    }

    mutating func broadcast(_ packet: BitchatPacket, from origin: String) {
        guard neighbors[origin] != nil else { return }
        flood(packet, startingAt: origin, originated: true)
    }

    /// Injects raw bytes as if they arrived on the link into `node`.
    /// A frame `BinaryProtocol` rejects is counted and not forwarded.
    mutating func inject(_ frame: Data, at node: String) {
        guard neighbors[node] != nil else { return }
        guard let packet = BinaryProtocol.decode(frame) else {
            decodeDrops += 1
            return
        }
        flood(packet, startingAt: node, originated: false)
    }

    private struct Visit {
        var packet: BitchatPacket
        var node: String
        var hops: Int
        var previous: String?
    }

    /// Breadth-first so the recorded hop count is the shortest path that
    /// still has TTL left. A later arrival of the same packet is a duplicate
    /// and is not forwarded.
    private mutating func flood(_ packet: BitchatPacket, startingAt origin: String, originated: Bool) {
        var queue: [Visit] = [Visit(packet: packet, node: origin, hops: 0, previous: nil)]
        var head = 0
        while head < queue.count {
            let visit = queue[head]
            head += 1
            let identity = Self.identity(of: visit.packet)
            if seen[visit.node, default: []].contains(identity) {
                duplicateDrops += 1
                continue
            }
            seen[visit.node, default: []].insert(identity)
            inbox[visit.node, default: []].append(
                Delivery(node: visit.node, packet: visit.packet, hops: visit.hops)
            )
            // Origin keeps the TTL it sent. A received frame stops at TTL <= 1,
            // matching RelayController, and otherwise goes out one lower.
            let originatedHere = originated && visit.hops == 0
            let canForward = originatedHere ? visit.packet.ttl > 0 : visit.packet.ttl > 1
            guard canForward else {
                ttlDrops += 1
                continue
            }
            var relayed = visit.packet
            if !originatedHere {
                relayed.ttl = visit.packet.ttl - 1
            }
            guard let frame = relayed.toBinaryData(padding: false),
                  let decoded = BinaryProtocol.decode(frame) else {
                decodeDrops += 1
                continue
            }
            for neighbor in neighbors[visit.node] ?? [] where neighbor != visit.previous {
                if blocked.contains(Hop(from: visit.node, to: neighbor)) { continue }
                if seen[neighbor, default: []].contains(identity) { continue }
                forwarded += 1
                queue.append(Visit(packet: decoded, node: neighbor, hops: visit.hops + 1, previous: visit.node))
            }
        }
    }

    static func identity(of packet: BitchatPacket) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in packet.payload {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        for byte in packet.senderID {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        hash = (hash ^ UInt64(packet.timestamp)) &* 1_099_511_628_211
        hash = (hash ^ UInt64(packet.type)) &* 1_099_511_628_211
        return String(hash, radix: 16)
    }

    static func packet(
        from sender: UInt8,
        ttl: UInt8,
        payload: Data,
        timestamp: UInt64 = 1,
        type: UInt8 = MessageType.message.rawValue,
        recipient: Data? = nil,
        version: UInt8 = 1,
        route: [Data]? = nil,
        signature: Data? = nil,
        isRSR: Bool = false
    ) -> BitchatPacket {
        BitchatPacket(
            type: type,
            senderID: Data(repeating: sender, count: 8),
            recipientID: recipient,
            timestamp: timestamp,
            payload: payload,
            signature: signature,
            ttl: ttl,
            version: version,
            route: route,
            isRSR: isRSR
        )
    }

    static func line(length: Int, prefix: String = "n") -> [(String, String)] {
        guard length >= 2 else { return [] }
        return (0..<(length - 1)).map { index in
            ("\(prefix)\(index)", "\(prefix)\(index + 1)")
        }
    }

    static func ring(length: Int, prefix: String = "r") -> [(String, String)] {
        guard length >= 3 else { return [] }
        var links = line(length: length, prefix: prefix)
        links.append(("\(prefix)0", "\(prefix)\(length - 1)"))
        return links
    }

    static func grid(width: Int, height: Int) -> [(String, String)] {
        func name(_ x: Int, _ y: Int) -> String { "g\(x)x\(y)" }
        var links: [(String, String)] = []
        for y in 0..<height {
            for x in 0..<width {
                if x + 1 < width { links.append((name(x, y), name(x + 1, y))) }
                if y + 1 < height { links.append((name(x, y), name(x, y + 1))) }
            }
        }
        return links
    }
}
