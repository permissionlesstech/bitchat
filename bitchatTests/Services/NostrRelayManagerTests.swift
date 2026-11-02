import BitFoundation
import Combine
import os
import Tor
import XCTest
@testable import bitchat

@MainActor
final class NostrRelayManagerTests: XCTestCase {
    private let expectedDefaultRelayCount = 4

    func test_connect_directMode_connectsExistingDefaultRelaysWhenActivationBecomesAllowed() async {
        let context = makeContext(permission: .authorized, activationAllowed: false)

        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)
        context.activationAllowed.value = true

        context.manager.connect()

        let connected = await waitUntil {
            context.sessionFactory.requestedURLs.count == self.expectedDefaultRelayCount &&
            context.manager.relays.allSatisfy(\.isConnected)
        }
        XCTAssertTrue(connected)
    }

    func test_permissionPublisher_addsAndRemovesDefaultRelays() async {
        let context = makeContext(permission: .denied, favorites: [])

        XCTAssertEqual(context.manager.getRelayStatuses().count, 0)

        context.permissionSubject.send(.authorized)

        let defaultRelaysConnected = await waitUntil {
            context.manager.getRelayStatuses().count == self.expectedDefaultRelayCount &&
            context.manager.relays.allSatisfy(\.isConnected)
        }
        XCTAssertTrue(defaultRelaysConnected)

        context.permissionSubject.send(.denied)

        let defaultRelaysRemoved = await waitUntil {
            context.manager.getRelayStatuses().isEmpty
        }
        XCTAssertTrue(defaultRelaysRemoved)
        XCTAssertEqual(context.sessionFactory.allConnections.count, expectedDefaultRelayCount)
        XCTAssertTrue(context.sessionFactory.allConnections.allSatisfy { $0.cancelCallCount >= 1 })
    }

    /// A relay removed while its connection is queued behind Tor bootstrap
    /// must stay removed: draining the pending set used to resurrect it,
    /// because `dropRelays` never touched `pendingTorConnectionURLs` and a
    /// custom relay is in neither the default set nor the allow-list filter.
    func test_relayRemovedWhileWaitingForTor_staysRemovedWhenTorBecomesReady() async {
        let customURL = "wss://custom-removed.example"
        let center = NotificationCenter()
        let customRelays = MutableRelayList(urls: [customURL])
        let context = makeContext(
            permission: .authorized,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: false,
            notificationCenter: center,
            customRelays: customRelays
        )

        // Defaults plus the custom relay all queue while Tor bootstraps.
        context.manager.connect()
        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)
        XCTAssertEqual(context.torWaiter.awaitCallCount, 1)

        // The relay is removed by hand before Tor is ready.
        customRelays.urls = []
        center.post(name: NostrRelaySettings.didChangeNotification, object: nil)
        // The settings sink hops through the main queue; let it land.
        try? await Task.sleep(nanoseconds: 20_000_000)

        context.torWaiter.resolve(true)

        let defaultsConnected = await waitUntil {
            context.sessionFactory.requestedURLs.count == self.expectedDefaultRelayCount
        }
        XCTAssertTrue(defaultsConnected)
        XCTAssertFalse(
            context.sessionFactory.requestedURLs.contains(customURL),
            "a relay removed while Tor was bootstrapping must not reconnect when the pending queue drains"
        )
    }

    func test_connect_waitsForTorReadinessBeforeCreatingSessions() async {
        let context = makeContext(permission: .authorized, userTorEnabled: true, torEnforced: true, torIsReady: false)

        context.manager.connect()

        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)

        context.torWaiter.resolve(true)

        let connectedAfterTorReady = await waitUntil {
            context.sessionFactory.requestedURLs.count == self.expectedDefaultRelayCount &&
            context.manager.relays.allSatisfy(\.isConnected)
        }
        XCTAssertTrue(connectedAfterTorReady)
    }

    func test_connect_coalescesRepeatedCallsWhileWaitingForTor() async {
        let context = makeContext(permission: .authorized, userTorEnabled: true, torEnforced: true, torIsReady: false)

        context.manager.connect()
        context.manager.connect()
        context.manager.connect()

        XCTAssertEqual(context.torWaiter.awaitCallCount, 1)
        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)

        context.torWaiter.resolve(true)

        let connectedAfterTorReady = await waitUntil {
            context.sessionFactory.requestedURLs.count == self.expectedDefaultRelayCount &&
            context.manager.relays.allSatisfy(\.isConnected)
        }
        XCTAssertTrue(connectedAfterTorReady)
    }

    func test_connect_whenTorReadinessFailsDoesNotCreateSessions() async {
        let context = makeContext(permission: .authorized, userTorEnabled: true, torEnforced: true, torIsReady: false)

        context.manager.connect()
        context.torWaiter.resolve(false)
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)
        XCTAssertFalse(context.manager.isConnected)
    }

    func test_connect_retriesTorWaitAndConnectsWhenTorBecomesReady() async {
        let context = makeContext(permission: .authorized, userTorEnabled: true, torEnforced: true, torIsReady: false)

        context.manager.connect()
        XCTAssertEqual(context.torWaiter.awaitCallCount, 1)

        context.torWaiter.resolve(false)

        // A failed wait re-queues the same targets and waits again instead of dropping them.
        XCTAssertEqual(context.torWaiter.awaitCallCount, 2)
        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)

        context.torWaiter.resolve(true)

        let connected = await waitUntil {
            context.sessionFactory.requestedURLs.count == self.expectedDefaultRelayCount &&
            context.manager.relays.allSatisfy(\.isConnected)
        }
        XCTAssertTrue(connected)
    }

    func test_subscribe_unblocksDeferredEOSEWhenTorWaitAttemptsExhausted() async {
        let relayURL = "wss://tor-eose-unblock.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "tor-sub-unblock",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        for _ in 0..<TransportConfig.nostrTorReadyMaxWaitAttempts {
            context.torWaiter.resolve(false)
        }

        // Fail-closed (no sessions), but the EOSE caller is unblocked.
        XCTAssertEqual(eoseCount, 1)
        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)
    }

    func test_subscribe_parkedEOSEFiresAfterFallbackTimeoutWhenTorNeverBecomesReady() async {
        let relayURL = "wss://tor-eose-parked-fallback.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "tor-parked-fallback",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        // Parking the callback schedules the normal EOSE fallback, not just
        // the Tor retry-exhaustion unblock (~minutes later).
        XCTAssertEqual(context.scheduler.scheduled.first?.delay, TransportConfig.nostrSubscriptionEOSEFallbackSeconds)
        XCTAssertEqual(eoseCount, 0)

        context.scheduler.runNext()
        let unblocked = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(unblocked)
        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)

        // A later retry-exhaustion unblock must not fire the callback again.
        for _ in 0..<TransportConfig.nostrTorReadyMaxWaitAttempts {
            context.torWaiter.resolve(false)
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 1)
    }

    func test_subscribe_parkedEOSEFallbackIsNoOpWhenTorRecoversFirst() async throws {
        let relayURL = "wss://tor-eose-parked-recover.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "tor-parked-recover",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        // Tor recovers before the fallback fires; the callback is promoted to
        // a real EOSE tracker when the subscription flushes.
        context.torWaiter.resolve(true)
        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)

        // The parked fallback (scheduled first) is now a no-op.
        context.scheduler.runNext()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 0)

        // The real EOSE still completes the initial load exactly once...
        try context.sessionFactory.latestConnection(for: relayURL)?.emitEOSE(subscriptionID: "tor-parked-recover")
        let eoseCompleted = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(eoseCompleted)

        // ...and the promoted tracker's own fallback does not double-fire.
        context.scheduler.runNext()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 1)
    }

    func test_subscribe_parkedEOSEFallbackIsNoOpAfterRetryExhaustionUnblock() async {
        let relayURL = "wss://tor-eose-parked-exhausted.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "tor-parked-exhausted",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        // Retry exhaustion unblocks the parked callback first.
        for _ in 0..<TransportConfig.nostrTorReadyMaxWaitAttempts {
            context.torWaiter.resolve(false)
        }
        XCTAssertEqual(eoseCount, 1)

        // The parked fallback finds nothing to do.
        context.scheduler.runNext()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 1)
    }

    func test_disconnect_unblocksTorParkedEOSECallbacksWithoutDoubleFire() async {
        let relayURL = "wss://tor-eose-disconnect.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "tor-parked-disconnect",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 1)
        XCTAssertEqual(context.scheduler.scheduled.count, 1)
        XCTAssertEqual(eoseCount, 0)

        context.manager.disconnect()
        XCTAssertEqual(eoseCount, 1)
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 0)

        // Running the invalidated fallback timer and resolving Tor must not double-fire.
        context.scheduler.runNext()
        context.torWaiter.resolve(true)
        await drainMainQueue()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 1)
    }

    func test_resetAllConnections_whileTorBootstrapping_unblocksParkedEOSEAndReplaysSubscription() async throws {
        let relayURL = "wss://tor-eose-reset.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "tor-parked-reset",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 1)
        XCTAssertEqual(eoseCount, 0)

        context.manager.resetAllConnections()
        XCTAssertEqual(eoseCount, 1)
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 0)

        // Pre-reset fallback timer is dead after connectionGeneration bumped.
        context.scheduler.runNext()
        await drainMainQueue()
        XCTAssertEqual(eoseCount, 1)

        // When Tor later finishes bootstrapping, the durable subscription still replays
        // without double-firing the already-unblocked EOSE callback.
        context.torWaiter.resolve(true)
        let replayed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?
                .sentStrings.contains { $0.contains("tor-parked-reset") } == true
        }
        XCTAssertTrue(replayed)

        try context.sessionFactory.latestConnection(for: relayURL)?.emitEOSE(subscriptionID: "tor-parked-reset")
        await drainMainQueue()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 1)
    }

    func test_dropRelayPools_withPruneIntent_unblocksParkedEOSEWhenSubscriptionRelaysEmpty() async {
        let relayOne = "wss://tor-drop-one.example"
        let relayTwo = "wss://tor-drop-two.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        var singleEOSECount = 0
        var multiEOSECount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "tor-drop-single",
            relayUrls: [relayOne],
            handler: { _ in },
            onEOSE: { singleEOSECount += 1 }
        )
        context.manager.subscribe(
            filter: makeFilter(),
            id: "tor-drop-multi",
            relayUrls: [relayOne, relayTwo],
            handler: { _ in },
            onEOSE: { multiEOSECount += 1 }
        )
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 2)
        XCTAssertEqual(context.scheduler.scheduled.count, 2)

        context.manager.dropRelayPools([RelayPoolKey(url: relayOne)], pruneSubscriptionIntent: true)
        XCTAssertEqual(singleEOSECount, 1)
        XCTAssertEqual(multiEOSECount, 0)
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 1)
        XCTAssertFalse(context.manager.hasRegisteredSubscription(id: "tor-drop-single"))
        XCTAssertTrue(context.manager.hasRegisteredSubscription(id: "tor-drop-multi"))

        // First fallback belonged to the already-unblocked single-relay subscription.
        context.scheduler.runNext()
        await drainMainQueue()
        XCTAssertEqual(singleEOSECount, 1)
        XCTAssertEqual(multiEOSECount, 0)

        // Second fallback unblocks the remaining multi-relay subscription once.
        context.scheduler.runNext()
        let multiUnblocked = await waitUntil { multiEOSECount == 1 }
        XCTAssertTrue(multiUnblocked)
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 0)
    }

    func test_locationNotesManager_unblocksLoadingStateWhenNostrRelayManagerDisconnectsDuringTorBootstrap() async {
        let relayURL = "wss://tor-notes-disconnect.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in [relayURL] },
            subscribe: { filter, id, relays, handler, onEOSE in
                context.manager.subscribe(
                    filter: filter,
                    id: id,
                    relayUrls: relays,
                    allowsEOSEGrace: true,
                    handler: handler,
                    onEOSE: onEOSE
                )
            },
            unsubscribe: { context.manager.unsubscribe(id: $0) },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in try NostrIdentity.generate() },
            now: { context.clock.now },
            anyRelayConnected: { context.manager.isAnyRelayConnected(among: $0) }
        )

        let notesManager = LocationNotesManager(geohash: "u4pruydq", dependencies: deps)
        defer { notesManager.cancel() }

        XCTAssertEqual(notesManager.state, .loading)
        XCTAssertFalse(notesManager.initialLoadComplete)
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 1)

        context.manager.disconnect()
        context.scheduler.runNext()
        await drainMainQueue()
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertTrue(notesManager.initialLoadComplete)
        XCTAssertEqual(notesManager.state, .connecting)
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 0)
    }

    func test_sendEvent_survivesFailedTorWaitAndSendsWhenTorRecovers() async throws {
        let relayURL = "wss://tor-send-retry.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        let event = try makeSignedEvent(content: "queued through tor stall")

        context.manager.sendEvent(event, to: [relayURL])

        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 1)
        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)

        context.torWaiter.resolve(false)
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 1)

        context.torWaiter.resolve(true)

        let sent = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1 &&
            context.manager.debugPendingMessageQueueCount == 0
        }
        XCTAssertTrue(sent)
    }

    func test_sendEvent_pendingQueueDropsOldestBeyondCap() async throws {
        let relayURL = "wss://tor-send-cap.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        let identity = try NostrIdentity.generate()

        for i in 0...(TransportConfig.nostrPendingSendQueueCap + 4) {
            let event = NostrEvent(
                pubkey: identity.publicKeyHex,
                createdAt: Date(),
                kind: .textNote,
                tags: [],
                content: "cap-\(i)"
            )
            context.manager.sendEvent(try event.sign(with: identity.schnorrSigningKey()), to: [relayURL])
        }

        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, TransportConfig.nostrPendingSendQueueCap)
    }

    func test_sendEvent_waitsForTorReadinessBeforeSending() async throws {
        let relayURL = "wss://tor-ready.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        let event = try makeSignedEvent(content: "deferred")

        context.manager.sendEvent(event, to: [relayURL])

        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)

        context.torWaiter.resolve(true)

        let sentAfterTorReady = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.messagesSent == 1
        }
        XCTAssertTrue(sentAfterTorReady)
    }

    func test_sendEvent_queuesUntilRelayIsMarkedConnected() async throws {
        let relayURL = "wss://connect-before-send.example"
        let context = makeContext(permission: .denied)
        let event = try makeSignedEvent(content: "wait for connected")

        context.manager.sendEvent(event, to: [relayURL])

        XCTAssertEqual(context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count, 0)
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 1)

        let sentAfterConnected = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1 &&
            context.manager.debugPendingMessageQueueCount == 0 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.messagesSent == 1
        }
        XCTAssertTrue(sentAfterConnected)
    }

    func test_sendEvent_queuesWhileBackgroundedAndFlushesWhenForegrounded() async throws {
        let relayURL = "wss://queue-flush.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            torIsForeground: false
        )
        let event = try makeSignedEvent(content: "queued")

        context.manager.sendEvent(event, to: [relayURL])
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)
        context.torForeground.value = true
        context.manager.ensureConnections(to: [relayURL])

        let flushed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.messagesSent == 1
        }
        XCTAssertTrue(flushed)
    }

    func test_sendEvent_sendFailureDoesNotIncrementMessageCount() async throws {
        let relayURL = "wss://send-failure.example"
        let context = makeContext(permission: .denied)
        context.sessionFactory.sendErrorByURL[relayURL] = NSError(domain: "send", code: 1)
        let event = try makeSignedEvent(content: "send failure")

        context.manager.sendEvent(event, to: [relayURL])

        let attempted = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(attempted)

        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(context.manager.relays.first(where: { $0.url == relayURL })?.messagesSent, 0)
    }

    func test_sendEventImmediately_allRejectsFailThenOKRetrySucceeds() async throws {
        let relays = [
            "wss://confirmed-reject-one.example",
            "wss://confirmed-reject-two.example"
        ]
        let context = makeContext(permission: .denied)
        context.manager.ensureConnections(to: relays)
        let connected = await waitUntil {
            relays.allSatisfy { relay in
                context.manager.relays.first(where: { $0.url == relay })?.isConnected == true
            }
        }
        XCTAssertTrue(connected)

        let event = try makeSignedEvent(content: "confirmed reject then retry")
        var results: [Bool] = []
        var completionsWereOnMain: [Bool] = []
        context.manager.sendEventImmediately(event, to: relays) {
            results.append($0)
            completionsWereOnMain.append(Thread.isMainThread)
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(results.isEmpty, "socket writes alone must not confirm durability")
        for relay in relays {
            try context.sessionFactory.latestConnection(for: relay)?.emitOK(
                eventID: event.id,
                success: false,
                reason: "rejected"
            )
        }
        let failedCompleted = await waitUntil { results.count == 1 }
        XCTAssertTrue(failedCompleted)
        XCTAssertEqual(results, [false])
        XCTAssertEqual(completionsWereOnMain, [true])
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 0)

        // The explicit rejection leaves the same event retryable.
        try? await Task.sleep(nanoseconds: 20_000_000)
        context.manager.sendEventImmediately(event, to: relays) {
            results.append($0)
            completionsWereOnMain.append(Thread.isMainThread)
        }
        try context.sessionFactory.latestConnection(for: relays[0])?.emitOK(
            eventID: event.id,
            success: true,
            reason: "accepted"
        )
        let successfulCompleted = await waitUntil { results.count == 2 }
        XCTAssertTrue(successfulCompleted)
        XCTAssertEqual(results, [false, true])
        XCTAssertEqual(completionsWereOnMain, [true, true])
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 0)
    }

    func test_sendEventImmediately_mixedRelayOKUsesAcceptedResultOnce() async throws {
        let relays = ["wss://confirmed-mixed-one.example", "wss://confirmed-mixed-two.example"]
        let context = makeContext(permission: .denied)
        context.manager.ensureConnections(to: relays)
        let connected = await waitUntil {
            relays.allSatisfy { relay in
                context.manager.relays.first(where: { $0.url == relay })?.isConnected == true
            }
        }
        XCTAssertTrue(connected)

        let event = try makeSignedEvent(content: "mixed confirmation")
        var results: [Bool] = []
        context.manager.sendEventImmediately(event, to: relays) { results.append($0) }
        try context.sessionFactory.latestConnection(for: relays[0])?.emitOK(
            eventID: event.id,
            success: false,
            reason: "policy"
        )
        try context.sessionFactory.latestConnection(for: relays[1])?.emitOK(
            eventID: event.id,
            success: true,
            reason: "accepted"
        )

        let completed = await waitUntil { results.count == 1 }
        XCTAssertTrue(completed)
        XCTAssertEqual(results, [true])
    }

    func test_sendEventImmediately_timeoutFailsAndIgnoresLateWriteAndOK() async throws {
        let relay = "wss://confirmed-timeout.example"
        let context = makeContext(permission: .denied)
        context.manager.ensureConnections(to: [relay])
        let connected = await waitUntil {
            context.manager.relays.first(where: { $0.url == relay })?.isConnected == true
        }
        XCTAssertTrue(connected)
        let connection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relay))
        connection.deferSendCompletions = true

        let event = try makeSignedEvent(content: "confirmation timeout")
        var results: [Bool] = []
        context.manager.sendEventImmediately(event, to: [relay]) { results.append($0) }
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(
            context.scheduler.scheduled.first?.delay,
            TransportConfig.nostrConfirmedSendAckTimeoutSeconds
        )

        context.scheduler.runNext()
        let timedOut = await waitUntil { results.count == 1 }
        XCTAssertTrue(timedOut)
        XCTAssertEqual(results, [false])

        connection.flushDeferredSendCompletions()
        try connection.emitOK(eventID: event.id, success: true, reason: "late")
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(results, [false])
    }

    func test_sendEventImmediately_flushesToConnectingRelaysBeforeOKWithoutEnteringPendingQueue() async throws {
        let fastRelay = "wss://confirmed-fast.example"
        let slowRelay = "wss://confirmed-slow.example"
        let deadRelay = "wss://confirmed-dead.example"
        let context = makeContext(permission: .denied)
        context.sessionFactory.deferPingCompletionsByURL = [slowRelay, deadRelay]
        context.manager.ensureConnections(to: [fastRelay])
        let fastConnected = await waitUntil {
            context.manager.relays.first(where: { $0.url == fastRelay })?.isConnected == true
        }
        XCTAssertTrue(fastConnected)

        // 1. If the already-connected relay rejects with OK=false while slowRelay
        // is still handshaking, slowRelay flushes on connect and rescues the send,
        // while an unreachable third relay never leaks into the volatile pending queue.
        let rescueEvent = try makeSignedEvent(content: "rescue on slow relay")
        var rescueResults: [Bool] = []
        context.manager.sendEventImmediately(rescueEvent, to: [fastRelay, slowRelay, deadRelay]) {
            rescueResults.append($0)
        }

        let fastConnection = try XCTUnwrap(context.sessionFactory.latestConnection(for: fastRelay))
        try fastConnection.emitOK(
            eventID: rescueEvent.id,
            success: false,
            reason: "rate-limited"
        )
        XCTAssertTrue(rescueResults.isEmpty)

        let slowConnection = try XCTUnwrap(context.sessionFactory.latestConnection(for: slowRelay))
        let completeSlowPing = try XCTUnwrap(slowConnection.popPendingPingHandler())
        completeSlowPing(nil)
        let slowSent = await waitUntil {
            slowConnection.sentStrings.contains(where: { $0.contains(rescueEvent.id) })
        }
        XCTAssertTrue(slowSent)

        try slowConnection.emitOK(
            eventID: rescueEvent.id,
            success: true,
            reason: "accepted"
        )
        let rescued = await waitUntil { rescueResults == [true] }
        XCTAssertTrue(rescued)
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 0)

        // 2. When a connected relay confirms immediately while another relay is
        // still connecting and deadRelay never completes its handshake, the caller
        // succeeds right away, messageQueue stays empty, and the slower relay
        // still receives the event as soon as its handshake finishes.
        let delayedRelay = "wss://confirmed-delayed.example"
        context.sessionFactory.deferPingCompletionsByURL.insert(delayedRelay)
        let directEvent = try makeSignedEvent(content: "non-queueing confirmed send")
        var directResults: [Bool] = []
        context.manager.sendEventImmediately(directEvent, to: [fastRelay, delayedRelay, deadRelay]) {
            directResults.append($0)
        }
        try fastConnection.emitOK(
            eventID: directEvent.id,
            success: true,
            reason: "accepted"
        )
        let directConfirmed = await waitUntil { directResults == [true] }
        XCTAssertTrue(directConfirmed)
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 0)

        let delayedConnection = try XCTUnwrap(context.sessionFactory.latestConnection(for: delayedRelay))
        let completeDelayedPing = try XCTUnwrap(delayedConnection.popPendingPingHandler())
        completeDelayedPing(nil)
        let delayedSent = await waitUntil {
            delayedConnection.sentStrings.contains(where: { $0.contains(directEvent.id) })
        }
        XCTAssertTrue(delayedSent)
        XCTAssertEqual(directResults, [true])
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 0)
    }

    func test_sendEventImmediately_staleRejectionFromReplacedAttemptDoesNotFailRetry() async throws {
        let relay = "wss://confirmed-retry-race.example"
        let context = makeContext(permission: .denied)
        context.manager.ensureConnections(to: [relay])
        let connected = await waitUntil {
            context.manager.relays.first(where: { $0.url == relay })?.isConnected == true
        }
        XCTAssertTrue(connected)

        let connection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relay))
        let event = try makeSignedEvent(content: "same event id retry")
        var firstResults: [Bool] = []
        var secondResults: [Bool] = []

        context.manager.sendEventImmediately(event, to: [relay]) { firstResults.append($0) }
        context.manager.sendEventImmediately(event, to: [relay]) { secondResults.append($0) }
        XCTAssertEqual(firstResults, [false])
        XCTAssertTrue(secondResults.isEmpty)

        // Late OK=false from Attempt 1's frame must not prematurely fail Attempt 2.
        try connection.emitOK(eventID: event.id, success: false, reason: "rate-limited")
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(secondResults.isEmpty)

        // Attempt 2's own OK=true succeeds cleanly.
        try connection.emitOK(eventID: event.id, success: true, reason: "accepted")
        let secondConfirmed = await waitUntil { secondResults == [true] }
        XCTAssertTrue(secondConfirmed)
    }

    func test_sendEventImmediately_failedSupersededWriteDoesNotDelayRetryRejection() async throws {
        for rejectFirst in [false, true] {
            let relay = "wss://confirmed-inherited-write.example"
            let context = makeContext(permission: .denied)
            context.manager.ensureConnections(to: [relay])
            let connected = await waitUntil {
                context.manager.relays.first(where: { $0.url == relay })?.isConnected == true
            }
            XCTAssertTrue(connected)
            let connection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relay))
            let event = try makeSignedEvent(content: "same event id with pending write")
            var firstResults: [Bool] = []
            var retryResults: [Bool] = []

            connection.deferSendCompletions = true
            context.manager.sendEventImmediately(event, to: [relay]) { firstResults.append($0) }
            connection.deferSendCompletions = false
            context.manager.sendEventImmediately(event, to: [relay]) { retryResults.append($0) }
            XCTAssertEqual(firstResults, [false])
            XCTAssertTrue(retryResults.isEmpty)

            if rejectFirst {
                try connection.emitOK(eventID: event.id, success: false, reason: "rejected")
            }
            connection.flushDeferredSendCompletions(errorOverride: URLError(.networkConnectionLost))
            if !rejectFirst {
                try connection.emitOK(eventID: event.id, success: false, reason: "rejected")
            }
            let finished = await waitUntil { retryResults == [false] }
            XCTAssertTrue(finished, "No ACK is outstanding, rejectFirst=\(rejectFirst)")
        }
    }

    func test_subscribe_emptyTargetSetDoesNotPoisonCoalesceWindow() async throws {
        let context = makeContext(permission: .denied, favorites: [])
        let filter = NostrFilter.giftWrapsFor(
            pubkey: String(repeating: "a", count: 64),
            since: Date(timeIntervalSince1970: 1_700_000_000)
        )

        // While default relays are disallowed, subscribing to "chat-messages"
        // yields an empty target set and cannot register.
        context.manager.subscribe(filter: filter, id: "chat-messages") { _ in }
        XCTAssertFalse(context.manager.hasRegisteredSubscription(id: "chat-messages"))

        // Immediately afterward (within the 1s coalesce window), policy opens
        // default relays: retrying the exact same subscription ID must succeed
        // instead of being dropped by the coalesce window.
        context.permissionSubject.send(.authorized)
        let policyOpened = await waitUntil { context.manager.allowDefaultRelays }
        XCTAssertTrue(policyOpened)

        context.manager.subscribe(filter: filter, id: "chat-messages") { _ in }
        XCTAssertTrue(context.manager.hasRegisteredSubscription(id: "chat-messages"))
    }

    func test_hasFollowedAuthors_opensDefaultRelayPolicyWithoutPermissionOrFavorites() async throws {
        let followedSubject = CurrentValueSubject<Bool, Never>(false)
        let context = makeContext(
            permission: .denied,
            favorites: [],
            hasFollowedAuthorsSubject: followedSubject
        )
        let filter = NostrFilter.authorNotes([String(repeating: "b", count: 64)])

        XCTAssertFalse(context.manager.allowDefaultRelays)
        context.manager.subscribe(filter: filter, id: "homefeed-following-test") { _ in }
        XCTAssertFalse(context.manager.hasRegisteredSubscription(id: "homefeed-following-test"))

        followedSubject.send(true)
        let policyOpened = await waitUntil { context.manager.allowDefaultRelays }
        XCTAssertTrue(policyOpened)

        context.manager.subscribe(filter: filter, id: "homefeed-following-test") { _ in }
        XCTAssertTrue(context.manager.hasRegisteredSubscription(id: "homefeed-following-test"))

        followedSubject.send(false)
        let policyClosed = await waitUntil { !context.manager.allowDefaultRelays }
        XCTAssertTrue(policyClosed)
    }

    func test_resolveIsolationContext_authorKeyedPublicReadsUseFeedContext() throws {
        let context = makeContext(permission: .authorized)
        let author = String(repeating: "b", count: 64)

        func resolved(
            _ filter: NostrFilter,
            explicit: TorURLSession.IsolationContext? = nil
        ) throws -> TorURLSession.IsolationContext {
            let request = try JSONEncoder().encode(NostrRequest.subscribe(id: "sub", filters: [filter]))
            return context.manager.resolveIsolationContext(
                explicit: explicit,
                forFilter: filter,
                encodedRequestData: request
            )
        }

        // Home Feed follow notes and kind-0 profile lookups: their own context.
        XCTAssertEqual(try resolved(.authorNotes([author])), .nostrFeed)
        XCTAssertEqual(try resolved(.authorProfiles([author])), .nostrFeed)

        // An explicit context still wins (the per-place follow subscriptions).
        XCTAssertEqual(try resolved(.authorNotes([author]), explicit: .nostrGeo("9q8yy")), .nostrGeo("9q8yy"))

        // Everything else keeps its context.
        XCTAssertEqual(try resolved(.giftWrapsFor(pubkey: author)), .nostrDM)
        XCTAssertEqual(try resolved(.geohashFeed(["9q8yy"])), .nostrGeo("9q8yy"))

        var otherKind = NostrFilter()
        otherKind.authors = [author]
        otherKind.kinds = [10_050]
        XCTAssertEqual(try resolved(otherKind), .nostrDM)

        var mixedKinds = NostrFilter()
        mixedKinds.authors = [author]
        mixedKinds.kinds = [
            NostrProtocol.EventKind.textNote.rawValue,
            NostrProtocol.EventKind.reaction.rawValue
        ]
        XCTAssertEqual(try resolved(mixedKinds), .nostrDM)

        XCTAssertEqual(try resolved(.authorNotes([])), .nostrDM)
    }

    func test_sendEvent_queueIsPrunedWhenDefaultRelaysAreRevoked() async throws {
        let context = makeContext(
            permission: .authorized,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            torIsForeground: false
        )
        let event = try makeSignedEvent(content: "queued default")

        context.manager.sendEvent(event)

        let queued = await waitUntil {
            context.manager.debugPendingMessageQueueCount == 1
        }
        XCTAssertTrue(queued)

        context.permissionSubject.send(.denied)

        let cleared = await waitUntil {
            context.manager.debugPendingMessageQueueCount == 0 &&
            context.manager.relays.isEmpty
        }
        XCTAssertTrue(cleared)
    }

    func test_sendEvent_nonQueueingGeoPresenceIsDroppedWhenRelayDisconnectedAndNotFlushedOnReconnect() async throws {
        let geoRelay = "wss://geo-presence.example"
        let context = makeContext(
            permission: .authorized,
            favorites: [Data([0x01])]
        )
        context.sessionFactory.pingErrorByURL[geoRelay] = NSError(domain: "ping", code: 1)

        let identity = try NostrIdentity.generate()
        let presence = try NostrProtocol.createGeohashPresenceEvent(
            geohash: "9q8yy",
            senderIdentity: identity
        )

        context.manager.sendEvent(
            presence,
            to: [geoRelay],
            queueIfDisconnected: false,
            requiresLocationAuthorization: true
        )

        let reconnectScheduled = await waitUntil {
            !context.scheduler.scheduled.isEmpty
        }
        XCTAssertTrue(reconnectScheduled)
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 0)

        context.permissionSubject.send(.denied)
        context.sessionFactory.pingErrorByURL[geoRelay] = nil
        while !context.scheduler.scheduled.isEmpty {
            context.scheduler.runNext()
        }

        let reconnected = await waitUntil {
            context.manager.getRelayStatuses().contains { $0.url == geoRelay && $0.isConnected }
        }
        XCTAssertTrue(reconnected)
        let sentEventFrames = (context.sessionFactory.connectionsByURL[geoRelay] ?? [])
            .flatMap(\.sentStrings)
            .filter { $0.contains("\"EVENT\"") }
        XCTAssertTrue(sentEventFrames.isEmpty)
    }

    func test_sendEvent_nonQueueingGeoPresenceStillSendsWhenRelayConnected() async throws {
        let geoRelay = "wss://geo-presence-connected.example"
        let context = makeContext(permission: .authorized)
        context.manager.ensureConnections(to: [geoRelay], isolationContext: .nostrGeo("9q8yy"))

        let connected = await waitUntil {
            context.manager.getRelayStatuses().contains { $0.url == geoRelay && $0.isConnected }
        }
        XCTAssertTrue(connected)

        let identity = try NostrIdentity.generate()
        let presence = try NostrProtocol.createGeohashPresenceEvent(
            geohash: "9q8yy",
            senderIdentity: identity
        )

        context.manager.sendEvent(
            presence,
            to: [geoRelay],
            queueIfDisconnected: false,
            requiresLocationAuthorization: true
        )

        let sent = await waitUntil {
            context.sessionFactory.latestConnection(for: geoRelay)?.sentStrings.contains { $0.contains(presence.id) } == true
        }
        XCTAssertTrue(sent)
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 0)
    }

    func test_sendEvent_queuedDeviceLocationEventIsPurgedOnRevocationEvenWithMutualFavorite() async throws {
        let geoRelay = "wss://geo-bridge.example"
        let context = makeContext(
            permission: .authorized,
            favorites: [Data([0x02])]
        )
        context.sessionFactory.pingErrorByURL[geoRelay] = NSError(domain: "ping", code: 1)

        let deviceLocationEvent = try makeSignedEvent(content: "own bridge cell")
        let explicitEvent = try makeSignedEvent(content: "explicit remote post")

        context.manager.sendEvent(
            deviceLocationEvent,
            to: [geoRelay],
            queueIfDisconnected: true,
            requiresLocationAuthorization: true
        )
        context.manager.sendEvent(
            explicitEvent,
            to: [geoRelay],
            queueIfDisconnected: true,
            requiresLocationAuthorization: false
        )

        let queued = await waitUntil {
            context.manager.debugPendingMessageQueueCount == 2 &&
            !context.scheduler.scheduled.isEmpty
        }
        XCTAssertTrue(queued)

        context.permissionSubject.send(.denied)
        let pruned = await waitUntil {
            context.manager.debugPendingMessageQueueCount == 1
        }
        XCTAssertTrue(pruned)

        context.sessionFactory.pingErrorByURL[geoRelay] = nil
        while !context.scheduler.scheduled.isEmpty {
            context.scheduler.runNext()
        }

        let explicitFlushed = await waitUntil {
            (context.sessionFactory.connectionsByURL[geoRelay] ?? [])
                .flatMap(\.sentStrings)
                .contains { $0.contains(explicitEvent.id) }
        }
        XCTAssertTrue(explicitFlushed)
        let sentEventFrames = (context.sessionFactory.connectionsByURL[geoRelay] ?? [])
            .flatMap(\.sentStrings)
            .filter { $0.contains("\"EVENT\"") }
        XCTAssertFalse(sentEventFrames.contains { $0.contains(deviceLocationEvent.id) })
    }

    func test_defaultRelayPolicyClosurePreservesAndReplaysDefaultSubscriptionOnReopen() async throws {
        let context = makeContext(permission: .authorized)
        context.manager.connect()

        let defaultURL = try XCTUnwrap(NostrRelayManager.builtInRelayURLs.first)
        let initialConnected = await waitUntil {
            context.manager.getRelayStatuses().contains { $0.url == defaultURL && $0.isConnected }
        }
        XCTAssertTrue(initialConnected)

        context.manager.subscribe(
            filter: makeFilter(),
            id: "home-following",
            relayUrls: nil
        ) { _ in }

        let initialSubSent = await waitUntil {
            context.sessionFactory.latestConnection(for: defaultURL)?.sentStrings.contains {
                $0.contains("\"REQ\",\"home-following\"")
            } == true
        }
        XCTAssertTrue(initialSubSent)

        // Temporarily revoke location permission (on Mesh with no favorites/groups),
        // which closes default relays without unsubscribing Home Feed Following.
        context.permissionSubject.send(.denied)
        let closed = await waitUntil {
            !context.manager.getRelayStatuses().contains { $0.url == defaultURL }
        }
        XCTAssertTrue(closed)

        // Restore location permission: default relays reopen and must replay
        // the preserved default-relay subscription automatically.
        context.permissionSubject.send(.authorized)
        let replayed = await waitUntil {
            guard let conn = context.sessionFactory.latestConnection(for: defaultURL) else { return false }
            return conn.sentStrings.contains { $0.contains("\"REQ\",\"home-following\"") }
        }
        XCTAssertTrue(replayed)
    }

    func test_connect_doesNothingWhenActivationIsDisallowed() {
        let context = makeContext(permission: .authorized, activationAllowed: false)

        context.manager.connect()

        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)
        XCTAssertFalse(context.manager.isConnected)
    }

    func test_ensureConnections_deduplicatesRelayURLs() async {
        let relayOne = "wss://relay-one.example"
        let relayTwo = "wss://relay-two.example"
        let context = makeContext(permission: .denied)

        context.manager.ensureConnections(to: [relayOne, "wss://relay-one.example:443/", "WSS://RELAY-TWO.EXAMPLE:443"])

        let connected = await waitUntil {
            Set(context.manager.getRelayStatuses().map(\.url)) == Set([relayOne, relayTwo]) &&
            context.manager.relays.allSatisfy(\.isConnected)
        }
        XCTAssertTrue(connected)
        XCTAssertEqual(context.sessionFactory.requestedURLs, [relayOne, relayTwo])
    }

    func test_ensureConnections_coalescesTargetsWhileWaitingForTor() async {
        let relayOne = "wss://tor-one.example"
        let relayTwo = "wss://tor-two.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)

        context.manager.ensureConnections(to: [relayOne])
        context.manager.ensureConnections(to: [relayTwo, relayOne])

        XCTAssertEqual(context.torWaiter.awaitCallCount, 1)
        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)

        context.torWaiter.resolve(true)

        let connected = await waitUntil {
            Set(context.sessionFactory.requestedURLs) == Set([relayOne, relayTwo]) &&
            context.manager.relays.allSatisfy(\.isConnected)
        }
        XCTAssertTrue(connected)
    }

    func test_subscribe_coalescesRapidDuplicateRequests() async {
        let relayURL = "wss://subscribe.example"
        let context = makeContext(permission: .denied)
        let filter = makeFilter()

        context.manager.subscribe(filter: filter, id: "sub", relayUrls: [relayURL], handler: { _ in })

        let firstSent = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(firstSent)

        context.clock.now = context.clock.now.addingTimeInterval(0.5)
        context.manager.subscribe(filter: filter, id: "sub", relayUrls: [relayURL], handler: { _ in })

        XCTAssertEqual(context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count, 1)
    }

    func test_subscribe_coalescesDuplicateRequestsBeforeTorReadyAndDefersEOSE() async throws {
        let relayURL = "wss://tor-subscribe-coalesce.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "tor-sub",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )
        context.manager.subscribe(
            filter: makeFilter(),
            id: "tor-sub",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        XCTAssertEqual(context.torWaiter.awaitCallCount, 1)
        XCTAssertEqual(context.manager.debugPendingSubscriptionCount(for: relayURL), 1)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 0)

        context.torWaiter.resolve(true)

        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)

        try context.sessionFactory.latestConnection(for: relayURL)?.emitEOSE(subscriptionID: "tor-sub")
        // Both coalesced subscribers receive their deferred EOSE completion.
        let eoseCompleted = await waitUntil { eoseCount == 2 }
        XCTAssertTrue(eoseCompleted)
    }

    func test_subscribe_sameActiveRequestDoesNotRequeue() async {
        let relayURL = "wss://active-subscribe.example"
        let context = makeContext(permission: .denied)
        let filter = makeFilter()

        context.manager.subscribe(filter: filter, id: "sub", relayUrls: [relayURL], handler: { _ in })

        let firstSent = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(firstSent)

        context.clock.now = context.clock.now.addingTimeInterval(2.0)
        context.manager.subscribe(filter: filter, id: "sub", relayUrls: [relayURL], handler: { _ in })
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count, 1)
        XCTAssertEqual(context.manager.debugPendingSubscriptionCount(for: relayURL), 0)
    }

    func test_subscribe_waitsForTorReadinessAndPreservesEOSECallback() async throws {
        let relayURL = "wss://tor-subscribe.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "tor-eose",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)

        context.torWaiter.resolve(true)
        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)

        try context.sessionFactory.latestConnection(for: relayURL)?.emitEOSE(subscriptionID: "tor-eose")
        let eoseCompleted = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(eoseCompleted)
    }

    func test_subscribe_withoutAllowedRelays_callsEOSEImmediatelyAndDoesNotFlushLater() async {
        let context = makeContext(permission: .denied)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "blocked-defaults",
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        XCTAssertEqual(eoseCount, 1)
        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)

        context.permissionSubject.send(.authorized)
        let connected = await waitUntil {
            context.sessionFactory.allConnections.count == self.expectedDefaultRelayCount &&
            context.manager.relays.allSatisfy(\.isConnected)
        }
        XCTAssertTrue(connected)
        XCTAssertTrue(context.sessionFactory.allConnections.allSatisfy { $0.sentStrings.isEmpty })
    }

    func test_permissionRevocation_clearsQueuedDefaultSubscriptions() async {
        let context = makeContext(
            permission: .authorized,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            torIsForeground: false
        )
        let defaultRelay = NostrRelayManager.builtInRelays[0]

        context.manager.subscribe(filter: makeFilter(), id: "queued-default", handler: { _ in })

        let queued = await waitUntil {
            context.manager.debugPendingSubscriptionCount(for: defaultRelay) == 1
        }
        XCTAssertTrue(queued)

        context.permissionSubject.send(.denied)

        let cleared = await waitUntil {
            context.manager.debugPendingSubscriptionCount(for: defaultRelay) == 0 &&
            context.manager.relays.isEmpty
        }
        XCTAssertTrue(cleared)
    }

    func test_unsubscribe_allowsResubscribeWithSameID() async {
        let relayURL = "wss://subscribe.example"
        let context = makeContext(permission: .denied)
        let filter = makeFilter()

        context.manager.subscribe(filter: filter, id: "sub", relayUrls: [relayURL], handler: { _ in })
        let initialSubscribeSent = await waitUntil {
            // Pending drops to 0 only after the REQ send completion marks it active.
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1 &&
            context.manager.debugPendingSubscriptionCount(for: relayURL) == 0
        }
        XCTAssertTrue(initialSubscribeSent)

        context.manager.unsubscribe(id: "sub")
        let closeSent = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 2
        }
        XCTAssertTrue(closeSent)

        context.clock.now = context.clock.now.addingTimeInterval(0.2)
        context.manager.subscribe(filter: filter, id: "sub", relayUrls: [relayURL], handler: { _ in })

        let resubscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 3
        }
        XCTAssertTrue(resubscribed)
    }

    func test_unsubscribe_tearsDownIdleNonDefaultRelayAfterGracePeriod() async {
        let relayURL = "wss://idle-geo.example"
        let context = makeContext(permission: .denied)
        let filter = makeFilter()

        context.manager.subscribe(filter: filter, id: "geo-sub", relayUrls: [relayURL], handler: { _ in })
        let subscribed = await waitUntil {
            // Pending drops to 0 only after the REQ send completion marks it active.
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1 &&
            context.manager.debugPendingSubscriptionCount(for: relayURL) == 0
        }
        XCTAssertTrue(subscribed)

        context.manager.unsubscribe(id: "geo-sub")
        let closeSent = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 2
        }
        XCTAssertTrue(closeSent)
        XCTAssertEqual(context.scheduler.scheduled.last?.delay, TransportConfig.nostrIdleRelayTeardownSeconds)

        context.scheduler.runNext()
        let tornDown = await waitUntil {
            context.manager.relays.allSatisfy { $0.url != relayURL } &&
            (context.sessionFactory.latestConnection(for: relayURL)?.cancelCallCount ?? 0) >= 1
        }
        XCTAssertTrue(tornDown)
    }

    func test_unsubscribe_cancelsIdleTeardownWhenResubscribedBeforeGracePeriodExpires() async {
        let relayURL = "wss://reused-geo.example"
        let context = makeContext(permission: .denied)
        let filter = makeFilter()

        context.manager.subscribe(filter: filter, id: "geo-sub", relayUrls: [relayURL], handler: { _ in })
        let subscribed = await waitUntil {
            // Pending drops to 0 only after the REQ send completion marks it active.
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1 &&
            context.manager.debugPendingSubscriptionCount(for: relayURL) == 0
        }
        XCTAssertTrue(subscribed)

        context.manager.unsubscribe(id: "geo-sub")
        XCTAssertEqual(context.scheduler.scheduled.count, 1)

        // Resubscribe before the idle grace period expires.
        context.clock.now = context.clock.now.addingTimeInterval(0.2)
        context.manager.subscribe(filter: filter, id: "geo-sub", relayUrls: [relayURL], handler: { _ in })
        let resubscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 3
        }
        XCTAssertTrue(resubscribed)

        // Firing the stale teardown timer must be a no-op.
        context.scheduler.runNext()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(context.manager.relays.contains(where: { $0.url == relayURL && $0.isConnected }))
        XCTAssertEqual(context.sessionFactory.latestConnection(for: relayURL)?.cancelCallCount, 0)
    }

    func test_unsubscribe_doesNotTearDownDefaultRelayWhenIdle() async {
        let context = makeContext(permission: .authorized)
        let connected = await waitUntil {
            context.manager.relays.count == self.expectedDefaultRelayCount &&
            context.manager.relays.allSatisfy(\.isConnected)
        }
        XCTAssertTrue(connected)

        context.manager.subscribe(filter: makeFilter(), id: "default-sub", handler: { _ in })
        let subscribed = await waitUntil {
            context.sessionFactory.allConnections.allSatisfy { $0.sentStrings.count == 1 }
        }
        XCTAssertTrue(subscribed)

        let scheduledBefore = context.scheduler.scheduled.count
        context.manager.unsubscribe(id: "default-sub")
        XCTAssertEqual(context.scheduler.scheduled.count, scheduledBefore)
    }

    func test_receiveEvent_deliversHandlerAndTracksReceivedCount() async throws {
        let relayURL = "wss://events.example"
        let context = makeContext(permission: .denied)
        let filter = makeFilter()
        let event = try makeSignedEvent(content: "hello")
        var receivedEvent: NostrEvent?

        context.manager.subscribe(filter: filter, id: "events", relayUrls: [relayURL]) { event in
            receivedEvent = event
        }
        let subscriptionSent = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscriptionSent)

        try context.sessionFactory.latestConnection(for: relayURL)?.emitEventMessage(subscriptionID: "events", event: event)

        let delivered = await waitUntil {
            receivedEvent?.id == event.id &&
            context.manager.relays.first(where: { $0.url == relayURL })?.messagesReceived == 1
        }
        XCTAssertTrue(delivered)
        XCTAssertEqual(receivedEvent?.id, event.id)
    }

    func test_receiveEvent_deduplicatesSameSubscriptionEventAcrossRelays() async throws {
        let firstRelayURL = "wss://events-one.example"
        let secondRelayURL = "wss://events-two.example"
        let context = makeContext(permission: .denied)
        let event = try makeSignedEvent(content: "duplicate")
        var receivedIDs: [String] = []

        context.manager.subscribe(
            filter: makeFilter(),
            id: "events",
            relayUrls: [firstRelayURL, secondRelayURL]
        ) { event in
            receivedIDs.append(event.id)
        }
        let subscriptionsSent = await waitUntil {
            context.sessionFactory.latestConnection(for: firstRelayURL)?.sentStrings.count == 1 &&
            context.sessionFactory.latestConnection(for: secondRelayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscriptionsSent)

        try context.sessionFactory.latestConnection(for: firstRelayURL)?.emitEventMessage(subscriptionID: "events", event: event)
        try context.sessionFactory.latestConnection(for: secondRelayURL)?.emitEventMessage(subscriptionID: "events", event: event)

        // Wait on the DELIVERY-side state: handler dispatch and the duplicate
        // drop both land on the second main hop, after off-main verification.
        let settled = await waitUntil {
            context.manager.relays.first(where: { $0.url == firstRelayURL })?.messagesReceived == 1 &&
            context.manager.relays.first(where: { $0.url == secondRelayURL })?.messagesReceived == 1 &&
            receivedIDs == [event.id] &&
            context.manager.debugDuplicateInboundEventDropCount == 1
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(receivedIDs, [event.id])
        XCTAssertEqual(context.manager.debugDuplicateInboundEventDropCount, 1)
        XCTAssertEqual(context.manager.debugDuplicateInboundEventDropCount(forSubscriptionID: "events"), 1)
    }

    func test_receiveEvent_duplicateFanInDeliversOnceAndCountsDrops() async throws {
        let relayURLs = (0..<8).map { "wss://fan-in-\($0).example" }
        let context = makeContext(permission: .denied)
        let event = try makeSignedEvent(content: "fan-in")
        var receivedIDs: [String] = []

        context.manager.subscribe(
            filter: makeFilter(),
            id: "presence",
            relayUrls: relayURLs
        ) { event in
            receivedIDs.append(event.id)
        }
        let subscriptionsSent = await waitUntil {
            relayURLs.allSatisfy { relayURL in
                context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
            }
        }
        XCTAssertTrue(subscriptionsSent)

        for relayURL in relayURLs {
            try context.sessionFactory.latestConnection(for: relayURL)?.emitEventMessage(
                subscriptionID: "presence",
                event: event
            )
        }

        // Wait on the DELIVERY-side state: the winner's handler dispatch and
        // the losers' duplicate drops both land on the second main hop, after
        // off-main verification — messagesReceived (first hop) settles sooner.
        let settled = await waitUntil {
            relayURLs.allSatisfy { relayURL in
                context.manager.relays.first(where: { $0.url == relayURL })?.messagesReceived == 1
            } &&
            receivedIDs == [event.id] &&
            context.manager.debugDuplicateInboundEventDropCount == relayURLs.count - 1
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(receivedIDs, [event.id])
        XCTAssertEqual(context.manager.debugDuplicateInboundEventDropCount, relayURLs.count - 1)
        XCTAssertEqual(
            context.manager.debugDuplicateInboundEventDropCount(forSubscriptionID: "presence"),
            relayURLs.count - 1
        )
    }

    func test_receiveEvent_invalidSignatureDoesNotPoisonDuplicateCache() async throws {
        let firstRelayURL = "wss://invalid-first-one.example"
        let secondRelayURL = "wss://invalid-first-two.example"
        let context = makeContext(permission: .denied)
        let event = try makeSignedEvent(content: "valid-after-invalid")
        let invalidEvent = invalidSignatureCopy(of: event)
        var receivedIDs: [String] = []

        context.manager.subscribe(
            filter: makeFilter(),
            id: "events",
            relayUrls: [firstRelayURL, secondRelayURL]
        ) { event in
            receivedIDs.append(event.id)
        }
        let subscriptionsSent = await waitUntil {
            context.sessionFactory.latestConnection(for: firstRelayURL)?.sentStrings.count == 1 &&
            context.sessionFactory.latestConnection(for: secondRelayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscriptionsSent)

        let barrierEvent = try makeSignedEvent(content: "invalid-barrier")
        try context.sessionFactory.latestConnection(for: firstRelayURL)?.emitEventMessage(subscriptionID: "events", event: invalidEvent)
        try context.sessionFactory.latestConnection(for: firstRelayURL)?.emitEventMessage(subscriptionID: "events", event: barrierEvent)

        // Wait until the per-relay serial verifier finishes `invalidEvent` and delivers
        // `barrierEvent` so `secondRelayURL` cannot race ahead and populate the dedup cache first.
        let invalidProcessed = await waitUntil {
            receivedIDs == [barrierEvent.id]
        }
        XCTAssertTrue(invalidProcessed)

        try context.sessionFactory.latestConnection(for: secondRelayURL)?.emitEventMessage(subscriptionID: "events", event: event)

        let genuineDelivered = await waitUntil {
            context.manager.relays.first(where: { $0.url == firstRelayURL })?.messagesReceived == 2 &&
            context.manager.relays.first(where: { $0.url == secondRelayURL })?.messagesReceived == 1 &&
            receivedIDs == [barrierEvent.id, event.id]
        }
        XCTAssertTrue(genuineDelivered)
        XCTAssertEqual(receivedIDs, [barrierEvent.id, event.id])
        XCTAssertEqual(context.manager.debugDuplicateInboundEventDropCount, 0)
        XCTAssertEqual(context.manager.debugDuplicateInboundEventDropCount(forSubscriptionID: "events"), 0)
    }

    /// The relay boundary is the single signature-verification point for the
    /// whole inbound path (downstream pipelines no longer re-verify), so a
    /// tampered gift wrap (kind 1059, the DM/mailbox path) must be dropped
    /// here — and must not poison the dedup cache against the genuine copy.
    func test_receiveGiftWrap_tamperedSignatureIsDroppedAndDoesNotPoisonDedup() async throws {
        let firstRelayURL = "wss://giftwrap-one.example"
        let secondRelayURL = "wss://giftwrap-two.example"
        let context = makeContext(permission: .denied)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: "psst",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let tampered = invalidSignatureCopy(of: giftWrap)
        var receivedIDs: [String] = []

        context.manager.subscribe(
            filter: makeFilter(),
            id: "gift-wraps",
            relayUrls: [firstRelayURL, secondRelayURL]
        ) { event in
            receivedIDs.append(event.id)
        }
        let subscriptionsSent = await waitUntil {
            context.sessionFactory.latestConnection(for: firstRelayURL)?.sentStrings.count == 1 &&
            context.sessionFactory.latestConnection(for: secondRelayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscriptionsSent)

        let barrierGiftWrap = try NostrProtocol.createPrivateMessage(
            content: "barrier",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        try context.sessionFactory.latestConnection(for: firstRelayURL)?.emitEventMessage(subscriptionID: "gift-wraps", event: tampered)
        try context.sessionFactory.latestConnection(for: firstRelayURL)?.emitEventMessage(subscriptionID: "gift-wraps", event: barrierGiftWrap)
        let tamperedProcessed = await waitUntil {
            receivedIDs == [barrierGiftWrap.id]
        }
        XCTAssertTrue(tamperedProcessed)
        try context.sessionFactory.latestConnection(for: secondRelayURL)?.emitEventMessage(subscriptionID: "gift-wraps", event: giftWrap)

        let genuineDelivered = await waitUntil {
            context.manager.relays.first(where: { $0.url == firstRelayURL })?.messagesReceived == 2 &&
            context.manager.relays.first(where: { $0.url == secondRelayURL })?.messagesReceived == 1 &&
            receivedIDs == [barrierGiftWrap.id, giftWrap.id]
        }
        XCTAssertTrue(genuineDelivered)
        XCTAssertEqual(receivedIDs, [barrierGiftWrap.id, giftWrap.id])
        XCTAssertEqual(context.manager.debugDuplicateInboundEventDropCount, 0)
    }

    /// Signature verification runs off-main in a per-relay serial consumer;
    /// several frames buffered on one socket must still be delivered to the
    /// handler in that relay's arrival order.
    func test_receiveEvent_deliversBackToBackEventsInArrivalOrder() async throws {
        let relayURL = "wss://ordered.example"
        let context = makeContext(permission: .denied)
        let events = try (0..<12).map { try makeSignedEvent(content: "ordered-\($0)") }
        var receivedIDs: [String] = []

        context.manager.subscribe(filter: makeFilter(), id: "ordered", relayUrls: [relayURL]) { event in
            receivedIDs.append(event.id)
        }
        let subscriptionSent = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscriptionSent)

        for event in events {
            try context.sessionFactory.latestConnection(for: relayURL)?.emitEventMessage(subscriptionID: "ordered", event: event)
        }

        let allDelivered = await waitUntil(timeout: TestConstants.settleTimeout) {
            receivedIDs.count == events.count
        }
        XCTAssertTrue(allDelivered)
        XCTAssertEqual(receivedIDs, events.map(\.id))
    }

    /// Each relay owns its own off-main verify pipeline, so a large backlog of
    /// EVENT frames on one relay must NOT head-of-line-block a frame that
    /// arrives on a different relay. Under the previous single global consumer,
    /// relay B's single event (emitted after relay A's whole burst) could only
    /// be delivered once every frame in A's backlog had been Schnorr-verified;
    /// with per-relay pipelines B verifies concurrently and lands before A's
    /// backlog drains.
    func test_receiveEvent_busyRelayDoesNotBlockOtherRelayDelivery() async throws {
        let busyRelayURL = "wss://busy-relay.example"
        let quietRelayURL = "wss://quiet-relay.example"
        let context = makeContext(permission: .denied)

        // Distinct subscriptions per relay so dedup never coalesces A vs. B.
        let busyEvents = try (0..<200).map { try makeSignedEvent(content: "busy-\($0)") }
        let quietEvent = try makeSignedEvent(content: "quiet")

        var busyDeliveredCount = 0
        var quietDeliveredAfterBusyCount = -1 // busy-count observed when B lands

        context.manager.subscribe(filter: makeFilter(), id: "busy", relayUrls: [busyRelayURL]) { _ in
            busyDeliveredCount += 1
        }
        context.manager.subscribe(filter: makeFilter(), id: "quiet", relayUrls: [quietRelayURL]) { _ in
            if quietDeliveredAfterBusyCount < 0 {
                quietDeliveredAfterBusyCount = busyDeliveredCount
            }
        }
        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: busyRelayURL)?.sentStrings.count == 1 &&
            context.sessionFactory.latestConnection(for: quietRelayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)

        // Flood relay A first, then emit a single frame on relay B.
        for event in busyEvents {
            try context.sessionFactory.latestConnection(for: busyRelayURL)?.emitEventMessage(subscriptionID: "busy", event: event)
        }
        try context.sessionFactory.latestConnection(for: quietRelayURL)?.emitEventMessage(subscriptionID: "quiet", event: quietEvent)

        let quietDelivered = await waitUntil(timeout: TestConstants.settleTimeout) { quietDeliveredAfterBusyCount >= 0 }
        XCTAssertTrue(quietDelivered, "relay B's event was never delivered")

        // The signal: B did not have to wait for A's entire backlog. If the two
        // pipelines were globally serialized, B could only land after all 200 of
        // A's frames, so busyDeliveredCount would be 200 when B arrived.
        XCTAssertLessThan(
            quietDeliveredAfterBusyCount,
            busyEvents.count,
            "relay B was head-of-line blocked behind relay A's backlog"
        )

        // Both relays still drain fully and in order.
        let allDelivered = await waitUntil(timeout: TestConstants.settleTimeout) {
            busyDeliveredCount == busyEvents.count
        }
        XCTAssertTrue(allDelivered)
    }

    func test_receiveEvent_withoutHandlerStillTracksReceivedCount() async throws {
        let relayURL = "wss://missing-handler.example"
        let context = makeContext(permission: .denied)
        let event = try makeSignedEvent(content: "unhandled")

        context.manager.ensureConnections(to: [relayURL])
        let connected = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL) != nil &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        try context.sessionFactory.latestConnection(for: relayURL)?.emitEventMessage(subscriptionID: "missing", event: event)

        let counted = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.messagesReceived == 1
        }
        XCTAssertTrue(counted)
    }

    func test_noticeAndMalformedMessages_keepReceiveLoopAliveForLaterEvents() async throws {
        let relayURL = "wss://parser.example"
        let context = makeContext(permission: .denied)
        var receivedIDs: [String] = []
        let firstEvent = try makeSignedEvent(content: "after notice")
        let secondEvent = try makeSignedEvent(content: "after malformed")

        context.manager.subscribe(filter: makeFilter(), id: "parser", relayUrls: [relayURL]) { event in
            receivedIDs.append(event.id)
        }
        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)

        try context.sessionFactory.latestConnection(for: relayURL)?.emitNotice(message: "ignored")
        try? await Task.sleep(nanoseconds: 20_000_000)
        try context.sessionFactory.latestConnection(for: relayURL)?.emitEventMessage(subscriptionID: "parser", event: firstEvent)

        let firstDelivered = await waitUntil {
            receivedIDs == [firstEvent.id]
        }
        XCTAssertTrue(firstDelivered)

        try context.sessionFactory.latestConnection(for: relayURL)?.emitRawString("not-json")
        try? await Task.sleep(nanoseconds: 20_000_000)
        try context.sessionFactory.latestConnection(for: relayURL)?.emitEventMessage(subscriptionID: "parser", event: secondEvent)

        let secondDelivered = await waitUntil {
            receivedIDs == [firstEvent.id, secondEvent.id]
        }
        XCTAssertTrue(secondDelivered)
    }

    func test_okMessages_clearPendingGiftWrapIDs() async throws {
        let relayURL = "wss://ok.example"
        let context = makeContext(permission: .denied)
        let successID = "gift-wrap-success"
        let failureID = "gift-wrap-failure"

        context.manager.ensureConnections(to: [relayURL])
        let connected = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL) != nil &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        NostrRelayManager.registerPendingGiftWrap(id: successID)
        try context.sessionFactory.latestConnection(for: relayURL)?.emitOK(eventID: successID, success: true, reason: "ok")
        let successCleared = await waitUntil {
            !NostrRelayManager.pendingGiftWrapIDs.contains(successID)
        }
        XCTAssertTrue(successCleared)

        NostrRelayManager.registerPendingGiftWrap(id: failureID)
        try context.sessionFactory.latestConnection(for: relayURL)?.emitOK(eventID: failureID, success: false, reason: "rejected")
        let failureCleared = await waitUntil {
            !NostrRelayManager.pendingGiftWrapIDs.contains(failureID)
        }
        XCTAssertTrue(failureCleared)
    }

    func test_okMessages_boundPendingGiftWrapOrderWithUnackedEntry() async throws {
        let relayURL = "wss://ok-fifo.example"
        let context = makeContext(permission: .denied)
        context.manager.disconnect()

        context.manager.ensureConnections(to: [relayURL])
        let connected = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL) != nil &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        let stuckID = "gift-wrap-stuck-\(UUID().uuidString)"
        NostrRelayManager.registerPendingGiftWrap(id: stuckID)

        let baselineOrderCount = NostrRelayManager.pendingGiftWrapOrder.count
        for index in 0..<25 {
            let ackedID = "gift-wrap-acked-\(index)-\(UUID().uuidString)"
            NostrRelayManager.registerPendingGiftWrap(id: ackedID)
            try context.sessionFactory.latestConnection(for: relayURL)?.emitOK(eventID: ackedID, success: true, reason: "ok")
            let cleared = await waitUntil {
                !NostrRelayManager.pendingGiftWrapIDs.contains(ackedID)
            }
            XCTAssertTrue(cleared)
        }

        XCTAssertTrue(NostrRelayManager.pendingGiftWrapIDs.contains(stuckID))
        XCTAssertEqual(NostrRelayManager.pendingGiftWrapOrder.count, baselineOrderCount)
        XCTAssertEqual(NostrRelayManager.pendingGiftWrapOrder.count, NostrRelayManager.pendingGiftWrapIDs.count)

        context.manager.disconnect()
    }

    func test_eoseCallback_waitsForAllTargetedRelays() async throws {
        let relayOne = "wss://one.example"
        let relayTwo = "wss://two.example"
        let context = makeContext(permission: .denied)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "eose",
            relayUrls: [relayOne, relayTwo],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        let bothConnected = await waitUntil {
            context.sessionFactory.latestConnection(for: relayOne)?.sentStrings.count == 1 &&
            context.sessionFactory.latestConnection(for: relayTwo)?.sentStrings.count == 1
        }
        XCTAssertTrue(bothConnected)

        try context.sessionFactory.latestConnection(for: relayOne)?.emitEOSE(subscriptionID: "eose")
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 0)

        try context.sessionFactory.latestConnection(for: relayTwo)?.emitEOSE(subscriptionID: "eose")

        let eoseCompleted = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(eoseCompleted)
    }

    func test_eoseTimeout_invokesCallbackOnceAndIgnoresLateEOSE() async throws {
        let relayURL = "wss://timeout.example"
        let context = makeContext(permission: .denied)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "timeout",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)

        // The fallback is scheduled but has not fired yet.
        XCTAssertEqual(context.scheduler.scheduled.first?.delay, TransportConfig.nostrSubscriptionEOSEFallbackSeconds)
        XCTAssertEqual(eoseCount, 0)

        context.scheduler.runNext()
        let timedOut = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(timedOut)

        try context.sessionFactory.latestConnection(for: relayURL)?.emitEOSE(subscriptionID: "timeout")
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 1)
    }

    func test_eose_completesWhenRelayDisconnectsBeforeEOSE() async throws {
        let relayOne = "wss://eose-drop-one.example"
        let relayTwo = "wss://eose-drop-two.example"
        let context = makeContext(permission: .denied)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "eose-drop",
            relayUrls: [relayOne, relayTwo],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayOne)?.sentStrings.count == 1 &&
            context.sessionFactory.latestConnection(for: relayTwo)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)

        try context.sessionFactory.latestConnection(for: relayOne)?.emitEOSE(subscriptionID: "eose-drop")
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 0)

        context.sessionFactory.latestConnection(for: relayTwo)?.fail(
            error: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        )
        let completed = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(completed)
    }

    func test_eoseGraceTimeout_completesAfterFirstEOSEWhenStragglerStalls() async throws {
        let relayFast = "wss://eose-grace-fast.example"
        let relaySlow = "wss://eose-grace-slow.example"
        let context = makeContext(permission: .denied)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "eose-grace",
            relayUrls: [relayFast, relaySlow],
            allowsEOSEGrace: true,
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayFast)?.sentStrings.count == 1 &&
            context.sessionFactory.latestConnection(for: relaySlow)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)

        // First relay sends EOSE while second relay stalls: schedules the short grace deadline.
        try context.sessionFactory.latestConnection(for: relayFast)?.emitEOSE(subscriptionID: "eose-grace")
        let graceScheduled = await waitUntil {
            context.scheduler.scheduled.contains { $0.delay == TransportConfig.nostrSubscriptionEOSEGraceSeconds }
        }
        XCTAssertTrue(graceScheduled)
        XCTAssertEqual(eoseCount, 0)

        // Running the grace callback settles initial load without waiting for the 10s fallback.
        context.scheduler.runFirst(matchingDelay: TransportConfig.nostrSubscriptionEOSEGraceSeconds)
        let completed = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(completed)

        // Running the remaining fallback timer and emitting late EOSE must not double-fire.
        context.scheduler.runNext()
        try context.sessionFactory.latestConnection(for: relaySlow)?.emitEOSE(subscriptionID: "eose-grace")
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 1)
    }

    func test_eose_withoutGraceOptIn_waitsForSlowerRelayAndKeepsItsEvent() async throws {
        let relayFast = "wss://eose-nograce-fast.example"
        let relaySlow = "wss://eose-nograce-slow.example"
        let context = makeContext(permission: .denied)
        let manager = context.manager
        var eoseCount = 0
        var receivedIDs: [String] = []

        // Like `NostrProfileStore.ensureProfiles`: close the REQ as soon as EOSE fires.
        manager.subscribe(
            filter: makeFilter(),
            id: "eose-nograce",
            relayUrls: [relayFast, relaySlow],
            handler: { receivedIDs.append($0.id) },
            onEOSE: {
                eoseCount += 1
                manager.unsubscribe(id: "eose-nograce")
            }
        )

        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayFast)?.sentStrings.count == 1 &&
            context.sessionFactory.latestConnection(for: relaySlow)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)

        // The fast relay has nothing stored. Without the opt-in no grace timer
        // starts; running one, if it existed, would close the REQ early.
        try context.sessionFactory.latestConnection(for: relayFast)?.emitEOSE(subscriptionID: "eose-nograce")
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(context.scheduler.scheduled.contains { $0.delay == TransportConfig.nostrSubscriptionEOSEGraceSeconds })
        context.scheduler.runFirst(matchingDelay: TransportConfig.nostrSubscriptionEOSEGraceSeconds)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 0)

        // The slower relay answers inside the fallback window: its event still arrives.
        let event = try makeSignedEvent(content: "only on the slower relay")
        try context.sessionFactory.latestConnection(for: relaySlow)?.emitEventMessage(subscriptionID: "eose-nograce", event: event)
        let delivered = await waitUntil { receivedIDs == [event.id] }
        XCTAssertTrue(delivered)

        try context.sessionFactory.latestConnection(for: relaySlow)?.emitEOSE(subscriptionID: "eose-nograce")
        let completed = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(completed)
    }

    func test_torParkedEOSECallback_keepsGraceOptInAfterPromotion() async throws {
        let relayFast = "wss://tor-grace-fast.example"
        let relaySlow = "wss://tor-grace-slow.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: false
        )
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "tor-grace",
            relayUrls: [relayFast, relaySlow],
            allowsEOSEGrace: true,
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 1)

        // Tor becomes ready: the parked callback becomes a tracker that keeps the opt-in.
        context.torWaiter.resolve(true)
        let subscribed = await waitUntil {
            context.manager.debugPendingEOSECallbackCount == 0 &&
            context.sessionFactory.latestConnection(for: relayFast)?.sentStrings.count == 1 &&
            context.sessionFactory.latestConnection(for: relaySlow)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)

        try context.sessionFactory.latestConnection(for: relayFast)?.emitEOSE(subscriptionID: "tor-grace")
        let graceScheduled = await waitUntil {
            context.scheduler.scheduled.contains { $0.delay == TransportConfig.nostrSubscriptionEOSEGraceSeconds }
        }
        XCTAssertTrue(graceScheduled)
        XCTAssertEqual(eoseCount, 0)

        context.scheduler.runFirst(matchingDelay: TransportConfig.nostrSubscriptionEOSEGraceSeconds)
        let completed = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(completed)
    }

    func test_eose_failedReqSendDoesNotStallTracker() async throws {
        let relayGood = "wss://eose-sendfail-good.example"
        let relayBad = "wss://eose-sendfail-bad.example"
        let context = makeContext(permission: .denied)
        context.sessionFactory.sendErrorByURL[relayBad] = NSError(domain: "send", code: 1)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "eose-sendfail",
            relayUrls: [relayGood, relayBad],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        let attempted = await waitUntil {
            context.sessionFactory.latestConnection(for: relayGood)?.sentStrings.count == 1 &&
            context.sessionFactory.latestConnection(for: relayBad)?.sentStrings.count == 1
        }
        XCTAssertTrue(attempted)

        // Once the healthy relay sends EOSE, the failed-send relay must not stall completion.
        try context.sessionFactory.latestConnection(for: relayGood)?.emitEOSE(subscriptionID: "eose-sendfail")
        let completed = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(completed)
    }

    func test_reconnect_replaysActiveSubscriptionsAndDeliversEvents() async throws {
        let relayURL = "wss://replay.example"
        let context = makeContext(permission: .denied)
        var received: [NostrEvent] = []

        context.manager.subscribe(
            filter: makeFilter(),
            id: "replay-sub",
            relayUrls: [relayURL],
            handler: { received.append($0) }
        )
        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.contains { $0.contains("replay-sub") } == true
        }
        XCTAssertTrue(subscribed)

        // Drop the socket; the relay forgets the subscription with it.
        context.sessionFactory.latestConnection(for: relayURL)?.fail(
            error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
        )
        let retryScheduled = await waitUntil { !context.scheduler.scheduled.isEmpty }
        XCTAssertTrue(retryScheduled)
        context.scheduler.runNext()

        let replayed = await waitUntil {
            let connections = context.sessionFactory.connectionsByURL[relayURL] ?? []
            return connections.count == 2 &&
                connections.last?.sentStrings.contains { $0.contains("replay-sub") } == true
        }
        XCTAssertTrue(replayed)

        let event = try makeSignedEvent(content: "after reconnect")
        try context.sessionFactory.latestConnection(for: relayURL)?.emitEventMessage(subscriptionID: "replay-sub", event: event)
        let delivered = await waitUntil { received.count == 1 }
        XCTAssertTrue(delivered)
    }

    func test_disconnectThenConnect_restoresSubscriptions() async {
        let relayURL = "wss://restore.example"
        let context = makeContext(permission: .denied)

        context.manager.subscribe(filter: makeFilter(), id: "restore-sub", relayUrls: [relayURL], handler: { _ in })
        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.contains { $0.contains("restore-sub") } == true
        }
        XCTAssertTrue(subscribed)

        // Background → foreground: connections reset, subscriptions must survive.
        context.manager.disconnect()
        context.manager.connect()

        let resubscribed = await waitUntil {
            let connections = context.sessionFactory.connectionsByURL[relayURL] ?? []
            return connections.count == 2 &&
                connections.last?.sentStrings.contains { $0.contains("restore-sub") } == true
        }
        XCTAssertTrue(resubscribed)
    }

    func test_subscriptionSendFailure_retriesOnReconnect() async {
        let relayURL = "wss://flaky-send.example"
        let context = makeContext(permission: .denied)
        context.sessionFactory.sendErrorByURL[relayURL] = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)

        context.manager.subscribe(filter: makeFilter(), id: "flaky-sub", relayUrls: [relayURL], handler: { _ in })
        let attempted = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.isEmpty == false
        }
        XCTAssertTrue(attempted)

        // The REQ send failed; the subscription must survive for the next connection.
        context.sessionFactory.sendErrorByURL[relayURL] = nil
        context.sessionFactory.latestConnection(for: relayURL)?.fail(
            error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
        )
        let retryScheduled = await waitUntil { !context.scheduler.scheduled.isEmpty }
        XCTAssertTrue(retryScheduled)
        context.scheduler.runNext()

        let resubscribed = await waitUntil {
            let connections = context.sessionFactory.connectionsByURL[relayURL] ?? []
            return connections.count == 2 &&
                connections.last?.sentStrings.contains { $0.contains("flaky-sub") } == true
        }
        XCTAssertTrue(resubscribed)
    }

    func test_staleSendCompletionFromDeadSocket_doesNotBlockReplayOnNextConnection() async {
        let relayURL = "wss://stale-completion.example"
        let context = makeContext(permission: .denied)

        context.manager.subscribe(filter: makeFilter(), id: "stale-sub", relayUrls: [relayURL], handler: { _ in })
        // The connection exists synchronously; its REQ flush lands on a later
        // main-queue tick, so deferring completions here is race-free.
        let connectionA = context.sessionFactory.latestConnection(for: relayURL)
        XCTAssertNotNil(connectionA)
        connectionA?.deferSendCompletions = true

        let reqSent = await waitUntil {
            connectionA?.sentStrings.contains { $0.contains("stale-sub") } == true
        }
        XCTAssertTrue(reqSent)

        // Socket dies while the REQ's send completion is still in flight.
        connectionA?.fail(error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost))
        let disconnected = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == false
        }
        XCTAssertTrue(disconnected)

        // The stale success completion must not mark the subscription active.
        connectionA?.flushDeferredSendCompletions()
        try? await Task.sleep(nanoseconds: 20_000_000)

        context.scheduler.runNext()
        let replayed = await waitUntil {
            let connections = context.sessionFactory.connectionsByURL[relayURL] ?? []
            return connections.count == 2 &&
                connections.last?.sentStrings.contains { $0.contains("stale-sub") } == true
        }
        XCTAssertTrue(replayed)
    }

    func test_permanentFailure_decaysAfterCooldownAndRetries() async {
        let relayURL = "wss://cooldown.example"
        let context = makeContext(permission: .denied)
        context.sessionFactory.pingErrorByURL[relayURL] = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotFindHost,
            userInfo: [NSLocalizedDescriptionKey: "DNS failure"]
        )

        context.manager.ensureConnections(to: [relayURL])
        let failed = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.reconnectAttempts == TransportConfig.nostrRelayMaxReconnectAttempts
        }
        XCTAssertTrue(failed)

        // Within the cooldown the relay is skipped.
        let countBefore = context.sessionFactory.requestedURLs.count
        context.manager.ensureConnections(to: [relayURL])
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(context.sessionFactory.requestedURLs.count, countBefore)

        // After the cooldown it gets another chance and recovers.
        context.sessionFactory.pingErrorByURL[relayURL] = nil
        context.clock.now = context.clock.now.addingTimeInterval(TransportConfig.nostrRelayFailureCooldownSeconds + 1)
        context.manager.ensureConnections(to: [relayURL])
        let retried = await waitUntil {
            context.sessionFactory.requestedURLs.count == countBefore + 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(retried)
    }

    func test_receiveFailure_schedulesReconnectWithBackoff() async {
        let relayURL = "wss://retry.example"
        let context = makeContext(permission: .denied)

        context.manager.ensureConnections(to: [relayURL])
        let firstConnected = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL) != nil
        }
        XCTAssertTrue(firstConnected)

        let firstConnection = context.sessionFactory.latestConnection(for: relayURL)
        firstConnection?.fail(error: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))

        let retryScheduled = await waitUntil {
            context.scheduler.scheduled.count == 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.reconnectAttempts == 1
        }
        XCTAssertTrue(retryScheduled)
        XCTAssertEqual(context.scheduler.scheduled.first?.delay, TransportConfig.nostrRelayInitialBackoffSeconds)

        let initialRequestCount = context.sessionFactory.requestedURLs.count
        context.scheduler.runNext()

        let retried = await waitUntil {
            context.sessionFactory.requestedURLs.count == initialRequestCount + 1
        }
        XCTAssertTrue(retried)
    }

    func test_receiveFailure_whenActivationBecomesDisallowedDoesNotScheduleReconnect() async {
        let relayURL = "wss://no-retry.example"
        let context = makeContext(permission: .denied)

        context.manager.ensureConnections(to: [relayURL])
        let connected = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL) != nil &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        context.activationAllowed.value = false
        context.sessionFactory.latestConnection(for: relayURL)?.fail(
            error: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        )

        let disconnected = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == false
        }
        XCTAssertTrue(disconnected)
        XCTAssertTrue(context.scheduler.scheduled.isEmpty)
        XCTAssertEqual(context.sessionFactory.requestedURLs.count, 1)
    }

    func test_disconnect_invalidatesScheduledReconnectGeneration() async {
        let relayURL = "wss://disconnect.example"
        let context = makeContext(permission: .denied)

        context.manager.ensureConnections(to: [relayURL])
        let firstConnected = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL) != nil
        }
        XCTAssertTrue(firstConnected)

        context.sessionFactory.latestConnection(for: relayURL)?.fail(
            error: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        )
        let retryScheduled = await waitUntil { context.scheduler.scheduled.count == 1 }
        XCTAssertTrue(retryScheduled)

        let requestCountBeforeDisconnect = context.sessionFactory.requestedURLs.count
        context.manager.disconnect()
        context.scheduler.runNext()
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(context.sessionFactory.requestedURLs.count, requestCountBeforeDisconnect)
    }

    func test_retryConnection_cancelsActiveConnectionBeforeReconnecting() async {
        let relayURL = "wss://retry-now.example"
        let context = makeContext(permission: .denied)

        context.manager.ensureConnections(to: [relayURL])
        let connected = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL) != nil &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        guard let firstConnection = context.sessionFactory.latestConnection(for: relayURL) else {
            XCTFail("Expected initial connection")
            return
        }
        let initialRequestCount = context.sessionFactory.requestedURLs.count

        context.manager.retryConnection(to: relayURL)

        let reconnected = await waitUntil {
            guard let latest = context.sessionFactory.latestConnection(for: relayURL) else { return false }
            return context.sessionFactory.requestedURLs.count == initialRequestCount + 1 &&
                latest !== firstConnection
        }
        XCTAssertTrue(reconnected)
        XCTAssertEqual(firstConnection.cancelCallCount, 1)
    }

    func test_staleSocketFailureCannotFailConfirmedSendOnReplacementConnection() async throws {
        let relayURL = "wss://retry-stale-confirmation.example"
        let context = makeContext(permission: .denied)
        context.manager.ensureConnections(to: [relayURL])
        let initiallyConnected = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(initiallyConnected)
        let oldConnection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relayURL))

        context.manager.retryConnection(to: relayURL)
        let replaced = await waitUntil {
            guard let current = context.sessionFactory.latestConnection(for: relayURL) else { return false }
            return current !== oldConnection &&
                context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(replaced)
        let currentConnection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relayURL))

        let event = try makeSignedEvent(content: "replacement confirmation")
        var results: [Bool] = []
        context.manager.sendEventImmediately(event, to: [relayURL]) { results.append($0) }
        oldConnection.fail(error: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(results.isEmpty)
        XCTAssertTrue(context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true)

        try currentConnection.emitOK(eventID: event.id, success: true, reason: "accepted")
        let confirmed = await waitUntil { results == [true] }
        XCTAssertTrue(confirmed)
    }

    func test_retryConnection_whenTorReadinessFailsDoesNotReconnect() async {
        let relayURL = "wss://retry-tor.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: true)

        context.manager.ensureConnections(to: [relayURL])
        let connected = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL) != nil &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        guard let firstConnection = context.sessionFactory.latestConnection(for: relayURL) else {
            XCTFail("Expected initial connection")
            return
        }

        let initialRequestCount = context.sessionFactory.requestedURLs.count
        context.torWaiter.isReady = false
        context.manager.retryConnection(to: relayURL)

        XCTAssertEqual(firstConnection.cancelCallCount, 1)
        XCTAssertEqual(context.sessionFactory.requestedURLs.count, initialRequestCount)

        context.torWaiter.resolve(false)
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(context.sessionFactory.requestedURLs.count, initialRequestCount)
    }

    func test_resetAllConnections_clearsRelayStateAndReconnects() async {
        let relayURL = "wss://reset.example"
        let context = makeContext(permission: .denied)

        context.manager.ensureConnections(to: [relayURL])
        let connected = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL) != nil &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        context.sessionFactory.latestConnection(for: relayURL)?.fail(
            error: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        )
        let failed = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.reconnectAttempts == 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.lastError != nil
        }
        XCTAssertTrue(failed)

        let requestCountBeforeReset = context.sessionFactory.requestedURLs.count
        context.manager.resetAllConnections()

        let reset = await waitUntil {
            context.sessionFactory.requestedURLs.count == requestCountBeforeReset + 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true &&
            context.manager.relays.first(where: { $0.url == relayURL })?.reconnectAttempts == 0 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.nextReconnectTime == nil &&
            context.manager.relays.first(where: { $0.url == relayURL })?.lastError == nil
        }
        XCTAssertTrue(reset)
    }

    func test_debugFlushMessageQueue_flushesAllConnectedRelays() async throws {
        let relayOne = "wss://flush-one.example"
        let relayTwo = "wss://flush-two.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            torIsForeground: false
        )
        let event = try makeSignedEvent(content: "flush-all")

        context.manager.sendEvent(event, to: [relayOne, relayTwo])
        let queued = await waitUntil {
            context.manager.debugPendingMessageQueueCount == 1
        }
        XCTAssertTrue(queued)

        context.torForeground.value = true
        context.manager.ensureConnections(to: [relayOne, relayTwo])
        context.manager.debugFlushMessageQueue()

        let flushed = await waitUntil {
            context.manager.debugPendingMessageQueueCount == 0 &&
            context.sessionFactory.latestConnection(for: relayOne)?.sentStrings.count == 1 &&
            context.sessionFactory.latestConnection(for: relayTwo)?.sentStrings.count == 1
        }
        XCTAssertTrue(flushed)
    }

    func test_dnsPingFailure_marksRelayPermanentCallsEOSEImmediatelyAndManualRetryReconnects() async {
        let relayURL = "wss://dns-failure.example"
        let context = makeContext(permission: .denied)
        context.sessionFactory.pingErrorByURL[relayURL] = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotFindHost,
            userInfo: [NSLocalizedDescriptionKey: "DNS failure"]
        )

        context.manager.subscribe(filter: makeFilter(), id: "dns-sub", relayUrls: [relayURL], handler: { _ in })
        let permanentlyFailed = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.reconnectAttempts == TransportConfig.nostrRelayMaxReconnectAttempts &&
            context.scheduler.scheduled.isEmpty
        }
        XCTAssertTrue(permanentlyFailed)

        var immediateEOSE = 0
        context.manager.subscribe(
            filter: makeFilter(),
            id: "dns-eose",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { immediateEOSE += 1 }
        )
        XCTAssertEqual(immediateEOSE, 1)

        context.sessionFactory.pingErrorByURL[relayURL] = nil
        let requestCountBeforeRetry = context.sessionFactory.requestedURLs.count
        context.manager.retryConnection(to: relayURL)

        let reconnected = await waitUntil {
            context.sessionFactory.requestedURLs.count == requestCountBeforeRetry + 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true &&
            context.manager.relays.first(where: { $0.url == relayURL })?.reconnectAttempts == 0
        }
        XCTAssertTrue(reconnected)
    }

    func test_pendingSubscriptions_perRelayCapEvictsOldestByInsertionOrder() async {
        let relayURL = "wss://pending-cap.example"
        // Tor stalled: nothing flushes, so every REQ stays pending.
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        let cap = TransportConfig.nostrPendingSubscriptionsPerRelayCap

        for i in 0..<(cap + 3) {
            context.manager.subscribe(filter: makeFilter(), id: "cap-sub-\(i)", relayUrls: [relayURL], handler: { _ in })
        }

        XCTAssertEqual(context.manager.debugPendingSubscriptionCount(for: relayURL), cap)
        let pendingIDs = context.manager.debugPendingSubscriptionIDs(for: relayURL)
        // The three oldest entries were evicted; the newest survive.
        for i in 0..<3 {
            XCTAssertFalse(pendingIDs.contains("cap-sub-\(i)"), "expected cap-sub-\(i) to be evicted")
        }
        for i in 3..<(cap + 3) {
            XCTAssertTrue(pendingIDs.contains("cap-sub-\(i)"), "expected cap-sub-\(i) to be retained")
        }
    }

    func test_pendingSubscriptions_staleEntriesSweptOnConnectAttempt() async {
        let relayURL = "wss://pending-sweep.example"
        // Tor stalled: the REQ stays pending and no socket ever opens.
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)

        context.manager.subscribe(filter: makeFilter(), id: "stale-pending-sub", relayUrls: [relayURL], handler: { _ in })
        XCTAssertEqual(context.manager.debugPendingSubscriptionCount(for: relayURL), 1)

        // Just under the TTL the entry survives a connect attempt.
        context.clock.now = context.clock.now.addingTimeInterval(TransportConfig.nostrPendingSubscriptionTTLSeconds - 1)
        context.manager.ensureConnections(to: [relayURL])
        XCTAssertEqual(context.manager.debugPendingSubscriptionCount(for: relayURL), 1)

        // Past the TTL the next connect attempt sweeps it.
        context.clock.now = context.clock.now.addingTimeInterval(2)
        context.manager.ensureConnections(to: [relayURL])
        XCTAssertEqual(context.manager.debugPendingSubscriptionCount(for: relayURL), 0)
    }

    func test_resetForPanicWipe_dropsSessionRelayStateWithoutFiringCallbacks() async throws {
        let relayURL = "wss://panic-reset.example"
        let context = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        let event = try makeSignedEvent(content: "queued before panic")
        var handledEvents = 0
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "panic-sub",
            relayUrls: [relayURL],
            handler: { _ in handledEvents += 1 },
            onEOSE: { eoseCount += 1 }
        )
        context.manager.sendEvent(event, to: [relayURL])

        XCTAssertEqual(context.manager.debugMessageHandlerCount, 1)
        XCTAssertEqual(context.manager.debugSubscriptionRequestCount, 1)
        XCTAssertEqual(context.manager.debugPendingSubscriptionCount(for: relayURL), 1)
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 1)
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 1)
        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)

        context.manager.resetForPanicWipe()

        XCTAssertEqual(context.manager.debugMessageHandlerCount, 0)
        XCTAssertEqual(context.manager.debugSubscriptionRequestCount, 0)
        XCTAssertEqual(context.manager.debugPendingSubscriptionCount(for: relayURL), 0)
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 0)
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 0)
        XCTAssertEqual(handledEvents, 0)
        XCTAssertEqual(eoseCount, 0)

        // Stale Tor wait and fallback callbacks from the pre-wipe generation
        // must not resurrect connections or settle callbacks after reset.
        context.torWaiter.resolve(true)
        context.scheduler.runNext()
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)
        XCTAssertEqual(eoseCount, 0)
    }

    func test_torReady_promotesParkedEOSECallbackWithoutPrematureTorUnblock() async throws {
        let relayURL = "wss://tor-eose-promote.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: false
        )
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "geo-promote",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 1)

        // Tor finishes bootstrapping: parked callback is promoted immediately to
        // an active EOSE tracker before the socket even opens.
        context.torWaiter.resolve(true)
        let promoted = await waitUntil {
            context.manager.debugPendingEOSECallbackCount == 0
                && context.sessionFactory.requestedURLs.contains(relayURL)
        }
        XCTAssertTrue(promoted)
        XCTAssertEqual(eoseCount, 0)

        // Running the stale Tor-parked fallback timer (scheduled first) must be a no-op.
        context.scheduler.runNext()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(eoseCount, 0)

        // Once the relay answers EOSE, the promoted tracker fires once.
        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)
        try context.sessionFactory.latestConnection(for: relayURL)?.emitEOSE(subscriptionID: "geo-promote")
        let completed = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(completed)
    }

    func test_torReady_promotedTrackerWaitsForTheREQWhenTheFirstConnectFails() async throws {
        let relayURL = "wss://tor-eose-first-fail.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: false
        )
        context.sessionFactory.pingErrorByURL[relayURL] = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "geo-first-fail",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        // Tor is ready, but the first connect fails before the REQ is sent.
        context.torWaiter.resolve(true)
        let fallback = TransportConfig.nostrSubscriptionEOSEFallbackSeconds
        let reconnectScheduled = await waitUntil {
            context.scheduler.scheduled.contains { $0.delay < fallback }
        }
        XCTAssertTrue(reconnectScheduled)
        // No relay got the REQ, so stored events have not ended.
        XCTAssertEqual(eoseCount, 0)

        // The reconnect sends the REQ, and that relay's EOSE completes the tracker.
        context.sessionFactory.pingErrorByURL[relayURL] = nil
        let reconnect = try XCTUnwrap(context.scheduler.scheduled.first { $0.delay < fallback })
        context.scheduler.runFirst(matchingDelay: reconnect.delay)
        let subscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)
        XCTAssertEqual(eoseCount, 0)
        try context.sessionFactory.latestConnection(for: relayURL)?.emitEOSE(subscriptionID: "geo-first-fail")
        let completed = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(completed)
    }

    func test_torReady_promotedTrackerDropsItsRelayOnceTheREQWasSent() async throws {
        let relayURL = "wss://tor-eose-sent-then-drop.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: false
        )
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "geo-sent",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        context.torWaiter.resolve(true)
        let connection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relayURL))
        let sent = await waitUntil { connection.sentStrings.count == 1 }
        XCTAssertTrue(sent)
        try? await Task.sleep(nanoseconds: 20_000_000)

        // A relay that got the REQ and then drops must not hold the callback.
        connection.fail(error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost))
        let completed = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(completed)
    }

    func test_torReady_promotedTrackerKeepsItsRelayWhenTheREQSendFails() async {
        let relayURL = "wss://tor-eose-send-fail.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: false
        )
        context.sessionFactory.sendErrorByURL[relayURL] = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "geo-send-fail",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        context.torWaiter.resolve(true)
        let attempted = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.sentStrings.count == 1
        }
        XCTAssertTrue(attempted)
        try? await Task.sleep(nanoseconds: 20_000_000)

        // The write failed, so the relay never got the REQ.
        XCTAssertEqual(eoseCount, 0)
    }

    func test_torReady_promotedTrackerKeepsItsRelayWhenItDropsWithTheREQSendPending() async throws {
        let relayURL = "wss://tor-eose-send-pending.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: false
        )
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "geo-send-pending",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        // The connection exists at once; the REQ goes out on a later tick.
        context.torWaiter.resolve(true)
        let connection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relayURL))
        connection.deferSendCompletions = true
        let sending = await waitUntil { connection.sentStrings.count == 1 }
        XCTAssertTrue(sending)
        // A second subscription flushes the pool again while the first write
        // is still pending.
        context.manager.subscribe(filter: makeFilter(), id: "geo-other", relayUrls: [relayURL], handler: { _ in })

        connection.fail(error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost))
        let fallback = TransportConfig.nostrSubscriptionEOSEFallbackSeconds
        let reconnectScheduled = await waitUntil {
            context.scheduler.scheduled.contains { $0.delay < fallback }
        }
        XCTAssertTrue(reconnectScheduled)
        XCTAssertEqual(eoseCount, 0)

        // The reconnect sends the REQ, and that relay's EOSE completes the tracker.
        let reconnect = try XCTUnwrap(context.scheduler.scheduled.first { $0.delay < fallback })
        context.scheduler.runFirst(matchingDelay: reconnect.delay)
        let resent = await waitUntil {
            let latest = context.sessionFactory.latestConnection(for: relayURL)
            return latest !== connection
                && latest?.sentStrings.contains { $0.contains("geo-send-pending") } == true
        }
        XCTAssertTrue(resent)
        XCTAssertEqual(eoseCount, 0)
        try context.sessionFactory.latestConnection(for: relayURL)?.emitEOSE(subscriptionID: "geo-send-pending")
        let completed = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(completed)
    }

    func test_resetForPanicWipe_marksConnectedRelaysDisconnected() async {
        let adHocRelayURL = "wss://panic-connected.example"
        let standingRelayURL = NostrRelayManager.builtInRelays[0]
        let context = makeContext(permission: .authorized)

        context.manager.connect()
        context.manager.ensureConnections(to: [adHocRelayURL])
        let connected = await waitUntil {
            context.manager.isConnected
                && context.manager.relays.first(where: { $0.url == standingRelayURL })?.isConnected == true
                && context.manager.relays.first(where: { $0.url == adHocRelayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        context.manager.resetForPanicWipe()

        XCTAssertFalse(context.manager.isConnected)
        XCTAssertNil(
            context.manager.relays.first(where: { $0.url == adHocRelayURL }),
            "Ad-hoc session relays must be evicted on panic wipe so restart cannot reconnect to peer DM relays"
        )
        let standingRelay = context.manager.relays.first(where: { $0.url == standingRelayURL })
        XCTAssertNotNil(standingRelay)
        XCTAssertEqual(standingRelay?.isConnected, false)
        XCTAssertEqual(standingRelay?.reconnectAttempts, 0)
        XCTAssertNil(standingRelay?.lastError)
    }

    func test_resetForPanicWipe_fencesStaleEpochInboundEventAndOKDeliveries() throws {
        let standingRelayURL = NostrRelayManager.builtInRelays[0]
        let poolKey = RelayPoolKey(url: standingRelayURL, context: .nostrDM)
        let context = makeContext(permission: .authorized)
        let preWipeEpoch = context.manager.inboundRouter.currentResetEpoch()
        let staleEvent = try makeSignedEvent(content: "verified right before panic wipe")

        context.manager.resetForPanicWipe()

        // Re-registering the static account subscription ID after wipe must not
        // accept a pre-wipe verified event hopping onto @MainActor from an old epoch.
        var postWipeDeliveredEvents: [String] = []
        context.manager.subscribe(
            filter: makeFilter(),
            id: "chat-messages",
            relayUrls: [standingRelayURL],
            handler: { postWipeDeliveredEvents.append($0.id) }
        )
        let postWipeGiftWrapID = "post-wipe-giftwrap-\(UUID().uuidString)"
        NostrRelayManager.registerPendingGiftWrap(id: postWipeGiftWrapID)
        defer { _ = NostrRelayManager.removePendingGiftWrap(id: postWipeGiftWrapID) }

        context.manager.deliverVerifiedInboundEvent(
            subscriptionID: "chat-messages",
            event: staleEvent,
            from: poolKey,
            expectedResetEpoch: preWipeEpoch
        )
        context.manager.handleParsedMessage(
            .ok(eventId: postWipeGiftWrapID, success: false, reason: "blocked"),
            from: poolKey,
            expectedResetEpoch: preWipeEpoch
        )

        XCTAssertTrue(postWipeDeliveredEvents.isEmpty)
        XCTAssertTrue(NostrRelayManager.pendingGiftWrapIDs.contains(postWipeGiftWrapID))
    }

    func test_reconnectBackoff_appliesJitterWithinConfiguredBounds() async {
        let relayURL = "wss://jitter-bounds.example"
        // Pin the jitter source to the extremes and the midpoint of [0, 1).
        let jitter = JitterSequence([0.0, 1.0.nextDown, 0.25])
        let context = makeContext(permission: .denied, jitterUnit: { jitter.next() })
        // Persistent ping failure: every connect attempt fails and schedules
        // the next reconnect with an increasing attempt count.
        context.sessionFactory.pingErrorByURL[relayURL] = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)

        context.manager.ensureConnections(to: [relayURL])

        var delays: [TimeInterval] = []
        for attempt in 1...3 {
            let scheduled = await waitUntil { context.scheduler.scheduled.count == 1 }
            XCTAssertTrue(scheduled, "reconnect for attempt \(attempt) was not scheduled")
            delays.append(context.scheduler.scheduled[0].delay)
            context.scheduler.runNext()
        }

        // Bases: 1s, 2s, 4s. Jitter factors: 0.8, ~1.2, 0.9.
        XCTAssertEqual(delays[0], 0.8 * TransportConfig.nostrRelayInitialBackoffSeconds, accuracy: 1e-9)
        XCTAssertEqual(delays[1], 1.2 * TransportConfig.nostrRelayInitialBackoffSeconds * TransportConfig.nostrRelayBackoffMultiplier, accuracy: 1e-6)
        XCTAssertEqual(delays[2], 0.9 * TransportConfig.nostrRelayInitialBackoffSeconds * pow(TransportConfig.nostrRelayBackoffMultiplier, 2), accuracy: 1e-9)
    }

    func test_reconnectBackoff_realRandomJitterStaysInBoundsAndVaries() async {
        let relayURL = "wss://jitter-random.example"
        let context = makeContext(permission: .denied, jitterUnit: { Double.random(in: 0..<1) })
        context.sessionFactory.pingErrorByURL[relayURL] = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)

        context.manager.ensureConnections(to: [relayURL])

        var factors: [Double] = []
        for attempt in 1...5 {
            let scheduled = await waitUntil { context.scheduler.scheduled.count == 1 }
            XCTAssertTrue(scheduled, "reconnect for attempt \(attempt) was not scheduled")
            let base = min(
                TransportConfig.nostrRelayInitialBackoffSeconds * pow(TransportConfig.nostrRelayBackoffMultiplier, Double(attempt - 1)),
                TransportConfig.nostrRelayMaxBackoffSeconds
            )
            let factor = context.scheduler.scheduled[0].delay / base
            XCTAssertGreaterThanOrEqual(factor, 1.0 - TransportConfig.nostrRelayBackoffJitterRatio)
            XCTAssertLessThan(factor, 1.0 + TransportConfig.nostrRelayBackoffJitterRatio)
            factors.append(factor)
            context.scheduler.runNext()
        }

        // A real RNG must not produce a constant delay across attempts
        // (5 identical uniform doubles is probability ~0).
        XCTAssertGreaterThan(Set(factors).count, 1)
    }

    // MARK: - Hand-added relays

    /// Adding a relay has to take effect without a restart: the whole point is
    /// recovering reachability when the built-in hostnames are blocked.
    @MainActor
    func testAddedRelayJoinsTheTargetSetOnSettingsChange() async {
        let center = NotificationCenter()
        let custom = MutableRelayList(urls: [])
        let context = makeContext(
            permission: .authorized,
            notificationCenter: center,
            customRelays: custom
        )

        XCTAssertFalse(context.manager.relays.contains { $0.url == "wss://added.example.com" })

        custom.urls = ["wss://added.example.com"]
        center.post(name: NostrRelaySettings.didChangeNotification, object: nil)

        let joined = await waitUntil {
            context.manager.relays.contains { $0.url == "wss://added.example.com" }
        }
        XCTAssertTrue(joined)
    }

    /// Removing a relay must actually close it. The teardown path iterates the
    /// current target list, and a removed relay is no longer in it, so without
    /// an explicit reconcile against the previous set its socket and queued
    /// sends would linger.
    @MainActor
    func testRemovedRelayLeavesTheTargetSet() async {
        let center = NotificationCenter()
        let custom = MutableRelayList(urls: ["wss://added.example.com"])
        let context = makeContext(
            permission: .authorized,
            notificationCenter: center,
            customRelays: custom
        )

        XCTAssertTrue(context.manager.relays.contains { $0.url == "wss://added.example.com" })

        custom.urls = []
        center.post(name: NostrRelaySettings.didChangeNotification, object: nil)

        let dropped = await waitUntil {
            !context.manager.relays.contains { $0.url == "wss://added.example.com" }
        }
        XCTAssertTrue(dropped)
        // The built-in relays are untouched by a custom-relay removal.
        XCTAssertTrue(
            NostrRelayManager.builtInRelays.allSatisfy { builtIn in
                context.manager.relays.contains { $0.url == builtIn }
            }
        )
    }

    func test_verificationFingerprint_distinguishesUnicodeNormalizedContentAndTagsAndMatchesBridgedNSString() throws {
        let identity = try NostrIdentity.generate()
        let genuine = try NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(),
            kind: .textNote,
            tags: [["t", "\u{00E9}"]],
            content: "caf\u{00E9}"
        ).sign(with: identity.schnorrSigningKey())

        let nfdContent = try makeEventCopy(from: genuine, content: "cafe\u{0301}")
        let nfdTag = try makeEventCopy(from: genuine, tags: [["t", "e\u{0301}"]])
        let bridged = try makeEventCopy(
            from: genuine,
            content: ("caf\u{00E9}" as NSString) as String,
            tags: [[("t" as NSString) as String, ("\u{00E9}" as NSString) as String]]
        )
        let nilSig = try makeEventCopy(from: genuine, sig: .some(nil))
        let emptySig = try makeEventCopy(from: genuine, sig: .some(""))

        // Swift String equality considers NFC and NFD equal, whereas Nostr event IDs hash UTF-8 bytes.
        XCTAssertEqual(genuine.content, nfdContent.content)
        XCTAssertNotEqual(
            InboundFrameRouter.VerificationFingerprint(event: genuine),
            InboundFrameRouter.VerificationFingerprint(event: nfdContent)
        )
        XCTAssertNotEqual(
            InboundFrameRouter.VerificationFingerprint(event: genuine),
            InboundFrameRouter.VerificationFingerprint(event: nfdTag)
        )
        XCTAssertNotEqual(
            InboundFrameRouter.VerificationFingerprint(event: nilSig),
            InboundFrameRouter.VerificationFingerprint(event: emptySig)
        )

        let fpGenuine = InboundFrameRouter.VerificationFingerprint(event: genuine)
        let fpBridged = InboundFrameRouter.VerificationFingerprint(event: bridged)
        XCTAssertEqual(fpGenuine, fpBridged)
        XCTAssertEqual(fpGenuine.hashValue, fpBridged.hashValue)
    }

    func test_verifySignatureCoalesced_doesNotCoalesceUnicodeNormalizedForgedCopyWithGenuineEvent() async throws {
        let identity = try NostrIdentity.generate()
        let genuine = try NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(),
            kind: .textNote,
            tags: [["t", "\u{00E9}"]],
            content: "caf\u{00E9}"
        ).sign(with: identity.schnorrSigningKey())
        let forgedNFD = try makeEventCopy(from: genuine, content: "cafe\u{0301}")

        // Case A: genuine NFC enters first and holds in-flight while forged NFD arrives.
        do {
            let router = InboundFrameRouter()
            let counter = VerificationCallCounter()
            let firstEntered = DispatchSemaphore(value: 0)
            let releaseFirst = DispatchSemaphore(value: 0)

            let firstTask = Task.detached(priority: .userInitiated) {
                await router.verifySignatureCoalesced(genuine) { event in
                    counter.increment()
                    firstEntered.signal()
                    _ = releaseFirst.wait(timeout: .now() + 2)
                    return event.isValidSignature()
                }
            }
            XCTAssertEqual(firstEntered.wait(timeout: .now() + 2), .success)

            let secondTask = Task.detached(priority: .userInitiated) {
                await router.verifySignatureCoalesced(forgedNFD) { event in
                    counter.increment()
                    return event.isValidSignature()
                }
            }

            let secondResult = await secondTask.value
            releaseFirst.signal()
            let firstResult = await firstTask.value

            XCTAssertTrue(firstResult)
            XCTAssertFalse(secondResult)
            XCTAssertEqual(counter.count, 2)
        }

        // Case B: forged NFD enters first and holds in-flight while genuine NFC arrives.
        do {
            let router = InboundFrameRouter()
            let counter = VerificationCallCounter()
            let firstEntered = DispatchSemaphore(value: 0)
            let releaseFirst = DispatchSemaphore(value: 0)

            let firstTask = Task.detached(priority: .userInitiated) {
                await router.verifySignatureCoalesced(forgedNFD) { event in
                    counter.increment()
                    firstEntered.signal()
                    _ = releaseFirst.wait(timeout: .now() + 2)
                    return event.isValidSignature()
                }
            }
            XCTAssertEqual(firstEntered.wait(timeout: .now() + 2), .success)

            let secondTask = Task.detached(priority: .userInitiated) {
                await router.verifySignatureCoalesced(genuine) { event in
                    counter.increment()
                    return event.isValidSignature()
                }
            }

            let secondResult = await secondTask.value
            releaseFirst.signal()
            let firstResult = await firstTask.value

            XCTAssertFalse(firstResult)
            XCTAssertTrue(secondResult)
            XCTAssertEqual(counter.count, 2)
        }
    }

    func test_verifySignatureCoalesced_coalescesByteIdenticalConcurrentDeliveries() async throws {
        let genuine = try makeSignedEvent(content: "coalesce-me")
        let duplicate = try makeEventCopy(from: genuine)
        let router = InboundFrameRouter()
        let counter = VerificationCallCounter()
        let firstEntered = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)

        let firstTask = Task.detached(priority: .userInitiated) {
            await router.verifySignatureCoalesced(genuine) { event in
                counter.increment()
                firstEntered.signal()
                _ = releaseFirst.wait(timeout: .now() + 2)
                return event.isValidSignature()
            }
        }
        XCTAssertEqual(firstEntered.wait(timeout: .now() + 2), .success)

        let secondTask = Task.detached(priority: .userInitiated) {
            await router.verifySignatureCoalesced(duplicate) { event in
                counter.increment()
                return event.isValidSignature()
            }
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        releaseFirst.signal()

        let firstResult = await firstTask.value
        let secondResult = await secondTask.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(secondResult)
        XCTAssertEqual(counter.count, 1)
    }

    func test_inboundDedup_reRecordedEventIsNotEvictedBeforeOlderKeys() {
        let router = InboundFrameRouter()
        let relayURL = "wss://dedup-order.example"
        func record(_ subscriptionID: String, _ eventID: String) {
            guard case .proceed(let epoch, let generation) = router.precheckInboundEvent(
                subscriptionID: subscriptionID,
                eventID: eventID,
                relayUrl: relayURL
            ) else {
                return XCTFail("\(eventID) was already recorded")
            }
            _ = router.recordVerifiedInboundEvent(
                subscriptionID: subscriptionID,
                eventID: eventID,
                expectedResetEpoch: epoch,
                expectedGeneration: generation
            )
        }
        let limit = TransportConfig.nostrInboundEventDedupCap
        let olderCount = limit - TransportConfig.nostrInboundEventDedupTrimTarget + 100

        // The same subscription ID is closed and opened again, and a relay
        // sends the same stored event again.
        record("courier", "replayed")
        router.removeRecentInboundEvents(forSubscriptionID: "courier")
        for index in 0..<olderCount { record("other", "older-\(index)") }
        record("courier", "replayed")
        // One key over the cap trims the oldest keys, not the newer one.
        for index in 0..<(limit - olderCount) { record("other", "newer-\(index)") }

        guard case .duplicate = router.precheckInboundEvent(
            subscriptionID: "courier",
            eventID: "replayed",
            relayUrl: relayURL
        ) else {
            return XCTFail("The re-recorded event was evicted before older keys")
        }
    }

    private func makeEventCopy(
        from base: NostrEvent,
        content: String? = nil,
        tags: [[String]]? = nil,
        sig: String?? = nil
    ) throws -> NostrEvent {
        var dict: [String: Any] = [
            "id": base.id,
            "pubkey": base.pubkey,
            "created_at": base.created_at,
            "kind": base.kind,
            "tags": tags ?? base.tags,
            "content": content ?? base.content
        ]
        let resolvedSig = sig ?? base.sig
        if let resolvedSig {
            dict["sig"] = resolvedSig
        }
        return try NostrEvent(from: dict)
    }

    // MARK: - Offline ↔ Online & Path Recovery

    @MainActor
    func test_resetForNetworkRecovery_clearsPermanentDNSFailureAndReconnectsImmediately() async {
        let relayURL = "wss://offline-dns-recovery.example"
        let context = makeContext(permission: .denied)
        context.sessionFactory.pingErrorByURL[relayURL] = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotFindHost,
            userInfo: [NSLocalizedDescriptionKey: "A server with the specified hostname could not be found."]
        )

        // Simulate DNS failure during the 2.5s window before offline debounce commits.
        context.manager.ensureConnections(to: [relayURL])
        let markedPermanent = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.reconnectAttempts == TransportConfig.nostrRelayMaxReconnectAttempts
        }
        XCTAssertTrue(markedPermanent)

        // Offline → Online: network comes back immediately (well inside the 10m cooldown).
        context.manager.disconnect()
        context.sessionFactory.pingErrorByURL[relayURL] = nil
        let requestsBefore = context.sessionFactory.requestedURLs.count

        context.manager.resetForNetworkRecovery()

        let recovered = await waitUntil {
            context.sessionFactory.requestedURLs.count == requestsBefore + 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true &&
            context.manager.relays.first(where: { $0.url == relayURL })?.reconnectAttempts == 0 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.lastError == nil
        }
        XCTAssertTrue(recovered)
    }

    @MainActor
    func test_recoverFailedRelays_retriesFailedRelayWithoutDisruptingHealthyRelay() async {
        let healthyURL = "wss://healthy-path.example"
        let failedURL = "wss://dns-handoff.example"
        let context = makeContext(permission: .denied)
        context.sessionFactory.pingErrorByURL[failedURL] = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotFindHost,
            userInfo: [NSLocalizedDescriptionKey: "DNS failure"]
        )

        context.manager.ensureConnections(to: [healthyURL, failedURL])
        let settled = await waitUntil {
            context.manager.relays.first(where: { $0.url == healthyURL })?.isConnected == true &&
            context.manager.relays.first(where: { $0.url == failedURL })?.reconnectAttempts == TransportConfig.nostrRelayMaxReconnectAttempts
        }
        XCTAssertTrue(settled)
        let originalHealthyConnection = context.sessionFactory.latestConnection(for: healthyURL)

        // Network path switches (e.g. Wi-Fi → Cellular) without tripping offline debounce.
        context.sessionFactory.pingErrorByURL[failedURL] = nil
        context.manager.recoverFailedRelays()

        let recovered = await waitUntil {
            context.manager.relays.first(where: { $0.url == failedURL })?.isConnected == true &&
            context.manager.relays.first(where: { $0.url == healthyURL })?.isConnected == true
        }
        XCTAssertTrue(recovered)
        // The already-healthy relay socket must remain undisturbed.
        XCTAssertTrue(context.sessionFactory.latestConnection(for: healthyURL) === originalHealthyConnection)
        XCTAssertEqual(originalHealthyConnection?.cancelCallCount, 0)
    }

    @MainActor
    func test_subscribe_whileDisallowed_invokesEOSEImmediatelyAndReportsUnregistered() {
        let relayURL = "wss://offline-sub.example"
        let context = makeContext(permission: .denied, activationAllowed: false)
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "offline-notes-sub",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )

        XCTAssertEqual(eoseCount, 1)
        XCTAssertFalse(context.manager.hasRegisteredSubscription(id: "offline-notes-sub"))
        XCTAssertTrue(context.sessionFactory.requestedURLs.isEmpty)
    }

    private func connectAndDeferKeepalive(
        relayURL: String,
        intervalSeconds: TimeInterval = 0.01,
        pongTimeoutSeconds: TimeInterval = NostrRelayManager.defaultKeepalivePongTimeoutSeconds,
        allowsDuplicatePongCallbacks: Bool = false
    ) async throws -> (context: RelayManagerTestContext, connection: MockRelayConnection) {
        let context = makeContext(permission: .denied)
        context.manager.isKeepaliveEnabled = true
        context.manager.keepaliveIntervalSeconds = intervalSeconds
        context.manager.keepalivePongTimeoutSeconds = pongTimeoutSeconds
        context.sessionFactory.deferKeepalivePings = true
        context.sessionFactory.allowsDuplicatePongCallbacks = allowsDuplicatePongCallbacks
        context.manager.ensureConnections(to: [relayURL])
        let connected = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)
        let connection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relayURL))
        return (context, connection)
    }

    func test_keepalivePing_duplicatePongCallbacksDoNotCrashOrDuplicateDisconnect() async throws {
        let relayURL = "wss://keepalive-double-pong.example"
        let (context, connection) = try await connectAndDeferKeepalive(relayURL: relayURL)

        // Simulate CFNetwork invoking pongReceiveHandler twice on a background queue:
        // first a pong, then a stale error from concurrent teardown/race.
        let firstPingSent = await waitUntil { connection.pendingPingHandlers.count == 1 }
        XCTAssertTrue(firstPingSent)
        let firstHandler = try XCTUnwrap(connection.popPendingPingHandler())
        let transientError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorNetworkConnectionLost,
            userInfo: [NSLocalizedDescriptionKey: "socket dropped"]
        )
        await Task.detached {
            firstHandler(nil)
            firstHandler(transientError)
        }.value

        // First callback (nil) won: relay stays connected and schedules the next keepalive ping.
        let secondPingSent = await waitUntil { connection.pendingPingHandlers.count == 1 }
        XCTAssertTrue(secondPingSent)
        XCTAssertEqual(context.manager.relays.first(where: { $0.url == relayURL })?.isConnected, true)
        XCTAssertEqual(context.scheduler.scheduled.count, 0)

        // Also exercise manager-level defense-in-depth if a conformer bypasses the adapter guard.
        connection.allowsDuplicatePongCallbacks = true
        let secondHandler = try XCTUnwrap(connection.popPendingPingHandler())
        await Task.detached {
            secondHandler(nil)
            secondHandler(transientError)
        }.value

        let thirdPingSent = await waitUntil { connection.pendingPingHandlers.count == 1 }
        XCTAssertTrue(thirdPingSent)

        // Now fail the third keepalive ping twice; must disconnect and cancel cleanly once.
        let thirdHandler = try XCTUnwrap(connection.popPendingPingHandler())
        await Task.detached {
            thirdHandler(transientError)
            thirdHandler(transientError)
        }.value

        let disconnected = await waitUntil {
            connection.cancelCallCount == 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == false &&
            context.scheduler.scheduled.count == 1
        }
        XCTAssertTrue(disconnected)
        XCTAssertEqual(context.manager.relays.first(where: { $0.url == relayURL })?.reconnectAttempts, 1)
    }

    func test_keepalivePing_staleCallbackAfterRetryDoesNotAffectNewConnection() async throws {
        let relayURL = "wss://keepalive-stale-retry.example"
        let (context, oldConnection) = try await connectAndDeferKeepalive(relayURL: relayURL)
        let pingSent = await waitUntil { oldConnection.pendingPingHandlers.count == 1 }
        XCTAssertTrue(pingSent)
        let staleHandler = try XCTUnwrap(oldConnection.popPendingPingHandler())

        // Replace the connection before the old keepalive ping responds.
        context.manager.retryConnection(to: relayURL)
        let reconnected = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL) !== oldConnection &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(reconnected)
        let newConnection = context.sessionFactory.latestConnection(for: relayURL)

        // Resolving the stale ping with an error must not tear down the replacement socket.
        staleHandler(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        await drainMainQueue()
        await drainMainQueue()

        XCTAssertTrue(context.sessionFactory.latestConnection(for: relayURL) === newConnection)
        XCTAssertEqual(context.manager.relays.first(where: { $0.url == relayURL })?.isConnected, true)
    }

    func test_keepalivePing_sameConnectionSupersessionIgnoresStaleCallback() async throws {
        let relayURL = "wss://keepalive-same-conn-supersede.example"
        let (context, connection) = try await connectAndDeferKeepalive(relayURL: relayURL)
        let firstPingSent = await waitUntil { connection.pendingPingHandlers.count == 1 }
        XCTAssertTrue(firstPingSent)
        let supersededHandler = try XCTUnwrap(connection.popPendingPingHandler())

        // Explicitly re-schedule keepalive on the SAME connection instance to verify
        // token supersession ignores the older callback without tearing down the socket.
        context.manager.scheduleKeepalivePing(
            for: RelayPoolKey(url: relayURL),
            connection: connection,
            generation: context.manager.connectionGeneration
        )
        let secondPingSent = await waitUntil { connection.pendingPingHandlers.count == 1 }
        XCTAssertTrue(secondPingSent)
        let activeHandler = try XCTUnwrap(connection.popPendingPingHandler())

        // Failing the superseded ping must not disconnect or cancel the still-live
        // connection; succeeding the active ping must keep the keepalive chain going.
        supersededHandler(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        activeHandler(nil)

        let thirdPingSent = await waitUntil { connection.pendingPingHandlers.count == 1 }
        XCTAssertTrue(thirdPingSent)
        XCTAssertEqual(connection.cancelCallCount, 0)
        XCTAssertTrue(context.sessionFactory.latestConnection(for: relayURL) === connection)
        XCTAssertEqual(context.manager.relays.first(where: { $0.url == relayURL })?.isConnected, true)
        XCTAssertEqual(context.scheduler.scheduled.count, 0)
    }

    func test_urlSessionWebSocketTaskAdapter_oneShotPingHandlerInvokesAtMostOnce() async {
        let recordedErrors = OSAllocatedUnfairLock(initialState: [Int?]())
        let guarded = URLSessionWebSocketTaskAdapter.makeOneShotPingHandler { error in
            recordedErrors.withLock { errors in
                errors.append((error as NSError?)?.code)
            }
        }

        let transientError = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
        guarded(nil)
        guarded(transientError)
        guarded(transientError)
        XCTAssertEqual(recordedErrors.withLock { $0 }, [nil])

        let concurrentState = OSAllocatedUnfairLock(initialState: (count: 0, firstCode: Int?.none))
        let concurrentGuarded = URLSessionWebSocketTaskAdapter.makeOneShotPingHandler { error in
            concurrentState.withLock { state in
                state.count += 1
                state.firstCode = (error as NSError?)?.code
            }
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    concurrentGuarded(transientError)
                }
            }
        }
        let (finalCount, finalCode) = concurrentState.withLock { ($0.count, $0.firstCode) }
        XCTAssertEqual(finalCount, 1)
        XCTAssertEqual(finalCode, NSURLErrorNetworkConnectionLost)
    }

    func test_keepalivePing_blackholedPongTimesOutAndDisconnectsDeadCircuit() async throws {
        let relayURL = "wss://keepalive-pong-timeout.example"
        let (context, connection) = try await connectAndDeferKeepalive(
            relayURL: relayURL,
            intervalSeconds: 0.01,
            pongTimeoutSeconds: 0.05
        )

        let pingSent = await waitUntil { connection.pendingPingHandlers.count == 1 }
        XCTAssertTrue(pingSent)

        // Without invoking the pong handler, the bounded pong timeout must cancel
        // the dead socket, disconnect the relay, and schedule reconnect.
        let disconnected = await waitUntil {
            connection.cancelCallCount == 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == false &&
            context.scheduler.scheduled.count == 1
        }
        XCTAssertTrue(disconnected)
        XCTAssertEqual(context.manager.relays.first(where: { $0.url == relayURL })?.reconnectAttempts, 1)
    }

    func test_timeoutConfirmedSend_wakesSleepingKeepaliveImmediatelyToProbeDeadSocket() async throws {
        let relayURL = "wss://confirmed-timeout-wakes-keepalive.example"
        let (context, connection) = try await connectAndDeferKeepalive(
            relayURL: relayURL,
            intervalSeconds: 60.0,
            pongTimeoutSeconds: 0.05
        )
        connection.deferSendCompletions = true
        XCTAssertEqual(connection.pendingPingHandlers.count, 0)

        let event = try makeSignedEvent(content: "wake sleeping keepalive")
        var sendResults: [Bool] = []
        context.manager.sendEventImmediately(event, to: [relayURL]) { sendResults.append($0) }
        context.scheduler.runFirst(matchingDelay: TransportConfig.nostrConfirmedSendAckTimeoutSeconds)

        let sendTimedOut = await waitUntil { sendResults == [false] }
        XCTAssertTrue(sendTimedOut)
        // Confirmed-send ACK timeout must wake the sleeping keepalive and probe immediately.
        XCTAssertEqual(connection.pendingPingHandlers.count, 1)

        // When the blackholed socket fails to answer that probe, it disconnects and cancels cleanly.
        let disconnected = await waitUntil {
            connection.cancelCallCount == 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == false &&
            context.scheduler.scheduled.count == 1
        }
        XCTAssertTrue(disconnected)
    }

    func test_timeoutConfirmedSend_coalescesWithInFlightKeepaliveWithoutResettingDeadlineOrFalseDisconnect() async throws {
        let relayURL = "wss://confirmed-timeout-coalesce-keepalive.example"
        let poolKey = RelayPoolKey(url: relayURL)
        // No pong deadline may fire while this test steps through its state.
        // A stalled runner outran a real 0.08 s deadline here, and the test
        // then saw a disconnect that the product did not cause.
        let (context, connection) = try await connectAndDeferKeepalive(
            relayURL: relayURL,
            intervalSeconds: 0.01,
            pongTimeoutSeconds: TestConstants.unlosableInterval
        )
        connection.deferSendCompletions = true

        // Wait for Ping #1 to enter `.awaitingPong`.
        let firstPingSent = await waitUntil { connection.pendingPingHandlers.count == 1 }
        XCTAssertTrue(firstPingSent)

        // Fire a confirmed-send ACK timeout while Ping #1 is already in flight.
        let firstEvent = try makeSignedEvent(content: "coalesce high-rtt pong")
        var firstResults: [Bool] = []
        context.manager.sendEventImmediately(firstEvent, to: [relayURL]) { firstResults.append($0) }
        context.scheduler.runFirst(matchingDelay: TransportConfig.nostrConfirmedSendAckTimeoutSeconds)
        let firstTimedOut = await waitUntil { firstResults == [false] }
        XCTAssertTrue(firstTimedOut)

        // Must coalesce onto Ping #1 rather than queueing a second sendPing on the same socket
        // (avoiding RFC 6455 §5.5.3 single-pong false disconnects on high-RTT relays).
        XCTAssertEqual(connection.pendingPingHandlers.count, 1)
        let inFlightHandler = try XCTUnwrap(connection.popPendingPingHandler())
        inFlightHandler(nil)

        // Single pong settles Ping #1 and schedules Ping #2 cleanly without disconnecting.
        let secondPingSent = await waitUntil { connection.pendingPingHandlers.count == 1 }
        XCTAssertTrue(secondPingSent)
        XCTAssertEqual(connection.cancelCallCount, 0)
        XCTAssertEqual(context.manager.relays.first(where: { $0.url == relayURL })?.isConnected, true)

        // Now keep Ping #2 unanswered while repeated confirmed-send timeouts fire:
        // Ping #2's running pong deadline must NOT be cancelled/reset.
        let secondPing = try XCTUnwrap(context.manager.keepalives[poolKey])
        let secondPingDeadline = try XCTUnwrap(secondPing.task)
        for index in 0..<3 {
            let repeatedEvent = try makeSignedEvent(content: "blackhole-probe-\(index)")
            var repeatedResults: [Bool] = []
            context.manager.sendEventImmediately(repeatedEvent, to: [relayURL]) { repeatedResults.append($0) }
            context.scheduler.runFirst(matchingDelay: TransportConfig.nostrConfirmedSendAckTimeoutSeconds)
            let repeatedTimedOut = await waitUntil { repeatedResults == [false] }
            XCTAssertTrue(repeatedTimedOut)
        }
        XCTAssertEqual(connection.pendingPingHandlers.count, 1)
        let keepaliveAfterProbes = try XCTUnwrap(context.manager.keepalives[poolKey])
        XCTAssertEqual(keepaliveAfterProbes.token, secondPing.token)
        XCTAssertEqual(keepaliveAfterProbes.task, secondPingDeadline)
        XCTAssertFalse(secondPingDeadline.isCancelled)
        XCTAssertEqual(connection.cancelCallCount, 0)

        // Ping #2 is still the live probe: its failure takes the socket down once.
        let secondPingHandler = try XCTUnwrap(connection.popPendingPingHandler())
        secondPingHandler(URLError(.timedOut))
        let disconnected = await waitUntil {
            connection.cancelCallCount == 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == false &&
            context.scheduler.scheduled.count == 1
        }
        XCTAssertTrue(disconnected)
    }

    func test_connectToRelay_blackholedInitialPingTimesOutCancelsSocketAndSchedulesReconnect() async throws {
        let relayURL = "wss://connect-ping-timeout.example"
        let context = makeContext(permission: .denied)
        context.sessionFactory.deferPingCompletionsByURL.insert(relayURL)
        context.manager.connectPingTimeoutSeconds = 0.05

        context.manager.ensureConnections(to: [relayURL])
        let initialCreated = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.pendingPingHandlers.count == 1
        }
        XCTAssertTrue(initialCreated)
        let wedgedConnection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relayURL))

        // Simulate a wedged SOCKS5 / TLS / WebSocket connect where `sendPing` never calls back.
        let timedOut = await waitUntil {
            wedgedConnection.cancelCallCount == 1 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == false &&
            context.manager.relays.first(where: { $0.url == relayURL })?.reconnectAttempts == 1 &&
            context.scheduler.scheduled.count == 1
        }
        XCTAssertTrue(timedOut)

        // A late pong callback for the timed-out socket must be ignored.
        let lateHandler = try XCTUnwrap(wedgedConnection.popPendingPingHandler())
        lateHandler(nil)
        await drainMainQueue()
        await drainMainQueue()
        XCTAssertEqual(context.manager.relays.first(where: { $0.url == relayURL })?.isConnected, false)

        // Running the backoff timer opens a fresh connection that succeeds cleanly.
        context.sessionFactory.deferPingCompletionsByURL.remove(relayURL)
        context.scheduler.runNext()
        let reconnected = await waitUntil {
            context.sessionFactory.connectionsByURL[relayURL]?.count == 2 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(reconnected)
    }

    func test_connectToRelay_defersInboundPipelineUntilConnected() async throws {
        let relayURL = "wss://deferred-pipeline.example"
        let context = makeContext(permission: .denied)
        context.sessionFactory.deferPingCompletionsByURL.insert(relayURL)

        context.manager.ensureConnections(to: [relayURL])
        let initialCreated = await waitUntil {
            context.sessionFactory.latestConnection(for: relayURL)?.pendingPingHandlers.count == 1
        }
        XCTAssertTrue(initialCreated)

        // While initial ping/handshake is still pending, no inbound verify pipeline task should be running.
        XCTAssertFalse(context.manager.inboundRouter.hasRunningPipeline(for: relayURL))

        // Failing the connect handshake must tear down without ever starting the pipeline.
        let failedConnection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relayURL))
        let failedPing = try XCTUnwrap(failedConnection.popPendingPingHandler())
        failedPing(NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL))

        let disconnected = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.reconnectAttempts == 1 &&
            context.scheduler.scheduled.count == 1
        }
        XCTAssertTrue(disconnected)
        XCTAssertFalse(context.manager.inboundRouter.hasRunningPipeline(for: relayURL))

        // Once a retry actually connects (pong succeeds), the inbound pipeline starts.
        context.sessionFactory.deferPingCompletionsByURL.remove(relayURL)
        context.scheduler.runNext()
        let reconnected = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true &&
            context.manager.inboundRouter.hasRunningPipeline(for: relayURL)
        }
        XCTAssertTrue(reconnected)
    }

    @MainActor
    func test_torWillRestart_disconnectsActiveRelaysAndReconnectsAfterTorDidBecomeReady() async throws {
        let center = NotificationCenter()
        let context = makeContext(
            permission: .authorized,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            notificationCenter: center
        )
        context.manager.connect()

        let initialConnected = await waitUntil {
            context.manager.isDMRelayConnected &&
            context.manager.relays.count == self.expectedDefaultRelayCount &&
            context.manager.relays.allSatisfy(\.isConnected)
        }
        XCTAssertTrue(initialConnected)

        context.manager.subscribe(filter: makeFilter(), id: "tor-restart-sub", relayUrls: nil) { _ in }
        let defaultURL = try XCTUnwrap(NostrRelayManager.builtInRelayURLs.first)
        let subSentInitially = await waitUntil {
            context.sessionFactory.latestConnection(for: defaultURL)?.sentStrings.contains {
                $0.contains("\"REQ\",\"tor-restart-sub\"")
            } == true
        }
        XCTAssertTrue(subSentInitially)
        let initialConnections = NostrRelayManager.builtInRelayURLs.compactMap {
            context.sessionFactory.latestConnection(for: $0)
        }
        XCTAssertEqual(initialConnections.count, expectedDefaultRelayCount)

        // Simulate Tor restarting (e.g., Wi-Fi <-> Cellular interface switch).
        context.torWaiter.isReady = false
        center.post(name: .TorWillRestart, object: nil)

        let tornDown = await waitUntil {
            !context.manager.isConnected &&
            !context.manager.isDMRelayConnected &&
            initialConnections.allSatisfy { $0.cancelCallCount >= 1 }
        }
        XCTAssertTrue(tornDown)
        XCTAssertTrue(context.manager.relays.allSatisfy { $0.reconnectAttempts == 0 && $0.lastError == nil })

        // Complete Tor restart and verify fresh relay sockets + subscription replay.
        context.torWaiter.isReady = true
        context.torWaiter.resolve(true)
        center.post(name: .TorDidBecomeReady, object: nil)

        let reconnected = await waitUntil {
            context.manager.isDMRelayConnected &&
            context.manager.relays.allSatisfy(\.isConnected) &&
            context.sessionFactory.latestConnection(for: defaultURL)?.sentStrings.contains {
                $0.contains("\"REQ\",\"tor-restart-sub\"")
            } == true
        }
        XCTAssertTrue(reconnected)
        let replacementConnections = NostrRelayManager.builtInRelayURLs.compactMap {
            context.sessionFactory.latestConnection(for: $0)
        }
        XCTAssertEqual(replacementConnections.count, expectedDefaultRelayCount)
        for (oldConn, newConn) in zip(initialConnections, replacementConnections) {
            XCTAssertFalse(oldConn === newConn)
        }
    }

    @MainActor
    func test_torWillRestart_withQueuedSubscriptionWhileRestarting_reconnectsBothDefaultAndQueuedRelays() async {
        let center = NotificationCenter()
        let geoURL = "wss://geo-during-restart.example"
        let context = makeContext(
            permission: .authorized,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            notificationCenter: center
        )
        context.manager.connect()

        let initialConnected = await waitUntil {
            context.manager.isDMRelayConnected &&
            context.manager.relays.count == self.expectedDefaultRelayCount
        }
        XCTAssertTrue(initialConnected)

        context.torWaiter.isReady = false
        center.post(name: .TorWillRestart, object: nil)

        let disconnected = await waitUntil {
            !context.manager.isConnected
        }
        XCTAssertTrue(disconnected)

        // Queue a geohash subscription while Tor is mid-restart.
        context.manager.subscribe(filter: makeFilter(), id: "geo-restart-sub", relayUrls: [geoURL]) { _ in }

        // Tor finishes restarting via TorDidBecomeReady; both geoURL and default relays must come up.
        context.torWaiter.isReady = true
        context.torWaiter.resolve(true)
        center.post(name: .TorDidBecomeReady, object: nil)

        let allReconnected = await waitUntil {
            context.manager.isDMRelayConnected &&
            context.manager.relays.contains(where: { $0.url == geoURL && $0.isConnected })
        }
        XCTAssertTrue(allReconnected)
    }

    @MainActor
    func test_torWillRestart_inDirectMode_doesNotDisconnectActiveRelays() async {
        let center = NotificationCenter()
        let context = makeContext(
            permission: .authorized,
            userTorEnabled: false,
            torEnforced: false,
            torIsReady: true,
            notificationCenter: center
        )
        context.manager.connect()

        let connected = await waitUntil {
            context.manager.isDMRelayConnected
        }
        XCTAssertTrue(connected)
        let initialConnections = context.sessionFactory.allConnections

        center.post(name: .TorWillRestart, object: nil)
        await drainMainQueue()

        XCTAssertTrue(context.manager.isDMRelayConnected)
        XCTAssertTrue(initialConnections.allSatisfy { $0.cancelCallCount == 0 })
    }

    @MainActor
    func test_torWillRestart_clearsRelayBackoffAndTorDidBecomeReadyRecoversWithPendingQueue() async throws {
        let center = NotificationCenter()
        let queuedURL = "wss://queued-during-restart.example"
        let context = makeContext(
            permission: .authorized,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            notificationCenter: center
        )
        context.manager.connect()

        let defaultURL = try XCTUnwrap(NostrRelayManager.builtInRelayURLs.first)
        let connected = await waitUntil {
            context.manager.relays.first(where: { $0.url == defaultURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        // Put one relay into backoff with an error before Tor restarts.
        let failingConnection = try XCTUnwrap(context.sessionFactory.latestConnection(for: defaultURL))
        failingConnection.fail(error: URLError(.networkConnectionLost))
        let enteredBackoff = await waitUntil {
            guard let relay = context.manager.relays.first(where: { $0.url == defaultURL }) else {
                return false
            }
            return relay.reconnectAttempts == 1 && relay.lastError != nil && relay.nextReconnectTime != nil
        }
        XCTAssertTrue(enteredBackoff)

        // Background across `.TorWillRestart` so `handleTorWillRestart()` tears
        // down sockets and clears backoff WITHOUT queuing default relays into
        // `pendingTorConnectionURLs`.
        context.torForeground.value = false
        context.torWaiter.isReady = false
        center.post(name: .TorWillRestart, object: nil)

        let clearedBackoff = await waitUntil {
            !context.manager.isConnected &&
            context.manager.relays.allSatisfy {
                $0.reconnectAttempts == 0 && $0.lastError == nil && $0.nextReconnectTime == nil
            }
        }
        XCTAssertTrue(clearedBackoff)

        // Return to foreground and queue ONLY `queuedURL` into `pendingTorConnectionURLs`
        // (leaving default relays absent from `pending`). Signaling readiness strictly via
        // `.TorDidBecomeReady` (without resolving `torWaiter`) proves `resetForNetworkRecovery()`
        // still runs when `pending` is non-empty so default relays also reconnect.
        context.torForeground.value = true
        context.manager.subscribe(filter: makeFilter(), id: "queued-fallback-sub", relayUrls: [queuedURL]) { _ in }
        context.torWaiter.isReady = true
        center.post(name: .TorDidBecomeReady, object: nil)

        let recoveredAll = await waitUntil {
            context.manager.isDMRelayConnected &&
            context.manager.relays.contains(where: { $0.url == queuedURL && $0.isConnected })
        }
        XCTAssertTrue(recoveredAll)
    }

    @MainActor
    func test_torWillRestart_rearmsParkedEOSEFallbackAfterGenerationBump() async {
        let center = NotificationCenter()
        let relayURL = "wss://parked-eose-restart.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: false,
            notificationCenter: center
        )
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "parked-restart-sub",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )
        XCTAssertEqual(context.scheduler.scheduled.count, 1)

        center.post(name: .TorWillRestart, object: nil)
        let rearmed = await waitUntil {
            context.scheduler.scheduled.count == 2
        }
        XCTAssertTrue(rearmed)

        // Pre-restart fallback timer belongs to the invalidated connection generation.
        context.scheduler.runNext()
        await Task.yield()
        await drainMainQueue()
        XCTAssertEqual(eoseCount, 0)

        // Re-armed fallback timer fires on the post-restart connection generation.
        context.scheduler.runNext()
        let fired = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(fired)
        XCTAssertEqual(eoseCount, 1)
    }

    @MainActor
    func test_torWillRestart_whenBackgrounded_disconnectsWithoutQueuingReconnect() async throws {
        let center = NotificationCenter()
        let context = makeContext(
            permission: .authorized,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            notificationCenter: center
        )
        context.manager.connect()

        let connected = await waitUntil {
            context.manager.isDMRelayConnected &&
            context.manager.relays.count == self.expectedDefaultRelayCount
        }
        XCTAssertTrue(connected)
        let initialConnections = context.sessionFactory.allConnections
        let initialAwaitCount = context.torWaiter.awaitCallCount

        context.torForeground.value = false
        context.torWaiter.isReady = false
        center.post(name: .TorWillRestart, object: nil)

        let disconnected = await waitUntil {
            !context.manager.isConnected &&
            initialConnections.allSatisfy { $0.cancelCallCount >= 1 }
        }
        XCTAssertTrue(disconnected)
        XCTAssertEqual(context.torWaiter.awaitCallCount, initialAwaitCount)
    }

    @MainActor
    func test_torWillRestart_whileInactive_unblocksParkedEOSECallbacks() async {
        let center = NotificationCenter()
        let relayURL = "wss://parked-eose-inactive.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: false,
            notificationCenter: center
        )
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "parked-inactive-sub",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )
        XCTAssertEqual(eoseCount, 0)

        context.activationAllowed.value = false
        center.post(name: .TorWillRestart, object: nil)

        let unblocked = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(unblocked)
    }

    @MainActor
    func test_torWillRestart_whileBackgrounded_rearmsParkedEOSEFallback() async {
        let center = NotificationCenter()
        let relayURL = "wss://parked-eose-bg.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: false,
            notificationCenter: center
        )
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "parked-bg-sub",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )
        XCTAssertEqual(context.scheduler.scheduled.count, 1)

        context.torForeground.value = false
        center.post(name: .TorWillRestart, object: nil)

        let rearmed = await waitUntil {
            context.scheduler.scheduled.count == 2
        }
        XCTAssertTrue(rearmed)

        // Pre-restart fallback timer is voided by disconnect()'s generation bump.
        context.scheduler.runNext()
        await Task.yield()
        await drainMainQueue()
        XCTAssertEqual(eoseCount, 0)

        // Re-armed fallback timer fires cleanly even though reconnect was skipped in background.
        context.scheduler.runNext()
        let fired = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(fired)
    }

    @MainActor
    func test_staleTorDidBecomeReady_whileTorNotReady_doesNotPrematurelyPromoteParkedEOSE() async {
        let center = NotificationCenter()
        let relayURL = "wss://stale-ready-eose.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: false,
            notificationCenter: center
        )
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "stale-ready-sub",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )
        XCTAssertEqual(context.scheduler.scheduled.count, 1)

        // A stale `.TorDidBecomeReady` arrives while Tor is already back in not-ready state,
        // followed by `.TorWillRestart`. Drain `DispatchQueue.main` so `.TorDidBecomeReady`'s
        // `.receive(on: DispatchQueue.main)` sink executes before `.TorWillRestart`: the parked
        // callback must stay parked without scheduling a promoted EOSE fallback timer, and
        // `.TorWillRestart` must re-arm the fallback cleanly for the new connection generation.
        center.post(name: .TorDidBecomeReady, object: nil)
        await drainMainQueue()
        XCTAssertEqual(context.scheduler.scheduled.count, 1)
        XCTAssertEqual(eoseCount, 0)

        center.post(name: .TorWillRestart, object: nil)
        await drainMainQueue()
        XCTAssertEqual(context.scheduler.scheduled.count, 2)
        XCTAssertEqual(eoseCount, 0)

        // Pre-restart timer was invalidated by connectionGeneration bump; re-armed timer fires once.
        context.scheduler.runNext()
        await drainMainQueue()
        XCTAssertEqual(eoseCount, 0)

        context.scheduler.runNext()
        let fired = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(fired)
    }

    @MainActor
    func test_torWillRestart_whileTorStillReportsReady_defersReconnectUntilTorDidBecomeReady() async throws {
        let center = NotificationCenter()
        let context = makeContext(
            permission: .authorized,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            notificationCenter: center
        )
        context.manager.connect()

        let initialConnected = await waitUntil {
            context.manager.isDMRelayConnected &&
            context.manager.relays.count == self.expectedDefaultRelayCount &&
            context.manager.relays.allSatisfy(\.isConnected)
        }
        XCTAssertTrue(initialConnected)
        let initialConnections = context.sessionFactory.allConnections
        XCTAssertEqual(initialConnections.count, expectedDefaultRelayCount)

        // Post `.TorWillRestart` while `torIsReady()` still returns true (the
        // ordering when `.TorWillRestart` posts before `isReady` flips to false).
        // Sockets must be torn down without immediately recreating connections
        // against the dying Arti instance.
        center.post(name: .TorWillRestart, object: nil)
        await Task.yield()
        await drainMainQueue()

        XCTAssertFalse(context.manager.isConnected)
        XCTAssertFalse(context.manager.isDMRelayConnected)
        XCTAssertTrue(initialConnections.allSatisfy { $0.cancelCallCount >= 1 })
        XCTAssertEqual(context.sessionFactory.allConnections.count, initialConnections.count)

        // Reconnection proceeds only once `.TorDidBecomeReady` fires.
        center.post(name: .TorDidBecomeReady, object: nil)
        let reconnected = await waitUntil {
            context.manager.isDMRelayConnected &&
            context.manager.relays.allSatisfy(\.isConnected)
        }
        XCTAssertTrue(reconnected)
        XCTAssertEqual(context.sessionFactory.allConnections.count, initialConnections.count * 2)
    }

    @MainActor
    func test_torWillRestart_whenTorStillReportsReady_defersParkedEOSEUntilTorDidBecomeReady() async throws {
        let center = NotificationCenter()
        let relayURL = "wss://already-ready-restart.example"
        let context = makeContext(
            permission: .denied,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: false,
            notificationCenter: center
        )
        var eoseCount = 0

        context.manager.subscribe(
            filter: makeFilter(),
            id: "already-ready-restart-sub",
            relayUrls: [relayURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )
        XCTAssertEqual(context.scheduler.scheduled.count, 1)
        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 1)

        // Even if `torIsReady()` returns true when `.TorWillRestart` posts
        // synchronously, `handleTorWillRestart()` must keep parked EOSE
        // callbacks parked (with a re-armed fallback timer) and defer socket
        // creation until `.TorDidBecomeReady`.
        context.torWaiter.isReady = true
        center.post(name: .TorWillRestart, object: nil)
        await Task.yield()
        await drainMainQueue()

        XCTAssertEqual(context.manager.debugPendingEOSECallbackCount, 1)
        XCTAssertEqual(context.scheduler.scheduled.count, 2)
        XCTAssertEqual(eoseCount, 0)
        XCTAssertTrue(context.sessionFactory.allConnections.isEmpty)

        center.post(name: .TorDidBecomeReady, object: nil)
        let connected = await waitUntil {
            context.manager.debugPendingEOSECallbackCount == 0 &&
            context.manager.relays.contains(where: { $0.url == relayURL && $0.isConnected })
        }
        XCTAssertTrue(connected)

        let connection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relayURL))
        try connection.emitEOSE(subscriptionID: "already-ready-restart-sub")

        let receivedEOSE = await waitUntil { eoseCount == 1 }
        XCTAssertTrue(receivedEOSE)
    }

    @MainActor
    func test_torWillRestart_handlesMainThreadSynchronouslyBeforeAsyncURLSessionCancelCallbacks() async throws {
        let center = NotificationCenter()
        let context = makeContext(
            permission: .authorized,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            notificationCenter: center
        )
        context.manager.connect()

        let defaultURL = try XCTUnwrap(NostrRelayManager.builtInRelayURLs.first)
        let connected = await waitUntil {
            context.manager.isDMRelayConnected &&
            context.manager.relays.first(where: { $0.url == defaultURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        var eoseCount = 0
        context.manager.subscribe(
            filter: makeFilter(),
            id: "cancel-race-sub",
            relayUrls: [defaultURL],
            handler: { _ in },
            onEOSE: { eoseCount += 1 }
        )
        let connection = try XCTUnwrap(context.sessionFactory.latestConnection(for: defaultURL))
        let scheduledBeforeRestart = context.scheduler.scheduled.count

        // Simulate URLSession.invalidateAndCancel() failing `receive` with URLError(.cancelled)
        // on the same main-actor turn right before TorManager posts `.TorWillRestart`.
        connection.fail(error: URLError(.cancelled))
        context.torWaiter.isReady = false
        center.post(name: .TorWillRestart, object: nil)

        // Allow the queued async `handleDisconnection` Task to execute.
        await Task.yield()
        await drainMainQueue()

        XCTAssertEqual(context.scheduler.scheduled.count, scheduledBeforeRestart)
        XCTAssertEqual(eoseCount, 1)
        XCTAssertTrue(context.manager.relays.allSatisfy {
            !$0.isConnected && $0.reconnectAttempts == 0 && $0.lastError == nil && $0.nextReconnectTime == nil
        })
    }

    func test_torDMRelayFailures_rotateCircuitAndRestartStalledTorAfterConsecutiveWaves() async {
        var rotatedContexts: [TorURLSession.IsolationContext] = []
        var stalledTorRestarts = 0
        let context = makeContext(
            permission: .authorized,
            activationAllowed: false,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            rotateSessionForContext: { rotatedContexts.append($0) },
            restartTorForStalledCircuits: { stalledTorRestarts += 1 }
        )

        let timeoutError = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        for relay in NostrRelayManager.builtInRelayURLs {
            context.sessionFactory.pingErrorByURL[relay] = timeoutError
        }
        context.activationAllowed.value = true

        // Wave 1: all standing DM relays fail over Tor -> rotates `.nostrDM` circuit once.
        context.manager.connect()
        let wave1Rotated = await waitUntil {
            rotatedContexts == [.nostrDM] && context.scheduler.scheduled.count == self.expectedDefaultRelayCount
        }
        XCTAssertTrue(wave1Rotated)
        XCTAssertEqual(stalledTorRestarts, 0)

        // Wave 2 (staggered): first relay failing alone must NOT prematurely rotate or restart Arti.
        context.scheduler.runNext()
        await drainMainQueue()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(rotatedContexts.count, 1)
        XCTAssertEqual(stalledTorRestarts, 0)

        // Once the remaining standing DM relays fail on the rotated circuit while Tor still claims ready ->
        // rotates circuit and triggers a rate-limited Arti restart to heal blackholed guard sockets.
        let remainingWave1Retries = self.expectedDefaultRelayCount - 1
        for _ in 0..<remainingWave1Retries {
            context.scheduler.runNext()
        }
        let torRestarted = await waitUntil {
            rotatedContexts.count == 2 && stalledTorRestarts == 1
        }
        XCTAssertTrue(torRestarted)
    }

    func test_stalledTorRestartCooldown_doublesAfterEachRestartUpToCap() {
        XCTAssertEqual(NostrRelayManager.stalledTorRestartCooldown(afterConsecutiveRestarts: 0), 120)
        XCTAssertEqual(NostrRelayManager.stalledTorRestartCooldown(afterConsecutiveRestarts: 1), 120)
        XCTAssertEqual(NostrRelayManager.stalledTorRestartCooldown(afterConsecutiveRestarts: 2), 240)
        XCTAssertEqual(NostrRelayManager.stalledTorRestartCooldown(afterConsecutiveRestarts: 3), 480)
        XCTAssertEqual(NostrRelayManager.stalledTorRestartCooldown(afterConsecutiveRestarts: 4), 960)
        XCTAssertEqual(NostrRelayManager.stalledTorRestartCooldown(afterConsecutiveRestarts: 5), 1800)
        XCTAssertEqual(NostrRelayManager.stalledTorRestartCooldown(afterConsecutiveRestarts: Int.max), 1800)
    }

    func test_torDMRelayFailures_waitLongerBeforeEachFurtherStalledTorRestart() async {
        var rotatedContexts: [TorURLSession.IsolationContext] = []
        var stalledTorRestarts = 0
        let context = makeContext(
            permission: .authorized,
            activationAllowed: false,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            rotateSessionForContext: { rotatedContexts.append($0) },
            restartTorForStalledCircuits: { stalledTorRestarts += 1 }
        )

        let timeoutError = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        for relay in NostrRelayManager.builtInRelayURLs {
            context.sessionFactory.pingErrorByURL[relay] = timeoutError
        }
        // Two restarts already failed to bring a DM relay back; the last one
        // was 200s ago: past the first 120s cooldown, short of the 240s one.
        context.manager.consecutiveStalledTorRestarts = 2
        context.manager.lastStalledTorRestartAt = context.clock.now.addingTimeInterval(-200)
        context.activationAllowed.value = true

        context.manager.connect()
        let wave1 = await waitUntil {
            rotatedContexts.count == 1 && context.scheduler.scheduled.count == self.expectedDefaultRelayCount
        }
        XCTAssertTrue(wave1)

        for _ in 0..<self.expectedDefaultRelayCount {
            context.scheduler.runNext()
        }
        let wave2 = await waitUntil {
            rotatedContexts.count == 2 && context.scheduler.scheduled.count == self.expectedDefaultRelayCount
        }
        XCTAssertTrue(wave2)
        XCTAssertEqual(stalledTorRestarts, 0)

        context.clock.now = context.clock.now.addingTimeInterval(41)
        for _ in 0..<self.expectedDefaultRelayCount {
            context.scheduler.runNext()
        }
        let restarted = await waitUntil {
            rotatedContexts.count == 3 && stalledTorRestarts == 1
        }
        XCTAssertTrue(restarted)
        XCTAssertEqual(context.manager.consecutiveStalledTorRestarts, 3)
    }

    func test_dmRelayConnect_resetsStalledTorRestartBackoff() async {
        let context = makeContext(
            permission: .authorized,
            activationAllowed: false,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true
        )
        context.manager.consecutiveStalledTorRestarts = 4
        context.manager.lastStalledTorRestartAt = context.clock.now
        context.activationAllowed.value = true

        context.manager.connect()
        let connected = await waitUntil { context.manager.isDMRelayConnected }
        XCTAssertTrue(connected)
        XCTAssertEqual(context.manager.consecutiveStalledTorRestarts, 0)
        XCTAssertNil(context.manager.lastStalledTorRestartAt)
    }

    func test_sendEventImmediately_kicksRecoveryWhenAllDMRelaysFailedOrDisconnected() async throws {
        var rotatedContexts: [TorURLSession.IsolationContext] = []
        let context = makeContext(
            permission: .authorized,
            activationAllowed: false,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            rotateSessionForContext: { rotatedContexts.append($0) }
        )

        // Mark all standing DM relays failed with DNS errors so no reconnect timer is imminent.
        let dnsError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)
        for relay in NostrRelayManager.builtInRelayURLs {
            context.sessionFactory.pingErrorByURL[relay] = dnsError
        }
        context.activationAllowed.value = true
        context.manager.connect()
        let allFailed = await waitUntil {
            !context.manager.isDMRelayConnected &&
            context.manager.relays.count == self.expectedDefaultRelayCount &&
            context.manager.relays.allSatisfy { $0.reconnectAttempts == TransportConfig.nostrRelayMaxReconnectAttempts }
        }
        XCTAssertTrue(allFailed)

        // Network recovers; user sends a DM while relays are all dead.
        for relay in NostrRelayManager.builtInRelayURLs {
            context.sessionFactory.pingErrorByURL[relay] = nil
        }
        let rotationsBeforeSend = rotatedContexts.count
        let event = try makeSignedEvent(content: "wake relays")
        var acceptedResults: [Bool] = []
        context.manager.sendEventImmediately(event, isolationContext: .nostrDM) {
            acceptedResults.append($0)
        }

        XCTAssertEqual(acceptedResults, [false])
        let recovered = await waitUntil {
            context.manager.isDMRelayConnected && rotatedContexts.count > rotationsBeforeSend
        }
        XCTAssertTrue(recovered)
    }

    func test_sendEventImmediately_dmRecoveryKickLeavesOtherContextsBackoffAlone() async throws {
        let geoRelay = "wss://geo-backoff.example"
        let context = makeContext(
            permission: .authorized,
            activationAllowed: false,
            userTorEnabled: true,
            torEnforced: true,
            torIsReady: true,
            rotateSessionForContext: { _ in }
        )

        let dnsError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)
        for relay in NostrRelayManager.builtInRelayURLs + [geoRelay] {
            context.sessionFactory.pingErrorByURL[relay] = dnsError
        }
        context.activationAllowed.value = true
        context.manager.connect()
        context.manager.ensureConnections(to: [geoRelay], isolationContext: .nostrGeo("9q8yy"))
        let allFailed = await waitUntil {
            !context.manager.isDMRelayConnected &&
            context.manager.relays.filter { $0.isolationContext == .nostrDM }
                .allSatisfy { $0.reconnectAttempts == TransportConfig.nostrRelayMaxReconnectAttempts } &&
            context.manager.relays.first(where: { $0.url == geoRelay })?.reconnectAttempts
                == TransportConfig.nostrRelayMaxReconnectAttempts
        }
        XCTAssertTrue(allFailed)

        // The network heals for every relay; only the DM send may retry.
        for relay in NostrRelayManager.builtInRelayURLs + [geoRelay] {
            context.sessionFactory.pingErrorByURL[relay] = nil
        }
        let geoRequestsBefore = context.sessionFactory.requestedURLs.filter { $0 == geoRelay }.count
        let event = try makeSignedEvent(content: "wake dm relays only")
        context.manager.sendEventImmediately(event, isolationContext: .nostrDM) { _ in }

        let dmRecovered = await waitUntil { context.manager.isDMRelayConnected }
        XCTAssertTrue(dmRecovered)
        let geo = context.manager.relays.first(where: { $0.url == geoRelay })
        XCTAssertEqual(geo?.isConnected, false)
        XCTAssertEqual(geo?.reconnectAttempts, TransportConfig.nostrRelayMaxReconnectAttempts)
        XCTAssertEqual(context.sessionFactory.requestedURLs.filter { $0 == geoRelay }.count, geoRequestsBefore)
    }

    func test_standingDefaultDMRelay_schedulesCooldownRecoveryAfterPermanentDNSFailure() async {
        let context = makeContext(permission: .authorized, activationAllowed: false)
        let dnsError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)
        for relay in NostrRelayManager.builtInRelayURLs {
            context.sessionFactory.pingErrorByURL[relay] = dnsError
        }
        context.activationAllowed.value = true

        context.manager.connect()
        let cooldownScheduled = await waitUntil {
            context.manager.relays.count == self.expectedDefaultRelayCount &&
            context.manager.relays.allSatisfy { $0.reconnectAttempts == TransportConfig.nostrRelayMaxReconnectAttempts } &&
            context.scheduler.scheduled.count == self.expectedDefaultRelayCount
        }
        XCTAssertTrue(cooldownScheduled)
        XCTAssertTrue(context.scheduler.scheduled.allSatisfy { $0.delay >= TransportConfig.nostrRelayFailureCooldownSeconds })

        // When cooldown elapses and DNS heals, standing DM relays recover automatically.
        for relay in NostrRelayManager.builtInRelayURLs {
            context.sessionFactory.pingErrorByURL[relay] = nil
        }
        context.clock.now = context.clock.now.addingTimeInterval(TransportConfig.nostrRelayFailureCooldownSeconds + 2)
        while !context.scheduler.scheduled.isEmpty {
            context.scheduler.runNext()
        }
        let reconnected = await waitUntil {
            context.manager.isDMRelayConnected
        }
        XCTAssertTrue(reconnected)
    }

    func test_feedPoolWithFollowSubscription_schedulesCooldownRecoveryAfterPermanentDNSFailure() async {
        let context = makeContext(permission: .authorized)
        context.manager.connect()
        let dmConnected = await waitUntil { context.manager.isDMRelayConnected }
        XCTAssertTrue(dmConnected)

        // DNS now fails for new sockets. The durable follow request opens the feed pools.
        let dnsError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)
        for relay in NostrRelayManager.builtInRelayURLs {
            context.sessionFactory.pingErrorByURL[relay] = dnsError
        }
        let author = String(repeating: "b", count: 64)
        context.manager.subscribe(filter: .authorNotes([author]), id: "homefeed-following") { _ in }

        func feedPools() -> [NostrRelayManager.Relay] {
            context.manager.relays.filter { $0.isolationContext == .nostrFeed }
        }
        func cooldownRetries() -> Int {
            context.scheduler.scheduled.filter { $0.delay >= TransportConfig.nostrRelayFailureCooldownSeconds }.count
        }
        let cooldownScheduled = await waitUntil {
            feedPools().count == self.expectedDefaultRelayCount &&
            feedPools().allSatisfy { $0.reconnectAttempts == TransportConfig.nostrRelayMaxReconnectAttempts } &&
            cooldownRetries() == self.expectedDefaultRelayCount
        }
        XCTAssertTrue(cooldownScheduled)
        XCTAssertTrue(context.manager.hasRegisteredSubscription(id: "homefeed-following"))
        XCTAssertFalse(context.manager.isFeedRelayConnected)

        // When the cooldown elapses and DNS heals, the feed pools recover and the request goes out again.
        for relay in NostrRelayManager.builtInRelayURLs {
            context.sessionFactory.pingErrorByURL[relay] = nil
        }
        context.clock.now = context.clock.now.addingTimeInterval(TransportConfig.nostrRelayFailureCooldownSeconds + 2)
        while !context.scheduler.scheduled.isEmpty {
            context.scheduler.runNext()
        }
        let reconnected = await waitUntil { context.manager.isFeedRelayConnected }
        XCTAssertTrue(reconnected)
    }

    func test_idleFeedPool_schedulesNoCooldownRecoveryAfterPermanentDNSFailure() async {
        let context = makeContext(permission: .authorized)
        context.manager.connect()
        let dmConnected = await waitUntil { context.manager.isDMRelayConnected }
        XCTAssertTrue(dmConnected)

        let dnsError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)
        for relay in NostrRelayManager.builtInRelayURLs {
            context.sessionFactory.pingErrorByURL[relay] = dnsError
        }
        // A one-shot profile lookup opens the feed pools and ends before they fail.
        let author = String(repeating: "b", count: 64)
        context.manager.subscribe(filter: .authorProfiles([author]), id: "profiles") { _ in }
        context.manager.unsubscribe(id: "profiles")

        let failed = await waitUntil {
            let feedPools = context.manager.relays.filter { $0.isolationContext == .nostrFeed }
            return feedPools.count == self.expectedDefaultRelayCount &&
                feedPools.allSatisfy { $0.reconnectAttempts == TransportConfig.nostrRelayMaxReconnectAttempts }
        }
        XCTAssertTrue(failed)
        await drainMainQueue()
        // No registered request needs these pools, so nothing reopens them.
        XCTAssertTrue(context.scheduler.scheduled.allSatisfy {
            $0.delay < TransportConfig.nostrRelayFailureCooldownSeconds
        })
    }

    func test_receiveEvent_forgedSignatureStrikeThresholdDisconnectsAndEscalatesCooldownWithoutAffectingSiblingRelay() async throws {
        let badRelay = "wss://forged-flood-bad.example"
        let goodRelay = "wss://forged-flood-good.example"
        let context = makeContext(permission: .denied)
        var receivedIDs: [String] = []

        context.manager.subscribe(
            filter: makeFilter(),
            id: "strike-sub",
            relayUrls: [badRelay, goodRelay]
        ) { event in
            receivedIDs.append(event.id)
        }

        let initialSubscribed = await waitUntil {
            context.sessionFactory.latestConnection(for: badRelay)?.sentStrings.count == 1 &&
            context.sessionFactory.latestConnection(for: goodRelay)?.sentStrings.count == 1 &&
            context.manager.relays.first(where: { $0.url == badRelay })?.isConnected == true &&
            context.manager.relays.first(where: { $0.url == goodRelay })?.isConnected == true
        }
        XCTAssertTrue(initialSubscribed)

        let badConn1 = try XCTUnwrap(context.sessionFactory.latestConnection(for: badRelay))
        let goodConn = try XCTUnwrap(context.sessionFactory.latestConnection(for: goodRelay))

        // Below threshold (7 strikes within 60s): relay stays connected and still delivers valid events.
        for i in 0..<(TransportConfig.nostrInvalidSignatureStrikeThreshold - 1) {
            let forged = invalidSignatureCopy(of: try makeSignedEvent(content: "forged-pre-\(i)"))
            try badConn1.emitEventMessage(subscriptionID: "strike-sub", event: forged)
        }
        let preThresholdValid = try makeSignedEvent(content: "valid-before-ban")
        try badConn1.emitEventMessage(subscriptionID: "strike-sub", event: preThresholdValid)

        let preThresholdSettled = await waitUntil {
            receivedIDs == [preThresholdValid.id] &&
            context.manager.debugInvalidSignatureStrikeCount(for: badRelay)
                == TransportConfig.nostrInvalidSignatureStrikeThreshold - 1
        }
        XCTAssertTrue(preThresholdSettled)
        XCTAssertEqual(context.manager.relays.first(where: { $0.url == badRelay })?.isConnected, true)

        // Advance past the 60s rolling strike window: older strikes expire so 1 more forged event does not ban.
        context.clock.now = context.clock.now.addingTimeInterval(
            TransportConfig.nostrInvalidSignatureStrikeWindowSeconds + 1
        )
        try badConn1.emitEventMessage(
            subscriptionID: "strike-sub",
            event: invalidSignatureCopy(of: try makeSignedEvent(content: "forged-new-window-0"))
        )
        let postWindowValid = try makeSignedEvent(content: "valid-after-window")
        try badConn1.emitEventMessage(subscriptionID: "strike-sub", event: postWindowValid)

        let windowReset = await waitUntil {
            receivedIDs == [preThresholdValid.id, postWindowValid.id] &&
            context.manager.debugInvalidSignatureStrikeCount(for: badRelay) == 1
        }
        XCTAssertTrue(windowReset)
        XCTAssertEqual(context.manager.relays.first(where: { $0.url == badRelay })?.isConnected, true)

        // 7 more forged events within the window hit strike #8 -> quarantine + 60s cooldown (ban #1).
        for i in 1..<TransportConfig.nostrInvalidSignatureStrikeThreshold {
            let forged = invalidSignatureCopy(of: try makeSignedEvent(content: "forged-ban1-\(i)"))
            try badConn1.emitEventMessage(subscriptionID: "strike-sub", event: forged)
        }

        let firstBan = await waitUntil {
            context.manager.relays.first(where: { $0.url == badRelay })?.isConnected == false &&
            badConn1.cancelCallCount >= 1 &&
            context.scheduler.scheduled.last?.delay == 60.0
        }
        XCTAssertTrue(firstBan)
        XCTAssertEqual(
            context.manager.relays.first(where: { $0.url == badRelay })?.nextReconnectTime,
            context.clock.now.addingTimeInterval(60.0)
        )

        // Cooldown blocks premature reconnect attempts, including network recovery kicks.
        let badRequestsAtBan1 = context.sessionFactory.connectionsByURL[badRelay]?.count ?? 0
        context.manager.ensureConnections(to: [badRelay])
        context.manager.resetForNetworkRecovery()
        context.manager.recoverFailedRelays()
        XCTAssertEqual(context.sessionFactory.connectionsByURL[badRelay]?.count, badRequestsAtBan1)

        // Healthy sibling relay remains connected and delivers valid events undisturbed.
        let siblingEvent = try makeSignedEvent(content: "healthy-sibling")
        try goodConn.emitEventMessage(subscriptionID: "strike-sub", event: siblingEvent)
        let siblingDelivered = await waitUntil {
            receivedIDs.contains(siblingEvent.id)
        }
        XCTAssertTrue(siblingDelivered)
        XCTAssertEqual(context.manager.relays.first(where: { $0.url == goodRelay })?.isConnected, true)

        // Escalating cooldown ladder: 60s -> 120s -> 300s -> 300s (capped).
        let expectedEscalations: [TimeInterval] = [120.0, 300.0, 300.0]
        var priorCooldown: TimeInterval = 60.0
        for (step, expectedCooldown) in expectedEscalations.enumerated() {
            context.clock.now = context.clock.now.addingTimeInterval(priorCooldown)
            let connCountBefore = context.sessionFactory.connectionsByURL[badRelay]?.count ?? 0
            context.scheduler.runFirst(matchingDelay: priorCooldown)

            let reconnected = await waitUntil {
                (context.sessionFactory.connectionsByURL[badRelay]?.count ?? 0) == connCountBefore + 1 &&
                context.manager.relays.first(where: { $0.url == badRelay })?.isConnected == true
            }
            XCTAssertTrue(reconnected, "expected reconnect after \(priorCooldown)s cooldown")

            let badConn = try XCTUnwrap(context.sessionFactory.latestConnection(for: badRelay))
            for i in 0..<TransportConfig.nostrInvalidSignatureStrikeThreshold {
                let forged = invalidSignatureCopy(of: try makeSignedEvent(content: "forged-step-\(step)-\(i)"))
                try badConn.emitEventMessage(subscriptionID: "strike-sub", event: forged)
            }

            let banned = await waitUntil {
                context.manager.relays.first(where: { $0.url == badRelay })?.isConnected == false &&
                badConn.cancelCallCount >= 1 &&
                context.scheduler.scheduled.last?.delay == expectedCooldown
            }
            XCTAssertTrue(banned, "expected escalated cooldown \(expectedCooldown)s at step \(step)")
            priorCooldown = expectedCooldown
        }

        // Healthy connection interval resets escalation back to 60s.
        context.clock.now = context.clock.now.addingTimeInterval(priorCooldown)
        let connCountBeforeHealthy = context.sessionFactory.connectionsByURL[badRelay]?.count ?? 0
        context.scheduler.runFirst(matchingDelay: priorCooldown)
        let reconnectedHealthy = await waitUntil {
            (context.sessionFactory.connectionsByURL[badRelay]?.count ?? 0) == connCountBeforeHealthy + 1 &&
            context.manager.relays.first(where: { $0.url == badRelay })?.isConnected == true
        }
        XCTAssertTrue(reconnectedHealthy)

        context.clock.now = context.clock.now.addingTimeInterval(
            TransportConfig.nostrInvalidSignatureHealthyResetSeconds
        )
        let badConnHealthy = try XCTUnwrap(context.sessionFactory.latestConnection(for: badRelay))
        let healthyEvent = try makeSignedEvent(content: "healthy-after-cooldown")
        try badConnHealthy.emitEventMessage(subscriptionID: "strike-sub", event: healthyEvent)
        let healthyDelivered = await waitUntil { receivedIDs.contains(healthyEvent.id) }
        XCTAssertTrue(healthyDelivered)

        for i in 0..<TransportConfig.nostrInvalidSignatureStrikeThreshold {
            let forged = invalidSignatureCopy(of: try makeSignedEvent(content: "forged-after-reset-\(i)"))
            try badConnHealthy.emitEventMessage(subscriptionID: "strike-sub", event: forged)
        }
        let resetToInitialCooldown = await waitUntil {
            context.manager.relays.first(where: { $0.url == badRelay })?.isConnected == false &&
            context.scheduler.scheduled.last?.delay == 60.0
        }
        XCTAssertTrue(resetToInitialCooldown)

        // Clean disconnect resets active strike cooldown so reconnect works immediately.
        let connCountBeforeDisconnect = context.sessionFactory.connectionsByURL[badRelay]?.count ?? 0
        context.manager.disconnect()
        context.manager.ensureConnections(to: [badRelay])
        let reconnectedAfterDisconnect = await waitUntil {
            (context.sessionFactory.connectionsByURL[badRelay]?.count ?? 0) == connCountBeforeDisconnect + 1 &&
            context.manager.relays.first(where: { $0.url == badRelay })?.isConnected == true
        }
        XCTAssertTrue(reconnectedAfterDisconnect)
    }

    func test_receiveEvent_forgedSignatureStrikesResetOnPanicWipe() async throws {
        let badRelay = "wss://forged-panic.example"
        let context = makeContext(permission: .denied)
        context.manager.subscribe(filter: makeFilter(), id: "panic-strike-sub", relayUrls: [badRelay]) { _ in }

        let connected = await waitUntil {
            context.manager.relays.first(where: { $0.url == badRelay })?.isConnected == true
        }
        XCTAssertTrue(connected)

        let badConn = try XCTUnwrap(context.sessionFactory.latestConnection(for: badRelay))
        for i in 0..<TransportConfig.nostrInvalidSignatureStrikeThreshold {
            try badConn.emitEventMessage(
                subscriptionID: "panic-strike-sub",
                event: invalidSignatureCopy(of: try makeSignedEvent(content: "panic-forged-\(i)"))
            )
        }

        let banned = await waitUntil {
            context.manager.relays.first(where: { $0.url == badRelay })?.isConnected == false &&
            context.scheduler.scheduled.last?.delay == 60.0
        }
        XCTAssertTrue(banned)

        context.manager.resetForPanicWipe()
        XCTAssertEqual(context.manager.debugInvalidSignatureStrikeCount(for: badRelay), 0)

        let connCountBefore = context.sessionFactory.connectionsByURL[badRelay]?.count ?? 0
        context.manager.ensureConnections(to: [badRelay])
        let reconnected = await waitUntil {
            (context.sessionFactory.connectionsByURL[badRelay]?.count ?? 0) == connCountBefore + 1 &&
            context.manager.relays.first(where: { $0.url == badRelay })?.isConnected == true
        }
        XCTAssertTrue(reconnected)
    }

    func test_sendEvent_requeuesFailedAsyncWriteAndDeliversOnNextFlush() async throws {
        let relayURL = "wss://write-retry-flush.example"
        let context = makeContext(permission: .denied)
        context.manager.ensureConnections(to: [relayURL])

        let connected = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        let connection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relayURL))
        connection.setSendError(URLError(.networkConnectionLost))

        let event = try makeSignedEvent(content: "retry on next flush")
        context.manager.sendEvent(event, to: [relayURL])

        let requeued = await waitUntil {
            connection.sentStrings.count == 1 &&
            context.manager.debugInFlightFireAndForgetWriteCount == 0 &&
            context.manager.debugPendingMessageQueueCount == 1
        }
        XCTAssertTrue(requeued)
        XCTAssertEqual(context.manager.relays.first(where: { $0.url == relayURL })?.messagesSent, 0)

        connection.setSendError(nil)
        context.manager.debugFlushMessageQueue()

        let delivered = await waitUntil {
            connection.sentStrings.count == 2 &&
            context.manager.debugInFlightFireAndForgetWriteCount == 0 &&
            context.manager.debugPendingMessageQueueCount == 0 &&
            context.manager.relays.first(where: { $0.url == relayURL })?.messagesSent == 1
        }
        XCTAssertTrue(delivered)
    }

    func test_sendEvent_failedWriteRetriesBoundedByMaxRetryLimit() async throws {
        let relayURL = "wss://write-retry-bound.example"
        let context = makeContext(permission: .denied)
        context.manager.ensureConnections(to: [relayURL])

        let connected = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        let connection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relayURL))
        connection.setSendError(URLError(.networkConnectionLost))

        let event = try makeSignedEvent(content: "bounded retry event")
        context.manager.sendEvent(event, to: [relayURL])

        // Initial send attempt fails -> re-queued for retry #1.
        let initialFailed = await waitUntil {
            connection.sentStrings.count == 1 &&
            context.manager.debugInFlightFireAndForgetWriteCount == 0 &&
            context.manager.debugPendingMessageQueueCount == 1
        }
        XCTAssertTrue(initialFailed)

        for retryIndex in 1...TransportConfig.nostrPendingSendMaxRetries {
            context.manager.debugFlushMessageQueue()
            let expectedQueueCount = retryIndex < TransportConfig.nostrPendingSendMaxRetries ? 1 : 0
            let settled = await waitUntil {
                connection.sentStrings.count == retryIndex + 1 &&
                context.manager.debugInFlightFireAndForgetWriteCount == 0 &&
                context.manager.debugPendingMessageQueueCount == expectedQueueCount
            }
            XCTAssertTrue(settled, "unexpected state after retry #\(retryIndex)")
        }

        // Exhausted retries must not re-send on subsequent flushes.
        context.manager.debugFlushMessageQueue()
        await drainMainQueue()
        XCTAssertEqual(connection.sentStrings.count, TransportConfig.nostrPendingSendMaxRetries + 1)
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 0)
    }

    func test_sendEvent_alreadyOKdWriteIsNeverDuplicatedAndExpiredWriteIsDropped() async throws {
        let relayURL = "wss://write-ok-and-ttl.example"
        let context = makeContext(permission: .denied)
        context.manager.ensureConnections(to: [relayURL])

        let connected = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        let connection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relayURL))
        connection.deferSendCompletions = true

        // 1. Relay emits OK=true before the async socket write error arrives -> never re-queued.
        let okEvent = try makeSignedEvent(content: "already accepted")
        context.manager.sendEvent(okEvent, to: [relayURL])
        let inFlight1 = await waitUntil {
            connection.sentStrings.count == 1 &&
            context.manager.debugInFlightFireAndForgetWriteCount == 1
        }
        XCTAssertTrue(inFlight1)

        try connection.emitOK(eventID: okEvent.id, success: true, reason: "accepted")
        let clearedByOK = await waitUntil {
            context.manager.debugInFlightFireAndForgetWriteCount == 0
        }
        XCTAssertTrue(clearedByOK)

        connection.flushDeferredSendCompletions(errorOverride: URLError(.networkConnectionLost))
        await drainMainQueue()
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 0)
        context.manager.debugFlushMessageQueue()
        await drainMainQueue()
        XCTAssertEqual(connection.sentStrings.count, 1)

        // 2. Write that fails after TTL expires is dropped instead of re-queued.
        let expiredEvent = try makeSignedEvent(content: "expired before retry")
        context.manager.sendEvent(expiredEvent, to: [relayURL])
        let inFlight2 = await waitUntil {
            connection.sentStrings.count == 2 &&
            context.manager.debugInFlightFireAndForgetWriteCount == 1
        }
        XCTAssertTrue(inFlight2)

        context.clock.now = context.clock.now.addingTimeInterval(TransportConfig.nostrPendingSendTTLSeconds + 1)
        connection.flushDeferredSendCompletions(errorOverride: URLError(.networkConnectionLost))
        let expiredSettled = await waitUntil {
            context.manager.debugInFlightFireAndForgetWriteCount == 0
        }
        XCTAssertTrue(expiredSettled)
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 0)
    }

    func test_sendEvent_inFlightWriteRescuedOnSocketDisconnectAndDeliveredOnReconnect() async throws {
        let relayURL = "wss://write-disconnect-rescue.example"
        let context = makeContext(permission: .denied)
        context.manager.ensureConnections(to: [relayURL])

        let connected = await waitUntil {
            context.manager.relays.first(where: { $0.url == relayURL })?.isConnected == true
        }
        XCTAssertTrue(connected)

        let firstConnection = try XCTUnwrap(context.sessionFactory.latestConnection(for: relayURL))
        firstConnection.deferSendCompletions = true

        let event = try makeSignedEvent(content: "rescued across drop")
        context.manager.sendEvent(event, to: [relayURL])
        let inFlight = await waitUntil {
            firstConnection.sentStrings.count == 1 &&
            context.manager.debugInFlightFireAndForgetWriteCount == 1 &&
            context.manager.debugPendingMessageQueueCount == 0
        }
        XCTAssertTrue(inFlight)

        // Socket drops before async send completion returns -> write rescued onto messageQueue.
        firstConnection.fail(error: URLError(.networkConnectionLost))
        let rescued = await waitUntil {
            context.manager.debugInFlightFireAndForgetWriteCount == 0 &&
            context.manager.debugPendingMessageQueueCount == 1 &&
            !context.scheduler.scheduled.isEmpty
        }
        XCTAssertTrue(rescued)

        context.scheduler.runNext()
        let redelivered = await waitUntil {
            guard let secondConnection = context.sessionFactory.latestConnection(for: relayURL),
                  secondConnection !== firstConnection else {
                return false
            }
            return secondConnection.sentStrings.contains { $0.contains(event.id) } &&
                context.manager.debugPendingMessageQueueCount == 0 &&
                context.manager.debugInFlightFireAndForgetWriteCount == 0
        }
        XCTAssertTrue(redelivered)

        // Late error from the closed socket must not re-queue the already redelivered event.
        firstConnection.flushDeferredSendCompletions(errorOverride: URLError(.networkConnectionLost))
        await drainMainQueue()
        XCTAssertEqual(context.manager.debugPendingMessageQueueCount, 0)
    }

    func test_unsubscribe_invokesPendingEOSECallbackForActiveAndTorParkedSubscriptionsWithoutDoubleFire() async throws {
        // 1. Active EOSE tracker on a live relay.
        let liveRelay = "wss://unsubscribe-eose-active.example"
        let liveContext = makeContext(permission: .denied)
        var activeEOSECount = 0

        liveContext.manager.subscribe(
            filter: makeFilter(),
            id: "active-eose-sub",
            relayUrls: [liveRelay],
            handler: { _ in },
            onEOSE: {
                activeEOSECount += 1
                // Re-entrant unsubscribe must be a safe no-op without double-firing.
                liveContext.manager.unsubscribe(id: "active-eose-sub")
            }
        )

        let subscribed = await waitUntil {
            liveContext.sessionFactory.latestConnection(for: liveRelay)?.sentStrings.count == 1
        }
        XCTAssertTrue(subscribed)
        XCTAssertEqual(activeEOSECount, 0)

        liveContext.manager.unsubscribe(id: "active-eose-sub")
        XCTAssertEqual(activeEOSECount, 1)

        // Late EOSE frame and scheduled fallback timer must not double-fire.
        try liveContext.sessionFactory.latestConnection(for: liveRelay)?.emitEOSE(subscriptionID: "active-eose-sub")
        liveContext.scheduler.runFirst(matchingDelay: TransportConfig.nostrSubscriptionEOSEFallbackSeconds)
        await drainMainQueue()
        XCTAssertEqual(activeEOSECount, 1)

        // 2. Tor-parked pending EOSE callback before Tor becomes ready.
        let torRelay = "wss://unsubscribe-eose-tor.example"
        let torContext = makeContext(permission: .denied, userTorEnabled: true, torEnforced: true, torIsReady: false)
        var parkedEOSECount = 0

        torContext.manager.subscribe(
            filter: makeFilter(),
            id: "parked-eose-sub",
            relayUrls: [torRelay],
            handler: { _ in },
            onEOSE: { parkedEOSECount += 1 }
        )
        XCTAssertEqual(torContext.manager.debugPendingEOSECallbackCount, 1)
        XCTAssertEqual(parkedEOSECount, 0)

        torContext.manager.unsubscribe(id: "parked-eose-sub")
        XCTAssertEqual(parkedEOSECount, 1)
        XCTAssertEqual(torContext.manager.debugPendingEOSECallbackCount, 0)

        // Running the parked fallback timer and resolving Tor must not double-fire.
        torContext.scheduler.runNext()
        torContext.torWaiter.resolve(true)
        await drainMainQueue()
        XCTAssertEqual(parkedEOSECount, 1)
    }

    private func makeContext(
        permission: LocationChannelManager.PermissionState,
        favorites: Set<Data> = [],
        activationAllowed: Bool = true,
        userTorEnabled: Bool = false,
        torEnforced: Bool = false,
        torIsReady: Bool = true,
        torIsForeground: Bool = true,
        notificationCenter: NotificationCenter = NotificationCenter(),
        customRelays: MutableRelayList = MutableRelayList(urls: []),
        hasFollowedAuthorsSubject: CurrentValueSubject<Bool, Never>? = nil,
        jitterUnit: @escaping () -> Double = { 0.5 }, // 0.5 -> jitter factor 1.0 (no jitter)
        rotateSessionForContext: ((TorURLSession.IsolationContext) -> Void)? = nil,
        ensureTorRunning: (() -> Void)? = nil,
        restartTorForStalledCircuits: (() -> Void)? = nil
    ) -> RelayManagerTestContext {
        let permissionSubject = CurrentValueSubject<LocationChannelManager.PermissionState, Never>(permission)
        let favoritesSubject = CurrentValueSubject<Set<Data>, Never>(favorites)
        let sessionFactory = MockRelaySessionFactory()
        let scheduler = MockRelayScheduler()
        let clock = MutableClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let torWaiter = MockTorWaiter(isReady: torIsReady)
        let torForeground = MutableBool(value: torIsForeground)
        let activationFlag = MutableBool(value: activationAllowed)
        let manager = NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: { activationFlag.value },
                userTorEnabled: { userTorEnabled },
                hasMutualFavorites: { !favoritesSubject.value.isEmpty },
                hasLocationPermission: { permissionSubject.value == .authorized },
                mutualFavoritesPublisher: favoritesSubject.eraseToAnyPublisher(),
                locationPermissionPublisher: permissionSubject.eraseToAnyPublisher(),
                torEnforced: { torEnforced },
                torIsReady: { torWaiter.isReady },
                torIsForeground: { torForeground.value },
                awaitTorReady: torWaiter.await(completion:),
                makeSession: { sessionFactory },
                scheduleAfter: { delay, action in
                    scheduler.schedule(delay: delay, action: action)
                },
                now: { clock.now },
                jitterUnit: jitterUnit,
                notificationCenter: notificationCenter,
                customRelays: { customRelays.urls },
                hasFollowedAuthors: { hasFollowedAuthorsSubject?.value ?? false },
                hasFollowedAuthorsPublisher: hasFollowedAuthorsSubject?.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher(),
                rotateSessionForContext: rotateSessionForContext,
                ensureTorRunning: ensureTorRunning,
                restartTorForStalledCircuits: restartTorForStalledCircuits
            )
        )
        return RelayManagerTestContext(
            manager: manager,
            permissionSubject: permissionSubject,
            sessionFactory: sessionFactory,
            scheduler: scheduler,
            clock: clock,
            activationAllowed: activationFlag,
            torWaiter: torWaiter,
            torForeground: torForeground
        )
    }

    private func makeFilter() -> NostrFilter {
        var filter = NostrFilter()
        filter.kinds = [NostrProtocol.EventKind.textNote.rawValue]
        filter.limit = 10
        return filter
    }

    private func makeSignedEvent(content: String) throws -> NostrEvent {
        let identity = try NostrIdentity.generate()
        let event = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(),
            kind: .textNote,
            tags: [],
            content: content
        )
        return try event.sign(with: identity.schnorrSigningKey())
    }

    private func invalidSignatureCopy(of event: NostrEvent) -> NostrEvent {
        var invalid = event
        invalid.sig = String(repeating: "0", count: 128)
        return invalid
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    private func waitUntil(
        timeout: TimeInterval = TestConstants.settleTimeout,
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    // MARK: - Relay authentication (NIP-42)
    // Ports of the Android NostrRelayAuthenticationRobolectricTest,
    // NostrRelayAuthenticatedReplayRobolectricTest, and
    // NostrRelayAuthenticationLifecycleRobolectricTest suites
    // (bitchat-android #987), plus iOS confirmed-send and location-revocation
    // regressions.

    func test_relayAuth_channelDmSubscriptionProvesItsChannelKeyIndependentlyOfTheAccountKey() async throws {
        let fixture = try await AuthRelayFixture.make()
        let channelIdentity = try fixtureIdentity(suffix: "2")
        let original = try await fixture.subscribe(
            id: "channel-dm",
            authenticationIdentity: { channelIdentity },
            filter: NostrFilter.giftWrapsFor(pubkey: channelIdentity.publicKeyHex)
        )
        try fixture.send("AUTH", "channel-challenge")
        try fixture.send("CLOSED", "channel-dm", "auth-required: authenticate")

        let proof = try await fixture.nextProof(challenge: "channel-challenge", expectedIdentity: channelIdentity)
        XCTAssertNotEqual(fixture.identity.publicKeyHex, proof.pubkey)
        try fixture.send("OK", proof.id, true, "")
        let retried = try await fixture.nextMessage()
        XCTAssertTrue(AuthRelayFixture.framesMatch(original, retried))
    }

    func test_relayAuth_channelGiftWrapAuthenticatesWithItsChannelKeyRatherThanTheOuterOrAccountKey() async throws {
        let fixture = try await AuthRelayFixture.make()
        try await fixture.subscribeAccount(id: "ready")
        let channelIdentity = try fixtureIdentity(suffix: "2")
        let recipient = try fixtureIdentity(suffix: "3")
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: "synthetic-channel-dm",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: channelIdentity
        )
        fixture.publish(giftWrap, authenticationIdentity: { channelIdentity })
        let original = try await fixture.nextMessage()
        XCTAssertEqual(original[0] as? String, "EVENT")
        try fixture.send("AUTH", "channel-write-challenge")
        try fixture.send("OK", giftWrap.id, false, "auth-required: authenticate")

        let proof = try await fixture.nextProof(challenge: "channel-write-challenge", expectedIdentity: channelIdentity)
        XCTAssertNotEqual(giftWrap.pubkey, proof.pubkey)
        XCTAssertNotEqual(fixture.identity.publicKeyHex, proof.pubkey)
        try fixture.send("OK", proof.id, true, "")
        let replay = try await fixture.nextMessage()
        XCTAssertTrue(AuthRelayFixture.framesMatch(original, replay))
    }

    func test_relayAuth_twoChannelKeysOnOneRelayReceiveIndependentProofsAndSubscriptionRetries() async throws {
        let fixture = try await AuthRelayFixture.make()
        let firstIdentity = try fixtureIdentity(suffix: "2")
        let secondIdentity = try fixtureIdentity(suffix: "3")
        let firstRequest = try await fixture.subscribe(id: "first-channel", authenticationIdentity: { firstIdentity })
        let secondRequest = try await fixture.subscribe(id: "second-channel", authenticationIdentity: { secondIdentity })
        try fixture.send("AUTH", "shared-challenge")
        try fixture.send("CLOSED", "first-channel", "auth-required: authenticate")
        let firstProof = try await fixture.nextProof(challenge: "shared-challenge", expectedIdentity: firstIdentity)
        try fixture.send("CLOSED", "second-channel", "auth-required: authenticate")
        let secondProof = try await fixture.nextProof(challenge: "shared-challenge", expectedIdentity: secondIdentity)

        try fixture.send("OK", firstProof.id, true, "")
        let firstRetried = try await fixture.nextMessage()
        XCTAssertTrue(AuthRelayFixture.framesMatch(firstRequest, firstRetried))
        try fixture.send("OK", secondProof.id, true, "")
        let secondRetried = try await fixture.nextMessage()
        XCTAssertTrue(AuthRelayFixture.framesMatch(secondRequest, secondRetried))
    }

    func test_relayAuth_unavailableChannelSignerNeverFallsBackToTheAccountIdentity() async throws {
        let fixture = try await AuthRelayFixture.make()
        _ = try await fixture.subscribe(id: "unavailable-channel", authenticationIdentity: { nil })
        let allowed = try await fixture.subscribeAccount(id: "available-channel")
        try fixture.send("AUTH", "missing-key-challenge")
        try fixture.send("CLOSED", "unavailable-channel", "auth-required: authenticate")
        try fixture.send("CLOSED", "available-channel", "auth-required: authenticate")
        let proof = try await fixture.nextProof(challenge: "missing-key-challenge")
        try fixture.send("OK", proof.id, true, "")
        let retried = try await fixture.nextMessage()
        XCTAssertTrue(AuthRelayFixture.framesMatch(allowed, retried))
    }

    func test_relayAuth_omittedSignerNeverAuthenticatesAnonymousSubscription() async throws {
        let fixture = try await AuthRelayFixture.make()
        _ = try await fixture.subscribe(id: "anonymous-observer", authenticationIdentity: nil)
        let allowed = try await fixture.subscribeAccount(id: "authenticated-sub")
        try fixture.send("AUTH", "observer-challenge")
        try fixture.send("CLOSED", "anonymous-observer", "auth-required: authenticate")
        try fixture.send("CLOSED", "authenticated-sub", "auth-required: authenticate")

        let proof = try await fixture.nextProof(challenge: "observer-challenge")
        try fixture.send("OK", proof.id, true, "")
        let retried = try await fixture.nextMessage()
        XCTAssertTrue(AuthRelayFixture.framesMatch(allowed, retried))
        XCTAssertTrue(fixture.allConsumed)
    }

    func test_relayAuth_authRequiredSubscriptionAuthenticatesWithAccountKeyAndRestoresOriginalRequest() async throws {
        let fixture = try await AuthRelayFixture.make()
        let original = try await fixture.subscribeAccount(id: "synthetic-sub")
        try fixture.send("AUTH", "synthetic-challenge")
        try fixture.send("CLOSED", "synthetic-sub", "auth-required: authenticate")

        let proof = try await fixture.nextProof(challenge: "synthetic-challenge")
        try fixture.send("OK", proof.id, true, "")

        let retried = try await fixture.nextMessage()
        XCTAssertTrue(AuthRelayFixture.framesMatch(original, retried))
    }

    func test_relayAuth_malformedAuthenticationFramesCannotBeCoercedIntoSuccessfulResponses() async throws {
        let fixture = try await AuthRelayFixture.make()
        try await fixture.subscribeAccount(id: "malformed-sub")
        for wire in [
            "[\"AUTH\",42]",
            "[\"AUTH\",null]",
            "[\"AUTH\"]",
            "[\"CLOSED\",\"malformed-sub\",true]",
            "[\"OK\",\"proof\",\"true\",\"\"]",
            "[\"OK\",\"proof\",1,\"\"]"
        ] {
            try fixture.emitRaw(wire)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try fixture.emitAuth(challenge: "challenge")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(fixture.allConsumed)
    }

    func test_relayAuth_authRequiredWriteReplaysTheSameSignedEventAfterProofAcceptance() async throws {
        let fixture = try await AuthRelayFixture.make()
        try await fixture.subscribeAccount(id: "ready")
        // Gift wraps can have a different outer author; AUTH must still prove
        // the explicit originating account key.
        let event = try fixture.event(content: "synthetic-message", signer: try fixtureIdentity(suffix: "2"))
        fixture.publishAccount(event)
        let original = try await fixture.nextMessage()
        XCTAssertEqual(original[0] as? String, "EVENT")
        try fixture.send("OK", event.id, false, "auth-required: authenticate")
        try fixture.send("AUTH", "synthetic-write-challenge")

        let proof = try await fixture.nextProof(challenge: "synthetic-write-challenge")
        XCTAssertNotEqual(event.pubkey, proof.pubkey)
        try fixture.send("OK", proof.id, true, "")

        let replay = try await fixture.nextMessage()
        XCTAssertTrue(AuthRelayFixture.framesMatch(original, replay))
        try fixture.send("OK", event.id, true, "")
    }

    func test_relayAuth_unacknowledgedWritesSurviveReconnectAndAuthenticateAgainstAFreshChallenge() async throws {
        let fixture = try await AuthRelayFixture.make()
        try await fixture.subscribeAccount(id: "ready")
        let event = try fixture.event(content: "synthetic-message")
        fixture.publishAccount(event)
        XCTAssertEqual(try await fixture.nextMessage()[0] as? String, "EVENT")
        try fixture.send("AUTH", "first-challenge")
        try fixture.send("OK", event.id, false, "auth-required: authenticate")
        let oldProof = try await fixture.nextProof(challenge: "first-challenge")

        try await fixture.reconnect()
        var restoredTypes = Set<String>()
        restoredTypes.insert(try await fixture.nextMessage()[0] as? String ?? "")
        restoredTypes.insert(try await fixture.nextMessage()[0] as? String ?? "")
        XCTAssertEqual(restoredTypes, ["REQ", "EVENT"])
        try fixture.send("AUTH", "fresh-challenge")
        try fixture.send("OK", event.id, false, "auth-required: authenticate")
        let newProof = try await fixture.nextProof(challenge: "fresh-challenge")
        XCTAssertNotEqual(oldProof.id, newProof.id)
        try fixture.send("OK", newProof.id, true, "")
        let replay = try await fixture.nextMessage()
        XCTAssertEqual(replay[0] as? String, "EVENT")
        let replayJSON = try frameJSONObject(replay[1])
        XCTAssertEqual(replayJSON["id"] as? String, event.id)
    }

    func test_relayAuth_unsubscribedAndRevokedRequestsAreAbsentFromAuthenticationReplay() async throws {
        let fixture = try await AuthRelayFixture.make()
        _ = try await fixture.subscribeAccount(id: "removed")
        try fixture.send("AUTH", "privacy-challenge")
        try fixture.send("CLOSED", "removed", "auth-required: authenticate")
        let proof = try await fixture.nextProof(challenge: "privacy-challenge")

        fixture.manager.unsubscribe(id: "removed")
        let closed = try await fixture.nextMessage()
        XCTAssertEqual(closed[0] as? String, "CLOSE")
        let manual = try fixture.event(content: "synthetic-manual")
        fixture.publishAccount(manual)
        let published = try await fixture.nextMessage()
        XCTAssertEqual(published[0] as? String, "EVENT")
        try fixture.send("OK", manual.id, false, "auth-required: authenticate")
        try fixture.send("OK", proof.id, true, "")

        let replay = try await fixture.nextMessage()
        XCTAssertEqual(replay[0] as? String, "EVENT")
        let replayJSON = try frameJSONObject(replay[1])
        XCTAssertEqual(replayJSON["id"] as? String, manual.id)
        XCTAssertTrue(fixture.allConsumed)
    }

    func test_relayAuth_locationPermissionRevocationPurgesLocationScopedPendingAuthDeliveries() async throws {
        let fixture = try await AuthRelayFixture.make(permission: .authorized)
        let liveEvent = try fixture.event(content: "synthetic-live")
        fixture.manager.sendEvent(
            liveEvent,
            to: [fixture.relayURL],
            requiresLocationAuthorization: true,
            authenticationIdentity: { fixture.identity }
        )
        XCTAssertEqual(try await fixture.nextMessage()[0] as? String, "EVENT")
        try fixture.send("AUTH", "location-challenge")
        try fixture.send("OK", liveEvent.id, false, "auth-required: authenticate")
        let proof = try await fixture.nextProof(challenge: "location-challenge")

        // Revoke location authorization before AUTH OK arrives.
        fixture.permissionSubject.send(.denied)
        let revoked = await waitUntil { !fixture.manager.hasLocationPermission }
        XCTAssertTrue(revoked)

        // Publish a permitted non-location event to provide a deterministic
        // positive completion signal after AUTH OK.
        let manual = try fixture.event(content: "synthetic-manual")
        fixture.publishAccount(manual)
        XCTAssertEqual(try await fixture.nextMessage()[0] as? String, "EVENT")
        try fixture.send("OK", manual.id, false, "auth-required: authenticate")
        try fixture.send("OK", proof.id, true, "")

        let replay = try await fixture.nextMessage()
        XCTAssertEqual(replay[0] as? String, "EVENT")
        let replayJSON = try frameJSONObject(replay[1])
        XCTAssertEqual(replayJSON["id"] as? String, manual.id)
        XCTAssertTrue(fixture.allConsumed)
    }

    func test_relayAuth_ordinaryPublicationContinuesWithoutProvingIdentityToAnOptionalAuthRelay() async throws {
        let fixture = try await AuthRelayFixture.make()
        try await fixture.subscribeAccount(id: "ready")
        try fixture.send("AUTH", "optional-challenge")
        let event = try fixture.event(content: "synthetic-message")
        fixture.publishAccount(event)
        let publication = try await fixture.nextMessage()
        XCTAssertEqual(publication[0] as? String, "EVENT")
        let publishedJSON = try frameJSONObject(publication[1])
        XCTAssertEqual(publishedJSON["id"] as? String, event.id)
        try fixture.send("OK", event.id, true, "")
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(fixture.allConsumed)
    }

    func test_relayAuth_confirmedSendAuthenticatesWithOriginatingSignerAndReportsOK() async throws {
        let fixture = try await AuthRelayFixture.make()
        let channelIdentity = try fixtureIdentity(suffix: "2")
        let authenticatedEvent = try fixture.event(content: "confirmed-auth", signer: try fixtureIdentity(suffix: "3"))
        var authenticatedResult: Bool?
        fixture.manager.sendEventImmediately(
            authenticatedEvent,
            to: [fixture.relayURL],
            authenticationIdentity: { channelIdentity },
            completion: { accepted in
                authenticatedResult = accepted
            }
        )
        let initial = try await fixture.nextMessage()
        XCTAssertEqual(initial[0] as? String, "EVENT")
        try fixture.send("AUTH", "confirmed-challenge")
        try fixture.send("OK", authenticatedEvent.id, false, "auth-required: authenticate")

        let proof = try await fixture.nextProof(challenge: "confirmed-challenge", expectedIdentity: channelIdentity)
        XCTAssertNil(authenticatedResult)
        try fixture.send("OK", proof.id, true, "")

        let retried = try await fixture.nextMessage()
        XCTAssertTrue(AuthRelayFixture.framesMatch(initial, retried))
        try fixture.send("OK", authenticatedEvent.id, true, "")
        let accepted = await waitUntil { authenticatedResult == true }
        XCTAssertTrue(accepted)

        // An unauthenticated confirmed send (e.g. throwaway courier drop) must
        // fail closed immediately on auth-required without sending any proof.
        let courierEvent = try fixture.event(content: "courier-drop", signer: try fixtureIdentity(suffix: "4"))
        var courierResult: Bool?
        fixture.manager.sendEventImmediately(
            courierEvent,
            to: [fixture.relayURL],
            authenticationIdentity: nil,
            completion: { accepted in
                courierResult = accepted
            }
        )
        XCTAssertEqual(try await fixture.nextMessage()[0] as? String, "EVENT")
        try fixture.send("OK", courierEvent.id, false, "auth-required: authenticate")
        let rejected = await waitUntil { courierResult == false }
        XCTAssertTrue(rejected)
        XCTAssertTrue(fixture.allConsumed)
    }

    // MARK: - Authenticated replay revalidation & lifecycle regressions

    func test_relayAuth_resetDuringAuthenticatedReplayDiscardsRemainingSnapshotDeliveries() async throws {
        let fixture = try await AuthRelayFixture.make()
        let first = try fixture.event(content: "synthetic-first")
        let removed = try fixture.event(content: "synthetic-removed")
        fixture.publishAccount(first)
        fixture.publishAccount(removed)
        let proofID = try await fixture.requireAuthentication(first, removed)

        // The first replay triggers a panic wipe while the retry loop already
        // holds both deliveries.
        fixture.onPublication = { _ in
            fixture.manager.resetForPanicWipe()
        }
        try fixture.emitOK(eventID: proofID, success: true, reason: "")

        let replayedFirst = await waitUntil {
            fixture.manager.debugAuthenticationSessionCount == 0 &&
            (try? fixture.sentEventIDs()) == [first.id]
        }
        XCTAssertTrue(replayedFirst)
        await drainMainQueue()
        XCTAssertEqual(try fixture.sentEventIDs(), [first.id])
    }

    func test_relayAuth_revokedSignerCannotReplayAPublicationAfterItsEarlierProofIsAccepted() async throws {
        try await replaySignerChangePreventsReplay(replacement: nil)
    }

    func test_relayAuth_replacementSignerCannotReplayAPublicationUnderPreviousIdentityProof() async throws {
        try await replaySignerChangePreventsReplay(replacement: try fixtureIdentity(suffix: "2"))
    }

    func test_relayAuth_resetDuringSignerResolutionPreventsClearedPublicationFromBeingReplayed() async throws {
        let fixture = try await AuthRelayFixture.make()
        let removed = try fixture.event(content: "synthetic-removed")
        var resetOnResolution = false
        var didResetInSigner = false
        fixture.publish(removed, authenticationIdentity: {
            if resetOnResolution {
                didResetInSigner = true
                fixture.manager.resetForPanicWipe()
            }
            return fixture.identity
        })
        let proofID = try await fixture.requireAuthentication(removed)

        resetOnResolution = true
        try fixture.emitOK(eventID: proofID, success: true, reason: "")

        let ranReset = await waitUntil { didResetInSigner }
        XCTAssertTrue(ranReset)
        await drainMainQueue()
        XCTAssertTrue(try fixture.sentEventIDs().isEmpty)
    }

    func test_relayAuth_unsubscribeDuringSignerResolutionPreventsStaleSubscriptionReplay() async throws {
        let fixture = try await AuthRelayFixture.make()
        var unsubscribeOnResolution = false
        var didUnsubscribe = false
        _ = try await fixture.subscribe(
            id: "synthetic-removed",
            authenticationIdentity: {
                if unsubscribeOnResolution {
                    didUnsubscribe = true
                    fixture.manager.unsubscribe(id: "synthetic-removed")
                }
                return fixture.identity
            }
        )
        try fixture.send("AUTH", "synthetic-challenge")
        try fixture.send("CLOSED", "synthetic-removed", "auth-required: authenticate")
        let proof = try await fixture.nextProof(challenge: "synthetic-challenge")

        unsubscribeOnResolution = true
        try fixture.send("OK", proof.id, true, "")

        let unsubscribed = await waitUntil { didUnsubscribe }
        XCTAssertTrue(unsubscribed)
        let closeFrame = try await fixture.nextMessage()
        XCTAssertEqual(closeFrame[0] as? String, "CLOSE")
        await drainMainQueue()
        XCTAssertTrue(fixture.allConsumed)
    }

    func test_relayAuth_resetDuringSignerResolutionPreventsStaleSubscriptionReplay() async throws {
        try await assertSubscriptionChangePreventsReplay { manager in
            manager.resetForPanicWipe()
        }
    }

    func test_relayAuth_replacementDuringSignerResolutionDoesNotReplayOldSubscriptionFilter() async throws {
        try await assertSubscriptionChangePreventsReplay { manager in
            var replacementFilter = NostrFilter()
            replacementFilter.kinds = [NostrProtocol.EventKind.giftWrap.rawValue]
            manager.subscribe(
                filter: replacementFilter,
                id: "synthetic-changing",
                relayUrls: ["wss://relay-auth-fixture.example"],
                handler: { _ in },
                authenticationIdentity: { nil }
            )
        }
    }

    func test_relayAuth_droppedRelaySessionsDoNotAccumulateAfterRepeatedRelease() async throws {
        let fixture = try await AuthRelayFixture.make()
        let poolKey = RelayPoolKey(url: fixture.relayURL, context: .nostrDM)
        for iteration in 0..<3 {
            let connection = try XCTUnwrap(fixture.sessionFactory.latestConnection(for: fixture.relayURL))
            XCTAssertEqual(fixture.manager.debugAuthenticationSessionCount, 1)
            fixture.manager.dropRelayPools([poolKey])
            XCTAssertEqual(
                fixture.manager.debugAuthenticationSessionCount,
                0,
                "Release must discard authentication before close callbacks arrive"
            )
            connection.fail(error: URLError(.cancelled))
            await drainMainQueue()
            XCTAssertEqual(fixture.manager.debugAuthenticationSessionCount, 0)
            if iteration < 2 {
                fixture.manager.ensureConnections(to: [fixture.relayURL])
                let reconnected = await waitUntil {
                    fixture.sessionFactory.latestConnection(for: fixture.relayURL) !== connection &&
                    fixture.manager.relays.first(where: { $0.url == fixture.relayURL })?.isConnected == true
                }
                XCTAssertTrue(reconnected)
            }
        }
        XCTAssertEqual(fixture.manager.debugAuthenticationSessionCount, 0)
    }

    private func assertSubscriptionChangePreventsReplay(
        change: @escaping @MainActor (NostrRelayManager) -> Void
    ) async throws {
        let fixture = try await AuthRelayFixture.make()
        var changeOnResolution = false
        var didChange = false
        _ = try await fixture.subscribe(
            id: "synthetic-changing",
            authenticationIdentity: {
                if changeOnResolution {
                    didChange = true
                    change(fixture.manager)
                }
                return fixture.identity
            }
        )
        try fixture.send("AUTH", "synthetic-challenge")
        try fixture.send("CLOSED", "synthetic-changing", "auth-required: authenticate")
        let proof = try await fixture.nextProof(challenge: "synthetic-challenge")
        fixture.resetSentBaseline()

        changeOnResolution = true
        try fixture.send("OK", proof.id, true, "")

        let changed = await waitUntil { didChange }
        XCTAssertTrue(changed)
        await drainMainQueue()
        let sentKinds = try fixture.sentREQKinds()
        XCTAssertFalse(
            sentKinds.contains(NostrProtocol.EventKind.textNote.rawValue),
            "The removed or replaced subscription filter must not be replayed"
        )
    }

    private func replaySignerChangePreventsReplay(replacement: NostrIdentity?) async throws {
        let fixture = try await AuthRelayFixture.make()
        let signer = MutableOptionalIdentity(fixture.identity)
        let first = try fixture.event(content: "synthetic-first")
        let revoked = try fixture.event(content: "synthetic-revoked")
        fixture.publishAccount(first)
        fixture.publish(revoked, authenticationIdentity: { signer.identity })
        let proofID = try await fixture.requireAuthentication(first, revoked)

        fixture.onPublication = { _ in
            signer.identity = replacement
        }
        try fixture.emitOK(eventID: proofID, success: true, reason: "")

        let replayedFirst = await waitUntil {
            (try? fixture.sentEventIDs()) == [first.id]
        }
        XCTAssertTrue(replayedFirst)
        await drainMainQueue()
        XCTAssertEqual(try fixture.sentEventIDs(), [first.id])
    }

    /// The "…01" account identity with a different last hex digit
    /// (Android: NostrIdentity.fromPrivateKey("0".repeat(63) + n)).
    private func fixtureIdentity(suffix: String) throws -> NostrIdentity {
        let keyData = Data(hexString: String(repeating: "0", count: 63) + suffix)
        guard let keyData else {
            throw AuthRelayFixtureError(message: "fixture key material")
        }
        return try NostrIdentity(privateKeyData: keyData)
    }

    private func frameJSONObject(_ value: Any) throws -> [String: Any] {
        guard let dict = value as? [String: Any] else {
            throw AuthRelayFixtureError(message: "expected a JSON object in the frame")
        }
        return dict
    }
}

@MainActor
private struct RelayManagerTestContext {
    let manager: NostrRelayManager
    let permissionSubject: CurrentValueSubject<LocationChannelManager.PermissionState, Never>
    let sessionFactory: MockRelaySessionFactory
    let scheduler: MockRelayScheduler
    let clock: MutableClock
    let activationAllowed: MutableBool
    let torWaiter: MockTorWaiter
    let torForeground: MutableBool
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Date
    var now: Date {
        get { lock.withLock { _now } }
        set { lock.withLock { _now = newValue } }
    }

    init(now: Date) {
        self._now = now
    }
}

/// Stand-in for the persisted hand-added relay list, so tests can change it
/// without writing to shared preferences.
private final class MutableRelayList: @unchecked Sendable {
    private let lock = NSLock()
    private var _urls: [String]
    var urls: [String] {
        get { lock.withLock { _urls } }
        set { lock.withLock { _urls = newValue } }
    }

    init(urls: [String]) {
        self._urls = urls
    }
}

/// Deterministic jitter source: returns the queued values in order, then a
/// neutral 0.5 (jitter factor 1.0) once exhausted.
private final class JitterSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double]

    init(_ values: [Double]) {
        self.values = values
    }

    func next() -> Double {
        lock.withLock {
            values.isEmpty ? 0.5 : values.removeFirst()
        }
    }
}

