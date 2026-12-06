//
// AppRuntimeLifecycleAndDeepLinkTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
import Testing
import Tor
@testable import bitchat

@Suite("AppRuntime Lifecycle, Deep Links & Push Seen-ID Tests")
@MainActor
struct AppRuntimeLifecycleAndDeepLinkTests {

    private func makeLocationManager() -> LocationChannelManager {
        let suiteName = "runtime-dl-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        return LocationChannelManager(storage: storage)
    }

    private func makeDeps(
        locationManager: LocationChannelManager,
        torEnforced: Bool = true,
        userTorEnabled: Bool = true,
        torAutoStartAllowed: Bool = true,
        torIsReady: Bool = false,
        nostrConnected: AnyPublisher<Bool, Never> = Empty().eraseToAnyPublisher(),
        clearedThreads: Box<[Set<String>]> = Box([]),
        crewInvites: Box<[(Data, String?, String)]> = Box([]),
        refreshPushCalls: Box<Int> = Box(0),
        syncCashuCalls: Box<Int> = Box(0)
    ) -> AppRuntimeDependencies {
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
            nostrIsConnectedPublisher: { nostrConnected },
            torEnforced: { torEnforced },
            torIsAutoStartAllowed: { torAutoStartAllowed },
            performMediaMaintenance: {},
            clearDeliveredNotifications: { threads in
                clearedThreads.withLock { $0.append(threads) }
            },
            activationAllowed: { true },
            userTorEnabled: { userTorEnabled },
            disconnectNostrRelays: {},
            resetAllNostrConnections: {},
            rebuildTorURLSession: {},
            configurePushExtensionSyncProviders: { _, _, _ in },
            refreshPushRegistrationIfNeeded: {
                refreshPushCalls.withLock { $0 += 1 }
            },
            addCrewInviteFavorite: { noise, npub, nick in
                crewInvites.withLock { $0.append((noise, npub, nick)) }
            },
            hasLinkedDevices: { false },
            syncPendingCashuWithMints: {
                syncCashuCalls.withLock { $0 += 1 }
            },
            torGoDormantOnBackground: {},
            torEnsureRunningOnForeground: {},
            torAwaitReady: { _ in true }
        )
        deps.torIsReady = { torIsReady }
        deps.notificationCenter = NotificationCenter()
        deps.shouldRequestNotificationsAtStart = { false }
        deps.registerNotificationCategories = {}
        deps.requestNotificationAuthorization = {}
        return deps
    }

    @Test("handleOpenURL teleports valid geohash links, ignores invalid ones, and handles signed crew invite links")
    func handleOpenURLGeohashAndCrewInvite() async throws {
        let locationManager = makeLocationManager()
        let clearedThreads = Box<[Set<String>]>([])
        let crewInvites = Box<[(Data, String?, String)]>([])

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(
                locationManager: locationManager,
                clearedThreads: clearedThreads,
                crewInvites: crewInvites
            )
        )

        // Valid geohash deep link ends private chat, teleports, and clears thread notifications.
        runtime.chatViewModel.selectedPrivateChatPeer = PeerID(str: "0123456789abcdef")
        runtime.handleOpenURL(URL(string: "bitchat://geohash/U4PRU")!)
        #expect(runtime.chatViewModel.selectedPrivateChatPeer == nil)
        let expectedChannel = ChannelID.location(GeohashChannel(level: .city, geohash: "u4pru"))
        let teleported = await TestHelpers.waitUntil(
            { locationManager.selectedChannel == expectedChannel },
            timeout: TestConstants.longTimeout
        )
        #expect(teleported)
        #expect(clearedThreads.withLock { $0 }.contains([NotificationService.geohashThreadID(for: "u4pru")]))

        // 1-character geohash deep links (precision-1 globe cells) also teleport cleanly.
        runtime.handleOpenURL(URL(string: "bitchat://geohash/U")!)
        let expectedSingleCharChannel = ChannelID.location(GeohashChannel(level: .region, geohash: "u"))
        let teleportedSingleChar = await TestHelpers.waitUntil(
            { locationManager.selectedChannel == expectedSingleCharChannel },
            timeout: TestConstants.longTimeout
        )
        #expect(teleportedSingleChar)
        #expect(clearedThreads.withLock { $0 }.contains([NotificationService.geohashThreadID(for: "u")]))

        // Invalid geohash link is ignored.
        let countBefore = clearedThreads.withLock { $0.count }
        runtime.handleOpenURL(URL(string: "bitchat://geohash/not-valid-!!!")!)
        #expect(clearedThreads.withLock { $0.count } == countBefore)

        // Signed crew invite deep link records favorite and posts system notice.
        let inviter = try NostrIdentity.generate()
        let inviterNoise = Data((1...32).map(UInt8.init))
        let inviterSigning = Data((33...64).map(UInt8.init))
        let member = GroupMember(
            fingerprint: inviterNoise.sha256Fingerprint(),
            signingKey: inviterSigning,
            nickname: "Alice",
            nostrPubkeyHex: inviter.publicKeyHex
        )
        let group = BitchatGroup(
            groupID: Data(repeating: 0x42, count: 16),
            name: "Summit",
            epoch: 1,
            members: [member],
            creatorFingerprint: member.fingerprint,
            crewModeEnabled: true
        )
        let invite = try #require(CrewInvite.makeSigned(
            group: group,
            inviterNickname: "Alice",
            inviterNoisePublicKey: inviterNoise,
            inviterSigningPublicKey: inviterSigning,
            inviterNostrIdentity: inviter
        ))
        let crewURL = try #require(invite.universalURL)
        runtime.handleOpenURL(crewURL)
        let recorded = crewInvites.withLock { $0 }
        #expect(recorded.count == 1)
        #expect(recorded[0].0 == inviterNoise)
        #expect(recorded[0].1 == inviter.npub)
        #expect(recorded[0].2 == "Alice")
    }

    @Test("AppRuntime start wires Tor status announcement, relay reconnect handling, and foreground Cashu/push refresh")
    func startRelayReconnectAndDidBecomeActive() async {
        let loc1 = makeLocationManager()
        let nostrSubject = CurrentValueSubject<Bool, Never>(false)
        let refreshPushCalls = Box<Int>(0)
        let syncCashuCalls = Box<Int>(0)

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(
                locationManager: loc1,
                torEnforced: true,
                userTorEnabled: true,
                torAutoStartAllowed: true,
                nostrConnected: nostrSubject.eraseToAnyPublisher(),
                refreshPushCalls: refreshPushCalls,
                syncCashuCalls: syncCashuCalls
            )
        )

        runtime.chatViewModel.setPanicRecoveryBlocked(false)
        #expect(runtime.chatViewModel.networkActivationAllowed)
        #expect(runtime.chatViewModel.torPendingActivity == nil)
        runtime.start()
        // Starting twice is idempotent.
        runtime.start()
        #expect(runtime.chatViewModel.torPendingActivity == .starting)

        // Drive initial connect -> disconnect -> reconnect transitions.
        nostrSubject.send(true)
        nostrSubject.send(false)
        nostrSubject.send(true)

        // Foreground activation refreshes Cashu mint state and push registration.
        runtime.handleDidBecomeActiveNotification()
        let synced = await TestHelpers.waitUntil(
            { syncCashuCalls.withLock { $0 } >= 1 && refreshPushCalls.withLock { $0 } >= 2 },
            timeout: TestConstants.longTimeout
        )
        #expect(synced)

        // Dev-bypass Tor announcement branch on a fresh runtime.
        let loc2 = makeLocationManager()
        let runtimeBypass = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(
                locationManager: loc2,
                torEnforced: false,
                userTorEnabled: false,
                torAutoStartAllowed: false
            )
        )
        runtimeBypass.chatViewModel.setPanicRecoveryBlocked(false)
        runtimeBypass.start()
        #expect(runtimeBypass.chatViewModel.torPendingActivity == nil)
        #expect(runtimeBypass.chatViewModel.torTransientStatus == nil)
    }

    @Test("Closing network activation or posting TorDidStop clears pending and visible transient Tor banners")
    func activationGateClosingAndTorDidStopClearTransientBanner() async {
        let loc = makeLocationManager()
        let center = NotificationCenter()
        let activationSubject = CurrentValueSubject<Bool, Never>(true)
        var deps = makeDeps(
            locationManager: loc,
            torEnforced: true,
            userTorEnabled: true,
            torAutoStartAllowed: true,
            torIsReady: false
        )
        deps.notificationCenter = center
        deps.activationAllowed = { activationSubject.value }
        deps.activationAllowedPublisher = { activationSubject.eraseToAnyPublisher() }

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )
        runtime.chatViewModel.setPanicRecoveryBlocked(false)
        runtime.chatViewModel.torTransientBannerDebounce = 0.05
        runtime.start()

        // Wait for the initial `.starting` banner to surface.
        let surfaced = await TestHelpers.waitUntil({ runtime.chatViewModel.torTransientStatus == .starting })
        #expect(surfaced)

        // Reachability drops -> activation gate closes -> transient banner clears immediately.
        activationSubject.send(false)
        let clearedOnGateClose = await TestHelpers.waitUntil({
            runtime.chatViewModel.torTransientStatus == nil && runtime.chatViewModel.torPendingActivity == nil
        })
        #expect(clearedOnGateClose)

        // Reopen activation and start a restart; verify `.TorDidStop` also clears an in-flight debounce.
        activationSubject.send(true)
        runtime.chatViewModel.handleTorWillRestart()
        #expect(runtime.chatViewModel.torPendingActivity == .restarting)
        center.post(name: .TorDidStop, object: nil)
        let clearedOnStop = await TestHelpers.waitUntil({
            runtime.chatViewModel.torPendingActivity == nil && runtime.chatViewModel.torTransientStatus == nil
        })
        #expect(clearedOnStop)
        try? await Task.sleep(nanoseconds: 80_000_000)
        #expect(runtime.chatViewModel.torTransientStatus == nil)
    }

    @Test("PushNotificationExtensionBridge.recordSeenEventIDs deduplicates and enforces ring-buffer cap")
    func pushSeenEventIDsRingBuffer() {
        let suiteName = "push-seen-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Empty inputs are ignored.
        PushNotificationExtensionBridge.recordSeenEventIDs(["", ""], in: defaults)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey) == nil)

        // Deduplicates IDs while preserving order.
        PushNotificationExtensionBridge.recordSeenEventIDs(["evt-1", "evt-2", "evt-1"], in: defaults)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey) == ["evt-1", "evt-2"])

        // Exceeding ring buffer cap (512) drops oldest entries and retains newest.
        let overflow = (0..<600).map { "id-\($0)" }
        PushNotificationExtensionBridge.recordSeenEventIDs(overflow, in: defaults)
        let stored = defaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey) ?? []
        #expect(stored.count <= 512)
        #expect(stored.count >= 256)
        #expect(stored.last == "id-599")
        #expect(!stored.contains("evt-1"))
    }

    private struct PushWakeTestHarness {
        let runtime: AppRuntime
        let defaults: UserDefaults
        let suiteName: String
        let events: Box<[String]>
        let torForeground: Box<Bool>
        let activationAllowed: Box<Bool>
    }

    private func makePushWakeHarness(
        backgroundedAtLaunch: Bool = false,
        initialActivationAllowed: Bool = true,
        torEnforced: Bool = true,
        initialTorAutoStartAllowed: Bool = true,
        pushWakeupEnabled: Bool = true,
        torAwaitResult: Bool = true,
        onSleep: (@Sendable () async -> Void)? = nil
    ) throws -> PushWakeTestHarness {
        let suiteName = "runtime-push-wake-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        PushWakeupSettings.setEnabled(pushWakeupEnabled, in: defaults)

        let events = Box<[String]>([])
        let torForeground = Box(true)
        let torReady = Box(false)
        let activationAllowed = Box(initialActivationAllowed)
        let torAutoStartAllowed = Box(initialTorAutoStartAllowed)

        let pushService = PushWakeupService(
            keychain: PreviewKeychainManager(),
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { activationAllowed.withLock { $0 } },
                isTorEnabled: { torEnforced },
                awaitTorReady: { false },
                isStealthMode: { false },
                performRequest: { _ in throw URLError(.notConnectedToInternet) },
                currentNostrIdentity: { nil },
                requestSystemPushRegistration: {},
                now: { Date() }
            )
        )

        var deps = makeDeps(
            locationManager: makeLocationManager(),
            torEnforced: torEnforced,
            userTorEnabled: torEnforced,
            torAutoStartAllowed: initialTorAutoStartAllowed
        )
        deps.activationAllowed = { activationAllowed.withLock { $0 } }
        deps.torIsAutoStartAllowed = { torAutoStartAllowed.withLock { $0 } }
        deps.startNetworkActivation = {
            events.withLock { $0.append("startNetworkActivation") }
            activationAllowed.withLock { $0 = true }
            torAutoStartAllowed.withLock { $0 = torEnforced }
        }
        deps.disconnectNostrRelays = {
            events.withLock { $0.append("disconnectNostrRelays") }
        }
        deps.connectNostrRelays = {
            events.withLock { $0.append("connectNostrRelays") }
        }
        deps.resetAllNostrConnections = {
            events.withLock { $0.append("resetAllNostrConnections") }
        }
        deps.rebuildTorURLSession = {
            events.withLock { $0.append("rebuildTorURLSession") }
        }
        deps.performPushBackgroundWakeFetch = { budget, work in
            await pushService.performBackgroundWakeFetch(budgetSeconds: budget, fetchAction: work)
        }
        deps.torIsReady = { torReady.withLock { $0 } }
        deps.setTorAppForeground = { isForeground in
            torForeground.withLock { $0 = isForeground }
            events.withLock { $0.append("setTorAppForeground(\(isForeground))") }
        }
        deps.torGoDormantOnBackground = {
            torReady.withLock { $0 = false }
            events.withLock { $0.append("torGoDormantOnBackground") }
        }
        deps.torEnsureRunningOnForeground = {
            events.withLock { $0.append("torEnsureRunningOnForeground") }
        }
        deps.torAwaitReady = { _ in
            let canStart = torForeground.withLock { $0 } && torAutoStartAllowed.withLock { $0 }
            let resolved = canStart && torAwaitResult
            events.withLock { $0.append("torAwaitReady(\(resolved))") }
            torReady.withLock { $0 = resolved }
            return resolved
        }
        deps.isApplicationBackgrounded = { backgroundedAtLaunch }
        deps.isPushWakeupEnabled = { pushWakeupEnabled }
        deps.pushWakeupSyncDurationSeconds = 0
        deps.sleepForPushWakeup = { _ in
            if let onSleep {
                await onSleep()
            }
        }

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )

        return PushWakeTestHarness(
            runtime: runtime,
            defaults: defaults,
            suiteName: suiteName,
            events: events,
            torForeground: torForeground,
            activationAllowed: activationAllowed
        )
    }

    @Test("Warm background silent push wakes dormant Tor, rebuilds session, connects relays, and restores dormancy")
    func warmBackgroundSilentPushWakesTorAndRestoresDormancy() async throws {
        let harness = try makePushWakeHarness()
        defer { harness.defaults.removePersistentDomain(forName: harness.suiteName) }

        harness.runtime.chatViewModel.setAppActive(false)
        harness.torForeground.withLock { $0 = false }

        let outcome = await harness.runtime.handleSilentPushWakeup(userInfo: [:])

        #expect(outcome == .noData)
        #expect(harness.events.withLock { $0 } == [
            "setTorAppForeground(true)",
            "torEnsureRunningOnForeground",
            "torAwaitReady(true)",
            "rebuildTorURLSession",
            "resetAllNostrConnections",
            "disconnectNostrRelays",
            "setTorAppForeground(false)",
            "torGoDormantOnBackground"
        ])
        #expect(!harness.torForeground.withLock { $0 })
        #expect(harness.runtime.didEnterBackground)
        #expect(AppRuntime.resolveForegroundNostrReconnectAction(
            didEnterBackground: harness.runtime.didEnterBackground,
            activationAllowed: true,
            userTorEnabled: true,
            torAutoStartAllowed: true
        ) == .awaitTorAndReconnect)
    }

    @Test("Warm background silent push fails without connecting relays when Tor readiness fails")
    func warmBackgroundSilentPushReturnsFailedWhenTorReadinessFails() async throws {
        let harness = try makePushWakeHarness(torAwaitResult: false)
        defer { harness.defaults.removePersistentDomain(forName: harness.suiteName) }

        harness.runtime.chatViewModel.setAppActive(false)
        let outcome = await harness.runtime.handleSilentPushWakeup(userInfo: [:])

        #expect(outcome == .failed)
        let recorded = harness.events.withLock { $0 }
        #expect(!recorded.contains("rebuildTorURLSession"))
        #expect(!recorded.contains("connectNostrRelays"))
        #expect(!recorded.contains("resetAllNostrConnections"))
        #expect(recorded.contains("setTorAppForeground(true)"))
        #expect(recorded.contains("torEnsureRunningOnForeground"))
        #expect(recorded.contains("setTorAppForeground(false)"))
        #expect(recorded.contains("torGoDormantOnBackground"))
    }

    @Test("Cold background launch seeds background posture, starts network activation on wake, and skips activation when push is disabled")
    func coldBackgroundLaunchWakeAndDisabledPushGuard() async throws {
        let harness = try makePushWakeHarness(
            backgroundedAtLaunch: true,
            initialActivationAllowed: false,
            initialTorAutoStartAllowed: false,
            pushWakeupEnabled: true
        )
        defer { harness.defaults.removePersistentDomain(forName: harness.suiteName) }

        #expect(!harness.runtime.chatViewModel.isAppActive)
        #expect(!harness.torForeground.withLock { $0 })
        #expect(harness.runtime.didEnterBackground)
        #expect(harness.events.withLock { $0 } == ["setTorAppForeground(false)"])

        harness.events.withLock { $0.removeAll() }
        let outcome = await harness.runtime.handleSilentPushWakeup(userInfo: [:])

        #expect(outcome == .noData)
        #expect(harness.activationAllowed.withLock { $0 })
        #expect(!harness.torForeground.withLock { $0 })
        #expect(harness.runtime.didEnterBackground)
        #expect(!harness.runtime.chatViewModel.isAppActive)
        #expect(harness.events.withLock { $0 } == [
            "startNetworkActivation",
            "setTorAppForeground(true)",
            "torEnsureRunningOnForeground",
            "torAwaitReady(true)",
            "rebuildTorURLSession",
            "resetAllNostrConnections",
            "disconnectNostrRelays",
            "setTorAppForeground(false)",
            "torGoDormantOnBackground"
        ])

        // Cold activation where performPushBackgroundWakeFetch exits before running
        // fetchAction still disconnects relays opened synchronously by startNetworkActivation().
        var preBailEvents: [String] = []
        var bailDeps = makeDeps(
            locationManager: makeLocationManager(),
            torEnforced: false,
            userTorEnabled: false,
            torAutoStartAllowed: false
        )
        bailDeps.activationAllowed = { false }
        bailDeps.startNetworkActivation = { preBailEvents.append("startNetworkActivation") }
        bailDeps.disconnectNostrRelays = { preBailEvents.append("disconnectNostrRelays") }
        bailDeps.performPushBackgroundWakeFetch = { _, _ in .noData }
        bailDeps.setTorAppForeground = { _ in }
        bailDeps.isApplicationBackgrounded = { true }
        bailDeps.isPushWakeupEnabled = { true }
        let bailRuntime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: bailDeps
        )
        #expect(await bailRuntime.handleSilentPushWakeup(userInfo: [:]) == .noData)
        #expect(preBailEvents == ["startNetworkActivation", "disconnectNostrRelays"])
        #expect(bailRuntime.didEnterBackground)

        // Disabled push / Stealth Mode must never trigger network activation on cold launch.
        let disabledHarness = try makePushWakeHarness(
            backgroundedAtLaunch: true,
            initialActivationAllowed: false,
            initialTorAutoStartAllowed: false,
            pushWakeupEnabled: false
        )
        defer { disabledHarness.defaults.removePersistentDomain(forName: disabledHarness.suiteName) }
        disabledHarness.events.withLock { $0.removeAll() }

        let disabledOutcome = await disabledHarness.runtime.handleSilentPushWakeup(userInfo: [:])
        #expect(disabledOutcome == .noData)
        #expect(!disabledHarness.activationAllowed.withLock { $0 })
        #expect(disabledHarness.events.withLock { $0 }.isEmpty)
    }

    @Test("Overlapping background wakes hold a wake lease so Wake 1 exit does not drop Tor or relays under Wake 2")
    func overlappingBackgroundWakesPreserveTorAndRelaysUntilFinalExit() async throws {
        let sleepCallCount = Box(0)
        let wake1EnteredSleep = WakeAsyncGate()
        let releaseWake1 = WakeAsyncGate()
        let wake2EnteredSleep = WakeAsyncGate()
        let releaseWake2 = WakeAsyncGate()

        let harness = try makePushWakeHarness(onSleep: {
            let index = sleepCallCount.withLock { count -> Int in
                count += 1
                return count
            }
            if index == 1 {
                await wake1EnteredSleep.open()
                await releaseWake1.wait()
            } else {
                await wake2EnteredSleep.open()
                await releaseWake2.wait()
            }
        })
        defer { harness.defaults.removePersistentDomain(forName: harness.suiteName) }

        harness.runtime.chatViewModel.setAppActive(false)

        let runtime = harness.runtime
        let wake1 = Task { @MainActor in
            await runtime.handleSilentPushWakeup(userInfo: [:])
        }
        await wake1EnteredSleep.wait()

        let wake2 = Task { @MainActor in
            await runtime.handleSilentPushWakeup(userInfo: [:])
        }
        await wake2EnteredSleep.wait()

        // Both wakes share a single Tor wake & session rebuild; neither has torn down yet.
        let activeEvents = harness.events.withLock { $0 }
        #expect(activeEvents.filter { $0 == "setTorAppForeground(true)" }.count == 1)
        #expect(activeEvents.filter { $0 == "rebuildTorURLSession" }.count == 1)
        #expect(activeEvents.filter { $0 == "resetAllNostrConnections" }.count == 1)
        #expect(activeEvents.filter { $0 == "connectNostrRelays" }.count == 1)
        #expect(!activeEvents.contains("disconnectNostrRelays"))

        // Releasing Wake 1 while Wake 2 is still in flight leaves relays and Tor awake.
        await releaseWake1.open()
        let outcome1 = await wake1.value
        #expect(outcome1 == .noData)
        let midEvents = harness.events.withLock { $0 }
        #expect(!midEvents.contains("disconnectNostrRelays"))
        #expect(!midEvents.contains("torGoDormantOnBackground"))

        // Releasing Wake 2 drops lease count to 0 and tears down relays & Tor once.
        await releaseWake2.open()
        let outcome2 = await wake2.value
        #expect(outcome2 == .noData)
        let finalEvents = harness.events.withLock { $0 }
        #expect(finalEvents.filter { $0 == "disconnectNostrRelays" }.count == 1)
        #expect(finalEvents.filter { $0 == "torGoDormantOnBackground" }.count == 1)
        #expect(finalEvents.filter { $0 == "setTorAppForeground(false)" }.count == 1)
    }

    @Test("Foreground wakeup and background-to-foreground transition do not tear down active Tor or relays")
    func foregroundTransitionDuringWakePreservesConnections() async throws {
        let wakeEnteredSleep = WakeAsyncGate()
        let releaseWake = WakeAsyncGate()
        let harness = try makePushWakeHarness(onSleep: {
            await wakeEnteredSleep.open()
            await releaseWake.wait()
        })
        defer { harness.defaults.removePersistentDomain(forName: harness.suiteName) }

        // Background wake gets foregrounded before sync finishes -> defer leaves Tor & relays up.
        harness.runtime.chatViewModel.setAppActive(false)
        let runtime = harness.runtime
        let wakeTask = Task { @MainActor in
            await runtime.handleSilentPushWakeup(userInfo: [:])
        }
        await wakeEnteredSleep.wait()
        harness.runtime.chatViewModel.setAppActive(true)
        await releaseWake.open()
        #expect(await wakeTask.value == .noData)
        let afterForegroundedWake = harness.events.withLock { $0 }
        #expect(!afterForegroundedWake.contains("disconnectNostrRelays"))
        #expect(!afterForegroundedWake.contains("torGoDormantOnBackground"))

        // Pure foreground wakeup also preserves relays and Tor foreground state.
        let foregroundHarness = try makePushWakeHarness()
        defer { foregroundHarness.defaults.removePersistentDomain(forName: foregroundHarness.suiteName) }
        foregroundHarness.runtime.chatViewModel.setAppActive(true)
        let fgOutcome = await foregroundHarness.runtime.handleSilentPushWakeup(userInfo: [:])
        #expect(fgOutcome == .noData)
        let fgEvents = foregroundHarness.events.withLock { $0 }
        #expect(fgEvents == ["connectNostrRelays"])
    }

    @Test("Closing network activation mid-Tor-await fails wake without rebuilding session or connecting relays")
    func activationClosedDuringTorAwaitFailsWithoutRelayConnect() async throws {
        let suiteName = "runtime-push-activation-closed-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        PushWakeupSettings.setEnabled(true, in: defaults)

        let events = Box<[String]>([])
        let activationAllowed = Box(true)
        let pushService = PushWakeupService(
            keychain: PreviewKeychainManager(),
            defaults: defaults,
            dependencies: .init(
                isNetworkActivationAllowed: { activationAllowed.withLock { $0 } },
                isTorEnabled: { true },
                awaitTorReady: { false },
                isStealthMode: { false },
                performRequest: { _ in throw URLError(.notConnectedToInternet) },
                currentNostrIdentity: { nil },
                requestSystemPushRegistration: {},
                now: { Date() }
            )
        )

        var deps = makeDeps(locationManager: makeLocationManager(), torEnforced: true, userTorEnabled: true, torAutoStartAllowed: true)
        deps.activationAllowed = { activationAllowed.withLock { $0 } }
        deps.torIsAutoStartAllowed = { true }
        deps.disconnectNostrRelays = { events.withLock { $0.append("disconnectNostrRelays") } }
        deps.connectNostrRelays = { events.withLock { $0.append("connectNostrRelays") } }
        deps.resetAllNostrConnections = { events.withLock { $0.append("resetAllNostrConnections") } }
        deps.rebuildTorURLSession = { events.withLock { $0.append("rebuildTorURLSession") } }
        deps.performPushBackgroundWakeFetch = { budget, work in
            await pushService.performBackgroundWakeFetch(budgetSeconds: budget, fetchAction: work)
        }
        deps.torIsReady = { false }
        deps.setTorAppForeground = { flag in events.withLock { $0.append("setTorAppForeground(\(flag))") } }
        deps.torGoDormantOnBackground = { events.withLock { $0.append("torGoDormantOnBackground") } }
        deps.torEnsureRunningOnForeground = { events.withLock { $0.append("torEnsureRunningOnForeground") } }
        deps.torAwaitReady = { _ in
            // Network activation closes while Tor is waking (e.g., offline loss or policy revoke).
            activationAllowed.withLock { $0 = false }
            return true
        }
        deps.isApplicationBackgrounded = { true }
        deps.isPushWakeupEnabled = { true }
        deps.pushWakeupSyncDurationSeconds = 0
        deps.sleepForPushWakeup = { _ in }

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps,
            transport: MockTransport(),
            userDefaults: defaults
        )

        let outcome = await runtime.handleSilentPushWakeup(userInfo: [:])
        #expect(outcome == .failed)
        #expect(pushService.lastWakeupAt == nil)
        let recorded = events.withLock { $0 }
        #expect(!recorded.contains("rebuildTorURLSession"))
        #expect(!recorded.contains("connectNostrRelays"))
        #expect(!recorded.contains("resetAllNostrConnections"))
        #expect(recorded.contains("torGoDormantOnBackground"))
    }

    @Test("Cold background launch restores active foreground posture and Tor/Nostr on didBecomeActive without scenePhase change")
    func coldBackgroundLaunchRestoresForegroundOnDidBecomeActive() async throws {
        let suiteName = "runtime-cold-bg-open-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let isBackgrounded = Box(true)
        let torForeground = Box(true)
        let torReady = Box(false)
        let events = Box<[String]>([])
        let activationSubject = PassthroughSubject<Bool, Never>()
        let activationAllowed = Box(false)
        let torEntered = WakeAsyncGate()
        let releaseTor = WakeAsyncGate()

        var deps = makeDeps(locationManager: makeLocationManager(), torEnforced: true, userTorEnabled: true, torAutoStartAllowed: true)
        deps.prefetchGeoRelays = { events.withLock { $0.append("prefetchGeoRelays") } }
        deps.activationAllowedPublisher = { activationSubject.eraseToAnyPublisher() }
        deps.activationAllowed = { activationAllowed.withLock { $0 } }
        deps.torIsAutoStartAllowed = { true }
        deps.startNetworkActivation = {
            activationAllowed.withLock { $0 = true }
            activationSubject.send(true)
        }
        deps.rebuildTorURLSession = { events.withLock { $0.append("rebuildTorURLSession") } }
        deps.resetAllNostrConnections = { events.withLock { $0.append("resetAllNostrConnections") } }
        deps.torIsReady = { torReady.withLock { $0 } }
        deps.setTorAppForeground = { flag in
            torForeground.withLock { $0 = flag }
            events.withLock { $0.append("setTorAppForeground(\(flag))") }
        }
        deps.torEnsureRunningOnForeground = { events.withLock { $0.append("torEnsureRunningOnForeground") } }
        deps.torAwaitReady = { _ in
            await torEntered.open()
            await releaseTor.wait()
            torReady.withLock { $0 = true }
            return true
        }
        deps.isApplicationBackgrounded = { isBackgrounded.withLock { $0 } }

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps,
            transport: MockTransport(),
            userDefaults: defaults
        )
        #expect(runtime.didEnterBackground)
        #expect(!runtime.chatViewModel.isAppActive)
        #expect(!torForeground.withLock { $0 })

        // Simulate a background push activating network while cold (geo work stays deferred).
        activationAllowed.withLock { $0 = true }
        activationSubject.send(true)
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(!events.withLock { $0 }.contains("prefetchGeoRelays"))

        // User opens the app: UIApplication posts didBecomeActive without SwiftUI emitting a scenePhase change.
        isBackgrounded.withLock { $0 = false }
        runtime.handleDidBecomeActiveNotification()
        #expect(!runtime.didEnterBackground)
        #expect(runtime.chatViewModel.isAppActive)
        #expect(torForeground.withLock { $0 })
        await torEntered.wait()

        // A follow-up `start()` or active transition while `torAwaitReady` is still pending
        // must not cancel the in-flight `foregroundTorReconnectTask`.
        runtime.start()
        runtime.handleDidBecomeActiveNotification()
        await releaseTor.open()

        let reconnected = await TestHelpers.waitUntil(
            { events.withLock { $0 }.contains("resetAllNostrConnections") },
            timeout: TestConstants.settleTimeout
        )
        #expect(reconnected)
        let recorded = events.withLock { $0 }
        #expect(recorded.contains("prefetchGeoRelays"))
        #expect(recorded.filter { $0 == "rebuildTorURLSession" }.count == 1)
        #expect(recorded.filter { $0 == "resetAllNostrConnections" }.count == 1)
        #expect(recorded.contains("torEnsureRunningOnForeground"))
    }

    @Test("Notification responses bump landing tokens and snapshot unread anchors even when the conversation is already open")
    func notificationResponsesTriggerLandingAndUnreadAnchors() async {
        let locationManager = makeLocationManager()
        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(locationManager: locationManager)
        )
        let peerID = PeerID(str: "0102030405060708")
        let convID = ConversationID.directPeer(peerID)

        // Seed 2 read messages + 2 unread messages in the DM.
        for i in 0..<4 {
            runtime.conversations.append(
                BitchatMessage(
                    id: "dm-\(i)",
                    sender: "Alice",
                    content: "msg \(i)",
                    timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peerID
                ),
                to: convID
            )
        }
        runtime.conversations.markUnread(convID, firstUnreadMessageID: "dm-2")

        let initialPrivateToken = runtime.privateInboxModel.landingRequestToken
        runtime.handleNotificationResponse(
            identifier: "private-test-1",
            userInfo: ["peerID": peerID.id]
        )

        #expect(runtime.privateInboxModel.selectedPeerID == peerID)
        #expect(runtime.privateInboxModel.unreadAnchorMessageID(for: peerID) == "dm-2")
        #expect(runtime.privateInboxModel.landingRequestToken == initialPrivateToken + 1)

        // Tapping a second notification while the SAME DM is already open still bumps
        // the landing token so an already-mounted sheet scrolls to the new message.
        runtime.conversations.append(
            BitchatMessage(
                id: "dm-4",
                sender: "Alice",
                content: "arrived while backgrounded",
                timestamp: Date(timeIntervalSince1970: 1_700_000_010),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peerID
            ),
            to: convID
        )
        runtime.conversations.clearSessionUnreadAnchor(for: convID)
        runtime.conversations.markUnread(convID, firstUnreadMessageID: "dm-4")

        runtime.handleNotificationResponse(
            identifier: "private-test-2",
            userInfo: ["peerID": peerID.id]
        )
        #expect(runtime.privateInboxModel.unreadAnchorMessageID(for: peerID) == "dm-4")
        #expect(runtime.privateInboxModel.landingRequestToken == initialPrivateToken + 2)

        // Nearby mesh notification bumps the public landing token.
        let initialPublicToken = runtime.publicChatModel.landingRequestToken
        runtime.handleNotificationResponse(
            identifier: "mention-mesh-1",
            userInfo: ["target": NotificationService.nearbyTargetValue]
        )
        #expect(runtime.publicChatModel.landingRequestToken == initialPublicToken + 1)

        // Geohash notification switches Place mode back to chat and bumps public landing.
        let initialPlaceModeToken = runtime.appChromeModel.requestPlaceChatModeToken
        runtime.handleNotificationResponse(
            identifier: "geo-activity-u4pru",
            userInfo: ["deeplink": "bitchat://geohash/u4pru"]
        )
        #expect(runtime.appChromeModel.requestPlaceChatModeToken == initialPlaceModeToken + 1)
        #expect(runtime.publicChatModel.landingRequestToken == initialPublicToken + 2)
    }

    @Test("Banner retryTor routes through AppRuntimeDependencies, reconnects relays on ready, and clears stale banner when gate is closed")
    func appChromeRetryTorRoutesThroughRuntimeAndClearsStaleBlockedBanner() async throws {
        let suiteName = "runtime-tor-retry-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let events = Box<[String]>([])
        let activationAllowed = Box(true)
        let activationSubject = PassthroughSubject<Bool, Never>()
        let readyGate = WakeAsyncGate()

        var deps = makeDeps(locationManager: makeLocationManager(), torEnforced: true, userTorEnabled: true, torAutoStartAllowed: true)
        deps.activationAllowedPublisher = { activationSubject.eraseToAnyPublisher() }
        deps.activationAllowed = { activationAllowed.withLock { $0 } }
        deps.torRetryBootstrap = { events.withLock { $0.append("torRetryBootstrap") } }
        deps.prefetchGeoRelays = { events.withLock { $0.append("prefetchGeoRelays") } }
        deps.resetAllNostrConnections = { events.withLock { $0.append("resetAllNostrConnections") } }
        deps.torAwaitReady = { _ in
            await readyGate.wait()
            return true
        }

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps,
            transport: MockTransport(),
            userDefaults: defaults
        )
        events.withLock { $0.removeAll() }

        // 1. Active gate: tapping Retry via AppChromeModel triggers injected retry + post-ready recovery.
        runtime.chatViewModel.torBlocked = true
        runtime.appChromeModel.retryTor()
        #expect(events.withLock { $0 } == ["torRetryBootstrap"])

        await readyGate.open()
        let recovered = await TestHelpers.waitUntil({
            let log = events.withLock { $0 }
            return log.contains("prefetchGeoRelays") && log.contains("resetAllNostrConnections")
        })
        #expect(recovered)

        // 2. Closing activation gate clears `torBlocked` and prevents dead-button retries.
        runtime.chatViewModel.torBlocked = true
        activationAllowed.withLock { $0 = false }
        activationSubject.send(false)
        let cleared = await TestHelpers.waitUntil({ !runtime.chatViewModel.torBlocked && !runtime.appChromeModel.torBlocked })
        #expect(cleared)

        let countBeforeClosedTap = events.withLock { $0.count }
        runtime.appChromeModel.retryTor()
        #expect(events.withLock { $0.count } == countBeforeClosedTap)
    }
}

private actor WakeAsyncGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { cont in
            continuations.append(cont)
        }
    }

    func open() {
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        for cont in pending {
            cont.resume()
        }
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
