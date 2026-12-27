//
// CrewLocationSharerTests.swift
// bitchatTests
//
// The live location share: when pins go out and to whom, how long the crew keeps
// them, and how the location manager feeds the crew radar without feeding
// anything else.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CoreLocation
import Foundation
import Testing
@testable import bitchat

@MainActor
struct CrewLocationSharerTests {
    private let crewA = Data(repeating: 0xA1, count: 16)
    private let crewB = Data(repeating: 0xB2, count: 16)

    // MARK: - Sending

    @Test func aNewShareSendsItsFirstPinAtOnceAndThenEveryTenSeconds() {
        let context = SharerContext()
        context.radarStore.startSharing(for: .oneHour, with: crewA)
        context.sharer.update()
        #expect(context.sharer.health == .locating)
        #expect(context.sent.isEmpty)

        context.receiveFix()
        context.sharer.update()
        #expect(context.sharer.health == .live)
        #expect(context.sent.count == 1)
        #expect(context.sent.first?.beacon.batteryPercent == 80)
        #expect(context.sent.first?.beacon.ttlSeconds == 120)

        context.advance(by: 5)
        #expect(context.sent.count == 1)
        context.advance(by: 5)
        #expect(context.sent.count == 2)
    }

    @Test func aSecondCrewGetsItsPinWithoutWaiting() {
        let context = SharerContext()
        context.radarStore.startSharing(for: .oneHour, with: crewA)
        context.sharer.update()
        context.receiveFix()
        context.sharer.update()

        context.radarStore.startSharing(for: .threeHours, with: crewB)
        context.sharer.update()
        #expect(context.sent.contains { $0.groupID == crewB })
    }

    @Test func relaysGetAPinEveryThirtySecondsOnly() {
        let context = SharerContext()
        context.startLiveShare(with: crewA)
        for _ in 0..<6 { context.advance(by: 10) }
        #expect(context.sent.map(\.viaRelays) == [true, false, false, true, false, false, true])
    }

    @Test func relaysAreTriedAgainWithTheNextPinWhenTheyWereNotConnected() {
        let context = SharerContext()
        context.dispatch = CrewPinDispatch(isAccepted: true, sentOverRelays: false)
        context.startLiveShare(with: crewA)
        context.dispatch = CrewPinDispatch(isAccepted: true, sentOverRelays: true)
        context.advance(by: 10)
        context.advance(by: 10)
        #expect(context.sent.map(\.viaRelays) == [true, true, false])
    }