private final class MutableBool: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }

    init(value: Bool) {
        self._value = value
    }
}

private final class MockTorWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var completions: [@MainActor @Sendable (Bool) -> Void] = []
    private var _awaitCallCount = 0
    private var _isReady: Bool

    var awaitCallCount: Int {
        lock.withLock { _awaitCallCount }
    }

    var isReady: Bool {
        get { lock.withLock { _isReady } }
        set { lock.withLock { _isReady = newValue } }
    }

    init(isReady: Bool) {
        self._isReady = isReady
    }

    func await(completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        lock.withLock {
            _awaitCallCount += 1
            completions.append(completion)
        }
    }

    @MainActor
    func resolve(_ ready: Bool) {
        let pending: [@MainActor @Sendable (Bool) -> Void] = lock.withLock {
            _isReady = ready
            let copy = completions
            completions.removeAll()
            return copy
        }
        pending.forEach { $0(ready) }
    }
}

private final class MockRelayScheduler: @unchecked Sendable {
    struct ScheduledAction: Sendable {
        let delay: TimeInterval
        let action: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var _scheduled: [ScheduledAction] = []

    var scheduled: [ScheduledAction] {
        lock.withLock { _scheduled }
    }

    func schedule(delay: TimeInterval, action: @escaping @Sendable () -> Void) {
        lock.withLock {
            _scheduled.append(ScheduledAction(delay: delay, action: action))
        }
    }

