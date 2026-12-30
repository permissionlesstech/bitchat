import BitLogger
import Foundation
#if canImport(Network)
import Network
#endif
#if canImport(Security)
import Security
#endif

/// Shared SOCKS5 loopback defaults for `TorManager` and `TorURLSession`.
enum TorProxyDefaults {
    static let host: String = "127.0.0.1"
    static let port: Int = 39050
    /// No process can listen on port 0, so a Tor session without a live Arti
    /// endpoint fails at once and cannot reach another local listener.
    static let unsetPort: UInt16 = 0
}

// FFI declarations for Arti (Rust)
@_silgen_name("arti_start")
private func arti_start(_ dataDir: UnsafePointer<CChar>, _ socksPort: UInt16) -> Int32

@_silgen_name("arti_start_authenticated")
private func arti_start_authenticated(
    _: UnsafePointer<CChar>,
    _: UInt16,
    _: UnsafePointer<CChar>
) -> Int32

@_silgen_name("arti_stop")
private func arti_stop() -> Int32

@_silgen_name("arti_is_running")
private func arti_is_running() -> Int32

@_silgen_name("arti_bootstrap_progress")
private func arti_bootstrap_progress() -> Int32

@_silgen_name("arti_bootstrap_summary")
private func arti_bootstrap_summary(_: UnsafeMutablePointer<CChar>, _: Int32) -> Int32

@_silgen_name("arti_go_dormant")
private func arti_go_dormant() -> Int32

@_silgen_name("arti_wake")
private func arti_wake() -> Int32

@_silgen_name("arti_bound_port")
private func arti_bound_port() -> Int32

struct ArtiRuntime: Sendable {
    var start: @Sendable (String, UInt16) -> Int32
    var stop: @Sendable () -> Int32
    var isRunning: @Sendable () -> Int32
    var bootstrapProgress: @Sendable () -> Int32
    var bootstrapSummary: @Sendable () -> String
    var probeSocks: @Sendable (Int) async -> Bool
    var dataDirectoryURL: @Sendable () -> URL?
    var legacyCTorDirectoryURLs: @Sendable () -> [URL] = { [] }
    var bootstrapTimeout: TimeInterval
    var socksProbeTimeout: TimeInterval
    var pollIntervalNanoseconds: UInt64
    var stopPollIntervalNanoseconds: UInt64
    var panicStopPollMicroseconds: UInt32 = 20_000
    var restartCooldown: TimeInterval = 0
    var rebuildURLSession: @Sendable () -> Void = {}
    var beforeRegisterReadyWaiter: (@Sendable () async -> Void)? = nil
    var goDormant: @Sendable () -> Int32 = { -1 }
    var wake: @Sendable () -> Int32 = { -1 }
    var startAuthenticated: (@Sendable (String, UInt16, String) -> Int32)? = nil
    var boundPort: @Sendable () -> Int32 = { Int32(TorProxyDefaults.port) }
    var requestedSocksPort: UInt16 = 0
    var configureURLSession: @Sendable (UInt16, String?) -> Void = { _, _ in }

    static let live = ArtiRuntime(
        start: { path, port in
            path.withCString { dptr in
                arti_start(dptr, port)
            }
        },
        stop: { arti_stop() },
        isRunning: { arti_is_running() },
        bootstrapProgress: { arti_bootstrap_progress() },
        bootstrapSummary: {
            var buf = [CChar](repeating: 0, count: 512)
            let written = arti_bootstrap_summary(&buf, Int32(buf.count))
            return TorManager.decodeBootstrapSummaryBuffer(buf, written: written)
        },
        probeSocks: { port in
            await TorManager.probeSocksOnce(port: port)
        },
        dataDirectoryURL: {
            do {
                let base = try FileManager.default.url(
                    for: .applicationSupportDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: true
                )
                return base.appendingPathComponent("bitchat/arti", isDirectory: true)
            } catch {
                return nil
            }
        },
        legacyCTorDirectoryURLs: {
            TorManager.defaultLegacyCTorDirectoryURLs()
        },
        bootstrapTimeout: TorManager.defaultBootstrapTimeout,
        socksProbeTimeout: 80.0,
        pollIntervalNanoseconds: 1_000_000_000,
        stopPollIntervalNanoseconds: 100_000_000,
        restartCooldown: 3.0,
        rebuildURLSession: { TorURLSession.shared.rebuild() },
        goDormant: { arti_go_dormant() },
        wake: { arti_wake() },
        startAuthenticated: { path, port, authSecret in
            path.withCString { dptr in
                authSecret.withCString { sptr in
                    arti_start_authenticated(dptr, port, sptr)
                }
            }
        },
        boundPort: { arti_bound_port() },
        requestedSocksPort: 0,
        configureURLSession: { port, authSecret in
            TorURLSession.shared.configureProxy(port: port, authSecret: authSecret)
        }
    )
}

/// Arti-based Tor integration for BitChat.
/// - Boots a local Arti client and exposes a SOCKS5 proxy
///   on 127.0.0.1:socksPort. All app networking should await readiness and
///   route via this proxy. Fails closed by default when Tor is unavailable.
@MainActor
public final class TorManager: ObservableObject {
    public static let shared = TorManager()

    // SOCKS endpoint where Arti listens
    let socksHost: String = TorProxyDefaults.host
    private(set) var socksPort: Int = TorProxyDefaults.port
    /// Per-run 128-bit hex SOCKS5 authentication secret shared with Arti.
    private(set) var socksAuthSecret: String?

    /// Matches the bootstrap monitor deadline (75s); callers awaiting readiness
    /// should use this default so slow-but-valid bootstraps are not cut short.
    public nonisolated static let defaultBootstrapTimeout: TimeInterval = 75.0

    // Shared utility queue for loopback SOCKS probes (avoids allocating a new
    // DispatchQueue every second while Arti bootstraps).
    nonisolated private static let socksProbeQueue = DispatchQueue(
        label: "chat.bitchat.tor.socks-probe",
        qos: .utility
    )

    // State
    @Published private(set) public var isReady: Bool = false
    public private(set) var isStarting: Bool = false
    /// True when Tor is currently ready, actively bootstrapping, restarting, or queued to start
    /// immediately after an in-flight shutdown completes.
    public var isReadyOrStarting: Bool { isReady || isStarting || startPendingAfterShutdown || restarting }
    private(set) var bootstrapProgress: Int = 0
    /// Latest status or error string reported by Arti (`arti_bootstrap_summary`).
    public private(set) var bootstrapSummary: String = ""
    /// True once a bootstrap attempt has spent its whole deadline without
    /// completing.
    ///
    /// This separates "still starting" from "not getting through", which are
    /// indistinguishable from `isStarting` alone. The second is what a network
    /// that blocks Tor looks like from inside the app, and without it the UI
    /// says "starting tor…" indefinitely while nothing is happening. Cleared on
    /// each new start attempt.
    @Published private(set) public var bootstrapDidStall: Bool = false

    // Internal readiness trackers
    private var socksReady: Bool = false { didSet { recomputeReady() } }
    private(set) var restarting: Bool = false

    // Whether the app must enforce Tor for all connections (fail-closed).
    public var torEnforced: Bool {
        #if BITCHAT_DEV_ALLOW_CLEARNET
        return false
        #else
        return true
        #endif
    }

    // Returns true only when Tor is actually up and not mid-restart (or dev fallback is compiled).
    var networkPermitted: Bool {
        if torEnforced { return isReady && !restarting }
        return true
    }

