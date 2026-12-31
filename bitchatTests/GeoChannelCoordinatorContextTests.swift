//
// GeoChannelCoordinatorContextTests.swift
// bitchatTests
//
// Exercises `GeoChannelCoordinator` against a mock `GeoChannelContext` —
// proving the coordinator works without a `ChatViewModel`, following the
// `ChatDeliveryCoordinatorContextTests` exemplar.
//
// Scope note: the location/bookmark managers are real `LocationStateManager`
// instances backed by throwaway `UserDefaults` suites and mocked CoreLocation
// seams. `TorManager` has no test seam (private init singleton); sampling
// tests pin `TorManager.shared` to foreground (its default) so the
// begin-sampling branch is deterministic.
//

import Testing
import Combine
import Foundation
import CoreLocation
import Tor
@testable import bitchat

// MARK: - Mock Context

/// Lightweight stand-in for `GeoChannelContext` proving that
/// `GeoChannelCoordinator` is testable without a `ChatViewModel`.
@MainActor
private final class MockGeoChannelContext: GeoChannelContext {
    private(set) var switchedChannels: [ChannelID] = []
    private(set) var beginSamplingCalls: [[String]] = []
    private(set) var endSamplingCount = 0

    func switchLocationChannel(to channel: ChannelID) { switchedChannels.append(channel) }
    func beginGeohashSampling(for geohashes: [String]) { beginSamplingCalls.append(geohashes.sorted()) }
    func endGeohashSampling() { endSamplingCount += 1 }
}

// MARK: - CoreLocation Seams

private final class StubLocationManaging: LocationStateManaging {
    weak var delegate: CLLocationManagerDelegate?
    var desiredAccuracy: CLLocationAccuracy = 0
    var distanceFilter: CLLocationDistance = 0
    var authorizationStatus: CLAuthorizationStatus
    private(set) var stopUpdatingLocationCallCount = 0

    init(authorizationStatus: CLAuthorizationStatus = .denied) {
        self.authorizationStatus = authorizationStatus
    }

    func requestWhenInUseAuthorization() {}
    func requestLocation() {}
    func startUpdatingLocation() {}
    func stopUpdatingLocation() { stopUpdatingLocationCallCount += 1 }
}

private final class StubLocationGeocoder: LocationStateGeocoding {
    func cancelGeocode() {}
    func reverseGeocodeLocation(
        _ location: CLLocation,
        completionHandler: @escaping ([CLPlacemark]?, Error?) -> Void
    ) {
        completionHandler(nil, nil)
    }
}

// MARK: - Helpers

@MainActor
private func makeLocationManager(
    storage: UserDefaults? = nil,
    authorizationStatus: CLAuthorizationStatus = .denied,
    shouldInitializeCoreLocation: Bool = false
) -> LocationStateManager {
    let suiteName = TestEnvironment.scratchSuiteName("GeoChannelCoordinatorContextTests")
    let defaults = storage ?? UserDefaults(suiteName: suiteName)!
    if storage == nil {
        defaults.removePersistentDomain(forName: suiteName)
    }
    return LocationStateManager(
        storage: defaults,
        locationManager: StubLocationManaging(authorizationStatus: authorizationStatus),
        geocoder: StubLocationGeocoder(),
        shouldInitializeCoreLocation: shouldInitializeCoreLocation
    )
}

/// Polls until `condition` holds, letting main-actor tasks and main-queue
/// Combine hops drain in between.
@MainActor
private func waitUntil(
    timeout: TimeInterval = TestConstants.settleTimeout,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    await TestHelpers.waitUntil(condition, timeout: timeout)
}

// MARK: - Coordinator Tests Against Mock Context

/// Exercises `GeoChannelCoordinator` against `MockGeoChannelContext` with no
/// `ChatViewModel`.
struct GeoChannelCoordinatorContextTests {

