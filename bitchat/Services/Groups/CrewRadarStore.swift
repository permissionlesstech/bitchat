//
// CrewRadarStore.swift
// bitchat
//
// In-memory store for Offline Crew Mode: tracks end-to-end encrypted group
// member location pins and structured check-ins received over BLE mesh,
// couriers, or Nostr. Computes offline Haversine distance & bearing for the
// zero-tile Crew Radar compass view.
//
// Privacy invariant: strictly opt-in, never persisted to disk, auto-expires
// after each beacon's TTL, and wiped immediately on Stealth Mode or panic wipe.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Combine
import Foundation

struct CrewMemberPin: Equatable, Identifiable, Sendable {
    var id: String { memberFingerprint }

    let groupID: Data
    let memberFingerprint: String
    let nickname: String
    let location: CrewLocationBeacon?
    let checkIn: CrewCheckInPayload?
    let updatedAt: Date
    let expiresAt: Date

    func isExpired(at date: Date = Date()) -> Bool {
        date >= expiresAt
    }
}

struct CrewRelativeVector: Equatable, Sendable {
    let distanceMeters: Double
    /// True bearing from user to peer in degrees `[0, 360)`.
    let bearingDegrees: Double
    /// 8-point cardinal direction (`N`, `NE`, `E`, `SE`, `S`, `SW`, `W`, `NW`).
    let cardinalDirection: String

    var formattedDistance: String {
        if distanceMeters < 1000 {
            return "\(Int(distanceMeters.rounded())) m"
        }
        return String(format: "%.1f km", distanceMeters / 1000.0)
    }
}

@MainActor
final class CrewRadarStore: ObservableObject {
    static let shared = CrewRadarStore()

    /// Group ID -> (Member Fingerprint -> Latest Pin)
    @Published private(set) var pinsByGroupID: [Data: [String: CrewMemberPin]] = [:]
    /// Groups for which THIS device is actively sharing opt-in encrypted location pins.
    @Published private(set) var sharingGroupIDs: Set<Data> = []
    /// Active open Crew Invite tokens issued by this device (for instant QR auto-approval).
    private var activeInviteTokensByGroupID: [Data: (token: Data, expiresAt: Date)] = [:]

    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    func recordTelemetry(
        groupID: Data,
        memberFingerprint: String,
        nickname: String,
        location: CrewLocationBeacon?,
        checkIn: CrewCheckInPayload?,
        timestamp: Date
    ) {
        guard location != nil || checkIn != nil else { return }
        let ttl = TimeInterval(location?.ttlSeconds ?? 1800)
        let expiresAt = timestamp.addingTimeInterval(ttl)
        guard expiresAt > now() else { return }

        let existing = pinsByGroupID[groupID]?[memberFingerprint]
        if let existing, existing.updatedAt > timestamp {
            return
        }
        let merged = CrewMemberPin(
            groupID: groupID,
            memberFingerprint: memberFingerprint,
            nickname: nickname,
            location: location ?? existing?.location,
            checkIn: checkIn ?? existing?.checkIn,
            updatedAt: timestamp,
            expiresAt: max(expiresAt, existing?.expiresAt ?? expiresAt)
        )
        pinsByGroupID[groupID, default: [:]][memberFingerprint] = merged
    }

    func activePins(for groupID: Data) -> [CrewMemberPin] {
        let current = now()
        return (pinsByGroupID[groupID]?.values ?? Dictionary<String, CrewMemberPin>().values)
            .filter { !$0.isExpired(at: current) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func pruneExpired() {
        let current = now()
        for groupID in Array(pinsByGroupID.keys) {
            pinsByGroupID[groupID] = pinsByGroupID[groupID]?.filter { !$0.value.isExpired(at: current) }
            if pinsByGroupID[groupID]?.isEmpty == true {
                pinsByGroupID.removeValue(forKey: groupID)
            }
        }
        activeInviteTokensByGroupID = activeInviteTokensByGroupID.filter { $0.value.expiresAt > current }
    }

    func setLocationSharing(_ enabled: Bool, for groupID: Data) {
        if enabled {
            guard PrivacyModeSettings.mode != .stealth else { return }
            sharingGroupIDs.insert(groupID)
        } else {
            sharingGroupIDs.remove(groupID)
        }
    }

    func isSharingLocation(for groupID: Data) -> Bool {
        sharingGroupIDs.contains(groupID)
    }

    func registerInviteToken(_ token: Data, for groupID: Data, ttl: TimeInterval = 30 * 60) {
        activeInviteTokensByGroupID[groupID] = (token, now().addingTimeInterval(ttl))
    }

    func isValidInviteToken(_ token: Data, for groupID: Data) -> Bool {
        guard let entry = activeInviteTokensByGroupID[groupID] else { return false }
        return entry.token == token && entry.expiresAt > now()
    }

    func removeGroup(_ groupID: Data) {
        pinsByGroupID.removeValue(forKey: groupID)
        sharingGroupIDs.remove(groupID)
        activeInviteTokensByGroupID.removeValue(forKey: groupID)
    }

    func wipe() {
        pinsByGroupID.removeAll(keepingCapacity: false)
        sharingGroupIDs.removeAll(keepingCapacity: false)
        activeInviteTokensByGroupID.removeAll(keepingCapacity: false)
    }

    // MARK: - Offline Haversine Distance & Bearing Math

    static func relativeVector(
        fromLat: Double,
        fromLon: Double,
        toLat: Double,
        toLon: Double
    ) -> CrewRelativeVector {
        let earthRadiusMeters = 6_371_000.0
        let lat1 = fromLat * .pi / 180.0
        let lat2 = toLat * .pi / 180.0
        let dLat = (toLat - fromLat) * .pi / 180.0
        let dLon = (toLon - fromLon) * .pi / 180.0

        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        let c = 2 * atan2(sqrt(a), sqrt(max(0, 1 - a)))
        let distance = earthRadiusMeters * c

        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        var bearing = atan2(y, x) * 180.0 / .pi
        bearing = (bearing + 360.0).truncatingRemainder(dividingBy: 360.0)

        let cardinals = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let idx = Int(((bearing + 22.5).truncatingRemainder(dividingBy: 360.0)) / 45.0) % 8
        return CrewRelativeVector(
            distanceMeters: distance,
            bearingDegrees: bearing,
            cardinalDirection: cardinals[idx]
        )
    }
}
