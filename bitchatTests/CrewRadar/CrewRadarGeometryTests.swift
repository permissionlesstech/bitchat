//
// CrewRadarGeometryTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CoreLocation
import Foundation
import SwiftUI
import Testing
@testable import bitchat

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let me = CLLocationCoordinate2D(latitude: 37.7694, longitude: -122.4862)

/// A pin `north` and `east` meters from `me`.
private func pin(
    _ name: String,
    north: Double? = nil,
    east: Double = 0,
    status: CrewCheckInStatus? = nil,
    sentAt: Date = start
) -> CrewMemberPin {
    let location = north.map { north in
        CrewLocationBeacon(
            latitude: me.latitude + north / 111_195,
            longitude: me.longitude + east / (111_195 * cos(me.latitude * .pi / 180))
        )
    }
    return CrewMemberPin(
        memberFingerprint: "fp-\(name)",
        nickname: name,
        location: location,
        locationExpiresAt: location.map { _ in sentAt.addingTimeInterval(120) },
        checkIn: status.map { CrewCheckInPayload(status: $0, batteryPercent: nil) },
        checkInExpiresAt: status.map { _ in sentAt.addingTimeInterval(1800) },
        updatedAt: sentAt,
        locationSentAt: location.map { _ in sentAt },
        checkInSentAt: status.map { _ in sentAt }
    )
}

private func scene(
    _ names: [String],
    pins: [CrewMemberPin],
    ownPosition: CLLocationCoordinate2D? = me,
    preciseFixes: [String: UWBRangingSample] = [:]
) -> CrewRadarScene {
    CrewRadarScene(
        group: BitchatGroup(
            groupID: Data(repeating: 7, count: 16),
            name: "crew",
            epoch: 1,
            members: (["me"] + names).map {
                GroupMember(fingerprint: "fp-\($0)", signingKey: Data(repeating: 1, count: 32), nickname: $0)
            },
            creatorFingerprint: "fp-me"
        ),
        ownFingerprint: "fp-me",
        pins: pins,
        ownPosition: ownPosition,
        preciseFixes: preciseFixes
    )
}

private func preciseFix(_ meters: Float, azimuth: Float?) -> UWBRangingSample {
    UWBRangingSample(
        peerID: PeerID(str: "0011223344556677"),
        distanceMeters: meters,
        direction: azimuth.map {
            UWBDirectionVector(x: sin($0 * .pi / 180), z: -cos($0 * .pi / 180))
        },
        timestamp: start
    )
}

struct CrewRadarCenterTests {
    @Test func centersOnUsWithoutSharing() {
        let center = CrewRadarCenter.choose(ownFingerprint: "fp-me", ownPosition: me, pins: [pin("sol", north: 100)])
        #expect(center == .own(latitude: me.latitude, longitude: me.longitude, isShared: false))
        #expect(center.flatMap(CrewRadarText.centerNote) == "Centered on you · not shared")
    }

    @Test func saysSharedAsLongAsTheCrewHasOurPin() {
        let center = CrewRadarCenter.choose(ownFingerprint: "fp-me", ownPosition: me, pins: [pin("me", north: 5)])
        #expect(center == .own(latitude: me.latitude, longitude: me.longitude, isShared: true))
    }

    @Test func withoutOurPositionCentersOnWhoeverNeedsHelpMost() {
        let pins = [
            pin("linus", north: 10),
            pin("sol", north: 100, status: .needHelp, sentAt: start.addingTimeInterval(60)),
            pin("juniper", north: 200, status: .sos)
        ]
        let center = CrewRadarCenter.choose(ownFingerprint: "fp-me", ownPosition: nil, pins: pins)
        guard case .member(let member, _) = center else {
            Issue.record("Not centered on a member: \(String(describing: center))")
            return
        }
        #expect(member.nickname == "juniper")
    }

