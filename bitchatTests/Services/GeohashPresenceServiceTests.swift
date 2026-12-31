import Combine
import XCTest
@testable import bitchat

@MainActor
final class GeohashPresenceServiceTests: XCTestCase {
    func test_start_schedulesHeartbeatUsingConfiguredInterval() {
        let scheduler = MockGeohashPresenceScheduler()
        let service = makeService(scheduler: scheduler, loopMinInterval: 42, loopMaxInterval: 42)

        service.start()

        XCTAssertEqual(scheduler.intervals, [42])
    }

    func test_handleLocationChange_invalidatesExistingTimerAndSchedulesQuickRefresh() {
        let scheduler = MockGeohashPresenceScheduler()
        let service = makeService(scheduler: scheduler, loopMinInterval: 40, loopMaxInterval: 40)

        service.start()
        let originalTimer = scheduler.timers.first

        service.handleLocationChange()

        XCTAssertEqual(scheduler.intervals, [40, 5])
        XCTAssertEqual(originalTimer?.invalidateCallCount, 1)
    }

    func test_handleConnectivityChange_onlySchedulesWhenExistingTimerIsMissingOrInvalid() {
        let scheduler = MockGeohashPresenceScheduler()
        let service = makeService(scheduler: scheduler, loopMinInterval: 33, loopMaxInterval: 33)

        service.start()
        service.handleConnectivityChange()
        XCTAssertEqual(scheduler.intervals, [33])

        scheduler.timers.last?.invalidate()
        service.handleConnectivityChange()
        XCTAssertEqual(scheduler.intervals, [33, 33])
    }

    func test_performHeartbeat_broadcastsOnlyAllowedPrecisionChannels() async throws {
        let identity = try NostrIdentity.generate()
        let scheduler = MockGeohashPresenceScheduler()
        var sentGeohashes: [String] = []
        var lookedUpGeohashes: [String] = []
        var sleptNanoseconds: [UInt64] = []
        let channels = [
            GeohashChannel(level: .region, geohash: "9q"),
            GeohashChannel(level: .province, geohash: "9q8y"),
            GeohashChannel(level: .city, geohash: "9q8yy"),
            GeohashChannel(level: .neighborhood, geohash: "9q8yyk"),
            GeohashChannel(level: .block, geohash: "9q8yyk8"),
            GeohashChannel(level: .building, geohash: "9q8yyk8y")
        ]
        let service = makeService(
            scheduler: scheduler,
            availableChannels: channels,
            deriveIdentity: { _ in identity },
            relayLookup: { geohash, _ in
                lookedUpGeohashes.append(geohash)
                return ["wss://\(geohash).example"]
            },
            relaySender: { event, _ in
                let geohash = event.tags.first(where: { $0.first == "g" })?[1]
                if let geohash {
                    sentGeohashes.append(geohash)
                }
            },
            sleeper: { nanoseconds in
                sleptNanoseconds.append(nanoseconds)
            },
            loopMinInterval: 17,
            loopMaxInterval: 17,
            burstMinDelay: 0,
            burstMaxDelay: 0
        )

        service.start()
        service.performHeartbeat()

        let sentAllAllowedChannels = await waitUntil { sentGeohashes.count == 3 }
        XCTAssertTrue(sentAllAllowedChannels)
        XCTAssertEqual(Set(sentGeohashes), Set(["9q", "9q8y", "9q8yy"]))
        XCTAssertEqual(Set(lookedUpGeohashes), Set(["9q", "9q8y", "9q8yy"]))
        XCTAssertEqual(sleptNanoseconds.count, 3)
        XCTAssertEqual(scheduler.intervals, [17, 17])
    }

    func test_performHeartbeat_skipsBroadcastWhenTorIsNotReady() async {
        let scheduler = MockGeohashPresenceScheduler()
        var sendCount = 0
        let service = makeService(
            scheduler: scheduler,
            torIsReady: { false },
            relaySender: { _, _ in sendCount += 1 },
            loopMinInterval: 21,
            loopMaxInterval: 21
        )

        service.start()
        service.performHeartbeat()
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(sendCount, 0)
        XCTAssertEqual(scheduler.intervals, [21, 21])
    }

