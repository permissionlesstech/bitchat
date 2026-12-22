import Foundation
import Observation

@Observable
@MainActor
final class LocationPresenceStore {
    private(set) var currentGeohash: String?
    /// Monotonic revision counters avoid copying the full `geoNicknames`
    /// dictionary or `teleportedGeo` set on every participant arrival while
    /// keeping per-property `@Observable` tracking isolated.
    private(set) var geoNicknamesRevision: UInt64 = 0
    private(set) var teleportedGeoRevision: UInt64 = 0

    @ObservationIgnored private var geoNicknamesStorage: [String: String] = [:]
    @ObservationIgnored private var teleportedGeoStorage: Set<String> = []

    var geoNicknames: [String: String] {
        _ = geoNicknamesRevision
        return geoNicknamesStorage
    }

    var teleportedGeo: Set<String> {
        _ = teleportedGeoRevision
        return teleportedGeoStorage
    }

    /// Incremental normalized-nickname lookup indexes maintained in O(1) per
    /// insert/evict so `@mention` parsing never rescans all geohash participants.
    @ObservationIgnored private var normalizedNicknameByPubkey: [String: String] = [:]
    @ObservationIgnored private var normalizedBaseNameCounts: [String: Int] = [:]
    @ObservationIgnored private var normalizedSuffixedCounts: [String: Int] = [:]

    @ObservationIgnored private let teleportedGeoCapacity: Int
    @ObservationIgnored private var teleportedGeoOrder: [String] = []
    @ObservationIgnored private var teleportedGeoOrderHead = 0
    @ObservationIgnored private let geoNicknameCapacity: Int
    @ObservationIgnored private var geoNicknameOrder: [String] = []
    @ObservationIgnored private var geoNicknameOrderHead = 0

    init(
        teleportedGeoCapacity: Int = TransportConfig.geoTeleportedParticipantsCap,
        geoNicknameCapacity: Int = TransportConfig.geoNicknameParticipantsCap
    ) {
        self.teleportedGeoCapacity = max(0, teleportedGeoCapacity)
        self.geoNicknameCapacity = max(0, geoNicknameCapacity)
    }

    func containsNormalizedGeoNickname(_ normalizedLower: String) -> Bool {
        normalizedBaseNameCounts[normalizedLower] != nil
    }

    func containsNormalizedGeoMentionToken(_ normalizedTokenLower: String) -> Bool {
        normalizedSuffixedCounts[normalizedTokenLower] != nil
    }

    func setCurrentGeohash(_ geohash: String?) {
        let normalized = geohash?.lowercased()
        guard currentGeohash != normalized else { return }
        // Presence markers are scoped to the active geohash channel.
        clearTeleportedGeo()
        clearGeoNicknames()
        currentGeohash = normalized
    }

    /// Returns whether the stored nickname changed. Chat events repeat the
    /// sender's nickname every time; rewriting an unchanged value would
    /// republish the whole table.
    @discardableResult
    func setNickname(_ nickname: String, for pubkeyHex: String) -> Bool {
        guard geoNicknameCapacity > 0 else {
            clearGeoNicknames()
            return false
        }

        let nickname = nickname.normalizedNickname
        let key = pubkeyHex.lowercased()
        if let existing = geoNicknamesStorage[key] {
            guard existing != nickname else { return false }
            removeFromMentionIndex(pubkey: key)
            geoNicknamesStorage[key] = nickname
            addToMentionIndex(pubkey: key, nickname: nickname)
            geoNicknamesRevision &+= 1
            return true
        }

        while geoNicknamesStorage.count >= geoNicknameCapacity,
              geoNicknameOrderHead < geoNicknameOrder.count {
            let oldest = geoNicknameOrder[geoNicknameOrderHead]
            geoNicknameOrderHead += 1
            if geoNicknamesStorage.removeValue(forKey: oldest) != nil {
                removeFromMentionIndex(pubkey: oldest)
            }
        }
        geoNicknamesStorage[key] = nickname
        addToMentionIndex(pubkey: key, nickname: nickname)
        geoNicknameOrder.append(key)
        compactGeoNicknameOrderIfNeeded()
        geoNicknamesRevision &+= 1
        return true
    }

    func replaceGeoNicknames(_ nicknames: [String: String]) {
        guard geoNicknameCapacity > 0 else {
            clearGeoNicknames()
            return
        }

        var seen: Set<String> = []
        var ordered: [String] = []
        var normalized: [String: String] = [:]
        ordered.reserveCapacity(min(nicknames.count, geoNicknameCapacity))
        normalized.reserveCapacity(min(nicknames.count, geoNicknameCapacity))
        for (key, value) in nicknames {
            let lower = key.lowercased()
            guard seen.insert(lower).inserted else { continue }
            ordered.append(lower)
            normalized[lower] = value.normalizedNickname
        }
        if ordered.count > geoNicknameCapacity {
            let kept = Array(ordered.suffix(geoNicknameCapacity))
            ordered = kept
            normalized = Dictionary(uniqueKeysWithValues: kept.compactMap { key in
                normalized[key].map { (key, $0) }
            })
        }
        geoNicknameOrder = ordered
        geoNicknameOrderHead = 0
        geoNicknamesStorage = normalized
        rebuildMentionIndex()
        geoNicknamesRevision &+= 1
    }

    func clearGeoNicknames() {
        let hadEntries = !geoNicknamesStorage.isEmpty
        if hadEntries {
            geoNicknamesStorage.removeAll()
            normalizedNicknameByPubkey.removeAll()
            normalizedBaseNameCounts.removeAll()
            normalizedSuffixedCounts.removeAll()
        }
        geoNicknameOrder.removeAll()
        geoNicknameOrderHead = 0
        if hadEntries {
            geoNicknamesRevision &+= 1
        }
    }

