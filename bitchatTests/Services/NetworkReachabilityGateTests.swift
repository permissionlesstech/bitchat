import Combine
import XCTest
@testable import bitchat

/// Covers the reachability-gate decision logic (pure debounce) and the
/// `NetworkActivationService` wiring that suppresses Tor/relay startup when
/// there is provably no network.
@MainActor
final class NetworkReachabilityGateTests: XCTestCase {

    // MARK: - Pure debounce logic

    func test_debounce_satisfiedStaysReachable() {
        var d = ReachabilityDebounce(interval: 2.5, initial: true)
        let t0 = Date()
        // An interface remains present: no change, no pending.
        XCTAssertNil(d.observe(reachable: true, at: t0))
        XCTAssertTrue(d.committed)
        XCTAssertFalse(d.hasPendingChange)
    }

    func test_debounce_unsatisfiedSuppressesAfterInterval() {
        var d = ReachabilityDebounce(interval: 2.5, initial: true)
        let t0 = Date()
        // Path drops: not committed immediately (within debounce window).
        XCTAssertNil(d.observe(reachable: false, at: t0))
        XCTAssertTrue(d.committed)
        XCTAssertTrue(d.hasPendingChange)
        // Still within window.
        XCTAssertNil(d.flush(at: t0.addingTimeInterval(1.0)))
        XCTAssertTrue(d.committed)
        // Past the window: commit unreachable.
        XCTAssertEqual(d.flush(at: t0.addingTimeInterval(2.5)), false)
        XCTAssertFalse(d.committed)
        XCTAssertFalse(d.hasPendingChange)
    }

    func test_debounce_flapIsIgnored() {
        var d = ReachabilityDebounce(interval: 2.5, initial: true)
        let t0 = Date()
        // Drop then recover well within the window — must never commit a change.
        XCTAssertNil(d.observe(reachable: false, at: t0))
        XCTAssertTrue(d.hasPendingChange)
        XCTAssertNil(d.observe(reachable: true, at: t0.addingTimeInterval(0.5)))
        XCTAssertFalse(d.hasPendingChange, "recovery should cancel the pending drop")
        // A late flush after the original deadline is a no-op (nothing pending).
        XCTAssertNil(d.flush(at: t0.addingTimeInterval(3.0)))
        XCTAssertTrue(d.committed)
    }

    func test_debounce_recoverAfterOutageCommitsAfterInterval() {
        var d = ReachabilityDebounce(interval: 2.5, initial: false)
        let t0 = Date()
        XCTAssertNil(d.observe(reachable: true, at: t0))
        XCTAssertTrue(d.hasPendingChange)
        XCTAssertEqual(d.flush(at: t0.addingTimeInterval(2.5)), true)
        XCTAssertTrue(d.committed)
    }

    func test_debounce_duplicateObservationsPreservePendingDeadline() {
        var d = ReachabilityDebounce(interval: 2.5, initial: true)
        let t0 = Date()
        XCTAssertNil(d.observe(reachable: false, at: t0))
        // Duplicate unsatisfied updates mid-window keep the original deadline.
        XCTAssertNil(d.observe(reachable: false, at: t0.addingTimeInterval(1.0)))
        XCTAssertEqual(d.pendingRemaining(at: t0.addingTimeInterval(1.0)), 1.5)
        // A duplicate arriving past the deadline commits immediately.
        XCTAssertEqual(d.observe(reachable: false, at: t0.addingTimeInterval(2.5)), false)
        XCTAssertNil(d.pendingRemaining(at: t0.addingTimeInterval(2.5)))
    }