    func test_performHeartbeat_skipsBroadcastWhenAppIsBackgrounded() async {
        let scheduler = MockGeohashPresenceScheduler()
        var sendCount = 0
        let service = makeService(
            scheduler: scheduler,
            torIsForeground: { false },
            relaySender: { _, _ in sendCount += 1 },
            loopMinInterval: 22,
            loopMaxInterval: 22
        )

        service.start()
        service.performHeartbeat()
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(sendCount, 0)
        XCTAssertEqual(scheduler.intervals, [22, 22])
    }

    func test_performHeartbeat_sendsNothingWhileLocationIsRevokedAndResumesWhenRestored() async {
        let scheduler = MockGeohashPresenceScheduler()
        var authorized = true
        var delaysStarted = 0
        var sentGeohashes: [String] = []
        let service = makeService(
            scheduler: scheduler,
            isLocationAuthorized: { authorized },
            relaySender: { event, _ in
                if let geohash = event.tags.first(where: { $0.first == "g" })?[1] {
                    sentGeohashes.append(geohash)
                }
            },
            sleeper: { _ in delaysStarted += 1 }
        )

        service.start()
        service.performHeartbeat()
        let sentWhileAuthorized = await waitUntil { sentGeohashes == ["9q8yy"] }
        XCTAssertTrue(sentWhileAuthorized)

        // Revoked mid-session. The provider still returns the last fix, so
        // only the permission check can keep this heartbeat quiet, and it
        // should not even schedule a send.
        authorized = false
        service.performHeartbeat()
        let scheduledWhileRevoked = await waitUntil(timeout: TestConstants.negativeWaitWindow) {
            delaysStarted > 1 || sentGeohashes.count > 1
        }
        XCTAssertFalse(scheduledWhileRevoked)

        authorized = true
        service.performHeartbeat()
        let resumed = await waitUntil { sentGeohashes == ["9q8yy", "9q8yy"] }
        XCTAssertTrue(resumed)
        XCTAssertEqual(delaysStarted, 2)
        // The loop kept rescheduling while revoked, so nothing has to restart it.
        XCTAssertEqual(scheduler.intervals, [40, 40, 40, 40])
    }

    func test_revocationDuringDecorrelationDelay_dropsThePendingBroadcast() async throws {
        let identity = try NostrIdentity.generate()
        var authorized = true
        var sleeperContinuation: CheckedContinuation<Void, Never>?
        var sendCount = 0
        let service = makeService(
            scheduler: MockGeohashPresenceScheduler(),
            isLocationAuthorized: { authorized },
            deriveIdentity: { _ in identity },
            relaySender: { _, _ in sendCount += 1 },
            sleeper: { _ in
                await withCheckedContinuation { continuation in
                    sleeperContinuation = continuation
                }
            },
            burstMinDelay: 1,
            burstMaxDelay: 1
        )

        service.start()
        service.performHeartbeat()
        let delayStarted = await waitUntil { sleeperContinuation != nil }
        XCTAssertTrue(delayStarted)

        authorized = false
        sleeperContinuation?.resume()
        let sent = await waitUntil(timeout: TestConstants.negativeWaitWindow) { sendCount > 0 }

        XCTAssertFalse(sent)
    }

    func test_launchInStealthMode_sendsNothingAndResumesInEverydayMode() async {
        let scheduler = MockGeohashPresenceScheduler()
        var isStealth = true
        var delaysStarted = 0
        var sendCount = 0
        let service = makeService(
            scheduler: scheduler,
            isStealthMode: { isStealth },
            relaySender: { _, _ in sendCount += 1 },
            sleeper: { _ in delaysStarted += 1 }
        )

        service.start()
        service.performHeartbeat()
        let scheduledInStealth = await TestHelpers.waitUntil(
            { delaysStarted > 0 || sendCount > 0 },
            timeout: TestConstants.negativeWaitWindow
        )
        XCTAssertFalse(scheduledInStealth)

        isStealth = false
        service.performHeartbeat()
        let resumed = await TestHelpers.waitUntil { sendCount == 1 }
        XCTAssertTrue(resumed)
        // The loop kept rescheduling in Stealth, so nothing has to restart it.
        XCTAssertEqual(scheduler.intervals, [40, 40, 40])
    }

