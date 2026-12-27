import CoreLocation
import MapKit
import Observation
import XCTest
@testable import bitchat

@MainActor
final class LocationStateManagerTests: XCTestCase {
    func test_loadPersistedState_normalizesBookmarksAndRestoresTeleportedSelection() async throws {
        let storage = makeStorage()
        let selected = ChannelID.location(GeohashChannel(level: .city, geohash: "u4pru"))
        storage.set(try JSONEncoder().encode(selected), forKey: "locationChannel.selected")
        storage.set(try JSONEncoder().encode(["u4pru"]), forKey: "locationChannel.teleportedSet")
        storage.set(try JSONEncoder().encode(["#U4PRU", "u4pru", ""]), forKey: "locationChannel.bookmarks")

        let manager = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .denied),
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )

        let deniedLoaded = await waitUntil { manager.permissionState == .denied }
        XCTAssertTrue(deniedLoaded)
        XCTAssertEqual(manager.bookmarks, ["u4pru"])
        XCTAssertEqual(manager.selectedChannel, selected)
        let teleportedLoaded = await waitUntil { manager.teleported }
        XCTAssertTrue(teleportedLoaded)
    }

    func test_enableLocationChannels_requestsAuthorizationWhenStatusIsUndetermined() {
        let locationManager = MockLocationManager(authorizationStatus: .notDetermined)
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )

        manager.enableLocationChannels()

        XCTAssertEqual(locationManager.requestAuthorizationCallCount, 1)
        XCTAssertEqual(locationManager.requestLocationCallCount, 0)
    }

    func test_enableLocationChannels_requestsOneShotLocationWhenAuthorized() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )

        let authorizedLoaded = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorizedLoaded)

        manager.enableLocationChannels()

        XCTAssertEqual(locationManager.requestLocationCallCount, 1)
        XCTAssertEqual(manager.permissionState, .authorized)
    }

    func test_beginAndEndLiveRefresh_adjustLocationManagerMode() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )

        let authorizedLoaded = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorizedLoaded)

        manager.beginLiveRefresh()

        XCTAssertEqual(locationManager.startUpdatingLocationCallCount, 1)
        XCTAssertEqual(locationManager.requestLocationCallCount, 1)
        XCTAssertEqual(locationManager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
        XCTAssertEqual(locationManager.distanceFilter, TransportConfig.locationDistanceFilterLiveMeters)

        manager.endLiveRefresh()

        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, 1)
        XCTAssertEqual(locationManager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
        XCTAssertEqual(locationManager.distanceFilter, TransportConfig.locationDistanceFilterMeters)
    }

    func test_beginAndEndLiveRefresh_areOwnerKeyedAndIdempotentPerOwner() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )

        let authorizedLoaded = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorizedLoaded)

        // Repeated calls from the same owner (e.g. Crew Radar "Update Pin")
        // remain idempotent so a single endLiveRefresh releases that owner.
        manager.beginLiveRefresh(owner: "crewRadar")
        manager.beginLiveRefresh(owner: "crewRadar")
        XCTAssertEqual(locationManager.requestLocationCallCount, 2)

        manager.beginLiveRefresh(owner: "placesTab")
        XCTAssertTrue(locationManager.isUpdatingLocation)

        // Ending one owner must not stop live updates while another owner holds a lease.
        let stopsWhileHeld = locationManager.stopUpdatingLocationCallCount
        manager.endLiveRefresh(owner: "crewRadar")
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, stopsWhileHeld)
        XCTAssertTrue(locationManager.isUpdatingLocation)

        // Ending the last owner stops high-accuracy updates cleanly.
        manager.endLiveRefresh(owner: "placesTab")
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, stopsWhileHeld + 1)
        XCTAssertFalse(locationManager.isUpdatingLocation)
    }

    func test_locationLookupFailed_setsOnErrorAndClearsOnRetryOrFix() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let model = LocationChannelsModel(
            manager: manager,
            network: .shared,
            gateway: .shared
        )

        let authorizedLoaded = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorizedLoaded)
        XCTAssertFalse(manager.locationLookupFailed)
        XCTAssertFalse(model.locationLookupFailed)

        manager.locationManager(CLLocationManager(), didFailWithError: CLError(.locationUnknown))
        let failedMirrored = await waitUntil { manager.locationLookupFailed && model.locationLookupFailed }
        XCTAssertTrue(failedMirrored)

        manager.refreshChannels()
        let clearedOnRetry = await waitUntil { !manager.locationLookupFailed && !model.locationLookupFailed }
        XCTAssertTrue(clearedOnRetry)

        manager.locationManager(CLLocationManager(), didFailWithError: CLError(.locationUnknown))
        let failedAgain = await waitUntil { manager.locationLookupFailed }
        XCTAssertTrue(failedAgain)

        manager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 37.7749, longitude: -122.4194)]
        )
        let recoveredOnFix = await waitUntil {
            !manager.locationLookupFailed && !model.locationLookupFailed && !manager.availableChannels.isEmpty
        }
        XCTAssertTrue(recoveredOnFix)
    }

    func test_beginLiveRefresh_whileUpdatesRun_restartsThemForANewFix() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )

        let authorizedLoaded = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorizedLoaded)

        manager.beginLiveRefresh(owner: "crewRadar")
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, 0)

        // Crew Radar "Update Pin" on a still device: requestLocation() does
        // nothing while updates run, and the 10 m filter holds back fixes.
        // A stop before the start makes CoreLocation send a new first fix.
        manager.beginLiveRefresh(owner: "crewRadar")
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, 1)
        XCTAssertEqual(locationManager.startUpdatingLocationCallCount, 2)
        XCTAssertTrue(locationManager.isUpdatingLocation, "updates run again after the restart")
    }

    func test_permissionRevocation_endsLiveRefreshWithoutDiscardingExplicitState() async {
        let storage = makeStorage()
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let manager = LocationStateManager(
            storage: storage,
            locationManager: locationManager,
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        manager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 21.2850, longitude: -157.8357)]
        )
        let channelsLoaded = await waitUntil { !manager.availableChannels.isEmpty }
        XCTAssertTrue(channelsLoaded)
        manager.addBookmark("u4pru")
        manager.markTeleported(for: "9q8yy", true)
        manager.select(.location(GeohashChannel(level: .city, geohash: "9q8yy")))
        let teleported = await waitUntil { manager.teleported }
        XCTAssertTrue(teleported)

        manager.beginLiveRefresh()
        XCTAssertEqual(locationManager.startUpdatingLocationCallCount, 1)

        manager.locationManager(CLLocationManager(), didChangeAuthorization: .restricted)

        let restricted = await waitUntil { manager.permissionState == .restricted }
        XCTAssertTrue(restricted)
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, 1)
        XCTAssertEqual(locationManager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
        XCTAssertEqual(locationManager.distanceFilter, TransportConfig.locationDistanceFilterMeters)
        XCTAssertEqual(manager.availableChannels, [], "channels from the last fix go with the permission")
        XCTAssertEqual(manager.bookmarks, ["u4pru"])
        XCTAssertTrue(manager.teleported, "an explicit remote selection survives device revocation")
    }

    func test_permissionRevocation_forgetsTheLastFixUntilReauthorized() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let geocoder = MockLocationGeocoder()
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", locality: "Honolulu")])
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)
        let honolulu = CLLocation(latitude: 21.2850, longitude: -157.8357)

        manager.locationManager(CLLocationManager(), didUpdateLocations: [honolulu])
        let fixLoaded = await waitUntil {
            !manager.availableChannels.isEmpty && manager.locationNames[.city] == "Honolulu"
        }
        XCTAssertTrue(fixLoaded)

        // Another fix whose place-name lookup is still out when access goes.
        geocoder.holdsCompletions = true
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", locality: "Honolulu")])
        manager.locationManager(CLLocationManager(), didUpdateLocations: [honolulu])

        // CoreLocation updates its status before it tells the delegate.
        locationManager.authorizationStatus = .denied
        manager.locationManager(CLLocationManager(), didChangeAuthorization: .denied)

        let denied = await waitUntil { manager.permissionState == .denied }
        XCTAssertTrue(denied)
        XCTAssertEqual(manager.availableChannels, [])
        XCTAssertEqual(manager.locationNames, [:])

        // The lookup that outlasted the revocation lands, and a fix
        // CoreLocation had already queued arrives. That fix is not even
        // sent for geocoding.
        geocoder.completePending()
        manager.locationManager(CLLocationManager(), didUpdateLocations: [honolulu])
        XCTAssertEqual(geocoder.reverseRequests.count, 2)

        locationManager.authorizationStatus = .authorizedAlways
        manager.locationManager(CLLocationManager(), didChangeAuthorization: .authorizedAlways)

        let reauthorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(reauthorized)
        // Main-actor tasks run in order, so anything the late arrivals
        // queued has run by now: neither brought the last fix back.
        XCTAssertEqual(manager.availableChannels, [])
        XCTAssertEqual(manager.locationNames, [:])
        XCTAssertEqual(locationManager.requestLocationCallCount, 1, "access returning asks for a fresh fix")

        manager.locationManager(CLLocationManager(), didUpdateLocations: [honolulu])
        let channelsBack = await waitUntil {
            manager.availableChannels.count == GeohashChannelLevel.allCases.count
        }
        XCTAssertTrue(channelsBack)
    }

    func test_selectPlaceChannel_keepsSavedTeleportWhenModelMirrorLagsRevocation() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let model = LocationChannelsModel(manager: manager)
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        // A saved teleport mark for #9q, then a fix that also lists #9q.
        manager.markTeleported(for: "9q", true)
        let sanFrancisco = CLLocation(latitude: 37.7749, longitude: -122.4194)
        manager.locationManager(CLLocationManager(), didUpdateLocations: [sanFrancisco])
        let fixLoaded = await waitUntil { model.availableChannels.contains { $0.geohash == "9q" } }
        XCTAssertTrue(fixLoaded)

        // Open the bookmark in the hop after revocation empties the manager's
        // list, before the model's mirror follows and while it still lists #9q.
        let regionCell = GeohashChannel(level: .region, geohash: "9q")
        var mirrorStillListedCell = false
        withObservationTracking {
            _ = manager.availableChannels
        } onChange: {
            MainActor.assumeIsolated {
                mirrorStillListedCell = model.availableChannels.contains { $0.geohash == "9q" }
                model.selectPlaceChannel(regionCell)
            }
        }
        locationManager.authorizationStatus = .denied
        manager.locationManager(CLLocationManager(), didChangeAuthorization: .denied)

        let selected = await waitUntil {
            manager.permissionState == .denied && manager.selectedChannel == .location(regionCell)
        }
        XCTAssertTrue(selected)
        XCTAssertTrue(mirrorStillListedCell)
        // No regional fix is left, so the saved teleport mark must stay.
        XCTAssertTrue(manager.teleported)
    }

    func test_selectPlaceChannel_preservesTeleportedBookmarkAfterPermissionRevocation() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let model = LocationChannelsModel(manager: manager)
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        let honolulu = CLLocation(latitude: 21.2850, longitude: -157.8357)
        manager.locationManager(CLLocationManager(), didUpdateLocations: [honolulu])
        let fixLoaded = await waitUntil { !model.availableChannels.isEmpty }
        XCTAssertTrue(fixLoaded)

        let remoteChannel = GeohashChannel(level: .city, geohash: "u4pru")
        model.selectPlaceChannel(remoteChannel)
        let teleportedWhileAuthorized = await waitUntil {
            manager.selectedChannel == .location(remoteChannel) &&
            manager.teleported &&
            model.teleported
        }
        XCTAssertTrue(teleportedWhileAuthorized)

        // Revoke location access: availableChannels clears to [].
        locationManager.authorizationStatus = .denied
        manager.locationManager(CLLocationManager(), didChangeAuthorization: .denied)
        let revoked = await waitUntil {
            manager.permissionState == .denied && model.availableChannels.isEmpty
        }
        XCTAssertTrue(revoked)

        // Leave to mesh, then re-open the saved remote bookmark while unauthorized.
        model.select(.mesh)
        let onMesh = await waitUntil { manager.selectedChannel == .mesh && !manager.teleported }
        XCTAssertTrue(onMesh)

        model.selectPlaceChannel(remoteChannel)
        let stillTeleported = await waitUntil {
            manager.selectedChannel == .location(remoteChannel) &&
            manager.teleported &&
            model.teleported
        }
        XCTAssertTrue(stillTeleported)

        // Re-authorizing with a fix that matches the channel clears teleported.
        locationManager.authorizationStatus = .authorizedAlways
        manager.locationManager(CLLocationManager(), didChangeAuthorization: .authorizedAlways)
        let reauthorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(reauthorized)

        let localCoord = Geohash.decodeCenter("u4pru")
        manager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: localCoord.lat, longitude: localCoord.lon)]
        )
        let localFixLoaded = await waitUntil {
            model.availableChannels.contains { $0.geohash == "u4pru" }
        }
        XCTAssertTrue(localFixLoaded)

        model.selectPlaceChannel(remoteChannel)
        let clearedWhenLocal = await waitUntil { !manager.teleported && !model.teleported }
        XCTAssertTrue(clearedWhenLocal)
    }

    func test_teleport_staysTeleportedWhenModelMirrorLagsRevocation() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let model = LocationChannelsModel(manager: manager)
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        let sanFrancisco = CLLocation(latitude: 37.7749, longitude: -122.4194)
        manager.locationManager(CLLocationManager(), didUpdateLocations: [sanFrancisco])
        let fixLoaded = await waitUntil { model.availableChannels.contains { $0.geohash == "9q" } }
        XCTAssertTrue(fixLoaded)

        // Teleport in the hop after revocation empties the manager's list,
        // before the model's mirror follows and while it still lists #9q.
        var mirrorStillListedCell = false
        withObservationTracking {
            _ = manager.availableChannels
        } onChange: {
            MainActor.assumeIsolated {
                mirrorStillListedCell = model.availableChannels.contains { $0.geohash == "9q" }
                _ = model.teleport(to: "9q")
            }
        }
        locationManager.authorizationStatus = .denied
        manager.locationManager(CLLocationManager(), didChangeAuthorization: .denied)

        let regionCell = GeohashChannel(level: .region, geohash: "9q")
        let selected = await waitUntil {
            manager.permissionState == .denied && manager.selectedChannel == .location(regionCell)
        }
        XCTAssertTrue(selected)
        XCTAssertTrue(mirrorStillListedCell)
        // No regional fix is left, so the teleport must stay marked remote.
        XCTAssertTrue(manager.teleported)
    }

    func test_permissionRevocation_dropsPreRevocationNamesAfterRegrant() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let geocoder = MockLocationGeocoder()
        geocoder.holdsCompletions = true
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", locality: "Honolulu")])
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        let honolulu = CLLocation(latitude: 21.2850, longitude: -157.8357)
        manager.locationManager(CLLocationManager(), didUpdateLocations: [honolulu])
        let channelsLoaded = await waitUntil { !manager.availableChannels.isEmpty }
        XCTAssertTrue(channelsLoaded)

        // Revoke while the pre-revocation geocode is still pending.
        locationManager.authorizationStatus = .denied
        manager.locationManager(CLLocationManager(), didChangeAuthorization: .denied)
        let denied = await waitUntil { manager.permissionState == .denied }
        XCTAssertTrue(denied)
        XCTAssertEqual(manager.availableChannels, [])
        XCTAssertEqual(manager.locationNames, [:])

        // Re-grant before the old geocode returns.
        locationManager.authorizationStatus = .authorizedAlways
        manager.locationManager(CLLocationManager(), didChangeAuthorization: .authorizedAlways)
        let reauthorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(reauthorized)

        // Pre-revocation lookup lands while authorized again: must be dropped.
        geocoder.completePending()
        let settledNames = await waitUntil(timeout: TestConstants.negativeWaitWindow) {
            !manager.locationNames.isEmpty
        }
        XCTAssertFalse(settledNames)
        XCTAssertEqual(manager.locationNames, [:])

        // A post-regrant fix still populates fresh place names.
        geocoder.holdsCompletions = false
        geocoder.enqueue(placemarks: [makePlacemark(country: "Japan", locality: "Tokyo")])
        let tokyo = CLLocation(latitude: 35.6762, longitude: 139.6503)
        manager.locationManager(CLLocationManager(), didUpdateLocations: [tokyo])
        let freshLoaded = await waitUntil { manager.locationNames[.city] == "Tokyo" }
        XCTAssertTrue(freshLoaded)
    }

    func test_permissionRevocation_leavesBookmarkNameLookupRunning() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let geocoder = MockLocationGeocoder()
        geocoder.holdsCompletions = true
        geocoder.cancelEndsPendingLookups = true
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", administrativeArea: "California")])
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        // Bookmarks do not depend on location access, so revoking it must
        // not cancel the shared geocoder under a bookmark name lookup.
        manager.addBookmark("9q8")
        locationManager.authorizationStatus = .denied
        manager.locationManager(CLLocationManager(), didChangeAuthorization: .denied)
        let denied = await waitUntil { manager.permissionState == .denied }
        XCTAssertTrue(denied)

        geocoder.completePending()
        let named = await waitUntil { manager.bookmarkNames["9q8"] == "California" }
        XCTAssertTrue(named)
    }

    func test_didUpdateLocations_olderGeocodeDoesNotOverwriteNewerFixNames() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let geocoder = MockLocationGeocoder()
        geocoder.holdsCompletions = true
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", locality: "Honolulu")])
        geocoder.enqueue(placemarks: [makePlacemark(country: "Japan", locality: "Tokyo")])
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        manager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 21.2850, longitude: -157.8357)]
        )
        manager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 35.6762, longitude: 139.6503)]
        )

        // Newer lookup lands first, older lookup lands second and must be ignored.
        geocoder.completePendingReversed()
        let tokyoLoaded = await waitUntil { manager.locationNames[.city] == "Tokyo" }
        XCTAssertTrue(tokyoLoaded)
        let overwrittenByOlder = await waitUntil(timeout: TestConstants.negativeWaitWindow) {
            manager.locationNames[.city] == "Honolulu"
        }
        XCTAssertFalse(overwrittenByOlder)
        XCTAssertEqual(manager.locationNames[.city], "Tokyo")
    }

    func test_stealthMode_fixAfterMoveDropsOldPlaceNamesWithoutLookup() async {
        let storage = makeStorage()
        let geocoder = MockLocationGeocoder()
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", locality: "Honolulu")])
        let manager = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .authorizedAlways),
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        manager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 21.2850, longitude: -157.8357)]
        )
        let named = await waitUntil { manager.locationNames[.city] == "Honolulu" }
        XCTAssertTrue(named)

        PrivacyModeSettings.setMode(.stealth, in: storage, notificationCenter: NotificationCenter())
        let tokyo = CLLocation(latitude: 35.6762, longitude: 139.6503)
        let tokyoCity = Geohash.encode(
            latitude: tokyo.coordinate.latitude,
            longitude: tokyo.coordinate.longitude,
            precision: GeohashChannelLevel.city.precision
        )
        manager.locationManager(CLLocationManager(), didUpdateLocations: [tokyo])

        let movedAndUnnamed = await waitUntil {
            manager.availableChannels.contains { $0.geohash == tokyoCity } &&
            manager.locationNames.isEmpty
        }
        XCTAssertTrue(movedAndUnnamed, "Tokyo cells must not show Honolulu names")
        XCTAssertEqual(geocoder.reverseRequests.count, 1, "Stealth Mode must not look up the new fix")
    }

    func test_stealthMode_lookupStartedBeforeStealthDoesNotLandAfterNextFix() async {
        let storage = makeStorage()
        let geocoder = MockLocationGeocoder()
        geocoder.holdsCompletions = true
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", locality: "Honolulu")])
        let manager = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .authorizedAlways),
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        manager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 21.2850, longitude: -157.8357)]
        )
        PrivacyModeSettings.setMode(.stealth, in: storage, notificationCenter: NotificationCenter())
        manager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 35.6762, longitude: 139.6503)]
        )

        // The Honolulu lookup was still out when the Tokyo fix arrived.
        geocoder.completePending()
        let landed = await waitUntil(timeout: TestConstants.negativeWaitWindow) {
            manager.locationNames[.city] == "Honolulu"
        }
        XCTAssertFalse(landed)
        XCTAssertTrue(manager.locationNames.isEmpty)
    }

    func test_enableLocationChannels_deniedClearsCachedFixAndStopsLiveRefresh() async {
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let geocoder = MockLocationGeocoder()
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", locality: "Honolulu")])
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: locationManager,
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        manager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 21.2850, longitude: -157.8357)]
        )
        let loaded = await waitUntil {
            !manager.availableChannels.isEmpty && manager.locationNames[.city] == "Honolulu"
        }
        XCTAssertTrue(loaded)

        locationManager.authorizationStatus = .denied
        manager.enableLocationChannels()

        let cleared = await waitUntil {
            manager.permissionState == .denied &&
            manager.availableChannels.isEmpty &&
            manager.locationNames.isEmpty
        }
        XCTAssertTrue(cleared)
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, 1)
    }

    func test_didUpdateLocations_computesChannelsAndReverseGeocodesFriendlyNames() async {
        let geocoder = MockLocationGeocoder()
        geocoder.enqueue(
            placemarks: [
                makePlacemark(
                    country: "United States",
                    administrativeArea: "Hawaii",
                    locality: "Honolulu",
                    subLocality: "Waikiki",
                    name: "Hilton Hawaiian Village"
                )
            ]
        )
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: MockLocationManager(authorizationStatus: .authorizedAlways),
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )
        let location = CLLocation(latitude: 21.2850, longitude: -157.8357)

        manager.locationManager(CLLocationManager(), didUpdateLocations: [location])

        let channelsAndNamesLoaded = await waitUntil {
            manager.availableChannels.count == GeohashChannelLevel.allCases.count &&
            manager.locationNames[.city] == "Honolulu" &&
            manager.locationNames[.building] == "Hilton Hawaiian Village"
        }
        XCTAssertTrue(channelsAndNamesLoaded)
        XCTAssertEqual(geocoder.cancelCallCount, 1)
        XCTAssertEqual(geocoder.reverseRequests.count, 1)
        XCTAssertEqual(manager.availableChannels.map(\.geohash.count), GeohashChannelLevel.allCases.map(\.precision))
        XCTAssertEqual(manager.locationNames[.region], "United States")
        XCTAssertEqual(manager.locationNames[.province], "Hawaii")
        XCTAssertEqual(manager.locationNames[.city], "Honolulu")
        XCTAssertEqual(manager.locationNames[.neighborhood], "Waikiki")
        XCTAssertEqual(manager.locationNames[.block], "Waikiki")
        XCTAssertEqual(manager.locationNames[.building], "Hilton Hawaiian Village")
    }

    func test_selectingInRegionChannel_clearsTeleportedPersistence() async {
        let storage = makeStorage()
        let manager = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .authorizedAlways),
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let coordinate = CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194)
        let cityGeohash = Geohash.encode(
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            precision: GeohashChannelLevel.city.precision
        )
        let channel = GeohashChannel(level: .city, geohash: cityGeohash)

        manager.locationManager(CLLocationManager(), didUpdateLocations: [CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)])
        let channelAvailable = await waitUntil { manager.availableChannels.contains(channel) }
        XCTAssertTrue(channelAvailable)

        manager.markTeleported(for: cityGeohash, true)
        manager.select(.location(channel))

        let selectionSettled = await waitUntil {
            manager.selectedChannel == .location(channel) && !manager.teleported
        }
        XCTAssertTrue(selectionSettled)

        let reloaded = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .denied),
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )

        let reloadedDenied = await waitUntil { reloaded.permissionState == .denied }
        XCTAssertTrue(reloadedDenied)
        XCTAssertEqual(reloaded.selectedChannel, .location(channel))
        XCTAssertFalse(reloaded.teleported)
    }

    func test_loadPersistedState_migratesLowPrecisionBookmarkNamesOnce() throws {
        let storage = makeStorage()
        let staleNames = [
            "gc": "England",
            "u3": "Île-de-France",
            "u4pr": "Paris",
            "u4pruy": "Le Marais"
        ]
        storage.set(try JSONEncoder().encode(staleNames), forKey: "locationChannel.bookmarkNames")

        let migrated = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .denied),
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: false
        )

        XCTAssertNil(migrated.bookmarkNames["gc"])
        XCTAssertNil(migrated.bookmarkNames["u3"])
        XCTAssertEqual(migrated.bookmarkNames["u4pr"], "Paris")
        XCTAssertEqual(migrated.bookmarkNames["u4pruy"], "Le Marais")
        XCTAssertEqual(storage.integer(forKey: "locationChannel.bookmarkNamesSchemaVersion"), 1)

        let persistedData = try XCTUnwrap(storage.data(forKey: "locationChannel.bookmarkNames"))
        let persistedNames = try JSONDecoder().decode([String: String].self, from: persistedData)
        XCTAssertEqual(persistedNames, [
            "u4pr": "Paris",
            "u4pruy": "Le Marais"
        ])

        let correctedNames = [
            "gc": "United Kingdom",
            "u4pr": "Paris"
        ]
        storage.set(try JSONEncoder().encode(correctedNames), forKey: "locationChannel.bookmarkNames")

        let reloaded = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .denied),
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: false
        )

        XCTAssertEqual(reloaded.bookmarkNames["gc"], "United Kingdom")
        XCTAssertEqual(reloaded.bookmarkNames["u4pr"], "Paris")
    }

    func test_addBookmark_lowPrecisionPrefersCountryOverAdministrativeAreas() async {
        let geocoder = MockLocationGeocoder()
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", administrativeArea: "California")])
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", administrativeArea: "Nevada")])
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", administrativeArea: "California")])
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", administrativeArea: "Arizona")])
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", administrativeArea: "Nevada")])
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: MockLocationManager(authorizationStatus: .denied),
            geocoder: geocoder,
            shouldInitializeCoreLocation: false
        )

        manager.addBookmark("9q")

        let bookmarkResolved = await waitUntil { manager.bookmarkNames["9q"] == "United States" }
        XCTAssertTrue(bookmarkResolved)
        XCTAssertEqual(geocoder.reverseRequests.count, 5)
        XCTAssertEqual(manager.bookmarks, ["9q"])
    }

    func test_addBookmark_lowPrecisionFallsBackToDistinctAdministrativeAreas() async {
        let geocoder = MockLocationGeocoder()
        geocoder.enqueue(placemarks: [makePlacemark(administrativeArea: "California")])
        geocoder.enqueue(placemarks: [makePlacemark(administrativeArea: "Nevada")])
        geocoder.enqueue(placemarks: [makePlacemark(administrativeArea: "California")])
        geocoder.enqueue(placemarks: [makePlacemark(administrativeArea: "Arizona")])
        geocoder.enqueue(placemarks: [makePlacemark(administrativeArea: "Nevada")])
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: MockLocationManager(authorizationStatus: .denied),
            geocoder: geocoder,
            shouldInitializeCoreLocation: false
        )

        manager.addBookmark("9q")

        let bookmarkResolved = await waitUntil { manager.bookmarkNames["9q"] == "California and Nevada" }
        XCTAssertTrue(bookmarkResolved)
        XCTAssertEqual(geocoder.reverseRequests.count, 5)
    }

    func test_addBookmark_higherPrecisionStillPrefersAdministrativeArea() async {
        let geocoder = MockLocationGeocoder()
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", administrativeArea: "California")])
        let manager = LocationStateManager(
            storage: makeStorage(),
            locationManager: MockLocationManager(authorizationStatus: .denied),
            geocoder: geocoder,
            shouldInitializeCoreLocation: false
        )

        manager.addBookmark("9q8")

        let bookmarkResolved = await waitUntil { manager.bookmarkNames["9q8"] == "California" }
        XCTAssertTrue(bookmarkResolved)
        XCTAssertEqual(geocoder.reverseRequests.count, 1)
    }

    func test_resolveBookmarkName_unbookmarkedSelectedDestinationPopulatesInMemoryWithoutPersisting() async throws {
        let storage = makeStorage()
        let geocoder = MockLocationGeocoder()
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", administrativeArea: "California")])
        let manager = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .denied),
            geocoder: geocoder,
            shouldInitializeCoreLocation: false
        )

        let destination = GeohashChannel(level: .province, geohash: "9q8")
        manager.select(.location(destination))
        manager.resolveBookmarkNameIfNeeded(for: "9q8")

        let resolved = await waitUntil { manager.bookmarkNames["9q8"] == "California" }
        XCTAssertTrue(resolved)
        // Transient teleport destination names must not leak to UserDefaults.
        XCTAssertNil(storage.data(forKey: "locationChannel.bookmarkNames"))

        // Switching back to Mesh prunes the transient destination name.
        manager.select(.mesh)
        let pruned = await waitUntil { manager.selectedChannel == .mesh && manager.bookmarkNames["9q8"] == nil }
        XCTAssertTrue(pruned)
    }

    func test_resolveBookmarkName_unbookmarkedCompositeDestinationResolvesAndPromotesWhenBookmarked() async throws {
        let storage = makeStorage()
        let geocoder = MockLocationGeocoder()
        for _ in 0..<5 {
            geocoder.enqueue(placemarks: [makePlacemark(country: "Japan", administrativeArea: "Tokyo")])
        }
        let manager = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .denied),
            geocoder: geocoder,
            shouldInitializeCoreLocation: false
        )

        let destination = GeohashChannel(level: .region, geohash: "xn")
        manager.select(.location(destination))
        manager.resolveBookmarkNameIfNeeded(for: "xn")

        let resolved = await waitUntil { manager.bookmarkNames["xn"] == "Japan" }
        XCTAssertTrue(resolved)
        XCTAssertNil(storage.data(forKey: "locationChannel.bookmarkNames"))

        // Explicitly bookmarking the destination promotes its resolved name to storage.
        manager.addBookmark("xn")
        let persistedData = try XCTUnwrap(storage.data(forKey: "locationChannel.bookmarkNames"))
        let persistedNames = try JSONDecoder().decode([String: String].self, from: persistedData)
        XCTAssertEqual(persistedNames["xn"], "Japan")
    }

    func test_resolveBookmarkName_removedBookmarkInFlightIsDiscarded() async {
        let storage = makeStorage()
        let geocoder = MockLocationGeocoder()
        geocoder.holdsCompletions = true
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", administrativeArea: "California")])
        let manager = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .denied),
            geocoder: geocoder,
            shouldInitializeCoreLocation: false
        )

        manager.addBookmark("9q8")
        manager.removeBookmark("9q8")
        geocoder.completePending()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertNil(manager.bookmarkNames["9q8"])
        XCTAssertNil(storage.data(forKey: "locationChannel.bookmarkNames"))
    }

    private func makeStorage() -> UserDefaults {
        let suiteName = "LocationStateManagerTests-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName)!
        storage.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            storage.removePersistentDomain(forName: suiteName)
        }
        return storage
    }

    private func makePlacemark(
        country: String? = nil,
        administrativeArea: String? = nil,
        locality: String? = nil,
        subLocality: String? = nil,
        name: String? = nil
    ) -> CLPlacemark {
        var address: [String: Any] = [:]
        if let country {
            address["Country"] = country
        }
        if let administrativeArea {
            address["State"] = administrativeArea
        }
        if let locality {
            address["City"] = locality
        }
        if let subLocality {
            address["SubLocality"] = subLocality
        }
        if let name {
            address["Name"] = name
        }
        let placemark = MKPlacemark(
            coordinate: CLLocationCoordinate2D(latitude: 21.2850, longitude: -157.8357),
            addressDictionary: address
        )
        return CLPlacemark(placemark: placemark)
    }

    func test_freshCrewCoordinate_rejectsStaleFixAndAcceptsFreshFix() async {
        let storage = makeStorage()
        let manager = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .authorizedAlways),
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )
        manager.setCrewCoordinateCaptureEnabled(true)

        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)
        let loc = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
            altitude: 0,
            horizontalAccuracy: 12,
            verticalAccuracy: 12,
            timestamp: baseTime
        )
        manager.locationManager(CLLocationManager(), didUpdateLocations: [loc])
        let updated = await waitUntil { manager.latestCrewFixTimestamp == baseTime }
        XCTAssertTrue(updated)

        // Fresh within maxAge -> returned
        let fresh = manager.freshCrewCoordinate(maxAge: 120, now: baseTime.addingTimeInterval(30))
        XCTAssertNotNil(fresh)
        XCTAssertEqual(fresh?.accuracyMeters, 12)

        // Stale beyond maxAge -> rejected (nil) so stale coordinates are never re-broadcast as fresh
        let stale = manager.freshCrewCoordinate(maxAge: 120, now: baseTime.addingTimeInterval(180))
        XCTAssertNil(stale)
    }

    func test_crewCoordinateCapture_clearsCachedCoordinateAndDropsSubsequentFixesWhenDisabled() async {
        let storage = makeStorage()
        let manager = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .authorizedAlways),
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        manager.setCrewCoordinateCaptureEnabled(true)
        XCTAssertTrue(manager.isCrewCoordinateCaptureEnabled)

        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)
        let firstFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
            altitude: 0,
            horizontalAccuracy: 10,
            verticalAccuracy: 10,
            timestamp: baseTime
        )
        manager.locationManager(CLLocationManager(), didUpdateLocations: [firstFix])
        let captured = await waitUntil { manager.latestCrewFixTimestamp == baseTime }
        XCTAssertTrue(captured)
        XCTAssertNotNil(manager.freshCrewCoordinate(maxAge: 120, now: baseTime.addingTimeInterval(5)))

        manager.setCrewCoordinateCaptureEnabled(false)
        XCTAssertFalse(manager.isCrewCoordinateCaptureEnabled)
        XCTAssertNil(manager.freshCrewCoordinate(maxAge: 120, now: baseTime.addingTimeInterval(5)))
        let cleared = await waitUntil {
            manager.latestCrewCoordinate == nil
                && manager.latestCrewAccuracyMeters == nil
                && manager.latestCrewFixTimestamp == nil
        }
        XCTAssertTrue(cleared)

        let laterTime = baseTime.addingTimeInterval(15)
        let laterFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7800, longitude: -122.4100),
            altitude: 0,
            horizontalAccuracy: 8,
            verticalAccuracy: 8,
            timestamp: laterTime
        )
        manager.locationManager(CLLocationManager(), didUpdateLocations: [laterFix])
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(manager.latestCrewCoordinate)
        XCTAssertNil(manager.latestCrewFixTimestamp)
        XCTAssertNil(manager.freshCrewCoordinate(maxAge: 120, now: laterTime.addingTimeInterval(5)))
    }

    func test_crewRadarToggleSync_preservesCaptureWhileAnotherGroupSharesAndClearsOnLastOff() async {
        let storage = makeStorage()
        let manager = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .authorizedAlways),
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        let radarStore = CrewRadarStore(onCoordinateCaptureChanged: { enabled in
            manager.setCrewCoordinateCaptureEnabled(enabled)
        })
        let groupA = Data(repeating: 0x1A, count: 16)
        let groupB = Data(repeating: 0x2B, count: 16)

        CrewRadarSheetView.applyLocationSharingToggle(true, for: groupA, radarStore: radarStore, locationManager: manager)
        CrewRadarSheetView.applyLocationSharingToggle(true, for: groupB, radarStore: radarStore, locationManager: manager)
        XCTAssertTrue(manager.isCrewCoordinateCaptureEnabled)

        let baseTime = Date(timeIntervalSince1970: 1_800_000_100)
        let fix1 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194),
            altitude: 0,
            horizontalAccuracy: 12,
            verticalAccuracy: 12,
            timestamp: baseTime
        )
        manager.locationManager(CLLocationManager(), didUpdateLocations: [fix1])
        let firstCaptured = await waitUntil { manager.latestCrewFixTimestamp == baseTime }
        XCTAssertTrue(firstCaptured)

        // Turning off Group A must NOT disable coordinate capture or wipe the fix while Group B still shares.
        CrewRadarSheetView.applyLocationSharingToggle(false, for: groupA, radarStore: radarStore, locationManager: manager)
        XCTAssertFalse(radarStore.isSharingLocation(for: groupA))
        XCTAssertTrue(radarStore.isSharingLocation(for: groupB))
        XCTAssertTrue(manager.isCrewCoordinateCaptureEnabled)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNotNil(manager.latestCrewCoordinate)
        XCTAssertNotNil(manager.freshCrewCoordinate(maxAge: 120, now: baseTime.addingTimeInterval(10)))

        let secondTime = baseTime.addingTimeInterval(20)
        let fix2 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.7760, longitude: -122.4180),
            altitude: 0,
            horizontalAccuracy: 9,
            verticalAccuracy: 9,
            timestamp: secondTime
        )
        manager.locationManager(CLLocationManager(), didUpdateLocations: [fix2])
        let secondCaptured = await waitUntil { manager.latestCrewFixTimestamp == secondTime }
        XCTAssertTrue(secondCaptured)

        // Turning off Group B (the last sharing group) clears coordinates and stops capture.
        CrewRadarSheetView.applyLocationSharingToggle(false, for: groupB, radarStore: radarStore, locationManager: manager)
        XCTAssertTrue(radarStore.sharingGroupIDs.isEmpty)
        XCTAssertFalse(manager.isCrewCoordinateCaptureEnabled)
        XCTAssertNil(manager.freshCrewCoordinate(maxAge: 120, now: secondTime.addingTimeInterval(5)))
        let cleared = await waitUntil {
            manager.latestCrewCoordinate == nil
                && manager.latestCrewAccuracyMeters == nil
                && manager.latestCrewFixTimestamp == nil
        }
        XCTAssertTrue(cleared)
    }

    func test_stealthMode_injectedStorageDropsInFlightReverseGeocode() async {
        let storage = makeStorage()
        let geocoder = MockLocationGeocoder()
        geocoder.holdsCompletions = true
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", locality: "Honolulu")])
        let manager = LocationStateManager(
            storage: storage,
            locationManager: MockLocationManager(authorizationStatus: .authorizedAlways),
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )

        manager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 21.2850, longitude: -157.8357)]
        )
        XCTAssertEqual(geocoder.reverseRequests.count, 1)

        // Flip Stealth Mode only in the injected storage (not `.standard`) without
        // sending another fix so the completion Task's own Stealth check is exercised.
        PrivacyModeSettings.setMode(.stealth, in: storage, notificationCenter: NotificationCenter())
        geocoder.completePending()

        let populated = await waitUntil(timeout: TestConstants.negativeWaitWindow) {
            !manager.locationNames.isEmpty
        }
        XCTAssertFalse(populated, "In-flight reverse geocode must respect injected storage Stealth Mode")
        XCTAssertTrue(manager.locationNames.isEmpty)
    }

    func test_stealthModeActivated_stopsLiveRefreshAndAllowsRestartAfterEveryday() async {
        let storage = makeStorage()
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let geocoder = MockLocationGeocoder()
        geocoder.enqueue(placemarks: [makePlacemark(country: "United States", locality: "Honolulu")])
        let manager = LocationStateManager(
            storage: storage,
            locationManager: locationManager,
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        manager.setCrewCoordinateCaptureEnabled(true)
        manager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 21.2850, longitude: -157.8357)]
        )
        let loaded = await waitUntil {
            !manager.availableChannels.isEmpty &&
                manager.locationNames[.city] == "Honolulu" &&
                manager.latestCrewCoordinate != nil
        }
        XCTAssertTrue(loaded)

        manager.beginLiveRefresh(owner: "crewRadar")
        manager.beginLiveRefresh(owner: "placesTab")
        XCTAssertTrue(locationManager.isUpdatingLocation)
        XCTAssertEqual(locationManager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
        XCTAssertEqual(locationManager.distanceFilter, TransportConfig.locationDistanceFilterLiveMeters)

        let stopsBeforeStealth = locationManager.stopUpdatingLocationCallCount
        let startsBeforeStealth = locationManager.startUpdatingLocationCallCount

        storage.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        manager.handleStealthModeActivated()

        XCTAssertFalse(locationManager.isUpdatingLocation)
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, stopsBeforeStealth + 1)
        XCTAssertEqual(locationManager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
        XCTAssertEqual(locationManager.distanceFilter, TransportConfig.locationDistanceFilterMeters)
        XCTAssertFalse(manager.isCrewCoordinateCaptureEnabled)
        XCTAssertNil(manager.latestCrewCoordinate)
        XCTAssertTrue(manager.locationNames.isEmpty)
        XCTAssertFalse(manager.availableChannels.isEmpty)

        // Leaving Stealth Mode allows a fresh continuous start with no stale owner lease held.
        let stopsBeforeRestart = locationManager.stopUpdatingLocationCallCount
        storage.set(PrivacyMode.everyday.rawValue, forKey: PrivacyModeSettings.modeKey)
        manager.beginLiveRefresh(owner: "placesTab")
        XCTAssertTrue(locationManager.isUpdatingLocation)
        XCTAssertEqual(locationManager.startUpdatingLocationCallCount, startsBeforeStealth + 1)
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, stopsBeforeRestart)
        XCTAssertEqual(locationManager.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
        XCTAssertEqual(locationManager.distanceFilter, TransportConfig.locationDistanceFilterLiveMeters)

        manager.endLiveRefresh(owner: "placesTab")
        XCTAssertFalse(locationManager.isUpdatingLocation)
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, stopsBeforeRestart + 1)
    }

    func test_stealthModeActivated_withoutLiveOwners_preservesPendingOneShotRequest() async {
        let storage = makeStorage()
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let manager = LocationStateManager(
            storage: storage,
            locationManager: locationManager,
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        manager.refreshChannels()
        XCTAssertEqual(locationManager.requestLocationCallCount, 1)
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, 0)

        storage.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        manager.handleStealthModeActivated()

        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, 0)
        XCTAssertEqual(locationManager.requestLocationCallCount, 1)
        XCTAssertFalse(locationManager.isUpdatingLocation)
        XCTAssertEqual(locationManager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
        XCTAssertEqual(locationManager.distanceFilter, TransportConfig.locationDistanceFilterMeters)
    }

    func test_beginLiveRefresh_inStealthMode_usesOneShotAndStopsExistingUpdates() async {
        let storage = makeStorage()
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let manager = LocationStateManager(
            storage: storage,
            locationManager: locationManager,
            geocoder: MockLocationGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        storage.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        manager.beginLiveRefresh(owner: "crewRadar")

        XCTAssertEqual(locationManager.startUpdatingLocationCallCount, 0)
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, 0)
        XCTAssertFalse(locationManager.isUpdatingLocation)
        XCTAssertEqual(locationManager.requestLocationCallCount, 1)
        XCTAssertEqual(locationManager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
        XCTAssertEqual(locationManager.distanceFilter, TransportConfig.locationDistanceFilterMeters)

        // Returning to Everyday starts cleanly without retaining the Stealth-mode owner.
        storage.set(PrivacyMode.everyday.rawValue, forKey: PrivacyModeSettings.modeKey)
        let stopsBeforeEveryday = locationManager.stopUpdatingLocationCallCount
        manager.beginLiveRefresh(owner: "placesTab")
        XCTAssertTrue(locationManager.isUpdatingLocation)
        XCTAssertEqual(locationManager.startUpdatingLocationCallCount, 1)
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, stopsBeforeEveryday)
        XCTAssertEqual(locationManager.requestLocationCallCount, 2)

        // Flipping storage to Stealth without handleStealthModeActivated stops active updates on beginLiveRefresh.
        storage.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        manager.beginLiveRefresh(owner: "crewRadar")
        XCTAssertFalse(locationManager.isUpdatingLocation)
        XCTAssertEqual(locationManager.startUpdatingLocationCallCount, 1)
        XCTAssertEqual(locationManager.stopUpdatingLocationCallCount, stopsBeforeEveryday + 1)
        XCTAssertEqual(locationManager.requestLocationCallCount, 3)
        XCTAssertEqual(locationManager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
        XCTAssertEqual(locationManager.distanceFilter, TransportConfig.locationDistanceFilterMeters)

        // Returning to Everyday and releasing only the new owner stops updates because prior owners were cleared.
        storage.set(PrivacyMode.everyday.rawValue, forKey: PrivacyModeSettings.modeKey)
        manager.beginLiveRefresh(owner: "crewRadar")
        XCTAssertTrue(locationManager.isUpdatingLocation)
        manager.endLiveRefresh(owner: "crewRadar")
        XCTAssertFalse(locationManager.isUpdatingLocation)
    }

    func test_stealthModeActivated_withInFlightOffMainFix_keepsUpdatesStoppedAndDropsCrewFix() async {
        let storage = makeStorage()
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let geocoder = MockLocationGeocoder()
        let manager = LocationStateManager(
            storage: storage,
            locationManager: locationManager,
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )
        let authorized = await waitUntil { manager.permissionState == .authorized }
        XCTAssertTrue(authorized)

        manager.setCrewCoordinateCaptureEnabled(true)
        manager.beginLiveRefresh(owner: "crewRadar")
        XCTAssertTrue(locationManager.isUpdatingLocation)

        final class UncheckedManagerBox: @unchecked Sendable {
            let manager: LocationStateManager
            init(_ manager: LocationStateManager) { self.manager = manager }
        }
        let box = UncheckedManagerBox(manager)
        let tokyo = CLLocation(latitude: 35.6762, longitude: 139.6503)
        let tokyoCity = Geohash.encode(
            latitude: tokyo.coordinate.latitude,
            longitude: tokyo.coordinate.longitude,
            precision: GeohashChannelLevel.city.precision
        )

        // Enqueue the off-main delegate fix on a dedicated OS thread while holding
        // the main actor so its captured fence precedes Stealth activation.
        let enqueued = DispatchSemaphore(value: 0)
        let thread = Thread {
            box.manager.locationManager(CLLocationManager(), didUpdateLocations: [tokyo])
            enqueued.signal()
        }
        thread.start()
        XCTAssertEqual(enqueued.wait(timeout: .now() + TestConstants.settleTimeout), .success)

        storage.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        manager.handleStealthModeActivated()

        let fixProcessed = await waitUntil {
            manager.availableChannels.contains { $0.geohash == tokyoCity }
        }
        XCTAssertTrue(fixProcessed)
        XCTAssertFalse(locationManager.isUpdatingLocation)
        XCTAssertEqual(locationManager.desiredAccuracy, kCLLocationAccuracyHundredMeters)
        XCTAssertEqual(locationManager.distanceFilter, TransportConfig.locationDistanceFilterMeters)
        XCTAssertFalse(manager.isCrewCoordinateCaptureEnabled)
        XCTAssertNil(manager.latestCrewCoordinate)
        XCTAssertNil(manager.latestCrewAccuracyMeters)
        XCTAssertNil(manager.latestCrewFixTimestamp)
        XCTAssertTrue(manager.locationNames.isEmpty)
        XCTAssertTrue(geocoder.reverseRequests.isEmpty)
    }

    func test_concurrentOffMainDelegateAndMainActorMutations_areSafe() async {
        let storage = makeStorage()
        let locationManager = MockLocationManager(authorizationStatus: .authorizedAlways)
        let geocoder = MockLocationGeocoder()
        let manager = LocationStateManager(
            storage: storage,
            locationManager: locationManager,
            geocoder: geocoder,
            shouldInitializeCoreLocation: true
        )

        final class UncheckedManagerBox: @unchecked Sendable {
            let manager: LocationStateManager
            init(_ manager: LocationStateManager) { self.manager = manager }
        }
        let box = UncheckedManagerBox(manager)

        let bgDone = expectation(description: "off-main delegate callbacks completed")
        DispatchQueue.global(qos: .userInitiated).async {
            let cl = CLLocationManager()
            for idx in 0..<80 {
                let lat = 37.7 + Double(idx % 5) * 0.01
                let lon = -122.4 - Double(idx % 5) * 0.01
                box.manager.locationManager(cl, didUpdateLocations: [CLLocation(latitude: lat, longitude: lon)])
                if idx.isMultiple(of: 20) {
                    box.manager.locationManager(cl, didChangeAuthorization: .authorizedAlways)
                }
            }
            bgDone.fulfill()
        }

        for idx in 0..<60 {
            let gh = idx.isMultiple(of: 2) ? "9q8yy" : "u4pru"
            manager.toggleBookmark(gh)
            manager.markTeleported(for: gh, idx.isMultiple(of: 3))
            manager.select(idx.isMultiple(of: 2) ? .location(GeohashChannel(level: .city, geohash: gh)) : .mesh)
            manager.setCrewCoordinateCaptureEnabled(idx.isMultiple(of: 2))
            _ = manager.freshCrewCoordinate()
            manager.beginLiveRefresh(owner: "stress-\(idx % 3)")
            manager.endLiveRefresh(owner: "stress-\(idx % 3)")
        }

        await fulfillment(of: [bgDone], timeout: TestConstants.settleTimeout)
        // Drain any queued MainActor tasks spawned by off-main delegate trampolines.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }

        locationManager.authorizationStatus = .authorizedAlways
        manager.locationManager(CLLocationManager(), didChangeAuthorization: .authorizedAlways)
        manager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 37.7749, longitude: -122.4194)]
        )
        let settled = await waitUntil { manager.permissionState == .authorized && !manager.availableChannels.isEmpty }
        XCTAssertTrue(settled)
    }

    private func waitUntil(
        timeout: TimeInterval = TestConstants.settleTimeout,
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }
}

