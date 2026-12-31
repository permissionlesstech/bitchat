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

import BitFoundation
import Foundation
import Observation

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

@Observable
@MainActor
final class CrewRadarStore {
    static let shared = CrewRadarStore(
        onCoordinateCaptureChanged: { enabled in
            LocationStateManager.shared.setCrewCoordinateCaptureEnabled(enabled)
        }
    )

    /// Group ID -> (Member Fingerprint -> Latest Pin)
    private(set) var pinsByGroupID: [Data: [String: CrewMemberPin]] = [:]
    /// Groups for which THIS device is actively sharing opt-in encrypted location pins.
    private(set) var sharingGroupIDs: Set<Data> = []
    /// Live RAM-only Ultra Wideband centimeter fixes keyed by member Noise fingerprint.
    /// Auto-expires after `UWBProximityVerificationPolicy.sampleTTLSeconds` and clears
    /// on Stealth Mode or panic wipe.
    private(set) var uwbSamplesByFingerprint: [String: UWBRangingSample] = [:]

    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleepForInterval: @Sendable (TimeInterval) async -> Void
    @ObservationIgnored private let onCoordinateCaptureChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored private nonisolated(unsafe) var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var scheduledDeadline: Date?

    init(
        now: @escaping () -> Date = Date.init,
        sleepForInterval: @escaping @Sendable (TimeInterval) async -> Void = { interval in
            guard interval > 0 else { return }
            let clamped = min(interval + 0.01, 3600.0)
            try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
        },
        onCoordinateCaptureChanged: (@MainActor (Bool) -> Void)? = nil
    ) {
        self.now = now
        self.sleepForInterval = sleepForInterval
        self.onCoordinateCaptureChanged = onCoordinateCaptureChanged
    }

    deinit {
        expiryTask?.cancel()
    }

    private static let defaultCheckInTTLSeconds: TimeInterval = 1800

    func recordUWBSample(_ sample: UWBRangingSample, forFingerprint fingerprint: String) {
        guard !fingerprint.isEmpty else { return }
        let current = now()
        let expiresAt = sample.timestamp.addingTimeInterval(UWBProximityVerificationPolicy.sampleTTLSeconds)
        if expiresAt > current {
            uwbSamplesByFingerprint[fingerprint] = sample
        } else {
            uwbSamplesByFingerprint.removeValue(forKey: fingerprint)
        }
        pruneExpiredUWBSamples()
        rescheduleExpiryTimerIfNeeded()
    }

    func activeUWBSample(forFingerprint fingerprint: String) -> UWBRangingSample? {
        guard let sample = uwbSamplesByFingerprint[fingerprint] else { return nil }
        guard sample.timestamp.addingTimeInterval(UWBProximityVerificationPolicy.sampleTTLSeconds) > now() else {
            return nil
        }
        return sample
    }

    func pruneExpiredUWBSamples() {
        let current = now()
        let filtered = uwbSamplesByFingerprint.filter {
            $0.value.timestamp.addingTimeInterval(UWBProximityVerificationPolicy.sampleTTLSeconds) > current
        }
        if filtered != uwbSamplesByFingerprint {
            uwbSamplesByFingerprint = filtered
        }
    }

    func clearUWBSamples() {
        if !uwbSamplesByFingerprint.isEmpty {
            uwbSamplesByFingerprint.removeAll(keepingCapacity: false)
        }
        rescheduleExpiryTimerIfNeeded()
    }

    func removeUWBSample(forFingerprint fingerprint: String? = nil, peerID: PeerID? = nil) {
        let shortPeer = peerID?.toShort()
        let filtered = uwbSamplesByFingerprint.filter { key, sample in
            if let fingerprint, !fingerprint.isEmpty, key == fingerprint {
                return false
            }
            if let shortPeer, sample.peerID.toShort() == shortPeer {
                return false
            }
            return true
        }
        if filtered != uwbSamplesByFingerprint {
            uwbSamplesByFingerprint = filtered
            rescheduleExpiryTimerIfNeeded()
        }
    }

    /// Drops the pins and check-ins of one member in every group.
    func removePins(forFingerprint fingerprint: String) {
        var removed = false
        for (groupID, pins) in pinsByGroupID where pins[fingerprint] != nil {
            pinsByGroupID[groupID]?.removeValue(forKey: fingerprint)
            if pinsByGroupID[groupID]?.isEmpty == true {
                pinsByGroupID.removeValue(forKey: groupID)
            }
            removed = true
        }
        if removed {
            rescheduleExpiryTimerIfNeeded()
        }
    }

    /// Drops the pin and check-in of a member who left `groupID`.
    func removePin(forFingerprint fingerprint: String, in groupID: Data) {
        guard pinsByGroupID[groupID]?.removeValue(forKey: fingerprint) != nil else { return }
        if pinsByGroupID[groupID]?.isEmpty == true {
            pinsByGroupID.removeValue(forKey: groupID)
        }
        rescheduleExpiryTimerIfNeeded()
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
        rescheduleExpiryTimerIfNeeded()
    }

