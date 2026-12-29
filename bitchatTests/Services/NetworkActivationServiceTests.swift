import BitLogger
import Combine
import Foundation
import Tor
import XCTest
@testable import bitchat

@MainActor
final class NetworkActivationServiceTests: XCTestCase {
    private let torPreferenceKey = "networkActivationService.userTorEnabled"

    func test_start_leavesNetworkDisabledWithoutPermissionOrFavorites() {
        let context = makeService(permission: .denied, favorites: [], torEnabled: true)

        context.service.start()

        XCTAssertFalse(context.service.activationAllowed)
        XCTAssertEqual(context.torController.autoStartAllowedValues, [false])
        // Proxy mode tracks userTorEnabled even while the network gate is
        // closed so Tor-mode callers fail closed on the SOCKS port.
        XCTAssertEqual(context.proxyController.proxyModes, [true])
        XCTAssertEqual(context.torController.startIfNeededCallCount, 0)
        XCTAssertEqual(context.torController.shutdownCompletelyCallCount, 1)
        XCTAssertEqual(context.relayController.connectCallCount, 0)
        XCTAssertEqual(context.relayController.disconnectCallCount, 1)
        XCTAssertEqual(context.relayController.resetForPanicWipeCallCount, 0)
    }

    func test_start_defaultsToTorOnInEverydayModeWhenUnset() {
        let context = makeService(permission: .authorized, favorites: [], torEnabled: nil)

        context.service.start()

        XCTAssertTrue(context.service.activationAllowed)
        XCTAssertTrue(context.service.userTorEnabled)
        XCTAssertEqual(context.torController.autoStartAllowedValues, [true])
        XCTAssertEqual(context.proxyController.proxyModes, [true])
        XCTAssertEqual(context.torController.startIfNeededCallCount, 1)
        XCTAssertEqual(context.relayController.connectCallCount, 1)
    }

    func test_start_afterLegacy1xUpgradeMigration_keepsTorFailClosedOnFirstConnection() {
        let context = makeService(permission: .authorized, favorites: [], torEnabled: nil)
        // Simulate a 1.x install that relied on the default Tor-on behavior.
        context.storage.set("legacy-user", forKey: "bitchat.nickname")
        context.storage.set(true, forKey: "keychain.installLifecycleMarker.present")

        PrivacyModeSettings.migrateLegacyInstallIfNeeded(in: context.storage)
        context.service.start()

        XCTAssertTrue(context.service.activationAllowed)
        XCTAssertTrue(context.service.userTorEnabled)
        XCTAssertEqual(context.torController.autoStartAllowedValues, [true])
        XCTAssertEqual(context.proxyController.proxyModes, [true])
        XCTAssertFalse(context.proxyController.proxyModes.contains(false))
        XCTAssertEqual(context.torController.startIfNeededCallCount, 1)
        XCTAssertEqual(context.relayController.connectCallCount, 1)
    }

    func test_start_enablesTorAndRelaysWhenAuthorized() {
        let context = makeService(permission: .authorized, favorites: [], torEnabled: true)

        context.service.start()

        XCTAssertTrue(context.service.activationAllowed)
        XCTAssertEqual(context.torController.autoStartAllowedValues, [true])
        XCTAssertEqual(context.proxyController.proxyModes, [true])
        XCTAssertEqual(context.torController.startIfNeededCallCount, 1)
        XCTAssertEqual(context.relayController.connectCallCount, 1)
        XCTAssertEqual(context.relayController.disconnectCallCount, 0)
    }

    func test_start_respectsStoredTorPreferenceForDirectMode() {
        let context = makeService(permission: .authorized, favorites: [], torEnabled: false)

        context.service.start()

        XCTAssertTrue(context.service.activationAllowed)
        XCTAssertFalse(context.service.userTorEnabled)
        XCTAssertEqual(context.torController.autoStartAllowedValues, [false])
        XCTAssertEqual(context.proxyController.proxyModes, [false])
        XCTAssertEqual(context.torController.startIfNeededCallCount, 0)
        XCTAssertEqual(context.torController.shutdownCompletelyCallCount, 1)
        XCTAssertEqual(context.relayController.connectCallCount, 1)
    }

    func test_setUserTorEnabled_postsNotificationAndReconnectsOnTransportSwitch() {
        let context = makeService(permission: .authorized, favorites: [], torEnabled: true)
        let notified = expectation(description: "Tor preference notification")
        let token = context.notificationCenter.addObserver(
            forName: .TorUserPreferenceChanged,
            object: nil,
            queue: nil
        ) { note in
            XCTAssertEqual(note.userInfo?["enabled"] as? Bool, false)
            notified.fulfill()
        }

        context.service.start()
        context.service.setUserTorEnabled(false)

        wait(for: [notified], timeout: TestConstants.negativeWaitWindow)
        context.notificationCenter.removeObserver(token)

        XCTAssertFalse(context.service.userTorEnabled)
        XCTAssertEqual(context.storage.object(forKey: torPreferenceKey) as? Bool, false)
        XCTAssertEqual(Array(context.proxyController.proxyModes.suffix(2)), [true, false])
        XCTAssertEqual(Array(context.torController.autoStartAllowedValues.suffix(2)), [true, false])
        XCTAssertEqual(context.relayController.disconnectCallCount, 1)
        XCTAssertEqual(context.relayController.resetForPanicWipeCallCount, 0)
        XCTAssertEqual(context.relayController.connectCallCount, 2)
    }