    private var didStart = false
    /// Tracks whether this manager has ever attempted to start Arti so cold
    /// foreground shortcuts do not bypass `restartArti()` after a failed start,
    /// early exit, or timed-out runtime reap.
    private var hasAttemptedStart = false
    /// Set by `goDormantOnBackground()` after signaling Arti soft dormancy so
    /// returning to foreground performs a clean restart (OS suspension or sleep
    /// can blackhole guard TCP sockets while loopback SOCKS remains bound).
    private var isDormant = false
    // shutdownCompletely() resets `didStart` asynchronously (after Arti has
    // actually stopped). A startIfNeeded() arriving in that window must not be
    // dropped — it is recorded here and honored when the shutdown finishes.
    private var shutdownsInFlight = 0
    private var pendingShutdownDispatches = 0
    private var startPendingAfterShutdown = false
    private var shutdownRemediation: StorageRemediation? = nil
    private var bootstrapMonitorStarted = false
    /// Set after our own `stop()` (restart or shutdown) so the next `start()`
    /// never mistakes a still-reaping prior Tokio runtime (`IS_REAPING`) for a
    /// live `.alreadyRunning` Arti instance.
    private var awaitingFreshStartAfterStop = false
    /// Set when an interface change arrives while a restart or cooldown is in
    /// flight so we still rebuild blackholed guard connections once it settles.
    private var pendingInterfaceChangeRestart = false
    private var pendingInterfaceRestartTask: Task<Void, Never>?
    // Fences detached lifecycle tasks (start, bootstrap poll, SOCKS probe) and
    // cross-actor executor hops (`artiExecutor.start` vs synchronous panic wipe):
    // lock-protected so `ArtiLifecycleExecutor` checks generation and panic
    // epoch synchronously right before and after `runtime.start(...)`.
    private let lifecycleFence = ArtiLifecycleFence()
    private var bootstrapGeneration: Int {
        lifecycleFence.currentGeneration()
    }
    private var isAppForeground: Bool = true
    private var lastRestartAt: Date? = nil
    private var startedAt: Date? = nil  // Tracks initial startup time for grace period
    private(set) var allowAutoStart: Bool = false
    /// Bounds automatic corrupt-state recovery to one clean wipe-and-retry per
    /// bootstrap cycle so persistent filesystem errors cannot loop endlessly.
    private var didAttemptCorruptStateRecovery = false
    /// Remediation stays pending until the old runtime exits and the delete succeeds.
    private var deferredRestartRemediation: StorageRemediation?
    private(set) var activeStartTask: Task<Void, Never>?
    private(set) var activeRestartTask: Task<Void, Never>?

    private let runtime: ArtiRuntime
    private let artiExecutor: ArtiLifecycleExecutor
    private let notificationCenter: NotificationCenter

    private struct ReadyWaiter {
        let continuation: CheckedContinuation<Bool, Never>
        let timeoutTask: Task<Void, Never>
    }
    private var readyWaiters: [UUID: ReadyWaiter] = [:]
    private var readyWaiterEpoch: Int = 0
    var readyWaiterCount: Int { readyWaiters.count }

    private convenience init() {
        self.init(runtime: .live, notificationCenter: .default)
    }

    internal init(runtime: ArtiRuntime, notificationCenter: NotificationCenter = .default) {
        self.runtime = runtime
        self.artiExecutor = ArtiLifecycleExecutor(runtime: runtime, lifecycleFence: lifecycleFence)
        self.notificationCenter = notificationCenter
    }

    enum StorageRemediation: Equatable, Sendable {
        /// Malformed SQLite directory cache under `arti/cache`; clear only
        /// `cache/` so persistent Tor entry guards in `arti/state/` survive.
        case clearCache
        /// Corrupted persistent state under `arti/state`; wipe `arti/` fresh.
        case clearAll

        func targetDirectory(in dataDir: URL) -> URL {
            switch self {
            case .clearCache:
                return dataDir.appendingPathComponent("cache", isDirectory: true)
            case .clearAll:
                return dataDir
            }
        }
    }