    func activePins(for groupID: Data) -> [CrewMemberPin] {
        guard let groupPins = pinsByGroupID[groupID] else { return [] }
        let current = now()
        return groupPins.values
            .compactMap { $0.pruned(at: current) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Returns the earliest upcoming expiry timestamp among stored pins for `groupID`
    /// (and, when supplied, active UWB fixes for `memberFingerprints`), or `nil` when none
    /// are stored. Used to drive expiry-based SwiftUI refreshes.
    func nextExpiryDate(for groupID: Data, memberFingerprints: Set<String> = []) -> Date? {
        var earliest: Date?
        if let groupPins = pinsByGroupID[groupID] {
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
        }
        for fp in memberFingerprints {
            if let sample = uwbSamplesByFingerprint[fp] {
                let candidate = sample.timestamp.addingTimeInterval(UWBProximityVerificationPolicy.sampleTTLSeconds)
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

    /// Returns the earliest upcoming expiry timestamp across all stored groups
    /// and live UWB radar samples, or `nil` when nothing is scheduled to expire.
    func nextOverallExpiryDate() -> Date? {
        var earliest: Date?
        for groupPins in pinsByGroupID.values {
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
        }
        for sample in uwbSamplesByFingerprint.values {
            let candidate = sample.timestamp.addingTimeInterval(UWBProximityVerificationPolicy.sampleTTLSeconds)
            if let currentEarliest = earliest {
                if candidate < currentEarliest {
                    earliest = candidate
                }
            } else {
                earliest = candidate
            }
        }
        return earliest
    }

    func pruneExpired() {
        performPruneExpired()
        rescheduleExpiryTimerIfNeeded()
    }

    private func performPruneExpired() {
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
        pruneExpiredUWBSamples()
    }

    private func cancelExpiryTimer() {
        expiryTask?.cancel()
        expiryTask = nil
        scheduledDeadline = nil
    }

    private func rescheduleExpiryTimerIfNeeded() {
        guard let earliest = nextOverallExpiryDate() else {
            cancelExpiryTimer()
            return
        }
        // Only cancel and respawn when no timer is active or the new earliest
        // deadline is strictly earlier than what is already scheduled. When an
        // incoming sample extends expiry later, the running task will wake at
        // `scheduledDeadline`, prune anything expired, and loop to pick up the
        // updated `nextOverallExpiryDate()` automatically.
        if let scheduledDeadline, expiryTask != nil, earliest >= scheduledDeadline {
            return
        }
        cancelExpiryTimer()
        scheduledDeadline = earliest
        let sleepFn = sleepForInterval
        expiryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let nextExpiry = self.nextOverallExpiryDate() else {
                    self?.scheduledDeadline = nil
                    self?.expiryTask = nil
                    return
                }
                self.scheduledDeadline = nextExpiry
                let beforeSleep = self.now()
                let remaining = nextExpiry.timeIntervalSince(beforeSleep)
                if remaining > 0 {
                    await sleepFn(remaining)
                    guard !Task.isCancelled else { return }
                    self.performPruneExpired()
                    if self.now() <= beforeSleep, self.nextOverallExpiryDate() == nextExpiry {
                        self.expiryTask = nil
                        return
                    }
                } else {
                    self.performPruneExpired()
                    if self.nextOverallExpiryDate() == nextExpiry {
                        self.expiryTask = nil
                        return
                    }
                }
            }
        }
    }

    private func syncCoordinateCapture() {
        onCoordinateCaptureChanged?(!sharingGroupIDs.isEmpty)
    }

    func setLocationSharing(_ enabled: Bool, for groupID: Data) {
        if enabled {
            guard PrivacyModeSettings.mode != .stealth else { return }
            sharingGroupIDs.insert(groupID)
        } else {
            sharingGroupIDs.remove(groupID)
        }
        syncCoordinateCapture()
    }

    func isSharingLocation(for groupID: Data) -> Bool {
        sharingGroupIDs.contains(groupID)
    }

    func removeGroup(_ groupID: Data) {
        pinsByGroupID.removeValue(forKey: groupID)
        let removedSharing = sharingGroupIDs.remove(groupID) != nil
        rescheduleExpiryTimerIfNeeded()
        if removedSharing {
            syncCoordinateCapture()
        }
    }

    func wipe() {
        cancelExpiryTimer()
        pinsByGroupID.removeAll(keepingCapacity: false)
        sharingGroupIDs.removeAll(keepingCapacity: false)
        uwbSamplesByFingerprint.removeAll(keepingCapacity: false)
        syncCoordinateCapture()
    }

    func resetForPanic() {
        wipe()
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