    func test_mutualFavoritesPublisher_reactivatesNetwork() async {
        let context = makeService(permission: .denied, favorites: [], torEnabled: true)

        context.service.start()
        XCTAssertFalse(context.service.activationAllowed)

        context.favoritesSubject.send([Data([0x01])])
        let becameActive = await waitUntil { context.service.activationAllowed }
        XCTAssertTrue(becameActive)

        XCTAssertTrue(context.service.activationAllowed)
        XCTAssertTrue(context.torController.autoStartAllowedValues.contains(true))
        XCTAssertTrue(context.proxyController.proxyModes.contains(true))
        XCTAssertGreaterThanOrEqual(context.torController.startIfNeededCallCount, 1)
        XCTAssertGreaterThanOrEqual(context.relayController.connectCallCount, 1)
    }

    func test_stopForPanic_synchronouslyStopsAndIgnoresPublisherUpdates() async {
        let context = makeService(permission: .authorized, favorites: [], torEnabled: true)

        context.service.start()
        context.service.stopForPanic()
        let connectCountAfterStop = context.relayController.connectCallCount
        let startCountAfterStop = context.torController.startIfNeededCallCount

        context.favoritesSubject.send([Data([0x01])])
        context.reachability.set(false)
        context.reachability.set(true)
        try? await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertFalse(context.service.activationAllowed)
        XCTAssertEqual(context.reachability.stopCallCount, 1)
        XCTAssertEqual(context.torController.autoStartAllowedValues.last, false)
        // Must remain fail-closed (true) when userTorEnabled is true so no
        // in-flight request can leak over clearnet during panic teardown, and
        // must still rebuild TorURLSession to cancel active sessions and rotate epoch.
        XCTAssertEqual(context.proxyController.proxyModes.last, true)
        XCTAssertFalse(context.proxyController.proxyModes.contains(false))
        XCTAssertEqual(context.proxyController.rebuildCallCount, 1)
        XCTAssertGreaterThanOrEqual(
            context.torController.shutdownCompletelyCallCount,
            1
        )
        XCTAssertEqual(
            context.relayController.resetForPanicWipeCallCount,
            1
        )
        XCTAssertEqual(
            context.relayController.disconnectCallCount,
            0
        )
        XCTAssertEqual(
            context.relayController.connectCallCount,
            connectCountAfterStop
        )
        XCTAssertEqual(
            context.torController.startIfNeededCallCount,
            startCountAfterStop
        )
    }

    func test_deactivation_neverSwitchesProxyToClearnetWhileTorPreferenceIsOn() async {
        let channelSubject = CurrentValueSubject<ChannelID, Never>(
            .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        )
        let context = makeService(
            permission: .denied,
            favorites: [],
            selectedChannelSubject: channelSubject,
            torEnabled: true
        )

        context.service.start()
        XCTAssertTrue(context.service.activationAllowed)

        channelSubject.send(.mesh)
        let deactivated = await waitUntil { !context.service.activationAllowed }
        XCTAssertTrue(deactivated)

        XCTAssertFalse(context.proxyController.proxyModes.contains(false))
    }

    func test_start_afterPanicStop_reestablishesSubscriptions() {
        let context = makeService(permission: .authorized, favorites: [])

        context.service.start()
        context.service.stopForPanic()
        context.service.start()

        XCTAssertTrue(context.service.activationAllowed)
        XCTAssertEqual(context.reachability.startCallCount, 2)
        XCTAssertEqual(context.relayController.connectCallCount, 2)
    }

    /// Teleporting into a geohash needs no location permission, so someone who
    /// denied location and has no mutual favorites could previously sit in a
    /// channel that never connected: the gate suppressed Tor and the relays,
    /// and nothing explained why.
    func test_start_enablesNetworkForALocationChannelWithoutPermissionOrFavorites() {
        let context = makeService(
            permission: .denied,
            favorites: [],
            selectedChannel: .location(GeohashChannel(level: .city, geohash: "u4pruy")),
            torEnabled: true
        )

        context.service.start()

        XCTAssertTrue(context.service.activationAllowed)
        XCTAssertEqual(context.torController.startIfNeededCallCount, 1)
        XCTAssertEqual(context.relayController.connectCallCount, 1)
    }

    func test_hasNostrGroups_enablesNetworkWithoutPermissionOrMutualFavorites() {
        let context = makeService(permission: .denied, favorites: [], torEnabled: true)

        context.service.start()
        XCTAssertFalse(context.service.activationAllowed)

        context.service.setHasNostrGroups(true)
        XCTAssertTrue(context.service.activationAllowed)
        XCTAssertEqual(context.torController.startIfNeededCallCount, 1)
        XCTAssertEqual(context.relayController.connectCallCount, 1)

        context.service.stopForPanic()
        XCTAssertFalse(context.service.hasNostrGroups)
    }