    /// Wiring only: a duplicate mid-window still yields exactly one committed
    /// `false`, published through the monitor's debounce.
    ///
    /// This deliberately makes no assertion about *when* the flush fires. It
    /// used to bound elapsed wall-clock time at 1.4 s to prove the deadline was
    /// not restarted, which flaked on loaded CI runners — one observed run took
    /// 3.75 s, because `Task.sleep` and the `asyncAfter` flush are both real
    /// time and neither is bounded above on a busy machine. No wall-clock bound
    /// can distinguish "deadline preserved" from "runner is slow", so the timing
    /// property is asserted where it is computable instead:
    /// `test_debounce_duplicateObservationsPreservePendingDeadline` drives
    /// `ReachabilityDebounce` with injected timestamps and checks
    /// `pendingRemaining` directly.
    ///
    /// The clock is injected here so the debounce arithmetic is deterministic
    /// even though the flush itself is scheduled in real time.
    func test_monitor_duplicateUpdatesCommitOnceThroughTheDebounce() async {
        let clock = MutableDate(now: Date(timeIntervalSince1970: 1_784_000_000))
        let monitor = NWPathReachabilityMonitor(
            debounceInterval: 0.2,
            now: { clock.now }
        )
        var received: [Bool] = []
        let cancellable = monitor.reachabilityPublisher.sink { received.append($0) }
        defer { cancellable.cancel() }

        monitor.ingest(reachable: false)
        // Duplicate unsatisfied update mid-window (e.g. an interface detail
        // change while still offline).
        clock.now = clock.now.addingTimeInterval(0.1)
        monitor.ingest(reachable: false)
        // Past the original deadline, so the scheduled flush commits.
        clock.now = clock.now.addingTimeInterval(0.2)

        // Generous: this is a liveness check, not a latency bound. A real
        // regression — never committing — still fails, just later.
        let committed = await waitUntil(timeout: 10.0) { !received.isEmpty }
        XCTAssertTrue(committed)
        XCTAssertEqual(received, [false])
    }

    // MARK: - Service gating

    func test_start_whenUnreachable_suppressesTorAndRelays() {
        let ctx = makeService(permission: .authorized, reachable: false)
        ctx.service.start()

        XCTAssertFalse(ctx.service.activationAllowed)
        XCTAssertFalse(ctx.service.isNetworkReachable)
        XCTAssertTrue(ctx.reachability.startCalled)
        XCTAssertEqual(ctx.torController.startIfNeededCallCount, 0)
        XCTAssertEqual(ctx.torController.autoStartAllowedValues, [false])
        XCTAssertEqual(ctx.relayController.connectCallCount, 0)
        XCTAssertEqual(ctx.relayController.disconnectCallCount, 1)
    }

    func test_start_whenReachable_allowsTorAndRelays() {
        let ctx = makeService(permission: .authorized, reachable: true)
        ctx.service.start()

        XCTAssertTrue(ctx.service.activationAllowed)
        XCTAssertEqual(ctx.torController.startIfNeededCallCount, 1)
        XCTAssertEqual(ctx.relayController.connectCallCount, 1)
    }

    func test_reachabilityRecovery_resumesTorAndRelays() async {
        let ctx = makeService(permission: .authorized, reachable: false)
        ctx.service.start()
        XCTAssertFalse(ctx.service.activationAllowed)

        ctx.reachability.set(true)
        let resumed = await waitUntil { ctx.service.activationAllowed }
        XCTAssertTrue(resumed)
        XCTAssertTrue(ctx.service.isNetworkReachable)
        XCTAssertGreaterThanOrEqual(ctx.torController.startIfNeededCallCount, 1)
        XCTAssertGreaterThanOrEqual(ctx.relayController.connectCallCount, 1)
    }

    func test_reachabilityLoss_disconnectsRelaysAndStopsTor() async {
        let ctx = makeService(permission: .authorized, reachable: true)
        ctx.service.start()
        XCTAssertTrue(ctx.service.activationAllowed)
        let disconnectsBefore = ctx.relayController.disconnectCallCount

        ctx.reachability.set(false)
        let suppressed = await waitUntil { !ctx.service.activationAllowed }
        XCTAssertTrue(suppressed)
        XCTAssertFalse(ctx.service.isNetworkReachable)
        XCTAssertGreaterThan(ctx.relayController.disconnectCallCount, disconnectsBefore)
        XCTAssertTrue(ctx.torController.autoStartAllowedValues.contains(false))
        XCTAssertGreaterThanOrEqual(ctx.torController.shutdownCompletelyCallCount, 1)
    }

