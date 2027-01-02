//
// GeohashPresenceServiceEdgeTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Combine
import Foundation
import Testing
@testable import bitchat

@Suite("GeohashPresenceService Privacy & Lifecycle Tests")
@MainActor
struct GeohashPresenceServiceEdgeTests {

    private final class StubTimer: GeohashPresenceTimerProtocol {
        var isValid: Bool = true
        let action: @Sendable () -> Void
        init(action: @escaping @Sendable () -> Void) { self.action = action }
        func invalidate() { isValid = false }
        func fire() {
            guard isValid else { return }
            isValid = false
            action()
        }
    }

    @Test("Presence broadcasts ONLY region/province/city channels (never neighborhood/block/building) and gates on Tor/auth")
    func privacyPrecisionFilteringAndGating() async throws {
        let identity = try NostrIdentity.generate()
        let channelsSubject = PassthroughSubject<[GeohashChannel], Never>()
        let torReadySubject = PassthroughSubject<Void, Never>()

        let allChannels: [GeohashChannel] = [
            GeohashChannel(level: .region, geohash: "u4"),
            GeohashChannel(level: .province, geohash: "u4pr"),
            GeohashChannel(level: .city, geohash: "u4pru"),
            GeohashChannel(level: .neighborhood, geohash: "u4pruy"),
            GeohashChannel(level: .block, geohash: "u4pruyd"),
            GeohashChannel(level: .building, geohash: "u4pruydq")
        ]

        var authorized = false
        var torReady = false
        var foreground = true
        var sent: [(event: NostrEvent, relays: [String])] = []
        var timers: [StubTimer] = []
        var clearCacheCount = 0

        let service = GeohashPresenceService(
            availableChannelsProvider: { allChannels },
            isLocationAuthorized: { authorized },
            isStealthMode: { false },
            locationChanges: channelsSubject.eraseToAnyPublisher(),
            torReadyPublisher: torReadySubject.eraseToAnyPublisher(),
            torIsReady: { torReady },
            torIsForeground: { foreground },
            deriveIdentity: { _ in identity },
            clearIdentityCache: { clearCacheCount += 1 },
            relayLookup: { gh, _ in ["wss://relay-\(gh).example.com"] },
            relaySender: { event, relays in sent.append((event, relays)) },
            sleeper: { _ in },
            scheduleTimer: { _, action in
                let t = StubTimer(action: action)
                timers.append(t)
                return t
            },
            loopMinInterval: 40,
            loopMaxInterval: 80,
            burstMinDelay: 0,
            burstMaxDelay: 0
        )

        service.start()
        #expect(!timers.isEmpty)

        // While unauthorized & Tor not ready, firing timer sends nothing.
        timers.last?.fire()
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(sent.isEmpty)

        // Enable authorization + Tor ready -> firing timer sends ONLY region, province, city (3 events).
        authorized = true
        torReady = true
        torReadySubject.send(())
        timers.last?.fire()
        let sentThree = await TestHelpers.waitUntil({ sent.count == 3 }, timeout: TestConstants.longTimeout)
        #expect(sentThree)
        let sentGeohashes = Set(sent.compactMap { $0.event.tags.first(where: { $0.first == "g" })?.dropFirst().first })
        #expect(sentGeohashes == Set(["u4", "u4pr", "u4pru"]))
        #expect(sent.allSatisfy { $0.event.kind == NostrProtocol.EventKind.geohashPresence.rawValue })

        // Location channel updates coalesce through the 5-second settle timer and broadcast when fired.
        channelsSubject.send(allChannels) // dropped by dropFirst()
        channelsSubject.send(allChannels) // schedules 5s settle timer
        let timerCountAfterFirstUpdate = timers.count
        channelsSubject.send(allChannels) // coalesced while settle timer is valid
        #expect(timers.count == timerCountAfterFirstUpdate)
        timers.last?.fire()
        let sentSix = await TestHelpers.waitUntil({ sent.count == 6 }, timeout: TestConstants.longTimeout)
        #expect(sentSix)

        // Backgrounding suppresses broadcasts.
        let countBeforeBackground = sent.count
        foreground = false
        timers.last?.fire()
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(sent.count == countBeforeBackground)

        // Stopping for panic invalidates active timer, clears identity cache, and cancels pending tasks.
        service.stopForPanic()
        #expect(timers.allSatisfy { !$0.isValid })
        #expect(clearCacheCount == 1)
    }
}