private final class MockLocationManager: LocationStateManaging {
    weak var delegate: CLLocationManagerDelegate?
    var desiredAccuracy: CLLocationAccuracy = 0
    var distanceFilter: CLLocationDistance = 0
    var authorizationStatus: CLAuthorizationStatus
    private(set) var requestAuthorizationCallCount = 0
    private(set) var requestLocationCallCount = 0
    private(set) var startUpdatingLocationCallCount = 0
    private(set) var stopUpdatingLocationCallCount = 0
    private(set) var isUpdatingLocation = false

    init(authorizationStatus: CLAuthorizationStatus) {
        self.authorizationStatus = authorizationStatus
    }

    func requestWhenInUseAuthorization() {
        requestAuthorizationCallCount += 1
    }

    func requestLocation() {
        requestLocationCallCount += 1
    }

    func startUpdatingLocation() {
        startUpdatingLocationCallCount += 1
        isUpdatingLocation = true
    }

    func stopUpdatingLocation() {
        stopUpdatingLocationCallCount += 1
        isUpdatingLocation = false
    }
}

private final class MockLocationGeocoder: LocationStateGeocoding {
    private struct Response {
        let placemarks: [CLPlacemark]?
        let error: Error?
    }

    private(set) var cancelCallCount = 0
    private(set) var reverseRequests: [CLLocation] = []
    /// When set, lookups wait for `completePending()`, as if still out on
    /// the network.
    var holdsCompletions = false
    /// When set, `cancelGeocode()` ends every held lookup at once with no
    /// placemarks and a `geocodeCanceled` error, as `CLGeocoder` does.
    var cancelEndsPendingLookups = false
    private struct PendingLookup {
        let complete: () -> Void
        let cancel: () -> Void
    }
    private var responses: [Response] = []
    private var pendingLookups: [PendingLookup] = []

    func enqueue(placemarks: [CLPlacemark]?, error: Error? = nil) {
        responses.append(Response(placemarks: placemarks, error: error))
    }

    func completePending() {
        let lookups = pendingLookups
        pendingLookups.removeAll()
        lookups.forEach { $0.complete() }
    }

    func completePendingReversed() {
        let lookups = pendingLookups
        pendingLookups.removeAll()
        lookups.reversed().forEach { $0.complete() }
    }

    func cancelGeocode() {
        cancelCallCount += 1
        guard cancelEndsPendingLookups else { return }
        let lookups = pendingLookups
        pendingLookups.removeAll()
        lookups.forEach { $0.cancel() }
    }

    func reverseGeocodeLocation(
        _ location: CLLocation,
        completionHandler: @escaping ([CLPlacemark]?, Error?) -> Void
    ) {
        reverseRequests.append(location)
        let response = responses.isEmpty ? Response(placemarks: nil, error: nil) : responses.removeFirst()
        let complete = { completionHandler(response.placemarks, response.error) }
        if holdsCompletions {
            pendingLookups.append(PendingLookup(
                complete: complete,
                cancel: { completionHandler(nil, CLError(.geocodeCanceled)) }
            ))
        } else {
            complete()
        }
    }
}