    @Test func pinsLeaveTheRadarWithinTwoMinutesAndNotLongAfterTheShareEnds() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let share = CrewShare(duration: .oneHour, startedAt: start)
        #expect(CrewLocationSharer.pinTTL(for: share, at: start) == 120)
        #expect(CrewLocationSharer.pinTTL(for: share, at: start.addingTimeInterval(3510)) == 90)
        #expect(CrewLocationSharer.pinTTL(for: share, at: start.addingTimeInterval(3599)) == CrewLocationBeacon.minTTLSeconds)
        #expect(CrewLocationSharer.pinTTL(for: CrewShare(duration: .untilStopped, startedAt: start), at: start) == 120)
    }

    @Test func stoppingEndsTrackingAndForgetsThePosition() {
        let context = SharerContext()
        context.startLiveShare(with: crewA)
        #expect(context.manager.isCrewTracking(.share))
        #expect(context.location.isBackgroundEnabled)

        context.radarStore.stopSharing(with: crewA)
        context.sharer.update()
        #expect(context.sharer.health == .idle)
        #expect(!context.manager.isCrewTracking(.share))
        #expect(!context.location.isBackgroundEnabled)
        #expect(!context.location.isUpdating)
        #expect(context.manager.latestCrewCoordinate == nil)

        let count = context.sent.count
        context.advance(by: 60)
        #expect(context.sent.count == count)
    }

    @Test func aShareEndsByItselfWhenItsTimeIsUp() {
        let context = SharerContext()
        context.startLiveShare(with: crewA)
        context.now = context.now.addingTimeInterval(3601)
        context.radarStore.pruneExpired()
        #expect(!context.radarStore.isSharingLocation(for: crewA))
        #expect(!context.manager.isCrewCoordinateCaptureEnabled)
        let count = context.sent.count
        context.receiveFix()
        context.sharer.update()
        #expect(context.sent.count == count)
        #expect(context.sharer.health == .idle)
    }

    @Test func choosingAnotherTimeStartsTheShareAgainAndStopAllEndsEveryShare() {
        let context = SharerContext()
        context.startLiveShare(with: crewA)
        context.now = context.now.addingTimeInterval(600)
        context.radarStore.startSharing(for: .threeHours, with: crewA)
        #expect(context.radarStore.share(with: crewA)?.startedAt == context.now)
        #expect(context.radarStore.share(with: crewA)?.endsAt == context.now.addingTimeInterval(3 * 3600))

        context.radarStore.startSharing(for: .untilStopped, with: crewB)
        #expect(context.sharer.needsNetwork)
        context.radarStore.stopAllSharing()
        #expect(!context.sharer.needsNetwork)
    }

    // MARK: - Health

    @Test func healthTellsWhyNoPinGoesOut() {
        let context = SharerContext()
        context.radarStore.startSharing(for: .untilStopped, with: crewA)
        context.sharer.update()
        #expect(context.sharer.health == .locating)
        context.now = context.now.addingTimeInterval(31)
        context.sharer.update()
        #expect(context.sharer.health == .noFix)

        context.dispatch = CrewPinDispatch()
        context.receiveFix()
        context.sharer.update()
        #expect(context.sharer.health == .notSent)

        context.location.authorizationStatus = .denied
        context.manager.locationManager(CLLocationManager(), didChangeAuthorization: .denied)
        context.sharer.update()
        #expect(context.sharer.health == .unavailable)
        #expect(context.radarStore.isSharingLocation(for: crewA))
    }

    @Test func anAreaInsteadOfAPositionIsNotShared() {
        let context = SharerContext(accuracy: .reducedAccuracy)
        context.radarStore.startSharing(for: .oneHour, with: crewA)
        context.receiveFix()
        context.sharer.update()
        #expect(context.sharer.health == .unavailable)
        #expect(context.sent.isEmpty)
    }

    @Test func anOldFixIsNotSentAsNew() {
        let context = SharerContext()
        context.radarStore.startSharing(for: .oneHour, with: crewA)
        context.sharer.update()
        context.receiveFix(age: 45)
        context.sharer.update()
        #expect(context.sent.isEmpty)
    }

    /// A phone lying still can stop getting fixes, and its pin must not vanish.
    @Test func aStalePositionIsRenewedOnlyWhileSharing() {
        let context = SharerContext()
        var requests = 0
        context.manager.requestCrewFix = { requests += 1 }
        context.manager.renewCrewFix()
        #expect(requests == 0)

        context.startLiveShare(with: crewA)
        let before = requests
        context.advance(by: 10)
        #expect(requests == before)
        context.now = context.now.addingTimeInterval(20)
        context.sharer.update()
        #expect(requests == before + 1)
    }

    // MARK: - Location manager

    @Test func anOpenRadarKeepsThePositionOnThisPhone() {
        let context = SharerContext()
        context.manager.beginCrewTracking(.radar)
        context.receiveFix()
        context.sharer.update()
        #expect(context.manager.freshCrewCoordinate(now: context.now) != nil)
        #expect(context.sent.isEmpty)
        #expect(!context.location.isBackgroundEnabled)

        context.manager.endCrewTracking(.radar)
        #expect(context.manager.latestCrewCoordinate == nil)
        #expect(!context.location.isUpdating)
    }

    @Test func closingTheRadarDoesNotStopTheShare() {
        let context = SharerContext()
        context.startLiveShare(with: crewA)
        context.manager.beginCrewTracking(.radar)
        context.manager.endCrewTracking(.radar)
        #expect(context.location.isUpdating)
        #expect(context.manager.latestCrewCoordinate != nil)
    }

    @Test func onlyAShareGoesOnInTheBackground() {
        let context = SharerContext()
        context.manager.beginCrewTracking(.radar)
        context.receiveFix()
        context.manager.endLiveRefreshForBackground()
        #expect(!context.location.isUpdating)
        #expect(context.manager.latestCrewCoordinate == nil)

        context.startLiveShare(with: crewA)
        context.manager.beginCrewTracking(.radar)
        context.manager.endLiveRefreshForBackground()
        #expect(context.location.isUpdating)
        #expect(context.location.isBackgroundEnabled)
        #expect(!context.manager.isCrewTracking(.radar))
    }

    @Test func aPhoneLyingStillKeepsGettingFixes() {
        let context = SharerContext()
        context.manager.beginCrewTracking(.share)
        #expect(context.location.distanceFilter == kCLDistanceFilterNone)
    }

    /// Reading the position for the crew must not send it to Apple's geocoder
    /// or start geohash work.
    @Test func crewFixesReachNeitherTheChannelsNorTheGeocoder() {
        let context = SharerContext()
        context.startLiveShare(with: crewA)
        context.receiveFix()
        #expect(context.manager.latestCrewCoordinate != nil)
        #expect(context.manager.availableChannels.isEmpty)
        #expect(context.geocoder.lookups == 0)
    }

    /// The store's timer never fires here, as on a phone that slept.
    @Test func aShareEndsOnTimeEvenWhenTheTimerIsLate() {
        let context = SharerContext()
        context.startLiveShare(with: crewA)
        context.now = context.now.addingTimeInterval(3_601)
        #expect(context.radarStore.share(with: crewA) == nil)
        #expect(!context.radarStore.isSharingLocation(for: crewA))

        context.sharer.update()
        #expect(context.sharer.health == .idle)
        #expect(!context.sharer.needsNetwork)
        #expect(context.radarStore.sharesByGroupID.isEmpty)
        #expect(!context.manager.isCrewCoordinateCaptureEnabled)
        #expect(!context.location.isUpdating)
    }

    @Test func aFixThatComesAfterTheShareStoppedIsDropped() {
        let context = SharerContext()
        context.startLiveShare(with: crewA)
        context.radarStore.stopSharing(with: crewA)
        context.sharer.update()

        context.receiveFix()
        context.manager.handleCrewFix([CLLocation(latitude: 37.7749, longitude: -122.4194)])
        #expect(context.manager.latestCrewCoordinate == nil)
        #expect(context.manager.availableChannels.isEmpty)
        #expect(context.geocoder.lookups == 0)
    }

    @Test func accessGrantedForTheRadarStartsNoGeohashWork() {
        let context = SharerContext(status: .notDetermined)
        context.radarStore.startSharing(for: .oneHour, with: crewA)
        context.manager.requestCrewAccess()
        context.changeAccess(to: .authorizedAlways)
        context.sharer.update()
        context.receiveFix()
        #expect(context.manager.latestCrewCoordinate != nil)
        #expect(context.manager.availableChannels.isEmpty)
        #expect(context.geocoder.lookups == 0)

        // A surface that asks for the channels still gets them.
        context.manager.refreshChannels()
        context.receiveFix()
        #expect(!context.manager.availableChannels.isEmpty)
        #expect(context.geocoder.lookups == 1)
    }

    @Test func accessGrantedForTheChannelsStillFillsThem() {
        let context = SharerContext(status: .notDetermined)
        context.manager.enableLocationChannels()
        context.changeAccess(to: .authorizedAlways)
        context.receiveFix()
        #expect(!context.manager.availableChannels.isEmpty)
    }

    @Test func turningOffPreciseLocationStopsReadingItUntilItIsBack() {
        let context = SharerContext()
        context.startLiveShare(with: crewA)
        context.manager.beginCrewTracking(.radar)
        let pins = context.sent.count

        context.changeAccess(to: .authorizedAlways, accuracy: .reducedAccuracy)
        #expect(!context.location.isUpdating)
        #expect(!context.location.isBackgroundEnabled)
        context.manager.beginCrewTracking(.radar)
        context.receiveFix()
        // A check-in would carry this.
        #expect(context.manager.freshCrewCoordinate(now: context.now) == nil)
        context.advance(by: 10)
        #expect(context.sharer.health == .unavailable)
        #expect(!context.sharer.needsNetwork)
        #expect(context.sent.count == pins)
        #expect(context.geocoder.lookups == 0)

        context.changeAccess(to: .authorizedAlways, accuracy: .fullAccuracy)
        context.sharer.update()
        context.receiveFix()
        context.sharer.update()
        #expect(context.sharer.health == .live)
        #expect(context.sent.count == pins + 1)
    }

    @Test func stealthModeStartsNoTracking() {
        let context = SharerContext()
        PrivacyModeSettings.setMode(.stealth, in: context.storage)
        context.manager.beginCrewTracking(.radar)
        #expect(!context.manager.isCrewTracking(.radar))
        #expect(!context.location.isUpdating)
    }
}

