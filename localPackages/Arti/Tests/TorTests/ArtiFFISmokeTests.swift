import Foundation
import Testing
@testable import Tor

@Suite("Arti Live FFI Smoke & TorManager Lifecycle", .serialized)
struct ArtiFFISmokeTests {
    @Test func liveArtiFFIIdleSymbolsAndSummaryDecodingSmokeTest() {
        // Exercises every C FFI symbol linked from `arti.xcframework` strictly
        // in idle state (no disk I/O, no Tokio runtime, no network).
        #expect(ArtiRuntime.live.isRunning() == 0)
        #expect(ArtiRuntime.live.bootstrapProgress() == 0)
        #expect(ArtiRuntime.live.bootstrapSummary() == "")
        #expect(ArtiRuntime.live.goDormant() == -1)
        #expect(ArtiRuntime.live.wake() == -1)
        #expect(ArtiRuntime.live.stop() == -1)
        // Empty `data_dir` returns -2 before claiming IS_RUNNING or spawning Tokio.
        #expect(ArtiRuntime.live.start("", UInt16(TorProxyDefaults.port)) == -2)
        #expect(ArtiRuntime.live.startAuthenticated?("", 0, "secret") == -2)
        #expect(ArtiRuntime.live.boundPort() == 0)
        #expect(ArtiRuntime.live.isRunning() == 0)
        #expect(ArtiRuntime.live.bootstrapProgress() == 0)

        // Verify UTF-8 summary buffer decoding edge cases.
        let ascii = Array("Active".utf8).map { CChar(bitPattern: $0) }
        #expect(TorManager.decodeBootstrapSummaryBuffer(ascii, written: Int32(ascii.count)) == "Active")
        #expect(TorManager.decodeBootstrapSummaryBuffer(ascii, written: 0) == "")
        #expect(TorManager.decodeBootstrapSummaryBuffer(ascii, written: -1) == "")
        #expect(TorManager.decodeBootstrapSummaryBuffer(ascii, written: Int32(ascii.count + 10)) == "Active")

        let truncatedUTF8 = Array("Dormant ".utf8).map { CChar(bitPattern: $0) }
            + [CChar(bitPattern: 0xE2), CChar(bitPattern: 0x80), 0]
        let decoded = TorManager.decodeBootstrapSummaryBuffer(truncatedUTF8, written: Int32(truncatedUTF8.count - 1))
        #expect(decoded.hasPrefix("Dormant "))
    }

    @Test @MainActor
    func goDormantOnBackgroundSignalsRuntimeOnlyWhenRunning() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-dormant-signal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = MockLifecycleRuntimeState()
        let runtime = state.makeRuntime(tempDir: tempDir)
        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)

        // Idle (`status == 0`): must not signal `arti_go_dormant()`.
        manager.goDormantOnBackground()
        #expect(state.snapshot().goDormantCalls == 0)

        // Stopping/reaping (`status == 2`): must not signal `arti_go_dormant()`.
        state.setStatus(2)
        manager.goDormantOnBackground()
        #expect(state.snapshot().goDormantCalls == 0)

        // Running (`status == 1`): `goDormantOnBackground()` signals `arti_go_dormant()`,
        // clears readiness, and foreground return restarts cleanly.
        state.setStatus(0)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        try #require(await waitUntil { manager.isReady && state.snapshot().startCalls == 1 })

        manager.setAppForeground(false)
        manager.goDormantOnBackground()
        #expect(state.snapshot().goDormantCalls == 1)
        #expect(!manager.isReady)
        #expect(!manager.isStarting)
        #expect(!manager.restarting)

        manager.setAppForeground(true)
        manager.ensureRunningOnForeground()
        try #require(await waitUntil {
            manager.isReady && state.snapshot().stopCalls == 1 && state.snapshot().startCalls == 2
        })
        manager.shutdownCompletely()
    }

    @Test @MainActor
    func startIfNeededWakesAlreadyRunningArtiInstance() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-wake-already-running-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = MockLifecycleRuntimeState()
        state.seedAlreadyRunningDormant()
        let runtime = state.makeRuntime(tempDir: tempDir)
        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)

        manager.startIfNeeded()
        try #require(await waitUntil { manager.isReady })

        let snapshot = state.snapshot()
        #expect(snapshot.startCalls == 0)
        #expect(snapshot.wakeCalls == 1)
        #expect(manager.bootstrapSummary == "Active")
        manager.shutdownCompletely()
    }

    @Test @MainActor
    func restartsClearReadinessSynchronouslyBeforeDetachedRestartRuns() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-sync-clear-ready-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = MockLifecycleRuntimeState()
        let runtime = state.makeRuntime(tempDir: tempDir)
        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        try #require(await waitUntil { manager.isReady && state.snapshot().startCalls == 1 })

        // 1. `ensureRunningOnForeground(forceRestart: true)` must clear readiness synchronously.
        manager.ensureRunningOnForeground(forceRestart: true)
        #expect(manager.restarting)
        #expect(!manager.isReady)
        #expect(!manager.networkPermitted)
        try #require(await waitUntil { manager.isReady && state.snapshot().startCalls == 2 })

        // 2. `retryBootstrap(clearState: true)` (`performRetryBootstrap`) must clear readiness synchronously.
        manager.retryBootstrap(clearState: true)
        #expect(manager.restarting)
        #expect(!manager.isReady)
        #expect(!manager.networkPermitted)
        try #require(await waitUntil { manager.isReady && state.snapshot().startCalls == 3 })

        // 3. `handleNetworkPathChange(interfaceChanged: true)` must clear readiness synchronously.
        manager.handleNetworkPathChange(interfaceChanged: true)
        #expect(manager.restarting)
        #expect(!manager.isReady)
        #expect(!manager.networkPermitted)
        try #require(await waitUntil { manager.isReady && state.snapshot().startCalls == 4 })

        manager.shutdownCompletely()
    }

    @Test @MainActor
    func handleNetworkPathChangeHonorsConfiguredRestartCooldown() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-restart-cooldown-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let state = MockLifecycleRuntimeState()
        let runtime = state.makeRuntime(tempDir: tempDir, restartCooldown: 0.45)
        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        try #require(await waitUntil { manager.isReady && state.snapshot().startCalls == 1 })

        // Trigger one restart so `lastRestartAt` is populated.
        manager.ensureRunningOnForeground(forceRestart: true)
        try #require(await waitUntil { manager.isReady && state.snapshot().startCalls == 2 })

        // An immediate interface switch inside the 0.45s cooldown must defer, not restart synchronously,
        // and then fire automatically once the configured 0.45s cooldown elapses (well under 3.0s).
        let deferredAt = Date()
        manager.handleNetworkPathChange(interfaceChanged: true)
        #expect(!manager.restarting)
        #expect(state.snapshot().startCalls == 2)

        let deferredFired = await waitUntil(timeout: 2.0) {
            state.snapshot().startCalls == 3 && manager.isReady
        }
        #expect(deferredFired)
        #expect(Date().timeIntervalSince(deferredAt) < 2.0)
        #expect(state.snapshot().stopCalls == 2)

        manager.shutdownCompletely()
    }
}

