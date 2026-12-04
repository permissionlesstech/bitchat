import Foundation

/// Bounded pubkey-hex to geohash map. A full map evicts the oldest pubkey
/// from a head index instead of shifting the insertion list.
struct DerivedGeohashIdentityCache {
    private let capacity: Int
    private var geohashByPubkey: [String: String] = [:]
    private var order: [String] = []
    private var head = 0

    init(capacity: Int = 128) {
        self.capacity = max(1, capacity)
    }

    var count: Int { geohashByPubkey.count }

    mutating func removeAll() {
        geohashByPubkey.removeAll()
        order.removeAll()
        head = 0
    }

    mutating func record(pubkeyHex: String, geohash: String) {
        let pubkey = pubkeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let geohash = geohash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !pubkey.isEmpty, !geohash.isEmpty else { return }
        if geohashByPubkey[pubkey] == nil {
            order.append(pubkey)
            while order.count &- head > capacity, head < order.count {
                let evicted = order[head]
                head += 1
                geohashByPubkey.removeValue(forKey: evicted)
            }
            if head >= 32, head &* 2 >= order.count {
                order.removeFirst(head)
                head = 0
            }
        }
        geohashByPubkey[pubkey] = geohash
    }

    func geohash(forPubkeyHex pubkeyHex: String) -> String? {
        geohashByPubkey[pubkeyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }
}
