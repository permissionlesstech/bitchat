import Foundation
import os
import Tor
import XCTest
@testable import bitchat

@MainActor
final class GeoRelayDirectoryTests: XCTestCase {
    private func parse(_ csv: String) -> [GeoRelayDirectory.Entry] {
        GeoRelayDirectory.validatedEntries(
            from: Data(csv.utf8),
            policy: .live,
            minimumEntries: 1
        ) ?? []
    }

    func test_parseCSV_normalizesSecureRelaySchemesAndDeduplicatesEntries() {
        let csv = """
        relay url,lat,lon
        wss://one.example/,10,20
        https://one.example,10,20
        wss://one.example:443/,10,20
        two.example,11,21
        wss://two.example:443,11,21
        """

        let parsed = Set(parse(csv))

        XCTAssertEqual(
            parsed,
            Set([
                GeoRelayDirectory.Entry(host: "one.example", lat: 10, lon: 20),
                GeoRelayDirectory.Entry(host: "two.example", lat: 11, lon: 21)
            ])
        )
    }

    func test_parseCSV_rejectsWholeDatasetWhenAnyRowOrHeaderIsUnsafe() {
        let invalidCSVs = [
            "relay,lat,lon\nrelay.example,1,2\n",
            "relay url,lat,lon\nrelay.example,1\n",
            "relay url,lat,lon\nhttp://relay.example,1,2\n",
            "relay url,lat,lon\nwss://user@relay.example,1,2\n",
            "relay url,lat,lon\nwss://relay.example/path,1,2\n",
            "relay url,lat,lon\nwss://relay.example?,1,2\n",
            "relay url,lat,lon\nwss://relay.example#,1,2\n",
            "relay url,lat,lon\nrelay.example:0,1,2\n",
            "relay url,lat,lon\nrelay.example:99999,1,2\n",
            "relay url,lat,lon\nlocalhost,1,2\n",
            "relay url,lat,lon\nr\u{00e9}lay.example,1,2\n",
            "relay url,lat,lon\nrelay\u{202e}.example,1,2\n",
            "relay url,lat,lon\nrelay.example,NaN,2\n",
            "relay url,lat,lon\nrelay.example,1_0,2\n",
            "relay url,lat,lon\nrelay.example,\u{0661}\u{0660},2\n",
            "relay url,lat,lon\nrelay.example,\u{ff11}\u{ff10},2\n",
            "relay url,lat,lon\nrelay.example,91,2\n",
            "relay url,lat,lon\nrelay.example,1,181\n",
            "relay url,lat,lon\nrelay.example,1,2\nrelay.example,3,4\n"
        ]

        for csv in invalidCSVs {
            XCTAssertTrue(parse(csv).isEmpty, csv)
        }
    }

    func test_validatedEntries_enforcesByteRowEntryAndRetentionLimits() {
        let restrictive = GeoRelayDirectoryValidationPolicy(
            maximumBytes: 100,
            maximumRows: 2,
            maximumEntries: 2,
            minimumRemoteEntries: 1,
            minimumRetainedFraction: 0.5
        )
        let one = Data("relay url,lat,lon\none.example,1,2\n".utf8)
        let three = Data("relay url,lat,lon\none.example,1,2\ntwo.example,3,4\nthree.example,5,6\n".utf8)

        XCTAssertNil(GeoRelayDirectory.validatedEntries(
            from: one,
            policy: restrictive,
            minimumEntries: 2
        ))
        XCTAssertNil(GeoRelayDirectory.validatedEntries(
            from: Data(repeating: 0x41, count: 101),
            policy: restrictive,
            minimumEntries: 1
        ))
        XCTAssertNil(GeoRelayDirectory.validatedEntries(
            from: three,
            policy: restrictive,
            minimumEntries: 1
        ))
    }

    func test_validatedEntries_requiresExactBaselineEntryOverlap() throws {
        let policy = GeoRelayDirectoryValidationPolicy(
            maximumBytes: 1_000,
            maximumRows: 10,
            maximumEntries: 10,
            minimumRemoteEntries: 1,
            minimumRetainedFraction: 0.5
        )
        let baseline = Set(try XCTUnwrap(GeoRelayDirectory.validatedEntries(
            from: Data("""
            relay url,lat,lon
            one.example,1,1
            two.example,2,2
            three.example,3,3
            """.utf8),
            policy: policy,
            minimumEntries: 1
        )))
        let disjoint = Data("""
        relay url,lat,lon
        four.example,1,1
        five.example,2,2
        six.example,3,3
        """.utf8)
        let rewrittenCoordinates = Data("""
        relay url,lat,lon
        one.example,11,11
        two.example,12,12
        three.example,13,13
        """.utf8)
        let halfRetained = Data("""
        relay url,lat,lon
        wss://one.example:443/,1,1
        https://two.example/,2,2
        replacement.example,4,4
        """.utf8)

        XCTAssertNil(GeoRelayDirectory.validatedEntries(
            from: disjoint,
            policy: policy,
            minimumEntries: 1,
            baselineEntries: baseline
        ))
        XCTAssertNil(GeoRelayDirectory.validatedEntries(
            from: rewrittenCoordinates,
            policy: policy,
            minimumEntries: 1,
            baselineEntries: baseline
        ))
        XCTAssertNotNil(GeoRelayDirectory.validatedEntries(
            from: halfRetained,
            policy: policy,
            minimumEntries: 1,
            baselineEntries: baseline
        ))
    }

    func test_bundledReviewedCSV_passesStrictProductionValidation() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(
            contentsOf: repositoryRoot.appendingPathComponent("relays/online_relays_gps.csv")
        )