    nonisolated static func generateSocksAuthSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        var generated = false
        #if canImport(Security)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            generated = true
        }
        #endif
        if !generated {
            var rng = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...UInt8.max, using: &rng)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func decodeBootstrapSummaryBuffer(_ buf: [CChar], written: Int32) -> String {
        guard written > 0 else { return "" }
        let count = min(Int(written), buf.count)
        var nullTerminated = buf.prefix(count).map { UInt8(bitPattern: $0) }
        nullTerminated.append(0)
        return nullTerminated.withUnsafeBufferPointer { ptr in
            String.decodeCString(ptr.baseAddress, as: UTF8.self, repairingInvalidCodeUnits: true)?.result ?? ""
        }
    }

    /// Classifies whether an Arti diagnostic summary indicates actual on-disk
    /// corruption (and which subdirectory to clear). Transient lock,
    /// permission, or I/O errors (`*AccessFailed`, `[StorageIO]`,
    /// `[LocalResourceAlreadyInUse]`) return `nil` so persistent entry guards
    /// in `arti/state/` are never deleted on locked-device or low-disk errors.
    nonisolated static func storageRemediation(for summary: String) -> StorageRemediation? {
        if summary.contains("[PersistentStateCorrupted]") {
            return .clearAll
        }
        if summary.contains("[CacheCorrupted]") {
            return .clearCache
        }
        return nil
    }

    private func mergeShutdownRemediation(_ incoming: StorageRemediation) {
        if shutdownRemediation == .clearAll || incoming == .clearAll {
            shutdownRemediation = .clearAll
        } else {
            shutdownRemediation = .clearCache
        }
    }

    // MARK: - Public API

    public func startIfNeeded() {
        guard allowAutoStart else { return }
        guard isAppForeground else { return }
        if shutdownsInFlight > 0 {
            SecureLogger.debug("TorManager: startIfNeeded() deferred - shutdown in flight", category: .tor)
            startPendingAfterShutdown = true
            return
        }
        guard !restarting else { return }
        if didStart {
            // If we went dormant in background and a caller requests readiness
            // directly (before or instead of ensureRunningOnForeground), kick
            // off the foreground restart rather than silently returning.
            if isDormant && !isReady && !isStarting && !restarting {
                ensureRunningOnForeground()
            }
            return
        }
        guard !isStarting else { return }
        if let deferredRestartRemediation {
            performRetryBootstrap(remediation: deferredRestartRemediation, consumeRecoveryAllowance: false)
            return
        }
        didStart = true
        hasAttemptedStart = true
        isDormant = false
        isStarting = true
        bootstrapDidStall = false
        bootstrapSummary = ""
        startedAt = Date()  // Track startup time for grace period
        SecureLogger.debug("TorManager: startIfNeeded() - startedAt set", category: .tor)
        notificationCenter.post(name: .TorWillStart, object: nil)
        let (generation, panicEpoch) = lifecycleFence.bumpGeneration(isStart: true)
        startArti(generation: generation, panicEpoch: panicEpoch)
    }

    /// Explicitly retries Tor bootstrap after a stall or failure (for example,
    /// when the user taps the Tor connectivity banner).
    public func retryBootstrap() {
        let remediation: StorageRemediation?
        if let deferredRestartRemediation {
            remediation = deferredRestartRemediation
        } else if !didAttemptCorruptStateRecovery,
                  let detected = Self.storageRemediation(for: bootstrapSummary) {
            remediation = detected
        } else {
            remediation = nil
        }
        performRetryBootstrap(remediation: remediation, consumeRecoveryAllowance: remediation != nil)
    }

    func retryBootstrap(clearState: Bool) {
        performRetryBootstrap(
            remediation: clearState ? .clearAll : nil,
            consumeRecoveryAllowance: false
        )
    }

    private func performRetryBootstrap(
        remediation: StorageRemediation?,
        consumeRecoveryAllowance: Bool
    ) {
        guard allowAutoStart, isAppForeground else { return }
        guard !isStarting, !restarting else { return }
        guard !isReady || remediation != nil else { return }
        if shutdownsInFlight > 0 {
            SecureLogger.debug(
                "TorManager: retryBootstrap(remediation=\(String(describing: remediation))) deferred - shutdown in flight",
                category: .tor
            )
            startPendingAfterShutdown = true
            if let remediation {
                mergeShutdownRemediation(remediation)
                if consumeRecoveryAllowance {
                    didAttemptCorruptStateRecovery = true
                }
            }
            return
        }
        if remediation == nil,
           runtime.restartCooldown > 0,
           let last = lastRestartAt,
           Date().timeIntervalSince(last) < runtime.restartCooldown {
            SecureLogger.debug("TorManager: retryBootstrap() skipped - recent restart", category: .tor)
            return
        }
        if consumeRecoveryAllowance {
            didAttemptCorruptStateRecovery = true
        }
        // Clear readiness synchronously so callers cannot open new sockets on
        // the dying Arti instance before `restartArti()` tears it down.
        restarting = true
        isReady = false
        socksReady = false
        let expectedGeneration = bootstrapGeneration
        SecureLogger.info(
            "TorManager: retryBootstrap(remediation=\(String(describing: remediation))) requested",
            category: .tor
        )
        scheduleRestart(remediation: remediation, expectedGeneration: expectedGeneration)
    }

    public func setAppForeground(_ foreground: Bool) {
        isAppForeground = foreground
    }

    public func isForeground() -> Bool { isAppForeground }

    nonisolated
    // Default matches the bootstrap monitor deadline (75s); a shorter wait here
    // reports "not ready" while Arti is still legitimately bootstrapping.
    public func awaitReady(timeout: TimeInterval = TorManager.defaultBootstrapTimeout) async -> Bool {
        let (alreadyPermitted, startEpoch): (Bool, Int) = await MainActor.run {
            if self.isAppForeground { self.startIfNeeded() }
            return (self.networkPermitted, self.readyWaiterEpoch)
        }
        if alreadyPermitted { return true }
        guard timeout > 0 else { return false }
        if let hook = runtime.beforeRegisterReadyWaiter {
            await hook()
        }

        let waiterID = UUID()
        let cancellationFlag = AtomicOnceFlag()
        let timeoutNanoseconds = UInt64(max(0, timeout) * 1_000_000_000)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Task { @MainActor [weak self] in
                    guard let self else {
                        continuation.resume(returning: false)
                        return
                    }
                    if cancellationFlag.isSet {
                        continuation.resume(returning: false)
                        return
                    }
                    if self.networkPermitted {
                        continuation.resume(returning: true)
                        return
                    }
                    if self.readyWaiterEpoch != startEpoch {
                        continuation.resume(returning: false)
                        return
                    }
                    let timeoutTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                        guard !Task.isCancelled, let self else { return }
                        if let pending = self.readyWaiters.removeValue(forKey: waiterID) {
                            pending.continuation.resume(returning: self.networkPermitted)
                        }
                    }
                    self.readyWaiters[waiterID] = ReadyWaiter(
                        continuation: continuation,
                        timeoutTask: timeoutTask
                    )
                }
            }
        } onCancel: {
            _ = cancellationFlag.trySet()
            Task { @MainActor [weak self] in
                self?.cancelReadyWaiter(id: waiterID)
            }
        }
    }

    private func cancelReadyWaiter(id: UUID) {
        guard let pending = readyWaiters.removeValue(forKey: id) else { return }
        pending.timeoutTask.cancel()
        pending.continuation.resume(returning: false)
    }

    private func drainReadyWaiters(returning ready: Bool) {
        if !ready {
            readyWaiterEpoch &+= 1
        }
        guard !readyWaiters.isEmpty else { return }
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters.values {
            waiter.timeoutTask.cancel()
            waiter.continuation.resume(returning: ready)
        }
    }

    /// Forgets the port and secret of the Arti run that is ending. Another
    /// process can bind the freed port, so requests must fail until the next
    /// run reports its own port.
    private func dropSessionEndpoint() {
        socksAuthSecret = nil
        runtime.configureURLSession(TorProxyDefaults.unsetPort, nil)
        runtime.rebuildURLSession()
    }

    // MARK: - Filesystem

    nonisolated func dataDirectoryURL() -> URL? {
        runtime.dataDirectoryURL()
    }

    // MARK: - Arti Integration

    private func startArti(generation: Int, panicEpoch: Int) {
        guard let dirURL = dataDirectoryURL() else {
            isStarting = false
            didStart = false
            bootstrapMonitorStarted = false
            bootstrapSummary = "Error [StorageIO]: Application Support directory unavailable"
            if !bootstrapDidStall { bootstrapDidStall = true }
            drainReadyWaiters(returning: false)
            SecureLogger.error("TorManager: \(bootstrapSummary)", category: .tor)
            notificationCenter.post(name: .TorBootstrapDidStall, object: nil)
            return
        }
        let host = socksHost
        let requestedPort = runtime.requestedSocksPort
        let candidateAuthSecret: String? = runtime.startAuthenticated != nil
            ? Self.generateSocksAuthSecret()
            : nil
        let executor = artiExecutor
        let socksTimeout = runtime.socksProbeTimeout
        let runtime = self.runtime
        let waitForPriorStop = awaitingFreshStartAfterStop
        let remediationBeforeStart = shutdownRemediation

        // Run directory creation and Arti FFI startup off the main actor on
        // the serialized lifecycle executor so launch/foreground recovery never
        // stalls UI rendering and cannot race shutdown or panic wipe.
        activeStartTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let outcome = await executor.start(
                dirURL: dirURL,
                socksPort: requestedPort,
                authSecret: candidateAuthSecret,
                generation: generation,
                panicEpoch: panicEpoch,
                waitForPriorStop: waitForPriorStop,
                remediationBeforeStart: remediationBeforeStart
            )

            switch outcome {
            case .superseded:
                return
            case .failed(let result):
                let summary = runtime.bootstrapSummary()
                let stillRunningOrReaping = runtime.isRunning() != 0
                SecureLogger.error(
                    "TorManager: arti_start failed rc=\(result)\(summary.isEmpty ? "" : " (\(summary))")",
                    category: .tor
                )
                await MainActor.run {
                    guard generation == self.bootstrapGeneration else { return }
                    self.awaitingFreshStartAfterStop = stillRunningOrReaping
                    if let remediationBeforeStart, !stillRunningOrReaping, self.shutdownRemediation == remediationBeforeStart {
                        self.shutdownRemediation = nil
                    }
                    self.isStarting = false
                    self.didStart = false
                    self.bootstrapMonitorStarted = false
                    self.bootstrapSummary = summary.isEmpty ? "Error [StartFailed]: rc=\(result)" : summary
                    if !self.bootstrapDidStall { self.bootstrapDidStall = true }
                    self.drainReadyWaiters(returning: false)
                    self.notificationCenter.post(name: .TorBootstrapDidStall, object: nil)
                }
                return
            case .alreadyRunning:
                SecureLogger.info("TorManager: Arti already running", category: .tor)
            case .started:
                let portLabel = requestedPort == 0 ? "ephemeral" : "\(requestedPort)"
                SecureLogger.info("TorManager: arti_start OK (SOCKS \(host):\(portLabel))", category: .tor)
            }

            let stillCurrent: Bool = await MainActor.run {
                guard generation == self.bootstrapGeneration else { return false }
                if case .alreadyRunning = outcome {
                    let wakeRC = runtime.wake()
                    if wakeRC == 0 {
                        SecureLogger.debug("TorManager: signaled Arti wake on already-running instance", category: .tor)
                    } else {
                        SecureLogger.debug("TorManager: arti_wake on already-running instance returned rc=\(wakeRC)", category: .tor)
                    }
                } else if case .started = outcome {
                    self.socksAuthSecret = candidateAuthSecret
                }
                if let remediationBeforeStart, self.shutdownRemediation == remediationBeforeStart {
                    self.shutdownRemediation = nil
                }
                self.awaitingFreshStartAfterStop = false
                self.startBootstrapMonitor(generation: generation)
                return true
            }
            guard stillCurrent else { return }

            // Probe SOCKS readiness off-main for BOTH newly started and
            // already-running Arti instances (fenced to this bootstrap
            // generation) so `socksReady` cannot remain stuck at `false`
            // after dormancy or an overlapping restart.
            // Timeout exceeds bootstrapPollLoop's 75s deadline because Arti
            // binds the SOCKS port only after bootstrap reaches 100%.
            let readyPort = await self.waitForSocksReady(timeout: socksTimeout, generation: generation)
            await MainActor.run {
                guard generation == self.bootstrapGeneration else { return }
                if let readyPort {
                    self.socksPort = Int(readyPort)
                    self.runtime.configureURLSession(readyPort, self.socksAuthSecret)
                    self.socksReady = true
                    SecureLogger.info("TorManager: SOCKS ready at \(self.socksHost):\(self.socksPort)", category: .tor)
                } else {
                    self.socksReady = false
                    SecureLogger.error("TorManager: SOCKS not reachable (timeout or early exit)", category: .tor)
                }
            }
        }
    }

    nonisolated private func currentValidBoundPort() -> UInt16? {
        let raw = runtime.boundPort()
        guard raw > 0 && raw <= Int32(UInt16.max) else { return nil }
        return UInt16(raw)
    }

    nonisolated private func waitForSocksReady(timeout: TimeInterval, generation: Int) async -> UInt16? {
        let deadline = Date().addingTimeInterval(timeout)
        var attempts = 0
        while Date() < deadline {
            if Task.isCancelled { return nil }
            let stillCurrent = await MainActor.run { self.bootstrapGeneration == generation }
            if !stillCurrent { return nil }
            if runtime.isRunning() != 1 {
                return nil
            }
            if let boundPort = currentValidBoundPort(), await runtime.probeSocks(Int(boundPort)) {
                return boundPort
            }
            attempts += 1
            // Probe quickly for the first second, then ease to 1s intervals so
            // slow or blocked networks do not spam loopback sockets.
            let sleepNs: UInt64 = attempts < 4 ? min(250_000_000, runtime.pollIntervalNanoseconds) : runtime.pollIntervalNanoseconds
            try? await Task.sleep(nanoseconds: sleepNs)
        }

        // If the initial SOCKS deadline elapsed while Rust Arti is still live
        // (e.g. cold consensus download >80s), surface the stall if needed and
        // continue low-frequency readiness polling rather than stranding the
        // live Arti client at `didStart = true, isReady = false` forever.
        guard runtime.isRunning() == 1 else {
            let stillStopping = runtime.isRunning() != 0
            await MainActor.run {
                guard generation == self.bootstrapGeneration, !self.restarting else { return }
                if stillStopping { self.awaitingFreshStartAfterStop = true }
                self.didStart = false
                self.bootstrapMonitorStarted = false
            }
            return nil
        }

        await MainActor.run {
            guard generation == self.bootstrapGeneration, !self.isReady else { return }
            if self.isStarting { self.isStarting = false }
            if !self.bootstrapDidStall {
                self.bootstrapDidStall = true
                self.notificationCenter.post(name: .TorBootstrapDidStall, object: nil)
            }
        }

        let slowSleepNs = max(runtime.pollIntervalNanoseconds * 2, 10_000_000)
        while !Task.isCancelled {
            let stillCurrent = await MainActor.run { self.bootstrapGeneration == generation }
            if !stillCurrent { return nil }
            if runtime.isRunning() != 1 {
                let stillStopping = runtime.isRunning() != 0
                await MainActor.run {
                    guard generation == self.bootstrapGeneration, !self.restarting else { return }
                    if stillStopping { self.awaitingFreshStartAfterStop = true }
                    self.didStart = false
                    self.bootstrapMonitorStarted = false
                }
                return nil
            }
            if let boundPort = currentValidBoundPort(), await runtime.probeSocks(Int(boundPort)) {
                return boundPort
            }
            try? await Task.sleep(nanoseconds: slowSleepNs)
        }
        return nil
    }

    nonisolated fileprivate static func probeSocksOnce(port socksPort: Int) async -> Bool {
        #if canImport(Network)
        await withCheckedContinuation { cont in
            let params = NWParameters.tcp
            let host = NWEndpoint.Host.ipv4(.loopback)
            guard let port = NWEndpoint.Port(rawValue: UInt16(socksPort)) else {
                cont.resume(returning: false)
                return
            }
            let endpoint = NWEndpoint.hostPort(host: host, port: port)
            let conn = NWConnection(to: endpoint, using: params)
            let probeQueue = socksProbeQueue

            let resumed = AtomicOnceFlag()
            let resumeOnce: @Sendable (Bool) -> Void = { value in
                guard resumed.trySet() else { return }
                cont.resume(returning: value)
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    resumeOnce(true)
                    conn.cancel()
                case .failed, .cancelled:
                    resumeOnce(false)
                    conn.cancel()
                default:
                    break
                }
            }

            probeQueue.asyncAfter(deadline: .now() + 1.0) {
                resumeOnce(false)
                conn.cancel()
            }

            conn.start(queue: probeQueue)
        }
        #else
        _ = socksPort
        return false
        #endif
    }

    // MARK: - Bootstrap Monitoring

    private func startBootstrapMonitor(generation: Int) {
        guard !bootstrapMonitorStarted else { return }
        bootstrapMonitorStarted = true
        Task.detached(priority: .utility) { [weak self] in
            await self?.bootstrapPollLoop(generation: generation)
        }
    }

    nonisolated private func bootstrapPollLoop(generation: Int) async {
        let deadline = Date().addingTimeInterval(runtime.bootstrapTimeout)
        var didComplete = false
        var exitedEarly = false
        var lastSummary = ""

        while Date() < deadline {
            let progress = Int(runtime.bootstrapProgress())
            let running = runtime.isRunning() == 1
            let summary = (progress >= 100 || !running) ? runtime.bootstrapSummary() : ""
            if !summary.isEmpty {
                lastSummary = summary
            }

            let stillCurrent: Bool = await MainActor.run {
                guard generation == self.bootstrapGeneration else { return false }
                if self.bootstrapProgress != progress {
                    self.bootstrapProgress = progress
                }
                if progress >= 100, !summary.isEmpty, self.bootstrapSummary != summary {
                    self.bootstrapSummary = summary
                }
                if progress >= 100, self.isStarting {
                    self.isStarting = false
                }
                self.recomputeReady()
                return true
            }
            guard stillCurrent else { return }

            if progress >= 100 {
                didComplete = true
                break
            }

            // If Arti exited before reaching 100% (e.g. corrupt SQLite cache,
            // state lock failure, or SOCKS bind error), report it immediately
            // rather than spinning for 75s and blaming the network.
            if !running {
                exitedEarly = true
                break
            }

            try? await Task.sleep(nanoseconds: runtime.pollIntervalNanoseconds)
        }

        // Running out the deadline or exiting early is a reportable outcome,
        // not silence. A deliberate shutdown mid-bootstrap is not a stall,
        // hence the generation check.
        if !didComplete {
            let didExitEarly = exitedEarly
            let stillStopping = runtime.isRunning() != 0
            let finalSummary = runtime.bootstrapSummary()
            let diagnosticSummary = finalSummary.isEmpty ? lastSummary : finalSummary

            let recoveryPlan: (remediation: StorageRemediation, expectedGeneration: Int)? = await MainActor.run {
                guard generation == self.bootstrapGeneration else { return nil }
                if !diagnosticSummary.isEmpty {
                    self.bootstrapSummary = diagnosticSummary
                }

                // Auto-recover once when Arti exits with a genuine local
                // corruption error (`[CacheCorrupted]` clears `cache/` only;
                // `[PersistentStateCorrupted]` clears `arti/`). Claim
                // `restarting` atomically here so recovery cannot be dropped.
                if didExitEarly,
                   !self.didAttemptCorruptStateRecovery,
                   let remediation = Self.storageRemediation(for: diagnosticSummary),
                   self.allowAutoStart,
                   self.isAppForeground,
                   !self.restarting {
                    self.didAttemptCorruptStateRecovery = true
                    self.isStarting = false
                    self.restarting = true
                    SecureLogger.warning(
                        "TorManager: Arti exited with corrupt storage (\(diagnosticSummary)); applying \(remediation) and retrying once",
                        category: .tor
                    )
                    return (remediation, self.bootstrapGeneration)
                }

                if self.isStarting { self.isStarting = false }
                if !self.bootstrapDidStall { self.bootstrapDidStall = true }
                let detail = diagnosticSummary.isEmpty ? "none" : diagnosticSummary
                if didExitEarly {
                    if stillStopping {
                        self.awaitingFreshStartAfterStop = true
                    }
                    self.didStart = false
                    self.bootstrapMonitorStarted = false
                    self.drainReadyWaiters(returning: false)
                    SecureLogger.warning(
                        "TorManager: Arti exited before completing bootstrap (progress=\(self.bootstrapProgress), summary=\(detail))",
                        category: .tor
                    )
                } else {
                    SecureLogger.warning(
                        "TorManager: bootstrap did not complete within its deadline (progress=\(self.bootstrapProgress), summary=\(detail)); network may be blocking Tor",
                        category: .tor
                    )
                }
                self.notificationCenter.post(name: .TorBootstrapDidStall, object: nil)
                return nil
            }

            if let plan = recoveryPlan {
                await self.restartArti(
                    remediation: plan.remediation,
                    expectedGeneration: plan.expectedGeneration,
                    fromAutoRecovery: true
                )
                return
            }

            // If Arti is still running past the initial deadline (slow cold
            // bootstrap >75s), keep polling at low frequency so late completion
            // transitions cleanly to `isReady = true` instead of stranding Arti.
            if !didExitEarly {
                let slowSleepNs = max(runtime.pollIntervalNanoseconds * 2, 10_000_000)
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: slowSleepNs)
                    if Task.isCancelled { return }
                    let progress = Int(runtime.bootstrapProgress())
                    let status = runtime.isRunning()
                    let running = status == 1
                    let summary = runtime.bootstrapSummary()
                    let boundPort = progress >= 100 ? currentValidBoundPort() : nil
                    let socksUp: Bool
                    if let boundPort {
                        socksUp = await runtime.probeSocks(Int(boundPort))
                    } else {
                        socksUp = false
                    }

                    let shouldContinue: Bool = await MainActor.run {
                        guard generation == self.bootstrapGeneration else { return false }
                        if self.bootstrapProgress != progress {
                            self.bootstrapProgress = progress
                        }
                        if !summary.isEmpty, self.bootstrapSummary != summary {
                            self.bootstrapSummary = summary
                        }
                        if socksUp, let boundPort {
                            self.socksPort = Int(boundPort)
                            self.runtime.configureURLSession(boundPort, self.socksAuthSecret)
                            if !self.socksReady {
                                self.socksReady = true
                            }
                        }
                        self.recomputeReady()
                        if self.isReady {
                            return false
                        }
                        if !running {
                            if !self.restarting {
                                if status != 0 {
                                    self.awaitingFreshStartAfterStop = true
                                }
                                self.didStart = false
                                self.bootstrapMonitorStarted = false
                                self.drainReadyWaiters(returning: false)
                            }
                            return false
                        }
                        return true
                    }
                    if !shouldContinue {
                        break
                    }
                }
            }
        }
    }

    // MARK: - Foreground/Background

    public func ensureRunningOnForeground(forceRestart: Bool = false) {
        guard allowAutoStart, isAppForeground else { return }
        guard !isStarting, !restarting else { return }
        guard forceRestart || !isReady else { return }
        if shutdownsInFlight > 0 {
            SecureLogger.debug("TorManager: ensureRunningOnForeground(forceRestart=\(forceRestart)) deferred - shutdown in flight", category: .tor)
            startPendingAfterShutdown = true
            return
        }
        if !forceRestart && !hasAttemptedStart && !didStart && !isDormant {
            startIfNeeded()
            return
        }
        // Clear readiness synchronously so callers cannot open new sockets on
        // the dying Arti instance before `restartArti()` tears it down.
        restarting = true
        isReady = false
        socksReady = false
        let expectedGeneration = bootstrapGeneration
        SecureLogger.debug("TorManager: ensureRunningOnForeground(forceRestart=\(forceRestart)) started", category: .tor)
        scheduleRestart(remediation: nil, expectedGeneration: expectedGeneration)
    }

    private func scheduleRestart(remediation: StorageRemediation?, expectedGeneration: Int) {
        activeRestartTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }
            await self.restartArti(remediation: remediation, expectedGeneration: expectedGeneration)
        }
    }

    public func goDormantOnBackground() {
        // Put Arti into soft dormancy (`DormantMode::Soft`) so background
        // execution does not burn battery on preemptive circuits or directory
        // fetches, while still marking Tor not ready so foreground return
        // performs a clean restart (OS suspension or sleep can blackhole guard
        // sockets while loopback SOCKS remains bound).
        SecureLogger.debug("TorManager: goDormantOnBackground() called", category: .tor)
        _ = lifecycleFence.bumpGeneration()
        startPendingAfterShutdown = false
        pendingInterfaceChangeRestart = false
        pendingInterfaceRestartTask?.cancel()
        pendingInterfaceRestartTask = nil
        isDormant = true
        isReady = false
        socksReady = false
        isStarting = false
        restarting = false
        drainReadyWaiters(returning: false)
        if runtime.isRunning() == 1 {
            let rc = runtime.goDormant()
            if rc == 0 {
                SecureLogger.debug("TorManager: signaled Arti soft dormancy", category: .tor)
            } else {
                SecureLogger.debug("TorManager: arti_go_dormant returned rc=\(rc)", category: .tor)
            }
        }
    }

    public func shutdownCompletely() {
        SecureLogger.debug("TorManager: shutdownCompletely() called", category: .tor)
        startPendingAfterShutdown = false
        pendingInterfaceChangeRestart = false
        pendingInterfaceRestartTask?.cancel()
        pendingInterfaceRestartTask = nil
        isDormant = false
        let (shutdownGeneration, _) = lifecycleFence.bumpGeneration()
        // Mark not-ready synchronously so no caller awaiting Tor readiness can
        // observe `networkPermitted == true` while Arti is tearing down.
        isReady = false
        socksReady = false
        bootstrapProgress = 0
        bootstrapSummary = ""
        bootstrapDidStall = false
        let wasActive = didStart || isStarting || restarting || bootstrapMonitorStarted || shutdownsInFlight > 0
        isStarting = false
        restarting = false
        drainReadyWaiters(returning: false)
        dropSessionEndpoint()
        guard wasActive else {
            if let remediation = shutdownRemediation {
                if remediation == .clearAll || runtime.isRunning() == 0 {
                    lifecycleFence.withDirectoryRemovalTransaction {
                        _ = removeDataDirectoryOnDisk(remediation: remediation)
                    }
                }
                if runtime.isRunning() == 0 {
                    shutdownRemediation = nil
                }
            }
            return
        }
        let panicEpochAtSchedule = lifecycleFence.currentPanicEpoch()
        notificationCenter.post(name: .TorDidStop, object: nil)
        awaitingFreshStartAfterStop = true
        shutdownsInFlight += 1
        pendingShutdownDispatches += 1
        let executor = artiExecutor
        // Yield past the current synchronous `@MainActor` turn before detaching
        // `executor.stop` so same-turn `shutdownCompletely()` +
        // `wipeStateDirectoryForPanic()` runs a single synchronous panic stop
        // without contending on Arti's FFI lifecycle lock or double-stopping.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingShutdownDispatches -= 1
            let supersededByPanic = self.lifecycleFence.currentPanicEpoch() != panicEpochAtSchedule
            if supersededByPanic {
                if self.runtime.isRunning() == 0 {
                    self.finishShutdownCycle(shutdownGeneration: shutdownGeneration)
                    return
                }
                Task.detached { [weak self] in
                    await executor.waitForStop(maxPolls: 300)
                    await self?.finishShutdownCycle(shutdownGeneration: shutdownGeneration)
                }
                return
            }
            Task.detached { [weak self] in
                await executor.stop(maxPolls: 50)
                await self?.finishShutdownCycle(shutdownGeneration: shutdownGeneration)
            }
        }
    }

    private func finishShutdownCycle(shutdownGeneration: Int?) {
        shutdownsInFlight -= 1
        if let shutdownGeneration, bootstrapGeneration == shutdownGeneration {
            isReady = false
            socksReady = false
            bootstrapProgress = 0
            bootstrapSummary = ""
            bootstrapDidStall = false
            isStarting = false
            didStart = false
            isDormant = false
            restarting = false
            bootstrapMonitorStarted = false
            didAttemptCorruptStateRecovery = false
        }
        // Wait for every overlapping shutdown before running deferred
        // panic wipes or deferred starts; `shutdownRemediation`
        // stays active even if panic wipe bumped `bootstrapGeneration`.
        guard shutdownsInFlight == 0 else { return }
        if let remediation = shutdownRemediation {
            if remediation == .clearAll || runtime.isRunning() == 0 {
                lifecycleFence.withDirectoryRemovalTransaction {
                    _ = removeDataDirectoryOnDisk(remediation: remediation)
                }
            }
            if runtime.isRunning() == 0 {
                shutdownRemediation = nil
            }
        }
        if startPendingAfterShutdown {
            startPendingAfterShutdown = false
            // Clear stale lifecycle flags if dormancy/background bumped
            // generation before a subsequent foreground start deferred.
            didStart = false
            isDormant = false
            bootstrapMonitorStarted = false
            SecureLogger.debug("TorManager: honoring start deferred during shutdown", category: .tor)
            startIfNeeded()
        }
    }

    /// Panic-wipe hook: synchronously stops Arti and removes
    /// `Application Support/bitchat/arti` (guard nodes, state, consensus cache)
    /// before returning so panic completion never reports success while Tor
    /// state files are still on disk or a background reaper still holds FDs.
    @discardableResult
    public func wipeStateDirectoryForPanic() -> Bool {
        startPendingAfterShutdown = false
        pendingInterfaceChangeRestart = false
        pendingInterfaceRestartTask?.cancel()
        pendingInterfaceRestartTask = nil
        awaitingFreshStartAfterStop = true
        isDormant = false
        isReady = false
        socksReady = false
        bootstrapProgress = 0
        bootstrapSummary = ""
        bootstrapDidStall = false
        isStarting = false
        didStart = false
        restarting = false
        bootstrapMonitorStarted = false
        didAttemptCorruptStateRecovery = false
        deferredRestartRemediation = nil
        drainReadyWaiters(returning: false)
        dropSessionEndpoint()

        // Always invoke `runtime.stop()` before unlinking on-disk state so any
        // leftover per-run Tokio runtime from a prior early exit is also reaped
        // and its lock/SQLite FDs closed synchronously. Execute the panic epoch
        // bump, stop, bounded wait, and directory removal inside the lifecycle
        // fence's panic transaction so an in-flight start cannot interleave
        // after its generation check and start Arti or recreate the directory
        // after panic wipe returns.
        let activeDispatchedShutdowns = shutdownsInFlight - pendingShutdownDispatches
        if activeDispatchedShutdowns > 0 {
            // Keep the deferred remediation set as defense-in-depth in case an
            // already-dispatched shutdown task completes after we return.
            shutdownRemediation = .clearAll
        }
        let (stillRunning, removed) = lifecycleFence.withPanicTransaction {
            _ = runtime.stop()
            // Bounded synchronous wait for the Rust runtime to drop file
            // handles before unlinking the state directory (~200 ms typical).
            var polls = 0
            while runtime.isRunning() != 0 && polls < 100 {
                usleep(runtime.panicStopPollMicroseconds)
                polls += 1
            }
            return (runtime.isRunning() != 0, removeDataDirectoryOnDisk(remediation: .clearAll))
        }
        if stillRunning {
            shutdownRemediation = .clearAll
            if shutdownsInFlight == 0 {
                shutdownsInFlight += 1
                let executor = artiExecutor
                Task.detached { [weak self] in
                    await executor.waitForStop(maxPolls: 300)
                    await self?.finishShutdownCycle(shutdownGeneration: nil)
                }
            }
        } else if activeDispatchedShutdowns == 0 {
            shutdownRemediation = nil
        }
        return !stillRunning && removed
    }

    /// Legacy 1.x C-Tor data and cache directories superseded by Arti.
    public nonisolated static func defaultLegacyCTorDirectoryURLs(
        fileManager: FileManager = .default
    ) -> [URL] {
        var urls: [URL] = []
        if let appSupport = try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        ) {
            urls.append(appSupport.appendingPathComponent("bitchat/tor", isDirectory: true))
        }
        #if os(iOS)
        let hasPrivateCacheContainer = true
        #else
        let hasPrivateCacheContainer = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        #endif
        if hasPrivateCacheContainer,
           let caches = try? fileManager.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        ) {
            urls.append(caches.appendingPathComponent("tor", isDirectory: true))
        }
        return urls
    }

    /// Removes orphaned legacy C-Tor directories (`Application Support/bitchat/tor`
    /// and `Library/Caches/tor`) left over from 1.x installs.
    @discardableResult
    public nonisolated static func removeLegacyCTorDirectories(
        at urls: [URL] = defaultLegacyCTorDirectoryURLs(),
        fileManager: FileManager = .default
    ) -> Bool {
        var allRemoved = true
        for url in urls {
            guard fileManager.fileExists(atPath: url.path) else { continue }
            do {
                try fileManager.removeItem(at: url)
                SecureLogger.info("TorManager: removed legacy C-Tor directory (\(url.lastPathComponent))", category: .tor)
            } catch {
                allRemoved = false
                SecureLogger.error("TorManager: failed to remove legacy C-Tor directory (\(url.lastPathComponent)): \(error)", category: .tor)
            }
        }
        return allRemoved
    }

    @discardableResult
    private func removeDataDirectoryOnDisk(remediation: StorageRemediation = .clearAll) -> Bool {
        var removed = true
        if let dir = dataDirectoryURL() {
            removed = removeArtiDirectory(at: remediation.targetDirectory(in: dir))
        }
        if remediation == .clearAll {
            let legacyRemoved = Self.removeLegacyCTorDirectories(at: runtime.legacyCTorDirectoryURLs())
            removed = removed && legacyRemoved
        }
        return removed
    }

    nonisolated private func restartArti(
        remediation: StorageRemediation? = nil,
        expectedGeneration: Int,
        fromAutoRecovery: Bool = false
    ) async {
        SecureLogger.debug("TorManager: restartArti(remediation=\(String(describing: remediation))) starting", category: .tor)
        let state: (ArtiLifecycleExecutor, Int, StorageRemediation?)? = await MainActor.run {
            guard self.restarting,
                  self.bootstrapGeneration == expectedGeneration,
                  self.allowAutoStart,
                  self.isAppForeground else {
                if self.bootstrapGeneration == expectedGeneration {
                    self.restarting = false
                    if fromAutoRecovery {
                        self.didStart = false
                        self.bootstrapMonitorStarted = false
                        self.didAttemptCorruptStateRecovery = false
                    }
                }
                return nil
            }
            _ = lifecycleFence.bumpGeneration()
            self.isDormant = false
            self.pendingInterfaceChangeRestart = false
            self.pendingInterfaceRestartTask?.cancel()
            self.pendingInterfaceRestartTask = nil
            self.awaitingFreshStartAfterStop = true
            self.isReady = false
            self.socksReady = false
            self.bootstrapProgress = 0
            self.bootstrapSummary = ""
            self.isStarting = true
            self.bootstrapDidStall = false
            self.lastRestartAt = Date()
            self.dropSessionEndpoint()
            self.notificationCenter.post(name: .TorWillRestart, object: nil)
            let pendingRemediation = self.deferredRestartRemediation == .clearAll
                ? StorageRemediation.clearAll
                : remediation ?? self.deferredRestartRemediation
            return (self.artiExecutor, self.bootstrapGeneration, pendingRemediation)
        }
        guard let (executor, generation, pendingRemediation) = state else { return }

        let targetCleanupURL = pendingRemediation.flatMap { remediation in
            dataDirectoryURL().map { remediation.targetDirectory(in: $0) }
        }
        // Give the old runtime the combined stop + pre-start reap allowance
        // before reporting a stall. Cleanup must still happen before any start.
        let stopped = await executor.stop(
            maxPolls: 100,
            clearDirectoryAt: targetCleanupURL,
            ifCurrentGeneration: generation
        )
        let canRestart = stopped && (pendingRemediation == nil || targetCleanupURL != nil)

        await MainActor.run {
            // Release restart ownership before handing off to `startIfNeeded()`
            // so an immediate storage-corruption exit on the restarted run can
            // claim recovery without racing a late `restarting = false`.
            guard generation == self.bootstrapGeneration,
                  self.allowAutoStart,
                  self.isAppForeground else {
                if generation == self.bootstrapGeneration {
                    self.restarting = false
                    self.isStarting = false
                    self.bootstrapMonitorStarted = false
                    self.didStart = false
                }
                return
            }
            self.restarting = false
            self.isStarting = false
            self.bootstrapMonitorStarted = false
            self.didStart = false
            guard canRestart else {
                // Only a still-current attempt can hand cleanup off to a retry.
                // A restart superseded during stop must not wipe a later run's state.
                self.deferredRestartRemediation = pendingRemediation
                self.bootstrapSummary = "Error [RestartDeferred]: prior Arti runtime or storage cleanup unavailable"
                self.bootstrapDidStall = true
                self.drainReadyWaiters(returning: false)
                self.notificationCenter.post(name: .TorBootstrapDidStall, object: nil)
                return
            }
            self.deferredRestartRemediation = nil
            // Any interface switch during `stop()` is satisfied by the fresh
            // `startIfNeeded()` we are about to launch on the current interface.
            self.pendingInterfaceChangeRestart = false
            self.pendingInterfaceRestartTask?.cancel()
            self.pendingInterfaceRestartTask = nil
            self.startIfNeeded()
        }
    }

    private func recomputeReady() {
        let ready = socksReady && bootstrapProgress >= 100 && (!restarting || isReady)
        if ready != isReady {
            if !ready {
                SecureLogger.debug("TorManager: isReady -> false (socksReady=\(socksReady), bootstrap=\(bootstrapProgress))", category: .tor)
            }
            isReady = ready
            if ready {
                if bootstrapDidStall {
                    bootstrapDidStall = false
                }
                didAttemptCorruptStateRecovery = false
                drainReadyWaiters(returning: true)
                notificationCenter.post(name: .TorDidBecomeReady, object: nil)
                if pendingInterfaceChangeRestart {
                    schedulePendingInterfaceChangeRestart()
                }
            }
        }
    }

    private func schedulePendingInterfaceChangeRestart() {
        guard pendingInterfaceChangeRestart, allowAutoStart, isAppForeground else { return }
        pendingInterfaceRestartTask?.cancel()
        let remainingDelay: TimeInterval
        if runtime.restartCooldown > 0, let last = lastRestartAt {
            remainingDelay = max(0, runtime.restartCooldown - Date().timeIntervalSince(last))
        } else {
            remainingDelay = 0
        }
        let delayNs = UInt64(remainingDelay * 1_000_000_000)
        pendingInterfaceRestartTask = Task { @MainActor [weak self] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard !Task.isCancelled, let self else { return }
            self.pendingInterfaceRestartTask = nil
            guard self.pendingInterfaceChangeRestart,
                  self.allowAutoStart,
                  self.isAppForeground else { return }
            guard !self.restarting else { return }
            self.pendingInterfaceChangeRestart = false
            self.restartForInterfaceChange()
        }
    }

    private func restartForInterfaceChange() {
        guard allowAutoStart, isAppForeground else { return }
        guard !restarting else {
            pendingInterfaceChangeRestart = true
            return
        }
        if shutdownsInFlight > 0 {
            startPendingAfterShutdown = true
            return
        }
        // Cancel any in-flight bootstrap against the old interface as well as
        // rebuilding blackholed guard connections on an already-ready client.
        // Drop `isReady` and `socksReady` synchronously so callers do not open
        // new sockets on the dying Tor instance before `restartArti()` tears it down.
        restarting = true
        isReady = false
        socksReady = false
        let expectedGeneration = bootstrapGeneration
        SecureLogger.info("TorManager: restarting Arti after network interface change", category: .tor)
        scheduleRestart(remediation: nil, expectedGeneration: expectedGeneration)
    }

    /// Driven by `NetworkActivationService`'s single `NWPathReachabilityMonitor`
    /// (avoiding a second OS `NWPathMonitor`). Restarts Arti when either:
    /// - Arti is not ready yet (e.g. previously stalled on a dead/captive link), or
    /// - The active network interface switched (e.g. Wi-Fi ↔ Cellular or
    ///   Cellular → Airplane Mode + Wi-Fi) while Arti was running or starting,
    ///   because existing guard TCP connections on the old interface otherwise
    ///   hang silently until TCP timeout while `isReady` remains `true`.
    public func handleNetworkPathChange(interfaceChanged: Bool = false) {
        guard allowAutoStart, isAppForeground else { return }
        if interfaceChanged {
            // Interface switches must never be silently dropped during the 15s
            // startup grace window or an in-flight bootstrap: guard sockets
            // opened on the previous interface will blackhole while `isReady`
            // stays true. Respect only the configured restart cooldown by deferring.
            let withinCooldown = runtime.restartCooldown > 0
                && (lastRestartAt.map { Date().timeIntervalSince($0) < runtime.restartCooldown } ?? false)
            if restarting || withinCooldown {
                pendingInterfaceChangeRestart = true
                schedulePendingInterfaceChangeRestart()
                return
            }
            restartForInterfaceChange()
            return
        }
        // Skip short-blip recovery if we recently restarted
        if runtime.restartCooldown > 0,
           let last = lastRestartAt,
           Date().timeIntervalSince(last) < runtime.restartCooldown {
            SecureLogger.debug("TorManager: handleNetworkPathChange() skipped - recent restart", category: .tor)
            return
        }
        // Skip during initial startup grace period (15s) to avoid race conditions
        if let started = startedAt, Date().timeIntervalSince(started) < 15.0 {
            SecureLogger.debug("TorManager: handleNetworkPathChange() skipped - startup grace period (\(Int(Date().timeIntervalSince(started)))s)", category: .tor)
            return
        }
        if isStarting || restarting {
            SecureLogger.debug("TorManager: handleNetworkPathChange() skipped - isStarting=\(isStarting) restarting=\(restarting)", category: .tor)
            return
        }
        if isReady { return }
        SecureLogger.debug(
            "TorManager: handleNetworkPathChange(interfaceChanged=false) - initiating recovery",
            category: .tor
        )
        ensureRunningOnForeground(forceRestart: false)
    }
}

