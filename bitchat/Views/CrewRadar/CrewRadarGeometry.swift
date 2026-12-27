//
// CrewRadarGeometry.swift
// bitchat
//
// The math behind the crew radar: what it is centered on, how far it reaches,
// how compass readings turn it, and what its beam does. No views in here, so
// that all of it can be tested.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CoreLocation
import Foundation

/// What the radar is centered on, and so what its distances are measured from.
enum CrewRadarCenter: Equatable {
    /// Us. `isShared` tells whether the crew has a pin of ours, or only this
    /// device knows where we are.
    case own(latitude: Double, longitude: Double, isShared: Bool)
    /// This phone, without a position: only members that Ultra Wideband
    /// measures from here can be shown.
    case phone
    /// A member, while we have no position of our own.
    case member(CrewMemberPin, CrewLocationBeacon)
    /// The middle of the crew, while we have no position of our own.
    case middle(latitude: Double, longitude: Double)

    /// Whether distances are measured from us.
    var isOwn: Bool {
        switch self {
        case .own, .phone: return true
        case .member, .middle: return false
        }
    }

    func vector(to location: CrewLocationBeacon) -> CrewRelativeVector? {
        let from: (latitude: Double, longitude: Double)
        switch self {
        case .own(let latitude, let longitude, _), .middle(let latitude, let longitude):
            from = (latitude, longitude)
        case .member(_, let beacon):
            from = (beacon.latitude, beacon.longitude)
        case .phone:
            return nil
        }
        return CrewRadarStore.relativeVector(
            fromLat: from.latitude,
            fromLon: from.longitude,
            toLat: location.latitude,
            toLon: location.longitude
        )
    }

    /// Our position first: read on this device, or from the pin we shared.
    /// Without either, this phone if `hasPreciseFix`; otherwise whoever asked for help, SOS before Need help and then the
    /// latest, then a lone located member, or the middle of all of them.
    /// `nil` when no one is located.
    static func choose(
        ownFingerprint: String,
        ownPosition: CLLocationCoordinate2D?,
        pins: [CrewMemberPin],
        hasPreciseFix: Bool = false
    ) -> CrewRadarCenter? {
        let ownPin = pins.first { $0.memberFingerprint == ownFingerprint }?.location
        if let position = ownPosition ?? ownPin?.coordinate {
            return .own(latitude: position.latitude, longitude: position.longitude, isShared: ownPin != nil)
        }
        if hasPreciseFix { return .phone }
        let located = pins.compactMap { pin in
            pin.memberFingerprint == ownFingerprint ? nil : pin.location.map { (pin: pin, location: $0) }
        }
        let mostUrgent = located
            .filter { $0.pin.urgentStatus != nil }
            .min { lhs, rhs in
                let isSOS = (lhs.pin.urgentStatus == .sos, rhs.pin.urgentStatus == .sos)
                if isSOS.0 != isSOS.1 { return isSOS.0 }
                let sent = (lhs.pin.checkInSentAt ?? lhs.pin.updatedAt, rhs.pin.checkInSentAt ?? rhs.pin.updatedAt)
                if sent.0 != sent.1 { return sent.0 > sent.1 }
                return lhs.pin.memberFingerprint < rhs.pin.memberFingerprint
            }
        if let one = mostUrgent ?? (located.count == 1 ? located.first : nil) {
            return .member(one.pin, one.location)
        }
        if let middle = middle(of: located.map(\.location)) {
            return .middle(latitude: middle.latitude, longitude: middle.longitude)
        }
        return located
            .min { $0.pin.memberFingerprint < $1.pin.memberFingerprint }
            .map { .member($0.pin, $0.location) }
    }

    /// The middle on the sphere, so that it is right across the antimeridian too.
    private static func middle(of locations: [CrewLocationBeacon]) -> CLLocationCoordinate2D? {
        guard !locations.isEmpty else { return nil }
        var (x, y, z) = (0.0, 0.0, 0.0)
        for location in locations {
            let latitude = location.latitude * .pi / 180
            let longitude = location.longitude * .pi / 180
            x += cos(latitude) * cos(longitude)
            y += cos(latitude) * sin(longitude)
            z += sin(latitude)
        }
        let horizontal = (x * x + y * y).squareRoot()
        // Spread evenly around the globe: there is no middle.
        guard horizontal > 1e-9 || abs(z) > 1e-9 else { return nil }
        return CLLocationCoordinate2D(
            latitude: atan2(z, horizontal) * 180 / .pi,
            longitude: atan2(y, x) * 180 / .pi
        )
    }
}

