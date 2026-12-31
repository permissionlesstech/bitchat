import BitLogger
import Foundation
import Tor
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

extension Notification.Name {
    /// Posted after the geo relay directory successfully refreshes its entries.
    static let geoRelayDirectoryDidRefresh = Notification.Name("bitchat.geoRelayDirectoryDidRefresh")
}

/// Directory of online Nostr relays with approximate GPS locations, used for geohash routing.
struct GeoRelayDirectoryDependencies {
    var userDefaults: UserDefaults
    var notificationCenter: NotificationCenter
    var now: () -> Date
    var remoteURL: URL
    var fetchInterval: TimeInterval
    var refreshCheckInterval: TimeInterval
    var retryInitialSeconds: TimeInterval
    var retryMaxSeconds: TimeInterval
    var awaitTorReady: @Sendable () async -> Bool
    var makeFetchData: @MainActor @Sendable () -> (@Sendable (URLRequest) async throws -> Data)
    var readData: @Sendable (URL) -> Data?
    var writeData: (Data, URL) throws -> Void
    var cacheURL: @Sendable () -> URL?
    var bundledCSVURLs: @Sendable () -> [URL]
    var currentDirectoryPath: @Sendable () -> String?
    var retrySleep: (TimeInterval) async -> Void
    var activeNotificationName: Notification.Name?
    var autoStart: Bool
    var validationPolicy: GeoRelayDirectoryValidationPolicy
    var isNetworkActivationAllowed: @MainActor @Sendable () -> Bool = { true }
}

struct GeoRelayDirectoryValidationPolicy: Sendable {
    let maximumBytes: Int
    let maximumRows: Int
    let maximumEntries: Int
    let minimumRemoteEntries: Int
    let minimumRetainedFraction: Double

    static let live = GeoRelayDirectoryValidationPolicy(
        maximumBytes: 512 * 1024,
        maximumRows: 5_000,
        maximumEntries: 5_000,
        minimumRemoteEntries: 50,
        minimumRetainedFraction: 0.5
    )
}

private extension GeoRelayDirectoryDependencies {
    @MainActor
    static func live() -> Self {
#if os(iOS)
        let activeNotificationName: Notification.Name? = UIApplication.didBecomeActiveNotification
#elseif os(macOS)
        let activeNotificationName: Notification.Name? = NSApplication.didBecomeActiveNotification
#else
        let activeNotificationName: Notification.Name? = nil
#endif
        let validationPolicy = GeoRelayDirectoryValidationPolicy.live

        return Self(
            userDefaults: .standard,
            notificationCenter: .default,
            now: Date.init,
            // Runtime refreshes only from bitchat's reviewed copy. Upstream
            // georelays/main is imported by a validator-backed pull request,
            // so an upstream mutation cannot immediately retarget clients.
            remoteURL: URL(string: "https://raw.githubusercontent.com/permissionlesstech/bitchat/refs/heads/main/relays/online_relays_gps.csv")!,
            fetchInterval: TransportConfig.geoRelayFetchIntervalSeconds,
            refreshCheckInterval: TransportConfig.geoRelayRefreshCheckIntervalSeconds,
            retryInitialSeconds: TransportConfig.geoRelayRetryInitialSeconds,
            retryMaxSeconds: TransportConfig.geoRelayRetryMaxSeconds,
            // Only wait for Tor when Tor is switched on. With it off, the fetch
            // is meant to go direct through the same unproxied session the relay
            // sockets already use — and `TorManager` has been shut down, so
            // awaiting readiness would spend the whole bootstrap timeout on
            // every refresh and freeze the directory on its cached copy.
            //
            // Deliberately keyed on the preference rather than live readiness:
            // if Tor is wanted but not ready, this must keep returning false so
            // the fetch is skipped instead of silently leaking the IP.
            awaitTorReady: {
                guard NetworkActivationService.persistedTorPreference() else { return true }
                guard await TorManager.shared.awaitReady() else { return false }
                return await MainActor.run { NetworkActivationService.shared.activationAllowed }
            },
            makeFetchData: {
                let maximumBytes = validationPolicy.maximumBytes
                return { request in
                    try await BoundedHTTPDataReader.fetch(
                        request: request,
                        using: TorURLSession.shared,
                        context: .directory,
                        maximumBytes: maximumBytes
                    )
                }
            },
            readData: { try? Data(contentsOf: $0) },
            writeData: { data, url in
                GeoRelayDirectory.cacheIOQueue.async {
                    do {
                        try data.write(to: url, options: .atomic)
                        AppSupportFileStore.excludeFromBackup(url)
                    } catch {
                        SecureLogger.warning("GeoRelayDirectory: background cache write failed: \(error)", category: .nostr)
                    }
                }
            },
            cacheURL: {
                GeoRelayDirectory.resolvedLiveCacheURL
            },
            bundledCSVURLs: {
                [
                    Bundle.main.url(forResource: "nostr_relays", withExtension: "csv"),
                    Bundle.main.url(forResource: "online_relays_gps", withExtension: "csv"),
                    Bundle.main.url(forResource: "online_relays_gps", withExtension: "csv", subdirectory: "relays")
                ].compactMap { $0 }
            },
            currentDirectoryPath: { FileManager.default.currentDirectoryPath },
            retrySleep: { delay in
                let nanoseconds = UInt64(delay * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
            },
            activeNotificationName: activeNotificationName,
            autoStart: true,
            validationPolicy: validationPolicy,
            isNetworkActivationAllowed: { NetworkActivationService.shared.activationAllowed }
        )
    }
}

@MainActor
final class GeoRelayDirectory {
    private final class CleanupState {
        let notificationCenter: NotificationCenter
        var observers: [NSObjectProtocol] = []
        var refreshTimer: Timer?
        var retryTask: Task<Void, Never>?
        var fetchTask: Task<Void, Never>?
        var localLoadTask: Task<Void, Never>?