    @Test func withoutOurPositionCentersOnTheMiddleAcrossTheAntimeridian() {
        func at(_ longitude: Double, _ name: String) -> CrewMemberPin {
            CrewMemberPin(
                memberFingerprint: name, nickname: name,
                location: CrewLocationBeacon(latitude: 0, longitude: longitude),
                locationExpiresAt: start, checkIn: nil, checkInExpiresAt: nil, updatedAt: start
            )
        }
        let center = CrewRadarCenter.choose(ownFingerprint: "fp-me", ownPosition: nil, pins: [at(179, "a"), at(-179, "b")])
        guard case .middle(let latitude, let longitude) = center else {
            Issue.record("Not centered on the middle: \(String(describing: center))")
            return
        }
        #expect(abs(latitude) < 0.001)
        #expect(abs(abs(longitude) - 180) < 0.001)
    }

    @Test func showsNothingWithoutAnyPosition() {
        #expect(CrewRadarCenter.choose(ownFingerprint: "fp-me", ownPosition: nil, pins: [pin("sol", status: .safe)]) == nil)
    }
}

struct CrewRadarScaleTests {
    @Test(arguments: [(0.0, 60.0), (50, 60), (55, 150), (240, 300), (1_000, 1_500), (20_000_000, 21_000_000)])
    func reachesALittleBeyondTheFarthest(farthest: Double, reach: Double) {
        #expect(CrewRadarScale.reach(farthestMeters: farthest) == reach)
    }

    @Test func zoomsInOnlyForPreciseDistances() {
        #expect(CrewRadarScale.reach(farthestMeters: 2.4, isPrecise: true) == 3)
        #expect(CrewRadarScale.reach(farthestMeters: 2.4) == 60)
    }

    @Test func ringsAreEvenlySpacedRoundDistances() {
        #expect(CrewRadarScale.ringMeters(reach: 300) == [100, 200, 300])
    }
}

struct CrewHeadingTests {
    @Test func turnsTheShortestWay() {
        #expect(CrewHeading.shortestTurn(from: 350, to: 10) == 20)
        #expect(CrewHeading.shortestTurn(from: 10, to: 350) == -20)
        #expect(CrewHeading.normalize(-30) == 330)
    }

    @Test func smoothsAcrossNorth() {
        #expect(abs(CrewHeading.smooth(previous: 350, reading: 10) - 354) < 0.001)
        #expect(CrewHeading.smooth(previous: nil, reading: 370) == 10)
    }

    @Test @MainActor func smallChangesDoNotRedraw() {
        let provider = CrewHeadingProvider()
        provider.take(90)
        #expect(provider.heading == 90)
        provider.take(91)
        #expect(provider.heading == 90)
        // They add up, though: a slow turn is followed.
        for _ in 0..<20 { provider.take(100) }
        #expect(abs((provider.heading ?? 0) - 100) < 1)
    }

    @Test func turnsWithThePhoneOrStaysNorthUp() {
        let east = CrewRadarPosition(meters: 10, direction: .bearing(90), isPrecise: false)
        let ahead = CrewRadarPosition(meters: 2, direction: .ahead(30), isPrecise: true)
        let turning = CrewRadarOrientation(heading: 90, turnsWithPhone: true)
        let northUp = CrewRadarOrientation(heading: 90, turnsWithPhone: false)
        #expect(turning.onScreen(east) == 0)
        #expect(northUp.onScreen(east) == 90)
        // Ultra Wideband measures from the phone, not from north.
        #expect(turning.onScreen(ahead) == 30)
        #expect(northUp.onScreen(ahead) == 120)
        #expect(CrewRadarOrientation(heading: nil, turnsWithPhone: true).onScreen(east) == 90)
        #expect(ahead.directionName(heading: nil) == nil)
        #expect(ahead.directionName(heading: 90) == "southeast")
    }
}

struct CrewRadarSceneTests {
    @Test func listsUsOnceAndEveryoneElseByUrgencyThenDistance() {
        let scene = scene(
            ["far", "silent", "near", "helpless", "drowning"],
            pins: [
                pin("me", north: 0),
                pin("far", north: 250),
                pin("near", north: 50),
                pin("helpless", north: 400, status: .needHelp),
                pin("drowning", north: 900, status: .sos)
            ]
        )
        #expect(scene.members.map(\.nickname) == ["drowning", "helpless", "near", "far", "silent"])
        #expect(scene.ownPin?.memberFingerprint == "fp-me")
        #expect(scene.urgent.count == 2)
        #expect(scene.reach == 1_500)
    }