    func test_monitor_interfaceSwitchAndShortBlipEmitPathDidChange() {
        let clock = MutableDate(now: Date(timeIntervalSince1970: 1_784_000_000))
        let monitor = NWPathReachabilityMonitor(debounceInterval: 2.5, now: { clock.now })
        var pathChanges = 0
        let cancellable = monitor.pathDidChangePublisher.sink { pathChanges += 1 }
        defer { cancellable.cancel() }

        let wifi = NetworkInterfaceSignature(usesWiFi: true)
        let cellular = NetworkInterfaceSignature(usesCellular: true)

        // Initial Wi-Fi observation establishes baseline (no spurious path change).
        monitor.ingest(reachable: true, interfaceSignature: wifi)
        XCTAssertEqual(pathChanges, 0)

        // Switching Wi-Fi → Cellular emits a path change while staying reachable.
        monitor.ingest(reachable: true, interfaceSignature: cellular)
        XCTAssertEqual(pathChanges, 1)
        XCTAssertTrue(monitor.isReachable)

        // A brief (<2.5s) unsatisfied blip that recovers also emits a path change.
        monitor.ingest(reachable: false, interfaceSignature: nil)
        clock.now = clock.now.addingTimeInterval(0.8)
        monitor.ingest(reachable: true, interfaceSignature: cellular)
        XCTAssertEqual(pathChanges, 2)
        XCTAssertTrue(monitor.isReachable)
    }

    func test_reachabilityRecoveryAndPathChange_driveRelayRecoveryHooks() async {
        let ctx = makeService(permission: .authorized, reachable: false)
        ctx.service.start()
        XCTAssertEqual(ctx.relayController.resetForNetworkRecoveryCallCount, 0)

        ctx.reachability.set(true)
        let resumed = await waitUntil { ctx.service.activationAllowed }
        XCTAssertTrue(resumed)
        XCTAssertEqual(ctx.relayController.resetForNetworkRecoveryCallCount, 1)

        ctx.reachability.emitPathChange()
        let recovered = await waitUntil { ctx.relayController.recoverFailedRelaysCallCount == 1 }
        XCTAssertTrue(recovered)
        XCTAssertEqual(ctx.torController.pathChangeInterfaceFlags, [false])
    }

    func test_monitor_stop_resetsPendingDebounceState() {
        let clock = MutableDate(now: Date(timeIntervalSince1970: 1_784_000_000))
        let monitor = NWPathReachabilityMonitor(debounceInterval: 2.5, now: { clock.now })
        var pathChanges = 0
        let cancellable = monitor.pathDidChangePublisher.sink { pathChanges += 1 }
        defer { cancellable.cancel() }

        monitor.start()
        monitor.ingest(reachable: false, interfaceSignature: nil)
        monitor.stop()

        // After restart, a normal reachable update must not see the pre-stop
        // pending drop as a short-blip recovery.
        monitor.start()
        clock.now = clock.now.addingTimeInterval(0.5)
        monitor.ingest(reachable: true, interfaceSignature: NetworkInterfaceSignature(usesWiFi: true))
        XCTAssertEqual(pathChanges, 0)
        XCTAssertTrue(monitor.isReachable)
    }