    func test_pendingFavoriteNotification_holdsOpenGateUntilDelivered() async {
        let context = makeService(permission: .denied, favorites: [Data([1])])
        context.service.start()
        XCTAssertTrue(context.service.activationAllowed)

        context.service.setHasPendingFavoriteNotification(true)
        context.favoritesSubject.send([])
        // The service handles the favorites change on the main queue. Pass it.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        context.service.setHasNostrGroups(false)
        XCTAssertTrue(context.service.activationAllowed)
        XCTAssertTrue(context.service.hasNostrGroups)
        // A second toggle while only the hold keeps the gate open.
        context.service.setHasPendingFavoriteNotification(true)
        XCTAssertTrue(context.service.activationAllowed)

        context.service.setHasPendingFavoriteNotification(false)
        XCTAssertFalse(context.service.activationAllowed)
        XCTAssertFalse(context.service.hasNostrGroups)
    }

    func test_pendingFavoriteNotification_doesNotOpenClosedGate() {
        let context = makeService(permission: .denied, favorites: [])
        context.service.start()
        context.service.setHasPendingFavoriteNotification(true)
        XCTAssertFalse(context.service.activationAllowed)
        XCTAssertFalse(context.service.hasNostrGroups)
    }

    func test_pendingFavoriteNotification_panicStopReleasesHold() {
        let context = makeService(permission: .denied, favorites: [Data([1])])
        context.service.start()
        context.service.setHasPendingFavoriteNotification(true)
        context.service.stopForPanic()
        context.favoritesSubject.send([])
        context.service.start()
        XCTAssertFalse(context.service.activationAllowed)
        XCTAssertFalse(context.service.hasNostrGroups)
    }

    func test_hasFeedActivity_enablesNetworkWithoutPermissionOrMutualFavorites() async {
        var hasFeedActivity = false
        let feedActivitySubject = PassthroughSubject<Void, Never>()
        let context = makeService(
            permission: .denied,
            favorites: [],
            hasFeedActivityPublisher: feedActivitySubject.eraseToAnyPublisher(),
            hasFeedActivityProvider: { hasFeedActivity },
            torEnabled: true
        )

        context.service.start()
        XCTAssertFalse(context.service.activationAllowed)

        hasFeedActivity = true
        feedActivitySubject.send(())
        let activated = await waitUntil { context.service.activationAllowed }
        XCTAssertTrue(activated)
        XCTAssertEqual(context.torController.startIfNeededCallCount, 1)
        XCTAssertGreaterThanOrEqual(context.relayController.connectCallCount, 1)

        hasFeedActivity = false
        feedActivitySubject.send(())
        let deactivated = await waitUntil { !context.service.activationAllowed }
        XCTAssertTrue(deactivated)
    }

    func test_selectedChannelPublisher_activatesOnEnteringALocationChannel() async {
        let channelSubject = CurrentValueSubject<ChannelID, Never>(.mesh)
        let context = makeService(
            permission: .denied,
            favorites: [],
            selectedChannelSubject: channelSubject
        )

        context.service.start()
        XCTAssertFalse(context.service.activationAllowed)

        channelSubject.send(.location(GeohashChannel(level: .city, geohash: "u4pruy")))

        let activated = await waitUntil { context.service.activationAllowed }
        XCTAssertTrue(activated)
    }

    /// Leaving the channel must close the gate again, or the exception would
    /// quietly become permanent for the rest of the session.
    func test_selectedChannelPublisher_deactivatesOnReturningToMesh() async {
        let channelSubject = CurrentValueSubject<ChannelID, Never>(
            .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        )
        let context = makeService(
            permission: .denied,
            favorites: [],
            selectedChannelSubject: channelSubject
        )

        context.service.start()
        XCTAssertTrue(context.service.activationAllowed)

        channelSubject.send(.mesh)

        let deactivated = await waitUntil { !context.service.activationAllowed }
        XCTAssertTrue(deactivated)
    }

    func test_stopForPanic_restoresTorPreferenceAndProxyMode() {
        let context = makeService(permission: .authorized, favorites: [])
        context.service.start()
        context.service.setUserTorEnabled(false)
        XCTAssertFalse(context.service.userTorEnabled)
        XCTAssertEqual(context.storage.object(forKey: NetworkActivationService.torPreferenceKey) as? Bool, false)

        context.service.stopForPanic()

        XCTAssertTrue(context.service.userTorEnabled)
        XCTAssertNil(context.storage.object(forKey: NetworkActivationService.torPreferenceKey))
        XCTAssertEqual(context.proxyController.proxyModes.last, true)
    }

    func test_applyModeEveryday_preservesTorOnWhenSwitchingFromStealth() {
        let context = makeService(permission: .authorized, favorites: [], torEnabled: nil)
        context.service.start()
        PrivacyModeSettings.setMode(.everyday, in: context.storage)

        // Tor defaults ON in Everyday Mode; re-applying Everyday preserves Tor ON.
        PrivacyModeSettings.applyMode(.everyday, in: context.storage, networkActivation: context.service)
        XCTAssertTrue(context.service.userTorEnabled)

        // Switching to Stealth enforces Tor ON; switching FROM Stealth -> Everyday keeps Tor ON
        // so disabling Tor is always an explicit choice in Connectivity settings.
        PrivacyModeSettings.applyMode(.stealth, in: context.storage, networkActivation: context.service)
        XCTAssertTrue(context.service.userTorEnabled)
        PrivacyModeSettings.applyMode(.everyday, in: context.storage, networkActivation: context.service)
        XCTAssertTrue(context.service.userTorEnabled)

        // Explicitly disabling Tor in Everyday Mode works as expected.
        context.service.setUserTorEnabled(false)
        XCTAssertFalse(context.service.userTorEnabled)
    }