// MARK: - Radar store

@MainActor
struct CrewRadarStoreMergeTests {
    private let groupID = Data(repeating: 0xC3, count: 16)
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let beacon = CrewLocationBeacon(latitude: 37.77, longitude: -122.42, accuracyMeters: 5, ttlSeconds: 120)

    private func record(
        _ store: CrewRadarStore,
        _ member: String,
        location: CrewLocationBeacon? = nil,
        status: CrewCheckInStatus? = nil,
        at offset: TimeInterval
    ) {
        store.recordTelemetry(
            groupID: groupID,
            memberFingerprint: member,
            nickname: member,
            location: location,
            checkIn: status.map { CrewCheckInPayload(status: $0, batteryPercent: nil) },
            timestamp: base.addingTimeInterval(offset)
        )
    }

    private func group(_ members: [String]) -> BitchatGroup {
        BitchatGroup(
            groupID: groupID,
            name: "Crew",
            epoch: 1,
            members: members.map {
                GroupMember(fingerprint: $0, signingKey: Data(repeating: 1, count: 32), nickname: $0)
            },
            creatorFingerprint: members[0]
        )
    }

    /// With live pins every 10 seconds, a call for help that took longer to
    /// arrive is older than the last pin. It must not be dropped for that.
    @Test func aLateCallForHelpIsNotLostToANewerPin() {
        let now = base.addingTimeInterval(20)
        let store = CrewRadarStore(now: { now })
        record(store, "ada", location: beacon, at: 15)
        record(store, "ada", status: .sos, at: 5)
        let pin = store.activePins(for: groupID).first
        #expect(pin?.location == beacon)
        #expect(pin?.urgentStatus == .sos)

        record(store, "ada", status: .safe, at: 2)
        #expect(store.activePins(for: groupID).first?.urgentStatus == .sos)
    }

