//
// CrewRadarScene.swift
// bitchat
//
// What the crew radar shows at one moment: where it is centered, where every
// member is from there, and in which order they are listed.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CoreLocation
import Foundation

/// Where a member is, seen from the radar's center.
struct CrewRadarPosition: Equatable {
    enum Direction: Equatable {
        /// Degrees clockwise from north.
        case bearing(Double)
        /// Degrees clockwise from where the phone points, from Ultra Wideband.
        case ahead(Double)
    }

    let meters: Double
    /// `nil` when Ultra Wideband measured only the distance.
    let direction: Direction?
    /// Measured by Ultra Wideband rather than worked out from two GPS fixes.
    let isPrecise: Bool

    /// Degrees clockwise from north. Without a compass, the phone's own
    /// direction takes the place of north.
    func bearing(heading: Double?) -> Double? {
        switch direction {
        case .bearing(let degrees): return degrees
        case .ahead(let degrees): return CrewHeading.normalize(degrees + (heading ?? 0))
        case nil: return nil
        }
    }

    /// The direction as a word. Unknown while the phone does not know its heading.
    func directionName(heading: Double?) -> String? {
        if case .ahead = direction, heading == nil { return nil }
        return bearing(heading: heading).map(CrewRadarText.direction)
    }
}

/// How the radar and its arrows are turned.
struct CrewRadarOrientation: Equatable {
    /// Where the phone points, or `nil` without a compass.
    var heading: Double?
    /// Up is where the phone points, not north.
    var turnsWithPhone: Bool

    /// The bearing that is up, in `-180...180`.
    var up: Double {
        turnsWithPhone ? CrewHeading.shortestTurn(from: 0, to: heading ?? 0) : 0
    }

    /// Degrees clockwise from up on screen.
    func onScreen(_ position: CrewRadarPosition) -> Double? {
        position.bearing(heading: heading).map { CrewHeading.normalize($0 - up) }
    }
}

struct CrewRadarScene: Equatable {
    struct Member: Equatable, Identifiable {
        let fingerprint: String
        let nickname: String
        let pin: CrewMemberPin?
        let position: CrewRadarPosition?
        /// The radar is centered on this member.
        let isCenter: Bool

        var id: String { fingerprint }
        var urgentStatus: CrewCheckInStatus? { pin?.urgentStatus }
    }

    let center: CrewRadarCenter?
    /// Everyone but us: who asks for help first, then from nearest to farthest.
    let members: [Member]
    let ownPin: CrewMemberPin?
    /// What the outer ring stands for, in meters.
    let reach: Double

    var urgent: [Member] { members.filter { $0.urgentStatus != nil } }

    init(
        group: BitchatGroup,
        ownFingerprint: String,
        pins: [CrewMemberPin],
        ownPosition: CLLocationCoordinate2D?,
        preciseFixes: [String: UWBRangingSample] = [:]
    ) {
        let center = CrewRadarCenter.choose(
            ownFingerprint: ownFingerprint,
            ownPosition: ownPosition,
            pins: pins,
            hasPreciseFix: preciseFixes.contains { $0.key != ownFingerprint && $0.value.direction != nil }
        )
        let pinsByMember = Dictionary(pins.map { ($0.memberFingerprint, $0) }, uniquingKeysWith: { first, _ in first })
        self.center = center
        ownPin = pinsByMember[ownFingerprint]
        members = group.members
            .filter { $0.fingerprint != ownFingerprint }
            .map { member in
                let pin = pinsByMember[member.fingerprint]
                var isCenter = false
                if case .member(let centered, _) = center {
                    isCenter = centered.memberFingerprint == member.fingerprint
                }
                return Member(
                    fingerprint: member.fingerprint,
                    nickname: pin?.nickname ?? member.nickname,
                    pin: pin,
                    position: isCenter ? nil : Self.position(
                        of: pin?.location,
                        precise: preciseFixes[member.fingerprint],
                        from: center
                    ),
                    isCenter: isCenter
                )
            }
            .sorted(by: Self.isListedBefore)
        let onDial = members.compactMap(\.position).filter { $0.direction != nil }
        reach = CrewRadarScale.reach(
            farthestMeters: onDial.map(\.meters).max() ?? 0,
            isPrecise: !onDial.isEmpty && onDial.allSatisfy(\.isPrecise)
        )
    }

    /// Ultra Wideband measures from this phone, so it counts only when the radar
    /// is centered on us. Without a direction of its own it keeps the GPS one.
    private static func position(
        of location: CrewLocationBeacon?,
        precise: UWBRangingSample?,
        from center: CrewRadarCenter?
    ) -> CrewRadarPosition? {
        let vector = location.flatMap { center?.vector(to: $0) }
        if let precise, center?.isOwn ?? true {
            return CrewRadarPosition(
                meters: Double(precise.distanceMeters),
                direction: precise.direction.map { .ahead($0.azimuthDegrees) }
                    ?? vector.map { .bearing($0.bearingDegrees) },
                isPrecise: true
            )
        }
        return vector.map {
            CrewRadarPosition(meters: $0.distanceMeters, direction: .bearing($0.bearingDegrees), isPrecise: false)
        }
    }

    private static func isListedBefore(_ lhs: Member, _ rhs: Member) -> Bool {
        func rank(_ member: Member) -> Int {
            switch member.urgentStatus {
            case .sos: return 0
            case .some: return 1
            case nil: break
            }
            if member.position != nil || member.isCenter { return 2 }
            return member.pin == nil ? 4 : 3
        }
        if rank(lhs) != rank(rhs) { return rank(lhs) < rank(rhs) }
        let meters = (lhs.position?.meters ?? 0, rhs.position?.meters ?? 0)
        if meters.0 != meters.1 { return meters.0 < meters.1 }
        let order = lhs.nickname.localizedCaseInsensitiveCompare(rhs.nickname)
        return order == .orderedSame ? lhs.fingerprint < rhs.fingerprint : order == .orderedAscending
    }

    /// The radar for VoiceOver: everyone on it, with distance and direction.
    func accessibilitySummary(heading: Double?) -> String {
        let located = members.filter { $0.position != nil || $0.isCenter }
        guard !located.isEmpty else {
            return [CrewRadarText.title, center.flatMap(CrewRadarText.centerNote), CrewRadarText.noPins]
                .compactMap { $0 }
                .joined(separator: ". ")
        }
        let summaries = located.map { member in
            var parts = [member.nickname]
            if member.isCenter { parts.append(CrewRadarText.isCenter) }
            if let position = member.position {
                parts.append(CrewRadarText.distance(position.meters, isPrecise: position.isPrecise))
                if let direction = position.directionName(heading: heading) { parts.append(direction) }
            }
            if let status = member.pin?.checkIn?.status { parts.append(CrewRadarText.status(status)) }
            return parts.joined(separator: ", ")
        }
        return ([CrewRadarText.title, center.flatMap(CrewRadarText.centerNote)].compactMap { $0 } + summaries)
            .joined(separator: ". ")
    }
}