    @Test func distanceAndBearingAreFromUs() throws {
        let scene = scene(["sol"], pins: [pin("sol", north: -100, east: 100)])
        let position = try #require(scene.members.first?.position)
        #expect(abs(position.meters - 141.4) < 1)
        #expect(position.directionName(heading: nil) == "southeast")
    }

    @Test func preciseFixReplacesTheGPSDistance() throws {
        let scene = scene(
            ["linus"],
            pins: [pin("linus", north: 40)],
            preciseFixes: ["fp-linus": preciseFix(2.4, azimuth: 40)]
        )
        let position = try #require(scene.members.first?.position)
        #expect(position.isPrecise)
        #expect(scene.reach == 3)
        #expect(CrewRadarText.distance(position.meters, isPrecise: true) == "2.4 m")
    }

    @Test func preciseDistanceWithoutADirectionKeepsTheGPSBearing() throws {
        let scene = scene(
            ["linus"],
            pins: [pin("linus", north: 40)],
            preciseFixes: ["fp-linus": preciseFix(2.4, azimuth: nil)]
        )
        let bearing = try #require(scene.members.first?.position?.bearing(heading: nil))
        #expect(CrewHeading.shortestTurn(from: 0, to: bearing).magnitude < 0.01)
    }

    @Test func preciseFixWorksWithoutAnyPositionOfOurs() {
        let scene = scene(
            ["linus", "sol"],
            pins: [pin("sol", north: 40)],
            ownPosition: nil,
            preciseFixes: ["fp-linus": preciseFix(2.4, azimuth: 40)]
        )
        #expect(scene.center == .phone)
        #expect(scene.members.first { $0.nickname == "linus" }?.position != nil)
        // There is no telling where sol is from here.
        #expect(scene.members.first { $0.nickname == "sol" }?.position == nil)
    }

    @Test @MainActor func noteSaysWhoIsMissing() {
        #expect(CrewRadarSheetView.note(for: scene(["sol"], pins: []), isLocating: false)
            == "Centered on you · not shared\nNo one else is sharing yet.")
        #expect(CrewRadarSheetView.note(for: scene(["sol"], pins: [pin("me", north: 0), pin("sol", north: 9)]), isLocating: false) == nil)
        #expect(CrewRadarSheetView.note(for: scene(["sol"], pins: [], ownPosition: nil), isLocating: true)
            == "Finding your location…\nNo one else is sharing yet.")
    }

    @Test @MainActor func offersToShareOnlyAfterACallForHelpWithoutLocation() {
        let help = pin("me", status: .needHelp)
        #expect(CrewRadarSheetView.offersShare(ownPin: help, isSharing: false, isStealthMode: false))
        #expect(!CrewRadarSheetView.offersShare(ownPin: help, isSharing: true, isStealthMode: false))
        #expect(!CrewRadarSheetView.offersShare(ownPin: help, isSharing: false, isStealthMode: true))
        #expect(!CrewRadarSheetView.offersShare(ownPin: pin("me", status: .safe), isSharing: false, isStealthMode: false))
    }
}

struct CrewRadarLayoutTests {
    private let bounds = CGRect(x: 0, y: 0, width: 300, height: 300)

    private func place(_ anchors: [CGPoint], previous: [CrewRadarLayout.Slot?] = []) -> [(slot: CrewRadarLayout.Slot, rect: CGRect)] {
        CrewRadarLayout.placeLabels(
            anchors.map { .init(anchor: $0, markerRadius: 15, size: CGSize(width: 50, height: 16)) },
            obstacles: anchors.map { .init(center: $0, radius: 15) },
            bounds: bounds,
            gap: 4,
            previous: previous
        )
    }

    @Test func namesGoBelowWhenThereIsRoom() {
        #expect(place([CGPoint(x: 150, y: 150)]).first?.slot == .below)
    }