    func test_applyModeStealth_removesDeliveredNearbyNotifications() {
        let context = makeService(permission: .authorized, favorites: [], torEnabled: nil)
        var removedIDs: [[String]] = []
        var deps = NotificationService.Dependencies.noop
        deps.removeNotificationsByIDs = { removedIDs.append($0) }
        let notifications = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            isStealthModeProvider: { false }
        )

        PrivacyModeSettings.applyMode(
            .everyday,
            in: context.storage,
            networkActivation: context.service,
            notificationService: notifications
        )
        XCTAssertTrue(removedIDs.isEmpty)

        PrivacyModeSettings.applyMode(
            .stealth,
            in: context.storage,
            networkActivation: context.service,
            notificationService: notifications
        )
        XCTAssertEqual(removedIDs, [[NotificationService.nearbyNotificationID]])
    }

    func test_temporaryPanicRevocationTorHold_startsTorWithoutLocationPermissionAndStopsOnRelease() throws {
        let context = makeService(permission: .denied, favorites: [], torEnabled: true)
        context.service.start()

        XCTAssertFalse(context.service.activationAllowed)
        XCTAssertEqual(context.torController.autoStartAllowedValues, [false])
        XCTAssertEqual(context.torController.startIfNeededCallCount, 0)
        XCTAssertEqual(context.relayController.connectCallCount, 0)

        let holdID = try XCTUnwrap(context.service.beginTemporaryTorForPanicRevocation())

        XCTAssertFalse(context.service.activationAllowed)
        XCTAssertEqual(context.relayController.connectCallCount, 0)
        XCTAssertEqual(context.torController.autoStartAllowedValues.last, true)
        XCTAssertEqual(context.torController.startIfNeededCallCount, 1)

        let shutdownsBeforeRelease = context.torController.shutdownCompletelyCallCount
        context.service.endTemporaryTorForPanicRevocation(holdID)

        XCTAssertFalse(context.service.activationAllowed)
        XCTAssertEqual(context.relayController.connectCallCount, 0)
        XCTAssertEqual(context.torController.autoStartAllowedValues.last, false)
        XCTAssertEqual(context.torController.shutdownCompletelyCallCount, shutdownsBeforeRelease + 1)
    }

    func test_temporaryPanicRevocationTorHold_gatesUnstartedOfflineDirectAndStalePanicHolds() async throws {
        let torContext = makeService(permission: .denied, favorites: [], torEnabled: true)
        // Before `start()` or after `stopForPanic()`, temporary Tor holds are rejected.
        XCTAssertNil(torContext.service.beginTemporaryTorForPanicRevocation())
        torContext.service.start()

        let staleHold = try XCTUnwrap(torContext.service.beginTemporaryTorForPanicRevocation())
        torContext.service.stopForPanic()
        XCTAssertNil(torContext.service.beginTemporaryTorForPanicRevocation())

        // After restarting on the next cycle, releasing a pre-panic stale hold must not
        // disrupt a new cycle's hold, and opening the normal gate keeps Tor alive.
        torContext.service.start()
        let activeHold = try XCTUnwrap(torContext.service.beginTemporaryTorForPanicRevocation())
        torContext.service.endTemporaryTorForPanicRevocation(staleHold)
        XCTAssertEqual(torContext.torController.autoStartAllowedValues.last, true)

        torContext.favoritesSubject.send([Data([0x01])])
        let becameActive = await waitUntil { torContext.service.activationAllowed }
        XCTAssertTrue(becameActive)
        torContext.service.endTemporaryTorForPanicRevocation(activeHold)
        XCTAssertEqual(torContext.torController.autoStartAllowedValues.last, true)

        // Provably offline devices must not bootstrap Tor for revocation.
        let offlineContext = makeService(permission: .denied, favorites: [], torEnabled: true)
        offlineContext.service.start()
        offlineContext.reachability.set(false)
        XCTAssertNil(offlineContext.service.beginTemporaryTorForPanicRevocation())
        XCTAssertEqual(offlineContext.torController.startIfNeededCallCount, 0)

        // Direct mode (Tor explicitly disabled) must never start Tor or switch proxy.
        let directContext = makeService(permission: .denied, favorites: [], torEnabled: false)
        directContext.service.start()
        XCTAssertNil(directContext.service.beginTemporaryTorForPanicRevocation())
        XCTAssertEqual(directContext.torController.startIfNeededCallCount, 0)
    }

    func test_stopForPanic_withRealRelayManager_doesNotInvokePreWipeEOSEOrConfirmedSendCallbacks() async throws {
        let relayURL = "wss://panic-stop-callbacks.example"
        let context = makeServiceWithRealRelayManager(torIsReady: true)
        defer { context.cleanup() }

        context.service.start()
        context.relayManager.ensureConnections(to: [relayURL])
        let connected = await waitUntil {
            context.relayManager.isAnyRelayConnected(among: [relayURL])
        }
        XCTAssertTrue(connected)

        var filter = NostrFilter()
        filter.kinds = [NostrProtocol.EventKind.textNote.rawValue]
        filter.limit = 10

        var eoseCount = 0
        var handledEvents = 0
        context.relayManager.subscribe(
            filter: filter,
            id: "panic-stop-eose",
            relayUrls: [relayURL],
            handler: { _ in handledEvents += 1 },
            onEOSE: { eoseCount += 1 }
        )

        let identity = try NostrIdentity.generate()
        let event = try NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(),
            kind: .textNote,
            tags: [],
            content: "confirmed send before panic"
        ).sign(with: identity.schnorrSigningKey())

        var sendCompletions: [Bool] = []
        context.relayManager.sendEventImmediately(event, to: [relayURL]) { accepted in
            sendCompletions.append(accepted)
        }

        XCTAssertEqual(context.relayManager.eoseTrackers.count, 1)
        XCTAssertEqual(context.relayManager.confirmedSends.count, 1)
        XCTAssertEqual(eoseCount, 0)
        XCTAssertTrue(sendCompletions.isEmpty)

        context.service.stopForPanic()

        XCTAssertFalse(context.service.activationAllowed)
        XCTAssertFalse(context.relayManager.isConnected)
        XCTAssertFalse(context.relayManager.isDMRelayConnected)
        XCTAssertEqual(eoseCount, 0)
        XCTAssertEqual(handledEvents, 0)
        XCTAssertTrue(sendCompletions.isEmpty)
        XCTAssertTrue(context.relayManager.eoseTrackers.isEmpty)
        XCTAssertTrue(context.relayManager.confirmedSends.isEmpty)
        XCTAssertEqual(context.relayManager.debugMessageHandlerCount, 0)
        XCTAssertEqual(context.relayManager.debugSubscriptionRequestCount, 0)
        XCTAssertFalse(context.session.connections.isEmpty)
        XCTAssertTrue(context.session.connections.allSatisfy { $0.cancelCallCount >= 1 })

        // Pre-wipe EOSE fallback and confirmed-send timeout timers must remain fenced.
        context.scheduler.runAll()
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(eoseCount, 0)
        XCTAssertTrue(sendCompletions.isEmpty)
    }

    func test_stopForPanic_withRealRelayManager_dropsTorParkedEOSEAndQueuedSendWithoutFiringCallbacks() async throws {
        let relayURL = "wss://panic-stop-tor-parked.example"
        let context = makeServiceWithRealRelayManager(torIsReady: false)
        defer { context.cleanup() }

        context.service.start()

        var filter = NostrFilter()
        filter.kinds = [NostrProtocol.EventKind.textNote.rawValue]
        filter.limit = 10

        var eoseCount = 0
        context.relayManager.subscribe(
            filter: filter,
            id: "panic-stop-parked-eose",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        let identity = try NostrIdentity.generate()
        let event = try NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(),
            kind: .textNote,
            tags: [],
            content: "queued send during tor bootstrap"
        ).sign(with: identity.schnorrSigningKey())
        context.relayManager.sendEvent(event, to: [relayURL])

        XCTAssertEqual(context.relayManager.debugPendingEOSECallbackCount, 1)
        XCTAssertEqual(context.relayManager.debugPendingMessageQueueCount, 1)
        XCTAssertEqual(eoseCount, 0)

        context.service.stopForPanic()

        XCTAssertEqual(eoseCount, 0)
        XCTAssertEqual(context.relayManager.debugPendingEOSECallbackCount, 0)
        XCTAssertEqual(context.relayManager.debugPendingMessageQueueCount, 0)
        XCTAssertEqual(context.relayManager.debugMessageHandlerCount, 0)
        XCTAssertEqual(context.relayManager.debugSubscriptionRequestCount, 0)

        // Resolving stale Tor readiness or running pre-wipe fallback timers
        // must neither open sockets nor invoke pre-wipe EOSE callbacks.
        context.torWaiter.resolve(true)
        context.scheduler.runAll()
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(eoseCount, 0)
        XCTAssertTrue(context.session.connections.isEmpty)
    }

    func test_stopForPanic_andSynchronousRestart_prunesCustomAndSessionRelaysAndEvictsNonDMSessions() async throws {
        let customRelay = "wss://custom-operator-before-panic.example"
        let adHocDMRelay = "wss://adhoc-session-dm.example"
        let geoRelay = "wss://geo-session.example"
        var activeCustomRelays = [customRelay]
        let context = makeServiceWithRealRelayManager(
            torIsReady: true,
            customRelaysProvider: { activeCustomRelays }
        )
        defer { context.cleanup() }

        context.service.start()
        context.relayManager.ensureConnections(to: [adHocDMRelay])

        var geoFilter = NostrFilter()
        geoFilter.kinds = [20_000]
        context.relayManager.subscribe(
            filter: geoFilter,
            id: "panic-geo-sub",
            relayUrls: [geoRelay],
            isolationContext: .nostrGeo("u4pruy"),
            handler: { _ in }
        )
        var courierFilter = NostrFilter()
        courierFilter.kinds = [NostrProtocol.EventKind.courierDrop.rawValue]
        context.relayManager.subscribe(
            filter: courierFilter,
            id: "panic-courier-sub",
            isolationContext: .nostrCourier,
            handler: { _ in }
        )

        let preWipeConnected = await waitUntil {
            context.relayManager.isAnyRelayConnected(among: [customRelay])
                && context.relayManager.isAnyRelayConnected(among: [adHocDMRelay])
                && context.relayManager.isAnyRelayConnected(among: [geoRelay], isolationContext: .nostrGeo("u4pruy"))
        }
        XCTAssertTrue(preWipeConnected)

        // Reproduce synchronous `ChatViewModel.panicClearAllData()` sequence:
        // stopForPanic() -> wipe custom relays (notification still queued on main) -> start().
        context.service.stopForPanic()
        activeCustomRelays = []
        context.session.clearRequestedURLs()
        context.service.start()

        XCTAssertTrue(context.evictedContexts.contains(.nostrGeo("u4pruy")))
        XCTAssertTrue(context.evictedContexts.contains(.nostrCourier))
        let postRestartURLs = Set(context.relayManager.getRelayStatuses().map(\.url))
        XCTAssertFalse(postRestartURLs.contains(customRelay))
        XCTAssertFalse(postRestartURLs.contains(adHocDMRelay))
        XCTAssertFalse(postRestartURLs.contains(geoRelay))
        XCTAssertEqual(postRestartURLs, NostrRelayManager.builtInRelayURLs)
        XCTAssertFalse(context.session.requestedURLs.contains(customRelay))
        XCTAssertFalse(context.session.requestedURLs.contains(adHocDMRelay))
    }

    func test_stopForPanic_fencesInFlightSendCompletionsAndPostWipeLogs() async throws {
        let targetRelays = Array(NostrRelayManager.builtInRelays.prefix(2))
        let context = makeServiceWithRealRelayManager(torIsReady: true)
        defer { context.cleanup() }

        context.service.start()
        let connected = await waitUntil {
            targetRelays.allSatisfy { context.relayManager.isAnyRelayConnected(among: [$0]) }
        }
        XCTAssertTrue(connected)

        for conn in context.session.connections {
            conn.deferSendCompletions = true
        }

        // Queue both an in-flight subscription REQ send and an in-flight confirmed
        // EVENT send across two sockets so both nil and cancelled completions run post-wipe.
        var subFilter = NostrFilter()
        subFilter.kinds = [1]
        context.relayManager.subscribe(
            filter: subFilter,
            id: "in-flight-sub-across-panic",
            relayUrls: targetRelays,
            handler: { _ in }
        )

        let identity = try NostrIdentity.generate()
        let event = try NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(),
            kind: .textNote,
            tags: [],
            content: "in-flight write across panic"
        ).sign(with: identity.schnorrSigningKey())

        var sendCompletions: [Bool] = []
        context.relayManager.sendEventImmediately(event, to: targetRelays) { accepted in
            sendCompletions.append(accepted)
        }

        let preWipeConnections = context.session.connections
        context.service.stopForPanic()
        SecureLogger.clearBuffer()

        // Complete pre-wipe socket writes after panic reset (one nil, others cancelled).
        for (idx, conn) in preWipeConnections.enumerated() {
            conn.completeDeferredSends(error: idx == 0 ? nil : URLError(.cancelled))
        }
        try? await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertTrue(sendCompletions.isEmpty)
        XCTAssertTrue(
            context.relayManager.relays.allSatisfy { $0.messagesSent == 0 },
            "Pre-wipe socket send completion must not increment post-wipe messagesSent"
        )
        let postWipeLogs = SecureLogger.recentEntries().map(\.message)
        XCTAssertFalse(
            postWipeLogs.contains {
                $0.contains("Failed to send event")
                    || $0.contains("Failed to send pending subscription")
            },
            "Pre-wipe cancelled socket completions must not write to SecureLogger after clearBuffer()"
        )
    }

    private func makeServiceWithRealRelayManager(
        torIsReady: Bool,
        customRelaysProvider: @escaping () -> [String] = { [] }
    ) -> RealRelayActivationTestContext {
        let suiteName = "NetworkActivationServiceRealRelayTests-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName)!
        storage.removePersistentDomain(forName: suiteName)
        storage.set(true, forKey: torPreferenceKey)

        let permissionSubject = CurrentValueSubject<LocationChannelManager.PermissionState, Never>(.authorized)
        let favoritesSubject = CurrentValueSubject<Set<Data>, Never>([])
        let channelSubject = CurrentValueSubject<ChannelID, Never>(.mesh)
        let torController = MockNetworkActivationTorController()
        let proxyController = MockNetworkActivationProxyController()
        let reachability = MockNetworkActivationReachability()
        let notificationCenter = NotificationCenter()
        let session = PanicStopMockRelaySession()
        let scheduler = PanicStopMockRelayScheduler()
        let torWaiter = PanicStopMockTorWaiter(isReady: torIsReady)
        let evictedBox = PanicStopEvictedContextBox()

        weak var weakService: NetworkActivationService?
        let relayManager = NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: { weakService?.activationAllowed ?? false },
                userTorEnabled: { weakService?.userTorEnabled ?? true },
                hasMutualFavorites: { !favoritesSubject.value.isEmpty },
                hasLocationPermission: { permissionSubject.value == .authorized },
                mutualFavoritesPublisher: favoritesSubject.eraseToAnyPublisher(),
                locationPermissionPublisher: permissionSubject.eraseToAnyPublisher(),
                torEnforced: { true },
                torIsReady: { torWaiter.isReady },
                torIsForeground: { true },
                awaitTorReady: torWaiter.await(completion:),
                makeSession: { session },
                scheduleAfter: { _, action in
                    scheduler.schedule(action)
                },
                now: { Date(timeIntervalSince1970: 1_700_000_000) },
                jitterUnit: { 0.5 },
                notificationCenter: notificationCenter,
                customRelays: customRelaysProvider,
                makeSessionForContext: { _ in session },
                evictSessionForContext: { evictedBox.record($0) }
            )
        )

        let service = NetworkActivationService(
            storage: storage,
            locationPermissionPublisher: permissionSubject.eraseToAnyPublisher(),
            mutualFavoritesPublisher: favoritesSubject.eraseToAnyPublisher(),
            permissionProvider: { permissionSubject.value },
            mutualFavoritesProvider: { favoritesSubject.value },
            selectedChannelPublisher: channelSubject.eraseToAnyPublisher(),
            locationChannelSelectedProvider: { false },
            reachabilityMonitor: reachability,
            torController: torController,
            relayController: relayManager,
            proxyController: proxyController,
            notificationCenter: notificationCenter
        )
        weakService = service

        return RealRelayActivationTestContext(
            service: service,
            relayManager: relayManager,
            session: session,
            scheduler: scheduler,
            torWaiter: torWaiter,
            evictedBox: evictedBox,
            cleanup: { storage.removePersistentDomain(forName: suiteName) }
        )
    }

    private func makeService(
        permission: LocationChannelManager.PermissionState,
        favorites: Set<Data>,
        selectedChannel: ChannelID = .mesh,
        selectedChannelSubject: CurrentValueSubject<ChannelID, Never>? = nil,
        hasFeedActivityPublisher: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher(),
        hasFeedActivityProvider: @escaping () -> Bool = { false },
        torEnabled: Bool? = nil
    ) -> NetworkActivationTestContext {
        let suiteName = "NetworkActivationServiceTests-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName)!
        storage.removePersistentDomain(forName: suiteName)
        if let torEnabled {
            storage.set(torEnabled, forKey: torPreferenceKey)
        }

        let permissionSubject = CurrentValueSubject<LocationChannelManager.PermissionState, Never>(permission)
        let favoritesSubject = CurrentValueSubject<Set<Data>, Never>(favorites)
        let channelSubject = selectedChannelSubject
            ?? CurrentValueSubject<ChannelID, Never>(selectedChannel)
        let torController = MockNetworkActivationTorController()
        let relayController = MockNetworkActivationRelayController()
        let proxyController = MockNetworkActivationProxyController()
        let reachability = MockNetworkActivationReachability()
        let notificationCenter = NotificationCenter()
        let service = NetworkActivationService(
            storage: storage,
            locationPermissionPublisher: permissionSubject.eraseToAnyPublisher(),
            mutualFavoritesPublisher: favoritesSubject.eraseToAnyPublisher(),
            permissionProvider: { permissionSubject.value },
            mutualFavoritesProvider: { favoritesSubject.value },
            selectedChannelPublisher: channelSubject.eraseToAnyPublisher(),
            locationChannelSelectedProvider: {
                if case .location = channelSubject.value { return true }
                return false
            },
            hasFeedActivityPublisher: hasFeedActivityPublisher,
            hasFeedActivityProvider: hasFeedActivityProvider,
            reachabilityMonitor: reachability,
            torController: torController,
            relayController: relayController,
            proxyController: proxyController,
            notificationCenter: notificationCenter
        )
        return NetworkActivationTestContext(
            service: service,
            storage: storage,
            favoritesSubject: favoritesSubject,
            reachability: reachability,
            torController: torController,
            relayController: relayController,
            proxyController: proxyController,
            notificationCenter: notificationCenter
        )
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

@MainActor
private struct NetworkActivationTestContext {
    let service: NetworkActivationService
    let storage: UserDefaults
    let favoritesSubject: CurrentValueSubject<Set<Data>, Never>
    let reachability: MockNetworkActivationReachability
    let torController: MockNetworkActivationTorController
    let relayController: MockNetworkActivationRelayController
    let proxyController: MockNetworkActivationProxyController
    let notificationCenter: NotificationCenter
}

@MainActor
private final class MockNetworkActivationReachability:
    NetworkReachabilityMonitoring {
    private let subject = CurrentValueSubject<Bool, Never>(true)
    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0

    var isReachable: Bool { subject.value }
    var reachabilityPublisher: AnyPublisher<Bool, Never> {
        subject.removeDuplicates().dropFirst().eraseToAnyPublisher()
    }
    var pathDidChangePublisher: AnyPublisher<Void, Never> {
        Empty().eraseToAnyPublisher()
    }

    func start() {
        startCallCount += 1
    }

    func stop() {
        stopCallCount += 1
    }

    func set(_ reachable: Bool) {
        subject.send(reachable)
    }
}

@MainActor
private final class MockNetworkActivationTorController: NetworkActivationTorControlling {
    private(set) var autoStartAllowedValues: [Bool] = []
    private(set) var startIfNeededCallCount = 0
    private(set) var shutdownCompletelyCallCount = 0

    func setAutoStartAllowed(_ allowed: Bool) {
        autoStartAllowedValues.append(allowed)
    }

    func startIfNeeded() {
        startIfNeededCallCount += 1
    }

    func shutdownCompletely() {
        shutdownCompletelyCallCount += 1
    }
}

@MainActor
private final class MockNetworkActivationRelayController: NetworkActivationRelayControlling {
    private(set) var connectCallCount = 0
    private(set) var disconnectCallCount = 0
    private(set) var resetForPanicWipeCallCount = 0

    func connect() {
        connectCallCount += 1
    }

    func disconnect() {
        disconnectCallCount += 1
    }

    func resetForPanicWipe() {
        resetForPanicWipeCallCount += 1
    }

    // Like `NostrRelayManager`, a gate reopen ends in `connect()`.
    func resetForNetworkRecovery() {
        connect()
    }

    func recoverFailedRelays() {}
}

private final class MockNetworkActivationProxyController: NetworkActivationProxyControlling {
    private(set) var proxyModes: [Bool] = []
    private(set) var rebuildCallCount = 0

    func setProxyMode(useTor: Bool) {
        proxyModes.append(useTor)
    }

    func rebuild() {
        rebuildCallCount += 1
    }
}

@MainActor
private struct RealRelayActivationTestContext {
    let service: NetworkActivationService
    let relayManager: NostrRelayManager
    let session: PanicStopMockRelaySession
    let scheduler: PanicStopMockRelayScheduler
    let torWaiter: PanicStopMockTorWaiter
    let evictedBox: PanicStopEvictedContextBox
    let cleanup: () -> Void

    var evictedContexts: Set<TorURLSession.IsolationContext> {
        evictedBox.contexts
    }
}

private final class PanicStopEvictedContextBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _contexts = Set<TorURLSession.IsolationContext>()

    var contexts: Set<TorURLSession.IsolationContext> {
        lock.withLock { _contexts }
    }

    func record(_ context: TorURLSession.IsolationContext) {
        _ = lock.withLock { _contexts.insert(context) }
    }
}

