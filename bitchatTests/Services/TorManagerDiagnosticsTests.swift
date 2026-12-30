//
// TorManagerDiagnosticsTests.swift
// bitchatTests
//
// Regression tests for Arti bootstrap diagnostics, early crash detection,
// bounded corrupt-state self-healing, and explicit Tor retry recovery.
//

import Foundation
import os
import Testing
@testable import Tor
@testable import bitchat

private final class MockArtiRuntimeState: @unchecked Sendable {
    private let lock = NSLock()
    var startCalls = 0
    var stopCalls = 0
    var running = false
    var progress: Int32 = 0
    var summary: String = ""
    var socksReachable = false
    var events: [String] = []
    var onStart: ((Int, String, MockArtiRuntimeState) -> Int32)?

    func recordEvent(_ event: String) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func takeEvents() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let snapshot = events
        events.removeAll()
        return snapshot
    }

    func recordStart(path: String) -> Int32 {
        lock.lock()
        startCalls += 1
        let attempt = startCalls
        let handler = onStart
        lock.unlock()
        if let handler {
            return handler(attempt, path, self)
        }
        lock.lock()
        running = true
        lock.unlock()
        return 0
    }

    func recordStop() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        events.append("stop")
        stopCalls += 1
        let wasRunning = running
        running = false
        progress = 0
        return wasRunning ? 0 : -1
    }

    func set(running: Bool? = nil, progress: Int32? = nil, summary: String? = nil, socksReachable: Bool? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let running { self.running = running }
        if let progress { self.progress = progress }
        if let summary { self.summary = summary }
        if let socksReachable { self.socksReachable = socksReachable }
    }

    func snapshot() -> (startCalls: Int, stopCalls: Int, running: Bool, progress: Int32, summary: String, socksReachable: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (startCalls, stopCalls, running, progress, summary, socksReachable)
    }
}

