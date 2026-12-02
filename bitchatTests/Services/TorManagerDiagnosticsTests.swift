//
// TorManagerDiagnosticsTests.swift
// bitchatTests
//
// Regression tests for Arti bootstrap diagnostics, early crash detection,
// bounded corrupt-state self-healing, and explicit Tor retry recovery.
//

import Foundation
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
    var onStart: ((Int, String, MockArtiRuntimeState) -> Int32)?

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

@MainActor
private func waitForCondition(
    timeout: TimeInterval = TestConstants.settleTimeout,
    condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

struct TorManagerDiagnosticsTests {
    @Test("Recoverable storage error classifier matches Arti storage error tags only")
    func recoverableStorageErrorClassification() {
        #expect(TorManager.isRecoverableStorageError("Error [PersistentStateCorrupted]: invalid json"))
        #expect(TorManager.isRecoverableStorageError("Error [CacheCorrupted]: sqlite database disk image is malformed"))
        #expect(TorManager.isRecoverableStorageError("Error [CacheAccessFailed]: permission denied"))
        #expect(TorManager.isRecoverableStorageError("Error [PersistentStateAccessFailed]: locked"))
        #expect(TorManager.isRecoverableStorageError("Error [StorageIO]: read-only filesystem"))

        #expect(!TorManager.isRecoverableStorageError("Error [TorDirectoryError]: timed out"))
        #expect(!TorManager.isRecoverableStorageError("Error [ClockSkew]: clock is behind"))
        #expect(!TorManager.isRecoverableStorageError("Blocked: unable to connect to guard"))
        #expect(!TorManager.isRecoverableStorageError(""))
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

        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            // Simulate Arti starting then exiting immediately with a non-storage error.
            state.set(running: false, progress: 0, summary: "Error [ClockSkew]: system clock is behind")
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
            bootstrapTimeout: 60.0,
            socksProbeTimeout: 60.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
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

    @Test("Corrupt storage exit automatically wipes Arti directory and retries once")
    @MainActor
    func corruptStorageExitAutoRecoversOnce() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-corrupt-recover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let corruptFile = tempDir.appendingPathComponent("corrupt.sqlite")
        try Data("garbage".utf8).write(to: corruptFile)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        mock.onStart = { attempt, path, state in
            if attempt == 1 {
                state.set(
                    running: false,
                    progress: 0,
                    summary: "Error [CacheCorrupted]: sqlite database disk image is malformed",
                    socksReachable: false
                )
                return 0
            }
            // On the second attempt the corrupt file must have been wiped.
            let wasWiped = !FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).appendingPathComponent("corrupt.sqlite").path)
            if wasWiped {
                state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            } else {
                state.set(running: false, progress: 0, summary: "Error [CacheCorrupted]: still present", socksReachable: false)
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
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()

        let becameReady = await waitForCondition {
            manager.isReady
        }

        #expect(becameReady)
        #expect(!manager.bootstrapDidStall)
        #expect(manager.bootstrapSummary == "Ready")
        #expect(mock.snapshot().startCalls == 2)
        #expect(!FileManager.default.fileExists(atPath: corruptFile.path))
    }

    @Test("Persistent storage error stops after a single auto-recovery attempt")
    @MainActor
    func persistentStorageErrorDoesNotLoopEndlessly() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-corrupt-bounded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        mock.onStart = { _, _, state in
            state.set(
                running: false,
                progress: 0,
                summary: "Error [PersistentStateCorrupted]: persistent disk fault",
                socksReachable: false
            )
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

        let manager = TorManager(runtime: runtime)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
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

        let mock = MockArtiRuntimeState()
        mock.onStart = { attempt, _, state in
            if attempt == 1 {
                state.set(running: false, progress: 0, summary: "", socksReachable: false)
                return -3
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
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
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

    @Test("Storage-corruption auto-recovery succeeds immediately after foreground restart")
    @MainActor
    func corruptStorageExitAfterForegroundRestartRecoversAtomically() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tor-diag-fg-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let corruptFile = tempDir.appendingPathComponent("corrupt.sqlite")
        try Data("garbage".utf8).write(to: corruptFile)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mock = MockArtiRuntimeState()
        mock.onStart = { attempt, path, state in
            if attempt == 1 {
                state.set(
                    running: false,
                    progress: 0,
                    summary: "Error [CacheCorrupted]: corrupt after foreground restart",
                    socksReachable: false
                )
                return 0
            }
            let wasWiped = !FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).appendingPathComponent("corrupt.sqlite").path)
            if wasWiped {
                state.set(running: true, progress: 100, summary: "Ready", socksReachable: true)
            } else {
                state.set(running: false, progress: 0, summary: "Error [CacheCorrupted]: still present", socksReachable: false)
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
            bootstrapTimeout: 10.0,
            socksProbeTimeout: 10.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 10_000_000
        )

        let manager = TorManager(runtime: runtime)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.ensureRunningOnForeground(forceRestart: true)

        let recovered = await waitForCondition {
            manager.isReady
        }

        #expect(recovered)
        #expect(!manager.bootstrapDidStall)
        #expect(mock.snapshot().startCalls == 2)
        #expect(!FileManager.default.fileExists(atPath: corruptFile.path))
    }
}