    @Test func urgentPinsAreOfOtherCurrentMembersAndTheLatestComesFirst() {
        let now = base.addingTimeInterval(60)
        let store = CrewRadarStore(now: { now })
        record(store, "me", status: .sos, at: 50)
        record(store, "ada", status: .needHelp, at: 10)
        record(store, "bo", status: .sos, at: 20)
        record(store, "cy", status: .safe, at: 30)
        record(store, "removed", status: .sos, at: 40)
        let urgent = store.urgentPins(for: group(["me", "ada", "bo", "cy"]), excluding: "me")
        #expect(urgent.map(\.memberFingerprint) == ["bo", "ada"])
    }
}

// MARK: - Test doubles

@MainActor
private final class SharerContext {
    struct Pin {
        let beacon: CrewLocationBeacon
        let groupID: Data
        let viaRelays: Bool
    }

    let storage: UserDefaults
    let location: FakeLocationManager
    let geocoder = FakeGeocoder()
    let manager: LocationStateManager
    private(set) var radarStore: CrewRadarStore!
    private(set) var sharer: CrewLocationSharer!
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var dispatch = CrewPinDispatch(isAccepted: true, sentOverRelays: true)
    private(set) var sent: [Pin] = []

    init(accuracy: CLAccuracyAuthorization = .fullAccuracy, status: CLAuthorizationStatus = .authorizedAlways) {
        storage = UserDefaults(suiteName: "CrewLocationSharerTests-\(UUID().uuidString)")!
        location = FakeLocationManager(accuracy: accuracy)
        location.authorizationStatus = status
        let manager = LocationStateManager(
            storage: storage,
            locationManager: location,
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )
        self.manager = manager
        radarStore = CrewRadarStore(
            now: { [unowned self] in now },
            sleepForInterval: { _ in try? await Task.sleep(for: .seconds(3600)) },
            onCoordinateCaptureChanged: { manager.setCrewCoordinateCaptureEnabled($0) }
        )
        sharer = CrewLocationSharer(
            radarStore: radarStore,
            locationManager: manager,
            batteryPercent: { 80 },
            now: { [unowned self] in now }
        )
        sharer.start(
            send: { [unowned self] beacon, groupID, viaRelays in
                sent.append(Pin(beacon: beacon, groupID: groupID, viaRelays: viaRelays))
                return dispatch
            },
            onChange: { _, _ in }
        )
    }