/// How far the radar reaches. Its three rings are evenly spaced, so the reach
/// is three times a round distance: then each ring stands for a round one.
enum CrewRadarScale {
    static let ringCount = 3

    /// Ultra Wideband measures to a few centimeters, GPS to some meters.
    private static let preciseSteps: [Double] = [1, 2, 5, 10]
    private static let steps: [Double] = [
        20, 50, 100, 200, 500, 1_000, 2_000, 5_000, 10_000, 20_000, 50_000,
        100_000, 200_000, 500_000, 1_000_000, 2_000_000, 5_000_000,
        // Reaches the other side of the earth.
        7_000_000
    ]

    /// The outer ring in meters, a little beyond the farthest member. Goes below
    /// 60 m only when every distance is precise.
    static func reach(farthestMeters: Double, isPrecise: Bool = false) -> Double {
        let candidates = isPrecise ? preciseSteps + steps : steps
        let step = candidates.first { $0 * Double(ringCount) >= farthestMeters * 1.1 } ?? steps[steps.count - 1]
        return step * Double(ringCount)
    }

    /// What each ring stands for, from the inside out.
    static func ringMeters(reach: Double) -> [Double] {
        (1...ringCount).map { reach * Double($0) / Double(ringCount) }
    }
}

/// Compass math.
enum CrewHeading {
    /// How much of each new reading moves the shown heading, to calm jitter.
    static let smoothing = 0.2
    /// Smaller changes are not shown, so that a phone at rest does not redraw.
    static let minimumChange = 0.5

    /// `degrees` brought into `0..<360`.
    static func normalize(_ degrees: Double) -> Double {
        let remainder = degrees.truncatingRemainder(dividingBy: 360)
        return remainder < 0 ? remainder + 360 : remainder
    }

    /// The shortest turn from one direction to another, in `-180...180`.
    static func shortestTurn(from: Double, to: Double) -> Double {
        let turn = normalize(to - from)
        return turn > 180 ? turn - 360 : turn
    }

    /// `previous` moved toward `reading` the shortest way round.
    static func smooth(previous: Double?, reading: Double) -> Double {
        guard let previous else { return normalize(reading) }
        return normalize(previous + shortestTurn(from: previous, to: reading) * smoothing)
    }
}

/// Where the radar's beam is, and how the ping it sets off grows and fades.
enum CrewRadarSweep {
    static let turnSeconds: TimeInterval = 8
    /// Where the beam starts, and where it rests with Reduce Motion.
    static let startDegrees = 40.0
    static let pingSeconds: TimeInterval = 2
    private static let secondRingDelay: TimeInterval = 0.3

    struct Ring: Equatable {
        /// How far the ring has spread and how visible it still is, `0...1`.
        let spread: Double
        let alpha: Double
    }

    /// The beam on screen, in degrees clockwise from up.
    static func beam(at elapsed: TimeInterval) -> Double {
        CrewHeading.normalize(startDegrees + elapsed.truncatingRemainder(dividingBy: turnSeconds) * 360 / turnSeconds)
    }

    /// How long ago the beam passed something at `angle` on screen.
    static func secondsSincePassing(_ angle: Double, at elapsed: TimeInterval) -> TimeInterval? {
        let since = CrewHeading.normalize(beam(at: elapsed) - angle) / 360 * turnSeconds
        // Not passed yet since the beam started.
        return since <= elapsed ? since : nil
    }

    /// The rings to draw that long after the beam passed: two, the second fainter.
    static func rings(since seconds: TimeInterval) -> [Ring] {
        [ring(since: seconds, peak: 0.95), ring(since: seconds - secondRingDelay, peak: 0.6)].compactMap { $0 }
    }

    private static func ring(since seconds: TimeInterval, peak: Double) -> Ring? {
        let duration = pingSeconds - secondRingDelay
        guard seconds >= 0, seconds < duration else { return nil }
        let left = 1 - seconds / duration
        return Ring(spread: 1 - left * left * left, alpha: left * peak)
    }
}