    func runNext() {
        let next: ScheduledAction? = lock.withLock {
            guard !_scheduled.isEmpty else { return nil }
            return _scheduled.removeFirst()
        }
        next?.action()
    }

    func runFirst(matchingDelay delay: TimeInterval) {
        let next: ScheduledAction? = lock.withLock {
            guard let index = _scheduled.firstIndex(where: { $0.delay == delay }) else { return nil }
            return _scheduled.remove(at: index)
        }
        next?.action()
    }
}

private final class MockRelaySessionFactory: NostrRelaySessionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _requestedURLs: [String] = []
    private var _connectionsByURL: [String: [MockRelayConnection]] = [:]
    var pingErrorByURL: [String: Error?] = [:]
    var sendErrorByURL: [String: Error?] = [:]
    var deferPingCompletionsByURL: Set<String> = []
    var deferKeepalivePings = false
    var allowsDuplicatePongCallbacks = false

    var requestedURLs: [String] {
        lock.withLock { _requestedURLs }
    }

    var connectionsByURL: [String: [MockRelayConnection]] {
        lock.withLock { _connectionsByURL }
    }

    var allConnections: [MockRelayConnection] {
        lock.withLock { _connectionsByURL.values.flatMap { $0 } }
    }

    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        lock.withLock {
            _requestedURLs.append(url.absoluteString)
            let connection = MockRelayConnection(
                url: url.absoluteString,
                pingError: pingErrorByURL[url.absoluteString] ?? nil,
                sendError: sendErrorByURL[url.absoluteString] ?? nil
            )
            connection.deferPingCompletions = deferPingCompletionsByURL.contains(url.absoluteString)
            connection.deferAfterFirstPing = deferKeepalivePings
            connection.allowsDuplicatePongCallbacks = allowsDuplicatePongCallbacks
            _connectionsByURL[url.absoluteString, default: []].append(connection)
            return connection
        }
    }

    func latestConnection(for url: String) -> MockRelayConnection? {
        lock.withLock { _connectionsByURL[url]?.last }
    }
}