    @Test @MainActor
    func start_publishesPersistedChannelAndEndsSamplingWithoutGeohashes() async throws {
        let suiteName = TestEnvironment.scratchSuiteName("GeoChannelCoordinatorContextTests")
        let storage = UserDefaults(suiteName: suiteName)!
        storage.removePersistentDomain(forName: suiteName)
        let persisted = ChannelID.location(GeohashChannel(level: .city, geohash: "u4pru"))
        storage.set(try JSONEncoder().encode(persisted), forKey: "locationChannel.selected")

        let locationManager = makeLocationManager(storage: storage)
        let context = MockGeoChannelContext()
        let coordinator = GeoChannelCoordinator(
            locationManager: locationManager,
            bookmarksStore: locationManager,
            torManager: TorManager.shared,
            context: context
        )
        defer { withExtendedLifetime(coordinator) {} }

        // The persisted selection is announced and, with no regional or
        // bookmarked geohashes, sampling ends rather than begins.
        #expect(await waitUntil { !context.switchedChannels.isEmpty && context.endSamplingCount > 0 })
        #expect(context.switchedChannels.allSatisfy { $0 == persisted })
        #expect(context.beginSamplingCalls.isEmpty)
    }

    @Test @MainActor
    func selectingChannel_propagatesSwitchToContext() async {
        let locationManager = makeLocationManager()
        let context = MockGeoChannelContext()
        let coordinator = GeoChannelCoordinator(
            locationManager: locationManager,
            bookmarksStore: locationManager,
            torManager: TorManager.shared,
            context: context
        )
        defer { withExtendedLifetime(coordinator) {} }

        #expect(await waitUntil { context.switchedChannels.contains(.mesh) })

        let target = ChannelID.location(GeohashChannel(level: .neighborhood, geohash: "u4pruydq"))
        locationManager.select(target)
        #expect(await waitUntil { context.switchedChannels.last == target })
    }

    @Test @MainActor
    func bookmarkChanges_beginAndEndGeohashSampling() async {
        TorManager.shared.setAppForeground(true)
        let locationManager = makeLocationManager()
        let context = MockGeoChannelContext()
        let coordinator = GeoChannelCoordinator(
            locationManager: locationManager,
            bookmarksStore: locationManager,
            torManager: TorManager.shared,
            context: context
        )

        // No geohashes yet: only end-sampling has run.
        #expect(await waitUntil { context.endSamplingCount > 0 })
        #expect(context.beginSamplingCalls.isEmpty)

        // Bookmarking a geohash starts sampling it.
        locationManager.toggleBookmark("u4pruydq")
        #expect(await waitUntil { context.beginSamplingCalls.last == ["u4pruydq"] })

        // Removing the last bookmark ends sampling again, and a manual
        // refresh keeps reporting the empty state.
        let endCountBeforeRemoval = context.endSamplingCount
        locationManager.toggleBookmark("u4pruydq")
        #expect(await waitUntil { context.endSamplingCount > endCountBeforeRemoval })

        let endCountBeforeRefresh = context.endSamplingCount
        coordinator.refreshSampling()
        #expect(await waitUntil { context.endSamplingCount > endCountBeforeRefresh })
    }

    @Test @MainActor
    func panicWipe_endsSamplingWithoutOpeningOldBookmarksAgain() async throws {
        TorManager.shared.setAppForeground(true)
        let locationManager = makeLocationManager()
        let context = MockGeoChannelContext()
        let coordinator = GeoChannelCoordinator(
            locationManager: locationManager,
            bookmarksStore: locationManager,
            torManager: TorManager.shared,
            context: context
        )
        defer { withExtendedLifetime(coordinator) {} }

        locationManager.toggleBookmark("dr5ru")
        locationManager.toggleBookmark("u4pru")
        #expect(await waitUntil { context.beginSamplingCalls.last == ["dr5ru", "u4pru"] })

        let beginCallsBeforeWipe = context.beginSamplingCalls.count
        let endCountBeforeWipe = context.endSamplingCount
        locationManager.panicWipe()

        // The wipe publishes the cleared channel list before the cleared
        // bookmarks. Sampling must end without opening the old cells again
        // (with Tor off that would dial their relays right after the wipe).
        #expect(await waitUntil { context.endSamplingCount > endCountBeforeWipe })
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(context.beginSamplingCalls.count == beginCallsBeforeWipe)
    }