        init(notificationCenter: NotificationCenter) {
            self.notificationCenter = notificationCenter
        }

        deinit {
            observers.forEach { notificationCenter.removeObserver($0) }
            refreshTimer?.invalidate()
            retryTask?.cancel()
            fetchTask?.cancel()
            localLoadTask?.cancel()
        }
    }

    /// Serializes background cache writes with synchronous panic-wipe removal
    /// so an in-flight write can never recreate the CSV after `resetForPanic()`.
    nonisolated fileprivate static let cacheIOQueue = DispatchQueue(
        label: "chat.bitchat.georelay.cache-io",
        qos: .utility
    )

    /// Lazily resolves the live cache directory once per process instead of
    /// calling `FileManager.createDirectory` + legacy removal on `@MainActor`
    /// every time `cacheURL()` is invoked.
    nonisolated fileprivate static let resolvedLiveCacheURL: URL? = {
        do {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let dir = base.appendingPathComponent("bitchat", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            AppSupportFileStore.excludeFromBackup(dir)
            // v2 ignores caches populated from the old direct-upstream
            // trust path and subjects every load to strict validation.
            let legacyCache = dir.appendingPathComponent("georelays_cache.csv")
            try? FileManager.default.removeItem(at: legacyCache)
            return dir.appendingPathComponent("georelays_cache_v2.csv")
        } catch {
            return nil
        }
    }()

    struct Entry: Hashable, Sendable {
        let host: String
        let lat: Double
        let lon: Double
        // Precomputed 3D unit-sphere coordinates so `closestRelays` ranks by
        // 3-MAC dot product (zero `sin()`/`cos()` calls in the inner loop).
        let ux: Double
        let uy: Double
        let uz: Double

        init(host: String, lat: Double, lon: Double) {
            let rad = Double.pi / 180.0
            self.host = host
            self.lat = lat
            self.lon = lon
            let lr = lat * rad
            let nr = lon * rad
            let cl = cos(lr)
            self.ux = cl * cos(nr)
            self.uy = cl * sin(nr)
            self.uz = sin(lr)
        }

        static func == (lhs: Entry, rhs: Entry) -> Bool {
            lhs.host == rhs.host && lhs.lat == rhs.lat && lhs.lon == rhs.lon
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(host)
            hasher.combine(lat)
            hasher.combine(lon)
        }
    }

    private enum DetachedFetchOutcome: Sendable {
        case success(entries: [Entry], csv: Data)
        case torNotReady
        case invalidData
        case network(String)
        case cancelled
    }

    static let shared = GeoRelayDirectory()

    private struct ClosestRelaysCacheKey: Hashable {
        let geohash: String
        let count: Int

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.count == rhs.count && lhs.geohash == rhs.geohash
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(geohash)
            hasher.combine(count)
        }
    }