private final class MockRelayConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let pingError: Error?
    private var _sendError: Error?
    func setSendError(_ error: Error?) {
        lock.withLock { _sendError = error }
    }
    private var receiveHandler: (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)?
    private var _cancelCallCount = 0
    var cancelCallCount: Int { lock.withLock { _cancelCallCount } }
    private var _sentMessages: [URLSessionWebSocketTask.Message] = []
    var sentMessages: [URLSessionWebSocketTask.Message] { lock.withLock { _sentMessages } }

    var sentStrings: [String] {
        sentMessages.compactMap {
            switch $0 {
            case .string(let string): string
            case .data(let data): String(data: data, encoding: .utf8)
            @unknown default: nil
            }
        }
    }

    init(url _: String, pingError: Error? = nil, sendError: Error? = nil) {
        self.pingError = pingError
        self._sendError = sendError
    }

    func resume() {}

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.withLock { _cancelCallCount += 1 }
    }

    private var _deferSendCompletions = false
    var deferSendCompletions: Bool {
        get { lock.withLock { _deferSendCompletions } }
        set { lock.withLock { _deferSendCompletions = newValue } }
    }
    private var deferredSendCompletions: [@Sendable (Error?) -> Void] = []
    /// Fires synchronously on the main actor from `send` for every EVENT frame
    /// (Android fixture: afterNextPublication).
    private var _onPublication: (@MainActor @Sendable (MockRelayConnection) -> Void)?
    var onPublication: (@MainActor @Sendable (MockRelayConnection) -> Void)? {
        get { lock.withLock { _onPublication } }
        set { lock.withLock { _onPublication = newValue } }
    }

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        let (immediateCall, error, publicationHook): (Bool, Error?, (@MainActor @Sendable (MockRelayConnection) -> Void)?) = lock.withLock {
            _sentMessages.append(message)
            let hook: (@MainActor @Sendable (MockRelayConnection) -> Void)?
            if case .string(let text) = message,
               let data = text.data(using: .utf8),
               let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
               array.first as? String == "EVENT" {
                hook = _onPublication
            } else {
                hook = nil
            }
            if _deferSendCompletions {
                deferredSendCompletions.append(completionHandler)
                return (false, nil, hook)
            }
            return (true, _sendError, hook)
        }
        if let publicationHook, Thread.isMainThread {
            MainActor.assumeIsolated {
                publicationHook(self)
            }
        }
        if immediateCall {
            completionHandler(error)
        }
    }

    func flushDeferredSendCompletions(errorOverride: Error? = nil) {
        let (pending, error): ([@Sendable (Error?) -> Void], Error?) = lock.withLock {
            let copy = deferredSendCompletions
            deferredSendCompletions = []
            return (copy, errorOverride ?? _sendError)
        }
        pending.forEach { $0(error) }
    }

    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {
        let immediate: Result<URLSessionWebSocketTask.Message, Error>? = lock.withLock {
            if !pendingResults.isEmpty {
                return pendingResults.removeFirst()
            }
            receiveHandler = completionHandler
            return nil
        }
        if let immediate {
            completionHandler(immediate)
        }
    }

    private var _deferPingCompletions = false
    var deferPingCompletions: Bool {
        get { lock.withLock { _deferPingCompletions } }
        set { lock.withLock { _deferPingCompletions = newValue } }
    }
    private var _deferAfterFirstPing = false
    var deferAfterFirstPing: Bool {
        get { lock.withLock { _deferAfterFirstPing } }
        set { lock.withLock { _deferAfterFirstPing = newValue } }
    }
    private var _allowsDuplicatePongCallbacks = false
    var allowsDuplicatePongCallbacks: Bool {
        get { lock.withLock { _allowsDuplicatePongCallbacks } }
        set { lock.withLock { _allowsDuplicatePongCallbacks = newValue } }
    }
    private var _pingCount = 0
    private var _pendingPingHandlers: [@Sendable (Error?) -> Void] = []
    var pendingPingHandlers: [@Sendable (Error?) -> Void] {
        lock.withLock { _pendingPingHandlers }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        let wrappedHandler = lock.withLock { _allowsDuplicatePongCallbacks }
            ? pongReceiveHandler
            : URLSessionWebSocketTaskAdapter.makeOneShotPingHandler(pongReceiveHandler)
        let shouldCallImmediately = lock.withLock { () -> Bool in
            _pingCount += 1
            if _deferPingCompletions || (_deferAfterFirstPing && _pingCount > 1) {
                _pendingPingHandlers.append(wrappedHandler)
                return false
            }
            return true
        }
        if shouldCallImmediately {
            wrappedHandler(pingError)
        }
    }

    func popPendingPingHandler() -> (@Sendable (Error?) -> Void)? {
        lock.withLock {
            guard !_pendingPingHandlers.isEmpty else { return nil }
            return _pendingPingHandlers.removeFirst()
        }
    }

    func fail(error: Error) {
        let handler = lock.withLock { () -> (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)? in
            let current = receiveHandler
            receiveHandler = nil
            return current
        }
        handler?(.failure(error))
    }

    func emitEventMessage(subscriptionID: String, event: NostrEvent) throws {
        let eventData = try JSONEncoder().encode(event)
        let eventJSONObject = try JSONSerialization.jsonObject(with: eventData)
        let payload: [Any] = ["EVENT", subscriptionID, eventJSONObject]
        try emit(jsonObject: payload)
    }

    func emitEOSE(subscriptionID: String) throws {
        try emit(jsonObject: ["EOSE", subscriptionID])
    }

    func emitOK(eventID: String, success: Bool, reason: String) throws {
        try emit(jsonObject: ["OK", eventID, success, reason])
    }

    func emitAuth(challenge: String) throws {
        try emit(jsonObject: ["AUTH", challenge])
    }

    /// Emits an arbitrary JSON array frame (Android fixture: `receive`).
    func emitArray(_ values: [Any]) throws {
        try emit(jsonObject: values)
    }

    func emitNotice(message: String) throws {
        try emit(jsonObject: ["NOTICE", message])
    }

    func emitRawString(_ string: String) throws {
        deliver(.success(.string(string)))
    }

    private func emit(jsonObject: Any) throws {
        let data = try JSONSerialization.data(withJSONObject: jsonObject)
        deliver(.success(.data(data)))
    }

    // Frames emitted before the manager re-arms `receive` are queued so
    // back-to-back emissions model a socket with several buffered frames.
    private var pendingResults: [Result<URLSessionWebSocketTask.Message, Error>] = []

    private func deliver(_ result: Result<URLSessionWebSocketTask.Message, Error>) {
        let handler = lock.withLock { () -> (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)? in
            if let current = receiveHandler {
                receiveHandler = nil
                return current
            }
            pendingResults.append(result)
            return nil
        }
        handler?(result)
    }
}

