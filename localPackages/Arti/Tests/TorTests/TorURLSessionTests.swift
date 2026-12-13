import Foundation
import Network
import Testing
@testable import Tor

@Suite("TorURLSession Stream Isolation & TorManager Slow Bootstrap Recovery")
struct TorURLSessionTests {
    @Test func distinctIsolationContextsReturnDistinctEphemeralSessions() {
        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        manager.setProxyMode(useTor: true)

        let contexts = TorURLSession.IsolationContext.allCases + [
            .nostrGeo("9q8yy"),
            .nostrGeo("u4pruyd")
        ]
        #expect(TorURLSession.IsolationContext.allCases.count == 8)
        #expect(TorURLSession.IsolationContext.nostr.socksUsername == "nostr")
        #expect(TorURLSession.IsolationContext.nostrDM.socksUsername == "nostr-dm")
        #expect(TorURLSession.IsolationContext.nostrGeo("9q8yy").socksUsername == "nostr-geo:9q8yy")
        #expect(TorURLSession.IsolationContext.nostrCourier.socksUsername == "nostr-courier")
        #expect(TorURLSession.IsolationContext.nostrGeo(" 9Q8YY ") == .nostrGeo("9q8yy"))

        var seen: [ObjectIdentifier] = []
        for context in contexts {
            let session = manager.session(for: context)
            let id = ObjectIdentifier(session)
            #expect(!seen.contains(id), "Context \(context.rawValue) must have a distinct URLSession")
            seen.append(id)
            // Repeat lookups return the cached session for the same context.
            #expect(manager.session(for: context) === session)
            // Configuration must be ephemeral (no disk caches or shared cookie jars).
            #expect(session.configuration.urlCache == nil)
            #expect(session.configuration.httpCookieAcceptPolicy == .never)
            #expect(session.configuration.httpShouldSetCookies == false)
            #expect(session.configuration.waitsForConnectivity == false)
        }

        // Case/whitespace-normalized geohash context hits the exact same cached session.
        #expect(manager.session(for: .nostrGeo("9Q8YY")) === manager.session(for: .nostrGeo("9q8yy")))
    }

    @Test func geohashContextLRUCapsCachedSessionsAndInvalidatesEvictedSessions() {
        let manager = TorURLSession(
            socksHost: "127.0.0.1",
            socksPort: 39050,
            maxCachedGeoSessions: 3
        )
        manager.setProxyMode(useTor: true)

        let dmSession = manager.session(for: .nostrDM)
        let g1 = manager.session(for: .nostrGeo("9q8yy"))
        let g2 = manager.session(for: .nostrGeo("u4pru"))
        let g3 = manager.session(for: .nostrGeo("dr5ru"))
        #expect(manager.cachedGeohashSessionCount == 3)

        // Touch g1 so g2 becomes least-recently-used.
        #expect(manager.session(for: .nostrGeo("9q8yy")) === g1)

        // Inserting g4 evicts g2 while keeping g1, g3, and static .nostrDM intact.
        let g4 = manager.session(for: .nostrGeo("xn774"))
        #expect(manager.cachedGeohashSessionCount == 3)
        #expect(manager.session(for: .nostrDM) === dmSession)
        #expect(manager.session(for: .nostrGeo("9q8yy")) === g1)
        #expect(manager.session(for: .nostrGeo("dr5ru")) === g3)
        #expect(manager.session(for: .nostrGeo("xn774")) === g4)

        let g2Recreated = manager.session(for: .nostrGeo("u4pru"))
        #expect(g2Recreated !== g2)
        #expect(manager.cachedGeohashSessionCount == 3)

        // Explicit channel-switch eviction removes the active geohash session ("u4pru").
        manager.evictSession(for: .nostrGeo("u4pru"))
        #expect(manager.cachedGeohashSessionCount == 2)
        #expect(manager.session(for: .nostrGeo("u4pru")) !== g2Recreated)

        manager.evictGeohashSessions(keeping: ["xn774"])
        #expect(manager.cachedGeohashSessionCount == 1)
        #expect(manager.session(for: .nostrGeo("xn774")) === g4)
    }