    private(set) var entries: [Entry] = [] {
        didSet {
            closestRelaysCache.removeAll(keepingCapacity: true)
        }
    }
    private var closestRelaysCache: [ClosestRelaysCacheKey: [String]] = [:]
    private let lastFetchKey = "georelay.lastFetchAt"
    private let dependencies: GeoRelayDirectoryDependencies
    private let cleanupState: CleanupState

    private var didCompleteLocalLoad = false
    private var retryAttempt: Int = 0
    private var isFetching: Bool = false
    /// Incremented on panic wipe so any in-flight remote fetch cannot write
    /// `georelays_cache_v2.csv`, `georelay.lastFetchAt`, or re-arm `retryTask`
    /// after `resetForPanic()` runs.
    private var panicGeneration: UInt64 = 0

    private init() {
        self.dependencies = .live()
        self.cleanupState = CleanupState(notificationCenter: dependencies.notificationCenter)
        startAsyncLocalLoad()
        if dependencies.autoStart {
            registerObservers()
            startRefreshTimer()
            prefetchIfNeeded()
        }
    }

    internal init(dependencies: GeoRelayDirectoryDependencies, asyncLocalLoad: Bool = false) {
        self.dependencies = dependencies
        self.cleanupState = CleanupState(notificationCenter: dependencies.notificationCenter)
        if asyncLocalLoad {
            startAsyncLocalLoad()
        } else {
            entries = loadLocalEntries()
            didCompleteLocalLoad = true
        }
        if dependencies.autoStart {
            registerObservers()
            startRefreshTimer()
            prefetchIfNeeded()
        }
    }