private final class VerificationCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}

@MainActor
private final class MutableOptionalIdentity {
    var identity: NostrIdentity?

    init(_ identity: NostrIdentity?) {
        self.identity = identity
    }
}

private struct AuthRelayFixtureError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

/// Deterministic NIP-42 relay fixture built on the production
/// `NostrRelayManager` and `MockRelaySessionFactory`. Every emitted frame
/// flows through the real inbound pipeline.
@MainActor
private final class AuthRelayFixture {
    let relayURL = "wss://relay-auth-fixture.example"
    /// The account identity (Android: privkey "0".repeat(63) + "1").
    let identity: NostrIdentity
    let permissionSubject: CurrentValueSubject<LocationChannelManager.PermissionState, Never>
    let sessionFactory = MockRelaySessionFactory()
    let manager: NostrRelayManager
    /// Test hook (Android fixture: afterNextPublication). Fires synchronously
    /// from the mock socket's `send` for every EVENT frame.
    var onPublication: (@MainActor @Sendable (MockRelayConnection) -> Void)? {
        get { sessionFactory.latestConnection(for: relayURL)?.onPublication }
        set { sessionFactory.latestConnection(for: relayURL)?.onPublication = newValue }
    }
    private var consumedFrames = 0
    private var sentBaseline = 0

