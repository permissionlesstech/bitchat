//
// CrewShareBackgroundTests.swift
// bitchatTests
//
// What a live location share does on iOS while the app is in the background: it
// keeps the network, and shows a Live Activity.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

#if os(iOS)
import Combine
import CoreLocation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

@MainActor
@Suite(.serialized)
struct CrewShareBackgroundTests {
    private let crew = Data(repeating: 0xD4, count: 16)

    @Test func withoutAShareTheNetworkStopsInTheBackground() {
        let (runtime, disconnects) = makeRuntime()
        CrewRadarStore.shared.stopAllSharing()
        runtime.handleScenePhaseChange(.background)
        #expect(disconnects.count == 1)
    }

    @Test func aShareKeepsTheNetworkInTheBackgroundUntilItEnds() {
        let (runtime, disconnects) = makeRuntime()
        CrewRadarStore.shared.startSharing(for: .oneHour, with: crew)
        defer { CrewRadarStore.shared.stopAllSharing() }
        runtime.environmentModels.viewServices.crewLocationSharer.update()

        runtime.handleScenePhaseChange(.background)
        #expect(disconnects.count == 0)

        CrewRadarStore.shared.stopAllSharing()
        runtime.environmentModels.viewServices.crewLocationSharer.update()
        #expect(disconnects.count == 1)
    }

    /// Without location access no pin can go out, so nothing needs the network.
    @Test func aShareWithoutLocationAccessDoesNotKeepTheNetwork() {
        let (runtime, disconnects) = makeRuntime()
        CrewRadarStore.shared.startSharing(for: .oneHour, with: crew)
        defer { CrewRadarStore.shared.stopAllSharing() }
        let sharer = runtime.environmentModels.viewServices.crewLocationSharer
        sharer.update()
        runtime.handleScenePhaseChange(.background)
        #expect(disconnects.count == 0)

        runtime.environmentModels.viewServices.locationStateManager
            .locationManager(CLLocationManager(), didChangeAuthorization: .denied)
        sharer.update()
        #expect(sharer.health == .unavailable)
        #expect(disconnects.count == 1)
    }

    @Test func stoppingInTheForegroundKeepsTheNetwork() {
        let (runtime, disconnects) = makeRuntime()
        CrewRadarStore.shared.startSharing(for: .oneHour, with: crew)
        runtime.environmentModels.viewServices.crewLocationSharer.update()
        runtime.handleScenePhaseChange(.background)
        runtime.handleScenePhaseChange(.active)
        let count = disconnects.count
        CrewRadarStore.shared.stopAllSharing()
        runtime.environmentModels.viewServices.crewLocationSharer.update()
        #expect(disconnects.count == count)
    }

    // MARK: - Live Activity