    func markTeleported(_ pubkeyHex: String) {
        guard teleportedGeoCapacity > 0 else {
            clearTeleportedGeo()
            return
        }

        let key = pubkeyHex.lowercased()
        guard !teleportedGeoStorage.contains(key) else { return }

        while teleportedGeoStorage.count >= teleportedGeoCapacity,
              teleportedGeoOrderHead < teleportedGeoOrder.count {
            let oldest = teleportedGeoOrder[teleportedGeoOrderHead]
            teleportedGeoOrderHead += 1
            teleportedGeoStorage.remove(oldest)
        }
        teleportedGeoStorage.insert(key)
        teleportedGeoOrder.append(key)
        compactTeleportedOrderIfNeeded()
        teleportedGeoRevision &+= 1
    }

    func clearTeleported(_ pubkeyHex: String) {
        let key = pubkeyHex.lowercased()
        guard teleportedGeoStorage.remove(key) != nil else { return }
        // Drop the order entry now. A stale entry would evict this key as the
        // oldest right after it is marked again, and repeated mark and clear
        // would grow the array.
        if let index = teleportedGeoOrder[teleportedGeoOrderHead...].firstIndex(of: key) {
            teleportedGeoOrder.remove(at: index)
        }
        teleportedGeoRevision &+= 1
    }

    func replaceTeleportedGeo(_ pubkeys: Set<String>) {
        guard teleportedGeoCapacity > 0 else {
            clearTeleportedGeo()
            return
        }

        var seen: Set<String> = []
        var ordered: [String] = []
        for key in pubkeys.map({ $0.lowercased() }) where !seen.contains(key) {
            seen.insert(key)
            ordered.append(key)
        }
        if ordered.count > teleportedGeoCapacity {
            ordered = Array(ordered.suffix(teleportedGeoCapacity))
        }
        teleportedGeoOrder = ordered
        teleportedGeoOrderHead = 0
        teleportedGeoStorage = Set(ordered)
        teleportedGeoRevision &+= 1
    }

    /// Prunes only when someone actually left: every assignment republishes
    /// `teleportedGeoRevision`, and its subscribers rebuild the people list.
    func retainTeleportedGeo(keeping pubkeys: Set<String>) {
        let allowed = Set(pubkeys.map { $0.lowercased() })
        guard !teleportedGeoStorage.isSubset(of: allowed) else { return }
        teleportedGeoStorage.formIntersection(allowed)
        teleportedGeoOrder = teleportedGeoOrder[teleportedGeoOrderHead...].filter { teleportedGeoStorage.contains($0) }
        teleportedGeoOrderHead = 0
        teleportedGeoRevision &+= 1
    }

    func clearTeleportedGeo() {
        let hadEntries = !teleportedGeoStorage.isEmpty
        if hadEntries {
            teleportedGeoStorage.removeAll()
        }
        teleportedGeoOrder.removeAll()
        teleportedGeoOrderHead = 0
        if hadEntries {
            teleportedGeoRevision &+= 1
        }
    }

    func reset() {
        if currentGeohash != nil {
            currentGeohash = nil
        }
        clearGeoNicknames()
        clearTeleportedGeo()
    }

    private func addToMentionIndex(pubkey: String, nickname: String) {
        let normalizedLower = nickname.lowercased()
        guard !normalizedLower.isEmpty else { return }
        normalizedNicknameByPubkey[pubkey] = normalizedLower
        normalizedBaseNameCounts[normalizedLower, default: 0] += 1
        let suffixed = normalizedLower + "#" + String(pubkey.suffix(4))
        normalizedSuffixedCounts[suffixed, default: 0] += 1
    }

    private func removeFromMentionIndex(pubkey: String) {
        guard let normalizedLower = normalizedNicknameByPubkey.removeValue(forKey: pubkey) else { return }
        if let count = normalizedBaseNameCounts[normalizedLower] {
            if count <= 1 {
                normalizedBaseNameCounts.removeValue(forKey: normalizedLower)
            } else {
                normalizedBaseNameCounts[normalizedLower] = count - 1
            }
        }
        let suffixed = normalizedLower + "#" + String(pubkey.suffix(4))
        if let count = normalizedSuffixedCounts[suffixed] {
            if count <= 1 {
                normalizedSuffixedCounts.removeValue(forKey: suffixed)
            } else {
                normalizedSuffixedCounts[suffixed] = count - 1
            }
        }
    }

    private func rebuildMentionIndex() {
        normalizedNicknameByPubkey.removeAll(keepingCapacity: true)
        normalizedBaseNameCounts.removeAll(keepingCapacity: true)
        normalizedSuffixedCounts.removeAll(keepingCapacity: true)
        for (pubkey, nickname) in geoNicknamesStorage {
            addToMentionIndex(pubkey: pubkey, nickname: nickname)
        }
    }

    private func compactGeoNicknameOrderIfNeeded() {
        if geoNicknameOrderHead >= 64 && geoNicknameOrderHead * 2 >= geoNicknameOrder.count {
            geoNicknameOrder.removeFirst(geoNicknameOrderHead)
            geoNicknameOrderHead = 0
        }
    }

    /// Exposed for tests verifying that mark and clear cycles keep the
    /// eviction order bounded.
    var teleportedOrderCountForTesting: Int {
        teleportedGeoOrder.count - teleportedGeoOrderHead
    }

    private func compactTeleportedOrderIfNeeded() {
        if teleportedGeoOrderHead >= 64 && teleportedGeoOrderHead * 2 >= teleportedGeoOrder.count {
            teleportedGeoOrder.removeFirst(teleportedGeoOrderHead)
            teleportedGeoOrderHead = 0
        }
    }
}