private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var enterContinuation: CheckedContinuation<Void, Never>?
    private let releaseSemaphore = DispatchSemaphore(value: 0)

    func pauseOnBackgroundThread() {
        lock.lock()
        entered = true
        let continuation = enterContinuation
        enterContinuation = nil
        let alreadyReleased = released
        lock.unlock()
        continuation?.resume()
        if !alreadyReleased {
            _ = releaseSemaphore.wait(timeout: .now() + TestConstants.settleTimeout)
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if entered {
                lock.unlock()
                continuation.resume()
            } else {
                enterContinuation = continuation
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        let alreadyReleased = released
        released = true
        lock.unlock()
        if !alreadyReleased {
            releaseSemaphore.signal()
        }
    }
}

@MainActor
private func waitForCondition(
    timeout: TimeInterval = TestConstants.settleTimeout,
    condition: @MainActor () -> Bool
) async -> Bool {
    await TestHelpers.waitUntil(condition, timeout: timeout)
}

@MainActor
private func makeDiagnosticsHarness(
    tempDir: URL?,
    bootstrapTimeout: TimeInterval = 10.0,
    restartCooldown: TimeInterval = 0,
    onStart: ((Int, String, MockArtiRuntimeState) -> Int32)? = nil
) -> (manager: TorManager, mock: MockArtiRuntimeState, center: NotificationCenter) {
    let mock = MockArtiRuntimeState()
    mock.onStart = onStart
    let center = NotificationCenter()
    let runtime = ArtiRuntime(
        start: { path, _ in mock.recordStart(path: path) },
        stop: { mock.recordStop() },
        isRunning: { mock.snapshot().running ? 1 : 0 },
        bootstrapProgress: { mock.snapshot().progress },
        bootstrapSummary: { mock.snapshot().summary },
        probeSocks: { _ in mock.snapshot().socksReachable },
        dataDirectoryURL: { tempDir },
        bootstrapTimeout: bootstrapTimeout,
        socksProbeTimeout: bootstrapTimeout,
        pollIntervalNanoseconds: 10_000_000,
        stopPollIntervalNanoseconds: 10_000_000,
        restartCooldown: restartCooldown
    )
    let manager = TorManager(runtime: runtime, notificationCenter: center)
    manager.setAutoStartAllowed(true)
    manager.setAppForeground(true)
    return (manager, mock, center)
}

@Suite(.serialized)
struct TorManagerDiagnosticsTests {
    @Test("Storage remediation scopes CacheCorrupted to cache/ and preserves guards on access/IO errors")
    func recoverableStorageErrorClassification() {
        #expect(TorManager.storageRemediation(for: "Error [PersistentStateCorrupted]: invalid json") == .clearAll)
        #expect(TorManager.storageRemediation(for: "Error [CacheCorrupted]: sqlite database disk image is malformed") == .clearCache)

        // Transient permission, lock, and disk-space errors must never wipe persistent Tor guards.
        #expect(TorManager.storageRemediation(for: "Error [CacheAccessFailed]: permission denied") == nil)
        #expect(TorManager.storageRemediation(for: "Error [PersistentStateAccessFailed]: locked") == nil)
        #expect(TorManager.storageRemediation(for: "Error [StorageIO]: read-only filesystem") == nil)
        #expect(TorManager.storageRemediation(for: "Error [TorDirectoryError]: timed out") == nil)
        #expect(TorManager.storageRemediation(for: "Error [ClockSkew]: clock is behind") == nil)
        #expect(TorManager.storageRemediation(for: "Blocked: unable to connect to guard") == nil)
        #expect(TorManager.storageRemediation(for: "") == nil)
    }

    @Test("Early non-storage Arti exit reports stall immediately with diagnostic summary")
    @MainActor
    func earlyNonStorageExitSurfacesSummaryWithoutWaitingFullDeadline() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-early-exit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let sentinel = tempDir.appendingPathComponent("keep.txt")
        try Data("sentinel".utf8).write(to: sentinel)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (manager, mock, _) = makeDiagnosticsHarness(tempDir: tempDir, bootstrapTimeout: 60.0) { _, _, state in
            state.set(running: false, progress: 0, summary: "Error [ClockSkew]: system clock is behind")
            return 0
        }
        manager.startIfNeeded()

        let stalled = await waitForCondition {
            manager.bootstrapDidStall && !manager.isStarting
        }

        #expect(stalled)
        #expect(!manager.isReady)
        #expect(manager.bootstrapSummary == "Error [ClockSkew]: system clock is behind")
        #expect(mock.snapshot().startCalls == 1)
        // Non-storage errors must preserve existing state directory (guard nodes).
        #expect(FileManager.default.fileExists(atPath: sentinel.path))
    }

    @Test("CacheCorrupted exit clears only arti/cache while preserving arti/state guards across triggers")
    @MainActor
    func corruptStorageExitAutoRecoversOnce() async throws {
        for triggerForegroundRestart in [false, true] {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tor-diag-corrupt-recover-\(UUID().uuidString)", isDirectory: true)
            let cacheDir = tempDir.appendingPathComponent("cache", isDirectory: true)
            let stateDir = tempDir.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            let corruptCacheFile = cacheDir.appendingPathComponent("dir.sqlite3")
            let guardsFile = stateDir.appendingPathComponent("guards.json")
            try Data("garbage".utf8).write(to: corruptCacheFile)
            try Data("{\"guards\":[\"pinned\"]}".utf8).write(to: guardsFile)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let (manager, mock, _) = makeDiagnosticsHarness(tempDir: tempDir) { attempt, path, state in
                if attempt == 1 {
                    state.set(
                        running: false,
                        progress: 0,
                        summary: "Error [CacheCorrupted]: sqlite database disk image is malformed",
                        socksReachable: false
                    )
                    return 0
                }
                let root = URL(fileURLWithPath: path, isDirectory: true)
                let cacheWiped = !FileManager.default.fileExists(atPath: root.appendingPathComponent("cache/dir.sqlite3").path)
                let guardsPreserved = FileManager.default.fileExists(atPath: root.appendingPathComponent("state/guards.json").path)
                if cacheWiped && guardsPreserved {
                    state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
                } else {
                    state.set(running: false, progress: 0, summary: "Error [CacheCorrupted]: still present or guards lost", socksReachable: false)
                }
                return 0
            }

            if triggerForegroundRestart {
                manager.ensureRunningOnForeground(forceRestart: true)
            } else {
                manager.startIfNeeded()
            }

            let becameReady = await waitForCondition { manager.isReady }

            #expect(becameReady)
            #expect(!manager.bootstrapDidStall)
            #expect(manager.bootstrapSummary == "Ready")
            #expect(mock.snapshot().startCalls == 2)
            #expect(!FileManager.default.fileExists(atPath: corruptCacheFile.path))
            #expect(FileManager.default.fileExists(atPath: guardsFile.path))
        }
    }

    @Test("Persistent storage error stops after a single auto-recovery attempt")
    @MainActor
    func persistentStorageErrorDoesNotLoopEndlessly() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-corrupt-bounded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (manager, mock, _) = makeDiagnosticsHarness(tempDir: tempDir) { _, _, state in
            state.set(
                running: false,
                progress: 0,
                summary: "Error [PersistentStateCorrupted]: persistent disk fault",
                socksReachable: false
            )
            return 0
        }
        manager.startIfNeeded()

        let settledStalled = await waitForCondition {
            manager.bootstrapDidStall && !manager.isStarting && !manager.isReadyOrStarting
        }

        #expect(settledStalled)
        #expect(!manager.isReady)
        #expect(mock.snapshot().startCalls == 2)
        #expect(manager.bootstrapSummary.contains("[PersistentStateCorrupted]"))
    }

    @Test("Manual retryBootstrap recovers cleanly after a stall or arti_start failure")
    @MainActor
    func retryBootstrapRecoversAfterStartFailure() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-manual-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (manager, mock, _) = makeDiagnosticsHarness(tempDir: tempDir) { attempt, _, state in
            if attempt == 1 {
                state.set(running: false, progress: 0, summary: "", socksReachable: false)
                return -3
            }
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }
        manager.startIfNeeded()

        let initiallyStalled = await waitForCondition {
            manager.bootstrapDidStall && !manager.isStarting
        }
        #expect(initiallyStalled)
        #expect(manager.bootstrapSummary == "Error [StartFailed]: rc=-3")

        manager.retryBootstrap()

        let recovered = await waitForCondition {
            manager.isReady
        }
        #expect(recovered)
        #expect(!manager.bootstrapDidStall)
        #expect(mock.snapshot().startCalls == 2)
    }

    @Test("LocalResourceAlreadyInUse is not misclassified as corrupt-disk storage error")
    func localResourceAlreadyInUseIsNotRecoverableStorageError() {
        #expect(TorManager.storageRemediation(for: "Error [LocalResourceAlreadyInUse]: state lock held") == nil)
    }

    @Test("Foreground restart clears readiness and rebuilds URLSession before posting TorWillRestart")
    @MainActor
    func restartClearsReadinessBeforePostingTorWillRestart() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-restart-order-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let center = NotificationCenter()
        let urlSession = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        urlSession.setProxyMode(useTor: true)
        let initialSession = urlSession.session(for: .nostr)
        let initialEpoch = urlSession.currentEpochNonce

        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000,
            rebuildURLSession: {
                mock.recordEvent("rebuild")
                urlSession.rebuild()
            }
        )

        let manager = TorManager(runtime: runtime, notificationCenter: center)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()

        let becameReady = await waitForCondition {
            manager.isReady
        }
        #expect(becameReady)

        struct RestartObservation: Sendable {
            var sawNotification = false
            var ready: Bool?
            var starting: Bool?
            var epoch: String?
        }
        let observation = OSAllocatedUnfairLock(initialState: RestartObservation())
        let token = center.addObserver(
            forName: .TorWillRestart,
            object: nil,
            queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                let snapshot = RestartObservation(
                    sawNotification: true,
                    ready: manager.isReady,
                    starting: manager.isStarting,
                    epoch: urlSession.currentEpochNonce
                )
                observation.withLock { $0 = snapshot }
            }
        }
        defer { center.removeObserver(token) }

        manager.ensureRunningOnForeground(forceRestart: true)

        let observedRestart = await waitForCondition {
            observation.withLock { $0.sawNotification }
                && manager.isReady
                && mock.snapshot().startCalls == 2
        }
        #expect(observedRestart)
        let captured = observation.withLock { $0 }
        #expect(captured.ready == false)
        #expect(captured.starting == true)
        #expect(captured.epoch != nil)
        #expect(captured.epoch != initialEpoch)
        #expect(urlSession.session(for: .nostr) !== initialSession)

        // Panic wipe must also invalidate TorURLSession and rotate epoch before stopping Arti.
        _ = mock.takeEvents()
        let epochBeforeWipe = urlSession.currentEpochNonce
        let sessionBeforeWipe = urlSession.session(for: .blossom)
        manager.wipeStateDirectoryForPanic()
        #expect(mock.takeEvents() == ["rebuild", "stop"])
        #expect(urlSession.currentEpochNonce != epochBeforeWipe)
        #expect(urlSession.session(for: .blossom) !== sessionBeforeWipe)
        #expect(mock.snapshot().stopCalls >= 2)
    }

    @Test("shutdownCompletely rebuilds TorURLSession even when Arti has not started")
    @MainActor
    func shutdownCompletelyRebuildsURLSession() {
        let urlSession = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        urlSession.setProxyMode(useTor: true)
        let initialEpoch = urlSession.currentEpochNonce
        let initialSession = urlSession.session(for: .directory)

        let runtime = ArtiRuntime(
            start: { _, _ in 0 },
            stop: { -1 },
            isRunning: { 0 },
            bootstrapProgress: { 0 },
            bootstrapSummary: { "" },
            probeSocks: { _ in false },
            dataDirectoryURL: { nil },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000,
            rebuildURLSession: { urlSession.rebuild() }
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.shutdownCompletely()

        #expect(urlSession.currentEpochNonce != initialEpoch)
        #expect(urlSession.session(for: .directory) !== initialSession)
    }

    @Test("Backgrounded restart before MainActor hop never flips isStarting or emits TorWillRestart")
    @MainActor
    func backgroundedRestartBeforeMainActorHopIsSuppressed() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-bg-restart-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let center = NotificationCenter()
        let urlSession = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        urlSession.setProxyMode(useTor: true)
        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000,
            rebuildURLSession: { urlSession.rebuild() }
        )

        let manager = TorManager(runtime: runtime, notificationCenter: center)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        #expect(await waitForCondition { manager.isReady })

        let epochBeforeRestart = urlSession.currentEpochNonce
        let restartNotifications = OSAllocatedUnfairLock(initialState: 0)
        let token = center.addObserver(forName: .TorWillRestart, object: nil, queue: nil) { _ in
            restartNotifications.withLock { $0 += 1 }
        }
        defer { center.removeObserver(token) }

        // Background before the detached restartArti task hops back to MainActor.
        manager.ensureRunningOnForeground(forceRestart: true)
        let pendingRestart = manager.activeRestartTask
        manager.goDormantOnBackground()
        manager.setAppForeground(false)

        await pendingRestart?.value
        #expect(restartNotifications.withLock { $0 } == 0)
        #expect(!manager.isStarting)
        #expect(!manager.isReadyOrStarting)
        #expect(urlSession.currentEpochNonce == epochBeforeRestart)
        #expect(mock.snapshot().stopCalls == 0)

        // Returning to foreground must not be wedged by the suppressed restart.
        manager.setAppForeground(true)
        manager.ensureRunningOnForeground(forceRestart: true)
        #expect(await waitForCondition { manager.isReady && mock.snapshot().startCalls == 2 })
        #expect(restartNotifications.withLock { $0 } == 1)
    }

    @Test("wipeStateDirectoryForPanic still invokes stop and removes state after early Arti exit")
    @MainActor
    func wipeStateDirectoryForPanicInvokesStopEvenWhenNotRunning() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-panic-after-exit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let marker = tempDir.appendingPathComponent("state.lock")
        try Data("lock".utf8).write(to: marker)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let urlSession = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        urlSession.setProxyMode(useTor: true)
        let initialEpoch = urlSession.currentEpochNonce
        let mock = MockArtiRuntimeState()

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in false },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000,
            rebuildURLSession: { urlSession.rebuild() }
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.wipeStateDirectoryForPanic()

        #expect(mock.snapshot().stopCalls == 1)
        #expect(urlSession.currentEpochNonce != initialEpoch)
        #expect(!FileManager.default.fileExists(atPath: tempDir.path))
    }

    @Test("Direct wipeStateDirectoryForPanic while running does not leave deferred wipe armed for later shutdowns")
    @MainActor
    func wipeStateDirectoryForPanicDoesNotLeaveDeferredWipeArmed() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-panic-clear-flag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }
        // Return `1` once after the first `stop()` so `wipeStateDirectoryForPanic()`
        // exercises its poll loop and must clear `wipeDataDirectoryOnShutdown = false`.
        let pendingStopPolls = OSAllocatedUnfairLock(initialState: 0)

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: {
                let rc = mock.recordStop()
                if mock.snapshot().stopCalls == 1 {
                    pendingStopPolls.withLock { $0 = 1 }
                }
                return rc
            },
            isRunning: {
                let shouldReportRunning = pendingStopPolls.withLock { count -> Bool in
                    if count > 0 {
                        count -= 1
                        return true
                    }
                    return false
                }
                if shouldReportRunning {
                    return 1
                }
                return mock.snapshot().running ? 1 : 0
            },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        #expect(await waitForCondition { manager.isReady })

        // Panic wipe while Arti is running and no async shutdown is in flight.
        manager.wipeStateDirectoryForPanic()
        #expect(!FileManager.default.fileExists(atPath: tempDir.path))

        // Verify `wipeStateDirectoryForPanic()` cleared `wipeDataDirectoryOnShutdown`
        // itself before returning (exercising the `!wasActive` shutdown path directly
        // before `startIfNeeded()` clears it for fresh starts).
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let freshMarker = tempDir.appendingPathComponent("fresh-state.marker")
        try Data("fresh".utf8).write(to: freshMarker)

        manager.shutdownCompletely()
        #expect(FileManager.default.fileExists(atPath: freshMarker.path))

        manager.startIfNeeded()
        #expect(await waitForCondition { manager.isReady && mock.snapshot().startCalls == 2 })

        manager.shutdownCompletely()
        manager.startIfNeeded()
        #expect(await waitForCondition { mock.snapshot().startCalls == 3 && manager.isReady })

        #expect(FileManager.default.fileExists(atPath: freshMarker.path))
    }

    @Test("Clearing foreground without generation bump before MainActor hop resets restarting flag")
    @MainActor
    func setAppForegroundFalseBeforeMainActorHopClearsRestartingFlag() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-fg-false-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let center = NotificationCenter()
        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: center)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        #expect(await waitForCondition { manager.isReady })

        // Drop foreground WITHOUT calling goDormantOnBackground() (so bootstrapGeneration
        // stays equal to expectedGeneration when restartArti's MainActor.run runs).
        manager.ensureRunningOnForeground(forceRestart: true)
        let pendingRestart = manager.activeRestartTask
        manager.setAppForeground(false)

        await pendingRestart?.value
        #expect(!manager.restarting)
        #expect(mock.snapshot().stopCalls == 0)

        // Because restarting was cleared on the same-generation early exit, a later
        // foreground forceRestart must proceed instead of staying wedged.
        manager.setAppForeground(true)
        manager.ensureRunningOnForeground(forceRestart: true)
        #expect(await waitForCondition { manager.isReady && mock.snapshot().startCalls == 2 })
    }

    @Test("Foreground restart and retryBootstrap defer cleanly during in-flight shutdown")
    @MainActor
    func foregroundAndRetryBootstrapDeferCleanlyDuringInFlightShutdown() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-defer-shutdown-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let center = NotificationCenter()
        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }
        let stopGate = AsyncGate()

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: {
                stopGate.pauseOnBackgroundThread()
                return mock.recordStop()
            },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let restartNotifications = OSAllocatedUnfairLock(initialState: 0)
        let token = center.addObserver(forName: .TorWillRestart, object: nil, queue: nil) { _ in
            restartNotifications.withLock { $0 += 1 }
        }
        defer { center.removeObserver(token) }

        let manager = TorManager(runtime: runtime, notificationCenter: center)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        #expect(await waitForCondition { manager.isReady && mock.snapshot().startCalls == 1 })

        let staleMarker = tempDir.appendingPathComponent("stale-before-clear.marker")
        try Data("stale".utf8).write(to: staleMarker)

        manager.shutdownCompletely()
        await stopGate.waitUntilEntered()

        // Both recovery entry points must defer behind the active shutdown rather
        // than launching a racing restartArti() or emitting a spurious TorWillRestart.
        manager.ensureRunningOnForeground(forceRestart: true)
        manager.retryBootstrap(clearState: true)
        #expect(!manager.restarting)
        #expect(!manager.isStarting)
        #expect(restartNotifications.withLock { $0 } == 0)
        #expect(mock.snapshot().startCalls == 1)

        stopGate.release()
        #expect(await waitForCondition { manager.isReady && mock.snapshot().startCalls == 2 })
        #expect(restartNotifications.withLock { $0 } == 0)
        #expect(!FileManager.default.fileExists(atPath: staleMarker.path))
    }

    @Test("Direct wipeStateDirectoryForPanic supersedes start between isStillCurrent and createDirectory")
    @MainActor
    func directPanicWipeSupersedesStartBeforeCreateDirectory() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-panic-prestart-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.removeItem(atPath: tempDir.path)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        let preStartGate = AsyncGate()
        let didPause = OSAllocatedUnfairLock(initialState: false)

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: {
                let shouldPause = didPause.withLock { alreadyPaused -> Bool in
                    if alreadyPaused { return false }
                    alreadyPaused = true
                    return true
                }
                if shouldPause {
                    preStartGate.pauseOnBackgroundThread()
                }
                return mock.snapshot().running ? 1 : 0
            },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in false },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        let startTask = manager.activeStartTask

        await preStartGate.waitUntilEntered()
        manager.wipeStateDirectoryForPanic()
        preStartGate.release()
        await startTask?.value

        #expect(mock.snapshot().startCalls == 0)
        #expect(!mock.snapshot().running)
        #expect(!manager.isReadyOrStarting)
        #expect(!FileManager.default.fileExists(atPath: tempDir.path))
    }

    @Test("Direct wipeStateDirectoryForPanic is mutually exclusive with in-flight runtime.start")
    @MainActor
    func directPanicWipeSupersedesStartDuringRuntimeStart() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-panic-instart-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        let startGate = AsyncGate()
        mock.onStart = { _, _, state in
            startGate.pauseOnBackgroundThread()
            let marker = tempDir.appendingPathComponent("state.lock")
            try? Data("lock".utf8).write(to: marker)
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in false },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        let startTask = manager.activeStartTask

        await startGate.waitUntilEntered()
        // Release the in-flight `runtime.start` from a background thread while
        // `wipeStateDirectoryForPanic()` waits on the atomic panic/start
        // transaction lock.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) {
            startGate.release()
        }
        let wiped = manager.wipeStateDirectoryForPanic()

        // Immediately upon `wipeStateDirectoryForPanic()` returning (before
        // awaiting `startTask`), the in-flight start has finished, been stopped,
        // and its directory has been deleted synchronously.
        #expect(wiped)
        #expect(mock.snapshot().startCalls == 1)
        #expect(mock.snapshot().stopCalls >= 1)
        #expect(!mock.snapshot().running)
        #expect(!manager.isReadyOrStarting)
        #expect(!FileManager.default.fileExists(atPath: tempDir.path))

        await startTask?.value
        #expect(mock.snapshot().startCalls == 1)
        #expect(!mock.snapshot().running)
        #expect(!FileManager.default.fileExists(atPath: tempDir.path))
    }

    @Test("Superseded start does not remove the state directory while a panic wipe removes it")
    @MainActor
    func supersededStartDirectoryRemovalWaitsForPanicTransaction() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-panic-supersede-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        let startGate = AsyncGate()
        let executorStopGate = AsyncGate()
        let checkInsidePanicTransaction = OSAllocatedUnfairLock(initialState: false)
        let removedInsidePanicTransaction = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        mock.onStart = { _, _, state in
            startGate.pauseOnBackgroundThread()
            try? Data("lock".utf8).write(to: tempDir.appendingPathComponent("state.lock"))
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: {
                let result = mock.recordStop()
                // Only the lifecycle executor stops Arti off the main thread:
                // here, the superseded start. Hold it before its own removal.
                if !Thread.isMainThread {
                    executorStopGate.pauseOnBackgroundThread()
                }
                return result
            },
            isRunning: {
                let shouldCheck = Thread.isMainThread && checkInsidePanicTransaction.withLock { armed in
                    defer { armed = false }
                    return armed
                }
                if shouldCheck {
                    // The panic wipe polls here inside its transaction, before
                    // it removes the directory. Let the superseded start go on,
                    // then check that its removal does not run now.
                    executorStopGate.release()
                    let deadline = Date().addingTimeInterval(TestConstants.negativeWaitWindow)
                    var removed = false
                    while Date() < deadline {
                        if !FileManager.default.fileExists(atPath: tempDir.path) {
                            removed = true
                            break
                        }
                        usleep(5_000)
                    }
                    removedInsidePanicTransaction.withLock { [removed] result in result = removed }
                }
                return mock.snapshot().running ? 1 : 0
            },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in false },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        let startTask = manager.activeStartTask

        // Supersede the in-flight start without a panic, so its start
        // transaction finishes and it reaches its own stop.
        await startGate.waitUntilEntered()
        manager.goDormantOnBackground()
        startGate.release()
        await executorStopGate.waitUntilEntered()
        #expect(FileManager.default.fileExists(atPath: tempDir.path))

        checkInsidePanicTransaction.withLock { $0 = true }
        let wiped = manager.wipeStateDirectoryForPanic()

        #expect(wiped)
        #expect(removedInsidePanicTransaction.withLock { $0 } == false)
        #expect(!FileManager.default.fileExists(atPath: tempDir.path))

        await startTask?.value
        #expect(mock.snapshot().startCalls == 1)
        #expect(!mock.snapshot().running)
        #expect(!FileManager.default.fileExists(atPath: tempDir.path))
    }

    @Test("Superseded start without a panic wipe keeps the state directory")
    @MainActor
    func supersededStartWithoutPanicKeepsStateDirectory() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-supersede-keep-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        let startGate = AsyncGate()
        let marker = tempDir.appendingPathComponent("state.lock")
        mock.onStart = { _, _, state in
            startGate.pauseOnBackgroundThread()
            try? Data("lock".utf8).write(to: marker)
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in false },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        let startTask = manager.activeStartTask

        await startGate.waitUntilEntered()
        manager.goDormantOnBackground()
        startGate.release()
        await startTask?.value

        // Dormancy supersedes the start, so it stops Arti. Only a panic wipe
        // removes the guard and consensus state.
        #expect(mock.snapshot().startCalls == 1)
        #expect(mock.snapshot().stopCalls == 1)
        #expect(!mock.snapshot().running)
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("startIfNeeded while restart pending with didStart false never wedges restarting")
    @MainActor
    func startIfNeededWhileRestartPendingWithDidStartFalseDoesNotWedgeRestarting() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-restart-startifneeded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)

        // Simulate AppRuntime calling ensureRunningOnForeground() followed immediately
        // by awaitReady() -> startIfNeeded() while didStart == false.
        manager.ensureRunningOnForeground(forceRestart: true)
        let pendingRestart = manager.activeRestartTask
        manager.startIfNeeded()

        await pendingRestart?.value
        #expect(await waitForCondition { manager.isReady && mock.snapshot().startCalls == 1 })
        #expect(!manager.restarting)
        #expect(!manager.isStarting)

        // Subsequent restarts must still execute (restarting must not remain wedged).
        manager.ensureRunningOnForeground(forceRestart: true)
        #expect(await waitForCondition { manager.isReady && mock.snapshot().startCalls == 2 })
        #expect(!manager.restarting)
    }

    @Test("Superseded clearState restart does not delete newer generation data directory")
    @MainActor
    func supersededClearStateRestartDoesNotDeleteNewGenerationDirectory() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-superseded-clear-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let preservedMarker = tempDir.appendingPathComponent("preserved.marker")
        let newGenMarker = tempDir.appendingPathComponent("new-generation.marker")
        let mock = MockArtiRuntimeState()
        mock.onStart = { startCall, _, state in
            if startCall == 2 {
                try? Data("new-gen".utf8).write(to: newGenMarker)
            }
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }
        let stopGate = AsyncGate()

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: {
                let rc = mock.recordStop()
                if mock.snapshot().stopCalls == 1 {
                    stopGate.pauseOnBackgroundThread()
                }
                return rc
            },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        #expect(await waitForCondition { manager.isReady && mock.snapshot().startCalls == 1 })

        // Start a state-wiping restart and hold it inside executor.stop().
        manager.retryBootstrap(clearState: true)
        let firstRestart = manager.activeRestartTask
        await stopGate.waitUntilEntered()

        // Supersede generation before executor.stop() finishes and wipe check runs,
        // and place a marker that only survives if superseded stop() skips deletion.
        manager.goDormantOnBackground()
        manager.setAppForeground(true)
        manager.ensureRunningOnForeground(forceRestart: true)
        let secondRestart = manager.activeRestartTask
        try Data("keep".utf8).write(to: preservedMarker)

        stopGate.release()
        await firstRestart?.value
        await secondRestart?.value

        #expect(await waitForCondition { manager.isReady && mock.snapshot().startCalls == 2 })
        #expect(FileManager.default.fileExists(atPath: preservedMarker.path))
        #expect(FileManager.default.fileExists(atPath: newGenMarker.path))
        #expect(!manager.restarting)
    }

    @Test("Cold and dormant foreground wakes start Arti once across ensureRunningOnForeground and awaitReady")
    @MainActor
    func coldAndDormantWakeStartsArtiOnce() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-cold-wake-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let center = NotificationCenter()
        let restartNotifications = OSAllocatedUnfairLock(initialState: 0)
        let token = center.addObserver(forName: .TorWillRestart, object: nil, queue: nil) { _ in
            restartNotifications.withLock { $0 += 1 }
        }
        defer { center.removeObserver(token) }

        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            state.set(running: true, progress: 50, summary: "Bootstrapping", socksReachable: false)
            Task.detached {
                try? await Task.sleep(nanoseconds: 40_000_000)
                state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            }
            return 0
        }

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: TestConstants.settleTimeout,
            socksProbeTimeout: TestConstants.settleTimeout,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: center)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(false)

        // Cold foreground wake (`!didStart && !isDormant`) starts directly via
        // `startIfNeeded()` without stopping Arti or emitting `.TorWillRestart`,
        // and `awaitReady()` joins the in-flight bootstrap.
        manager.setAppForeground(true)
        manager.ensureRunningOnForeground()
        #expect(manager.isStarting)
        #expect(!manager.restarting)
        let coldReady = await manager.awaitReady(timeout: TestConstants.settleTimeout)
        #expect(coldReady)
        #expect(mock.snapshot().startCalls == 1)
        #expect(mock.snapshot().stopCalls == 0)
        #expect(restartNotifications.withLock { $0 } == 0)

        // Return to dormancy and wake again: performs a full restart once.
        manager.setAppForeground(false)
        manager.goDormantOnBackground()
        #expect(!manager.isReady)

        manager.setAppForeground(true)
        manager.ensureRunningOnForeground()
        #expect(manager.restarting)
        let warmReady = await manager.awaitReady(timeout: TestConstants.settleTimeout)
        #expect(warmReady)
        #expect(mock.snapshot().stopCalls == 1)
        #expect(mock.snapshot().startCalls == 2)
        #expect(restartNotifications.withLock { $0 } == 1)
    }

    @Test("ensureRunningOnForeground runs stop/restart recovery after a failed start while runtime is still reaping")
    @MainActor
    func foregroundRecoveryRestartsAfterFailedStartWithReapingRuntime() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-reaping-recovery-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        mock.onStart = { attempt, _, state in
            if attempt == 1 {
                // Simulate a failed start while a prior Tokio runtime is still reaping.
                state.set(running: true, progress: 0, summary: "Reaping", socksReachable: false)
                return -1
            }
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: TestConstants.settleTimeout,
            socksProbeTimeout: TestConstants.settleTimeout,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()

        #expect(await waitForCondition {
            !manager.isStarting && manager.bootstrapDidStall && mock.snapshot().startCalls == 1
        })
        #expect(mock.snapshot().running)
        #expect(!manager.isReady)

        // Foreground recovery must not take the cold-start shortcut (`didStart == false`)
        // because Arti previously attempted to start and `runtime.isRunning()` is still 1.
        manager.ensureRunningOnForeground()
        #expect(manager.restarting)
        #expect(await waitForCondition {
            manager.isReady && mock.snapshot().stopCalls == 1 && mock.snapshot().startCalls == 2
        })
    }

    @Test("awaitReady rejects waiter registration when dormancy drains between start and registration")
    @MainActor
    func awaitReadyRejectsWaiterRegisteredAfterDormancyDrain() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-waiter-epoch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let center = NotificationCenter()
        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            state.set(running: true, progress: 40, summary: "Bootstrapping", socksReachable: false)
            return 0
        }

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: TestConstants.settleTimeout,
            socksProbeTimeout: TestConstants.settleTimeout,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: center)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)

        let token = center.addObserver(forName: .TorWillStart, object: nil, queue: nil) { _ in
            Task(priority: .userInitiated) { @MainActor in
                manager.setAppForeground(false)
                manager.goDormantOnBackground()
            }
        }
        defer { center.removeObserver(token) }

        let waiter = Task.detached(priority: .utility) {
            await manager.awaitReady(timeout: TestConstants.unlosableInterval)
        }

        #expect(await waiter.value == false)
        #expect(manager.readyWaiterCount == 0)
        #expect(!manager.isReady)
    }

    @Test("awaitReady returns true when Tor recovers and becomes ready after a dormancy epoch bump before registration")
    @MainActor
    func awaitReadyReturnsTrueWhenReadyAfterEpochBumpBeforeRegistration() async {
        final class AsyncPause: @unchecked Sendable {
            private let lock = NSLock()
            private var entered = false
            private var released = false
            private var enterCont: CheckedContinuation<Void, Never>?
            private var releaseCont: CheckedContinuation<Void, Never>?

            func pause() async {
                await withCheckedContinuation { cont in
                    lock.lock()
                    entered = true
                    let notifyEnter = enterCont
                    enterCont = nil
                    if released {
                        lock.unlock()
                        notifyEnter?.resume()
                        cont.resume()
                    } else {
                        releaseCont = cont
                        lock.unlock()
                        notifyEnter?.resume()
                    }
                }
            }

            func waitUntilEntered() async {
                await withCheckedContinuation { cont in
                    lock.lock()
                    if entered {
                        lock.unlock()
                        cont.resume()
                    } else {
                        enterCont = cont
                        lock.unlock()
                    }
                }
            }

            func release() {
                lock.lock()
                released = true
                let cont = releaseCont
                releaseCont = nil
                lock.unlock()
                cont?.resume()
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-waiter-ready-after-epoch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        mock.onStart = { attempt, _, state in
            if attempt == 1 {
                state.set(running: true, progress: 40, summary: "Bootstrapping", socksReachable: false)
            } else {
                state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            }
            return 0
        }
        let pause = AsyncPause()

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: TestConstants.settleTimeout,
            socksProbeTimeout: TestConstants.settleTimeout,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000,
            beforeRegisterReadyWaiter: { await pause.pause() }
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        #expect(await waitForCondition { mock.snapshot().startCalls == 1 && !manager.isReady })

        let waiter = Task {
            await manager.awaitReady(timeout: TestConstants.unlosableInterval)
        }
        await pause.waitUntilEntered()

        // Dormancy bumps readyWaiterEpoch while awaitReady is suspended between
        // sampling the epoch and its nested MainActor registration hop.
        manager.setAppForeground(false)
        manager.goDormantOnBackground()
        #expect(!manager.isReady)

        // Tor restarts and becomes ready before the nested registration hop runs.
        manager.setAppForeground(true)
        manager.ensureRunningOnForeground()
        #expect(await waitForCondition { manager.isReady && mock.snapshot().startCalls == 2 })

        pause.release()
        #expect(await waiter.value == true)
        #expect(manager.readyWaiterCount == 0)
    }

    @Test("goDormantOnBackground and shutdownCompletely immediately unblock awaiting callers with false")
    @MainActor
    func dormancyAndShutdownDrainReadyWaiters() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-waiter-drain-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            // Remain running at 40% so awaitReady stays parked until drained.
            state.set(running: true, progress: 40, summary: "Bootstrapping", socksReachable: false)
            return 0
        }

        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: TestConstants.settleTimeout,
            socksProbeTimeout: TestConstants.settleTimeout,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        // The start runs in a detached task. On a busy runner, going dormant
        // can supersede it before it reaches Arti, and then only the restart
        // below starts Arti. Let the first start land so the count reaches 2.
        #expect(await waitForCondition { mock.snapshot().startCalls == 1 })

        @MainActor
        func expectImmediateWaiterDrain(
            on target: TorManager,
            trigger: @MainActor () -> Void
        ) async {
            let waiter = Task { @MainActor in
                await target.awaitReady(timeout: TestConstants.settleTimeout)
            }
            #expect(await waitForCondition { target.readyWaiterCount == 1 })
            trigger()
            #expect(target.readyWaiterCount == 0)
            #expect(await waiter.value == false)
        }

        await expectImmediateWaiterDrain(on: manager) {
            manager.setAppForeground(false)
            manager.goDormantOnBackground()
        }

        // Active shutdown drains parked waiters immediately.
        manager.setAppForeground(true)
        manager.ensureRunningOnForeground()
        #expect(await waitForCondition { mock.snapshot().startCalls == 2 })

        await expectImmediateWaiterDrain(on: manager) {
            manager.setAppForeground(false)
            manager.shutdownCompletely()
        }
        #expect(await waitForCondition { mock.snapshot().stopCalls == 2 })

        // Inactive shutdown (`!wasActive`) also drains parked waiters immediately.
        let idleManager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        idleManager.setAppForeground(false)
        await expectImmediateWaiterDrain(on: idleManager) {
            idleManager.shutdownCompletely()
        }
    }

    @Test("Interface change immediately restarts ready Arti even within the 15s startup grace window")
    @MainActor
    func interfaceChangeDuringStartupGraceRestartsReadyArtiImmediately() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-iface-grace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }
        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 5_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        #expect(await waitForCondition { manager.isReady && mock.snapshot().startCalls == 1 })

        // Switch interface (e.g. Cellular -> Airplane Mode + Wi-Fi) well within 15s of startup.
        manager.handleNetworkPathChange(interfaceChanged: true)

        #expect(await waitForCondition {
            mock.snapshot().stopCalls == 1 && mock.snapshot().startCalls == 2 && manager.isReady
        })
    }

    @Test("Restart waits for lingering runtime reaping instead of misclassifying as alreadyRunning")
    @MainActor
    func restartWaitsForLingeringReaperBeforeCallingArtiStart() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-reaper-wait-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        final class ReapingRuntimeBox: @unchecked Sendable {
            private let lock = NSLock()
            var running = false
            var reapingPollsRemaining = 0
            var progress: Int32 = 0
            var startCalls = 0
            var stopCalls = 0

            func start() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                startCalls += 1
                running = true
                progress = 100
                return 0
            }

            func stop() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                stopCalls += 1
                running = false
                progress = 0
                // Simulate a runtime that needs more than the original 40 stop
                // polls but exits within the combined restart reaping budget.
                reapingPollsRemaining = 45
                return 0
            }

            func isRunning() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                if running { return 1 }
                if reapingPollsRemaining > 0 {
                    reapingPollsRemaining -= 1
                    return 1
                }
                return 0
            }

            func snapshot() -> (running: Bool, progress: Int32, startCalls: Int, stopCalls: Int) {
                lock.lock()
                defer { lock.unlock() }
                return (running, progress, startCalls, stopCalls)
            }
        }

        let box = ReapingRuntimeBox()
        let runtime = ArtiRuntime(
            start: { _, _ in box.start() },
            stop: { box.stop() },
            isRunning: { box.isRunning() },
            bootstrapProgress: { box.snapshot().progress },
            bootstrapSummary: { box.snapshot().progress >= 100 ? "Ready" : "Starting..." },
            probeSocks: { _ in box.snapshot().running && box.snapshot().progress >= 100 },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 5_000_000,
            stopPollIntervalNanoseconds: 2_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        #expect(await waitForCondition { manager.isReady && box.snapshot().startCalls == 1 })

        manager.goDormantOnBackground()
        manager.setAppForeground(true)
        manager.ensureRunningOnForeground()

        #expect(await waitForCondition {
            box.snapshot().stopCalls == 1 && box.snapshot().startCalls == 2 && manager.isReady
        })
        #expect(!manager.bootstrapDidStall)
    }

    @Test("shutdownCompletely posts TorDidStop when active and stays silent when already idle")
    @MainActor
    func shutdownCompletelyPostsTorDidStopOnlyWhenActive() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-did-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            state.set(running: true, progress: 25, summary: "Starting", socksReachable: false)
            return 0
        }
        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 5_000_000,
            stopPollIntervalNanoseconds: 2_000_000
        )

        let center = NotificationCenter()
        let stopCount = OSAllocatedUnfairLock(initialState: 0)
        let token = center.addObserver(forName: .TorDidStop, object: nil, queue: nil) { _ in
            stopCount.withLock { $0 += 1 }
        }
        defer { center.removeObserver(token) }

        let manager = TorManager(runtime: runtime, notificationCenter: center)

        // Idle shutdown does not emit `.TorDidStop`.
        manager.shutdownCompletely()
        #expect(stopCount.withLock { $0 } == 0)

        // Active bootstrap shut down by reachability loss emits `.TorDidStop` synchronously.
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        #expect(await waitForCondition { mock.snapshot().startCalls == 1 })

        manager.shutdownCompletely()
        #expect(stopCount.withLock { $0 } == 1)
        #expect(await waitForCondition { mock.snapshot().stopCalls == 1 })
    }

    @Test("wipeStateDirectoryForPanic fails closed when reaper outlasts poll and re-wipes before fresh start")
    @MainActor
    func wipeStateDirectoryForPanicFailsClosedAndRewipesWhenReaperOutlastsPoll() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-panic-reaper-outlast-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        final class SlowReapPanicBox: @unchecked Sendable {
            private let lock = NSLock()
            let dir: URL
            var running = false
            var reaping = false
            var progress: Int32 = 0
            var startCalls = 0
            var stopCalls = 0
            var prePanicResiduePresentAtSecondStart = false

            init(dir: URL) { self.dir = dir }

            func start() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                if running || reaping { return -1 }
                startCalls += 1
                if startCalls == 1 {
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try? Data("pre-panic-guard".utf8).write(to: dir.appendingPathComponent("guards.json"))
                } else {
                    prePanicResiduePresentAtSecondStart = FileManager.default.fileExists(
                        atPath: dir.appendingPathComponent("late-reaper-flush.sqlite").path
                    )
                }
                running = true
                progress = 100
                return 0
            }

            func stop() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                stopCalls += 1
                if running {
                    running = false
                    reaping = true
                    progress = 0
                    return 1
                }
                return reaping ? 1 : -1
            }

            func finishReaperAfterLateFlush() {
                lock.lock()
                defer { lock.unlock() }
                // Simulate an un-aborted blocking job recreating a file right
                // before the background reaper exits.
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? Data("late-pre-panic-write".utf8).write(
                    to: dir.appendingPathComponent("late-reaper-flush.sqlite")
                )
                reaping = false
            }

            func isRunning() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                if running { return 1 }
                if reaping { return 1 } // Matches pinned binary (1 while IS_REAPING)
                return 0
            }

            func snapshot() -> (running: Bool, reaping: Bool, progress: Int32, startCalls: Int, stopCalls: Int, residueAtSecondStart: Bool) {
                lock.lock()
                defer { lock.unlock() }
                return (running, reaping, progress, startCalls, stopCalls, prePanicResiduePresentAtSecondStart)
            }
        }

        let box = SlowReapPanicBox(dir: tempDir)
        let runtime = ArtiRuntime(
            start: { _, _ in box.start() },
            stop: { box.stop() },
            isRunning: { box.isRunning() },
            bootstrapProgress: { box.snapshot().progress },
            bootstrapSummary: { box.snapshot().progress >= 100 ? "Ready" : "" },
            probeSocks: { _ in box.snapshot().running && box.snapshot().progress >= 100 },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 5.0,
            socksProbeTimeout: 5.0,
            pollIntervalNanoseconds: 5_000_000,
            stopPollIntervalNanoseconds: 2_000_000,
            panicStopPollMicroseconds: 50
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        #expect(await waitForCondition { manager.isReady && box.snapshot().startCalls == 1 })

        // Reaper outlasts `wipeStateDirectoryForPanic()`'s bounded poll: must return
        // `false` so durable panic-recovery markers stay pending.
        let wiped = manager.wipeStateDirectoryForPanic()
        #expect(!wiped)

        // Post-panic restart (e.g. #2197 temporary Tor hold) arrives while reaper is
        // still unwinding: must NOT misclassify `isRunning() == 1` as `.alreadyRunning`
        // and must NOT lose the deferred panic wipe before the fresh run starts.
        Task.detached {
            try? await Task.sleep(nanoseconds: 25_000_000)
            box.finishReaperAfterLateFlush()
        }
        manager.startIfNeeded()

        #expect(await waitForCondition {
            box.snapshot().startCalls == 2 && manager.isReady
        })
        #expect(!box.snapshot().residueAtSecondStart)
        #expect(!FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("late-reaper-flush.sqlite").path))
    }

    @Test("Failed restart drains awaitReady waiters immediately and preserves reaper wait for subsequent start")
    @MainActor
    func failedStartDrainsReadyWaitersImmediatelyAndPreservesReaperWaitOnRetry() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-failed-start-reaper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        final class LongReapBox: @unchecked Sendable {
            private let lock = NSLock()
            var running = false
            var reaping = false
            var progress: Int32 = 0
            var startCalls = 0

            func start() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                startCalls += 1
                if reaping { return -1 }
                running = true
                progress = 100
                return 0
            }

            func stop() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                running = false
                reaping = true
                progress = 0
                return 1
            }

            func clearReap() {
                lock.lock()
                defer { lock.unlock() }
                reaping = false
            }

            func isRunning() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                return (running || reaping) ? 1 : 0
            }

            func snapshot() -> (running: Bool, progress: Int32, startCalls: Int) {
                lock.lock()
                defer { lock.unlock() }
                return (running, progress, startCalls)
            }
        }

        let box = LongReapBox()
        let runtime = ArtiRuntime(
            start: { _, _ in box.start() },
            stop: { box.stop() },
            isRunning: { box.isRunning() },
            bootstrapProgress: { box.snapshot().progress },
            bootstrapSummary: { box.snapshot().progress >= 100 ? "Ready" : "" },
            probeSocks: { _ in box.snapshot().running && box.snapshot().progress >= 100 },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 30.0,
            socksProbeTimeout: 30.0,
            pollIntervalNanoseconds: 5_000_000,
            stopPollIntervalNanoseconds: 1_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        #expect(await waitForCondition { manager.isReady && box.snapshot().startCalls == 1 })

        // Restart while reaper stays wedged past stop's poll budget -> restart defers cleanly
        // without calling `start()` on top of the reaping runtime and drains waiters immediately.
        manager.ensureRunningOnForeground(forceRestart: true)
        // The waiter's own timeout is far beyond the settle deadline, so a
        // `false` inside that deadline can only come from the deferred restart
        // draining the waiter, not from the waiter timing out.
        let firstWaitResult = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let firstWait = Task {
            let ready = await manager.awaitReady(timeout: 600.0)
            firstWaitResult.withLock { $0 = ready }
        }
        defer { firstWait.cancel() }
        #expect(await waitForCondition { firstWaitResult.withLock { $0 } == false })
        #expect(manager.readyWaiterCount == 0)
        #expect(box.snapshot().startCalls == 1)

        // Next `awaitReady()` arrives while reaper is STILL unwinding (`isRunning() == 1`),
        // then reaper finishes 20 ms later: must wait and invoke `start()` (#2), NOT return `.alreadyRunning`.
        Task.detached {
            try? await Task.sleep(nanoseconds: 20_000_000)
            box.clearReap()
        }
        let recovered = await manager.awaitReady(timeout: 5.0)
        #expect(recovered)
        #expect(box.snapshot().startCalls == 2)
        #expect(manager.isReady)
    }

    @Test("Same-turn shutdownCompletely followed by wipeStateDirectoryForPanic does not double-stop")
    @MainActor
    func sameTurnShutdownAndPanicWipeDoNotDoubleStop() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-same-turn-panic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }
        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 5.0,
            socksProbeTimeout: 5.0,
            pollIntervalNanoseconds: 5_000_000,
            stopPollIntervalNanoseconds: 2_000_000,
            panicStopPollMicroseconds: 50
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()
        #expect(await waitForCondition { manager.isReady && mock.snapshot().startCalls == 1 })

        try Data("guard".utf8).write(to: tempDir.appendingPathComponent("guards.json"))

        // Exact `ChatViewModel.panicClearAllData()` synchronous `@MainActor` sequence:
        manager.shutdownCompletely()
        let wiped = manager.wipeStateDirectoryForPanic()
        #expect(wiped)
        #expect(mock.snapshot().stopCalls == 1)

        // Let queued tasks drain: superseded `shutdownCompletely()` must not issue
        // a redundant second `runtime.stop()` after synchronous panic wipe succeeded.
        try? await Task.sleep(nanoseconds: 40_000_000)
        #expect(mock.snapshot().stopCalls == 1)
    }

    @Test("Three-state isRunning == 2 (stopping) triggers immediate early-exit detection and never classifies as alreadyRunning")
    @MainActor
    func stoppingStatusTwoTriggersImmediateEarlyExitAndWaitsBeforeStart() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-three-state-stopping-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let status = OSAllocatedUnfairLock(initialState: Int32(2))
        let startCalls = OSAllocatedUnfairLock(initialState: 0)
        let summary = OSAllocatedUnfairLock(initialState: "Stopping (awaiting runtime teardown)...")

        let runtime = ArtiRuntime(
            start: { _, _ in
                let call = startCalls.withLock {
                    $0 += 1
                    return $0
                }
                if call == 1 {
                    // Simulate early exit whose background reaper is still unwinding (`2`).
                    status.withLock { $0 = 2 }
                    summary.withLock { $0 = "Error [SocksBind]: Address already in use" }
                    return 0
                }
                status.withLock { $0 = 1 }
                summary.withLock { $0 = "Ready" }
                return 0
            },
            stop: {
                status.withLock { $0 = 0 }
                return 0
            },
            isRunning: { status.withLock { $0 } },
            bootstrapProgress: { status.withLock { $0 == 1 ? 100 : 0 } },
            bootstrapSummary: { summary.withLock { $0 } },
            probeSocks: { _ in status.withLock { $0 == 1 } },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 30.0,
            socksProbeTimeout: 30.0,
            pollIntervalNanoseconds: 5_000_000,
            stopPollIntervalNanoseconds: 2_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)

        // Initially `status == 2` (prior runtime still stopping) even on a fresh manager
        // where `awaitingFreshStartAfterStop == false`: must wait for `0` rather than
        // returning `.alreadyRunning`, then call `start()` (#1) and detect early exit
        // immediately (`status == 2 != 1`) without waiting for the 30s bootstrap deadline.
        Task.detached {
            try? await Task.sleep(nanoseconds: 15_000_000)
            status.withLock { $0 = 0 }
        }
        manager.startIfNeeded()
        #expect(await waitForCondition(timeout: 3.0) {
            startCalls.withLock { $0 == 1 } && manager.bootstrapDidStall && !manager.isStarting
        })
        #expect(manager.bootstrapSummary.contains("[SocksBind]"))
    }

    @Test("Manual retryBootstrap does not re-wipe guards after auto-recovery allowance is spent and honors cooldown")
    @MainActor
    func retryBootstrapDoesNotReWipeGuardsAndHonorsCooldown() async throws {
        // The cooldown starts at the automatic restart and runs on the wall
        // clock, so a busy machine can use up any short cooldown before this
        // test makes its next call. Each half therefore has its own manager:
        // one whose cooldown cannot end during the test, and one whose cooldown
        // is over however late the test runs.
        func makeManagerWithSpentRecovery(
            restartCooldown: TimeInterval
        ) async throws -> (manager: TorManager, mock: MockArtiRuntimeState, tempDir: URL, guardsFile: URL) {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tor-diag-retry-guard-preserve-\(UUID().uuidString)", isDirectory: true)
            let stateDir = tempDir.appendingPathComponent("state", isDirectory: true)
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            let guardsFile = stateDir.appendingPathComponent("guards.json")

            let (manager, mock, _) = makeDiagnosticsHarness(
                tempDir: tempDir,
                restartCooldown: restartCooldown
            ) { attempt, path, state in
                let root = URL(fileURLWithPath: path, isDirectory: true)
                let statePath = root.appendingPathComponent("state", isDirectory: true)
                try? FileManager.default.createDirectory(at: statePath, withIntermediateDirectories: true)
                let gFile = statePath.appendingPathComponent("guards.json")
                if !FileManager.default.fileExists(atPath: gFile.path) {
                    try? Data("attempt-\(attempt)".utf8).write(to: gFile)
                }
                state.set(
                    running: false,
                    progress: 0,
                    summary: "Error [PersistentStateCorrupted]: invalid json",
                    socksReachable: false
                )
                return 0
            }

            try Data("attempt-0".utf8).write(to: guardsFile)
            manager.startIfNeeded()

            #expect(await waitForCondition {
                manager.bootstrapDidStall && !manager.isReadyOrStarting && mock.snapshot().startCalls == 2
            })
            // Attempt 2 wrote fresh guards after the single allowed auto-wipe.
            #expect((try? String(contentsOf: guardsFile, encoding: .utf8)) == "attempt-2")
            return (manager, mock, tempDir, guardsFile)
        }

        // Manual retry within the cooldown is throttled. An accepted retry sets
        // `restarting` before it returns, but calls Arti only later, so the
        // start count alone would not show that the retry was accepted.
        let cooling = try await makeManagerWithSpentRecovery(restartCooldown: TestConstants.unlosableInterval)
        defer { try? FileManager.default.removeItem(at: cooling.tempDir) }
        cooling.manager.retryBootstrap()
        #expect(!cooling.manager.restarting)
        #expect(cooling.mock.snapshot().startCalls == 2)

        // Manual retry after the cooldown restarts Arti WITHOUT wiping `attempt-2` guards again.
        let cooled = try await makeManagerWithSpentRecovery(restartCooldown: 0.01)
        defer { try? FileManager.default.removeItem(at: cooled.tempDir) }
        try await Task.sleep(nanoseconds: 20_000_000)
        cooled.manager.retryBootstrap()
        #expect(cooled.manager.restarting)
        #expect(await waitForCondition {
            cooled.mock.snapshot().startCalls == 3 && !cooled.manager.isReadyOrStarting
        })
        #expect((try? String(contentsOf: cooled.guardsFile, encoding: .utf8)) == "attempt-2")
    }

    @Test("shutdownCompletely resets bootstrapDidStall; nil dataDirectoryURL and aborted auto-recovery do not strand didStart")
    @MainActor
    func shutdownClearsStallAndAbortedRecoveryDoesNotStrandDidStart() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-unstrand-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let provideDirectory = OSAllocatedUnfairLock(initialState: false)
        let mock = MockArtiRuntimeState()
        mock.onStart = { attempt, _, state in
            if attempt == 1 {
                state.set(running: false, progress: 0, summary: "Error [CacheCorrupted]: bad sqlite", socksReachable: false)
                return 0
            }
            state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            return 0
        }
        let runtime = ArtiRuntime(
            start: { path, _ in mock.recordStart(path: path) },
            stop: { mock.recordStop() },
            isRunning: { mock.snapshot().running ? 1 : 0 },
            bootstrapProgress: { mock.snapshot().progress },
            bootstrapSummary: { mock.snapshot().summary },
            probeSocks: { _ in mock.snapshot().socksReachable },
            dataDirectoryURL: { provideDirectory.withLock { $0 } ? tempDir : nil },
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )
        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)

        // 1. `dataDirectoryURL() == nil` stalls cleanly without stranding `didStart`,
        //    and `shutdownCompletely()` clears `bootstrapDidStall`.
        manager.startIfNeeded()
        #expect(manager.bootstrapDidStall)
        #expect(!manager.isStarting)
        manager.shutdownCompletely()
        #expect(!manager.bootstrapDidStall)

        // 2. Subsequent `startIfNeeded()` proceeds once directory is available; if
        //    foreground drops right as auto-recovery claims `restarting`, `TorManager`
        //    unstrands `didStart` so the next foreground `startIfNeeded()` recovers.
        provideDirectory.withLock { $0 = true }
        manager.startIfNeeded()
        #expect(await waitForCondition { mock.snapshot().startCalls >= 1 })
        manager.setAppForeground(false)
        #expect(await waitForCondition { !manager.restarting && !manager.isStarting })

        manager.setAppForeground(true)
        if !manager.isReady {
            manager.startIfNeeded()
        }
        #expect(await waitForCondition { manager.isReady })
    }

    @Test("Timed-out stop skips directory unlink while prior runtime is still reaping, and UTF-8 decoder handles split bytes")
    @MainActor
    func timedOutReaperSkipsDirectoryUnlinkAndSummaryDecoderRepairsSplitUTF8() async throws {
        // 1. Split multi-byte UTF-8 sequence (3-byte '—' E2 80 94 cut after E2 80) keeps ASCII prefix intact.
        let prefix = Array("Error [CacheCorrupted]: path ".utf8).map { CChar(bitPattern: $0) }
        let splitUTF8 = prefix + [CChar(bitPattern: 0xE2), CChar(bitPattern: 0x80), 0]
        let decoded = TorManager.decodeBootstrapSummaryBuffer(splitUTF8, written: Int32(splitUTF8.count - 1))
        #expect(decoded.hasPrefix("Error [CacheCorrupted]: path "))
        #expect(TorManager.storageRemediation(for: decoded) == .clearCache)

        // 2. While `isRunning() != 0` (`IS_REAPING`) outlives `stop`'s poll budget, `clearState` must not unlink open files.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-reap-skip-unlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let openDB = tempDir.appendingPathComponent("open.sqlite")
        try Data("active-wal".utf8).write(to: openDB)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let runtime = ArtiRuntime(
            start: { _, _ in -1 },
            stop: { 0 },
            isRunning: { 1 },
            bootstrapProgress: { 0 },
            bootstrapSummary: { "Error [StartFailed]: rc=-1" },
            probeSocks: { _ in false },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 1.0,
            socksProbeTimeout: 1.0,
            pollIntervalNanoseconds: 5_000_000,
            stopPollIntervalNanoseconds: 1_000_000
        )
        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.retryBootstrap(clearState: true)
        await manager.activeRestartTask?.value

        #expect(FileManager.default.fileExists(atPath: openDB.path))
    }
}