        let entries = try XCTUnwrap(GeoRelayDirectory.validatedEntries(
            from: data,
            policy: .live,
            minimumEntries: GeoRelayDirectoryValidationPolicy.live.minimumRemoteEntries
        ))
        XCTAssertGreaterThan(entries.count, 250)
    }

    func test_closestRelays_sortsByDistanceForLatLonAndGeohash() {
        let harness = makeHarness(
            cacheCSV: """
            relay url,lat,lon
            close.example,37.7749,-122.4194
            medium.example,34.0522,-118.2437
            far.example,40.7128,-74.0060
            """
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        XCTAssertEqual(
            directory.closestRelays(toLat: 37.78, lon: -122.41, count: 2),
            ["wss://close.example", "wss://medium.example"]
        )
        XCTAssertEqual(
            directory.closestRelays(toLat: 37.78, lon: -122.41, count: 10),
            ["wss://close.example", "wss://medium.example", "wss://far.example"]
        )

        let geohash = Geohash.encode(latitude: 37.78, longitude: -122.41, precision: 6)
        XCTAssertEqual(
            directory.closestRelays(toGeohash: geohash, count: 2),
            ["wss://close.example", "wss://medium.example"]
        )
    }

    func test_closestRelays_breaksDistanceTiesDeterministicallyByHost() {
        // Same coordinates for all entries: selection must still be stable so
        // publishers and subscribers using the same directory agree on relays.
        let harness = makeHarness(
            cacheCSV: """
            relay url,lat,lon
            zeta.example,10,10
            alpha.example,10,10
            mike.example,10,10
            """
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        XCTAssertEqual(
            directory.closestRelays(toLat: 10, lon: 10, count: 2),
            ["wss://alpha.example", "wss://mike.example"]
        )
    }

    func test_closestRelays_rejectsAGeohashThatDoesNotDecode() {
        let harness = makeHarness(
            cacheCSV: """
            relay url,lat,lon
            null.example,0,0
            far.example,40,40
            """
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        XCTAssertEqual(directory.closestRelays(toGeohash: "", count: 5), [])
        XCTAssertEqual(directory.closestRelays(toGeohash: "!!!", count: 5), [])
        XCTAssertEqual(directory.closestRelays(toGeohash: "u4pr!!", count: 5), [])

        let geohash = Geohash.encode(latitude: 0, longitude: 0, precision: 4)
        XCTAssertEqual(
            directory.closestRelays(toGeohash: geohash, count: 1),
            ["wss://null.example"]
        )
    }

    func test_fetchSuccess_postsDirectoryRefreshNotification() async {
        let harness = makeHarness(fetchCSV: """
        relay url,lat,lon
        notify.example,1,2
        """)
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        let notified = OSAllocatedUnfairLock(initialState: 0)
        let observer = harness.notificationCenter.addObserver(
            forName: .geoRelayDirectoryDidRefresh,
            object: nil,
            queue: .main
        ) { _ in
            notified.withLock { $0 += 1 }
        }
        defer { harness.notificationCenter.removeObserver(observer) }

        directory.prefetchIfNeeded()
        let refreshed = await waitUntil { notified.withLock { $0 } == 1 }
        XCTAssertTrue(refreshed)
    }

    func test_loadLocalEntries_prefersCacheThenBundleThenWorkingDirectory() {
        let cacheHarness = makeHarness(
            cacheCSV: """
            relay url,lat,lon
            cache.example,1,1
            """,
            bundleCSV: """
            relay url,lat,lon
            bundle.example,2,2
            """,
            workingDirectoryCSV: """
            relay url,lat,lon
            cwd.example,3,3
            """
        )
        XCTAssertEqual(
            GeoRelayDirectory(dependencies: cacheHarness.dependencies).entries,
            [GeoRelayDirectory.Entry(host: "cache.example", lat: 1, lon: 1)]
        )

        let bundleHarness = makeHarness(
            cacheCSV: "invalid",
            bundleCSV: """
            relay url,lat,lon
            bundle.example,2,2
            """,
            workingDirectoryCSV: """
            relay url,lat,lon
            cwd.example,3,3
            """
        )
        XCTAssertEqual(
            GeoRelayDirectory(dependencies: bundleHarness.dependencies).entries,
            [GeoRelayDirectory.Entry(host: "bundle.example", lat: 2, lon: 2)]
        )

        let cwdHarness = makeHarness(
            cacheCSV: nil,
            bundleCSV: "invalid",
            workingDirectoryCSV: """
            relay url,lat,lon
            cwd.example,3,3
            """
        )
        XCTAssertEqual(
            GeoRelayDirectory(dependencies: cwdHarness.dependencies).entries,
            [GeoRelayDirectory.Entry(host: "cwd.example", lat: 3, lon: 3)]
        )
    }

    func test_prefetchIfNeeded_skipsWhenFetchIntervalHasNotElapsed() async {
        let harness = makeHarness(fetchCSV: """
        relay url,lat,lon
        one.example,1,1
        """)
        harness.userDefaults.set(harness.clock.now, forKey: "georelay.lastFetchAt")
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        let baselineRequestCount = await harness.fetcher.recordedRequestCount()
        directory.prefetchIfNeeded()
        // Negative check: nothing should have been scheduled, so there is no
        // condition to wait on. A modest delay gives a wrongly spawned fetch
        // task a chance to run before we compare against the baseline.
        try? await Task.sleep(nanoseconds: 20_000_000)

        let requestCount = await harness.fetcher.recordedRequestCount()
        XCTAssertEqual(requestCount, baselineRequestCount)
        XCTAssertFalse(directory.debugHasRetryTask)
    }

    func test_prefetchIfNeeded_successUpdatesEntriesPersistsCacheAndSkipsImmediateForcedRefetch() async {
        let csv = """
        relay url,lat,lon
        refreshed.example,12,34
        """
        let harness = makeHarness(fetchCSV: csv)
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        directory.prefetchIfNeeded()
        let refreshed = await waitUntil {
            directory.entries == [GeoRelayDirectory.Entry(host: "refreshed.example", lat: 12, lon: 34)]
        }
        XCTAssertTrue(refreshed)
        let requestCount = await harness.fetcher.recordedRequestCount()
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(harness.fileStore.dataByURL[harness.cacheURL], csv.data(using: .utf8))
        XCTAssertEqual(harness.userDefaults.object(forKey: "georelay.lastFetchAt") as? Date, harness.clock.now)
        XCTAssertEqual(directory.debugRetryAttempt, 0)
        XCTAssertFalse(directory.debugHasRetryTask)

        directory.prefetchIfNeeded(force: true)
        // Negative check against the captured baseline: the forced refetch
        // must be skipped, so there is no condition to wait on.
        try? await Task.sleep(nanoseconds: 20_000_000)
        let forcedRequestCount = await harness.fetcher.recordedRequestCount()
        XCTAssertEqual(forcedRequestCount, requestCount)
    }

    func test_prefetchIfNeeded_runsRemoteFetchOffMainThread() async {
        var factoryThreadFlags: [Bool] = []
        let threadRecorder = MainThreadRecorder()
        let harness = makeHarness(
            fetchCSV: """
            relay url,lat,lon
            background.example,8,9
            """,
            fetchFactoryObserver: {
                factoryThreadFlags.append(isExecutingOnMainThread())
            },
            fetchObserver: {
                await threadRecorder.record(isExecutingOnMainThread())
            }
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        directory.prefetchIfNeeded()

        let refreshed = await waitUntil {
            directory.entries == [GeoRelayDirectory.Entry(host: "background.example", lat: 8, lon: 9)]
        }
        XCTAssertTrue(refreshed)
        XCTAssertEqual(factoryThreadFlags, [true])
        let recordedValues = await threadRecorder.recordedValues()
        XCTAssertEqual(recordedValues, [false])
    }

    func test_prefetchIfNeeded_failureSchedulesRetryAndRecoversOnNextFetch() async {
        let csv = """
        relay url,lat,lon
        retry.example,5,6
        """
        let harness = makeHarness(
            fetchResults: [
                .failure(GeoRelayTestError.network),
                .success(csv.data(using: .utf8)!)
            ]
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        directory.prefetchIfNeeded()

        let recovered = await waitUntil {
            directory.entries == [GeoRelayDirectory.Entry(host: "retry.example", lat: 5, lon: 6)]
        }
        XCTAssertTrue(recovered)
        let requestCount = await harness.fetcher.recordedRequestCount()
        let retryDelays = await harness.retryRecorder.recordedDelays()
        XCTAssertEqual(requestCount, 2)
        XCTAssertEqual(retryDelays, [5])
        XCTAssertEqual(directory.debugRetryAttempt, 0)
        XCTAssertFalse(directory.debugHasRetryTask)
    }

    func test_prefetchIfNeeded_rejectsSharpValidLookingTruncationBeforeCaching() async {
        let cached = """
        relay url,lat,lon
        old-one.example,1,1
        old-two.example,2,2
        old-three.example,3,3
        """
        let truncated = """
        relay url,lat,lon
        attacker.example,9,9
        """
        let recovered = """
        relay url,lat,lon
        old-one.example,1,1
        old-two.example,2,2
        new-three.example,6,6
        """
        let harness = makeHarness(
            cacheCSV: cached,
            fetchResults: [
                .success(Data(truncated.utf8)),
                .success(Data(recovered.utf8))
            ],
            validationPolicy: GeoRelayDirectoryValidationPolicy(
                maximumBytes: 64 * 1024,
                maximumRows: 1_000,
                maximumEntries: 1_000,
                minimumRemoteEntries: 1,
                minimumRetainedFraction: 0.5
            )
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        directory.prefetchIfNeeded()

        let refreshed = await waitUntil {
            directory.entries.contains(where: { $0.host == "new-three.example" })
        }
        XCTAssertTrue(refreshed)
        XCTAssertFalse(directory.entries.contains(where: { $0.host == "attacker.example" }))
        let requestCount = await harness.fetcher.recordedRequestCount()
        let retryDelays = await harness.retryRecorder.recordedDelays()
        XCTAssertEqual(requestCount, 2)
        XCTAssertEqual(retryDelays, [5])
        XCTAssertEqual(harness.fileStore.dataByURL[harness.cacheURL], Data(recovered.utf8))
    }

    /// The saved list loads before the bundled one, so an app update does not
    /// replace an old saved list. That device must still accept a list that a
    /// fresh install of the same app version accepts.
    func test_prefetchIfNeeded_acceptsListThatOnlyTheBundledListVouchesFor() async {
        let remote = """
        relay url,lat,lon
        kept-one.example,1,1
        kept-two.example,2,2
        new.example,3,3
        """
        let harness = makeHarness(
            cacheCSV: """
            relay url,lat,lon
            old-one.example,7,7
            old-two.example,8,8
            old-three.example,9,9
            """,
            bundleCSV: """
            relay url,lat,lon
            kept-one.example,1,1
            kept-two.example,2,2
            dropped.example,4,4
            """,
            fetchCSV: remote,
            validationPolicy: halfRetainedPolicy
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)
        XCTAssertEqual(directory.entries.first?.host, "old-one.example")

        directory.prefetchIfNeeded()

        let saved = directory.entries
        let finished = await waitUntil {
            directory.entries != saved || directory.debugRetryAttempt > 0
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(directory.debugRetryAttempt, 0)
        XCTAssertEqual(directory.entries.map(\.host), ["kept-one.example", "kept-two.example", "new.example"])
        XCTAssertEqual(harness.fileStore.dataByURL[harness.cacheURL], Data(remote.utf8))
    }

    func test_prefetchIfNeeded_rejectsListThatNoLocalListVouchesFor() async {
        let recovered = """
        relay url,lat,lon
        saved-one.example,1,1
        saved-two.example,2,2
        new.example,6,6
        """
        let bundles: [String?] = [
            "relay url,lat,lon\nbundled-one.example,3,3\nbundled-two.example,4,4",
            "invalid",
            nil
        ]
        for bundle in bundles {
            let harness = makeHarness(
                cacheCSV: """
                relay url,lat,lon
                saved-one.example,1,1
                saved-two.example,2,2
                saved-three.example,3,3
                """,
                bundleCSV: bundle,
                fetchResults: [
                    .success(Data("relay url,lat,lon\nattacker.example,9,9\n".utf8)),
                    .success(Data(recovered.utf8))
                ],
                validationPolicy: halfRetainedPolicy
            )
            let directory = GeoRelayDirectory(dependencies: harness.dependencies)
            let saved = directory.entries

            directory.prefetchIfNeeded()

            // The first list that replaces the saved one must be the second
            // response, not the first.
            let replaced = await waitUntil { directory.entries != saved }
            XCTAssertTrue(replaced)
            XCTAssertTrue(directory.entries.contains { $0.host == "new.example" }, bundle ?? "no bundle")
            let retryDelays = await harness.retryRecorder.recordedDelays()
            XCTAssertEqual(retryDelays, [5], bundle ?? "no bundle")
        }
    }

    private var halfRetainedPolicy: GeoRelayDirectoryValidationPolicy {
        GeoRelayDirectoryValidationPolicy(
            maximumBytes: 64 * 1024,
            maximumRows: 1_000,
            maximumEntries: 1_000,
            minimumRemoteEntries: 1,
            minimumRetainedFraction: 0.5
        )
    }

    func test_observers_triggerPrefetchesForTorReadyAndAppActivation() async {
        let activeNotification = Notification.Name("GeoRelayDirectoryTests.didBecomeActive")
        let harness = makeHarness(
            fetchCSV: """
            relay url,lat,lon
            observer.example,1,2
            """,
            autoStart: true,
            activeNotificationName: activeNotification
        )
        // Wait on the refresh notification rather than the raw request count:
        // the request count increments before the directory finishes handling
        // the response on the main actor (resetting `isFetching`, recording
        // `lastFetchAt`). Posting the next trigger inside that gap would get
        // swallowed by the in-flight guard. The notification is posted at the
        // end of the synchronous success handler, so once it fires the next
        // trigger is guaranteed to be accepted.
        let refreshCount = OSAllocatedUnfairLock(initialState: 0)
        let refreshObserver = harness.notificationCenter.addObserver(
            forName: .geoRelayDirectoryDidRefresh,
            object: nil,
            queue: .main
        ) { _ in
            refreshCount.withLock { $0 += 1 }
        }
        defer { harness.notificationCenter.removeObserver(refreshObserver) }

        var directory: GeoRelayDirectory? = GeoRelayDirectory(dependencies: harness.dependencies)
        let initialFetch = await waitUntil { refreshCount.withLock { $0 } == 1 }
        XCTAssertTrue(initialFetch)
        var requestCount = await harness.fetcher.recordedRequestCount()
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(directory?.debugObserverCount, 2)

        // A fresh cache must not be re-fetched over Tor on a routine TorDidBecomeReady
        // notification (avoids unnecessary GitHub fetch beacons on Tor restarts).
        harness.clock.now = harness.clock.now.addingTimeInterval(6)
        harness.notificationCenter.post(name: .TorDidBecomeReady, object: nil)
        try? await Task.sleep(nanoseconds: 50_000_000)
        requestCount = await harness.fetcher.recordedRequestCount()
        XCTAssertEqual(requestCount, 1)

        // Once the fetch interval elapses, becoming active refreshes the directory.
        harness.clock.now = harness.clock.now.addingTimeInterval(61)
        harness.notificationCenter.post(name: activeNotification, object: nil)
        let activeTriggered = await waitUntil { refreshCount.withLock { $0 } == 2 }
        XCTAssertTrue(activeTriggered)
        requestCount = await harness.fetcher.recordedRequestCount()
        XCTAssertEqual(requestCount, 2)

        weak var weakDirectory: GeoRelayDirectory?
        weakDirectory = directory
        directory = nil
        XCTAssertNil(weakDirectory)
    }

    func test_prefetchIfNeeded_resolvesFetchSessionOnlyAfterTorReadyCompletes() async {
        let orderRecorder = EventOrderRecorder()
        let harness = makeHarness(
            fetchCSV: """
            relay url,lat,lon
            ordered.example,4,5
            """,
            awaitTorReady: {
                orderRecorder.record("awaitTorReady.start")
                try? await Task.sleep(nanoseconds: 20_000_000)
                orderRecorder.record("awaitTorReady.done")
                return true
            },
            fetchFactoryObserver: {
                orderRecorder.record("makeFetchData")
            },
            fetchObserver: {
                orderRecorder.record("fetch")
            }
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        directory.prefetchIfNeeded()

        let refreshed = await waitUntil {
            directory.entries == [GeoRelayDirectory.Entry(host: "ordered.example", lat: 4, lon: 5)]
        }
        XCTAssertTrue(refreshed)
        XCTAssertEqual(
            orderRecorder.recordedEvents(),
            ["awaitTorReady.start", "awaitTorReady.done", "makeFetchData", "fetch"]
        )
    }

    func test_prefetchIfNeeded_skipsRemoteFetchWhenNetworkActivationDisallowed() async {
        var factoryCalls = 0
        let harness = makeHarness(
            fetchCSV: """
            relay url,lat,lon
            blocked.example,1,2
            """,
            fetchFactoryObserver: {
                factoryCalls += 1
            },
            isNetworkActivationAllowed: { false }
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        directory.prefetchIfNeeded(force: true)
        try? await Task.sleep(nanoseconds: 30_000_000)

        let requestCount = await harness.fetcher.recordedRequestCount()
        XCTAssertEqual(factoryCalls, 0)
        XCTAssertEqual(requestCount, 0)
        XCTAssertFalse(directory.debugHasRetryTask)
    }

    func test_resetForPanic_clearsCachedGeohashLookups() {
        let harness = makeHarness(
            bundleCSV: """
            relay url,lat,lon
            near.example,37.77,-122.41
            far.example,52.52,13.40
            """
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        let relays = directory.closestRelays(toGeohash: "9q8yyk8y", count: 2)
        XCTAssertEqual(relays, ["wss://near.example", "wss://far.example"])
        XCTAssertEqual(directory.debugClosestRelaysCacheCount, 1)

        directory.resetForPanic()
        XCTAssertEqual(directory.debugClosestRelaysCacheCount, 0)
    }

    func test_resetForPanic_cancelsFetchAfterRequestStarted() async {
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        let (observed, observedContinuation) = AsyncStream<Bool>.makeStream()

        let harness = makeHarness(
            bundleCSV: """
            relay url,lat,lon
            bundle.example,37.77,-122.41
            """,
            fetchCSV: """
            relay url,lat,lon
            remote.example,37.77,-122.41
            """,
            fetchObserver: {
                // Tor is ready and the request stage runs.
                startedContinuation.yield()
                for await _ in release { break }
                observedContinuation.yield(Task.isCancelled)
            }
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        directory.prefetchIfNeeded(force: true)
        for await _ in started { break }

        // Panic runs while the request is in flight.
        directory.resetForPanic()
        releaseContinuation.yield()

        var requestSawCancellation: Bool?
        for await value in observed {
            requestSawCancellation = value
            break
        }
        XCTAssertEqual(requestSawCancellation, true, "resetForPanic() must cancel a request that has started")
    }

    func test_resetForPanic_cancelsInFlightFetchWithoutWritingCacheOrSchedulingRetry() async {
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var startedContinuation: CheckedContinuation<Void, Never>?
            private var releaseContinuation: CheckedContinuation<Bool, Never>?
            private var didStart = false
            private var pendingRelease: Bool?

            func awaitStart() async {
                await withCheckedContinuation { cont in
                    lock.lock()
                    if didStart {
                        lock.unlock()
                        cont.resume()
                    } else {
                        startedContinuation = cont
                        lock.unlock()
                    }
                }
            }

            func waitForTor() async -> Bool {
                await withCheckedContinuation { cont in
                    lock.lock()
                    didStart = true
                    let start = startedContinuation
                    startedContinuation = nil
                    if let result = pendingRelease {
                        pendingRelease = nil
                        lock.unlock()
                        start?.resume()
                        cont.resume(returning: result)
                    } else {
                        releaseContinuation = cont
                        lock.unlock()
                        start?.resume()
                    }
                }
            }

            func release(_ result: Bool) {
                lock.lock()
                if let cont = releaseContinuation {
                    releaseContinuation = nil
                    lock.unlock()
                    cont.resume(returning: result)
                } else {
                    pendingRelease = result
                    lock.unlock()
                }
            }
        }

        let gate = Gate()
        let harness = makeHarness(
            bundleCSV: """
            relay url,lat,lon
            bundle.example,37.77,-122.41
            """,
            fetchCSV: """
            relay url,lat,lon
            remote.example,37.77,-122.41
            """,
            awaitTorReady: { await gate.waitForTor() }
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        directory.prefetchIfNeeded(force: true)
        await gate.awaitStart()

        // Panic runs while the remote fetch is awaiting Tor readiness.
        directory.resetForPanic()
        gate.release(false)
        await Task.yield()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(directory.debugHasRetryTask, "Stale pre-panic fetch must not re-arm retryTask")
        XCTAssertNil(harness.fileStore.dataByURL[harness.cacheURL])
        XCTAssertNil(harness.dependencies.userDefaults.object(forKey: "georelay.lastFetchAt"))
    }

    func test_asyncLocalLoad_populatesBaselineBeforeColdStartFetch() async {
        let localCache = """
        relay url,lat,lon
        old-one.example,1,1
        old-two.example,2,2
        old-three.example,3,3
        """
        let truncated = """
        relay url,lat,lon
        attacker.example,9,9
        """
        let recovered = """
        relay url,lat,lon
        old-one.example,1,1
        old-two.example,2,2
        new-three.example,6,6
        """
        let harness = makeHarness(
            cacheCSV: localCache,
            fetchResults: [
                .success(Data(truncated.utf8)),
                .success(Data(recovered.utf8))
            ],
            validationPolicy: GeoRelayDirectoryValidationPolicy(
                maximumBytes: 64 * 1024,
                maximumRows: 1_000,
                maximumEntries: 1_000,
                minimumRemoteEntries: 1,
                minimumRetainedFraction: 0.5
            )
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies, asyncLocalLoad: true)

        // Trigger remote prefetch immediately while async local CSV load has not populated `entries` yet.
        directory.prefetchIfNeeded()

        let refreshed = await waitUntil {
            directory.entries.contains(where: { $0.host == "new-three.example" })
        }
        XCTAssertTrue(refreshed)
        XCTAssertFalse(directory.entries.contains(where: { $0.host == "attacker.example" }))
        let requestCount = await harness.fetcher.recordedRequestCount()
        let retryDelays = await harness.retryRecorder.recordedDelays()
        XCTAssertEqual(requestCount, 2)
        XCTAssertEqual(retryDelays, [5])
        XCTAssertEqual(harness.fileStore.dataByURL[harness.cacheURL], Data(recovered.utf8))
    }

    func test_asyncLocalLoad_resolvesPathsAndReadsOffMainThread() async {
        let threadRecorder = ThreadFlagRecorder()
        let harness = makeHarness(
            cacheCSV: """
            relay url,lat,lon
            local.example,1,2
            """,
            readDataObserver: {
                threadRecorder.record(isExecutingOnMainThread())
            },
            cacheURLObserver: {
                threadRecorder.record(isExecutingOnMainThread())
            },
            bundleURLsObserver: {
                threadRecorder.record(isExecutingOnMainThread())
            }
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies, asyncLocalLoad: true)

        let loaded = await waitUntil {
            directory.entries == [GeoRelayDirectory.Entry(host: "local.example", lat: 1, lon: 2)]
        }
        XCTAssertTrue(loaded)
        let flags = threadRecorder.recordedFlags()
        XCTAssertFalse(flags.isEmpty)
        XCTAssertTrue(flags.allSatisfy { !$0 })
    }

    func test_resetForPanic_cancelsPendingRetryBeforeRetrySleepTriggersPrefetch() async {
        let retryGate = AsyncPauseGate()
        let harness = makeHarness(
            fetchResults: [
                .failure(GeoRelayTestError.network),
                .success(Data("relay url,lat,lon\nrecovered.example,1,2\n".utf8))
            ],
            retrySleepObserver: {
                await retryGate.pause()
            }
        )
        let directory = GeoRelayDirectory(dependencies: harness.dependencies)

        directory.prefetchIfNeeded(force: true)
        await retryGate.awaitPause()

        // Panic while retryTask is sleeping before the retry attempt runs.
        directory.resetForPanic()
        retryGate.release()
        await Task.yield()
        try? await Task.sleep(nanoseconds: 40_000_000)

        let requestCount = await harness.fetcher.recordedRequestCount()
        XCTAssertEqual(requestCount, 1)
        XCTAssertFalse(directory.debugHasRetryTask)
        XCTAssertEqual(directory.debugRetryAttempt, 0)
    }

    func test_boundedHTTPDataReader_readsChunkedResponseWithinLimit() async throws {
        let url = makeStubURL()
        let session = makeStubSession()
        defer {
            session.invalidateAndCancel()
            BoundedReaderStubURLProtocol.unregister(url: url)
        }

        let part1 = Data("relay url,lat,lon\n".utf8)
        let part2 = Data("relay.example,10,20\n".utf8)
        let expected = part1 + part2
        BoundedReaderStubURLProtocol.register(
            url: url,
            behavior: .chunks(statusCode: 200, expectedContentLength: Int64(expected.count), chunks: [part1, part2])
        )

        let data = try await BoundedHTTPDataReader.fetch(
            request: URLRequest(url: url),
            using: session,
            maximumBytes: expected.count
        )
        XCTAssertEqual(data, expected)
    }

    func test_boundedHTTPDataReader_rejectsExpectedContentLengthOverLimit() async {
        let url = makeStubURL()
        let session = makeStubSession()
        defer {
            session.invalidateAndCancel()
            BoundedReaderStubURLProtocol.unregister(url: url)
        }

        BoundedReaderStubURLProtocol.register(
            url: url,
            behavior: .chunks(statusCode: 200, expectedContentLength: 100, chunks: [Data("small".utf8)])
        )

        do {
            _ = try await BoundedHTTPDataReader.fetch(
                request: URLRequest(url: url),
                using: session,
                maximumBytes: 50
            )
            XCTFail("Expected URLError(.dataLengthExceedsMaximum)")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .dataLengthExceedsMaximum)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func test_boundedHTTPDataReader_rejectsStreamingChunksOverLimitWithoutContentLength() async {
        let url = makeStubURL()
        let session = makeStubSession()
        defer {
            session.invalidateAndCancel()
            BoundedReaderStubURLProtocol.unregister(url: url)
        }

        BoundedReaderStubURLProtocol.register(
            url: url,
            behavior: .chunks(
                statusCode: 200,
                expectedContentLength: nil,
                chunks: [Data(repeating: 0x41, count: 6), Data(repeating: 0x42, count: 6)]
            )
        )

        do {
            _ = try await BoundedHTTPDataReader.fetch(
                request: URLRequest(url: url),
                using: session,
                maximumBytes: 10
            )
            XCTFail("Expected URLError(.dataLengthExceedsMaximum)")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .dataLengthExceedsMaximum)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func test_boundedHTTPDataReader_rejectsNon2xxStatus() async {
        let url = makeStubURL()
        let session = makeStubSession()
        defer {
            session.invalidateAndCancel()
            BoundedReaderStubURLProtocol.unregister(url: url)
        }

        BoundedReaderStubURLProtocol.register(
            url: url,
            behavior: .chunks(statusCode: 500, expectedContentLength: 0, chunks: [])
        )

        do {
            _ = try await BoundedHTTPDataReader.fetch(
                request: URLRequest(url: url),
                using: session,
                maximumBytes: 1024
            )
            XCTFail("Expected URLError(.badServerResponse)")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func test_boundedHTTPDataReader_refusesRedirectWithoutFollowingTarget() async {
        let url = makeStubURL()
        let redirectTarget = makeStubURL()
        let session = makeStubSession()
        defer {
            session.invalidateAndCancel()
            BoundedReaderStubURLProtocol.unregister(url: url)
            BoundedReaderStubURLProtocol.unregister(url: redirectTarget)
        }

        BoundedReaderStubURLProtocol.register(url: url, behavior: .redirect(statusCode: 302, targetURL: redirectTarget))
        BoundedReaderStubURLProtocol.register(
            url: redirectTarget,
            behavior: .chunks(statusCode: 200, expectedContentLength: 2, chunks: [Data("ok".utf8)])
        )

        do {
            _ = try await BoundedHTTPDataReader.fetch(
                request: URLRequest(url: url),
                using: session,
                maximumBytes: 1024
            )
            XCTFail("Expected URLError(.badServerResponse)")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(BoundedReaderStubURLProtocol.requestCount(for: url), 1)
        XCTAssertEqual(BoundedReaderStubURLProtocol.requestCount(for: redirectTarget), 0)
    }

    func test_boundedHTTPDataReader_fetchResponseRefusesRedirectAndReturns4xxBody() async throws {
        let redirectURL = makeStubURL()
        let redirectTarget = makeStubURL()
        let errorURL = makeStubURL()
        let session = makeStubSession()
        defer {
            session.invalidateAndCancel()
            BoundedReaderStubURLProtocol.unregister(url: redirectURL)
            BoundedReaderStubURLProtocol.unregister(url: redirectTarget)
            BoundedReaderStubURLProtocol.unregister(url: errorURL)
        }

        BoundedReaderStubURLProtocol.register(url: redirectURL, behavior: .redirect(statusCode: 307, targetURL: redirectTarget))
        BoundedReaderStubURLProtocol.register(
            url: redirectTarget,
            behavior: .chunks(statusCode: 200, expectedContentLength: 2, chunks: [Data("ok".utf8)])
        )
        BoundedReaderStubURLProtocol.register(
            url: errorURL,
            behavior: .chunks(statusCode: 400, expectedContentLength: 19, chunks: [Data("{\"detail\":\"bad\"}".utf8)])
        )

        do {
            _ = try await BoundedHTTPDataReader.fetchResponse(
                request: URLRequest(url: redirectURL),
                using: session,
                maximumBytes: 1024
            )
            XCTFail("Expected redirect to be rejected")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        }
        XCTAssertEqual(BoundedReaderStubURLProtocol.requestCount(for: redirectTarget), 0)

        let (body, response) = try await BoundedHTTPDataReader.fetchResponse(
            request: URLRequest(url: errorURL),
            using: session,
            maximumBytes: 1024
        )
        XCTAssertEqual(response.statusCode, 400)
        XCTAssertEqual(String(data: body, encoding: .utf8), "{\"detail\":\"bad\"}")
    }

    func test_boundedHTTPDataReader_validatedHTTPSRedirectsAllowUnauthenticatedGetAndRejectDowngradeOrAuth() async throws {
        let originURL = URL(string: "https://blossom.example.com/\(UUID().uuidString).jpg")!
        let cdnURL = URL(string: "https://cdn.example.com/\(UUID().uuidString).jpg")!
        let httpDowngradeOrigin = URL(string: "https://blossom.example.com/\(UUID().uuidString)-http.jpg")!
        let httpDowngradeTarget = URL(string: "http://cdn.example.com/\(UUID().uuidString).jpg")!
        let ssrfOrigin = URL(string: "https://blossom.example.com/\(UUID().uuidString)-ssrf.jpg")!
        let ssrfTarget = URL(string: "https://127.0.0.1/\(UUID().uuidString).jpg")!
        let session = makeStubSession()
        defer {
            session.invalidateAndCancel()
            for url in [originURL, cdnURL, httpDowngradeOrigin, httpDowngradeTarget, ssrfOrigin, ssrfTarget] {
                BoundedReaderStubURLProtocol.unregister(url: url)
            }
        }

        BoundedReaderStubURLProtocol.register(url: originURL, behavior: .redirect(statusCode: 302, targetURL: cdnURL))
        BoundedReaderStubURLProtocol.register(
            url: cdnURL,
            behavior: .chunks(statusCode: 200, expectedContentLength: 6, chunks: [Data("imgbin".utf8)])
        )
        BoundedReaderStubURLProtocol.register(url: httpDowngradeOrigin, behavior: .redirect(statusCode: 302, targetURL: httpDowngradeTarget))
        BoundedReaderStubURLProtocol.register(url: ssrfOrigin, behavior: .redirect(statusCode: 302, targetURL: ssrfTarget))

        // Unauthenticated GET with opt-in follows validated remote HTTPS CDN redirect.
        let (data, response) = try await BoundedHTTPDataReader.fetchResponse(
            request: URLRequest(url: originURL),
            using: session,
            maximumBytes: 1024,
            allowValidatedHTTPSRedirects: true
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(data, Data("imgbin".utf8))
        XCTAssertEqual(BoundedReaderStubURLProtocol.requestCount(for: cdnURL), 1)

        // Authenticated requests (e.g., BUD-02 upload or token-bearing calls) never follow redirects.
        var authedRequest = URLRequest(url: originURL)
        authedRequest.setValue("Nostr secret", forHTTPHeaderField: "Authorization")
        do {
            _ = try await BoundedHTTPDataReader.fetchResponse(
                request: authedRequest,
                using: session,
                maximumBytes: 1024,
                allowValidatedHTTPSRedirects: true
            )
            XCTFail("Expected authenticated redirect to be rejected")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        }
        XCTAssertEqual(BoundedReaderStubURLProtocol.requestCount(for: cdnURL), 1)

        // HTTPS -> HTTP downgrade redirect is rejected.
        do {
            _ = try await BoundedHTTPDataReader.fetchResponse(
                request: URLRequest(url: httpDowngradeOrigin),
                using: session,
                maximumBytes: 1024,
                allowValidatedHTTPSRedirects: true
            )
            XCTFail("Expected HTTP downgrade redirect to be rejected")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        }
        XCTAssertEqual(BoundedReaderStubURLProtocol.requestCount(for: httpDowngradeTarget), 0)

        // Redirect to loopback/private host is rejected.
        do {
            _ = try await BoundedHTTPDataReader.fetchResponse(
                request: URLRequest(url: ssrfOrigin),
                using: session,
                maximumBytes: 1024,
                allowValidatedHTTPSRedirects: true
            )
            XCTFail("Expected private-host redirect to be rejected")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .badServerResponse)
        }
        XCTAssertEqual(BoundedReaderStubURLProtocol.requestCount(for: ssrfTarget), 0)
    }

    func test_validatedRemoteHTTPSURL_rejectsPrivateNonGlobalIPsAndCredentials() {
        let disallowed = [
            "http://example.com/file",
            "https://localhost/file",
            "https://foo.localhost/file",
            "https://printer.local/file",
            "https://host.home.arpa/file",
            "https://user:pass@example.com/file",
            "https://0.0.0.0/file",
            "https://10.0.0.1/file",
            "https://100.64.0.1/file",
            "https://127.0.0.1/file",
            "https://169.254.169.254/latest/meta-data",
            "https://172.16.0.1/file",
            "https://172.31.255.254/file",
            "https://192.168.1.1/file",
            "https://224.0.0.1/file",
            "https://[::1]/file",
            "https://[fc00::1]/file",
            "https://[fd12:3456::1]/file",
            "https://[fe80::1]/file",
            "https://[::ffff:127.0.0.1]/file",
            "https://[::ffff:169.254.169.254]/file"
        ]
        for raw in disallowed {
            XCTAssertNil(NostrProtocol.validatedRemoteHTTPSURL(raw), "Expected rejection for \(raw)")
        }

        let allowed = [
            "https://blossom.primal.net/upload",
            "https://bitchat-push.fly.dev/v1/register",
            "https://1.1.1.1/file",
            "https://172.32.0.1/file",
            "https://[2606:4700:4700::1111]/file"
        ]
        for raw in allowed {
            XCTAssertNotNil(NostrProtocol.validatedRemoteHTTPSURL(raw), "Expected acceptance for \(raw)")
        }
    }

    func test_isDisallowedRemoteHost_rejectsSpecialIPv6RangesZoneIDsAndSingleLabelHosts() {
        let disallowedURLs = [
            // Single-label / dotless intranet & local hosts (with and without trailing dot)
            "https://intranet/file",
            "https://intranet./file",
            "https://metadata/computeMetadata/v1/",
            "https://router/admin",
            "https://local/file",
            "https://internal/file",
            "https://home.arpa/file",
            "https://home.arpa./file",
            "https://localhost./file",
            "https://printer.local./file",
            "https://svc.internal./file",
            // IPv4-compatible IPv6 ::/96
            "https://[::]/file",
            "https://[::1]/file",
            "https://[::127.0.0.1]/file",
            "https://[::169.254.169.254]/file",
            "https://[::1.1.1.1]/file",
            // IPv4-translated IPv6 ::ffff:0:0:0/96
            "https://[::ffff:0:127.0.0.1]/file",
            "https://[::ffff:0:169.254.169.254]/file",
            "https://[::ffff:0:1.1.1.1]/file",
            // Discard-only 100::/64
            "https://[100::1]/file",
            // NAT64 well-known (private IPv4) & local-use 64:ff9b:1::/48
            "https://[64:ff9b::127.0.0.1]/file",
            "https://[64:ff9b::10.0.0.1]/file",
            "https://[64:ff9b:1::127.0.0.1]/file",
            "https://[64:ff9b:1::1.1.1.1]/file",
            // Teredo 2001::/32
            "https://[2001::1]/file",
            "https://[2001:0:4136:e378:8000:63bf:3fff:fdd2]/file",
            // Benchmarking 2001:2::/48
            "https://[2001:2::1]/file",
            // ORCHID 2001:10::/28 & ORCHIDv2 2001:20::/28
            "https://[2001:10::1]/file",
            "https://[2001:1f:ffff::1]/file",
            "https://[2001:20::1]/file",
            "https://[2001:2f:ffff::1]/file",
            // Documentation 2001:db8::/32
            "https://[2001:db8::1]/file",
            // 6to4 2002::/16 embedding private/loopback IPv4
            "https://[2002:7f00:0001::1]/file",
            "https://[2002:a9fe:a9fe::1]/file",
            "https://[2002:0a00:0001::1]/file",
            // Deprecated site-local fec0::/10
            "https://[fec0::1]/file",
            "https://[feff::1]/file",
            // Zone-scoped IPv6
            "https://[fe80::1%25en0]/file"
        ]
        for raw in disallowedURLs {
            XCTAssertNil(NostrProtocol.validatedRemoteHTTPSURL(raw), "Expected rejection for \(raw)")
        }

        // Direct host checks including unencoded IPv6 zone IDs and bare single-label names
        for host in [
            "intranet",
            "metadata",
            "router",
            "home.arpa",
            "fe80::1%en0",
            "[fe80::1%25en0]",
            "2606:4700:4700::1111%en0",
            "foo:bar"
        ] {
            XCTAssertTrue(NostrProtocol.isDisallowedRemoteHost(host), "Expected host rejection for \(host)")
        }

        // Legitimate public IPv6, public domains, and `.onion` (with allowOnion: true) remain allowed
        for raw in [
            "https://[2606:4700:4700::1111]/file",
            "https://[2001:4860:4860::8888]/file",
            "https://blossom.primal.net/upload",
            "https://blossom.primal.net./upload",
            "https://1.1.1.1/file"
        ] {
            XCTAssertNotNil(NostrProtocol.validatedRemoteHTTPSURL(raw), "Expected acceptance for \(raw)")
        }
        XCTAssertNotNil(
            CashuMintClient.validatedMintBaseURL("http://example1234567.onion", allowOnion: true)
        )
        XCTAssertNotNil(
            CashuMintClient.validatedMintBaseURL("https://example1234567.onion", allowOnion: true)
        )
        XCTAssertNil(
            CashuMintClient.validatedMintBaseURL("https://intranet", allowOnion: true)
        )
        XCTAssertNotNil(
            NostrRelayURL.normalized("ws://exampleonionaddressxyz234567.onion")
        )
    }

    func test_remoteHostFilter_rejectsNamesThatTheNetworkStackWouldRemap() {
        // `URL.host` decodes percent escapes. The network stack then drops or
        // folds characters, so these names can reach a local host.
        for raw in [
            "https://a.local%C2%ADhost/file",
            "https://a.localhost%C2%AD/file",
            "https://a.%EF%BD%8Cocalhost/file",
            "https://a.local%CD%8Fhost/file",
            "https://printer.loc%C2%ADal/file",
            "https://metadata.google.intern%C2%ADal/file",
            "https://router.home.ar%C2%ADpa/file",
            "https://127.0.0.%C2%AD1/file",
            "https://%C2%AD192.168.1.1/file",
            // 2^32 + 127.0.0.1 as one number
            "https://6425673729/file"
        ] {
            XCTAssertNil(NostrProtocol.validatedRemoteHTTPSURL(raw), "Expected rejection for \(raw)")
        }

        for raw in [
            "wss://%C2%AD192.168.1.1",
            "wss://%C2%AD127.0.0.1",
            "wss://%EF%BC%91%EF%BC%92%EF%BC%97.0.0.1",
            "wss://a.local%C2%ADhost"
        ] {
            XCTAssertNil(NostrRelayURL.normalized(raw), "Expected rejection for \(raw)")
        }

        for host in [
            "a.local\u{AD}host",
            "a.local\u{FF0E}host",
            "2606:4700:4700::1111\u{0}.example",
            "evil:example.com"
        ] {
            XCTAssertTrue(NostrProtocol.isDisallowedRemoteHost(host), "Expected host rejection for \(host)")
        }

        // Punycode, underscore and IPv6 names stay allowed.
        XCTAssertNotNil(NostrProtocol.validatedRemoteHTTPSURL("https://xn--bcher-kva.example/file"))
        XCTAssertNotNil(NostrProtocol.validatedRemoteHTTPSURL("https://my_host.example-site.com/file"))
        XCTAssertEqual(
            NostrRelayURL.normalized("wss://xn--bcher-kva.example"),
            "wss://xn--bcher-kva.example"
        )
        XCTAssertEqual(
            NostrRelayURL.normalized("wss://[2606:4700:4700::ABCD]"),
            "wss://[2606:4700:4700::abcd]"
        )
    }

    func test_validatedRemoteHTTPSURL_allowsNumericPrefixPublicDomainsWhileRejectingPrivateIPs() {
        let allowedDomains = [
            "https://0.pool.ntp.org/file",
            "https://10.example.com/file",
            "https://127.example.com/file",
            "https://169.254.example.com/file",
            "https://192.168.example.com/file"
        ]
        for raw in allowedDomains {
            XCTAssertNotNil(NostrProtocol.validatedRemoteHTTPSURL(raw), "Expected acceptance for \(raw)")
        }
        XCTAssertFalse(NostrProtocol.isDisallowedRemoteHost("0.pool.ntp.org"))
        XCTAssertFalse(NostrProtocol.isDisallowedRemoteHost("10.example.com"))
        XCTAssertFalse(NostrProtocol.isDisallowedRemoteHost("127.example.com"))

        let rejectedIPs = [
            "0.0.0.0",
            "10.0.0.1",
            "100.64.0.1",
            "127.0.0.1",
            "169.254.169.254",
            "172.16.0.1",
            "192.168.1.1",
            "::1",
            "::",
            "fc00::1",
            "fe80::1",
            "::ffff:127.0.0.1",
            "64:ff9b::127.0.0.1",
            "2002:7f00:0001::1"
        ]
        for host in rejectedIPs {
            XCTAssertTrue(NostrProtocol.isDisallowedRemoteHost(host), "Expected rejection for \(host)")
        }
    }

    func test_boundedHTTPDataReader_propagatesTaskCancellation() async {
        let url = makeStubURL()
        let session = makeStubSession()
        defer {
            session.invalidateAndCancel()
            BoundedReaderStubURLProtocol.unregister(url: url)
        }

        let started = StubSignal()
        let stopped = StubSignal()
        BoundedReaderStubURLProtocol.register(
            url: url,
            behavior: .hangUntilCancelled(started: started, stopped: stopped)
        )

        let fetchTask = Task.detached {
            try await BoundedHTTPDataReader.fetch(
                request: URLRequest(url: url),
                using: session,
                maximumBytes: 1024
            )
        }

        let didStart = await started.wait()
        XCTAssertTrue(didStart)
        fetchTask.cancel()

        do {
            _ = try await fetchTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            let didStop = await stopped.wait()
            XCTAssertTrue(didStop)
            XCTAssertGreaterThanOrEqual(BoundedReaderStubURLProtocol.stopCount(for: url), 1)
        } catch let error as URLError where error.code == .cancelled {
            XCTFail("Expected CancellationError rather than URLError.cancelled")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func makeStubURL() -> URL {
        URL(string: "https://geo-reader-test.example/\(UUID().uuidString)/relays.csv")!
    }

    private func makeStubSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BoundedReaderStubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeHarness(
        cacheCSV: String? = nil,
        bundleCSV: String? = nil,
        workingDirectoryCSV: String? = nil,
        fetchCSV: String? = nil,
        fetchResults: [Result<Data, Error>] = [],
        awaitTorReady: @escaping @Sendable () async -> Bool = { true },
        fetchFactoryObserver: (@MainActor @Sendable () -> Void)? = nil,
        fetchObserver: (@Sendable () async -> Void)? = nil,
        readDataObserver: (@Sendable () -> Void)? = nil,
        cacheURLObserver: (@Sendable () -> Void)? = nil,
        bundleURLsObserver: (@Sendable () -> Void)? = nil,
        retrySleepObserver: (@Sendable () async -> Void)? = nil,
        autoStart: Bool = false,
        activeNotificationName: Notification.Name? = nil,
        isNetworkActivationAllowed: @escaping @MainActor @Sendable () -> Bool = { true },
        validationPolicy: GeoRelayDirectoryValidationPolicy = GeoRelayDirectoryValidationPolicy(
            maximumBytes: 64 * 1024,
            maximumRows: 1_000,
            maximumEntries: 1_000,
            minimumRemoteEntries: 1,
            minimumRetainedFraction: 0
        )
    ) -> GeoRelayHarness {
        let userDefaultsSuite = "GeoRelayDirectoryTests.\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: userDefaultsSuite)!
        userDefaults.removePersistentDomain(forName: userDefaultsSuite)

        let notificationCenter = NotificationCenter()
        let clock = MutableGeoClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let fileStore = InMemoryFileStore()
        let cacheURL = URL(fileURLWithPath: "/tmp/\(UUID().uuidString)-cache.csv")
        let bundleURL = URL(fileURLWithPath: "/tmp/\(UUID().uuidString)-bundle.csv")
        let cwd = "/tmp/\(UUID().uuidString)-cwd"
        let cwdURL = URL(fileURLWithPath: cwd).appendingPathComponent("relays/online_relays_gps.csv")

        if let cacheCSV {
            fileStore.dataByURL[cacheURL] = Data(cacheCSV.utf8)
        }
        if let bundleCSV {
            fileStore.dataByURL[bundleURL] = Data(bundleCSV.utf8)
        }
        if let workingDirectoryCSV {
            fileStore.dataByURL[cwdURL] = Data(workingDirectoryCSV.utf8)
        }

        let defaultFetchData = Data((fetchCSV ?? bundleCSV ?? cacheCSV ?? "relay url,lat,lon\nfallback.example,0,0\n").utf8)
        let fetcher = FetchProbe(responses: fetchResults, defaultData: defaultFetchData)
        let retryRecorder = RetryDelayRecorder()
        let readData: @Sendable (URL) -> Data? = { url in
            readDataObserver?()
            return fileStore[url]
        }
        let cacheURLProvider: @Sendable () -> URL? = {
            cacheURLObserver?()
            return cacheURL
        }
        let bundleCandidates: [URL] = bundleCSV == nil ? [] : [bundleURL]
        let bundledCSVURLsProvider: @Sendable () -> [URL] = {
            bundleURLsObserver?()
            return bundleCandidates
        }
        let workingDir: String? = workingDirectoryCSV == nil ? nil : cwd
        let currentDirectoryPathProvider: @Sendable () -> String? = {
            workingDir
        }

        let dependencies = GeoRelayDirectoryDependencies(
            userDefaults: userDefaults,
            notificationCenter: notificationCenter,
            now: { clock.now },
            remoteURL: URL(string: "https://example.com/nostr_relays.csv")!,
            fetchInterval: 60,
            refreshCheckInterval: 0,
            retryInitialSeconds: 5,
            retryMaxSeconds: 40,
            awaitTorReady: awaitTorReady,
            makeFetchData: {
                fetchFactoryObserver?()
                return { request in
                    await fetchObserver?()
                    return try await fetcher.fetch(request)
                }
            },
            readData: readData,
            writeData: { data, url in
                fileStore[url] = data
            },
            cacheURL: cacheURLProvider,
            bundledCSVURLs: bundledCSVURLsProvider,
            currentDirectoryPath: currentDirectoryPathProvider,
            retrySleep: { delay in
                await retryRecorder.record(delay)
                if let retrySleepObserver {
                    await retrySleepObserver()
                }
            },
            activeNotificationName: activeNotificationName,
            autoStart: autoStart,
            validationPolicy: validationPolicy,
            isNetworkActivationAllowed: isNetworkActivationAllowed
        )

        return GeoRelayHarness(
            dependencies: dependencies,
            clock: clock,
            fileStore: fileStore,
            fetcher: fetcher,
            retryRecorder: retryRecorder,
            userDefaults: userDefaults,
            notificationCenter: notificationCenter,
            cacheURL: cacheURL
        )
    }

    /// Polls until `condition` holds. The timeout is deliberately generous:
    /// constrained CI runners (2-core, serialized testing) can starve the
    /// detached utility-priority fetch task for seconds before it runs, and
    /// a successful wait returns as soon as the condition becomes true.
    /// Default deliberately far larger than the work being awaited.
    ///
    /// The directory performs its fetch in a `Task.detached(priority: .utility)`,
    /// and utility priority competes with every other suite on a CI runner. At
    /// ten seconds the retry-scheduling test timed out at exactly 10.06s with
    /// the retry never scheduled — which reads like a missing retry rather than
    /// a starved background task. Returning as soon as the condition holds means
    /// a longer deadline only extends the genuine-failure case.
    private func waitUntil(
        timeout: TimeInterval = TestConstants.settleTimeout,
        condition: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }
}

private struct GeoRelayHarness {
    let dependencies: GeoRelayDirectoryDependencies
    let clock: MutableGeoClock
    let fileStore: InMemoryFileStore
    let fetcher: FetchProbe
    let retryRecorder: RetryDelayRecorder
    let userDefaults: UserDefaults
    let notificationCenter: NotificationCenter
    let cacheURL: URL
}

private final class MutableGeoClock {
    var now: Date

    init(now: Date) {
        self.now = now
    }
}

private final class InMemoryFileStore: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL: Data] = [:]

    var dataByURL: [URL: Data] {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }

    subscript(url: URL) -> Data? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage[url]
        }
        set {
            lock.lock()
            storage[url] = newValue
            lock.unlock()
        }
    }
}

private actor FetchProbe {
    private var responses: [Result<Data, Error>]
    private let defaultData: Data
    private(set) var requestCount = 0

    init(responses: [Result<Data, Error>], defaultData: Data) {
        self.responses = responses
        self.defaultData = defaultData
    }

    func fetch(_ request: URLRequest) async throws -> Data {
        _ = request
        requestCount += 1
        if !responses.isEmpty {
            return try responses.removeFirst().get()
        }
        return defaultData
    }

    func recordedRequestCount() -> Int {
        requestCount
    }
}

private actor RetryDelayRecorder {
    private(set) var delays: [TimeInterval] = []

    func record(_ delay: TimeInterval) {
        delays.append(delay)
    }

    func recordedDelays() -> [TimeInterval] {
        delays
    }
}

private actor MainThreadRecorder {
    private var values: [Bool] = []

    func record(_ value: Bool) {
        values.append(value)
    }

    func recordedValues() -> [Bool] {
        values
    }
}

private final class EventOrderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func record(_ event: String) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func recordedEvents() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private final class ThreadFlagRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var flags: [Bool] = []

    func record(_ isMain: Bool) {
        lock.lock()
        flags.append(isMain)
        lock.unlock()
    }

    func recordedFlags() -> [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return flags
    }
}

private final class AsyncPauseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var didPause = false
    private var released = false
    private var pauseContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func awaitPause() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if didPause {
                lock.unlock()
                cont.resume()
            } else {
                pauseContinuation = cont
                lock.unlock()
            }
        }
    }

    func pause() async {
        await withCheckedContinuation { cont in
            lock.lock()
            didPause = true
            let pauseCont = pauseContinuation
            pauseContinuation = nil
            if released {
                lock.unlock()
                pauseCont?.resume()
                cont.resume()
            } else {
                releaseContinuation = cont
                lock.unlock()
                pauseCont?.resume()
            }
        }
    }

    func release() {
        lock.lock()
        released = true
        let releaseCont = releaseContinuation
        releaseContinuation = nil
        lock.unlock()
        releaseCont?.resume()
    }
}

private enum GeoRelayTestError: Error {
    case network
}

private func isExecutingOnMainThread() -> Bool {
    Thread.isMainThread
}

private final class StubSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var continuation: CheckedContinuation<Bool, Never>?

    func signal() {
        let pending: CheckedContinuation<Bool, Never>? = lock.withLock {
            signaled = true
            let cont = continuation
            continuation = nil
            return cont
        }
        pending?.resume(returning: true)
    }

    func wait(timeoutNanoseconds: UInt64 = 2_000_000_000) async -> Bool {
        await withCheckedContinuation { cont in
            let resumeImmediately: Bool = lock.withLock {
                if signaled {
                    return true
                }
                continuation = cont
                return false
            }
            if resumeImmediately {
                cont.resume(returning: true)
                return
            }
            Task.detached { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                guard let self else { return }
                let timedOut: CheckedContinuation<Bool, Never>? = self.lock.withLock {
                    guard !self.signaled, let pending = self.continuation else { return nil }
                    self.continuation = nil
                    return pending
                }
                timedOut?.resume(returning: false)
            }
        }
    }
}

private final class BoundedReaderStubURLProtocol: URLProtocol, @unchecked Sendable {
    enum StubBehavior: @unchecked Sendable {
        case chunks(statusCode: Int, expectedContentLength: Int64?, chunks: [Data])
        case redirect(statusCode: Int, targetURL: URL)
        case hangUntilCancelled(started: StubSignal, stopped: StubSignal)
    }

    private struct RegistryState: @unchecked Sendable {
        var behaviorsByURL: [URL: StubBehavior] = [:]
        var requestsByURL: [URL: Int] = [:]
        var stopCountsByURL: [URL: Int] = [:]
    }

    private static let registry = OSAllocatedUnfairLock(initialState: RegistryState())

    private let stateLock = NSLock()
    private var stopped = false
    private var stopSignal: StubSignal?

    static func register(url: URL, behavior: StubBehavior) {
        registry.withLock {
            $0.behaviorsByURL[url] = behavior
            $0.requestsByURL[url] = 0
            $0.stopCountsByURL[url] = 0
        }
    }

    static func unregister(url: URL) {
        registry.withLock {
            $0.behaviorsByURL.removeValue(forKey: url)
            $0.requestsByURL.removeValue(forKey: url)
            $0.stopCountsByURL.removeValue(forKey: url)
        }
    }

    static func requestCount(for url: URL) -> Int {
        registry.withLock { $0.requestsByURL[url] ?? 0 }
    }

    static func stopCount(for url: URL) -> Int {
        registry.withLock { $0.stopCountsByURL[url] ?? 0 }
    }

    override static func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        return registry.withLock { $0.behaviorsByURL[url] != nil }
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let behavior: StubBehavior? = Self.registry.withLock {
            $0.requestsByURL[url, default: 0] += 1
            return $0.behaviorsByURL[url]
        }

        guard let behavior else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        switch behavior {
        case .chunks(let statusCode, let expectedContentLength, let chunks):
            var headers: [String: String] = [:]
            if let expectedContentLength {
                headers["Content-Length"] = "\(expectedContentLength)"
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers.isEmpty ? nil : headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                if isStopped { return }
                client?.urlProtocol(self, didLoad: chunk)
            }
            if !isStopped {
                client?.urlProtocolDidFinishLoading(self)
            }

        case .redirect(let statusCode, let targetURL):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": targetURL.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: targetURL), redirectResponse: response)
            if !isStopped {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            if !isStopped {
                client?.urlProtocolDidFinishLoading(self)
            }

        case .hangUntilCancelled(let started, let stopped):
            stateLock.withLock {
                stopSignal = stopped
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            started.signal()
        }
    }

    override func stopLoading() {
        let signalToFire: StubSignal? = stateLock.withLock {
            stopped = true
            let signal = stopSignal
            stopSignal = nil
            return signal
        }
        if let url = request.url {
            Self.registry.withLock {
                $0.stopCountsByURL[url, default: 0] += 1
            }
        }
        signalToFire?.signal()
    }

    private var isStopped: Bool {
        stateLock.withLock { stopped }
    }
}