    @Test func namesKeepClearOfMarkersAndOfEachOther() {
        let anchors = [CGPoint(x: 150, y: 150), CGPoint(x: 150, y: 182), CGPoint(x: 185, y: 150)]
        let labels = place(anchors)
        for (index, label) in labels.enumerated() {
            #expect(bounds.contains(label.rect))
            for other in labels[(index + 1)...] { #expect(!label.rect.intersects(other.rect)) }
            for anchor in anchors {
                #expect(!label.rect.contains(anchor))
            }
        }
    }

    @Test func namesStayWhereTheyWere() {
        #expect(place([CGPoint(x: 150, y: 150)], previous: [.left]).first?.slot == .left)
    }

    @Test func namesStayOnTheRadar() {
        for corner in [CGPoint(x: 5, y: 5), CGPoint(x: 295, y: 295)] {
            #expect(place([corner]).allSatisfy { bounds.contains($0.rect) })
        }
    }

    @Test func ringDistancesAvoidMarkers() {
        let center = CGPoint(x: 150, y: 150)
        let angle = CrewRadarLayout.ringLabelAngle(
            rects: { [CrewRadarLayout.ringLabelRect(center: center, distance: 80, angle: $0, size: CGSize(width: 30, height: 12), gap: 3)] },
            obstacles: [.init(center: CrewRadarLayout.point(from: center, distance: 90, angle: 135), radius: 20)],
            labels: [],
            bounds: bounds,
            previous: nil
        )
        #expect(angle == 45)
    }
}

struct CrewRadarSweepTests {
    @Test func beamGoesRoundOnceInEightSeconds() {
        #expect(CrewRadarSweep.beam(at: 0) == 40)
        #expect(abs(CrewRadarSweep.beam(at: 2) - 130) < 0.001)
        #expect(abs(CrewRadarSweep.beam(at: 8) - 40) < 0.001)
    }

    @Test func pingsOnlyWhatTheBeamHasPassed() throws {
        #expect(CrewRadarSweep.secondsSincePassing(130, at: 1) == nil)
        let since = try #require(CrewRadarSweep.secondsSincePassing(130, at: 3))
        #expect(abs(since - 1) < 0.001)
    }

    @Test func pingsFadeOut() {
        #expect(CrewRadarSweep.rings(since: 0.1).count == 1)
        #expect(CrewRadarSweep.rings(since: 0.5).count == 2)
        #expect(CrewRadarSweep.rings(since: CrewRadarSweep.pingSeconds).isEmpty)
    }
}

struct CrewRadarGlideTests {
    /// The two ways SwiftUI may work out a step on the way.
    @Test func newcomersAppearInPlace() {
        let from = CrewRadarGlide(points: ["a": .zero, "gone": CGPoint(x: 1, y: 1)])
        let to = CrewRadarGlide(points: ["a": CGPoint(x: 1, y: 0), "new": CGPoint(x: 0, y: 1)])
        var step = to - from
        step.scale(by: 0.5)
        #expect((from + step).points["a"] == CGPoint(x: 0.5, y: 0))
        #expect((from + step).points["new"] == nil)
        #expect((to - step).points["a"] == CGPoint(x: 0.5, y: 0))
    }
}

/// The expected texts are English.
@Suite(.enabled(if: Locale.current.language.languageCode == .english))
struct CrewRadarTextTests {
    @Test func timeLeftCountsDown() {
        let share = CrewShare(duration: .threeHours, startedAt: start)
        #expect(CrewRadarText.timeLeft(of: share, at: start) == "3 hr left")
        #expect(CrewRadarText.timeLeft(of: share, at: start.addingTimeInterval(3 * 3600 - 52 * 60)) == "52 min left")
        #expect(CrewRadarText.timeLeft(of: share, at: start.addingTimeInterval(3 * 3600)) == "1 min left")
        #expect(CrewRadarText.timeLeft(of: CrewShare(duration: .untilStopped, startedAt: start), at: start) == "Until I stop")
    }

    @Test func distancesAreShort() {
        #expect(CrewRadarText.distance(181.4) == "181 m")
        #expect(CrewRadarText.distance(999.7) == "1.0 km")
        #expect(CrewRadarText.distance(23_400) == "23 km")
        #expect(CrewRadarText.ringDistance(500) == "500 m")
        #expect(CrewRadarText.ringDistance(1_000) == "1 km")
        #expect(CrewRadarText.accuracy(10) == "±10 m")
    }

    @Test func timeAgoStartsWithNow() {
        #expect(CrewRadarText.timeAgo(start, at: start.addingTimeInterval(20)) == "now")
        #expect(CrewRadarText.timeAgo(start, at: start.addingTimeInterval(200)).hasPrefix("3 min"))
    }
}