    @Test func activeGeohashContextsArePreservedBeyondLRUCapWhileIdleSessionsAreBounded() {
        let manager = TorURLSession(
            socksHost: "127.0.0.1",
            socksPort: 39050,
            maxCachedGeoSessions: 3
        )
        manager.setProxyMode(useTor: true)

        let activeGeohashes = ["9q8y0", "9q8y1", "9q8y2", "9q8y3", "9q8y4"]
        var activeSessions: [String: URLSession] = [:]
        for geohash in activeGeohashes {
            let context = TorURLSession.IsolationContext.nostrGeo(geohash)
            manager.markContextActive(context)
            activeSessions[geohash] = manager.session(for: context)
        }

        // All 5 active geohash sessions stay alive even though 5 > maxCachedGeoSessions (3).
        #expect(manager.activeGeohashContextCount == 5)
        #expect(manager.cachedGeohashSessionCount == 5)
        for geohash in activeGeohashes {
            #expect(manager.session(for: .nostrGeo(geohash)) === activeSessions[geohash])
        }

        // Idle sessions still evict one another while active sessions remain untouched.
        let idle1 = manager.session(for: .nostrGeo("u4pr0"))
        #expect(manager.cachedGeohashSessionCount == 6)
        let idle2 = manager.session(for: .nostrGeo("u4pr1"))
        #expect(manager.cachedGeohashSessionCount == 6)
        for geohash in activeGeohashes {
            #expect(manager.session(for: .nostrGeo(geohash)) === activeSessions[geohash])
        }
        // `idle1` was evicted when `idle2` arrived, so requesting it again creates a new session.
        let idle1Recreated = manager.session(for: .nostrGeo("u4pr0"))
        #expect(idle1Recreated !== idle1)
        #expect(manager.session(for: .nostrGeo("u4pr1")) !== idle2)

        // Refcounting: a second markContextActive requires a matching markContextIdle.
        manager.markContextActive(.nostrGeo("9q8y0"))
        manager.markContextIdle(.nostrGeo("9q8y0"))
        #expect(manager.activeGeohashContextCount == 5)
        #expect(manager.session(for: .nostrGeo("9q8y0")) === activeSessions["9q8y0"])

        // Releasing active holds immediately trims excess idle sessions back to the LRU cap.
        manager.markContextIdle(.nostrGeo("9q8y0"))
        manager.markContextIdle(.nostrGeo("9q8y1"))
        manager.markContextIdle(.nostrGeo("9q8y2"))
        #expect(manager.activeGeohashContextCount == 2)
        #expect(manager.cachedGeohashSessionCount == 3)
        #expect(manager.session(for: .nostrGeo("9q8y3")) === activeSessions["9q8y3"])
        #expect(manager.session(for: .nostrGeo("9q8y4")) === activeSessions["9q8y4"])

        manager.markContextIdle(.nostrGeo("9q8y3"))
        manager.markContextIdle(.nostrGeo("9q8y4"))
        #expect(manager.activeGeohashContextCount == 0)
        #expect(manager.cachedGeohashSessionCount == 3)
    }

    @Test func rebuildRotatesEpochNonceAndInvalidatesCachedSessions() {
        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        manager.setProxyMode(useTor: true)

        let initialEpoch = manager.currentEpochNonce
        let initialDM = manager.session(for: .nostrDM)
        let initialGeo = manager.session(for: .nostrGeo("9q8yy"))
        let initialCourier = manager.session(for: .nostrCourier)
        let initialBlossom = manager.session(for: .blossom)
        #expect(manager.cachedGeohashSessionCount == 1)

        manager.rebuild()

        #expect(manager.cachedGeohashSessionCount == 0)
        let rotatedEpoch = manager.currentEpochNonce
        let rebuiltDM = manager.session(for: .nostrDM)
        let rebuiltGeo = manager.session(for: .nostrGeo("9q8yy"))
        let rebuiltCourier = manager.session(for: .nostrCourier)
        let rebuiltBlossom = manager.session(for: .blossom)

        #expect(rotatedEpoch != initialEpoch)
        #expect(rebuiltDM !== initialDM)
        #expect(rebuiltGeo !== initialGeo)
        #expect(rebuiltCourier !== initialCourier)
        #expect(rebuiltBlossom !== initialBlossom)
    }

    @Test func togglingProxyModeRebuildsAndRotatesEpoch() {
        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        manager.setProxyMode(useTor: true)
        let torEpoch = manager.currentEpochNonce
        let torSession = manager.session(for: .cashu)

        manager.setProxyMode(useTor: false)
        let directEpoch = manager.currentEpochNonce
        let directSession = manager.session(for: .cashu)

        #expect(directEpoch != torEpoch)
        #expect(directSession !== torSession)
    }