    func changeAccess(to status: CLAuthorizationStatus, accuracy: CLAccuracyAuthorization = .fullAccuracy) {
        location.authorizationStatus = status
        location.accuracyAuthorization = accuracy
        manager.locationManager(CLLocationManager(), didChangeAuthorization: status)
    }

    func startLiveShare(with groupID: Data) {
        radarStore.startSharing(for: .oneHour, with: groupID)
        sharer.update()
        receiveFix()
        sharer.update()
    }

    func receiveFix(age: TimeInterval = 0) {
        manager.locationManager(CLLocationManager(), didUpdateLocations: [
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
                altitude: 0,
                horizontalAccuracy: 5,
                verticalAccuracy: 5,
                timestamp: now.addingTimeInterval(-age)
            )
        ])
    }

    func advance(by seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
        receiveFix()
        sharer.update()
    }
}

private final class FakeLocationManager: LocationStateManaging {
    weak var delegate: CLLocationManagerDelegate?
    var desiredAccuracy: CLLocationAccuracy = 0
    var distanceFilter: CLLocationDistance = 0
    var authorizationStatus: CLAuthorizationStatus = .authorizedAlways
    var accuracyAuthorization: CLAccuracyAuthorization
    private(set) var isUpdating = false
    private(set) var isBackgroundEnabled = false

    init(accuracy: CLAccuracyAuthorization) { accuracyAuthorization = accuracy }

    func requestWhenInUseAuthorization() {}
    func requestLocation() {}
    func startUpdatingLocation() { isUpdating = true }
    func stopUpdatingLocation() { isUpdating = false }
    func setBackgroundUpdatesEnabled(_ enabled: Bool) { isBackgroundEnabled = enabled }
}

private final class FakeGeocoder: LocationStateGeocoding {
    private(set) var lookups = 0
    func cancelGeocode() {}
    func reverseGeocodeLocation(
        _: CLLocation,
        completionHandler _: @escaping @Sendable ([CLPlacemark]?, Error?) -> Void
    ) { lookups += 1 }
}
