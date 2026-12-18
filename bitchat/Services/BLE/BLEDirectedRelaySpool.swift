import BitFoundation
import Foundation

struct BLEDirectedRelaySpoolEntry {
    let recipient: PeerID
    let packet: BitchatPacket
    let enqueuedAt: ContinuousClock.Instant
    let ingressPeerID: PeerID?

    init(
        recipient: PeerID,
        packet: BitchatPacket,
        enqueuedAt: ContinuousClock.Instant = ContinuousClock.now,
        ingressPeerID: PeerID? = nil
    ) {
        self.recipient = recipient
        self.packet = packet
        self.enqueuedAt = enqueuedAt
        self.ingressPeerID = ingressPeerID
    }
}

/// Directed packets held at a relay while no onward link exists.
///
/// Bounded by count and by total payload bytes, evicting oldest-first: a
/// spooled noiseEncrypted packet keeps the framed-file decompression cap, so
/// a ~1 KB compressed frame can decode to ~1 MB, and a window-only bound let
/// a stream of such frames pin gigabytes before the first entry expired.
///
/// Times come from `ContinuousClock`, not the wall clock: `enqueuedAt` is when
/// this process spooled the packet. A forward wall-clock step (NTP, a manual
/// change) can then not expire every spooled packet at once, and a backward
/// step can not hold packets past the window.
struct BLEDirectedRelaySpool {
    private struct Key: Hashable {
        let recipient: PeerID
        // periphery:ignore - read only via the synthesized Hashable
        // conformance (dictionary-key identity), which the indexer
        // cannot attribute.
        let messageID: String
    }

    private struct StoredPacket {
        let packet: BitchatPacket
        let enqueuedAt: ContinuousClock.Instant
        let ingressPeerID: PeerID?
    }

    private let capacity: Int
    private let byteBudget: Int
    private var packets: [Key: StoredPacket] = [:]
    /// Enqueue order, oldest first: the eviction order, and the drain order.
    private var order: [Key] = []
    private var orderHead: Int = 0
    /// Sum of spooled payload sizes, maintained on every insert/remove.
    private var payloadBytes = 0

    private var activeOrderCount: Int { order.count &- orderHead }

    init(
        capacity: Int = TransportConfig.bleDirectedSpoolCapacity,
        byteBudget: Int = TransportConfig.bleDirectedSpoolByteBudget
    ) {
        self.capacity = capacity
        self.byteBudget = byteBudget
    }

    var isEmpty: Bool {
        packets.isEmpty
    }

    var count: Int {
        packets.count
    }

    /// Spools `packet` unless it is already spooled for `recipient` or is
    /// larger than the whole byte budget, then evicts oldest-first until
    /// both the count and the byte budget hold.
    @discardableResult
    mutating func enqueue(
        packet: BitchatPacket,
        recipient: PeerID,
        messageID: String,
        enqueuedAt: ContinuousClock.Instant,
        ingressPeerID: PeerID? = nil
    ) -> Bool {
        let key = Key(recipient: recipient, messageID: messageID)
        let packetBytes = packet.retainedPayloadBytes
        guard packets[key] == nil, packetBytes <= byteBudget else {
            return false
        }

        packets[key] = StoredPacket(packet: packet, enqueuedAt: enqueuedAt, ingressPeerID: ingressPeerID)
        order.append(key)
        payloadBytes += packetBytes
        while activeOrderCount > capacity || payloadBytes > byteBudget {
            let victim = order[orderHead]
            orderHead &+= 1
            if let evicted = packets.removeValue(forKey: victim) {
                payloadBytes -= evicted.packet.retainedPayloadBytes
            }
        }
        if orderHead == order.count {
            order.removeAll(keepingCapacity: true)
            orderHead = 0
        } else if orderHead >= 32 && orderHead &* 2 >= order.count {
            order.removeFirst(orderHead)
            orderHead = 0
        }
        return true
    }

    mutating func drainUnexpired(now: ContinuousClock.Instant, window: TimeInterval) -> [BLEDirectedRelaySpoolEntry] {
        let window = Duration.seconds(window)
        var entries: [BLEDirectedRelaySpoolEntry] = []
        entries.reserveCapacity(activeOrderCount)

        for key in order[orderHead...] {
            guard let stored = packets[key],
                  stored.enqueuedAt.duration(to: now) <= window else { continue }
            entries.append(BLEDirectedRelaySpoolEntry(
                recipient: key.recipient,
                packet: stored.packet,
                enqueuedAt: stored.enqueuedAt,
                ingressPeerID: stored.ingressPeerID
            ))
        }

        removeAll()
        return entries
    }

    mutating func pruneExpired(now: ContinuousClock.Instant, window: TimeInterval) {
        guard !packets.isEmpty else { return }
        let window = Duration.seconds(window)

        var freshOrder: [Key] = []
        freshOrder.reserveCapacity(activeOrderCount)
        for key in order[orderHead...] {
            guard let stored = packets[key] else { continue }
            if stored.enqueuedAt.duration(to: now) <= window {
                freshOrder.append(key)
            } else {
                packets.removeValue(forKey: key)
                payloadBytes -= stored.packet.retainedPayloadBytes
            }
        }
        order = freshOrder
        orderHead = 0
    }

    mutating func removeAll() {
        packets.removeAll()
        order.removeAll()
        orderHead = 0
        payloadBytes = 0
    }
}