    func test_monitor_debouncedRecoveryPreservesInterfaceSignatureForNextSwitch() async {
        let clock = MutableDate(now: Date(timeIntervalSince1970: 1_784_000_000))
        let monitor = NWPathReachabilityMonitor(debounceInterval: 0.05, now: { clock.now })
        var reachabilityEvents: [Bool] = []
        var pathEvents: [NetworkPathChangeEvent] = []
        let reachabilityCancellable = monitor.reachabilityPublisher.sink { reachabilityEvents.append($0) }
        let pathCancellable = monitor.pathChangeEventPublisher.sink { pathEvents.append($0) }
        defer {
            reachabilityCancellable.cancel()
            pathCancellable.cancel()
        }

        let wifi = NetworkInterfaceSignature(usesWiFi: true)
        let cellular = NetworkInterfaceSignature(usesCellular: true)

        // Start on Wi-Fi, then lose connectivity past the debounce window.
        monitor.ingest(reachable: true, interfaceSignature: wifi)
        monitor.ingest(reachable: false, interfaceSignature: nil)
        clock.now = clock.now.addingTimeInterval(0.1)
        let wentOffline = await waitUntil(timeout: 10.0) { !monitor.isReachable }
        XCTAssertTrue(wentOffline)
        XCTAssertEqual(reachabilityEvents, [false])
        XCTAssertTrue(pathEvents.isEmpty)

        // Recover on Wi-Fi past the debounce window.
        monitor.ingest(reachable: true, interfaceSignature: wifi)
        clock.now = clock.now.addingTimeInterval(0.1)
        let recovered = await waitUntil(timeout: 10.0) { monitor.isReachable }
        XCTAssertTrue(recovered)
        XCTAssertEqual(reachabilityEvents, [false, true])
        XCTAssertTrue(pathEvents.isEmpty)

        // The first subsequent Wi-Fi <-> Cellular handoff must emit .interfaceChanged.
        monitor.ingest(reachable: true, interfaceSignature: cellular)
        XCTAssertEqual(pathEvents, [.interfaceChanged])
    }

    func test_monitor_debouncedRecoveryUpdatesPendingSignatureAndClearsOnAbort() async {
        let clock = MutableDate(now: Date(timeIntervalSince1970: 1_784_000_000))
        let monitor = NWPathReachabilityMonitor(debounceInterval: 0.05, now: { clock.now })
        var pathEvents: [NetworkPathChangeEvent] = []
        let cancellable = monitor.pathChangeEventPublisher.sink { pathEvents.append($0) }
        defer { cancellable.cancel() }

        let wifi = NetworkInterfaceSignature(usesWiFi: true)
        let cellular = NetworkInterfaceSignature(usesCellular: true)

        // Commit unreachable first.
        monitor.ingest(reachable: false, interfaceSignature: nil)
        clock.now = clock.now.addingTimeInterval(0.1)
        let wentOffline = await waitUntil(timeout: 10.0) { !monitor.isReachable }
        XCTAssertTrue(wentOffline)

        // A pending recovery on Wi-Fi that drops back offline must clear its pending signature.
        monitor.ingest(reachable: true, interfaceSignature: wifi)
        clock.now = clock.now.addingTimeInterval(0.01)
        monitor.ingest(reachable: false, interfaceSignature: nil)
        monitor.ingest(reachable: true, interfaceSignature: nil)
        clock.now = clock.now.addingTimeInterval(0.1)
        let recoveredWithoutSig = await waitUntil(timeout: 10.0) { monitor.isReachable }
        XCTAssertTrue(recoveredWithoutSig)

        // With no recovered signature committed, switching to Cellular has no prior baseline.
        monitor.ingest(reachable: true, interfaceSignature: cellular)
        XCTAssertTrue(pathEvents.isEmpty)

        // Go offline again, then switch pending signature Wi-Fi -> Cellular before recovery commits.
        monitor.ingest(reachable: false, interfaceSignature: nil)
        clock.now = clock.now.addingTimeInterval(0.1)
        let wentOfflineAgain = await waitUntil(timeout: 10.0) { !monitor.isReachable }
        XCTAssertTrue(wentOfflineAgain)

        monitor.ingest(reachable: true, interfaceSignature: wifi)
        clock.now = clock.now.addingTimeInterval(0.01)
        monitor.ingest(reachable: true, interfaceSignature: cellular)
        clock.now = clock.now.addingTimeInterval(0.1)
        let recoveredOnCellular = await waitUntil(timeout: 10.0) { monitor.isReachable }
        XCTAssertTrue(recoveredOnCellular)
        XCTAssertTrue(pathEvents.isEmpty)

        // First post-recovery handoff back to Wi-Fi must emit .interfaceChanged from Cellular.
        monitor.ingest(reachable: true, interfaceSignature: wifi)
        XCTAssertEqual(pathEvents, [.interfaceChanged])

        // Re-confirming the same interface after debounced recovery emits nothing spurious.
        monitor.ingest(reachable: false, interfaceSignature: nil)
        clock.now = clock.now.addingTimeInterval(0.1)
        let wentOfflineThird = await waitUntil(timeout: 10.0) { !monitor.isReachable }
        XCTAssertTrue(wentOfflineThird)

        monitor.ingest(reachable: true, interfaceSignature: wifi)
        clock.now = clock.now.addingTimeInterval(0.1)
        let recoveredOnWiFi = await waitUntil(timeout: 10.0) { monitor.isReachable }
        XCTAssertTrue(recoveredOnWiFi)

        monitor.ingest(reachable: true, interfaceSignature: wifi)
        XCTAssertEqual(pathEvents, [.interfaceChanged])
    }