private final class PanicStopMockRelaySession: NostrRelaySessionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _connections: [PanicStopMockRelayConnection] = []
    private var _requestedURLs: [String] = []

    var connections: [PanicStopMockRelayConnection] {
        lock.withLock { _connections }
    }

    var requestedURLs: [String] {
        lock.withLock { _requestedURLs }
    }

    func clearRequestedURLs() {
        lock.withLock { _requestedURLs.removeAll() }
    }

    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        let connection = PanicStopMockRelayConnection()
        lock.withLock {
            _requestedURLs.append(url.absoluteString)
            _connections.append(connection)
        }
        return connection
    }
}

private final class PanicStopMockRelayConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelCallCount = 0
    private var _deferSendCompletions = false
    private var deferredSends: [@Sendable (Error?) -> Void] = []
    private var receiveHandler: (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)?

    var cancelCallCount: Int {
        lock.withLock { _cancelCallCount }
    }

    var deferSendCompletions: Bool {
        get { lock.withLock { _deferSendCompletions } }
        set { lock.withLock { _deferSendCompletions = newValue } }
    }

    func resume() {}

    func cancel(with _: URLSessionWebSocketTask.CloseCode, reason _: Data?) {
        let pendingReceive: (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)? = lock.withLock {
            _cancelCallCount += 1
            let current = receiveHandler
            receiveHandler = nil
            return current
        }
        pendingReceive?(.failure(URLError(.cancelled)))
    }

    func send(
        _: URLSessionWebSocketTask.Message,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        let shouldCallImmediately: Bool = lock.withLock {
            if _deferSendCompletions {
                deferredSends.append(completionHandler)
                return false
            }
            return true
        }
        if shouldCallImmediately {
            completionHandler(nil)
        }
    }

    func completeDeferredSends(error: Error?) {
        let handlers: [@Sendable (Error?) -> Void] = lock.withLock {
            let copy = deferredSends
            deferredSends.removeAll()
            return copy
        }
        handlers.forEach { $0(error) }
    }

    func receive(
        completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void
    ) {
        lock.withLock {
            receiveHandler = completionHandler
        }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        pongReceiveHandler(nil)
    }
}

private final class PanicStopMockRelayScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var actions: [@Sendable () -> Void] = []

    func schedule(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { actions.append(action) }
    }

    func runAll() {
        let pending: [@Sendable () -> Void] = lock.withLock {
            let copy = actions
            actions.removeAll()
            return copy
        }
        pending.forEach { $0() }
    }
}

private final class PanicStopMockTorWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var completions: [@MainActor @Sendable (Bool) -> Void] = []
    private var _isReady: Bool

    var isReady: Bool {
        get { lock.withLock { _isReady } }
        set { lock.withLock { _isReady = newValue } }
    }

    init(isReady: Bool) {
        self._isReady = isReady
    }

    func await(completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        lock.withLock { completions.append(completion) }
    }

    @MainActor
    func resolve(_ ready: Bool) {
        let pending: [@MainActor @Sendable (Bool) -> Void] = lock.withLock {
            _isReady = ready
            let copy = completions
            completions.removeAll()
            return copy
        }
        pending.forEach { $0(ready) }
    }
}
