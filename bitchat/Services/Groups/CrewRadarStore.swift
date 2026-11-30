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

    let memberFingerprint: String
    let nickname: String
    let location: CrewLocationBeacon?
    let locationExpiresAt: Date?
    let checkIn: CrewCheckInPayload?
    let checkInExpiresAt: Date?
    let updatedAt: Date

    /// Returns a copy with any expired coordinate or check-in stripped, or `nil`
    /// once both fields have expired.
    func pruned(at date: Date = Date()) -> CrewMemberPin? {
        let activeLocation: CrewLocationBeacon?
        let activeLocationExpiry: Date?
        if let location, let locationExpiresAt, locationExpiresAt > date {
            activeLocation = location
            activeLocationExpiry = locationExpiresAt
        } else {
            activeLocation = nil
            activeLocationExpiry = nil
        }

        let activeCheckIn: CrewCheckInPayload?
        let activeCheckInExpiry: Date?
        if let checkIn, let checkInExpiresAt, checkInExpiresAt > date {
            activeCheckIn = checkIn
            activeCheckInExpiry = checkInExpiresAt
        } else {
            activeCheckIn = nil
            activeCheckInExpiry = nil
        }

        guard activeLocation != nil || activeCheckIn != nil else { return nil }
        return CrewMemberPin(
            memberFingerprint: memberFingerprint,
            nickname: nickname,
            location: activeLocation,
            locationExpiresAt: activeLocationExpiry,
            checkIn: activeCheckIn,
            checkInExpiresAt: activeCheckInExpiry,
            updatedAt: updatedAt
        )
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

    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    private static let defaultCheckInTTLSeconds: TimeInterval = 1800

    func recordTelemetry(
        groupID: Data,
        memberFingerprint: String,
        nickname: String,
        location: CrewLocationBeacon?,
        checkIn: CrewCheckInPayload?,
        timestamp: Date
    ) {
        guard location != nil || checkIn != nil else { return }
        let current = now()

        let incomingLocation: CrewLocationBeacon?
        let incomingLocationExpiry: Date?
        if let location {
            let exp = timestamp.addingTimeInterval(TimeInterval(location.ttlSeconds))
            if exp > current {
                incomingLocation = location
                incomingLocationExpiry = exp
            } else {
                incomingLocation = nil
                incomingLocationExpiry = nil
            }
        } else {
            incomingLocation = nil
            incomingLocationExpiry = nil
        }

        let incomingCheckIn: CrewCheckInPayload?
        let incomingCheckInExpiry: Date?
        if let checkIn {
            let exp = timestamp.addingTimeInterval(Self.defaultCheckInTTLSeconds)
            if exp > current {
                incomingCheckIn = checkIn
                incomingCheckInExpiry = exp
            } else {
                incomingCheckIn = nil
                incomingCheckInExpiry = nil
            }
        } else {
            incomingCheckIn = nil
            incomingCheckInExpiry = nil
        }

        guard incomingLocation != nil || incomingCheckIn != nil else { return }

        let existing = pinsByGroupID[groupID]?[memberFingerprint]?.pruned(at: current)
        if let existing, existing.updatedAt > timestamp {
            return
        }

        let mergedLocation = incomingLocation ?? existing?.location
        let mergedLocationExpiry = incomingLocation != nil ? incomingLocationExpiry : existing?.locationExpiresAt
        let mergedCheckIn = incomingCheckIn ?? existing?.checkIn
        let mergedCheckInExpiry = incomingCheckIn != nil ? incomingCheckInExpiry : existing?.checkInExpiresAt

        let merged = CrewMemberPin(
            memberFingerprint: memberFingerprint,
            nickname: nickname,
            location: mergedLocation,
            locationExpiresAt: mergedLocationExpiry,
            checkIn: mergedCheckIn,
            checkInExpiresAt: mergedCheckInExpiry,
            updatedAt: timestamp
        )
        pinsByGroupID[groupID, default: [:]][memberFingerprint] = merged
    }

    func activePins(for groupID: Data) -> [CrewMemberPin] {
        guard let groupPins = pinsByGroupID[groupID] else { return [] }
        let current = now()
        return groupPins.values
            .compactMap { $0.pruned(at: current) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Returns the earliest upcoming expiry timestamp among stored pins for `groupID`,
    /// or `nil` when no pins are stored. Used to drive expiry-based SwiftUI refreshes.
    func nextExpiryDate(for groupID: Data) -> Date? {
        guard let groupPins = pinsByGroupID[groupID] else { return nil }
        var earliest: Date?
        for pin in groupPins.values {
            for candidate in [pin.locationExpiresAt, pin.checkInExpiresAt].compactMap({ $0 }) {
                if let currentEarliest = earliest {
                    if candidate < currentEarliest {
                        earliest = candidate
                    }
                } else {
                    earliest = candidate
                }
            }
        }
        return earliest
    }

    func pruneExpired() {
        let current = now()
        for groupID in Array(pinsByGroupID.keys) {
            guard let groupPins = pinsByGroupID[groupID] else { continue }
            var prunedPins: [String: CrewMemberPin] = [:]
            for (fp, pin) in groupPins {
                if let active = pin.pruned(at: current) {
                    prunedPins[fp] = active
                }
            }
            if prunedPins.isEmpty {
                pinsByGroupID.removeValue(forKey: groupID)
            } else if prunedPins != groupPins {
                pinsByGroupID[groupID] = prunedPins
            }
        }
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

    func removeGroup(_ groupID: Data) {
        pinsByGroupID.removeValue(forKey: groupID)
        sharingGroupIDs.remove(groupID)
    }

    func wipe() {
        pinsByGroupID.removeAll(keepingCapacity: false)
        sharingGroupIDs.removeAll(keepingCapacity: false)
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