    static func make(permission: LocationChannelManager.PermissionState = .denied) async throws -> AuthRelayFixture {
        let fixture = try AuthRelayFixture(permission: permission)
        fixture.manager.ensureConnections(to: [fixture.relayURL])
        let connected = await fixture.waitUntil(timeout: 10) {
            fixture.sessionFactory.latestConnection(for: fixture.relayURL) != nil &&
            fixture.manager.relays.first(where: { $0.url == fixture.relayURL })?.isConnected == true
        }
        guard connected else {
            throw AuthRelayFixtureError(message: "fixture relay did not connect")
        }
        return fixture
    }

    private init(permission: LocationChannelManager.PermissionState) throws {
        let keyData = Data(hexString: String(repeating: "0", count: 63) + "1")
        guard let keyData else {
            throw AuthRelayFixtureError(message: "fixture key material")
        }
        self.identity = try NostrIdentity(privateKeyData: keyData)
        let permissionSubject = CurrentValueSubject<LocationChannelManager.PermissionState, Never>(permission)
        self.permissionSubject = permissionSubject
        let factory = self.sessionFactory
        self.manager = NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: { true },
                userTorEnabled: { false },
                hasMutualFavorites: { false },
                hasLocationPermission: { permissionSubject.value == .authorized },
                mutualFavoritesPublisher: CurrentValueSubject<Set<Data>, Never>([]).eraseToAnyPublisher(),
                locationPermissionPublisher: permissionSubject.eraseToAnyPublisher(),
                torEnforced: { false },
                torIsReady: { true },
                torIsForeground: { true },
                awaitTorReady: { _ in },
                makeSession: { factory },
                scheduleAfter: { _, _ in },
                now: { Date(timeIntervalSince1970: 1_700_000_000) },
                jitterUnit: { 0.5 },
                notificationCenter: NotificationCenter(),
                customRelays: { [] }
            )
        )
    }

    @discardableResult
    func subscribeAccount(id: String, filter: NostrFilter? = nil) async throws -> [Any] {
        try await subscribe(id: id, authenticationIdentity: { self.identity }, filter: filter)
    }

    @discardableResult
    func subscribe(
        id: String,
        authenticationIdentity: (() -> NostrIdentity?)?,
        filter: NostrFilter? = nil
    ) async throws -> [Any] {
        var defaultFilter = NostrFilter()
        defaultFilter.kinds = [NostrProtocol.EventKind.textNote.rawValue]
        manager.subscribe(
            filter: filter ?? defaultFilter,
            id: id,
            relayUrls: [relayURL],
            handler: { _ in },
            authenticationIdentity: authenticationIdentity
        )
        let request = try await nextMessage()
        guard request[0] as? String == "REQ" else {
            throw AuthRelayFixtureError(message: "expected the subscription REQ first")
        }
        return request
    }

    func event(content: String, signer: NostrIdentity? = nil) throws -> NostrEvent {
        let author = signer ?? identity
        let event = NostrEvent(
            pubkey: author.publicKeyHex,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            kind: .textNote,
            tags: [],
            content: content
        )
        return try event.sign(with: author.schnorrSigningKey())
    }

    func publishAccount(_ event: NostrEvent) {
        publish(event, authenticationIdentity: { self.identity })
    }

    func publish(
        _ event: NostrEvent,
        authenticationIdentity: (() -> NostrIdentity?)?
    ) {
        manager.sendEvent(event, to: [relayURL], authenticationIdentity: authenticationIdentity)
    }

    func send(_ values: Any...) throws {
        try latest().emitArray(values)
    }

    static func framesMatch(_ a: [Any], _ b: [Any]) -> Bool {
        guard let aData = try? JSONSerialization.data(withJSONObject: a),
              let bData = try? JSONSerialization.data(withJSONObject: b) else {
            return false
        }
        return aData == bData
    }

    func emitAuth(challenge: String) throws {
        try latest().emitAuth(challenge: challenge)
    }

    func emitRaw(_ string: String) throws {
        try latest().emitRawString(string)
    }

    func emitOK(eventID: String, success: Bool, reason: String) throws {
        try latest().emitOK(eventID: eventID, success: success, reason: reason)
    }

    func nextMessage() async throws -> [Any] {
        let connection = try latest()
        let arrived = await waitUntil(timeout: 10) {
            connection.sentStrings.count > self.consumedFrames
        }
        guard arrived,
              consumedFrames < connection.sentStrings.count,
              let data = connection.sentStrings[consumedFrames].data(using: .utf8),
              let frame = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            throw AuthRelayFixtureError(message: "expected a client frame from the relay")
        }
        consumedFrames += 1
        return frame
    }

    func nextProof(challenge: String, expectedIdentity: NostrIdentity? = nil) async throws -> NostrEvent {
        let expected = expectedIdentity ?? identity
        let frame = try await nextMessage()
        guard frame[0] as? String == "AUTH" else {
            throw AuthRelayFixtureError(message: "expected an AUTH proof frame")
        }
        guard let eventJSON = frame[1] as? [String: Any],
              let proof = try? NostrEvent(from: eventJSON) else {
            throw AuthRelayFixtureError(message: "expected a parseable proof event")
        }
        guard proof.kind == NostrProtocol.EventKind.relayAuth.rawValue else {
            throw AuthRelayFixtureError(message: "expected a kind-22242 proof")
        }
        guard proof.pubkey == expected.publicKeyHex else {
            throw AuthRelayFixtureError(message: "proof must use the expected identity")
        }
        guard proof.content == "" else {
            throw AuthRelayFixtureError(message: "proof must have empty content")
        }
        guard proof.tags == [["relay", relayURL], ["challenge", challenge]] else {
            throw AuthRelayFixtureError(message: "proof must bind the relay and the challenge")
        }
        let age = Date().timeIntervalSince1970 - TimeInterval(proof.created_at)
        guard (0...10).contains(age) else {
            throw AuthRelayFixtureError(message: "proof must be fresh")
        }
        guard proof.isValidSignature() else {
            throw AuthRelayFixtureError(message: "proof must be validly signed")
        }
        return proof
    }

    func requireAuthentication(_ events: NostrEvent...) async throws -> String {
        let connection = try latest()
        let sentAll = await waitUntil(timeout: 10) {
            connection.sentStrings.count - self.sentBaseline >= events.count
        }
        guard sentAll else {
            throw AuthRelayFixtureError(message: "expected \(events.count) publications before authentication")
        }
        let published = try sentEventIDs()
        guard published == events.map(\.id) else {
            throw AuthRelayFixtureError(
                message: "expected publications \(events.map(\.id)), got \(published)"
            )
        }
        resetSentBaseline()
        try emitAuth(challenge: "synthetic-challenge")
        for event in events {
            try emitOK(eventID: event.id, success: false, reason: "auth-required: authenticate")
        }
        let proofArrived = await waitUntil(timeout: 10) {
            connection.sentStrings.count - self.sentBaseline == 1
        }
        guard proofArrived,
              let proofFrame = connection.sentStrings.last,
              let proofData = proofFrame.data(using: .utf8),
              let proofArray = try? JSONSerialization.jsonObject(with: proofData) as? [Any],
              proofArray.first as? String == "AUTH",
              let eventJSON = proofArray[1] as? [String: Any],
              let proof = try? NostrEvent(from: eventJSON) else {
            throw AuthRelayFixtureError(message: "expected exactly one AUTH proof frame")
        }
        resetSentBaseline()
        return proof.id
    }

    func sentEventIDs() throws -> [String] {
        let connection = try latest()
        var ids: [String] = []
        for message in connection.sentStrings.dropFirst(sentBaseline) {
            guard let data = message.data(using: .utf8),
                  let frame = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  frame.first as? String == "EVENT",
                  let eventJSON = frame[1] as? [String: Any],
                  let id = eventJSON["id"] as? String else {
                throw AuthRelayFixtureError(message: "expected only EVENT frames")
            }
            ids.append(id)
        }
        return ids
    }

    func sentREQKinds() throws -> [Int] {
        let connection = try latest()
        var kinds: [Int] = []
        for message in connection.sentStrings.dropFirst(sentBaseline) {
            guard let data = message.data(using: .utf8),
                  let frame = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  frame.first as? String == "REQ",
                  frame.count >= 3,
                  let filterDict = frame[2] as? [String: Any],
                  let filterKinds = filterDict["kinds"] as? [Int] else {
                continue
            }
            kinds.append(contentsOf: filterKinds)
        }
        return kinds
    }

    func resetSentBaseline() {
        sentBaseline = sessionFactory.latestConnection(for: relayURL)?.sentStrings.count ?? 0
    }

    var allConsumed: Bool {
        guard let connection = sessionFactory.latestConnection(for: relayURL) else { return false }
        return consumedFrames == connection.sentStrings.count
    }

    func reconnect() async throws {
        let old = try latest()
        manager.disconnect()
        old.fail(error: AuthRelayFixtureError(message: "synthetic reconnect"))
        manager.connect()
        let reconnected = await waitUntil(timeout: 10) {
            guard let current = self.sessionFactory.latestConnection(for: self.relayURL),
                  current !== old else {
                return false
            }
            return self.manager.relays.first(where: { $0.url == self.relayURL })?.isConnected == true
        }
        guard reconnected else {
            throw AuthRelayFixtureError(message: "relay did not reconnect")
        }
        consumedFrames = 0
        sentBaseline = 0
    }

    private func latest() throws -> MockRelayConnection {
        guard let connection = sessionFactory.latestConnection(for: relayURL) else {
            throw AuthRelayFixtureError(message: "no connection to the fixture relay")
        }
        return connection
    }

    private func waitUntil(
        timeout: TimeInterval = 10,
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
