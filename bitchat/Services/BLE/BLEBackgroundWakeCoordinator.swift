import BitLogger
import Foundation
#if os(iOS)
import UIKit
#endif

/// Manages a single coalesced, bounded iOS background task assertion so
/// background CoreBluetooth wakes (discovery -> connect -> GATT -> announce ->
/// local notification) and background-entry prep finish cleanly before iOS
/// re-suspends the process.
///
/// Concurrency invariants:
/// - Safe to call from any thread (`bleQueue`, `messageQueue`, or `@MainActor`).
/// - Never sync-dispatches to the main thread from off-main callers, preserving
///   `docs/BLE-ARCHITECTURE-V3.md`'s ABBA-deadlock freedom guarantee.
/// - Always releases the task on expiration, idle timeout, foreground return,
///   panic suspension, or deinit.
final class BLEBackgroundWakeCoordinator: @unchecked Sendable {
    struct Provider: Sendable {
        let beginTask: @MainActor @Sendable (_ name: String, _ expirationHandler: @escaping @Sendable () -> Void) -> UInt
        let endTask: @MainActor @Sendable (_ token: UInt) -> Void

        static let noop = Provider(
            beginTask: { _, _ in 0 },
            endTask: { _ in }
        )

        static var live: Provider {
            #if os(iOS)
            guard !TestEnvironment.isRunningTests else { return .noop }
            return Provider(
                beginTask: { name, expirationHandler in
                    let id = UIApplication.shared.beginBackgroundTask(
                        withName: name,
                        expirationHandler: expirationHandler
                    )
                    return id == .invalid ? 0 : UInt(id.rawValue)
                },
                endTask: { rawToken in
                    guard rawToken != 0 else { return }
                    let id = UIBackgroundTaskIdentifier(rawValue: Int(rawToken))
                    guard id != .invalid else { return }
                    UIApplication.shared.endBackgroundTask(id)
                }
            )
            #else
            return .noop
            #endif
        }
    }

    private let lock = NSLock()
    private let provider: Provider
    private let timerQueue: DispatchQueue
    private let taskName: String
    private let minDuration: TimeInterval
    private var activeToken: UInt = 0
    private var activeAcquisitionID: UInt64 = 0
    private var nextAcquisitionID: UInt64 = 0
    private var leaseGeneration: UInt64 = 0
    private var pendingBeginGeneration: UInt64?
    private var releaseWorkItem: DispatchWorkItem?

    init(
        taskName: String = "chat.bitchat.ble.wake",
        provider: Provider = .live,
        timerQueue: DispatchQueue = DispatchQueue(label: "mesh.bluetooth.wake-assertion", qos: .utility),
        minDuration: TimeInterval = 0.5
    ) {
        self.taskName = taskName
        self.provider = provider
        self.timerQueue = timerQueue
        self.minDuration = max(0.01, minDuration)
    }

    deinit {
        endWakeWindow()
    }

    /// True while a background wake lease is currently held or being acquired.
    var isActive: Bool {
        lock.withLock { activeToken != 0 || pendingBeginGeneration != nil }
    }

    /// Acquires or extends a coalesced background task lease for `duration`
    /// seconds. Calling this on the main thread acquires the OS assertion
    /// synchronously before returning (critical for `didEnterBackground` and
    /// `didFinishLaunchingWithOptions`).
    func extendWakeWindow(
        reason: String,
        duration: TimeInterval = TransportConfig.bleBackgroundWakeLeaseSeconds
    ) {
        let clampedDuration = max(minDuration, min(duration, 25.0))
        let shouldAcquire: Bool
        let generation: UInt64

        lock.lock()
        leaseGeneration &+= 1
        generation = leaseGeneration
        scheduleReleaseLocked(for: generation, after: clampedDuration)
        shouldAcquire = (activeToken == 0 && pendingBeginGeneration == nil)
        if shouldAcquire {
            pendingBeginGeneration = generation
        }
        lock.unlock()

        guard shouldAcquire else { return }

        let acquireOnMain: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let stillWanted = self.lock.withLock {
                self.pendingBeginGeneration != nil
            }
            guard stillWanted else { return }

            let (capturedGeneration, acquisitionID) = self.lock.withLock { () -> (UInt64, UInt64) in
                self.nextAcquisitionID &+= 1
                return (self.leaseGeneration, self.nextAcquisitionID)
            }
            let token = self.provider.beginTask(self.taskName) { [weak self] in
                self?.handleSystemExpiration(acquisitionID: acquisitionID)
            }

            let tokenToEndImmediately: UInt? = self.lock.withLock {
                self.pendingBeginGeneration = nil
                guard token != 0 else {
                    self.releaseWorkItem?.cancel()
                    self.releaseWorkItem = nil
                    return nil
                }
                // If `endWakeWindow()` ran while the async hop to main was in
                // flight, release the freshly acquired token immediately.
                guard self.leaseGeneration == capturedGeneration || self.releaseWorkItem != nil else {
                    return token
                }
                self.activeToken = token
                self.activeAcquisitionID = acquisitionID
                return nil
            }

            if let tokenToEndImmediately {
                self.provider.endTask(tokenToEndImmediately)
            } else if token != 0 {
                SecureLogger.debug("🌙 Acquired BLE background wake lease (\(reason), \(String(format: "%.1f", clampedDuration))s)", category: .ble)
            }
        }

        if Thread.isMainThread {
            MainActor.assumeIsolated {
                acquireOnMain()
            }
        } else {
            Task { @MainActor in
                acquireOnMain()
            }
        }
    }

    /// Releases any held background task immediately (e.g. on foreground return,
    /// panic suspension, or when background prep finished cleanly).
    func endWakeWindow() {
        let tokenToEnd: UInt = lock.withLock {
            leaseGeneration &+= 1
            pendingBeginGeneration = nil
            releaseWorkItem?.cancel()
            releaseWorkItem = nil
            let token = activeToken
            activeToken = 0
            activeAcquisitionID = 0
            return token
        }
        guard tokenToEnd != 0 else { return }
        finishOnMain(tokenToEnd)
    }

    private func scheduleReleaseLocked(for generation: UInt64, after delay: TimeInterval) {
        releaseWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.releaseIfGenerationMatches(generation)
        }
        releaseWorkItem = work
        timerQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func releaseIfGenerationMatches(_ generation: UInt64) {
        let tokenToEnd: UInt = lock.withLock {
            guard leaseGeneration == generation else { return 0 }
            pendingBeginGeneration = nil
            releaseWorkItem = nil
            let token = activeToken
            activeToken = 0
            activeAcquisitionID = 0
            return token
        }
        guard tokenToEnd != 0 else { return }
        finishOnMain(tokenToEnd)
    }

    private func handleSystemExpiration(acquisitionID: UInt64) {
        let tokenToEnd: UInt = lock.withLock {
            // Only expire if this callback belongs to the currently active task.
            guard activeToken != 0, activeAcquisitionID == acquisitionID else {
                return 0
            }
            leaseGeneration &+= 1
            pendingBeginGeneration = nil
            releaseWorkItem?.cancel()
            releaseWorkItem = nil
            let token = activeToken
            activeToken = 0
            activeAcquisitionID = 0
            return token
        }
        guard tokenToEnd != 0 else { return }
        SecureLogger.debug("🌙 BLE background wake lease expired by iOS; releasing cleanly", category: .ble)
        finishOnMain(tokenToEnd)
    }

    private func finishOnMain(_ token: UInt) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                provider.endTask(token)
            }
        } else {
            let provider = self.provider
            Task { @MainActor in
                provider.endTask(token)
            }
        }
    }
}