    func test_switchToStealthModeDuringDecorrelationDelay_dropsThePendingBroadcast() async {
        var isStealth = false
        var sleeperContinuation: CheckedContinuation<Void, Never>?
        var sendCount = 0
        let service = makeService(
            scheduler: MockGeohashPresenceScheduler(),
            isStealthMode: { isStealth },
            relaySender: { _, _ in sendCount += 1 },
            sleeper: { _ in
                await withCheckedContinuation { sleeperContinuation = $0 }
            }
        )

        service.start()
        service.performHeartbeat()
        let delayStarted = await TestHelpers.waitUntil { sleeperContinuation != nil }
        XCTAssertTrue(delayStarted)

        isStealth = true
        sleeperContinuation?.resume()
        let sent = await TestHelpers.waitUntil({ sendCount > 0 }, timeout: TestConstants.negativeWaitWindow)

        XCTAssertFalse(sent)
    }

    func test_backgroundingDuringDecorrelationDelay_dropsThePendingBroadcast() async throws {
        let identity = try NostrIdentity.generate()
        var isForeground = true
        var sleeperContinuation: CheckedContinuation<Void, Never>?
        var sendCount = 0
        let service = makeService(
            scheduler: MockGeohashPresenceScheduler(),
            torIsForeground: { isForeground },
            deriveIdentity: { _ in identity },
            relaySender: { _, _ in sendCount += 1 },
            sleeper: { _ in
                await withCheckedContinuation { continuation in
                    sleeperContinuation = continuation
                }
            },
            burstMinDelay: 1,
            burstMaxDelay: 1
        )

        service.start()
        service.performHeartbeat()
        let delayStarted = await waitUntil { sleeperContinuation != nil }
        XCTAssertTrue(delayStarted)

        isForeground = false
        sleeperContinuation?.resume()
        let sent = await waitUntil(timeout: TestConstants.negativeWaitWindow) { sendCount > 0 }

        XCTAssertFalse(sent)
    }

    func test_stopForPanic_cancelsTimerAndSuppressesDelayedBroadcast() async throws {
        let identity = try NostrIdentity.generate()
        let scheduler = MockGeohashPresenceScheduler()
        var sleeperContinuation: CheckedContinuation<Void, Never>?
        var sendCount = 0
        let service = makeService(
            scheduler: scheduler,
            deriveIdentity: { _ in identity },
            relaySender: { _, _ in sendCount += 1 },
            sleeper: { _ in
                await withCheckedContinuation { continuation in
                    sleeperContinuation = continuation
                }
            },
            burstMinDelay: 1,
            burstMaxDelay: 1
        )

        service.start()
        service.performHeartbeat()
        let delayStarted = await waitUntil {
            sleeperContinuation != nil
        }
        XCTAssertTrue(delayStarted)

        service.stopForPanic()
        sleeperContinuation?.resume()
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(sendCount, 0)
        XCTAssertEqual(scheduler.timers.first?.invalidateCallCount, 1)
    }

    func test_broadcastPresence_skipsSendWhenNoRelaysAreAvailable() async throws {
        let identity = try NostrIdentity.generate()
        var sendCount = 0
        let service = makeService(
            scheduler: MockGeohashPresenceScheduler(),
            deriveIdentity: { _ in identity },
            relayLookup: { _, _ in [] },
            relaySender: { _, _ in sendCount += 1 }
        )

        service.broadcastPresence(for: "9q8yy")
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(sendCount, 0)
    }