    @Test @MainActor
    func regionalSamplingStopsAtCityPrecision() async {
        TorManager.shared.setAppForeground(true)
        let locationManager = makeLocationManager(
            authorizationStatus: .authorizedAlways,
            shouldInitializeCoreLocation: true
        )
        #expect(await waitUntil { locationManager.permissionState == .authorized })
        let context = MockGeoChannelContext()
        let coordinator = GeoChannelCoordinator(
            locationManager: locationManager,
            bookmarksStore: locationManager,
            torManager: TorManager.shared,
            context: context
        )
        defer { withExtendedLifetime(coordinator) {} }

        // A location fix yields all six channel levels…
        locationManager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 21.2850, longitude: -157.8357)]
        )
        #expect(await waitUntil {
            locationManager.availableChannels.contains { $0.level == .building }
        })
        let building = locationManager.availableChannels.first { $0.level == .building }!.geohash
        let neighborhood = locationManager.availableChannels.first { $0.level == .neighborhood }!.geohash
        let block = locationManager.availableChannels.first { $0.level == .block }!.geohash
        let coarseCount = GeohashChannelLevel.allCases.filter { $0.precision <= GeohashChannelLevel.city.precision }.count

        // …but passive sampling must stop at precision ≤ 5 (city) per
        // GeohashPresenceSpec — never passively sampling neighborhood,
        // ~153m block, or building cells while on Mesh.
        #expect(await waitUntil {
            (context.beginSamplingCalls.last?.count ?? 0) == coarseCount
        })
        #expect(context.beginSamplingCalls.allSatisfy {
            !$0.contains(building) && !$0.contains(block) && !$0.contains(neighborhood)
        })
    }

    @Test @MainActor
    func permissionRevocationEndsCachedRegionalSampling_butBookmarksRemainEligible() async {
        TorManager.shared.setAppForeground(true)
        let locationManager = makeLocationManager(
            authorizationStatus: .authorizedAlways,
            shouldInitializeCoreLocation: true
        )
        #expect(await waitUntil { locationManager.permissionState == .authorized })
        let context = MockGeoChannelContext()
        let coordinator = GeoChannelCoordinator(
            locationManager: locationManager,
            bookmarksStore: locationManager,
            torManager: TorManager.shared,
            context: context
        )
        defer { withExtendedLifetime(coordinator) {} }

        locationManager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 21.2850, longitude: -157.8357)]
        )
        let expectedSampledCount = GeohashChannelLevel.allCases.filter {
            $0.precision <= GeohashChannelLevel.city.precision
        }.count
        #expect(await waitUntil {
            context.beginSamplingCalls.last?.count == expectedSampledCount
        })
        let endCountBeforeRevocation = context.endSamplingCount

        locationManager.locationManager(CLLocationManager(), didChangeAuthorization: .denied)

        #expect(await waitUntil {
            locationManager.permissionState == .denied &&
            context.endSamplingCount > endCountBeforeRevocation
        })
        // Revocation also clears the cached channels; the coordinator's own
        // permission check would end sampling either way.
        #expect(locationManager.availableChannels.isEmpty)

        // A bookmark is an explicit remote scope and does not derive from
        // the now-revoked device location.
        locationManager.addBookmark("u4pru")
        #expect(await waitUntil { context.beginSamplingCalls.last == ["u4pru"] })
    }

    @Test @MainActor
    func releasedContext_isHeldWeaklyAndSafelyIgnored() async {
        let locationManager = makeLocationManager()
        var context: MockGeoChannelContext? = MockGeoChannelContext()
        let weakContext = { [weak context] in context }
        let coordinator = GeoChannelCoordinator(
            locationManager: locationManager,
            bookmarksStore: locationManager,
            torManager: TorManager.shared,
            context: context!
        )

        #expect(await waitUntil { context?.switchedChannels.isEmpty == false })

        // The coordinator must not keep the owner alive (it is owned by it).
        context = nil
        #expect(weakContext() == nil)

        // Events after the owner is gone are safely dropped.
        locationManager.select(.location(GeohashChannel(level: .city, geohash: "u4pru")))
        locationManager.toggleBookmark("u4pruydq")
        coordinator.refreshSampling()
        for _ in 0..<10 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    @Test @MainActor
    func startupSwitchesInitialLocationChannelOnceWithoutDuplicateEmission() async {
        let locationManager = makeLocationManager()
        let initial = ChannelID.location(GeohashChannel(level: .region, geohash: "sr"))
        locationManager.select(initial)
        #expect(await waitUntil { locationManager.selectedChannel == initial })
        let context = MockGeoChannelContext()
        let coordinator = GeoChannelCoordinator(
            locationManager: locationManager,
            bookmarksStore: locationManager,
            torManager: TorManager.shared,
            context: context
        )
        _ = coordinator

        #expect(await waitUntil { context.switchedChannels.count == 1 })
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(context.switchedChannels == [initial])
    }

    @Test @MainActor
    func channelSwitch_reconcilesSamplingForBookmarkedChannelWithoutLocationPermission() async {
        TorManager.shared.setAppForeground(true)
        let locationManager = makeLocationManager(authorizationStatus: .denied)
        let context = MockGeoChannelContext()
        let coordinator = GeoChannelCoordinator(
            locationManager: locationManager,
            bookmarksStore: locationManager,
            torManager: TorManager.shared,
            context: context
        )
        defer { withExtendedLifetime(coordinator) {} }

        #expect(await waitUntil { context.switchedChannels.contains(.mesh) })

        locationManager.addBookmark("u4pru")
        #expect(await waitUntil { context.beginSamplingCalls.last == ["u4pru"] })

        let callsBeforeOpen = context.beginSamplingCalls.count
        let bookmarked = ChannelID.location(GeohashChannel(level: .city, geohash: "u4pru"))
        locationManager.select(bookmarked)
        #expect(await waitUntil {
            context.switchedChannels.last == bookmarked &&
            context.beginSamplingCalls.count > callsBeforeOpen
        })

        // Leaving the bookmarked channel back to Mesh must reconcile sampling
        // immediately so the departed bookmark resumes background sampling
        // even without location permission or GPS updates.
        let callsBeforeReturn = context.beginSamplingCalls.count
        locationManager.select(.mesh)
        #expect(await waitUntil {
            context.switchedChannels.last == .mesh &&
            context.beginSamplingCalls.count > callsBeforeReturn &&
            context.beginSamplingCalls.last == ["u4pru"]
        })
    }

    @MainActor
    private func withAuthorizedCoordinator(
        initialMode: PrivacyMode = .everyday,
        body: @MainActor (
            UserDefaults,
            NotificationCenter,
            LocationStateManager,
            MockGeoChannelContext
        ) async -> Void
    ) async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let previousForeground = TorManager.shared.isForeground()
            TorManager.shared.setAppForeground(true)
            defer { TorManager.shared.setAppForeground(previousForeground) }
            let suiteName = "GeoChannelCoordinatorContextTests-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suiteName)!
            storage.removePersistentDomain(forName: suiteName)
            defer { storage.removePersistentDomain(forName: suiteName) }
            let notificationCenter = NotificationCenter()
            if initialMode != .everyday {
                PrivacyModeSettings.setMode(initialMode, in: storage, notificationCenter: notificationCenter)
            }
            let locationManager = makeLocationManager(
                storage: storage,
                authorizationStatus: .authorizedAlways,
                shouldInitializeCoreLocation: true
            )
            let authorized = await waitUntil { locationManager.permissionState == .authorized }
            #expect(authorized)
            let context = MockGeoChannelContext()
            let coordinator = GeoChannelCoordinator(
                locationManager: locationManager,
                bookmarksStore: locationManager,
                torManager: TorManager.shared,
                notificationCenter: notificationCenter,
                context: context
            )
            defer { withExtendedLifetime(coordinator) {} }
            #expect(await waitUntil { context.endSamplingCount >= 1 })
            await body(storage, notificationCenter, locationManager, context)
        }
    }

    @Test @MainActor
    func stealthMode_suppressesPassiveRegionalSamplingWhileKeepingSelectionAndBookmarks() async {
        await withAuthorizedCoordinator(initialMode: .stealth) { _, _, locationManager, context in
            let endCountBeforeFix = context.endSamplingCount
            locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 21.2850, longitude: -157.8357)]
            )
            let fixed = await waitUntil {
                locationManager.availableChannels.contains { $0.level == .building } &&
                context.endSamplingCount > endCountBeforeFix
            }
            #expect(fixed)

            let city = locationManager.availableChannels.first { $0.level == .city }!
            locationManager.select(.location(city))
            let switchedToCity = await waitUntil { context.switchedChannels.last == .location(city) }
            #expect(switchedToCity)

            locationManager.select(.mesh)
            let switchedToMesh = await waitUntil { context.switchedChannels.last == .mesh }
            #expect(switchedToMesh)
            let startedSampling = await TestHelpers.waitUntil(
                { !context.beginSamplingCalls.isEmpty },
                timeout: TestConstants.negativeWaitWindow
            )
            #expect(!startedSampling)
            #expect(context.beginSamplingCalls.isEmpty)

            locationManager.addBookmark("u4pru")
            #expect(await waitUntil { context.beginSamplingCalls.last == ["u4pru"] })
        }
    }

    @Test @MainActor
    func privacyModeTransitions_updateSamplingAndKeepMatchingBookmark() async {
        await withAuthorizedCoordinator { storage, notificationCenter, locationManager, context in
            locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 21.2850, longitude: -157.8357)]
            )
            #expect(await waitUntil {
                context.beginSamplingCalls.last == ["87", "87zc", "87zc0"]
            })

            // 0 bookmarks: Stealth ends passive regional sampling; Everyday restores it.
            let endCountBeforeStealth = context.endSamplingCount
            PrivacyModeSettings.setMode(.stealth, in: storage, notificationCenter: notificationCenter)
            #expect(await waitUntil { context.endSamplingCount > endCountBeforeStealth })

            let beginCountBeforeEveryday = context.beginSamplingCalls.count
            PrivacyModeSettings.setMode(.everyday, in: storage, notificationCenter: notificationCenter)
            #expect(await waitUntil {
                context.beginSamplingCalls.count > beginCountBeforeEveryday &&
                context.beginSamplingCalls.last == ["87", "87zc", "87zc0"]
            })

            // Bookmark matching current city ("87zc0") plus remote bookmark ("u4pru"):
            // Stealth drops only unbookmarked regional cells; Everyday restores all 4.
            locationManager.addBookmark("87zc0")
            locationManager.addBookmark("u4pru")
            #expect(await waitUntil {
                context.beginSamplingCalls.last == ["87", "87zc", "87zc0", "u4pru"]
            })

            PrivacyModeSettings.setMode(.stealth, in: storage, notificationCenter: notificationCenter)
            #expect(await waitUntil {
                context.beginSamplingCalls.last == ["87zc0", "u4pru"]
            })

            PrivacyModeSettings.setMode(.everyday, in: storage, notificationCenter: notificationCenter)
            #expect(await waitUntil {
                context.beginSamplingCalls.last == ["87", "87zc", "87zc0", "u4pru"]
            })
        }
    }

    @Test @MainActor
    func releasedCoordinator_isNotRetainedByPrivacyModeObserver() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "GeoChannelCoordinatorContextTests-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suiteName)!
            storage.removePersistentDomain(forName: suiteName)
            defer { storage.removePersistentDomain(forName: suiteName) }
            let notificationCenter = NotificationCenter()
            let locationManager = makeLocationManager(storage: storage)
            let context = MockGeoChannelContext()

            var coordinator: GeoChannelCoordinator? = GeoChannelCoordinator(
                locationManager: locationManager,
                bookmarksStore: locationManager,
                torManager: TorManager.shared,
                notificationCenter: notificationCenter,
                context: context
            )
            let weakCoordinator = { [weak coordinator] in coordinator }
            #expect(weakCoordinator() != nil)

            coordinator = nil
            #expect(weakCoordinator() == nil)

            let endCountBeforePost = context.endSamplingCount
            PrivacyModeSettings.setMode(.stealth, in: storage, notificationCenter: notificationCenter)
            let changed = await TestHelpers.waitUntil(
                { context.endSamplingCount != endCountBeforePost || !context.beginSamplingCalls.isEmpty },
                timeout: TestConstants.negativeWaitWindow
            )
            #expect(!changed)
        }
    }

    @Test @MainActor
    func offMainPrivacyModeNotification_updatesSamplingWithoutIsolationTrap() async {
        await withAuthorizedCoordinator { storage, notificationCenter, locationManager, context in
            locationManager.locationManager(
                CLLocationManager(),
                didUpdateLocations: [CLLocation(latitude: 21.2850, longitude: -157.8357)]
            )
            #expect(await waitUntil {
                context.beginSamplingCalls.last == ["87", "87zc", "87zc0"]
            })

            let endCountBeforeStealth = context.endSamplingCount
            storage.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    notificationCenter.post(name: PrivacyModeSettings.didChangeNotification, object: nil)
                    continuation.resume()
                }
            }
            #expect(await waitUntil { context.endSamplingCount > endCountBeforeStealth })

            let beginCountBeforeEveryday = context.beginSamplingCalls.count
            storage.set(PrivacyMode.everyday.rawValue, forKey: PrivacyModeSettings.modeKey)
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    notificationCenter.post(name: PrivacyModeSettings.didChangeNotification, object: nil)
                    continuation.resume()
                }
            }
            #expect(await waitUntil {
                context.beginSamplingCalls.count > beginCountBeforeEveryday &&
                context.beginSamplingCalls.last == ["87", "87zc", "87zc0"]
            })
        }
    }
}