    @Test func rotateSessionRotatesTargetContextCircuitPasswordWithoutDisturbingPeers() {
        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        manager.setProxyMode(useTor: true)

        let initialEpoch = manager.currentEpochNonce
        let dmBefore = manager.session(for: .nostrDM)
        let courierBefore = manager.session(for: .nostrCourier)
        let geoBefore = manager.session(for: .nostrGeo("9q8yy"))

        #expect(manager.currentPassword(for: .nostrDM) == initialEpoch)
        #expect(manager.currentPassword(for: .nostrCourier) == initialEpoch)

        manager.rotateSession(for: .nostrDM)

        let dmAfter = manager.session(for: .nostrDM)
        let rotatedPassword = manager.currentPassword(for: .nostrDM)
        #expect(dmAfter !== dmBefore)
        #expect(rotatedPassword != initialEpoch)
        #expect(manager.session(for: .nostrCourier) === courierBefore)
        #expect(manager.currentPassword(for: .nostrCourier) == initialEpoch)
        #expect(manager.session(for: .nostrGeo("9q8yy")) === geoBefore)

        // A second rotation advances the password again so consecutive retries get distinct circuits.
        manager.rotateSession(for: .nostrDM)
        #expect(manager.currentPassword(for: .nostrDM) != rotatedPassword)

        // Full rebuild clears per-context generation suffixes under the fresh epoch.
        manager.rebuild()
        #expect(manager.currentPassword(for: .nostrDM) == manager.currentEpochNonce)
    }

    @Test @MainActor
    func slowColdBootstrapPastInitialDeadlinesRecoversLiveArtiAutomatically() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-slow-cold-boot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        final class SlowRuntimeBox: @unchecked Sendable {
            private let lock = NSLock()
            var running = false
            var progress: Int32 = 25
            var socksUp = false
            var startCalls = 0

            func recordStart() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                startCalls += 1
                running = true
                return 0
            }

            func recordStop() -> Int32 {
                lock.lock()
                defer { lock.unlock() }
                running = false
                progress = 0
                socksUp = false
                return 0
            }

            func snapshot() -> (running: Bool, progress: Int32, socksUp: Bool, startCalls: Int) {
                lock.lock()
                defer { lock.unlock() }
                return (running, progress, socksUp, startCalls)
            }

            func completeBootstrap() {
                lock.lock()
                progress = 100
                socksUp = true
                lock.unlock()
            }
        }

        let box = SlowRuntimeBox()
        let runtime = ArtiRuntime(
            start: { _, _ in box.recordStart() },
            stop: { box.recordStop() },
            isRunning: { box.snapshot().running ? 1 : 0 },
            bootstrapProgress: { box.snapshot().progress },
            bootstrapSummary: { box.snapshot().progress >= 100 ? "Ready" : "Downloading consensus" },
            probeSocks: { _ in box.snapshot().socksUp },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 0.05,
            socksProbeTimeout: 0.06,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 5_000_000
        )

        let manager = TorManager(runtime: runtime)
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()

        let stalled = await waitUntilMainActor {
            manager.bootstrapDidStall && !manager.isStarting && !manager.isReady
        }
        #expect(stalled)

        // Simulate live Rust Arti completing consensus download AFTER both
        // initial deadlines (bootstrapTimeout & socksProbeTimeout) expired.
        box.completeBootstrap()

        let recovered = await waitUntilMainActor {
            manager.isReady && !manager.bootstrapDidStall
        }
        #expect(recovered)
        #expect(box.snapshot().startCalls == 1)
    }

    @Test @MainActor func restartWaitsForReapingAndKeepsRemediationForRetry() async throws {
        final class Reaper: @unchecked Sendable {
            private let lock = NSLock()
            private var running = false
            private var stopBlocked = true
            private var starts = 0

            func start() -> Int32 { lock.withLock { starts += 1; running = true; return 0 } }
            func stop() -> Int32 { lock.withLock { if !stopBlocked { running = false }; return 0 } }
            func finishReaping() { lock.withLock { stopBlocked = false; running = false } }
            var isRunning: Bool { lock.withLock { running } }
            var startCount: Int { lock.withLock { starts } }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let marker = root.appendingPathComponent("old-state")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data([1]).write(to: marker)
        let reaper = Reaper()
        let runtime = ArtiRuntime(
            start: { _, _ in reaper.start() }, stop: { reaper.stop() },
            isRunning: { reaper.isRunning ? 1 : 0 }, bootstrapProgress: { 100 },
            bootstrapSummary: { "Ready" }, probeSocks: { _ in true },
            dataDirectoryURL: { root }, bootstrapTimeout: 0.1, socksProbeTimeout: 0.1,
            pollIntervalNanoseconds: 1_000_000, stopPollIntervalNanoseconds: 1_000_000
        )
        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.startIfNeeded()
        try #require(await waitUntilMainActor { manager.isReady })
        manager.retryBootstrap(clearState: true)
        try #require(await waitUntilMainActor { manager.bootstrapDidStall && !manager.isStarting })
        #expect(reaper.startCount == 1)
        #expect(FileManager.default.fileExists(atPath: marker.path))

        reaper.finishReaping()
        manager.retryBootstrap()
        try #require(await waitUntilMainActor { manager.isReady && reaper.startCount == 2 })
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        manager.shutdownCompletely()
    }

}

@MainActor
private func waitUntilMainActor(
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
