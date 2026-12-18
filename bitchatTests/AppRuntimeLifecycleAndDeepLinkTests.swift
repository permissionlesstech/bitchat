//
// AppRuntimeLifecycleAndDeepLinkTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import CryptoKit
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
            configurePushExtensionSyncProviders: { _, _, _, _ in },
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

    #if os(macOS)
    @Test("handleMacDidBecomeActiveNotification prunes expired private messages before marking visible messages as read and guards on networkActivationAllowed")
    func macActivationPrunesExpiredPrivateMessagesBeforeMarkingRead() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let locationManager = makeLocationManager()
            let suiteName = "runtime-mac-active-prune-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let transport = MockTransport()
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: makeDeps(locationManager: locationManager),
                transport: transport,
                userDefaults: defaults
            )

            let peer = PeerID(str: "0123456789abcdef")
            transport.connectedPeers.insert(peer)
            let convID = ConversationID.directPeer(peer)
            let now = Date()
            let expiredMsg = BitchatMessage(
                id: "mac-active-expired-1",
                sender: "Alice",
                content: "expired before focus",
                timestamp: now.addingTimeInterval(-(25 * 3_600)),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peer
            )
            let freshMsg = BitchatMessage(
                id: "mac-active-fresh-1",
                sender: "Alice",
                content: "still active",
                timestamp: now.addingTimeInterval(-30),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peer
            )
            _ = runtime.conversations.append(expiredMsg, to: convID)
            _ = runtime.conversations.append(freshMsg, to: convID)
            runtime.chatViewModel.encryptedHistoryStore.setTimer(.hours24, for: peer)
            runtime.chatViewModel.selectedPrivateChatPeer = peer
            runtime.chatViewModel.setAppActive(false)

            // Blocked panic-recovery state still marks app active but must not prune or emit read receipts.
            runtime.chatViewModel.setPanicRecoveryBlocked(true)
            runtime.handleMacDidBecomeActiveNotification()
            #expect(runtime.chatViewModel.isAppActive)
            #expect(runtime.conversations.conversationsByID[convID]?.messages.map(\.id) == [
                "mac-active-expired-1",
                "mac-active-fresh-1"
            ])
            #expect(transport.sentReadReceipts.isEmpty)

            // Unblocked activation prunes expired messages before marking remaining visible messages read.
            runtime.chatViewModel.setPanicRecoveryBlocked(false)
            runtime.chatViewModel.setAppActive(false)
            runtime.handleMacDidBecomeActiveNotification()
            #expect(runtime.chatViewModel.isAppActive)
            #expect(runtime.conversations.conversationsByID[convID]?.messages.map(\.id) == ["mac-active-fresh-1"])
            let receiptedMessageIDs = transport.sentReadReceipts.map(\.receipt.originalMessageID)
            #expect(receiptedMessageIDs == ["mac-active-fresh-1"])
        }
    }

    @Test("handleMacSystemWake prunes expired private messages even when Nostr activation is disabled and guards on networkActivationAllowed")
    func macSystemWakePrunesExpiredPrivateMessagesOfflineAndOnline() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let offlineLoc = makeLocationManager()
            let offlineSuite = "runtime-mac-wake-offline-\(UUID().uuidString)"
            let offlineDefaults = UserDefaults(suiteName: offlineSuite)!
            defer { offlineDefaults.removePersistentDomain(forName: offlineSuite) }

            var offlineDeps = makeDeps(
                locationManager: offlineLoc,
                torEnforced: false,
                userTorEnabled: false,
                torAutoStartAllowed: false
            )
            offlineDeps.activationAllowed = { false }
            let offlineRuntime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: offlineDeps,
                transport: MockTransport(),
                userDefaults: offlineDefaults
            )

            let peer = PeerID(str: "fedcba9876543210")
            let convID = ConversationID.directPeer(peer)
            let now = Date()
            _ = offlineRuntime.conversations.append(
                BitchatMessage(
                    id: "wake-expired-offline",
                    sender: "Bob",
                    content: "old mesh secret",
                    timestamp: now.addingTimeInterval(-(25 * 3_600)),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                ),
                to: convID
            )
            _ = offlineRuntime.conversations.append(
                BitchatMessage(
                    id: "wake-fresh-offline",
                    sender: "Bob",
                    content: "recent mesh message",
                    timestamp: now.addingTimeInterval(-30),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                ),
                to: convID
            )
            offlineRuntime.chatViewModel.encryptedHistoryStore.setTimer(.hours24, for: peer)

            offlineRuntime.chatViewModel.setPanicRecoveryBlocked(true)
            offlineRuntime.handleMacSystemWake()
            #expect(offlineRuntime.conversations.conversationsByID[convID]?.messages.map(\.id) == [
                "wake-expired-offline",
                "wake-fresh-offline"
            ])

            offlineRuntime.chatViewModel.setPanicRecoveryBlocked(false)
            offlineRuntime.handleMacSystemWake()
            #expect(offlineRuntime.conversations.conversationsByID[convID]?.messages.map(\.id) == [
                "wake-fresh-offline"
            ])

            // Online wake also prunes expired private messages alongside Nostr reconnect.
            let onlineLoc = makeLocationManager()
            let onlineSuite = "runtime-mac-wake-online-\(UUID().uuidString)"
            let onlineDefaults = UserDefaults(suiteName: onlineSuite)!
            defer { onlineDefaults.removePersistentDomain(forName: onlineSuite) }

            var resetCount = 0
            var onlineDeps = makeDeps(
                locationManager: onlineLoc,
                torEnforced: false,
                userTorEnabled: false,
                torAutoStartAllowed: false
            )
            onlineDeps.activationAllowed = { true }
            onlineDeps.resetAllNostrConnections = { resetCount += 1 }
            let onlineRuntime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: onlineDeps,
                transport: MockTransport(),
                userDefaults: onlineDefaults
            )

            _ = onlineRuntime.conversations.append(
                BitchatMessage(
                    id: "wake-expired-online",
                    sender: "Carol",
                    content: "old online secret",
                    timestamp: now.addingTimeInterval(-(25 * 3_600)),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peer
                ),
                to: convID
            )
            onlineRuntime.chatViewModel.encryptedHistoryStore.setTimer(.hours24, for: peer)
            onlineRuntime.handleMacSystemWake()
            #expect(onlineRuntime.conversations.conversationsByID[convID]?.messages.isEmpty == true)
            #expect(resetCount == 1)
        }
    }

    @Test("handleMacDidBecomeActiveNotification flushes unconfirmed Nostr PMs, pending group Nostr deliveries, and pending GeoDMs")
    func macActivationFlushesPendingNostrDeliveries() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let locationManager = makeLocationManager()
            let suiteName = "runtime-mac-active-flush-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let senderIdentity = try NostrIdentity.generate()
            let remotePMIdentity = try NostrIdentity.generate()
            let remoteGroupIdentity = try NostrIdentity.generate()
            let remoteGeoIdentity = try NostrIdentity.generate()

            let relayAccepts = Box<Bool>(false)
            let expectingSends = Box<Bool>(true)
            let blockedSendViolations = Box<Int>(0)
            let dmSends = Box<Int>(0)
            let geoSends = Box<Int>(0)

            let dmNostrTransport = NostrTransport(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: NostrTransport.Dependencies(
                    notificationCenter: NotificationCenter(),
                    loadFavorites: { [:] },
                    favoriteStatusForNoiseKey: { _ in nil },
                    favoriteStatusForPeerID: { _ in nil },
                    currentIdentity: { senderIdentity },
                    registerPendingGiftWrap: { _ in },
                    sendEvent: { _ in },
                    sendEventImmediately: { _, completion in
                        if !expectingSends.withLock({ $0 }) {
                            blockedSendViolations.withLock { $0 += 1 }
                        }
                        dmSends.withLock { $0 += 1 }
                        completion(relayAccepts.withLock { $0 })
                    },
                    scheduleAfter: { _, _ in },
                    relayConnectivity: { Just(true).eraseToAnyPublisher() },
                    peerInteropStore: NostrPeerInteropStore()
                )
            )
            let geoNostrTransport = NostrTransport(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: NostrTransport.Dependencies(
                    notificationCenter: NotificationCenter(),
                    loadFavorites: { [:] },
                    favoriteStatusForNoiseKey: { _ in nil },
                    favoriteStatusForPeerID: { _ in nil },
                    currentIdentity: { senderIdentity },
                    registerPendingGiftWrap: { _ in },
                    sendEvent: { _ in },
                    sendEventImmediately: { _, completion in
                        if !expectingSends.withLock({ $0 }) {
                            blockedSendViolations.withLock { $0 += 1 }
                        }
                        geoSends.withLock { $0 += 1 }
                        completion(relayAccepts.withLock { $0 })
                    },
                    scheduleAfter: { _, _ in },
                    relayConnectivity: { Just(true).eraseToAnyPublisher() },
                    peerInteropStore: NostrPeerInteropStore(),
                    geohashForIdentity: { _ in "u4pru" }
                )
            )

            let allowNostr = Box<Bool>(true)
            var deps = makeDeps(locationManager: locationManager)
            deps.activationAllowed = { allowNostr.withLock { $0 } }

            let transport = MockTransport()
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: deps,
                transport: transport,
                nostrTransport: dmNostrTransport,
                userDefaults: defaults
            )
            defer { runtime.chatViewModel.groupStore.wipe() }
            runtime.chatViewModel.geohashNostrTransportStorage = geoNostrTransport

            // Drain the initial NostrTransport relayConnectivity startup hop before seeding pending work.
            await Task.yield()

            // Seed peer route & group membership before queuing deliveries so Combine
            // route sync runs before the unconfirmed messages are sent.
            let dmNoiseKey = Data(repeating: 0x31, count: 32)
            let dmPeerID = PeerID(hexData: dmNoiseKey)
            let dmMessageID = "mac-flush-dm-1"
            _ = runtime.chatViewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: dmNoiseKey,
                nostrPubkey: remotePMIdentity.publicKeyHex,
                nickname: "Alice"
            )

            let myFingerprint = transport.noiseIdentityFingerprint()
            let myMember = GroupMember(
                fingerprint: myFingerprint,
                signingKey: transport.noiseSigningPublicKeyData(),
                nickname: "Me",
                nostrPubkeyHex: senderIdentity.publicKeyHex
            )
            let remoteFingerprint = Data(repeating: 0x42, count: 32).sha256Fingerprint()
            let remoteMember = GroupMember(
                fingerprint: remoteFingerprint,
                signingKey: Data(repeating: 0x43, count: 32),
                nickname: "Bob",
                nostrPubkeyHex: remoteGroupIdentity.publicKeyHex
            )
            let groupID = Data(repeating: 0x55, count: 16)
            let group = BitchatGroup(
                groupID: groupID,
                name: "Crew",
                epoch: 1,
                members: [myMember, remoteMember],
                creatorFingerprint: myFingerprint
            )
            let groupKey = Data(repeating: 0x66, count: 32)
            #expect(runtime.chatViewModel.groupStore.upsert(group, key: groupKey))
            let groupPeerID = group.peerID

            let routeReady = await TestHelpers.waitUntil(
                { dmNostrTransport.isPeerReachable(dmPeerID) },
                timeout: TestConstants.settleTimeout
            )
            #expect(routeReady)

            // 1. Seed an unconfirmed 1:1 Nostr PM in MessageRouter.
            _ = runtime.conversations.append(
                BitchatMessage(
                    id: dmMessageID,
                    sender: "Me",
                    content: "pending dm",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: "Alice",
                    senderPeerID: transport.myPeerID,
                    deliveryStatus: .sending
                ),
                to: .directPeer(dmPeerID)
            )
            runtime.chatViewModel.messageRouter.sendPrivate(
                "pending dm",
                to: dmPeerID,
                recipientNickname: "Alice",
                messageID: dmMessageID
            )

            // 2. Seed a pending hybrid group Nostr delivery in GroupOutboxStore.
            runtime.chatViewModel.groupCoordinator.sendGroupMessage("pending group", to: groupPeerID)

            // 3. Seed a pending GeoDM in ChatPrivateConversationCoordinator.
            let geoPeerID = PeerID(nostr_: remoteGeoIdentity.publicKeyHex)
            runtime.chatViewModel.registerGeoDMGeohash("u4pru", for: geoPeerID)
            runtime.chatViewModel.registerNostrKeyMapping(remoteGeoIdentity.publicKeyHex, for: geoPeerID)
            runtime.chatViewModel.privateConversationCoordinator.sendGeohashDM("pending geo", to: geoPeerID)

            let initialAttemptsDone = await TestHelpers.waitUntil(
                { dmSends.withLock { $0 } == 2 && geoSends.withLock { $0 } == 1 },
                timeout: TestConstants.settleTimeout
            )
            #expect(initialAttemptsDone)

            let groupMessage = try #require(
                runtime.conversations.conversationsByID[.directPeer(groupPeerID)]?.messages.first
            )
            let geoMessage = try #require(
                runtime.conversations.conversationsByID[.directPeer(geoPeerID)]?.messages.first
            )
            #expect(runtime.conversations.deliveryStatus(forMessageID: dmMessageID) == .sending)
            #expect(groupMessage.deliveryStatus == .sending)
            #expect(geoMessage.deliveryStatus == .sending)

            // Activation while panic-recovery blocked must NOT flush or send Nostr receipts.
            expectingSends.withLock { $0 = false }
            runtime.chatViewModel.setPanicRecoveryBlocked(true)
            #expect(!runtime.chatViewModel.messageRouter.sendReadReceipt(
                ReadReceipt(originalMessageID: "rr-panic-blocked", readerID: transport.myPeerID, readerNickname: "Me"),
                to: dmPeerID
            ))
            runtime.handleMacDidBecomeActiveNotification()
            await Task.yield()
            await Task.yield()
            #expect(blockedSendViolations.withLock { $0 } == 0)
            #expect(dmSends.withLock { $0 } == 2)
            #expect(geoSends.withLock { $0 } == 1)

            // Disabling Nostr activation while `networkActivationAllowed` is true also blocks all three queues and 1:1 Nostr READ receipts.
            runtime.chatViewModel.setPanicRecoveryBlocked(false)
            allowNostr.withLock { $0 = false }
            #expect(!runtime.chatViewModel.canSendGeohashReadReceipt)
            #expect(!runtime.chatViewModel.messageRouter.sendReadReceipt(
                ReadReceipt(originalMessageID: "rr-nostr-disabled", readerID: transport.myPeerID, readerNickname: "Me"),
                to: dmPeerID
            ))
            runtime.handleMacDidBecomeActiveNotification()
            await Task.yield()
            await Task.yield()
            #expect(blockedSendViolations.withLock { $0 } == 0)
            #expect(dmSends.withLock { $0 } == 2)
            #expect(geoSends.withLock { $0 } == 1)
            #expect(runtime.conversations.deliveryStatus(forMessageID: dmMessageID) == .sending)
            #expect(runtime.conversations.deliveryStatus(forMessageID: groupMessage.id) == .sending)
            #expect(runtime.conversations.deliveryStatus(forMessageID: geoMessage.id) == .sending)

            // Relays recover and Nostr activation reopens; macOS activation flushes all three queues cleanly.
            relayAccepts.withLock { $0 = true }
            expectingSends.withLock { $0 = true }
            allowNostr.withLock { $0 = true }
            #expect(runtime.chatViewModel.canSendGeohashReadReceipt)
            runtime.handleMacDidBecomeActiveNotification()

            let flushed = await TestHelpers.waitUntil(
                {
                    dmSends.withLock { $0 } == 4
                        && geoSends.withLock { $0 } == 2
                        && runtime.conversations.deliveryStatus(forMessageID: dmMessageID) == .sent
                        && runtime.conversations.deliveryStatus(forMessageID: groupMessage.id) == .sent
                        && runtime.conversations.deliveryStatus(forMessageID: geoMessage.id) == .sent
                },
                timeout: TestConstants.settleTimeout
            )
            #expect(flushed)
            #expect(blockedSendViolations.withLock { $0 } == 0)
            #expect(dmSends.withLock { $0 } == 4)
            #expect(geoSends.withLock { $0 } == 2)
        }
    }

    @Test("AppRuntime preserves injected nostrTransport and activationAllowed when transport is omitted")
    func macAppRuntimeDefaultTransportForwardsNostrDependencies() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let locationManager = makeLocationManager()
            let allowNostr = Box<Bool>(false)
            var deps = makeDeps(locationManager: locationManager)
            deps.activationAllowed = { allowNostr.withLock { $0 } }

            let injectedNostr = NostrTransport(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: NostrTransport.Dependencies(
                    notificationCenter: NotificationCenter(),
                    loadFavorites: { [:] },
                    favoriteStatusForNoiseKey: { _ in nil },
                    favoriteStatusForPeerID: { _ in nil },
                    currentIdentity: { nil },
                    registerPendingGiftWrap: { _ in },
                    sendEvent: { _ in },
                    sendEventImmediately: { _, completion in completion(false) },
                    scheduleAfter: { _, _ in },
                    relayConnectivity: { Just(false).eraseToAnyPublisher() },
                    peerInteropStore: NostrPeerInteropStore()
                )
            )
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: deps,
                nostrTransport: injectedNostr
            )
            #expect(runtime.chatViewModel.messageRouter.nostrTransport === injectedNostr)
            #expect(!runtime.chatViewModel.isNostrActivationAllowed())
            allowNostr.withLock { $0 = true }
            #expect(runtime.chatViewModel.isNostrActivationAllowed())
        }
    }
    #endif

    @Test("Nostr relay connect transition retries push registration")
    func nostrRelayConnectRetriesPushRegistration() async {
        let locationManager = makeLocationManager()
        let refreshPushCalls = Box<Int>(0)
        let nostrConnected = CurrentValueSubject<Bool, Never>(false)
        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(
                locationManager: locationManager,
                nostrConnected: nostrConnected.eraseToAnyPublisher(),
                refreshPushCalls: refreshPushCalls
            )
        )
        runtime.start()
        let initialSettled = await TestHelpers.waitUntil(
            { refreshPushCalls.withLock { $0 >= 1 } },
            timeout: TestConstants.settleTimeout
        )
        #expect(initialSettled)
        let baseline = refreshPushCalls.withLock { $0 }

        nostrConnected.send(true)
        let retriedOnConnect = await TestHelpers.waitUntil(
            { refreshPushCalls.withLock { $0 >= baseline + 1 } },
            timeout: TestConstants.settleTimeout
        )
        #expect(retriedOnConnect)
    }

    @Test("AppRuntime.applicationWillTerminate cleans ephemeral Blossom media in Everyday mode and wipes cache in Stealth mode")
    func applicationWillTerminateCleansEncryptedMediaCache() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-term-blossom-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("runtime-blossom-cache-\(UUID().uuidString)", isDirectory: true)
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: isolatedCache)
            }

            try BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                try MainActor.assumeIsolated {
                    PrivacyModeSettings.setMode(.everyday, in: defaults)
                    PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)

                    let runtime = AppRuntime(
                        keychain: MockKeychain(),
                        idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                        dependencies: makeDeps(locationManager: makeLocationManager()),
                        transport: MockTransport(),
                        userDefaults: defaults
                    )

                    let ephPlain = TestImageFixtures.makeJPEG(width: 2, height: 2, comment: Data(UUID().uuidString.utf8))
                    let ephSealed = try EncryptedRemoteMedia.seal(plaintext: ephPlain)
                    let ephDesc = EncryptedRemoteMediaDescriptor(
                        v: EncryptedRemoteMediaDescriptor.currentVersion,
                        u: "https://blossom.example.com/\(ephSealed.cipherSha256Hex)",
                        k: Base64URLCoding.encode(ephSealed.keyData),
                        h: ephSealed.cipherSha256Hex,
                        p: ephSealed.plainSha256Hex,
                        m: "image/jpeg",
                        n: "runtime-eph.jpg",
                        s: ephPlain.count
                    )
                    let keepPlain = TestImageFixtures.makeJPEG(width: 2, height: 2, comment: Data(UUID().uuidString.utf8))
                    let keepSealed = try EncryptedRemoteMedia.seal(plaintext: keepPlain)
                    let keepDesc = EncryptedRemoteMediaDescriptor(
                        v: EncryptedRemoteMediaDescriptor.currentVersion,
                        u: "https://blossom.example.com/\(keepSealed.cipherSha256Hex)",
                        k: Base64URLCoding.encode(keepSealed.keyData),
                        h: keepSealed.cipherSha256Hex,
                        p: keepSealed.plainSha256Hex,
                        m: "image/jpeg",
                        n: "runtime-keep.jpg",
                        s: keepPlain.count
                    )

                    _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: ephPlain, descriptor: ephDesc, defaults: defaults))
                    _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: keepPlain, descriptor: keepDesc, defaults: defaults))

                    let ephPeer = PeerID(str: "3344556677889901")
                    let keepPeer = PeerID(str: "3344556677889902")
                    runtime.chatViewModel.encryptedHistoryStore.setTimer(.ephemeral, for: ephPeer)
                    runtime.chatViewModel.seedPrivateChat([
                        BitchatMessage(
                            id: "runtime-eph-msg",
                            sender: "Alice",
                            content: try EncryptedRemoteMedia.encodeMarker(ephDesc),
                            timestamp: Date(),
                            isRelay: false,
                            isPrivate: true,
                            senderPeerID: ephPeer
                        )
                    ], for: ephPeer)
                    runtime.chatViewModel.seedPrivateChat([
                        BitchatMessage(
                            id: "runtime-keep-msg",
                            sender: "Bob",
                            content: try EncryptedRemoteMedia.encodeMarker(keepDesc),
                            timestamp: Date(),
                            isRelay: false,
                            isPrivate: true,
                            senderPeerID: keepPeer
                        )
                    ], for: keepPeer)

                    runtime.applicationWillTerminate()
                    #expect(BlossomMediaService.cachedDecryptedFileURL(for: ephDesc) == nil)
                    #expect(BlossomMediaService.cachedDecryptedFileURL(for: keepDesc) != nil)

                    // Switching to Stealth wipes all remaining encrypted media cache on terminate.
                    PrivacyModeSettings.setMode(.stealth, in: defaults)
                    runtime.applicationWillTerminate()
                    #expect(BlossomMediaService.cachedDecryptedFileURL(for: keepDesc) == nil)

                    // Cold launch in Stealth or RAM-only mode sweeps leftover Blossom cache files immediately.
                    PrivacyModeSettings.setMode(.everyday, in: defaults)
                    PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                    _ = try #require(BlossomMediaService.precacheDecryptedFile(plaintext: keepPlain, descriptor: keepDesc, defaults: defaults))
                    #expect(BlossomMediaService.cachedDecryptedFileURL(for: keepDesc) != nil)

                    PrivacyModeSettings.setMode(.stealth, in: defaults)
                    _ = AppRuntime(
                        keychain: MockKeychain(),
                        idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                        dependencies: makeDeps(locationManager: makeLocationManager()),
                        transport: MockTransport(),
                        userDefaults: defaults
                    )
                    #expect(BlossomMediaService.cachedDecryptedFileURL(for: keepDesc) == nil)
                }
            }
        }
    }

    @Test("Background refresh heals local BLE mesh without activating Nostr or Tor when Push Wakeup is off")
    func backgroundRefreshPerformsLocalBLEHealthRefreshWithoutNostrOrTorWhenPushDisabled() async throws {
        let suiteName = "runtime-bg-ble-refresh-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let events = Box<[String]>([])
        let settledDuration = Box<TimeInterval?>(nil)
        var deps = makeDeps(locationManager: makeLocationManager())
        deps.activationAllowed = { false }
        deps.startNetworkActivation = { events.withLock { $0.append("startNetworkActivation") } }
        deps.connectNostrRelays = { events.withLock { $0.append("connectNostrRelays") } }
        deps.torEnsureRunningOnForeground = { events.withLock { $0.append("torEnsureRunningOnForeground") } }
        deps.isApplicationBackgrounded = { true }
        deps.isPushWakeupEnabled = { false }
        deps.backgroundMeshRefreshSettleSeconds = 0.01
        deps.sleepForBackgroundMeshRefresh = { duration in
            settledDuration.withLock { $0 = duration }
        }

        let transport = MockTransport()
        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps,
            transport: transport,
            userDefaults: defaults
        )

        let outcome = await runtime.performBackgroundRefreshWork()
        #expect(outcome == .noData)
        #expect(transport.backgroundMeshHealthRefreshCallCount == 1)
        #expect(settledDuration.withLock { $0 } == 0.01)
        #expect(events.withLock { $0 }.isEmpty)
    }

    #if os(iOS)
    @Test("iOS applicationWillTerminate preserves CoreBluetooth state restoration instead of calling stopServices")
    func iOSTerminationPreservesCoreBluetoothRestoration() throws {
        let suiteName = "runtime-ios-terminate-restore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let transport = MockTransport()
        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(locationManager: makeLocationManager()),
            transport: transport,
            userDefaults: defaults
        )

        runtime.applicationWillTerminate()
        #expect(transport.prepareForSystemTerminationCallCount == 1)
        #expect(transport.stopServicesCallCount == 0)
    }

    @Test("iOS Bluetooth background restoration launch notifies transport")
    func iOSBluetoothRestorationLaunchNotifiesTransport() throws {
        let suiteName = "runtime-ios-bt-restore-launch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let transport = MockTransport()
        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: makeDeps(locationManager: makeLocationManager()),
            transport: transport,
            userDefaults: defaults
        )

        runtime.handleBluetoothBackgroundRestorationLaunch(
            centralIdentifiers: [BLEService.centralRestorationID],
            peripheralIdentifiers: [BLEService.peripheralRestorationID]
        )
        #expect(transport.backgroundRestorationLaunches.count == 1)
        #expect(transport.backgroundRestorationLaunches.first?.centrals == [BLEService.centralRestorationID])
        #expect(transport.backgroundRestorationLaunches.first?.peripherals == [BLEService.peripheralRestorationID])
    }
    #endif

    @Test("Opening a DM clears delivered notifications across short ID, 64-hex Noise key, bound account Nostr alias, and canonical mute key")
    func openingPrivateChatClearsDeliveredNotificationsAcrossAllPeerAliases() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-clear-dm-aliases-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defer { NostrPeerInteropStore.shared.resetForPanic() }

            let clearedThreads = Box<[Set<String>]>([])
            let transport = MockTransport()
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: makeDeps(
                    locationManager: makeLocationManager(),
                    clearedThreads: clearedThreads
                ),
                transport: transport,
                userDefaults: defaults
            )

            // 1. Online favorite opened by 16-hex short ID clears NSE's 64-hex Noise key,
            //    bound account nostr_<16hex>, 16-hex short ID, and canonical SHA-256 fingerprint.
            let favNoiseKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
            let favFullID = PeerID(hexData: favNoiseKey)
            let favShortID = favFullID.toShort()
            let favFingerprint = favNoiseKey.sha256Fingerprint()
            let favNostr = try NostrIdentity.generate()
            let favNostrPeerID = PeerID(nostr_: favNostr.publicKeyHex)

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: favNoiseKey,
                peerNostrPublicKey: favNostr.npub,
                peerNickname: "alice"
            )
            defer { FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: favNoiseKey) }

            transport.connectedPeers.insert(favShortID)
            transport.peerNicknames[favShortID] = "alice"
            transport.updatePeerSnapshots([
                TransportPeerSnapshot(
                    peerID: favShortID,
                    nickname: "alice",
                    isConnected: true,
                    noisePublicKey: favNoiseKey,
                    lastSeen: Date()
                )
            ])
            let favSynced = await TestHelpers.waitUntil(
                { runtime.chatViewModel.unifiedPeerService.getPeer(by: favShortID)?.noisePublicKey == favNoiseKey },
                timeout: TestConstants.settleTimeout
            )
            #expect(favSynced)

            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.startPrivateChat(with: favShortID)
            let favCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(favCleared.contains(NotificationService.directThreadID(for: favShortID.id)))
            #expect(favCleared.contains(NotificationService.verificationThreadID(for: favShortID)))
            #expect(favCleared.contains(NotificationService.directThreadID(for: favFullID.id)))
            #expect(favCleared.contains(NotificationService.verificationThreadID(for: favFullID)))
            #expect(favCleared.contains(NotificationService.directThreadID(for: favNostrPeerID.id)))
            #expect(favCleared.contains(NotificationService.verificationThreadID(for: favNostrPeerID)))
            #expect(favCleared.contains(NotificationService.directThreadID(for: favFingerprint)))

            // 2. Non-favorite Nostr-route contact opened by 64-hex Noise key clears NSE's
            //    dm-nostr_<16hex>, 16-hex short ID, 64-hex Noise key, and canonical fingerprint.
            let routeNoiseKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
            let routeFullID = PeerID(hexData: routeNoiseKey)
            let routeShortID = routeFullID.toShort()
            let routeFingerprint = routeNoiseKey.sha256Fingerprint()
            let routeNostr = try NostrIdentity.generate()
            let routeNostrPeerID = PeerID(nostr_: routeNostr.publicKeyHex)

            runtime.chatViewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: routeNoiseKey,
                nostrPubkey: routeNostr.npub,
                nickname: "bob"
            )
            runtime.chatViewModel.unifiedPeerService.refreshPeers()

            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.startPrivateChat(with: routeFullID)
            let routeCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(routeCleared.contains(NotificationService.directThreadID(for: routeNostrPeerID.id)))
            #expect(routeCleared.contains(NotificationService.verificationThreadID(for: routeNostrPeerID)))
            #expect(routeCleared.contains(NotificationService.directThreadID(for: routeFullID.id)))
            #expect(routeCleared.contains(NotificationService.verificationThreadID(for: routeFullID)))
            #expect(routeCleared.contains(NotificationService.directThreadID(for: routeShortID.id)))
            #expect(routeCleared.contains(NotificationService.verificationThreadID(for: routeShortID)))
            #expect(routeCleared.contains(NotificationService.directThreadID(for: routeFingerprint)))

            // 3. Bound account-DM nostr_<16hex> tapped directly while the upgraded 64-hex chat
            //    is already selected still clears all bound Noise, short, and fingerprint aliases.
            NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: routeNostr.publicKeyHex)
            runtime.chatViewModel.registerNostrKeyMapping(routeNostr.publicKeyHex, for: routeNostrPeerID)
            clearedThreads.withLock { $0.removeAll() }
            runtime.handleNotificationResponse(
                identifier: "private-bound-account-dm",
                userInfo: ["peerID": routeNostrPeerID.id]
            )
            let accountDMCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(accountDMCleared.contains(NotificationService.directThreadID(for: routeNostrPeerID.id)))
            #expect(accountDMCleared.contains(NotificationService.verificationThreadID(for: routeNostrPeerID)))
            #expect(accountDMCleared.contains(NotificationService.directThreadID(for: routeFullID.id)))
            #expect(accountDMCleared.contains(NotificationService.verificationThreadID(for: routeFullID)))
            #expect(accountDMCleared.contains(NotificationService.directThreadID(for: routeShortID.id)))
            #expect(accountDMCleared.contains(NotificationService.verificationThreadID(for: routeShortID)))
            #expect(accountDMCleared.contains(NotificationService.directThreadID(for: routeFingerprint)))

            // 4. Disconnected peer (no favorite or Nostr route) opened by 64-hex Noise key
            //    still clears dm-<16-hex> and verify-<16-hex> left from an earlier BLE session.
            let offlineNoiseKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
            let offlineFullID = PeerID(hexData: offlineNoiseKey)
            let offlineShortID = offlineFullID.toShort()
            let offlineFingerprint = offlineNoiseKey.sha256Fingerprint()

            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.startPrivateChat(with: offlineFullID)
            let offlineCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(offlineCleared.contains(NotificationService.directThreadID(for: offlineFullID.id)))
            #expect(offlineCleared.contains(NotificationService.verificationThreadID(for: offlineFullID)))
            #expect(offlineCleared.contains(NotificationService.directThreadID(for: offlineShortID.id)))
            #expect(offlineCleared.contains(NotificationService.verificationThreadID(for: offlineShortID)))
            #expect(offlineCleared.contains(NotificationService.directThreadID(for: offlineFingerprint)))

            // 5. noise:<64-hex> prefixed notification response also clears unprefixed 64-hex, 16-hex, and Nostr aliases.
            let noisePrefixedID = PeerID(str: "noise:\(routeFullID.id)")
            clearedThreads.withLock { $0.removeAll() }
            runtime.handleNotificationResponse(
                identifier: "private-noise-prefixed",
                userInfo: ["peerID": noisePrefixedID.id]
            )
            let prefixedCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(prefixedCleared.contains(NotificationService.directThreadID(for: noisePrefixedID.id)))
            #expect(prefixedCleared.contains(NotificationService.verificationThreadID(for: noisePrefixedID)))
            #expect(prefixedCleared.contains(NotificationService.directThreadID(for: routeFullID.id)))
            #expect(prefixedCleared.contains(NotificationService.directThreadID(for: routeShortID.id)))
            #expect(prefixedCleared.contains(NotificationService.directThreadID(for: routeNostrPeerID.id)))
            #expect(prefixedCleared.contains(NotificationService.directThreadID(for: routeFingerprint)))

            // 6. Opening the only unread DM (even when unread state sits on its 64-hex and Nostr aliases)
            //    clears the generic private wakeup thread on the synchronous selection change.
            runtime.chatViewModel.endPrivateChat()
            runtime.conversations.markUnread(.directPeer(favFullID))
            runtime.conversations.markUnread(.directPeer(favNostrPeerID))
            #expect(runtime.privateInboxModel.unreadPeerIDs == [favFullID, favNostrPeerID])
            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.startPrivateChat(with: favShortID)
            let onlyUnreadCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(onlyUnreadCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)

            // 7. When another unrelated peer is still unread, opening this DM preserves the generic private thread.
            runtime.chatViewModel.endPrivateChat()
            runtime.conversations.markUnread(.directPeer(favFullID))
            runtime.conversations.markUnread(.directPeer(offlineFullID))
            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.startPrivateChat(with: favShortID)
            let partialUnreadCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(!partialUnreadCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs == [offlineFullID])
        }
    }

    @Test("GeoDM, group, and unauthenticated BLE peers stay isolated when clearing delivered notifications")
    func openingGeoDMAndUnauthenticatedPeerKeepsNotificationClearingIsolated() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-clear-dm-isolated-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defer { NostrPeerInteropStore.shared.resetForPanic() }

            let clearedThreads = Box<[Set<String>]>([])
            let transport = MockTransport()
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: makeDeps(
                    locationManager: makeLocationManager(),
                    clearedThreads: clearedThreads
                ),
                transport: transport,
                userDefaults: defaults
            )

            let noiseKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
            let fullID = PeerID(hexData: noiseKey)
            let shortID = fullID.toShort()
            let fingerprint = noiseKey.sha256Fingerprint()
            let nostr = try NostrIdentity.generate()
            let geoPeer = PeerID(nostr_: nostr.publicKeyHex)

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: nostr.npub,
                peerNickname: "carol"
            )
            defer { FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: noiseKey) }

            // Mark nostr_<16hex> as a location GeoDM.
            runtime.chatViewModel.registerGeoDMGeohash("u4pru", for: geoPeer)

            // Opening the location GeoDM clears only its own thread IDs, never the Noise contact's.
            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.startPrivateChat(with: geoPeer)
            let geoCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(geoCleared == [
                NotificationService.directThreadID(for: geoPeer.id),
                NotificationService.verificationThreadID(for: geoPeer),
                NotificationServiceProcessor.suppressedThreadID,
                NotificationServiceProcessor.genericPrivateThreadID
            ])

            // Opening the Noise contact does not clear the location GeoDM's notifications.
            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.startPrivateChat(with: fullID)
            let noiseCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(!noiseCleared.contains(NotificationService.directThreadID(for: geoPeer.id)))
            #expect(!noiseCleared.contains(NotificationService.verificationThreadID(for: geoPeer)))
            #expect(noiseCleared.contains(NotificationService.directThreadID(for: fullID.id)))
            #expect(noiseCleared.contains(NotificationService.directThreadID(for: shortID.id)))
            #expect(noiseCleared.contains(NotificationService.directThreadID(for: fingerprint)))

            // An unauthenticated online BLE peer sharing a favorite's 16-hex short ID fails closed.
            let victimNoiseKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
            let victimFullID = PeerID(hexData: victimNoiseKey)
            let victimShortID = victimFullID.toShort()
            let victimFingerprint = victimNoiseKey.sha256Fingerprint()
            let victimNostr = try NostrIdentity.generate()
            let victimNostrPeerID = PeerID(nostr_: victimNostr.publicKeyHex)

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: victimNoiseKey,
                peerNostrPublicKey: victimNostr.npub,
                peerNickname: "victim"
            )
            defer { FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: victimNoiseKey) }

            transport.connectedPeers.insert(victimShortID)
            transport.updatePeerSnapshots([
                TransportPeerSnapshot(
                    peerID: victimShortID,
                    nickname: "spoof",
                    isConnected: true,
                    noisePublicKey: nil,
                    lastSeen: Date()
                )
            ])
            let spoofSynced = await TestHelpers.waitUntil(
                { runtime.chatViewModel.unifiedPeerService.getPeer(by: victimShortID)?.noisePublicKey.isEmpty == true },
                timeout: TestConstants.settleTimeout
            )
            #expect(spoofSynced)

            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.startPrivateChat(with: victimShortID)
            let spoofCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(spoofCleared == [
                NotificationService.directThreadID(for: victimShortID.id),
                NotificationService.verificationThreadID(for: victimShortID),
                NotificationServiceProcessor.suppressedThreadID,
                NotificationServiceProcessor.genericPrivateThreadID
            ])
            #expect(!spoofCleared.contains(NotificationService.directThreadID(for: victimFullID.id)))
            #expect(!spoofCleared.contains(NotificationService.directThreadID(for: victimFingerprint)))
            #expect(!spoofCleared.contains(NotificationService.directThreadID(for: victimNostrPeerID.id)))

            // Mismatched nostr_<16hex> route pointing at a Noise contact whose favorite binds
            // a different Nostr pubkey must not clear the favorite's Nostr or Noise threads.
            let mismatchedNoiseKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
            let mismatchedFullID = PeerID(hexData: mismatchedNoiseKey)
            let canonicalFavNostr = try NostrIdentity.generate()
            let canonicalFavNostrPeer = PeerID(nostr_: canonicalFavNostr.publicKeyHex)
            let staleRouteNostr = try NostrIdentity.generate()
            let staleRouteNostrPeer = PeerID(nostr_: staleRouteNostr.publicKeyHex)

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: mismatchedNoiseKey,
                peerNostrPublicKey: canonicalFavNostr.npub,
                peerNickname: "dave"
            )
            defer { FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: mismatchedNoiseKey) }
            runtime.chatViewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: mismatchedNoiseKey,
                nostrPubkey: staleRouteNostr.npub,
                nickname: "dave"
            )
            NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: staleRouteNostr.publicKeyHex)
            runtime.chatViewModel.registerNostrKeyMapping(staleRouteNostr.publicKeyHex, for: staleRouteNostrPeer)
            let mismatchedAliases = runtime.chatViewModel.peerUnreadAliases(for: staleRouteNostrPeer)
            #expect(mismatchedAliases.noiseKeyPeerID == mismatchedFullID)
            #expect(mismatchedAliases.nostrPeerID == canonicalFavNostrPeer)

            clearedThreads.withLock { $0.removeAll() }
            runtime.handleNotificationResponse(
                identifier: "private-mismatched-nostr-alias",
                userInfo: ["peerID": staleRouteNostrPeer.id]
            )
            let mismatchedCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(mismatchedCleared.contains(NotificationService.directThreadID(for: staleRouteNostrPeer.id)))
            #expect(mismatchedCleared.contains(NotificationService.verificationThreadID(for: staleRouteNostrPeer)))
            #expect(!mismatchedCleared.contains(NotificationService.directThreadID(for: canonicalFavNostrPeer.id)))
            #expect(!mismatchedCleared.contains(NotificationService.verificationThreadID(for: canonicalFavNostrPeer)))
            #expect(!mismatchedCleared.contains(NotificationService.directThreadID(for: mismatchedFullID.id)))

            // Group chats stay scoped to group/direct/verify for the group ID only,
            // clearing the generic private thread only when no other unread conversation remains.
            let groupPeer = PeerID(groupID: Data((0..<16).map(UInt8.init)))
            runtime.conversations.markUnread(.directPeer(groupPeer))
            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.startPrivateChat(with: groupPeer)
            let groupCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(groupCleared == [
                NotificationService.directThreadID(for: groupPeer.id),
                NotificationService.verificationThreadID(for: groupPeer),
                NotificationService.groupThreadID(for: groupPeer),
                NotificationServiceProcessor.suppressedThreadID,
                NotificationServiceProcessor.genericPrivateThreadID
            ])

            runtime.chatViewModel.endPrivateChat()
            runtime.conversations.markUnread(.directPeer(groupPeer))
            runtime.conversations.markUnread(.directPeer(fullID))
            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.startPrivateChat(with: groupPeer)
            let groupPartialCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(groupPartialCleared == [
                NotificationService.directThreadID(for: groupPeer.id),
                NotificationService.verificationThreadID(for: groupPeer),
                NotificationService.groupThreadID(for: groupPeer),
                NotificationServiceProcessor.suppressedThreadID
            ])
        }
    }

    @Test("Tapping a push handoff during a two-sender burst preserves the generic private thread until the second sender is read")
    func tappingPushHandoffDuringTwoSenderBurstPreservesGenericPrivateThread() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-push-burst-generic-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defer { NostrPeerInteropStore.shared.resetForPanic() }

            let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
            let recipient = try #require(try idBridge.getCurrentNostrIdentity())
            let aliceNostr = try NostrIdentity.generate()
            let bobNostr = try NostrIdentity.generate()
            let alicePeer = PeerID(nostr_: aliceNostr.publicKeyHex)
            let bobPeer = PeerID(nostr_: bobNostr.publicKeyHex)
            let now = Int(Date().timeIntervalSince1970)

            let aliceHandoff = PushAuthenticatedHandoff(
                id: "handoff-alice",
                recipientPubkeyHex: recipient.publicKeyHex,
                senderPubkeyHex: aliceNostr.publicKeyHex,
                peerID: alicePeer.id,
                rumorID: "rumor-alice",
                rumorTimestamp: now,
                decryptedContent: "hi from alice",
                storedAt: now,
                isBitChatEmbedded: false
            )
            let bobHandoff = PushAuthenticatedHandoff(
                id: "handoff-bob",
                recipientPubkeyHex: recipient.publicKeyHex,
                senderPubkeyHex: bobNostr.publicKeyHex,
                peerID: bobPeer.id,
                rumorID: "rumor-bob",
                rumorTimestamp: now + 1,
                decryptedContent: "hi from bob",
                storedAt: now + 1,
                isBitChatEmbedded: false
            )

            let pendingBurst = Box<[PushAuthenticatedHandoff]>([bobHandoff])
            let clearedThreads = Box<[Set<String>]>([])
            var deps = makeDeps(
                locationManager: makeLocationManager(),
                clearedThreads: clearedThreads
            )
            deps.consumePushAuthenticatedHandoff = { id, _, _ in
                id == aliceHandoff.id ? aliceHandoff : nil
            }
            deps.drainPushAuthenticatedHandoffs = { _, _ in
                pendingBurst.withLock { items in
                    let drained = items
                    items.removeAll()
                    return drained
                }
            }

            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: idBridge,
                dependencies: deps,
                transport: MockTransport(),
                userDefaults: defaults
            )

            clearedThreads.withLock { $0.removeAll() }
            runtime.handleNotificationResponse(
                identifier: "push-alice",
                userInfo: ["bitchat_handoff_id": aliceHandoff.id],
                isRemote: true
            )

            let tapClears = clearedThreads.withLock { $0 }
            #expect(tapClears.count == 1)
            let aliceCleared = try #require(tapClears.first)
            #expect(aliceCleared.contains(NotificationService.directThreadID(for: alicePeer.id)))
            #expect(aliceCleared.contains(NotificationService.verificationThreadID(for: alicePeer)))
            #expect(aliceCleared.contains(NotificationServiceProcessor.suppressedThreadID))
            #expect(!aliceCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs == [bobPeer])

            // Opening Bob's chat clears the last unread conversation and removes the generic private thread.
            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.startPrivateChat(with: bobPeer)
            let bobCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(bobCleared.contains(NotificationService.directThreadID(for: bobPeer.id)))
            #expect(bobCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)
        }
    }

    @Test("Push burst preserves the generic private thread when an already-selected unread nostr_ alias migrates during ingestion or drain")
    func pushBurstPreservesGenericPrivateThreadWhenSelectedNostrAliasMigrates() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-push-burst-alias-migrate-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defer { NostrPeerInteropStore.shared.resetForPanic() }

            let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
            let recipient = try #require(try idBridge.getCurrentNostrIdentity())
            let aliceNoiseKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
            let aliceFullID = PeerID(hexData: aliceNoiseKey)
            let aliceShortID = aliceFullID.toShort()
            let aliceFingerprint = aliceNoiseKey.sha256Fingerprint()
            let aliceNostr = try NostrIdentity.generate()
            let aliceNostrPeer = PeerID(nostr_: aliceNostr.publicKeyHex)
            let bobNostr = try NostrIdentity.generate()
            let bobPeer = PeerID(nostr_: bobNostr.publicKeyHex)
            let now = Int(Date().timeIntervalSince1970)

            let aliceHandoff = PushAuthenticatedHandoff(
                id: "handoff-alice-alias",
                recipientPubkeyHex: recipient.publicKeyHex,
                senderPubkeyHex: aliceNostr.publicKeyHex,
                peerID: aliceNostrPeer.id,
                rumorID: "rumor-alice-1",
                rumorTimestamp: now,
                decryptedContent: "hi from alice",
                storedAt: now,
                embeddedMessageID: "msg-alice-1",
                isBitChatEmbedded: true,
                isLegacyV2: false
            )
            let bobHandoff = PushAuthenticatedHandoff(
                id: "handoff-bob-burst",
                recipientPubkeyHex: recipient.publicKeyHex,
                senderPubkeyHex: bobNostr.publicKeyHex,
                peerID: bobPeer.id,
                rumorID: "rumor-bob-1",
                rumorTimestamp: now + 1,
                decryptedContent: "hi from bob",
                storedAt: now + 1,
                isBitChatEmbedded: false
            )

            let pendingBurst = Box<[PushAuthenticatedHandoff]>([bobHandoff])
            let consumedHandoff = Box<PushAuthenticatedHandoff?>(aliceHandoff)
            let clearedThreads = Box<[Set<String>]>([])
            var deps = makeDeps(
                locationManager: makeLocationManager(),
                clearedThreads: clearedThreads
            )
            deps.consumePushAuthenticatedHandoff = { id, _, _ in
                consumedHandoff.withLock { current in
                    guard let current, current.id == id else { return nil }
                    return current
                }
            }
            deps.drainPushAuthenticatedHandoffs = { _, _ in
                pendingBurst.withLock { items in
                    let drained = items
                    items.removeAll()
                    return drained
                }
            }

            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: idBridge,
                dependencies: deps,
                transport: MockTransport(),
                userDefaults: defaults
            )

            // Seed an already-selected, unread nostr_<16hex> thread before binding Alice to her Noise key.
            runtime.chatViewModel.registerNostrKeyMapping(aliceNostr.publicKeyHex, for: aliceNostrPeer)
            NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: aliceNostr.publicKeyHex)
            runtime.conversations.append(
                BitchatMessage(
                    id: "prior-alice",
                    sender: "alice",
                    content: "earlier message",
                    timestamp: Date(timeIntervalSince1970: TimeInterval(now - 60)),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: runtime.chatViewModel.nickname,
                    senderPeerID: aliceNostrPeer
                ),
                to: .directPeer(aliceNostrPeer)
            )
            runtime.chatViewModel.startPrivateChat(with: aliceNostrPeer)
            runtime.chatViewModel.setAppActive(false)
            runtime.conversations.markUnread(.directPeer(aliceNostrPeer), firstUnreadMessageID: "prior-alice")

            // Bind Alice as a mutual favorite so openPush resolves her target to aliceFullID and migrates aliceNostrPeer.
            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: aliceNoiseKey,
                peerNostrPublicKey: aliceNostr.npub,
                peerNickname: "alice"
            )
            defer { FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: aliceNoiseKey) }

            clearedThreads.withLock { $0.removeAll() }
            runtime.handleNotificationResponse(
                identifier: "push-alice-alias",
                userInfo: ["bitchat_handoff_id": aliceHandoff.id],
                isRemote: true
            )

            let tapClears = clearedThreads.withLock { $0 }
            #expect(tapClears.count == 1)
            let aliceCleared = try #require(tapClears.first)
            #expect(aliceCleared.contains(NotificationService.directThreadID(for: aliceFullID.id)))
            #expect(aliceCleared.contains(NotificationService.directThreadID(for: aliceShortID.id)))
            #expect(aliceCleared.contains(NotificationService.directThreadID(for: aliceNostrPeer.id)))
            #expect(aliceCleared.contains(NotificationService.directThreadID(for: aliceFingerprint)))
            #expect(!aliceCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.conversations.selectedPrivatePeerID == aliceFullID)
            #expect(runtime.privateInboxModel.unreadPeerIDs == [bobPeer])

            // Opening Bob clears the remaining unread conversation and the generic thread.
            runtime.chatViewModel.startPrivateChat(with: bobPeer)
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)

            // Also verify drainPendingHandoffs() outside openPush when an already-selected nostr_ alias migrates mid-burst.
            runtime.chatViewModel.endPrivateChat()
            let carolNoiseKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
            let carolFullID = PeerID(hexData: carolNoiseKey)
            let carolShortID = carolFullID.toShort()
            let carolNostr = try NostrIdentity.generate()
            let carolNostrPeer = PeerID(nostr_: carolNostr.publicKeyHex)
            let daveNostr = try NostrIdentity.generate()
            let davePeer = PeerID(nostr_: daveNostr.publicKeyHex)

            runtime.chatViewModel.registerNostrKeyMapping(carolNostr.publicKeyHex, for: carolNostrPeer)
            NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: carolNostr.publicKeyHex)
            runtime.conversations.append(
                BitchatMessage(
                    id: "prior-carol",
                    sender: "carol",
                    content: "earlier carol",
                    timestamp: Date(timeIntervalSince1970: TimeInterval(now - 30)),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: runtime.chatViewModel.nickname,
                    senderPeerID: carolNostrPeer
                ),
                to: .directPeer(carolNostrPeer)
            )
            runtime.chatViewModel.setAppActive(true)
            runtime.chatViewModel.startPrivateChat(with: carolNostrPeer)

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: carolNoiseKey,
                peerNostrPublicKey: carolNostr.npub,
                peerNickname: "carol"
            )
            defer { FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: carolNoiseKey) }

            let carolHandoff = PushAuthenticatedHandoff(
                id: "handoff-carol-drain",
                recipientPubkeyHex: recipient.publicKeyHex,
                senderPubkeyHex: carolNostr.publicKeyHex,
                peerID: carolNostrPeer.id,
                rumorID: "rumor-carol-1",
                rumorTimestamp: now + 2,
                decryptedContent: "hi from carol",
                storedAt: now + 2,
                embeddedMessageID: "msg-carol-1",
                isBitChatEmbedded: true,
                isLegacyV2: false
            )
            let daveHandoff = PushAuthenticatedHandoff(
                id: "handoff-dave-drain",
                recipientPubkeyHex: recipient.publicKeyHex,
                senderPubkeyHex: daveNostr.publicKeyHex,
                peerID: davePeer.id,
                rumorID: "rumor-dave-1",
                rumorTimestamp: now + 3,
                decryptedContent: "hi from dave",
                storedAt: now + 3,
                isBitChatEmbedded: false
            )
            pendingBurst.withLock { $0 = [carolHandoff, daveHandoff] }

            clearedThreads.withLock { $0.removeAll() }
            runtime.handleDidBecomeActiveNotification()

            let drainClears = clearedThreads.withLock { $0 }.filter { !$0.isEmpty && $0 != [NotificationServiceProcessor.suppressedThreadID] }
            #expect(drainClears.count == 1)
            let carolCleared = try #require(drainClears.first)
            #expect(carolCleared.contains(NotificationService.directThreadID(for: carolFullID.id)))
            #expect(carolCleared.contains(NotificationService.directThreadID(for: carolShortID.id)))
            #expect(carolCleared.contains(NotificationService.directThreadID(for: carolNostrPeer.id)))
            #expect(!carolCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.conversations.selectedPrivatePeerID == carolFullID)
            #expect(runtime.privateInboxModel.unreadPeerIDs == [davePeer])

            // Also verify openPush(handoffID: nil) landing on an already-open non-migrating nostr_ DM
            // clears that thread while preserving genericPrivateThreadID when another sender is in the burst.
            runtime.chatViewModel.startPrivateChat(with: davePeer)
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)
            let eveNostr = try NostrIdentity.generate()
            let evePeer = PeerID(nostr_: eveNostr.publicKeyHex)
            let frankNostr = try NostrIdentity.generate()
            let frankPeer = PeerID(nostr_: frankNostr.publicKeyHex)
            runtime.chatViewModel.registerNostrKeyMapping(eveNostr.publicKeyHex, for: evePeer)
            NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: eveNostr.publicKeyHex)
            runtime.chatViewModel.setAppActive(true)
            runtime.chatViewModel.startPrivateChat(with: evePeer)

            let eveHandoff = PushAuthenticatedHandoff(
                id: "handoff-eve-wakeup",
                recipientPubkeyHex: recipient.publicKeyHex,
                senderPubkeyHex: eveNostr.publicKeyHex,
                peerID: evePeer.id,
                rumorID: "rumor-eve-1",
                rumorTimestamp: now + 4,
                decryptedContent: "hi eve",
                storedAt: now + 4,
                isBitChatEmbedded: false
            )
            let frankHandoff = PushAuthenticatedHandoff(
                id: "handoff-frank-wakeup",
                recipientPubkeyHex: recipient.publicKeyHex,
                senderPubkeyHex: frankNostr.publicKeyHex,
                peerID: frankPeer.id,
                rumorID: "rumor-frank-1",
                rumorTimestamp: now + 5,
                decryptedContent: "hi frank",
                storedAt: now + 5,
                isBitChatEmbedded: false
            )
            pendingBurst.withLock { $0 = [eveHandoff, frankHandoff] }

            clearedThreads.withLock { $0.removeAll() }
            runtime.handleNotificationResponse(
                identifier: "push-wakeup-nil-handoff",
                userInfo: ["bitchat_wakeup": true],
                isRemote: true
            )
            let wakeupClears = clearedThreads.withLock { $0 }
            #expect(wakeupClears.count == 1)
            let eveCleared = try #require(wakeupClears.first)
            #expect(eveCleared.contains(NotificationService.directThreadID(for: evePeer.id)))
            #expect(eveCleared.contains(NotificationService.verificationThreadID(for: evePeer)))
            #expect(!eveCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs == [frankPeer])

            runtime.chatViewModel.startPrivateChat(with: frankPeer)
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)

            // When only the already-open non-migrating nostr_ DM arrives via openPush(handoffID: nil),
            // genericPrivateThreadID also clears.
            runtime.chatViewModel.startPrivateChat(with: evePeer)
            pendingBurst.withLock { $0 = [
                PushAuthenticatedHandoff(
                    id: "handoff-eve-wakeup-solo",
                    recipientPubkeyHex: recipient.publicKeyHex,
                    senderPubkeyHex: eveNostr.publicKeyHex,
                    peerID: evePeer.id,
                    rumorID: "rumor-eve-2",
                    rumorTimestamp: now + 6,
                    decryptedContent: "solo eve",
                    storedAt: now + 6,
                    isBitChatEmbedded: false
                )
            ] }
            clearedThreads.withLock { $0.removeAll() }
            runtime.handleNotificationResponse(
                identifier: "push-wakeup-nil-handoff-solo",
                userInfo: ["bitchat_wakeup": true],
                isRemote: true
            )
            let soloWakeupClears = clearedThreads.withLock { $0 }
            #expect(soloWakeupClears.count == 1)
            let soloEveCleared = try #require(soloWakeupClears.first)
            #expect(soloEveCleared.contains(NotificationService.directThreadID(for: evePeer.id)))
            #expect(soloEveCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)
        }
    }

    @Test("Unread background BLE disconnect migration preserves delivered notifications and generic thread until explicitly opened")
    func unreadBackgroundDisconnectMigrationPreservesDeliveredNotifications() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-bg-disconnect-migration-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defer { NostrPeerInteropStore.shared.resetForPanic() }

            let clearedThreads = Box<[Set<String>]>([])
            let transport = MockTransport()
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                dependencies: makeDeps(
                    locationManager: makeLocationManager(),
                    clearedThreads: clearedThreads
                ),
                transport: transport,
                userDefaults: defaults
            )

            let noiseKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
            let fullID = PeerID(hexData: noiseKey)
            let shortID = fullID.toShort()
            let fingerprint = noiseKey.sha256Fingerprint()

            transport.connectedPeers.insert(shortID)
            transport.peerNicknames[shortID] = "alice"
            transport.updatePeerSnapshots([
                TransportPeerSnapshot(
                    peerID: shortID,
                    nickname: "alice",
                    isConnected: true,
                    noisePublicKey: noiseKey,
                    lastSeen: Date()
                )
            ])
            let synced = await TestHelpers.waitUntil(
                { runtime.chatViewModel.unifiedPeerService.getPeer(by: shortID)?.noisePublicKey == noiseKey },
                timeout: TestConstants.settleTimeout
            )
            #expect(synced)

            // Open the BLE short-ID chat, then background the app.
            runtime.chatViewModel.startPrivateChat(with: shortID)
            runtime.chatViewModel.setAppActive(false)

            // Receive an unread BLE DM while inactive.
            let incoming = BitchatMessage(
                id: "ble-unread-1",
                sender: "alice",
                content: "missed while backgrounded",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: runtime.chatViewModel.nickname,
                senderPeerID: shortID
            )
            runtime.chatViewModel.didReceiveTransportEvent(.messageReceived(incoming))
            #expect(runtime.privateInboxModel.unreadPeerIDs == [shortID])

            // BLE disconnect migrates selection to fullID while preserving unread state and delivered alerts.
            clearedThreads.withLock { $0.removeAll() }
            transport.connectedPeers.remove(shortID)
            runtime.chatViewModel.didReceiveTransportEvent(.peerDisconnected(shortID))

            #expect(runtime.conversations.selectedPrivatePeerID == fullID)
            #expect(runtime.privateInboxModel.unreadPeerIDs == [fullID])
            #expect(clearedThreads.withLock { $0 }.isEmpty)

            // Opening the chat via alias consolidation in foreground still clears all aliases and generic thread.
            runtime.chatViewModel.setAppActive(true)
            runtime.chatViewModel.startPrivateChat(with: shortID)
            let reopenedCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(reopenedCleared.contains(NotificationService.directThreadID(for: shortID.id)))
            #expect(reopenedCleared.contains(NotificationService.directThreadID(for: fullID.id)))
            #expect(reopenedCleared.contains(NotificationService.directThreadID(for: fingerprint)))
            #expect(reopenedCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)

            // Also verify startPrivateChat(with: fullID) when shortID was already selected and unread:
            // migrateConversation updates selectedPrivatePeerID before beginPrivateChatSession, yet clearing still fires.
            transport.connectedPeers.insert(shortID)
            runtime.chatViewModel.setAppActive(false)
            runtime.chatViewModel.didReceiveTransportEvent(.messageReceived(
                BitchatMessage(
                    id: "ble-unread-2",
                    sender: "alice",
                    content: "second unread",
                    timestamp: Date().addingTimeInterval(1),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: runtime.chatViewModel.nickname,
                    senderPeerID: shortID
                )
            ))
            #expect(runtime.conversations.selectedPrivatePeerID == shortID)
            #expect(runtime.privateInboxModel.unreadPeerIDs == [shortID])

            runtime.chatViewModel.setAppActive(true)
            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.startPrivateChat(with: fullID)
            let consolidatedCleared = try #require(clearedThreads.withLock { $0.last })
            #expect(consolidatedCleared.contains(NotificationService.directThreadID(for: shortID.id)))
            #expect(consolidatedCleared.contains(NotificationService.directThreadID(for: fullID.id)))
            #expect(consolidatedCleared.contains(NotificationService.directThreadID(for: fingerprint)))
            #expect(consolidatedCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)

            // Returning to active foreground via app activation (without explicit tap) on an unread
            // background-migrated DM clears its aliases and generic thread, while preserving generic
            // when another unread conversation exists.
            runtime.chatViewModel.startPrivateChat(with: shortID)
            runtime.chatViewModel.setAppActive(false)
            runtime.chatViewModel.didReceiveTransportEvent(.messageReceived(
                BitchatMessage(
                    id: "ble-unread-3",
                    sender: "alice",
                    content: "third unread",
                    timestamp: Date().addingTimeInterval(2),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: runtime.chatViewModel.nickname,
                    senderPeerID: shortID
                )
            ))
            transport.connectedPeers.remove(shortID)
            runtime.chatViewModel.didReceiveTransportEvent(.peerDisconnected(shortID))
            #expect(runtime.conversations.selectedPrivatePeerID == fullID)
            #expect(runtime.privateInboxModel.unreadPeerIDs == [fullID])

            clearedThreads.withLock { $0.removeAll() }
            runtime.handleDidBecomeActiveNotification()
            let foregroundResumeClears = clearedThreads.withLock { $0 }
                .filter { $0 != [NotificationServiceProcessor.suppressedThreadID] }
            #expect(foregroundResumeClears.count == 1)
            let resumedCleared = try #require(foregroundResumeClears.first)
            #expect(resumedCleared.contains(NotificationService.directThreadID(for: shortID.id)))
            #expect(resumedCleared.contains(NotificationService.directThreadID(for: fullID.id)))
            #expect(resumedCleared.contains(NotificationService.directThreadID(for: fingerprint)))
            #expect(resumedCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)

            // Repeat with another unread peer present: foreground activation clears fullID/shortID
            // and preserves genericPrivateThreadID for the other unread peer.
            let otherPeer = PeerID(str: "1122334455667788")
            runtime.chatViewModel.setAppActive(false)
            runtime.conversations.markUnread(.directPeer(otherPeer))
            runtime.chatViewModel.didReceiveTransportEvent(.messageReceived(
                BitchatMessage(
                    id: "ble-unread-4",
                    sender: "alice",
                    content: "fourth unread",
                    timestamp: Date().addingTimeInterval(3),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: runtime.chatViewModel.nickname,
                    senderPeerID: fullID
                )
            ))
            #expect(runtime.privateInboxModel.unreadPeerIDs == [fullID, otherPeer])

            clearedThreads.withLock { $0.removeAll() }
            runtime.handleDidBecomeActiveNotification()
            let partialResumeClears = clearedThreads.withLock { $0 }
                .filter { $0 != [NotificationServiceProcessor.suppressedThreadID] }
            #expect(partialResumeClears.count == 1)
            let partialResumed = try #require(partialResumeClears.first)
            #expect(partialResumed.contains(NotificationService.directThreadID(for: shortID.id)))
            #expect(partialResumed.contains(NotificationService.directThreadID(for: fullID.id)))
            #expect(partialResumed.contains(NotificationService.directThreadID(for: fingerprint)))
            #expect(!partialResumed.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs == [otherPeer])

            // Background peer reconnect + updatePrivateChatPeerIfNeeded() while inactive must migrate
            // without wiping unread state or clearing notifications; foreground activation clears them.
            runtime.chatViewModel.startPrivateChat(with: otherPeer)
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)
            runtime.chatViewModel.startPrivateChat(with: fullID)
            runtime.chatViewModel.setAppActive(false)
            runtime.chatViewModel.didReceiveTransportEvent(.messageReceived(
                BitchatMessage(
                    id: "ble-unread-5",
                    sender: "alice",
                    content: "unread before reconnect",
                    timestamp: Date().addingTimeInterval(4),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: runtime.chatViewModel.nickname,
                    senderPeerID: fullID
                )
            ))
            #expect(runtime.privateInboxModel.unreadPeerIDs == [fullID])

            clearedThreads.withLock { $0.removeAll() }
            transport.connectedPeers.insert(shortID)
            transport.updatePeerSnapshots([
                TransportPeerSnapshot(
                    peerID: shortID,
                    nickname: "alice",
                    isConnected: true,
                    noisePublicKey: noiseKey,
                    lastSeen: Date()
                )
            ])
            let reconnected = await TestHelpers.waitUntil(
                { runtime.chatViewModel.connectedPeers.contains(shortID) },
                timeout: TestConstants.settleTimeout
            )
            #expect(reconnected)
            runtime.chatViewModel.updatePrivateChatPeerIfNeeded()
            #expect(runtime.conversations.selectedPrivatePeerID == shortID)
            #expect(runtime.privateInboxModel.unreadPeerIDs == [shortID])
            #expect(clearedThreads.withLock { $0 }.isEmpty)

            // Duplicate BLE delivery while inactive also preserves unread state across handOffSelectedPrivateChat.
            runtime.chatViewModel.didReceiveTransportEvent(.messageReceived(
                BitchatMessage(
                    id: "ble-unread-5",
                    sender: "alice",
                    content: "unread before reconnect",
                    timestamp: Date().addingTimeInterval(4),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: runtime.chatViewModel.nickname,
                    senderPeerID: shortID
                )
            ))
            #expect(runtime.privateInboxModel.unreadPeerIDs == [shortID])
            #expect(clearedThreads.withLock { $0 }.isEmpty)

            runtime.handleDidBecomeActiveNotification()
            let reconnectResumeClears = clearedThreads.withLock { $0 }
                .filter { $0 != [NotificationServiceProcessor.suppressedThreadID] }
            #expect(reconnectResumeClears.count == 1)
            let reconnectResumed = try #require(reconnectResumeClears.first)
            #expect(reconnectResumed.contains(NotificationService.directThreadID(for: shortID.id)))
            #expect(reconnectResumed.contains(NotificationService.directThreadID(for: fullID.id)))
            #expect(reconnectResumed.contains(NotificationService.directThreadID(for: fingerprint)))
            #expect(reconnectResumed.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)

            // Steady-state incoming messages and delivery receipts in an already-open Noise DM
            // must not emit selection clears or wipe genericPrivateThreadID when unreadPeerIDs is empty.
            let aliceNostr = try NostrIdentity.generate()
            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: aliceNostr.npub,
                peerNickname: "alice"
            )
            defer { FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: noiseKey) }

            runtime.chatViewModel.startPrivateChat(with: shortID)
            #expect(runtime.conversations.selectedPrivatePeerID == shortID)
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)

            let outgoingMessage = BitchatMessage(
                id: "steady-out-1",
                sender: runtime.chatViewModel.nickname,
                content: "ping",
                timestamp: Date().addingTimeInterval(5),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "alice",
                senderPeerID: runtime.chatViewModel.myPeerID,
                deliveryStatus: .sending
            )
            runtime.conversations.append(outgoingMessage, to: .directPeer(shortID))

            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.didReceiveTransportEvent(.messageReceived(
                BitchatMessage(
                    id: "steady-in-1",
                    sender: "alice",
                    content: "live reply in open chat",
                    timestamp: Date().addingTimeInterval(6),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: runtime.chatViewModel.nickname,
                    senderPeerID: shortID
                )
            ))
            runtime.chatViewModel.privateConversationCoordinator.handleDelivered(
                NoisePayload(type: .delivered, data: Data("steady-out-1".utf8)),
                senderPubkey: aliceNostr.publicKeyHex,
                convKey: fullID
            )
            runtime.chatViewModel.privateConversationCoordinator.handleReadReceipt(
                NoisePayload(type: .readReceipt, data: Data("steady-out-1".utf8)),
                senderPubkey: aliceNostr.publicKeyHex,
                convKey: fullID
            )
            #expect(clearedThreads.withLock { $0 }.isEmpty)

            // Folding an unread nostr_<16hex> alias into an already-open active BLE chat via
            // storeNostrPeerRoute clears dm-nostr_<16hex> and its unread state.
            let routeBindNoiseKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
            let routeBindFullID = PeerID(hexData: routeBindNoiseKey)
            let routeBindShortID = routeBindFullID.toShort()
            let routeBindNostr = try NostrIdentity.generate()
            let routeBindNostrPeer = PeerID(nostr_: routeBindNostr.publicKeyHex)

            transport.connectedPeers.insert(routeBindShortID)
            transport.peerNicknames[routeBindShortID] = "carol"
            transport.updatePeerSnapshots([
                TransportPeerSnapshot(
                    peerID: routeBindShortID,
                    nickname: "carol",
                    isConnected: true,
                    noisePublicKey: routeBindNoiseKey,
                    lastSeen: Date()
                )
            ])
            let routeBindSynced = await TestHelpers.waitUntil(
                { runtime.chatViewModel.unifiedPeerService.getPeer(by: routeBindShortID)?.noisePublicKey == routeBindNoiseKey },
                timeout: TestConstants.settleTimeout
            )
            #expect(routeBindSynced)

            runtime.chatViewModel.registerNostrKeyMapping(routeBindNostr.publicKeyHex, for: routeBindNostrPeer)
            NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: routeBindNostr.publicKeyHex)
            runtime.conversations.append(
                BitchatMessage(
                    id: "nostr-fold-unread-1",
                    sender: "carol",
                    content: "unread on nostr alias",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: runtime.chatViewModel.nickname,
                    senderPeerID: routeBindNostrPeer
                ),
                to: .directPeer(routeBindNostrPeer)
            )
            runtime.conversations.markUnread(.directPeer(routeBindNostrPeer), firstUnreadMessageID: "nostr-fold-unread-1")
            runtime.chatViewModel.startPrivateChat(with: routeBindShortID)
            #expect(runtime.conversations.selectedPrivatePeerID == routeBindShortID)
            #expect(runtime.privateInboxModel.unreadPeerIDs == [routeBindNostrPeer])

            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.storeNostrPeerRoute(
                noiseKey: routeBindNoiseKey,
                nostrPubkey: routeBindNostr.npub,
                nickname: "carol"
            )
            let foldedClears = clearedThreads.withLock { $0 }
            #expect(foldedClears.count == 1)
            let foldedCleared = try #require(foldedClears.first)
            #expect(foldedCleared.contains(NotificationService.directThreadID(for: routeBindNostrPeer.id)))
            #expect(foldedCleared.contains(NotificationService.directThreadID(for: routeBindShortID.id)))
            #expect(foldedCleared.contains(NotificationService.directThreadID(for: routeBindFullID.id)))
            #expect(foldedCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)

            // migratePrivateChatsIfNeeded while foreground-active on a different chat preserves
            // unread state and firstUnreadMessageID for the migrated unselected chat.
            let oldUnselectedPeer = PeerID(str: "aa11bb22cc33dd44")
            let daveNoiseKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
            let newUnselectedPeer = PeerID(hexData: daveNoiseKey).toShort()
            let sharedFingerprint = daveNoiseKey.sha256Fingerprint()
            runtime.chatViewModel.setStoredFingerprint(sharedFingerprint, for: oldUnselectedPeer)
            transport.connectedPeers.insert(newUnselectedPeer)
            transport.peerNicknames[newUnselectedPeer] = "dave"
            transport.updatePeerSnapshots([
                TransportPeerSnapshot(
                    peerID: newUnselectedPeer,
                    nickname: "dave",
                    isConnected: true,
                    noisePublicKey: daveNoiseKey,
                    lastSeen: Date()
                )
            ])
            let daveSynced = await TestHelpers.waitUntil(
                { runtime.chatViewModel.getFingerprint(for: newUnselectedPeer) == sharedFingerprint },
                timeout: TestConstants.settleTimeout
            )
            #expect(daveSynced)
            runtime.conversations.append(
                BitchatMessage(
                    id: "unselected-unread-1",
                    sender: "dave",
                    content: "keep me unread",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: runtime.chatViewModel.nickname,
                    senderPeerID: oldUnselectedPeer
                ),
                to: .directPeer(oldUnselectedPeer)
            )
            runtime.conversations.markUnread(.directPeer(oldUnselectedPeer), firstUnreadMessageID: "unselected-unread-1")
            #expect(runtime.conversations.selectedPrivatePeerID == routeBindShortID)

            runtime.chatViewModel.migratePrivateChatsIfNeeded(for: newUnselectedPeer)
            #expect(runtime.privateInboxModel.unreadPeerIDs == [newUnselectedPeer])
            #expect(runtime.conversations.conversationsByID[.directPeer(newUnselectedPeer)]?.firstUnreadMessageID == "unselected-unread-1")

            // When an unread fingerprint-matched old peer folds into an already-open empty
            // foreground chat, unread state and delivered notifications clear immediately.
            let rotatedOldPeer = PeerID(str: "1234567890abcdef")
            let rotatedNewKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
            let rotatedNewPeer = PeerID(hexData: rotatedNewKey).toShort()
            let rotatedFingerprint = rotatedNewKey.sha256Fingerprint()
            runtime.chatViewModel.setStoredFingerprint(rotatedFingerprint, for: rotatedOldPeer)
            runtime.conversations.append(
                BitchatMessage(
                    id: "rotated-unread-1",
                    sender: "eve",
                    content: "unread before rotation",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: runtime.chatViewModel.nickname,
                    senderPeerID: rotatedOldPeer
                ),
                to: .directPeer(rotatedOldPeer)
            )
            runtime.conversations.markUnread(.directPeer(rotatedOldPeer), firstUnreadMessageID: "rotated-unread-1")
            transport.connectedPeers.insert(rotatedNewPeer)
            transport.peerNicknames[rotatedNewPeer] = "eve"
            transport.updatePeerSnapshots([
                TransportPeerSnapshot(
                    peerID: rotatedNewPeer,
                    nickname: "eve",
                    isConnected: true,
                    noisePublicKey: rotatedNewKey,
                    lastSeen: Date()
                )
            ])
            let eveSynced = await TestHelpers.waitUntil(
                { runtime.chatViewModel.getFingerprint(for: rotatedNewPeer) == rotatedFingerprint },
                timeout: TestConstants.settleTimeout
            )
            #expect(eveSynced)

            runtime.chatViewModel.startPrivateChat(with: newUnselectedPeer)
            runtime.chatViewModel.startPrivateChat(with: rotatedNewPeer)
            #expect(runtime.conversations.selectedPrivatePeerID == rotatedNewPeer)
            #expect(runtime.privateInboxModel.unreadPeerIDs == [rotatedOldPeer])

            clearedThreads.withLock { $0.removeAll() }
            runtime.chatViewModel.migratePrivateChatsIfNeeded(for: rotatedNewPeer)
            let rotatedClears = clearedThreads.withLock { $0 }
            #expect(rotatedClears.count == 1)
            let rotatedCleared = try #require(rotatedClears.first)
            #expect(rotatedCleared.contains(NotificationService.directThreadID(for: rotatedNewPeer.id)))
            #expect(rotatedCleared.contains(NotificationService.directThreadID(for: rotatedFingerprint)))
            #expect(rotatedCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)
        }
    }

    @Test("inactive friend-invite URL open defers notification clear until foreground activation and drops when closed or superseded")
    func inactiveFriendInviteOpenDefersNotificationClearUntilForeground() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suiteName = "runtime-inactive-invite-clear-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defer { NostrPeerInteropStore.shared.resetForPanic() }

            let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
            let recipient = try #require(try idBridge.getCurrentNostrIdentity())

            let aliceNoiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let aliceSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            let aliceNostr = try NostrIdentity.generate()
            let aliceInvite = try #require(FriendInvite.makeSigned(
                nickname: "alice",
                noisePublicKey: aliceNoiseKey,
                signingPublicKey: aliceSigningKey,
                nostrIdentity: aliceNostr
            ))
            let aliceInviteURL = try #require(aliceInvite.deepLinkURL)
            let aliceFullID = aliceInvite.stablePeerID
            let aliceShortID = aliceFullID.toShort()
            let aliceNostrPeer = PeerID(nostr_: aliceNostr.publicKeyHex)
            let aliceFingerprint = aliceInvite.noiseFingerprint
            defer { FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: aliceNoiseKey) }

            let bobNostr = try NostrIdentity.generate()
            let bobPeer = PeerID(nostr_: bobNostr.publicKeyHex)
            let carolPeer = PeerID(str: "aa22bb44cc66dd88")

            let clearedThreads = Box<[Set<String>]>([])
            let pendingBurst = Box<[PushAuthenticatedHandoff]>([])
            let isBackgrounded = Box<Bool>(true)
            let now = Int(Date().timeIntervalSince1970)

            var deps = makeDeps(
                locationManager: makeLocationManager(),
                clearedThreads: clearedThreads
            )
            deps.isApplicationBackgrounded = { isBackgrounded.withLock { $0 } }
            deps.drainPushAuthenticatedHandoffs = { _, _ in
                pendingBurst.withLock { items in
                    let drained = items
                    items.removeAll()
                    return drained
                }
            }

            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: idBridge,
                dependencies: deps,
                transport: MockTransport(),
                userDefaults: defaults
            )
            let dmClears: () -> [Set<String>] = {
                clearedThreads.withLock { $0 }.filter { $0 != [NotificationServiceProcessor.suppressedThreadID] }
            }

            // (a) Inactive invite URL queues clear; backgrounded start() drain neither clears nor drops it;
            // foreground activation clears all aliases + verification + genericPrivateThreadID once.
            runtime.chatViewModel.setAppActive(false)
            runtime.handleOpenURL(aliceInviteURL)
            #expect(runtime.conversations.selectedPrivatePeerID == aliceFullID)
            #expect(runtime.privateInboxModel.unreadPeerIDs.isEmpty)
            #expect(clearedThreads.withLock { $0 }.isEmpty)

            runtime.conversations.append(
                BitchatMessage(
                    id: "rumor-alice-existing-1",
                    sender: "alice",
                    content: "already seen",
                    timestamp: Date(timeIntervalSince1970: TimeInterval(now)),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: runtime.chatViewModel.nickname,
                    senderPeerID: aliceFullID
                ),
                to: .directPeer(aliceFullID)
            )
            pendingBurst.withLock {
                $0 = [
                    PushAuthenticatedHandoff(
                        id: "handoff-alice-duplicate-start",
                        recipientPubkeyHex: recipient.publicKeyHex,
                        senderPubkeyHex: aliceNostr.publicKeyHex,
                        peerID: aliceFullID.id,
                        rumorID: "rumor-alice-existing-1",
                        rumorTimestamp: now,
                        decryptedContent: "already seen",
                        storedAt: now,
                        isBitChatEmbedded: false
                    )
                ]
            }
            runtime.start()
            #expect(clearedThreads.withLock { $0 }.isEmpty)

            isBackgrounded.withLock { $0 = false }
            runtime.handleDidBecomeActiveNotification()
            let firstResumeClears = dmClears()
            #expect(firstResumeClears.count == 1)
            let aliceCleared = try #require(firstResumeClears.first)
            #expect(aliceCleared.contains(NotificationService.directThreadID(for: aliceFullID.id)))
            #expect(aliceCleared.contains(NotificationService.directThreadID(for: aliceShortID.id)))
            #expect(aliceCleared.contains(NotificationService.directThreadID(for: aliceNostrPeer.id)))
            #expect(aliceCleared.contains(NotificationService.directThreadID(for: aliceFingerprint)))
            #expect(aliceCleared.contains(NotificationService.verificationThreadID(for: aliceFullID)))
            #expect(aliceCleared.contains(NotificationService.verificationThreadID(for: aliceShortID)))
            #expect(aliceCleared.contains(NotificationService.verificationThreadID(for: aliceNostrPeer)))
            #expect(aliceCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))

            // Repeat foreground activation must not double-clear.
            clearedThreads.withLock { $0.removeAll() }
            runtime.handleDidBecomeActiveNotification()
            #expect(dmClears().isEmpty)

            // (b) Inactive invite URL + pending Bob push handoff: foreground activation clears Alice's
            // aliases while preserving genericPrivateThreadID for Bob.
            runtime.chatViewModel.endPrivateChat()
            runtime.chatViewModel.setAppActive(false)
            clearedThreads.withLock { $0.removeAll() }
            pendingBurst.withLock {
                $0 = [
                    PushAuthenticatedHandoff(
                        id: "handoff-bob-pending",
                        recipientPubkeyHex: recipient.publicKeyHex,
                        senderPubkeyHex: bobNostr.publicKeyHex,
                        peerID: bobPeer.id,
                        rumorID: "rumor-bob-pending-1",
                        rumorTimestamp: now + 1,
                        decryptedContent: "unread from bob",
                        storedAt: now + 1,
                        isBitChatEmbedded: false
                    )
                ]
            }

            runtime.handleOpenURL(aliceInviteURL)
            #expect(clearedThreads.withLock { $0 }.isEmpty)

            runtime.handleDidBecomeActiveNotification()
            let bobPendingClears = dmClears()
            #expect(bobPendingClears.count == 1)
            let alicePreservingGeneric = try #require(bobPendingClears.first)
            #expect(alicePreservingGeneric.contains(NotificationService.directThreadID(for: aliceFullID.id)))
            #expect(alicePreservingGeneric.contains(NotificationService.directThreadID(for: aliceShortID.id)))
            #expect(alicePreservingGeneric.contains(NotificationService.directThreadID(for: aliceNostrPeer.id)))
            #expect(alicePreservingGeneric.contains(NotificationService.directThreadID(for: aliceFingerprint)))
            #expect(alicePreservingGeneric.contains(NotificationService.verificationThreadID(for: aliceFullID)))
            #expect(!alicePreservingGeneric.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs == [bobPeer])
            runtime.conversations.markRead(.directPeer(bobPeer))

            // (c) Inactive invite URL followed by closing via geohash deep link must NOT wipe Alice on foreground.
            runtime.chatViewModel.setAppActive(false)
            runtime.handleOpenURL(aliceInviteURL)
            #expect(runtime.conversations.selectedPrivatePeerID == aliceFullID)
            runtime.handleOpenURL(URL(string: "bitchat://geohash/u4pru")!)
            #expect(runtime.conversations.selectedPrivatePeerID == nil)

            clearedThreads.withLock { $0.removeAll() }
            runtime.handleDidBecomeActiveNotification()
            #expect(dmClears().isEmpty)

            // Inactive invite URL followed by switching directly to another peer clears only the new peer.
            runtime.chatViewModel.setAppActive(false)
            runtime.handleOpenURL(aliceInviteURL)
            runtime.chatViewModel.startPrivateChat(with: carolPeer)
            #expect(runtime.conversations.selectedPrivatePeerID == carolPeer)

            clearedThreads.withLock { $0.removeAll() }
            runtime.handleDidBecomeActiveNotification()
            let switchedClears = dmClears()
            #expect(switchedClears.count == 1)
            let carolCleared = try #require(switchedClears.first)
            #expect(carolCleared.contains(NotificationService.directThreadID(for: carolPeer.id)))
            #expect(!carolCleared.contains(NotificationService.directThreadID(for: aliceFullID.id)))
            #expect(!carolCleared.contains(NotificationService.directThreadID(for: aliceShortID.id)))
            #expect(!carolCleared.contains(NotificationService.directThreadID(for: aliceNostrPeer.id)))

            // (d) Local privateChat notification tap while inactive drains pending APNs handoffs first
            // so genericPrivateThreadID is preserved for Bob's queued alert.
            runtime.chatViewModel.endPrivateChat()
            runtime.chatViewModel.setAppActive(false)
            pendingBurst.withLock {
                $0 = [
                    PushAuthenticatedHandoff(
                        id: "handoff-bob-local-tap",
                        recipientPubkeyHex: recipient.publicKeyHex,
                        senderPubkeyHex: bobNostr.publicKeyHex,
                        peerID: bobPeer.id,
                        rumorID: "rumor-bob-local-tap-1",
                        rumorTimestamp: now + 2,
                        decryptedContent: "bob waiting on apns",
                        storedAt: now + 2,
                        isBitChatEmbedded: false
                    )
                ]
            }
            clearedThreads.withLock { $0.removeAll() }
            runtime.handleNotificationResponse(
                identifier: "private-local-alice",
                userInfo: ["peerID": aliceFullID.id],
                isRemote: false
            )
            let localTapClears = dmClears()
            #expect(localTapClears.count == 1)
            let localTapCleared = try #require(localTapClears.first)
            #expect(localTapCleared.contains(NotificationService.directThreadID(for: aliceFullID.id)))
            #expect(!localTapCleared.contains(NotificationServiceProcessor.genericPrivateThreadID))
            #expect(runtime.privateInboxModel.unreadPeerIDs == [bobPeer])
            runtime.conversations.markRead(.directPeer(bobPeer))

            // (e) Local privateChat notification tap rejected by startPrivateChat (self peer)
            // neither selects that peer nor clears delivered notifications or genericPrivateThreadID.
            runtime.chatViewModel.endPrivateChat()
            runtime.chatViewModel.setAppActive(true)
            clearedThreads.withLock { $0.removeAll() }
            runtime.handleNotificationResponse(
                identifier: "private-local-self",
                userInfo: ["peerID": runtime.chatViewModel.myPeerID.id],
                isRemote: false
            )
            #expect(runtime.conversations.selectedPrivatePeerID == nil)
            #expect(dmClears().isEmpty)
        }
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