    @Test func theLiveActivityCountsDownToTheLastEndAndNamesTheCrews() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let other = Data(repeating: 0xE5, count: 16)
        let shares = [
            crew: CrewShare(duration: .oneHour, startedAt: start.addingTimeInterval(60)),
            other: CrewShare(duration: .threeHours, startedAt: start)
        ]
        let state = CrewShareActivityController.contentState(
            for: shares,
            health: .live,
            hidesCrews: false,
            groupName: { $0 == crew ? "hike" : "climb" }
        )
        #expect(state.crews == "#climb, #hike")
        #expect(state.startsAt == start)
        #expect(state.endsAt == start.addingTimeInterval(3 * 3600))
        #expect(!state.hasProblem)
    }

    @Test func theLiveActivityHidesCrewsWithPreviewsOffAndHasNoEndUntilStopped() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let state = CrewShareActivityController.contentState(
            for: [
                crew: CrewShare(duration: .untilStopped, startedAt: start),
                Data([1]): CrewShare(duration: .oneHour, startedAt: start)
            ],
            health: .unavailable,
            hidesCrews: true,
            groupName: { _ in "hike" }
        )
        #expect(state.crews == nil)
        #expect(state.endsAt == nil)
        #expect(state.hasProblem)
    }

    @Test func hidingPreviewsTakesTheCrewsOffARunningLiveActivity() async throws {
        let center = NotificationCenter()
        let (runtime, _) = makeRuntime(notificationCenter: center)
        let me = GroupMember(
            fingerprint: Data(repeating: 0x21, count: 32).hexEncodedString(),
            signingKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            nickname: "me"
        )
        let group = BitchatGroup(
            groupID: crew,
            name: "hike",
            epoch: 1,
            members: [me],
            creatorFingerprint: me.fingerprint,
            crewModeEnabled: true
        )
        var hidesCrews = false
        runtime.crewShareActivity.hidesCrews = { hidesCrews }
        #expect(runtime.chatViewModel.groupStore.upsert(group, key: Data(repeating: 7, count: 32)))
        CrewRadarStore.shared.startSharing(for: .oneHour, with: crew)
        defer { CrewRadarStore.shared.stopAllSharing() }
        runtime.environmentModels.viewServices.crewLocationSharer.update()
        #expect(runtime.crewShareActivity.shown?.crews == "#hike")

        hidesCrews = true
        center.post(name: NotificationPrivacySettings.didChangeNotification, object: nil)
        #expect(await TestHelpers.waitUntil { runtime.crewShareActivity.shown?.crews == nil })
        #expect(runtime.crewShareActivity.shown != nil)
    }

    @Test func changingThePreviewSettingIsAnnounced() throws {
        let center = NotificationCenter()
        let defaults = try #require(UserDefaults(suiteName: "crew-share-previews-\(UUID().uuidString)"))
        var changes = 0
        let observer = center.publisher(for: NotificationPrivacySettings.didChangeNotification).sink { _ in changes += 1 }
        NotificationPrivacySettings.setHideMessagePreviews(true, in: defaults, notificationCenter: center)
        #expect(changes == 1)
        observer.cancel()
    }

    // MARK: - Helpers

    private final class Counter {
        var count = 0
    }

    private func makeRuntime(
        notificationCenter: NotificationCenter = NotificationCenter()
    ) -> (AppRuntime, Counter) {
        let suiteName = "crew-share-background-\(UUID().uuidString)"
        let locationManager = LocationStateManager(storage: UserDefaults(suiteName: suiteName)!)
        let disconnects = Counter()
        var deps = AppRuntimeDependencies(
            locationManager: { locationManager },
            boardArrivals: { Empty().eraseToAnyPublisher() },
            boardWipes: { Empty().eraseToAnyPublisher() },
            prefetchGeoRelays: {},
            attachNotificationDelegate: { _ in },
            configureVerification: { _ in },
            buildMyQRString: { _, _ in nil },
            startNetworkActivation: {},
            startGeohashPresence: {},
            activationAllowedPublisher: { Just(true).eraseToAnyPublisher() },
            nostrIsConnectedPublisher: { Empty().eraseToAnyPublisher() },
            torEnforced: { false },
            torIsAutoStartAllowed: { false },
            performMediaMaintenance: {},
            clearDeliveredNotifications: { _ in },
            activationAllowed: { true },
            userTorEnabled: { false },
            disconnectNostrRelays: { disconnects.count += 1 },
            resetAllNostrConnections: {},
            rebuildTorURLSession: {},
            configurePushExtensionSyncProviders: { _, _, _, _ in },
            refreshPushRegistrationIfNeeded: {},
            addCrewInviteFavorite: { _, _, _ in },
            hasLinkedDevices: { false },
            syncPendingCashuWithMints: {},
            torGoDormantOnBackground: {},
            torEnsureRunningOnForeground: {},
            torAwaitReady: { _ in true }
        )
        deps.setTorAppForeground = { _ in }
        deps.notificationCenter = notificationCenter
        deps.shouldRequestNotificationsAtStart = { false }
        deps.registerNotificationCategories = {}
        deps.requestNotificationAuthorization = {}
        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )
        return (runtime, disconnects)
    }
}
#endif
