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
        #expect(TorURLSession.IsolationContext.allCases.count == 13)
        #expect(TorURLSession.IsolationContext.nostr.socksUsername == "nostr")
        #expect(TorURLSession.IsolationContext.nostrDM.socksUsername == "nostr-dm")
        #expect(TorURLSession.IsolationContext.nostrFeed.socksUsername == "nostr-feed")
        #expect(TorURLSession.IsolationContext.nostrGeo("9q8yy").socksUsername == "nostr-geo:9q8yy")
        #expect(TorURLSession.IsolationContext.nostrCourier.socksUsername == "nostr-courier")
        #expect(TorURLSession.IsolationContext.blossom.socksUsername == "blossom")
        #expect(TorURLSession.IsolationContext.blossomPublicUpload.socksUsername == "blossom-public-upload")
        #expect(TorURLSession.IsolationContext.blossomPublicDownload.socksUsername == "blossom-public-download")
        #expect(TorURLSession.IsolationContext.blossomEncryptedUpload.socksUsername == "blossom-encrypted-upload")
        #expect(TorURLSession.IsolationContext.blossomEncryptedDownload.socksUsername == "blossom-encrypted-download")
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

    @Test func blossomGeoUploadsUseOneCircuitPerCell() {
        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        manager.setProxyMode(useTor: true)
        typealias Context = TorURLSession.IsolationContext

        #expect(Context.blossomGeoUpload("9q8yy").socksUsername == "blossom-geo-upload:9q8yy")
        #expect(Context.blossomGeoUpload("u4pru").socksUsername == "blossom-geo-upload:u4pru")
        #expect(Context.blossomGeoUpload("").socksUsername == "blossom-geo-upload")

        // The same cell reuses its session, also when the case differs.
        let cell = manager.session(for: .blossomGeoUpload("9q8yy"))
        #expect(manager.session(for: .blossomGeoUpload(" 9Q8YY ")) === cell)

        // Another cell, the public handle and the Nostr traffic of the same
        // cell never share that session.
        #expect(manager.session(for: .blossomGeoUpload("u4pru")) !== cell)
        #expect(manager.session(for: .blossomPublicUpload) !== cell)
        #expect(manager.session(for: .nostrGeo("9q8yy")) !== cell)

        // Leaving a Nostr channel does not touch the upload session of its cell.
        manager.evictSession(for: .nostrGeo("9q8yy"))
        #expect(manager.session(for: .blossomGeoUpload("9q8yy")) === cell)
        manager.evictGeohashSessions(keeping: ["9q8yy"])
        #expect(manager.session(for: .blossomGeoUpload("9q8yy")) === cell)
        #expect(manager.cachedGeohashSessionCount == 1)
    }

    @Test func blossomGeoUploadsAndLiveNostrSessionsDoNotEvictEachOther() {
        let manager = TorURLSession(
            socksHost: "127.0.0.1",
            socksPort: 39050,
            maxCachedGeoSessions: 2
        )
        manager.setProxyMode(useTor: true)

        let liveGeohashes = ["9q8y0", "9q8y1"]
        var liveSessions: [String: URLSession] = [:]
        for geohash in liveGeohashes {
            manager.markContextActive(.nostrGeo(geohash))
            liveSessions[geohash] = manager.session(for: .nostrGeo(geohash))
        }

        // Uploads from many cells fill the cache past its limit.
        for geohash in ["u4pr0", "u4pr1", "u4pr2"] {
            manager.markContextActive(.blossomGeoUpload(geohash))
            let upload = manager.session(for: .blossomGeoUpload(geohash))
            _ = manager.session(for: .nostrGeo("dr5ru"))
            #expect(manager.session(for: .blossomGeoUpload(geohash)) === upload)
            manager.markContextIdle(.blossomGeoUpload(geohash))
        }

        for geohash in liveGeohashes {
            #expect(manager.session(for: .nostrGeo(geohash)) === liveSessions[geohash])
        }
        #expect(manager.cachedGeohashSessionCount == 2)
    }

    @Test func rebuildRotatesEpochNonceAndInvalidatesCachedSessions() {
        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        manager.setProxyMode(useTor: true)

        let initialEpoch = manager.currentEpochNonce
        let initialDM = manager.session(for: .nostrDM)
        let initialGeo = manager.session(for: .nostrGeo("9q8yy"))
        let initialCourier = manager.session(for: .nostrCourier)
        let initialBlossom = manager.session(for: .blossom)
        let initialBlossomPublicUpload = manager.session(for: .blossomPublicUpload)
        let initialBlossomPublicDownload = manager.session(for: .blossomPublicDownload)
        let initialBlossomEncryptedUpload = manager.session(for: .blossomEncryptedUpload)
        let initialBlossomEncryptedDownload = manager.session(for: .blossomEncryptedDownload)
        #expect(manager.cachedGeohashSessionCount == 1)

        manager.rebuild()

        #expect(manager.cachedGeohashSessionCount == 0)
        let rotatedEpoch = manager.currentEpochNonce
        let rebuiltDM = manager.session(for: .nostrDM)
        let rebuiltGeo = manager.session(for: .nostrGeo("9q8yy"))
        let rebuiltCourier = manager.session(for: .nostrCourier)
        let rebuiltBlossom = manager.session(for: .blossom)
        let rebuiltBlossomPublicUpload = manager.session(for: .blossomPublicUpload)
        let rebuiltBlossomPublicDownload = manager.session(for: .blossomPublicDownload)
        let rebuiltBlossomEncryptedUpload = manager.session(for: .blossomEncryptedUpload)
        let rebuiltBlossomEncryptedDownload = manager.session(for: .blossomEncryptedDownload)

        #expect(rotatedEpoch != initialEpoch)
        #expect(rebuiltDM !== initialDM)
        #expect(rebuiltGeo !== initialGeo)
        #expect(rebuiltCourier !== initialCourier)
        #expect(rebuiltBlossom !== initialBlossom)
        #expect(rebuiltBlossomPublicUpload !== initialBlossomPublicUpload)
        #expect(rebuiltBlossomPublicDownload !== initialBlossomPublicDownload)
        #expect(rebuiltBlossomEncryptedUpload !== initialBlossomEncryptedUpload)
        #expect(rebuiltBlossomEncryptedDownload !== initialBlossomEncryptedDownload)
    }

    @Test func rebuildPreservesActiveGeohashContextHoldsAcrossSessionInvalidation() {
        let manager = TorURLSession(
            socksHost: "127.0.0.1",
            socksPort: 39050,
            maxCachedGeoSessions: 3
        )
        manager.setProxyMode(useTor: true)

        let activeGeohashes = ["9q8y0", "9q8y1", "9q8y2", "9q8y3", "9q8y4"]
        var initialSessions: [String: URLSession] = [:]
        for geohash in activeGeohashes {
            let context = TorURLSession.IsolationContext.nostrGeo(geohash)
            manager.markContextActive(context)
            initialSessions[geohash] = manager.session(for: context)
        }
        #expect(manager.activeGeohashContextCount == 5)
        #expect(manager.cachedGeohashSessionCount == 5)

        manager.rebuild()

        // Cached URLSessions are cleared and rotated, while caller-owned active holds survive.
        #expect(manager.cachedGeohashSessionCount == 0)
        #expect(manager.activeGeohashContextCount == 5)

        var rebuiltSessions: [String: URLSession] = [:]
        for geohash in activeGeohashes {
            let context = TorURLSession.IsolationContext.nostrGeo(geohash)
            let rebuilt = manager.session(for: context)
            #expect(rebuilt !== initialSessions[geohash])
            rebuiltSessions[geohash] = rebuilt
        }
        #expect(manager.cachedGeohashSessionCount == 5)
        for geohash in activeGeohashes {
            #expect(manager.session(for: .nostrGeo(geohash)) === rebuiltSessions[geohash])
        }

        // Releasing active holds trims excess sessions back to the LRU cap.
        for geohash in activeGeohashes {
            manager.markContextIdle(.nostrGeo(geohash))
        }
        #expect(manager.activeGeohashContextCount == 0)
        #expect(manager.cachedGeohashSessionCount == 3)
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

    @Test func normalizedHeadersAreAppliedToTorAndDirectSessions() {
        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        defer { manager.rebuild() }
        manager.setProxyMode(useTor: true)

        let contexts = TorURLSession.IsolationContext.allCases + [
            .nostrGeo("9q8yy"),
            .nostrGeo("u4pruyd")
        ]
        for context in contexts {
            let headers = manager.session(for: context).configuration.httpAdditionalHeaders
            #expect(headers?["User-Agent"] as? String == "bitchat")
            #expect(headers?["Accept-Language"] as? String == "en-US,en;q=0.9")
            #expect(headers?.count == 2)
        }

        manager.rotateSession(for: .nostrDM)
        let rotatedHeaders = manager.session(for: .nostrDM).configuration.httpAdditionalHeaders
        #expect(rotatedHeaders?["User-Agent"] as? String == "bitchat")
        #expect(rotatedHeaders?["Accept-Language"] as? String == "en-US,en;q=0.9")

        manager.rebuild()
        let rebuiltHeaders = manager.session(for: .directory).configuration.httpAdditionalHeaders
        #expect(rebuiltHeaders?["User-Agent"] as? String == "bitchat")
        #expect(rebuiltHeaders?["Accept-Language"] as? String == "en-US,en;q=0.9")

        manager.setProxyMode(useTor: false)
        for context in [TorURLSession.IsolationContext.defaultContext, .nostrDM] {
            let cfg = manager.session(for: context).configuration
            #expect(cfg.urlCache == nil)
            #expect(cfg.httpCookieAcceptPolicy == .never)
            #expect(cfg.httpShouldSetCookies == false)
            #expect(cfg.waitsForConnectivity == true)
            #expect(cfg.httpAdditionalHeaders?["User-Agent"] as? String == "bitchat")
            #expect(cfg.httpAdditionalHeaders?["Accept-Language"] as? String == "en-US,en;q=0.9")
            #expect(cfg.httpAdditionalHeaders?.count == 2)
        }
    }

    @Test func torAndDirectSessionsTransmitNormalizedHeadersOnHTTPAndWebSocket() async throws {
        let (socksListener, socksBox) = try startHeaderProbeListener(socks5: true)
        defer { socksListener.cancel() }
        let (directListener, directBox) = try startHeaderProbeListener(socks5: false)
        defer { directListener.cancel() }

        let listenersReady = await waitUntilHeaderProbe {
            socksBox.currentPort() != nil && directBox.currentPort() != nil
        }
        try #require(listenersReady)
        let socksPort = try #require(socksBox.currentPort())
        let directPort = try #require(directBox.currentPort())

        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: Int(socksPort))
        defer { manager.rebuild() }
        manager.setProxyMode(useTor: true)

        let torHTTPURL = try #require(URL(string: "http://example.invalid/test"))
        let torHTTP = manager.session(for: .nostrDM).dataTask(with: URLRequest(url: torHTTPURL))
        torHTTP.resume()
        let torHTTPCaptured = await waitUntilHeaderProbe { socksBox.snapshotRequests().count >= 1 }
        torHTTP.cancel()
        try #require(torHTTPCaptured)

        let torWSURL = try #require(URL(string: "ws://example.invalid/ws"))
        let torWS = manager.session(for: .nostrGeo("9q8yy")).webSocketTask(with: torWSURL)
        torWS.resume()
        let torWSCaptured = await waitUntilHeaderProbe { socksBox.snapshotRequests().count >= 2 }
        torWS.cancel(with: .goingAway, reason: nil)
        try #require(torWSCaptured)

        manager.setProxyMode(useTor: false)

        let directHTTPURL = try #require(URL(string: "http://127.0.0.1:\(directPort)/test"))
        let directHTTP = manager.session(for: .defaultContext).dataTask(with: URLRequest(url: directHTTPURL))
        directHTTP.resume()
        let directHTTPCaptured = await waitUntilHeaderProbe { directBox.snapshotRequests().count >= 1 }
        directHTTP.cancel()
        try #require(directHTTPCaptured)

        let directWSURL = try #require(URL(string: "ws://127.0.0.1:\(directPort)/ws"))
        let directWS = manager.session(for: .nostrDM).webSocketTask(with: directWSURL)
        directWS.resume()
        let directWSCaptured = await waitUntilHeaderProbe { directBox.snapshotRequests().count >= 2 }
        directWS.cancel(with: .goingAway, reason: nil)
        try #require(directWSCaptured)

        let allCaptured = socksBox.snapshotRequests() + directBox.snapshotRequests()
        #expect(allCaptured.count == 4)
        for raw in allCaptured {
            let headers = parseHTTPHeaderFields(from: raw)
            #expect(headers["user-agent"] == ["bitchat"])
            #expect(headers["accept-language"] == ["en-US,en;q=0.9"])
            #expect(!raw.contains("CFNetwork"))
            #expect(!raw.contains("Darwin"))
        }
    }

    @Test func atomicDataAndWebSocketTaskCreationSurvivesConcurrentInvalidation() async throws {
        final class CompletionTracker: NSObject, URLSessionDataDelegate, @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            private var completed = false

            func waitForCompletion() async {
                await withCheckedContinuation { cont in
                    lock.lock()
                    if completed {
                        lock.unlock()
                        cont.resume()
                        return
                    }
                    continuation = cont
                    lock.unlock()
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                _ = session
                _ = task
                _ = error
                lock.lock()
                guard !completed else {
                    lock.unlock()
                    return
                }
                completed = true
                let cont = continuation
                continuation = nil
                lock.unlock()
                cont?.resume()
            }
        }

        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 1, maxCachedGeoSessions: 2)
        defer { manager.rebuild() }

        let httpURL = try #require(URL(string: "https://127.0.0.1:1/health"))
        let wsURL = try #require(URL(string: "wss://127.0.0.1:1/ws"))
        var request = URLRequest(url: httpURL)
        request.timeoutInterval = 2

        let contexts: [TorURLSession.IsolationContext] = [
            .directory,
            .nostrDM,
            .nostrGeo("9q8yy"),
            .nostrGeo("u4pru"),
            .nostrGeo("dr5ru"),
            .push
        ]

        let invalidator = Task.detached {
            for step in 0..<80 {
                switch step % 5 {
                case 0:
                    manager.rebuild()
                case 1:
                    manager.rotateSession(for: .directory)
                case 2:
                    manager.evictSession(for: .nostrGeo("9q8yy"))
                case 3:
                    manager.evictGeohashSessions()
                default:
                    manager.setProxyMode(useTor: step.isMultiple(of: 2))
                }
                await Task.yield()
            }
        }

        let completedCount = await withTaskGroup(of: Int.self, returning: Int.self) { group in
            for i in 0..<60 {
                let context = contexts[i % contexts.count]
                let req = request
                group.addTask {
                    let tracker = CompletionTracker()
                    let dataTask = manager.dataTask(for: context, with: req, delegate: tracker)
                    dataTask.resume()
                    let wsTask = manager.webSocketTask(for: context, with: wsURL)
                    wsTask.cancel(with: .goingAway, reason: nil)
                    dataTask.cancel()
                    await tracker.waitForCompletion()
                    return 1
                }
            }
            var total = 0
            for await value in group {
                total += value
            }
            return total
        }

        await invalidator.value
        #expect(completedCount == 60)
    }

    @Test func torOnlyDataTaskFailsClosedInDirectModeAndCreatesTaskUnderTor() throws {
        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 1)
        defer { manager.rebuild() }

        let request = URLRequest(url: try #require(URL(string: "https://127.0.0.1:1/revoke")))

        manager.setProxyMode(useTor: true)
        let torTask = manager.torOnlyDataTask(for: .push, with: request)
        #expect(torTask != nil)
        torTask?.cancel()

        manager.setProxyMode(useTor: false)
        let directTask = manager.torOnlyDataTask(for: .push, with: request)
        #expect(directTask == nil)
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

    @Test func configureProxyUpdatesPortAndAuthSecretAndTransmitsPrefixedPassword() async throws {
        let (socksListener, socksBox) = try startHeaderProbeListener(socks5: true)
        defer { socksListener.cancel() }

        let listenerReady = await waitUntilHeaderProbe { socksBox.currentPort() != nil }
        try #require(listenerReady)
        let boundPort = try #require(socksBox.currentPort())

        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        defer { manager.rebuild() }
        manager.setProxyMode(useTor: true)
        #expect(manager.socksPort == 39050)
        #expect(manager.socksAuthSecret == nil)

        let sessionBefore = manager.session(for: .nostrDM)
        let secret = "0123456789abcdef0123456789abcdef"
        manager.configureProxy(port: boundPort, authSecret: secret)

        #expect(manager.socksPort == boundPort)
        #expect(manager.socksAuthSecret != nil)
        let sessionAfter = manager.session(for: .nostrDM)
        #expect(sessionAfter !== sessionBefore)

        // Calling configureProxy with unchanged port & secret is an idempotent no-op.
        manager.configureProxy(port: boundPort, authSecret: secret)
        #expect(manager.session(for: .nostrDM) === sessionAfter)

        let expectedEpoch1 = manager.currentEpochNonce
        #expect(manager.currentPassword(for: .nostrDM) == "\(secret):\(expectedEpoch1)")

        let url = try #require(URL(string: "http://example.invalid/auth-probe"))
        let task1 = manager.session(for: .nostrDM).dataTask(with: URLRequest(url: url))
        task1.resume()
        let firstCaptured = await waitUntilHeaderProbe { socksBox.snapshotCredentials().count >= 1 }
        task1.cancel()
        try #require(firstCaptured)

        // Per-context rotation keeps `<secret>:` prefix while advancing the suffix.
        manager.rotateSession(for: .nostrDM)
        let expectedRotated = manager.currentPassword(for: .nostrDM)
        #expect(expectedRotated == "\(secret):\(expectedEpoch1)-1")

        let task2 = manager.session(for: .nostrDM).dataTask(with: URLRequest(url: url))
        task2.resume()
        let secondCaptured = await waitUntilHeaderProbe { socksBox.snapshotCredentials().count >= 2 }
        task2.cancel()
        try #require(secondCaptured)

        // Full rebuild preserves live bound port and auth secret while rotating the epoch.
        manager.rebuild()
        #expect(manager.socksPort == boundPort)
        #expect(manager.socksAuthSecret != nil)
        let expectedEpoch2 = manager.currentEpochNonce
        #expect(expectedEpoch2 != expectedEpoch1)
        #expect(manager.currentPassword(for: .nostrDM) == "\(secret):\(expectedEpoch2)")

        let creds = socksBox.snapshotCredentials()
        #expect(creds.count >= 2)
        #expect(creds[0].username == "nostr-dm")
        #expect(creds[0].password == "\(secret):\(expectedEpoch1)")
        #expect(creds[1].username == "nostr-dm")
        #expect(creds[1].password == expectedRotated)
    }

    @Test @MainActor
    func torManagerWiresEphemeralBoundPortAndPerRunAuthSecretToTorURLSession() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("arti-auth-ephemeral-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        final class AuthRuntimeState: @unchecked Sendable {
            private let lock = NSLock()
            var running = false
            var progress: Int32 = 0
            var boundPort: Int32 = 0
            var startRequests: [(port: UInt16, secret: String)] = []
            var probedPorts: [Int] = []

            func startAuth(port: UInt16, secret: String) -> Int32 {
                lock.withLock {
                    startRequests.append((port, secret))
                    running = true
                    progress = 50
                    boundPort = 0
                    return 0
                }
            }

            func stop() -> Int32 {
                lock.withLock {
                    running = false
                    progress = 0
                    boundPort = 0
                    return 0
                }
            }

            func finishBind(port: UInt16) {
                lock.withLock {
                    boundPort = Int32(port)
                    progress = 100
                }
            }

            func recordProbe(port: Int) -> Bool {
                lock.withLock {
                    probedPorts.append(port)
                    return boundPort > 0 && port == Int(boundPort)
                }
            }

            func snapshot() -> (running: Bool, progress: Int32, boundPort: Int32, starts: [(port: UInt16, secret: String)], probes: [Int]) {
                lock.withLock {
                    (running: running, progress: progress, boundPort: boundPort, starts: startRequests, probes: probedPorts)
                }
            }
        }

        let state = AuthRuntimeState()
        let torSession = TorURLSession(socksHost: "127.0.0.1", socksPort: 39050)
        defer { torSession.rebuild() }

        let runtime = ArtiRuntime(
            start: { _, _ in -99 },
            stop: { state.stop() },
            isRunning: { state.snapshot().running ? 1 : 0 },
            bootstrapProgress: { state.snapshot().progress },
            bootstrapSummary: { state.snapshot().progress >= 100 ? "Ready" : "Bootstrapping" },
            probeSocks: { port in state.recordProbe(port: port) },
            dataDirectoryURL: { tempDir },
            bootstrapTimeout: 2.0,
            socksProbeTimeout: 2.0,
            pollIntervalNanoseconds: 10_000_000,
            stopPollIntervalNanoseconds: 5_000_000,
            rebuildURLSession: { torSession.rebuild() },
            startAuthenticated: { _, port, secret in state.startAuth(port: port, secret: secret) },
            boundPort: { state.snapshot().boundPort },
            requestedSocksPort: 0,
            configureURLSession: { port, secret in
                torSession.configureProxy(port: port, authSecret: secret)
            }
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        manager.setAutoStartAllowed(true)
        manager.setAppForeground(true)
        manager.startIfNeeded()

        // Wait for startAuthenticated to run while boundPort is still 0.
        try #require(await waitUntilMainActor { state.snapshot().starts.count == 1 })
        try? await Task.sleep(nanoseconds: 40_000_000)
        #expect(!manager.isReady)
        #expect(!state.snapshot().probes.contains(0))

        // Simulate Arti finishing bootstrap and binding ephemeral port 54321.
        state.finishBind(port: 54321)
        try #require(await waitUntilMainActor { manager.isReady })

        let firstStart = try #require(state.snapshot().starts.first)
        #expect(firstStart.port == 0)
        #expect(firstStart.secret.count == 32)
        #expect(firstStart.secret.allSatisfy { $0.isHexDigit })
        #expect(manager.socksPort == 54321)
        #expect(manager.socksAuthSecret == firstStart.secret)
        #expect(torSession.socksPort == 54321)
        #expect(torSession.currentPassword(for: .nostrDM).hasPrefix("\(firstStart.secret):"))

        // Restart must generate a fresh auth secret and pick up the newly bound ephemeral port.
        manager.ensureRunningOnForeground(forceRestart: true)
        try #require(await waitUntilMainActor { state.snapshot().starts.count == 2 })
        state.finishBind(port: 54322)
        try #require(await waitUntilMainActor { manager.isReady && manager.socksPort == 54322 })

        let secondStart = try #require(state.snapshot().starts.last)
        #expect(secondStart.port == 0)
        #expect(secondStart.secret.count == 32)
        #expect(secondStart.secret != firstStart.secret)
        #expect(manager.socksAuthSecret == secondStart.secret)
        #expect(torSession.socksPort == 54322)
        #expect(torSession.currentPassword(for: .nostrDM).hasPrefix("\(secondStart.secret):"))

        manager.shutdownCompletely()
    }

    @Test @MainActor func panicWipeAndStartupRemoveLegacyCTorDirectories() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("arti-legacy-test-\(UUID().uuidString)", isDirectory: true)
        let artiDir = sandbox.appendingPathComponent("arti", isDirectory: true)
        let legacyAppSupportTor = sandbox.appendingPathComponent("tor", isDirectory: true)
        let legacyCacheTor = sandbox.appendingPathComponent("cache-tor", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        try FileManager.default.createDirectory(at: artiDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyAppSupportTor, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyCacheTor, withIntermediateDirectories: true)
        try Data([0xAA]).write(to: artiDir.appendingPathComponent("state"))
        try Data([0xBB]).write(to: legacyAppSupportTor.appendingPathComponent("cached-microdescs"))
        try Data([0xCC]).write(to: legacyCacheTor.appendingPathComponent("cached-certs"))

        let runtime = ArtiRuntime(
            start: { _, _ in 0 },
            stop: { 0 },
            isRunning: { 0 },
            bootstrapProgress: { 100 },
            bootstrapSummary: { "Ready" },
            probeSocks: { _ in true },
            dataDirectoryURL: { artiDir },
            legacyCTorDirectoryURLs: { [legacyAppSupportTor, legacyCacheTor] },
            bootstrapTimeout: 0.1,
            socksProbeTimeout: 0.1,
            pollIntervalNanoseconds: 1_000_000,
            stopPollIntervalNanoseconds: 1_000_000
        )

        let manager = TorManager(runtime: runtime, notificationCenter: NotificationCenter())
        #expect(manager.wipeStateDirectoryForPanic())
        #expect(!FileManager.default.fileExists(atPath: artiDir.path))
        #expect(!FileManager.default.fileExists(atPath: legacyAppSupportTor.path))
        #expect(!FileManager.default.fileExists(atPath: legacyCacheTor.path))

        // Recreate legacy dirs and verify normal startup also reclaims them.
        try FileManager.default.createDirectory(at: legacyAppSupportTor, withIntermediateDirectories: true)
        try Data([0xDD]).write(to: legacyAppSupportTor.appendingPathComponent("state"))
        manager.setAutoStartAllowed(true)
        manager.startIfNeeded()
        try #require(await waitUntilMainActor { !FileManager.default.fileExists(atPath: legacyAppSupportTor.path) })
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

private final class HeaderProbeCaptureBox: @unchecked Sendable {
    struct Credential: Equatable, Sendable {
        let username: String
        let password: String
    }

    private let lock = NSLock()
    private var port: UInt16?
    private var requests: [String] = []
    private var credentials: [Credential] = []

    func setPort(_ port: UInt16) {
        lock.lock()
        self.port = port
        lock.unlock()
    }

    func currentPort() -> UInt16? {
        lock.lock()
        defer { lock.unlock() }
        return port
    }

    func appendRequest(_ raw: String) {
        lock.lock()
        requests.append(raw)
        lock.unlock()
    }

    func snapshotRequests() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func appendCredential(username: String, password: String) {
        lock.lock()
        credentials.append(Credential(username: username, password: password))
        lock.unlock()
    }

    func snapshotCredentials() -> [Credential] {
        lock.lock()
        defer { lock.unlock() }
        return credentials
    }
}

private func receiveAtLeast(
    _ count: Int,
    on conn: NWConnection,
    buffer: Data = Data(),
    completion: @escaping @Sendable (Data?) -> Void
) {
    if buffer.count >= count {
        completion(buffer)
        return
    }
    conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { chunk, _, isComplete, err in
        guard err == nil else {
            completion(nil)
            return
        }
        var next = buffer
        if let chunk {
            next.append(chunk)
        }
        if next.count >= count {
            completion(next)
            return
        }
        if isComplete || chunk == nil || chunk?.isEmpty == true {
            completion(nil)
            return
        }
        receiveAtLeast(count, on: conn, buffer: next, completion: completion)
    }
}

private func receiveUntilHeaderEnd(
    on conn: NWConnection,
    buffer: Data = Data(),
    completion: @escaping @Sendable (Data?) -> Void
) {
    let terminator = Data("\r\n\r\n".utf8)
    if buffer.range(of: terminator) != nil {
        completion(buffer)
        return
    }
    conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { chunk, _, isComplete, err in
        guard err == nil else {
            completion(nil)
            return
        }
        var next = buffer
        if let chunk {
            next.append(chunk)
        }
        if next.range(of: terminator) != nil {
            completion(next)
            return
        }
        if isComplete || chunk == nil || chunk?.isEmpty == true || next.count > 65536 {
            completion(nil)
            return
        }
        receiveUntilHeaderEnd(on: conn, buffer: next, completion: completion)
    }
}

private func handleProbeHTTPRequest(
    conn: NWConnection,
    initialBuffer: Data,
    box: HeaderProbeCaptureBox
) {
    receiveUntilHeaderEnd(on: conn, buffer: initialBuffer) { data in
        guard let data, let raw = String(data: data, encoding: .utf8) else {
            conn.cancel()
            return
        }
        box.appendRequest(raw)
        let response = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        conn.send(content: response, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}

private func handleProbeSOCKS5Connection(conn: NWConnection, box: HeaderProbeCaptureBox) {
    receiveAtLeast(2, on: conn) { greetingPrefix in
        guard let greetingPrefix, greetingPrefix[0] == 0x05 else {
            conn.cancel()
            return
        }
        let greetingLength = 2 + Int(greetingPrefix[1])
        receiveAtLeast(greetingLength, on: conn, buffer: greetingPrefix) { greeting in
            guard greeting != nil else {
                conn.cancel()
                return
            }
            conn.send(content: Data([0x05, 0x02]), completion: .contentProcessed { sendErr in
                guard sendErr == nil else {
                    conn.cancel()
                    return
                }
                receiveAtLeast(2, on: conn) { authHeader in
                    guard let authHeader, authHeader[0] == 0x01 else {
                        conn.cancel()
                        return
                    }
                    let ulen = Int(authHeader[1])
                    receiveAtLeast(2 + ulen + 1, on: conn, buffer: authHeader) { authWithPlen in
                        guard let authWithPlen else {
                            conn.cancel()
                            return
                        }
                        let plen = Int(authWithPlen[2 + ulen])
                        let totalAuth = 3 + ulen + plen
                        receiveAtLeast(totalAuth, on: conn, buffer: authWithPlen) { authFull in
                            guard let authFull else {
                                conn.cancel()
                                return
                            }
                            let unameData = authFull.subdata(in: 2..<(2 + ulen))
                            let passData = authFull.subdata(in: (3 + ulen)..<(3 + ulen + plen))
                            let username = String(data: unameData, encoding: .utf8) ?? ""
                            let password = String(data: passData, encoding: .utf8) ?? ""
                            box.appendCredential(username: username, password: password)
                            let afterAuth = Data(authFull.dropFirst(totalAuth))
                            conn.send(content: Data([0x01, 0x00]), completion: .contentProcessed { authSendErr in
                                guard authSendErr == nil else {
                                    conn.cancel()
                                    return
                                }
                                receiveAtLeast(5, on: conn, buffer: afterAuth) { reqPrefix in
                                    guard let reqPrefix, reqPrefix[0] == 0x05, reqPrefix[1] == 0x01 else {
                                        conn.cancel()
                                        return
                                    }
                                    let atyp = reqPrefix[3]
                                    let reqLength: Int
                                    switch atyp {
                                    case 0x01:
                                        reqLength = 10
                                    case 0x03:
                                        reqLength = 4 + 1 + Int(reqPrefix[4]) + 2
                                    case 0x04:
                                        reqLength = 22
                                    default:
                                        conn.cancel()
                                        return
                                    }
                                    receiveAtLeast(reqLength, on: conn, buffer: reqPrefix) { reqFull in
                                        guard let reqFull else {
                                            conn.cancel()
                                            return
                                        }
                                        let leftover = Data(reqFull.dropFirst(reqLength))
                                        let reply = Data([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                                        conn.send(content: reply, completion: .contentProcessed { replyErr in
                                            guard replyErr == nil else {
                                                conn.cancel()
                                                return
                                            }
                                            handleProbeHTTPRequest(conn: conn, initialBuffer: leftover, box: box)
                                        })
                                    }
                                }
                            })
                        }
                    }
                }
            })
        }
    }
}

private func parseHTTPHeaderFields(from rawRequest: String) -> [String: [String]] {
    let headerBlock = rawRequest.components(separatedBy: "\r\n\r\n").first ?? rawRequest
    let lines = headerBlock.components(separatedBy: "\r\n").dropFirst()
    var result: [String: [String]] = [:]
    for line in lines {
        guard let colon = line.firstIndex(of: ":") else { continue }
        let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        result[name, default: []].append(value)
    }
    return result
}

private func waitUntilHeaderProbe(
    timeout: TimeInterval = 3.0,
    condition: @Sendable () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

private func startHeaderProbeListener(socks5: Bool) throws -> (NWListener, HeaderProbeCaptureBox) {
    let box = HeaderProbeCaptureBox()
    let queue = DispatchQueue(label: socks5 ? "tor.test.header-probe.socks5" : "tor.test.header-probe.direct")
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    let listener = try NWListener(using: params)
    listener.stateUpdateHandler = { state in
        if case .ready = state, let port = listener.port?.rawValue {
            box.setPort(port)
        }
    }
    listener.newConnectionHandler = { conn in
        conn.start(queue: queue)
        if socks5 {
            handleProbeSOCKS5Connection(conn: conn, box: box)
        } else {
            handleProbeHTTPRequest(conn: conn, initialBuffer: Data(), box: box)
        }
    }
    listener.start(queue: queue)
    return (listener, box)
}