    func test_broadcastPresence_skipsSendWhenIdentityDerivationFails() async {
        enum PresenceError: Error { case failed }

        var sendCount = 0
        let service = makeService(
            scheduler: MockGeohashPresenceScheduler(),
            deriveIdentity: { _ in throw PresenceError.failed },
            relaySender: { _, _ in sendCount += 1 }
        )

        service.broadcastPresence(for: "9q8yy")
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(sendCount, 0)
    }

    func test_handleLocationChange_coalescesRapidBurstsOntoSingleTimer() {
        let scheduler = MockGeohashPresenceScheduler()
        let service = makeService(scheduler: scheduler)
        service.start()
        XCTAssertEqual(scheduler.timers.count, 1)

        // Four rapid startup location updates must arm only ONE 5-second settle timer.
        service.handleLocationChange()
        service.handleLocationChange()
        service.handleLocationChange()
        service.handleLocationChange()

        XCTAssertEqual(scheduler.timers.count, 2)
        XCTAssertEqual(scheduler.intervals.last, 5.0)

        // Once that timer fires, a subsequent location change arms a new 5-second timer.
        scheduler.timers.last?.invalidate()
        service.handleLocationChange()
        XCTAssertEqual(scheduler.timers.count, 3)
    }

    private func makeService(
        scheduler: MockGeohashPresenceScheduler,
        availableChannels: [GeohashChannel] = [
            GeohashChannel(level: .city, geohash: "9q8yy")
        ],
        isLocationAuthorized: @escaping () -> Bool = { true },
        isStealthMode: @escaping () -> Bool = { false },
        torIsReady: @escaping () -> Bool = { true },
        torIsForeground: @escaping () -> Bool = { true },
        deriveIdentity: @escaping (String) throws -> NostrIdentity = { _ in try NostrIdentity.generate() },
        relayLookup: @escaping (String, Int) -> [String] = { geohash, _ in ["wss://\(geohash).example"] },
        relaySender: @escaping (NostrEvent, [String]) -> Void = { _, _ in },
        sleeper: @escaping (UInt64) async -> Void = { _ in },
        loopMinInterval: TimeInterval = 40,
        loopMaxInterval: TimeInterval = 40,
        burstMinDelay: TimeInterval = 0,
        burstMaxDelay: TimeInterval = 0
    ) -> GeohashPresenceService {
        let locationSubject = PassthroughSubject<[GeohashChannel], Never>()
        let torReadySubject = PassthroughSubject<Void, Never>()
        return GeohashPresenceService(
            availableChannelsProvider: { availableChannels },
            isLocationAuthorized: isLocationAuthorized,
            isStealthMode: isStealthMode,
            locationChanges: locationSubject.eraseToAnyPublisher(),
            torReadyPublisher: torReadySubject.eraseToAnyPublisher(),
            torIsReady: torIsReady,
            torIsForeground: torIsForeground,
            deriveIdentity: deriveIdentity,
            relayLookup: relayLookup,
            relaySender: relaySender,
            sleeper: sleeper,
            scheduleTimer: scheduler.schedule(interval:handler:),
            loopMinInterval: loopMinInterval,
            loopMaxInterval: loopMaxInterval,
            burstMinDelay: burstMinDelay,
            burstMaxDelay: burstMaxDelay
        )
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
}

private final class MockGeohashPresenceScheduler {
    private(set) var intervals: [TimeInterval] = []
    private(set) var timers: [MockGeohashPresenceTimer] = []

    func schedule(interval: TimeInterval, handler: @escaping @Sendable () -> Void) -> GeohashPresenceTimerProtocol {
        intervals.append(interval)
        let timer = MockGeohashPresenceTimer(handler: handler)
        timers.append(timer)
        return timer
    }
}

private final class MockGeohashPresenceTimer: GeohashPresenceTimerProtocol {
    private let handler: () -> Void
    private(set) var isValid = true
    private(set) var invalidateCallCount = 0

    init(handler: @escaping () -> Void) {
        self.handler = handler
    }

    func invalidate() {
        invalidateCallCount += 1
        isValid = false
    }
}