private final class ArtiLifecycleFence: @unchecked Sendable {
    private let lock = NSLock()
    /// Serializes `ArtiLifecycleExecutor.start` (fence check, directory setup,
    /// and `runtime.start`) and the executor's directory removals against
    /// synchronous `wipeStateDirectoryForPanic` (panic epoch bump,
    /// `runtime.stop`, bounded stop wait, and directory removal). Lock order
    /// is strictly `transactionLock -> lock`.
    private let transactionLock = NSLock()
    private var generation = 0
    private var panicEpoch = 0
    private var panicWipeActive = false

    func currentGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func currentPanicEpoch() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return panicEpoch
    }

    func bumpGeneration(isStart: Bool = false) -> (generation: Int, panicEpoch: Int) {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        if isStart {
            panicWipeActive = false
        }
        return (generation, panicEpoch)
    }

    func bumpPanicEpoch() {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        panicEpoch &+= 1
        panicWipeActive = true
    }

    func isCurrent(generation expectedGeneration: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == expectedGeneration
    }

    func shouldWipeDirectoryAfterSupersede(since expectedPanicEpoch: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return panicEpoch != expectedPanicEpoch && panicWipeActive
    }

    func withStartTransaction<T>(
        generation expectedGeneration: Int,
        _ body: () -> T
    ) -> T? {
        transactionLock.lock()
        defer { transactionLock.unlock() }
        guard isCurrent(generation: expectedGeneration) else {
            return nil
        }
        return body()
    }

    func withPanicTransaction<T>(_ body: () -> T) -> T {
        transactionLock.lock()
        defer { transactionLock.unlock() }
        bumpPanicEpoch()
        return body()
    }

    /// Runs an executor-side directory removal under `transactionLock`.
    /// Without the lock it can overlap the panic wipe's removal of the same
    /// directory. The slower `removeItem` then fails with "No such file", and
    /// `wipeStateDirectoryForPanic` reports a failure although the directory
    /// is gone.
    func withDirectoryRemovalTransaction(_ body: () -> Void) {
        transactionLock.lock()
        defer { transactionLock.unlock() }
        body()
    }
}