    private func startAsyncLocalLoad() {
        let readData = dependencies.readData
        let cacheURL = dependencies.cacheURL
        let bundledCSVURLs = dependencies.bundledCSVURLs
        let currentDirectoryPath = dependencies.currentDirectoryPath
        let policy = dependencies.validationPolicy
        let generation = panicGeneration

        cleanupState.localLoadTask?.cancel()
        cleanupState.localLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            let loaded = Self.loadLocalEntries(
                readData: readData,
                cacheURL: cacheURL,
                bundledCSVURLs: bundledCSVURLs,
                currentDirectoryPath: currentDirectoryPath,
                policy: policy
            )
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, self.panicGeneration == generation else { return }
                self.cleanupState.localLoadTask = nil
                self.didCompleteLocalLoad = true
                if self.entries.isEmpty && !loaded.isEmpty {
                    self.entries = loaded
                    self.dependencies.notificationCenter.post(name: .geoRelayDirectoryDidRefresh, object: nil)
                }
            }
        }
    }

    private func ensureLocalEntriesLoaded() {
        guard !didCompleteLocalLoad else { return }
        cleanupState.localLoadTask?.cancel()
        cleanupState.localLoadTask = nil
        didCompleteLocalLoad = true
        if entries.isEmpty {
            entries = loadLocalEntries()
        }
    }

    /// Returns up to `count` relay URLs (wss://) closest to the geohash center.
    func closestRelays(toGeohash geohash: String, count: Int = 5) -> [String] {
        // `decodeCenter` skips bytes it does not recognise and, for an empty
        // string, returns (0, 0). A channel name that is not a geohash would
        // otherwise rank relays around the Gulf of Guinea.
        guard count > 0, Geohash.isValidGeohash(geohash) else { return [] }
        let key = ClosestRelaysCacheKey(geohash: geohash, count: count)
        if let cached = closestRelaysCache[key] {
            return cached
        }
        let center = Geohash.decodeCenter(geohash)
        let result = closestRelays(toLat: center.lat, lon: center.lon, count: count)
        guard !entries.isEmpty else { return result }
        if closestRelaysCache.count >= 64 {
            closestRelaysCache.removeAll(keepingCapacity: true)
        }
        closestRelaysCache[key] = result
        return result
    }

    /// Returns up to `count` relay URLs (wss://) closest to the given coordinate.
    /// Ties break by host so every device with the same directory picks the
    /// same relay set — publishers and subscribers must agree on relays.
    func closestRelays(toLat lat: Double, lon: Double, count: Int = 5) -> [String] {
        if entries.isEmpty && !didCompleteLocalLoad {
            ensureLocalEntriesLoaded()
        }
        guard !entries.isEmpty, count > 0 else { return [] }

        let rad = Double.pi / 180.0
        let lat1Rad = lat * rad
        let lon1Rad = lon * rad
        let cosLat1 = cos(lat1Rad)
        let qx = cosLat1 * cos(lon1Rad)
        let qy = cosLat1 * sin(lon1Rad)
        let qz = sin(lat1Rad)
        let targetCount = min(count, entries.count)

        // O(N * K) top-K selection using 3D unit-sphere dot product:
        // `1 - dot(u1, u2)` is strictly monotonic with great-circle distance
        // and uses 3 multiplies + 2 adds instead of 2 `sin()` calls per relay.
        // Ties break by host so publishers and subscribers always agree.
        var top: [(host: String, score: Double)] = []
        top.reserveCapacity(targetCount + 1)

        for entry in entries {
            let score = 1.0 - (qx * entry.ux + qy * entry.uy + qz * entry.uz)

            if top.count == targetCount {
                let worst = top[targetCount - 1]
                if score > worst.score || (score == worst.score && entry.host >= worst.host) {
                    continue
                }
            }

            var insertAt = top.count
            while insertAt > 0 {
                let prev = top[insertAt - 1]
                if score < prev.score || (score == prev.score && entry.host < prev.host) {
                    insertAt -= 1
                } else {
                    break
                }
            }
            top.insert((host: entry.host, score: score), at: insertAt)
            if top.count > targetCount {
                top.removeLast()
            }
        }

        return top.map { "wss://\($0.host)" }
    }

    // MARK: - Remote Fetch
    func prefetchIfNeeded(force: Bool = false) {
        guard !isFetching else { return }
        guard dependencies.isNetworkActivationAllowed() else { return }

        let now = dependencies.now()
        let last = dependencies.userDefaults.object(forKey: lastFetchKey) as? Date ?? .distantPast

        if !force {
            guard now.timeIntervalSince(last) >= dependencies.fetchInterval else { return }
        } else if last != .distantPast,
                  now.timeIntervalSince(last) < dependencies.retryInitialSeconds {
            // Skip forced fetches if we just refreshed moments ago.
            return
        }

        cancelRetry()
        fetchRemote()
    }

    private func fetchRemote() {
        guard !isFetching else { return }
        if cleanupState.localLoadTask == nil && !didCompleteLocalLoad && entries.isEmpty {
            startAsyncLocalLoad()
        }
        isFetching = true
        let generation = panicGeneration

        let request = URLRequest(
            url: dependencies.remoteURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 15
        )
        let localLoadTask = cleanupState.localLoadTask
        let awaitTorReady = dependencies.awaitTorReady
        let isNetworkActivationAllowed = dependencies.isNetworkActivationAllowed
        let makeFetchData = dependencies.makeFetchData
        let validationPolicy = dependencies.validationPolicy
        let readData = dependencies.readData
        let bundledCSVURLs = dependencies.bundledCSVURLs

        cleanupState.fetchTask?.cancel()
        cleanupState.fetchTask = Task { [weak self] in
            guard let self else { return }
            if let localLoadTask {
                await localLoadTask.value
                guard !Task.isCancelled, self.panicGeneration == generation else {
                    if self.panicGeneration == generation {
                        self.isFetching = false
                        self.cleanupState.fetchTask = nil
                    }
                    return
                }
            }
            // Wait for any initial off-main CSV load before snapshotting the
            // retention baseline, otherwise cold-start fetches compare against [].
            let baselineEntries = Set(self.entries)

            let outcome = await Self.fetchRemoteOutcome(
                request: request,
                awaitTorReady: awaitTorReady,
                isNetworkActivationAllowed: isNetworkActivationAllowed,
                makeFetchData: makeFetchData,
                validationPolicy: validationPolicy,
                baselineEntries: baselineEntries,
                loadBundledEntries: {
                    Self.loadBundledEntries(readData: readData, bundledCSVURLs: bundledCSVURLs, policy: validationPolicy)
                }
            )

            guard !Task.isCancelled, self.panicGeneration == generation else {
                if self.panicGeneration == generation {
                    self.isFetching = false
                    self.cleanupState.fetchTask = nil
                }
                return
            }
            self.cleanupState.fetchTask = nil

            switch outcome {
            case .success(let parsed, let csv):
                self.handleFetchSuccess(entries: parsed, csv: csv)
            case .torNotReady:
                self.handleFetchFailure(.torNotReady)
            case .invalidData:
                self.handleFetchFailure(.invalidData)
            case .network(let description):
                self.handleFetchFailure(.network(description))
            case .cancelled:
                self.isFetching = false
            }
        }
    }

    nonisolated private static func fetchRemoteOutcome(
        request: URLRequest,
        awaitTorReady: @escaping @Sendable () async -> Bool,
        isNetworkActivationAllowed: @escaping @MainActor @Sendable () -> Bool,
        makeFetchData: @escaping @MainActor @Sendable () -> (@Sendable (URLRequest) async throws -> Data),
        validationPolicy: GeoRelayDirectoryValidationPolicy,
        baselineEntries: Set<Entry>,
        loadBundledEntries: @escaping @Sendable () -> [Entry]?
    ) async -> DetachedFetchOutcome {
        let ready = await awaitTorReady()
        guard !Task.isCancelled else { return .cancelled }
        guard ready else { return .torNotReady }

        // Re-check activation gate after Tor readiness completes so a panic
        // wipe or offline transition during the wait cannot fire an outbound
        // request.
        let allowed = await isNetworkActivationAllowed()
        guard !Task.isCancelled, allowed else { return .cancelled }

        // Resolve the URLSession after Tor readiness completes so a proxy
        // transition or Tor bootstrap while awaiting cannot leave us on a
        // stale pre-wait session.
        let fetchData = await makeFetchData()
        guard !Task.isCancelled else { return .cancelled }

        let fetchTask = Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return DetachedFetchOutcome.cancelled }
            do {
                let data = try await fetchData(request)
                guard !Task.isCancelled else { return .cancelled }
                guard let parsed = Self.validatedRemoteEntries(
                    from: data,
                    policy: validationPolicy,
                    baselineEntries: baselineEntries,
                    loadBundledEntries: loadBundledEntries
                ) else {
                    return .invalidData
                }

                return .success(entries: parsed, csv: data)
            } catch {
                if Task.isCancelled { return .cancelled }
                return .network(error.localizedDescription)
            }
        }
        // A detached task does not inherit cancellation. Forward the caller's
        // cancel (panic wipe, a newer fetch) so the checks above and the HTTP
        // reader's own cancellation handler can stop a request in flight.
        return await withTaskCancellationHandler {
            await fetchTask.value
        } onCancel: {
            fetchTask.cancel()
        }
    }

    private enum FetchFailure {
        case torNotReady
        case invalidData
        case network(String)
    }

    @MainActor
    private func handleFetchSuccess(entries parsed: [Entry], csv: Data) {
        entries = parsed
        persistCache(csv)
        dependencies.userDefaults.set(dependencies.now(), forKey: lastFetchKey)
        SecureLogger.info("GeoRelayDirectory: refreshed \(parsed.count) relays from remote", category: .nostr)
        isFetching = false
        retryAttempt = 0
        cancelRetry()
        // Let waiters (e.g. location notes stuck in a "no relays" state) retry.
        dependencies.notificationCenter.post(name: .geoRelayDirectoryDidRefresh, object: nil)
    }

    @MainActor
    private func handleFetchFailure(_ reason: FetchFailure) {
        switch reason {
        case .torNotReady:
            SecureLogger.warning("GeoRelayDirectory: Tor not ready; scheduling retry", category: .nostr)
        case .invalidData:
            SecureLogger.warning("GeoRelayDirectory: remote fetch returned invalid data; scheduling retry", category: .nostr)
        case .network(let errorDescription):
            SecureLogger.warning("GeoRelayDirectory: remote fetch failed with error: \(errorDescription)", category: .nostr)
        }
        isFetching = false
        scheduleRetry()
    }

    @MainActor
    private func scheduleRetry() {
        retryAttempt = min(retryAttempt + 1, 10)
        let base = dependencies.retryInitialSeconds
        let maxDelay = dependencies.retryMaxSeconds
        let multiplier = pow(2.0, Double(max(retryAttempt - 1, 0)))
        let calculated = base * multiplier
        let delay = min(maxDelay, max(base, calculated))

        cancelRetry()
        let generation = panicGeneration
        cleanupState.retryTask = Task { [weak self] in
            guard let self else { return }
            await self.dependencies.retrySleep(delay)
            guard !Task.isCancelled, self.panicGeneration == generation else { return }
            await MainActor.run {
                guard !Task.isCancelled, self.panicGeneration == generation else { return }
                self.prefetchIfNeeded(force: true)
            }
        }
    }

    @MainActor
    private func cancelRetry() {
        cleanupState.retryTask?.cancel()
        cleanupState.retryTask = nil
    }

    private func persistCache(_ data: Data) {
        guard let url = dependencies.cacheURL() else { return }
        do {
            try dependencies.writeData(data, url)
        } catch {
            SecureLogger.warning("GeoRelayDirectory: failed to write cache: \(error)", category: .nostr)
        }
    }

    // MARK: - Loading
    private func loadLocalEntries() -> [Entry] {
        Self.loadLocalEntries(
            readData: dependencies.readData,
            cacheURL: dependencies.cacheURL,
            bundledCSVURLs: dependencies.bundledCSVURLs,
            currentDirectoryPath: dependencies.currentDirectoryPath,
            policy: dependencies.validationPolicy
        )
    }

    nonisolated private static func loadLocalEntries(
        readData: @Sendable (URL) -> Data?,
        cacheURL: @Sendable () -> URL?,
        bundledCSVURLs: @Sendable () -> [URL],
        currentDirectoryPath: @Sendable () -> String?,
        policy: GeoRelayDirectoryValidationPolicy
    ) -> [Entry] {
        if let cacheURL = cacheURL(),
           let data = readData(cacheURL),
           let entries = validatedEntries(from: data, policy: policy, minimumEntries: 1) {
            return entries
        }

        if let entries = loadBundledEntries(readData: readData, bundledCSVURLs: bundledCSVURLs, policy: policy) {
            return entries
        }

        if let cwd = currentDirectoryPath(),
           let data = readData(URL(fileURLWithPath: cwd).appendingPathComponent("relays/online_relays_gps.csv")),
           let entries = validatedEntries(from: data, policy: policy, minimumEntries: 1) {
            return entries
        }

        SecureLogger.warning("GeoRelayDirectory: no local CSV found; entries empty", category: .nostr)
        return []
    }

    nonisolated private static func loadBundledEntries(
        readData: @Sendable (URL) -> Data?,
        bundledCSVURLs: @Sendable () -> [URL],
        policy: GeoRelayDirectoryValidationPolicy
    ) -> [Entry]? {
        for url in bundledCSVURLs() {
            if let data = readData(url),
               let entries = validatedEntries(from: data, policy: policy, minimumEntries: 1) {
                return entries
            }
        }
        return nil
    }

    /// Checks a remote list against the current list, then against the bundled
    /// one. The saved list loads before the bundled one, so an app update does
    /// not replace it, and it can be too old to share half of its rows with
    /// today's list. The bundled list is the baseline of a fresh install, so
    /// the second check accepts nothing that a fresh install rejects.
    nonisolated private static func validatedRemoteEntries(
        from data: Data,
        policy: GeoRelayDirectoryValidationPolicy,
        baselineEntries: Set<Entry>,
        loadBundledEntries: () -> [Entry]?
    ) -> [Entry]? {
        func validated(against baseline: Set<Entry>) -> [Entry]? {
            validatedEntries(
                from: data,
                policy: policy,
                minimumEntries: policy.minimumRemoteEntries,
                baselineEntries: baseline
            )
        }
        if let entries = validated(against: baselineEntries) { return entries }
        // No bundled list means no second baseline: an empty one accepts any list.
        return loadBundledEntries().flatMap { validated(against: Set($0)) }
    }

    /// Parses the fixed three-column format as an all-or-nothing trust unit.
    /// One malformed or conflicting row rejects the complete dataset rather
    /// than silently shrinking or partially replacing the current directory.
    nonisolated static func validatedEntries(
        from data: Data,
        policy: GeoRelayDirectoryValidationPolicy,
        minimumEntries: Int,
        baselineEntries: Set<Entry>? = nil
    ) -> [Entry]? {
        guard !data.isEmpty, data.count <= policy.maximumBytes,
              let text = String(data: data, encoding: .utf8),
              !text.hasPrefix("\u{feff}") else {
            return nil
        }

        let lines = text.split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let header = lines.first,
              lines.count - 1 <= policy.maximumRows else {
            return nil
        }

        let headerParts = header
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let supportedHeaders = [
            ["relay url", "latitude", "longitude"],
            ["relay url", "lat", "lon"]
        ]
        guard supportedHeaders.contains(headerParts) else {
            return nil
        }

        var entriesByHost: [String: Entry] = [:]
        entriesByHost.reserveCapacity(min(lines.count, policy.maximumEntries))
        for line in lines.dropFirst() {
            let parts = line
                .split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard parts.count == 3,
                  let host = validatedDirectoryAddress(parts[0]),
                  let latitude = Double(parts[1]), latitude.isFinite,
                  (-90.0...90.0).contains(latitude),
                  let longitude = Double(parts[2]), longitude.isFinite,
                  (-180.0...180.0).contains(longitude) else {
                return nil
            }

            let entry = Entry(host: host, lat: latitude, lon: longitude)
            if let existing = entriesByHost[host], existing != entry {
                // One endpoint cannot truthfully occupy two coordinates. Do
                // not let row ordering choose which location clients trust.
                return nil
            }
            entriesByHost[host] = entry
            guard entriesByHost.count <= policy.maximumEntries else { return nil }
        }

        let parsedEntries = Set(entriesByHost.values)
        guard parsedEntries.count >= minimumEntries else { return nil }

        if let baselineEntries {
            guard (0...1).contains(policy.minimumRetainedFraction) else { return nil }
            let requiredOverlap = Int(
                ceil(Double(baselineEntries.count) * policy.minimumRetainedFraction)
            )
            guard parsedEntries.intersection(baselineEntries).count >= requiredOverlap else {
                return nil
            }
        }

        return parsedEntries.sorted {
            ($0.host, $0.lat, $0.lon) < ($1.host, $1.lat, $1.lon)
        }
    }

    nonisolated private static func isAllowedHostLabelByte(_ byte: UInt8) -> Bool {
        (byte >= 0x61 && byte <= 0x7A) // a-z
            || (byte >= 0x30 && byte <= 0x39) // 0-9
            || byte == 0x2D // '-'
    }

    nonisolated private static func validatedDirectoryAddress(_ rawValue: String) -> String? {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        // Printable ASCII only (0x20...0x7E) — rejects all non-ASCII and control chars.
        for scalar in value.unicodeScalars {
            guard scalar.value >= 0x20 && scalar.value < 0x7F else { return nil }
        }

        var remainder: Substring = value[...]
        if let schemeRange = remainder.range(of: "://") {
            let scheme = remainder[..<schemeRange.lowerBound].lowercased()
            guard scheme == "wss" || scheme == "https" else { return nil }
            remainder = remainder[schemeRange.upperBound...]
        }

        // Reject userinfo, query, fragment, whitespace, and non-root paths.
        if remainder.hasSuffix("/") {
            remainder = remainder.dropLast()
        }
        guard !remainder.isEmpty,
              !remainder.contains("/"),
              !remainder.contains("@"),
              !remainder.contains("?"),
              !remainder.contains("#"),
              !remainder.contains(" ") else {
            return nil
        }

        let hostPart: Substring
        let port: Int?
        if let colonIndex = remainder.firstIndex(of: ":") {
            hostPart = remainder[..<colonIndex]
            let portPart = remainder[remainder.index(after: colonIndex)...]
            guard !portPart.isEmpty,
                  portPart.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let parsedPort = Int(portPart),
                  (1...65_535).contains(parsedPort) else {
                return nil
            }
            port = parsedPort
        } else {
            hostPart = remainder
            port = nil
        }

        let host = hostPart.lowercased()
        guard !host.isEmpty, host.count <= 253,
              !host.hasSuffix("."),
              !NostrProtocol.isDisallowedRemoteHost(host) else {
            return nil
        }

        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
              !labels.allSatisfy({ $0.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }),
              labels.allSatisfy({ label in
                  (1...63).contains(label.count) &&
                  label.first != "-" &&
                  label.last != "-" &&
                  label.utf8.allSatisfy(isAllowedHostLabelByte)
              }) else {
            return nil
        }

        if let port, port != 443 {
            return "\(host):\(port)"
        }
        return host
    }

    // MARK: - Observers & Timers
    private func registerObservers() {
        let center = dependencies.notificationCenter

        let torReady = center.addObserver(
            forName: .TorDidBecomeReady,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                // Only force-refresh on Tor readiness if an earlier fetch failed
                // while Tor was down; avoid re-downloading a fresh 24h CSV from
                // GitHub on every Tor restart.
                self.prefetchIfNeeded(force: self.retryAttempt > 0)
            }
        }
        cleanupState.observers.append(torReady)

        if let activeNotificationName = dependencies.activeNotificationName {
            let didBecomeActive = center.addObserver(
                forName: activeNotificationName,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in
                    self.prefetchIfNeeded()
                }
            }
            cleanupState.observers.append(didBecomeActive)
        }
    }

    private func startRefreshTimer() {
        cleanupState.refreshTimer?.invalidate()
        let interval = dependencies.refreshCheckInterval
        guard interval > 0 else { return }

        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.prefetchIfNeeded()
            }
        }
        timer.tolerance = min(300.0, interval * 0.1)
        cleanupState.refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Panic-wipe hook: stop scheduled retries, clear the last-fetch timestamp,
    /// drop cached geohash lookups from memory, and remove the cached relay CSV
    /// from Application Support.
    func resetForPanic() {
        panicGeneration &+= 1
        cancelRetry()
        cleanupState.fetchTask?.cancel()
        cleanupState.fetchTask = nil
        cleanupState.localLoadTask?.cancel()
        cleanupState.localLoadTask = nil
        isFetching = false
        retryAttempt = 0
        closestRelaysCache.removeAll(keepingCapacity: false)
        dependencies.userDefaults.removeObject(forKey: lastFetchKey)
        if let cacheURL = dependencies.cacheURL() {
            Self.cacheIOQueue.sync {
                try? FileManager.default.removeItem(at: cacheURL)
            }
        }
    }

    var debugRetryAttempt: Int { retryAttempt }
    var debugHasRetryTask: Bool { cleanupState.retryTask != nil }
    var debugObserverCount: Int { cleanupState.observers.count }
    var debugClosestRelaysCacheCount: Int { closestRelaysCache.count }
}