    func test_monitor_debouncedRecoveryImmediateObserveCommitPreservesPendingSignature() {
        let clock = MutableDate(now: Date(timeIntervalSince1970: 1_784_000_000))
        let monitor = NWPathReachabilityMonitor(debounceInterval: 2.5, now: { clock.now })
        var pathEvents: [NetworkPathChangeEvent] = []
        let cancellable = monitor.pathChangeEventPublisher.sink { pathEvents.append($0) }
        defer { cancellable.cancel() }

        let wifi = NetworkInterfaceSignature(usesWiFi: true)
        let cellular = NetworkInterfaceSignature(usesCellular: true)

        monitor.ingest(reachable: false, interfaceSignature: nil)
        clock.now = clock.now.addingTimeInterval(2.5)
        monitor.ingest(reachable: false, interfaceSignature: nil)
        XCTAssertFalse(monitor.isReachable)

        // Arm pending recovery on Wi-Fi, then commit synchronously in ingest() past the deadline.
        monitor.ingest(reachable: true, interfaceSignature: wifi)
        XCTAssertFalse(monitor.isReachable)
        clock.now = clock.now.addingTimeInterval(2.5)
        monitor.ingest(reachable: true, interfaceSignature: nil)
        XCTAssertTrue(monitor.isReachable)
        XCTAssertTrue(pathEvents.isEmpty)

        // Next switch to Cellular must see the promoted Wi-Fi signature.
        monitor.ingest(reachable: true, interfaceSignature: cellular)
        XCTAssertEqual(pathEvents, [.interfaceChanged])
    }

    func test_monitor_stop_clearsPendingRecoverySignature() {
        let clock = MutableDate(now: Date(timeIntervalSince1970: 1_784_000_000))
        let monitor = NWPathReachabilityMonitor(debounceInterval: 2.5, now: { clock.now })
        var pathEvents: [NetworkPathChangeEvent] = []
        let cancellable = monitor.pathChangeEventPublisher.sink { pathEvents.append($0) }
        defer { cancellable.cancel() }

        let wifi = NetworkInterfaceSignature(usesWiFi: true)
        let cellular = NetworkInterfaceSignature(usesCellular: true)

        monitor.start()
        monitor.ingest(reachable: false, interfaceSignature: nil)
        clock.now = clock.now.addingTimeInterval(2.5)
        monitor.ingest(reachable: false, interfaceSignature: nil)
        XCTAssertFalse(monitor.isReachable)

        monitor.ingest(reachable: true, interfaceSignature: wifi)
        monitor.stop()

        // After stop(), a subsequent offline -> reachable recovery without a signature must not promote
        // the pre-stop pending Wi-Fi signature.
        monitor.ingest(reachable: false, interfaceSignature: nil)
        clock.now = clock.now.addingTimeInterval(2.5)
        monitor.ingest(reachable: false, interfaceSignature: nil)
        XCTAssertFalse(monitor.isReachable)

        monitor.ingest(reachable: true, interfaceSignature: nil)
        clock.now = clock.now.addingTimeInterval(2.5)
        monitor.ingest(reachable: true, interfaceSignature: nil)
        XCTAssertTrue(monitor.isReachable)

        monitor.ingest(reachable: true, interfaceSignature: cellular)
        XCTAssertTrue(pathEvents.isEmpty)
    }

