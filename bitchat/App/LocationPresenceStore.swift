import Combine
import Foundation

@MainActor
final class LocationPresenceStore: ObservableObject {
    @Published private(set) var currentGeohash: String?
    @Published private(set) var geoNicknames: [String: String] = [:]
    @Published private(set) var teleportedGeo: Set<String> = []

    private let teleportedGeoCapacity: Int
    private var teleportedGeoOrder: [String] = []
    private var teleportedGeoHead: Int = 0
    private let geoNicknameCapacity: Int
    private var geoNicknameOrder: [String] = []
    private var geoNicknameHead: Int = 0

    init(
        teleportedGeoCapacity: Int = TransportConfig.geoTeleportedParticipantsCap,
        geoNicknameCapacity: Int = TransportConfig.geoNicknameParticipantsCap
    ) {
        self.teleportedGeoCapacity = max(0, teleportedGeoCapacity)
        self.geoNicknameCapacity = max(0, geoNicknameCapacity)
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
        if let existing = geoNicknames[key] {
            guard existing != nickname else { return false }
            geoNicknames[key] = nickname
            return true
        }

        if geoNicknames.count >= geoNicknameCapacity {
            var updated = geoNicknames
            while updated.count >= geoNicknameCapacity, geoNicknameHead < geoNicknameOrder.count {
                let oldest = geoNicknameOrder[geoNicknameHead]
                geoNicknameHead += 1
                updated.removeValue(forKey: oldest)
            }
            compactGeoNicknames()
            updated[key] = nickname
            geoNicknameOrder.append(key)
            geoNicknames = updated
        } else {
            geoNicknames[key] = nickname
            geoNicknameOrder.append(key)
        }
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
        geoNicknameHead = 0
        geoNicknames = normalized
    }

    func clearGeoNicknames() {
        if !geoNicknames.isEmpty {
            geoNicknames.removeAll()
        }
        geoNicknameOrder.removeAll()
        geoNicknameHead = 0
    }

    func markTeleported(_ pubkeyHex: String) {
        guard teleportedGeoCapacity > 0 else {
            clearTeleportedGeo()
            return
        }

        let key = pubkeyHex.lowercased()
        guard !teleportedGeo.contains(key) else { return }

        if teleportedGeo.count >= teleportedGeoCapacity {
            var updated = teleportedGeo
            while updated.count >= teleportedGeoCapacity, teleportedGeoHead < teleportedGeoOrder.count {
                let oldest = teleportedGeoOrder[teleportedGeoHead]
                teleportedGeoHead += 1
                updated.remove(oldest)
            }
            compactTeleportedGeo()
            updated.insert(key)
            teleportedGeoOrder.append(key)
            teleportedGeo = updated
        } else {
            teleportedGeo.insert(key)
            teleportedGeoOrder.append(key)
        }
    }

    func clearTeleported(_ pubkeyHex: String) {
        let key = pubkeyHex.lowercased()
        guard teleportedGeo.contains(key) else { return }
        teleportedGeo.remove(key)
        teleportedGeoOrder = Array(teleportedGeoOrder.dropFirst(teleportedGeoHead)).filter { $0 != key }
        teleportedGeoHead = 0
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
        teleportedGeoHead = 0
        teleportedGeo = Set(ordered)
    }

    /// Prunes only when someone actually left: every assignment republishes
    /// `teleportedGeo`, and its subscribers rebuild the people list.
    func retainTeleportedGeo(keeping pubkeys: Set<String>) {
        let allowed = Set(pubkeys.map { $0.lowercased() })
        guard !teleportedGeo.isSubset(of: allowed) else { return }
        teleportedGeoOrder = Array(teleportedGeoOrder.dropFirst(teleportedGeoHead)).filter { allowed.contains($0) }
        teleportedGeoHead = 0
        teleportedGeo = teleportedGeo.intersection(allowed)
    }

    func clearTeleportedGeo() {
        if !teleportedGeo.isEmpty {
            teleportedGeo.removeAll()
        }
        teleportedGeoOrder.removeAll()
        teleportedGeoHead = 0
    }

    private func compactGeoNicknames() {
        guard geoNicknameHead >= 32, geoNicknameHead &* 2 >= geoNicknameOrder.count else { return }
        geoNicknameOrder.removeFirst(geoNicknameHead)
        geoNicknameHead = 0
    }

    private func compactTeleportedGeo() {
        guard teleportedHeadReady else { return }
        teleportedGeoOrder.removeFirst(teleportedGeoHead)
        teleportedGeoHead = 0
    }

    private var teleportedHeadReady: Bool {
        teleportedGeoHead >= 32 && teleportedGeoHead &* 2 >= teleportedGeoOrder.count
    }

    func reset() {
        if currentGeohash != nil {
            currentGeohash = nil
        }
        clearGeoNicknames()
        clearTeleportedGeo()
    }
}
