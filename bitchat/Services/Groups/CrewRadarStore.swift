//
// CrewRadarStore.swift
// bitchat
//
// In-memory store for Offline Crew Mode: tracks end-to-end encrypted group
// member location pins and structured check-ins received over BLE mesh,
// couriers, or Nostr. Computes offline Haversine distance & bearing for the
// zero-tile Crew Radar compass view.
//
// Also holds which groups this device shares its live location with, and until
// when. `CrewLocationSharer` sends the pins.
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
    /// When the member sent the location and the check-in. They arrive in any
    /// order, so each is replaced only by a newer one of its own kind.
    var locationSentAt: Date?
    var checkInSentAt: Date?

    /// The check-in, when it asks for help.
    var urgentStatus: CrewCheckInStatus? {
        guard let status = checkIn?.status, status.isUrgent else { return nil }
        return status
    }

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
            updatedAt: updatedAt,
            locationSentAt: activeLocation == nil ? nil : locationSentAt,
            checkInSentAt: activeCheckIn == nil ? nil : checkInSentAt
        )
    }
}

/// How long a live location share lasts.
enum CrewShareDuration: CaseIterable, Identifiable, Sendable {
    case oneHour
    case fourHours
    case eightHours
    case oneDay
    case untilStopped

    var id: Self { self }

    var seconds: TimeInterval? {
        switch self {
        case .oneHour: return 3600
        case .fourHours: return 4 * 3600
        case .eightHours: return 8 * 3600
        case .oneDay: return 24 * 3600
        case .untilStopped: return nil
        }
    }
}

/// This device's live location share with one group.
struct CrewShare: Equatable, Sendable {
    let startedAt: Date
    /// `nil` when the share runs until the user stops it.
    let endsAt: Date?

    init(duration: CrewShareDuration, startedAt: Date) {
        self.startedAt = startedAt
        self.endsAt = duration.seconds.map { startedAt.addingTimeInterval($0) }
    }

    func isActive(at date: Date) -> Bool {
        endsAt.map { $0 > date } ?? true
    }
}

struct CrewRelativeVector: Equatable, Sendable {
    let distanceMeters: Double
    /// True bearing from user to peer in degrees `[0, 360)`.
    let bearingDegrees: Double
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
    /// In memory only: a restart ends every share.
    private(set) var sharesByGroupID: [Data: CrewShare] = [:]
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
            // Counts on while the phone sleeps, as the end of a share is hours away.
            try? await Task.sleep(for: .seconds(clamped), clock: .continuous)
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

        // A location and a check-in can overtake each other on the way here
        // (mesh, courier, relay), so each kind is compared with its own kind.
        let existing = pinsByGroupID[groupID]?[memberFingerprint]?.pruned(at: current)
        let takesLocation = incomingLocation != nil
            && (existing?.locationSentAt.map { $0 <= timestamp } ?? true)
        let takesCheckIn = incomingCheckIn != nil
            && (existing?.checkInSentAt.map { $0 <= timestamp } ?? true)
        guard takesLocation || takesCheckIn else { return }

        let merged = CrewMemberPin(
            memberFingerprint: memberFingerprint,
            nickname: nickname,
            location: takesLocation ? incomingLocation : existing?.location,
            locationExpiresAt: takesLocation ? incomingLocationExpiry : existing?.locationExpiresAt,
            checkIn: takesCheckIn ? incomingCheckIn : existing?.checkIn,
            checkInExpiresAt: takesCheckIn ? incomingCheckInExpiry : existing?.checkInExpiresAt,
            updatedAt: max(timestamp, existing?.updatedAt ?? timestamp),
            locationSentAt: takesLocation ? timestamp : existing?.locationSentAt,
            checkInSentAt: takesCheckIn ? timestamp : existing?.checkInSentAt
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

    /// Pins of the current members only. Someone removed from the group stays
    /// off the radar even while their last pin has not expired.
    func activePins(for group: BitchatGroup) -> [CrewMemberPin] {
        let members = Set(group.members.map(\.fingerprint))
        return activePins(for: group.groupID).filter { members.contains($0.memberFingerprint) }
    }

    /// Everyone else who asks for help, the latest first.
    func urgentPins(for group: BitchatGroup, excluding ownFingerprint: String) -> [CrewMemberPin] {
        activePins(for: group)
            .filter { $0.urgentStatus != nil && $0.memberFingerprint != ownFingerprint }
            .sorted { ($0.checkInSentAt ?? $0.updatedAt) > ($1.checkInSentAt ?? $1.updatedAt) }
    }

    /// Returns the earliest upcoming expiry timestamp across all stored groups
    /// and live UWB radar samples, and the next end of a share, or `nil` when nothing is scheduled to expire.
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
        for endsAt in sharesByGroupID.values.compactMap(\.endsAt) {
            earliest = earliest.map { min($0, endsAt) } ?? endsAt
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
        endExpiredShares()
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
        onCoordinateCaptureChanged?(!sharesByGroupID.isEmpty)
    }

    /// Starts sharing with a group, or starts it again from now with another duration.
    func startSharing(for duration: CrewShareDuration, with groupID: Data) {
        guard PrivacyModeSettings.mode != .stealth else { return }
        sharesByGroupID[groupID] = CrewShare(duration: duration, startedAt: now())
        syncCoordinateCapture()
        rescheduleExpiryTimerIfNeeded()
    }

    /// Stops sharing. Receivers drop our last pin when its TTL ends.
    func stopSharing(with groupID: Data) {
        guard sharesByGroupID.removeValue(forKey: groupID) != nil else { return }
        syncCoordinateCapture()
        rescheduleExpiryTimerIfNeeded()
    }

    func stopAllSharing() {
        guard !sharesByGroupID.isEmpty else { return }
        sharesByGroupID.removeAll(keepingCapacity: false)
        syncCoordinateCapture()
        rescheduleExpiryTimerIfNeeded()
    }

    func share(with groupID: Data) -> CrewShare? {
        sharesByGroupID[groupID].flatMap { $0.isActive(at: now()) ? $0 : nil }
    }

    func isSharingLocation(for groupID: Data) -> Bool {
        share(with: groupID) != nil
    }

    func endExpiredShares() {
        let current = now()
        let running = sharesByGroupID.filter { $0.value.isActive(at: current) }
        guard running.count != sharesByGroupID.count else { return }
        sharesByGroupID = running
        syncCoordinateCapture()
    }

    func removeGroup(_ groupID: Data) {
        pinsByGroupID.removeValue(forKey: groupID)
        let removedShare = sharesByGroupID.removeValue(forKey: groupID) != nil
        rescheduleExpiryTimerIfNeeded()
        if removedShare {
            syncCoordinateCapture()
        }
    }

    func wipe() {
        cancelExpiryTimer()
        pinsByGroupID.removeAll(keepingCapacity: false)
        sharesByGroupID.removeAll(keepingCapacity: false)
        uwbSamplesByFingerprint.removeAll(keepingCapacity: false)
        syncCoordinateCapture()
    }

    func resetForPanic() {
        wipe()
    }

    // MARK: - Offline Haversine Distance & Bearing Math

    nonisolated static func relativeVector(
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

        return CrewRelativeVector(
            distanceMeters: distance,
            bearingDegrees: bearing
        )
    }
}