private final class MockLifecycleRuntimeState: @unchecked Sendable {
    private let lock = NSLock()
    private var status: Int32 = 0
    private var progress: Int32 = 0
    private var summary: String = ""
    private var socksUp = false
    private var startCalls = 0
    private var stopCalls = 0
    private var goDormantCalls = 0
    private var wakeCalls = 0

    func setStatus(_ next: Int32) {
        lock.withLock { status = next }
    }

    func seedAlreadyRunningDormant() {
        lock.withLock {
            status = 1
            progress = 100
            summary = "Dormant"
            socksUp = true
        }
    }

    func recordStart() -> Int32 {
        lock.withLock {
            startCalls += 1
            status = 1
            progress = 100
            summary = "Ready"
            socksUp = true
            return 0
        }
    }

    func recordStop() -> Int32 {
        lock.withLock {
            stopCalls += 1
            let wasRunning = status == 1
            status = 0
            progress = 0
            summary = ""
            socksUp = false
            return wasRunning ? 0 : -1
        }
    }

    func recordGoDormant() -> Int32 {
        lock.withLock {
            goDormantCalls += 1
            guard status == 1 else { return -1 }
            summary = "Dormant"
            return 0
        }
    }

    func recordWake() -> Int32 {
        lock.withLock {
            wakeCalls += 1
            guard status == 1 else { return -1 }
            summary = "Active"
            return 0
        }
    }

    func snapshot() -> (
        status: Int32,
        progress: Int32,
        summary: String,
        socksUp: Bool,
        startCalls: Int,
        stopCalls: Int,
        goDormantCalls: Int,
        wakeCalls: Int
    ) {
        lock.withLock {
            (status, progress, summary, socksUp, startCalls, stopCalls, goDormantCalls, wakeCalls)
        }
    }

    func makeRuntime(tempDir: URL, restartCooldown: TimeInterval = 0) -> ArtiRuntime {
        ArtiRuntime(
            start: { _, _ in self.recordStart() },
            stop: { self.recordStop() },
            isRunning: { self.snapshot().status },
            bootstrapProgress: { self.snapshot().progress },
            bootstrapSummary: { self.snapshot().summary },
            probeSocks: { _ in self.snapshot().socksUp },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 2.0,
            socksProbeTimeout: 2.0,
            pollIntervalNanoseconds: 5_000_000,
            stopPollIntervalNanoseconds: 2_000_000,
            restartCooldown: restartCooldown,
            goDormant: { self.recordGoDormant() },
            wake: { self.recordWake() }
        )
    }
}

@MainActor
private func waitUntil(
    timeout: TimeInterval = 2.0,
    condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}