    func test_interfaceChange_notifiesTorControllerWhenTorEnabled() async {
        let ctx = makeService(permission: .authorized, reachable: true, seedTorPreference: true)
        ctx.service.start()

        ctx.reachability.emitPathChangeEvent(.interfaceChanged)
        let notified = await waitUntil { !ctx.torController.pathChangeInterfaceFlags.isEmpty }
        XCTAssertTrue(notified)
        XCTAssertEqual(ctx.torController.pathChangeInterfaceFlags, [true])
    }

    func test_setUserTorEnabled_callsResetForNetworkRecoveryOnProxyToggle() {
        let ctx = makeService(permission: .authorized, reachable: true, seedTorPreference: true)
        ctx.service.start()
        let resetsBefore = ctx.relayController.resetForNetworkRecoveryCallCount

        ctx.service.setUserTorEnabled(false)
        XCTAssertEqual(ctx.relayController.resetForNetworkRecoveryCallCount, resetsBefore + 1)
    }

    func test_torDefaultsOnAndDisablingRequiresEverydayMode() {
        let ctx = makeService(permission: .authorized, reachable: true, seedTorPreference: nil)
        ctx.service.start()

        // Fresh install in Everyday Mode defaults Tor ON.
        XCTAssertTrue(ctx.service.userTorEnabled)
        XCTAssertEqual(ctx.torController.startIfNeededCallCount, 1)

        // Explicitly disabling Tor in Everyday Mode shuts Tor down.
        ctx.service.setUserTorEnabled(false)
        XCTAssertFalse(ctx.service.userTorEnabled)
        XCTAssertEqual(ctx.torController.shutdownCompletelyCallCount, 1)

        // Switching to Stealth Mode re-enforces Tor ON and blocks disabling it.
        PrivacyModeSettings.applyMode(.stealth, in: ctx.storage, networkActivation: ctx.service)
        XCTAssertTrue(ctx.service.userTorEnabled)
        ctx.service.setUserTorEnabled(false)
        XCTAssertTrue(ctx.service.userTorEnabled)

        // Switching back to Everyday Mode never silently turns Tor off.
        PrivacyModeSettings.applyMode(.everyday, in: ctx.storage, networkActivation: ctx.service)
        XCTAssertTrue(ctx.service.userTorEnabled)
    }

    // MARK: - Harness

    private func makeService(
        permission: LocationChannelManager.PermissionState,
        reachable: Bool,
        seedTorPreference: Bool? = true
    ) -> Context {
        let suiteName = TestEnvironment.scratchSuiteName("NetworkReachabilityGateTests")
        let storage = UserDefaults(suiteName: suiteName)!
        storage.removePersistentDomain(forName: suiteName)
        if let seedTorPreference {
            storage.set(seedTorPreference, forKey: NetworkActivationService.torPreferenceKey)
        }

        let permissionSubject = CurrentValueSubject<LocationChannelManager.PermissionState, Never>(permission)
        let favoritesSubject = CurrentValueSubject<Set<Data>, Never>([])
        let reachability = ControllableReachabilityMonitor(initial: reachable)
        let torController = GateMockTorController()
        let relayController = GateMockRelayController()
        let proxyController = GateMockProxyController()
        let service = NetworkActivationService(
            storage: storage,
            locationPermissionPublisher: permissionSubject.eraseToAnyPublisher(),
            mutualFavoritesPublisher: favoritesSubject.eraseToAnyPublisher(),
            permissionProvider: { permissionSubject.value },
            mutualFavoritesProvider: { favoritesSubject.value },
            reachabilityMonitor: reachability,
            torController: torController,
            relayController: relayController,
            proxyController: proxyController,
            notificationCenter: NotificationCenter()
        )
        return Context(
            service: service,
            storage: storage,
            reachability: reachability,
            torController: torController,
            relayController: relayController
        )
    }