private actor ArtiLifecycleExecutor {
    enum StartOutcome: Sendable {
        case started
        case alreadyRunning
        case superseded
        case failed(Int32)
    }

    private let runtime: ArtiRuntime
    private let lifecycleFence: ArtiLifecycleFence
    private var isBusy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(runtime: ArtiRuntime, lifecycleFence: ArtiLifecycleFence) {
        self.runtime = runtime
        self.lifecycleFence = lifecycleFence
    }

    private func acquire() async {
        if isBusy {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
        isBusy = true
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isBusy = false
        }
    }

    func start(
        dirURL: URL,
        socksPort: UInt16,
        authSecret: String? = nil,
        generation: Int,
        panicEpoch: Int,
        waitForPriorStop: Bool = false,
        remediationBeforeStart: TorManager.StorageRemediation? = nil
    ) async -> StartOutcome {
        await acquire()
        defer { release() }
        guard lifecycleFence.isCurrent(generation: generation) else {
            return .superseded
        }
        let hasRemediationBeforeStart = remediationBeforeStart != nil
        let initialStatus = runtime.isRunning()
        if (waitForPriorStop || hasRemediationBeforeStart || initialStatus == 2) && initialStatus != 0 {
            // A previous stop's Tokio runtime reaper may still be unwinding
            // (`IS_REAPING`); wait for it to clear instead of mistaking it for
            // a live already-running Arti client and skipping `arti_start`.
            await pollUntilStopped(maxPolls: 60, generation: generation)
            guard lifecycleFence.isCurrent(generation: generation) else {
                return .superseded
            }
        }
        if !waitForPriorStop && !hasRemediationBeforeStart && runtime.isRunning() == 1 {
            return .alreadyRunning
        }
        guard let outcome = lifecycleFence.withStartTransaction(generation: generation, { () -> StartOutcome in
            let status = runtime.isRunning()
            if !waitForPriorStop && !hasRemediationBeforeStart && status == 1 {
                return .alreadyRunning
            }
            if let remediationBeforeStart {
                if status != 0 {
                    return .failed(-1)
                }
                removeArtiDirectory(at: remediationBeforeStart.targetDirectory(in: dirURL))
            }
            _ = TorManager.removeLegacyCTorDirectories(at: runtime.legacyCTorDirectoryURLs())
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            var excludedDir = dirURL
            var backupValues = URLResourceValues()
            backupValues.isExcludedFromBackup = true
            try? excludedDir.setResourceValues(backupValues)
            let rc: Int32
            if let startAuthenticated = runtime.startAuthenticated, let authSecret {
                rc = startAuthenticated(dirURL.path, socksPort, authSecret)
            } else {
                rc = runtime.start(dirURL.path, socksPort)
            }
            return rc == 0 ? .started : .failed(rc)
        }) else {
            return .superseded
        }
        guard lifecycleFence.isCurrent(generation: generation) else {
            if case .started = outcome {
                _ = runtime.stop()
                if runtime.isRunning() != 0 {
                    await pollUntilStopped(maxPolls: 40)
                }
            }
            lifecycleFence.withDirectoryRemovalTransaction {
                if lifecycleFence.shouldWipeDirectoryAfterSupersede(since: panicEpoch) {
                    removeArtiDirectory(at: dirURL)
                }
            }
            return .superseded
        }
        return outcome
    }

    @discardableResult
    func stop(
        maxPolls: Int,
        clearDirectoryAt dirURL: URL? = nil,
        ifCurrentGeneration expectedGeneration: Int? = nil
    ) async -> Bool {
        await acquire()
        defer { release() }
        if let expectedGeneration, !lifecycleFence.isCurrent(generation: expectedGeneration) { return false }
        _ = runtime.stop()
        if runtime.isRunning() != 0 {
            await pollUntilStopped(maxPolls: maxPolls, generation: expectedGeneration)
        }
        guard runtime.isRunning() == 0 else { return false }
        guard let dirURL, let expectedGeneration else { return true }
        var removed = false
        lifecycleFence.withDirectoryRemovalTransaction {
            if lifecycleFence.isCurrent(generation: expectedGeneration) {
                removed = removeArtiDirectory(at: dirURL)
            }
        }
        return removed
    }

    func waitForStop(maxPolls: Int) async {
        await acquire()
        defer { release() }
        if runtime.isRunning() != 0 {
            await pollUntilStopped(maxPolls: maxPolls)
        }
    }

    private func pollUntilStopped(maxPolls: Int, generation: Int? = nil) async {
        var waited = 0
        while runtime.isRunning() != 0 && waited < maxPolls {
            if let generation, !lifecycleFence.isCurrent(generation: generation) {
                return
            }
            try? await Task.sleep(nanoseconds: runtime.stopPollIntervalNanoseconds)
            waited += 1
        }
    }
}

@discardableResult
private func removeArtiDirectory(at dirURL: URL) -> Bool {
    guard FileManager.default.fileExists(atPath: dirURL.path) else { return true }
    do {
        try FileManager.default.removeItem(at: dirURL)
        return true
    } catch {
        SecureLogger.error("TorManager: failed to remove Arti directory (\(dirURL.lastPathComponent)): \(error)", category: .tor)
        return false
    }
}

private final class AtomicOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func trySet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !flag else { return false }
        flag = true
        return true
    }
}

// MARK: - Start policy configuration
extension TorManager {
    @MainActor
    public func setAutoStartAllowed(_ allow: Bool) {
        allowAutoStart = allow
    }

    @MainActor
    public func isAutoStartAllowed() -> Bool { allowAutoStart }
}