    private func waitUntil(
        timeout: TimeInterval = TestConstants.settleTimeout,
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }
}

@MainActor
private struct Context {
    let service: NetworkActivationService
    let storage: UserDefaults
    let reachability: ControllableReachabilityMonitor
    let torController: GateMockTorController
    let relayController: GateMockRelayController
}

@MainActor
private final class ControllableReachabilityMonitor: NetworkReachabilityMonitoring {
    private let subject: CurrentValueSubject<Bool, Never>
    private let pathChangeSubject = PassthroughSubject<NetworkPathChangeEvent, Never>()
    private(set) var startCalled = false

    init(initial: Bool) {
        subject = CurrentValueSubject(initial)
    }

    var isReachable: Bool { subject.value }
    var reachabilityPublisher: AnyPublisher<Bool, Never> {
        subject.removeDuplicates().dropFirst().eraseToAnyPublisher()
    }
    var pathDidChangePublisher: AnyPublisher<Void, Never> {
        pathChangeSubject.map { _ in () }.eraseToAnyPublisher()
    }
    var pathChangeEventPublisher: AnyPublisher<NetworkPathChangeEvent, Never> {
        pathChangeSubject.eraseToAnyPublisher()
    }
    func start() { startCalled = true }
    func stop() { startCalled = false }
    func set(_ reachable: Bool) { subject.send(reachable) }
    func emitPathChange() { pathChangeSubject.send(.shortBlipRecovery) }
    func emitPathChangeEvent(_ event: NetworkPathChangeEvent) { pathChangeSubject.send(event) }
}

@MainActor
private final class GateMockTorController: NetworkActivationTorControlling {
    private(set) var autoStartAllowedValues: [Bool] = []
    private(set) var startIfNeededCallCount = 0
    private(set) var shutdownCompletelyCallCount = 0
    private(set) var pathChangeInterfaceFlags: [Bool] = []
    func setAutoStartAllowed(_ allowed: Bool) { autoStartAllowedValues.append(allowed) }
    func startIfNeeded() { startIfNeededCallCount += 1 }
    func shutdownCompletely() { shutdownCompletelyCallCount += 1 }
    func handleNetworkPathChange(interfaceChanged: Bool) {
        pathChangeInterfaceFlags.append(interfaceChanged)
    }
}

@MainActor
private final class GateMockRelayController: NetworkActivationRelayControlling {
    private(set) var connectCallCount = 0
    private(set) var disconnectCallCount = 0
    private(set) var resetForNetworkRecoveryCallCount = 0
    private(set) var recoverFailedRelaysCallCount = 0
    func connect() { connectCallCount += 1 }
    func disconnect() { disconnectCallCount += 1 }
    func resetForPanicWipe() {}
    func resetForNetworkRecovery() {
        resetForNetworkRecoveryCallCount += 1
        connectCallCount += 1
    }
    func recoverFailedRelays() {
        recoverFailedRelaysCallCount += 1
    }
}

private final class GateMockProxyController: NetworkActivationProxyControlling {
    private(set) var proxyModes: [Bool] = []
    func setProxyMode(useTor: Bool) { proxyModes.append(useTor) }
    func rebuild() {}
}

/// Controllable clock, so debounce arithmetic is deterministic even where the
/// flush itself is scheduled in real time.
private final class MutableDate: @unchecked Sendable {
    var now: Date

    init(now: Date) {
        self.now = now
    }
}
