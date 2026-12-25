//
// CourierTagCircuitTests.swift
// bitchatTests
//
// A courier tag is an HMAC of a Noise key and the UTC day, so two tags of one
// identity look unrelated. A relay can still relate them if one connection
// asks for both, and it can relate two identities, or a sender and a
// recipient, the same way. These tests pin what one relay connection (and so,
// with Tor on, one circuit) may carry.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
import os
import Testing
@testable import Tor
@testable import bitchat

@Suite("Courier drop tags stay on separate relay connections")
struct CourierTagCircuitTests {

    @Test("No relay connection asks for two day-tags of one identity, or for the device's tag next to a peer's")
    @MainActor
    func tagsOfDifferentDaysAndOfTheDeviceAndItsPeersNeverShareAConnection() async throws {
        // Midday UTC, so the test decides when the day changes.
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 20_000 * 86_400 + 12 * 3_600))
        let harness = CourierRelayHarness(now: { clock.withLock { $0 } })
        let myKey = Data(repeating: 0x11, count: 32)
        let peerKeys = [Data(repeating: 0x22, count: 32), Data(repeating: 0x33, count: 32)]
        harness.courier.myNoiseKey = { myKey }
        harness.courier.localVerifiedPeers = {
            peerKeys.enumerated().map { (peerID: PeerID(str: "aabbccdd0011223\($0.offset)"), noiseKey: $0.element) }
        }
        try await harness.waitForDMRelays()

        var today = CourierEnvelope.epochDay(for: clock.withLock { $0 })
        harness.courier.refresh()
        try await harness.waitUntilRequested(days: [today - 1, today], of: [myKey] + peerKeys)

        harness.expectTagsKeptApart(own: myKey, peers: peerKeys, around: today)
        // The subscription ID is on the wire too. It must not say whose tags
        // a connection asks for.
        let requestIDs = harness.registry.allConnections().flatMap { $0.requestIDs() }
        #expect(requestIDs.allSatisfy { !$0.contains("own") && !$0.contains("watch") })
        #expect(Set(requestIDs).count == 4)
        // So is `since`. Taken from the time a subscription opened, it would
        // be the same on all of one device's connections and on no one else's.
        // It follows from the watched day alone.
        let sinceValues = Set(harness.registry.allConnections().flatMap { $0.requestedSinceValues() })
        #expect(sinceValues == Set([today - 1, today].map {
            Int($0) * 86_400 - Int(BridgeCourierService.Limits.watchSinceSlackSeconds)
        }))
        // Tomorrow's tag is not asked for: a sender whose clock runs ahead is
        // served when this device's own day changes.
        for connection in harness.registry.allConnections() {
            for key in [myKey] + peerKeys {
                #expect(!connection.requestedTags().contains(CourierRelayHarness.tag(key, day: today + 1)))
            }
        }

        // The day changes. A connection that carried yesterday's or today's
        // tag of an identity must not go on to carry the new day's tag.
        clock.withLock { $0 = $0.addingTimeInterval(86_400) }
        today += 1
        harness.courier.refresh()
        try await harness.waitUntilRequested(days: [today - 1, today], of: [myKey] + peerKeys)

        harness.expectTagsKeptApart(own: myKey, peers: peerKeys, around: today)
    }

    @Test("A drop is published on a connection that never asked for a tag")
    @MainActor
    func publishedDropNeverSharesAConnectionWithATagSubscription() async throws {
        let harness = CourierRelayHarness(now: { Date() })
        let myKey = Data(repeating: 0x44, count: 32)
        let recipientKey = Data(repeating: 0x55, count: 32)
        harness.courier.myNoiseKey = { myKey }
        harness.courier.localVerifiedPeers = { [] }
        harness.courier.sealEnvelope = { content, messageID, key in
            CourierEnvelope(
                recipientTag: CourierEnvelope.recipientTag(
                    noiseStaticKey: key,
                    epochDay: CourierEnvelope.epochDay(for: Date())
                ),
                expiry: UInt64(Date().addingTimeInterval(3_600).timeIntervalSince1970 * 1_000),
                ciphertext: Data("\(messageID):\(content)".utf8)
            )
        }
        try await harness.waitForDMRelays()

        let today = CourierEnvelope.epochDay(for: Date())
        harness.courier.refresh()
        try await harness.waitUntilRequested(days: [today], of: [myKey])

        let accepted = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        harness.courier.depositDrop(content: "sealed", messageID: "drop-1", recipientNoiseKey: recipientKey) { result in
            accepted.withLock { $0 = result }
        }
        let published = await TestHelpers.waitUntil(
            { !harness.registry.dropConnections().isEmpty },
            timeout: TestConstants.settleTimeout
        )
        try #require(published)

        // The relay must not see "whoever watches these tags wrote to that tag".
        for connection in harness.registry.dropConnections() {
            #expect(
                connection.requestedTags().isEmpty,
                "the \(connection.context.rawValue) connection to \(connection.url) asked for tags and published a drop"
            )
        }

        let answering = try #require(harness.registry.dropConnections().first)
        let drop = try #require(answering.sentDropIDs().first)
        try answering.emitOK(eventID: drop, accepted: true)
        let confirmedByRelay = await TestHelpers.waitUntil(
            { accepted.withLock { $0 } == true },
            timeout: TestConstants.settleTimeout
        )
        #expect(confirmedByRelay)
    }

    @Test("The connections that published drops close after the last relay answer, and the next drop uses new ones")
    @MainActor
    func dropConnectionsCloseAfterPublishingAndTheNextDropUsesNewOnes() async throws {
        let harness = CourierRelayHarness(now: { Date() })
        harness.courier.myNoiseKey = { nil }
        harness.courier.localVerifiedPeers = { [] }
        harness.courier.sealEnvelope = { content, messageID, key in
            CourierEnvelope(
                recipientTag: CourierEnvelope.recipientTag(
                    noiseStaticKey: key,
                    epochDay: CourierEnvelope.epochDay(for: Date())
                ),
                expiry: UInt64(Date().addingTimeInterval(3_600).timeIntervalSince1970 * 1_000),
                ciphertext: Data("\(messageID):\(content)".utf8)
            )
        }
        try await harness.waitForDMRelays()
        let relayCount = harness.manager.defaultRelays.count

        let firstAccepted = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        harness.courier.depositDrop(
            content: "first", messageID: "drop-1", recipientNoiseKey: Data(repeating: 0x71, count: 32)
        ) { result in
            firstAccepted.withLock { $0 = result }
        }
        let firstPublished = await TestHelpers.waitUntil(
            { harness.registry.dropConnections().count == relayCount },
            timeout: TestConstants.settleTimeout
        )
        try #require(firstPublished)
        let firstConnections = harness.registry.dropConnections()
        let answering = try #require(firstConnections.first)
        let firstDrop = try #require(answering.sentDropIDs().first)
        try answering.emitOK(eventID: firstDrop, accepted: true)
        let firstConfirmed = await TestHelpers.waitUntil(
            { firstAccepted.withLock { $0 } == true },
            timeout: TestConstants.settleTimeout
        )
        try #require(firstConfirmed)
        #expect(firstConnections.allSatisfy { $0.cancelCount == 0 })

        // No publish is in flight any more: the linger timer closes the connections.
        let linger = try #require(harness.timers.last)
        #expect(linger.delay == BridgeCourierService.Limits.dropConnectionLingerSeconds)
        linger.fire()
        #expect(firstConnections.allSatisfy { $0.cancelCount >= 1 })
        // The next drops also get a new circuit.
        #expect(harness.rotatedContexts.withLock { $0 } == [.nostrCourier])

        harness.courier.depositDrop(
            content: "second", messageID: "drop-2", recipientNoiseKey: Data(repeating: 0x72, count: 32)
        )
        let secondPublished = await TestHelpers.waitUntil(
            { harness.registry.dropConnections().filter { $0.sentDropIDs() != [firstDrop] }.count == relayCount },
            timeout: TestConstants.settleTimeout
        )
        try #require(secondPublished)
        // No connection carries both drops, so a relay cannot tell that one
        // device wrote to both tags.
        #expect(harness.registry.dropConnections().allSatisfy { $0.sentDropIDs().count == 1 })
    }

    @Test("A watch that ends also ends its relay pool, even when that pool has lost its connections")
    @MainActor
    func endedWatchLeavesNoRelayPoolBehind() async throws {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 20_000 * 86_400 + 12 * 3_600))
        let harness = CourierRelayHarness(now: { clock.withLock { $0 } })
        let myKey = Data(repeating: 0x77, count: 32)
        harness.courier.myNoiseKey = { myKey }
        harness.courier.localVerifiedPeers = { [] }
        try await harness.waitForDMRelays()

        let today = CourierEnvelope.epochDay(for: clock.withLock { $0 })
        harness.courier.refresh()
        try await harness.waitUntilRequested(days: [today - 1, today], of: [myKey])
        let ended = BridgeCourierService.watchIsolationContext("own-\(today - 1)")
        let kept = BridgeCourierService.watchIsolationContext("own-\(today)")

        // Yesterday's relays drop their connections. The pool now waits for
        // its reconnect timer, which never fires here.
        for connection in harness.registry.allConnections() where connection.context == ended {
            connection.failReceive(URLError(.networkConnectionLost))
        }
        let disconnected = await TestHelpers.waitUntil(
            { [manager = harness.manager] in
                manager.relays.filter { $0.isolationContext == ended }.allSatisfy { !$0.isConnected }
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(disconnected)
        try #require(harness.manager.relays.contains { $0.isolationContext == ended })

        // The day changes, so nobody asks for that tag any more.
        clock.withLock { $0 = $0.addingTimeInterval(86_400) }
        harness.courier.refresh()
        #expect(!harness.manager.relays.contains { $0.isolationContext == ended })
        #expect(harness.manager.relays.contains { $0.isolationContext == kept && $0.isConnected })
    }

    @Test("A drop subscription that names no context stays off the connection that publishes drops")
    @MainActor
    func dropSubscriptionWithoutAContextStaysOffTheDropConnection() async throws {
        let harness = CourierRelayHarness(now: { Date() })
        try await harness.waitForDMRelays()
        let key = Data(repeating: 0x66, count: 32)
        let tag = CourierRelayHarness.tag(key, day: 20_000)

        harness.manager.subscribe(filter: .courierDrops(recipientTagsHex: [tag]), id: "unscoped", handler: { _ in })
        let drop = try NostrProtocol.createCourierDropEvent(
            envelope: Data([0x01, 0x02, 0x03]),
            recipientTagHex: tag,
            expiresAt: Date().addingTimeInterval(3_600),
            senderIdentity: try NostrIdentity.generate()
        )
        harness.manager.sendEventImmediately(drop) { _ in }

        try await harness.waitUntilRequested(days: [20_000], of: [key])
        let published = await TestHelpers.waitUntil(
            { !harness.registry.dropConnections().isEmpty },
            timeout: TestConstants.settleTimeout
        )
        try #require(published)
        #expect(harness.registry.dropConnections().allSatisfy { $0.requestedTags().isEmpty })
    }
}

// MARK: - Harness

/// A bridge courier wired to a relay manager over mock relay sessions, one per
/// Tor isolation context, so a test can see which connection carried which frame.
@MainActor
private final class CourierRelayHarness {
    let registry = CourierSessionRegistry()
    let manager: NostrRelayManager
    let courier: BridgeCourierService
    /// The timers the courier armed. The test fires them.
    private(set) var timers: [(delay: TimeInterval, fire: @MainActor () -> Void)] = []
    /// The contexts the relay manager was asked to give a new Tor circuit.
    let rotatedContexts = OSAllocatedUnfairLock(initialState: [TorURLSession.IsolationContext]())
    private let dedupURL: URL
    private nonisolated let suiteName: String

    init(now: @escaping @Sendable () -> Date) {
        let registry = self.registry
        let rotatedContexts = self.rotatedContexts
        manager = NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: { true },
                userTorEnabled: { true },
                hasMutualFavorites: { true },
                hasLocationPermission: { true },
                mutualFavoritesPublisher: Just(Set([Data([0x01])])).eraseToAnyPublisher(),
                locationPermissionPublisher: Just(.authorized).eraseToAnyPublisher(),
                torEnforced: { true },
                torIsReady: { true },
                torIsForeground: { true },
                awaitTorReady: { $0(true) },
                makeSession: { registry.session(for: .nostrDM) },
                // No relay timer fires by itself in these tests.
                scheduleAfter: { _, _ in },
                now: now,
                jitterUnit: { 0.5 },
                notificationCenter: NotificationCenter(),
                customRelays: { [] },
                makeSessionForContext: { registry.session(for: $0) },
                rotateSessionForContext: { context in
                    rotatedContexts.withLock { $0.append(context) }
                }
            )
        )
        let suiteName = "courier-tag-circuit-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        self.suiteName = suiteName
        dedupURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("courier-tag-circuit-\(UUID().uuidString).json")
        let center = NotificationCenter()
        courier = BridgeCourierService(
            now: now,
            dedupStore: BridgeDropDedupStore(
                persistsToDisk: false,
                fileURL: dedupURL,
                defaults: defaults,
                notificationCenter: center
            ),
            defaults: defaults,
            notificationCenter: center
        )
        courier.bindRelayManager(manager, subscriptionID: "courier-drops-test")
        courier.bridgeEnabled = { true }
        courier.scheduleTimer = { [weak self] delay, fire in
            self?.timers.append((delay, fire))
        }
    }

    deinit {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }

    static func tag(_ noiseKey: Data, day: UInt32) -> String {
        CourierEnvelope.recipientTag(noiseStaticKey: noiseKey, epochDay: day).hexEncodedString()
    }

    func waitForDMRelays() async throws {
        let connected = await TestHelpers.waitUntil(
            { [manager] in manager.isDMRelayConnected },
            timeout: TestConstants.settleTimeout
        )
        try #require(connected)
    }

    /// Waits until every default relay was asked for each of these tags, so
    /// the split under test never costs a watched tag.
    func waitUntilRequested(days: [UInt32], of noiseKeys: [Data]) async throws {
        let wanted = noiseKeys.flatMap { key in days.map { Self.tag(key, day: $0) } }
        let relayCount = manager.defaultRelays.count
        let requested = await TestHelpers.waitUntil(
            { [registry] in
                let connections = registry.allConnections()
                return wanted.allSatisfy { tag in
                    connections.filter { $0.requestedTags().contains(tag) }.count >= relayCount
                }
            },
            timeout: TestConstants.settleTimeout
        )
        try #require(requested)
    }

    /// The rule under test, over everything each connection ever asked for.
    func expectTagsKeptApart(
        own: Data,
        peers: [Data],
        around today: UInt32,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let days = (today - 3)...(today + 3)
        func tags(of key: Data) -> Set<String> { Set(days.map { Self.tag(key, day: $0) }) }
        for connection in registry.allConnections() {
            let requested = connection.requestedTags()
            guard !requested.isEmpty else { continue }
            let label = "the \(connection.context.rawValue) connection to \(connection.url)"
            for key in [own] + peers {
                #expect(
                    requested.intersection(tags(of: key)).count <= 1,
                    "\(label) asked for more than one day's tag of one identity",
                    sourceLocation: sourceLocation
                )
            }
            let asksForOwn = !requested.isDisjoint(with: tags(of: own))
            let asksForPeer = peers.contains { !requested.isDisjoint(with: tags(of: $0)) }
            #expect(
                !(asksForOwn && asksForPeer),
                "\(label) asked for the device's own tag and a peer's tag",
                sourceLocation: sourceLocation
            )
        }
    }
}

private final class CourierSessionRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [TorURLSession.IsolationContext: CourierMockSession] = [:]

    func session(for context: TorURLSession.IsolationContext) -> CourierMockSession {
        lock.withLock {
            if let existing = sessions[context] { return existing }
            let created = CourierMockSession(context: context)
            sessions[context] = created
            return created
        }
    }

    func allConnections() -> [CourierMockConnection] {
        lock.withLock { Array(sessions.values) }.flatMap { $0.connections() }
    }

    /// The connections that published a courier drop.
    func dropConnections() -> [CourierMockConnection] {
        allConnections().filter { !$0.sentDropIDs().isEmpty }
    }
}

private final class CourierMockSession: NostrRelaySessionProtocol, @unchecked Sendable {
    private let context: TorURLSession.IsolationContext
    private let lock = NSLock()
    private var opened: [CourierMockConnection] = []

    init(context: TorURLSession.IsolationContext) {
        self.context = context
    }

    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        lock.withLock {
            let connection = CourierMockConnection(context: context, url: url.absoluteString)
            opened.append(connection)
            return connection
        }
    }

    func connections() -> [CourierMockConnection] {
        lock.withLock { opened }
    }
}

private final class CourierMockConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
    let context: TorURLSession.IsolationContext
    let url: String
    private let lock = NSLock()
    private var cancels = 0
    private var sentFrames: [String] = []
    private var receiveHandler: (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)?
    private var queuedInbound: [Result<URLSessionWebSocketTask.Message, Error>] = []

    init(context: TorURLSession.IsolationContext, url: String) {
        self.context = context
        self.url = url
    }

    var cancelCount: Int { lock.withLock { cancels } }

    func resume() {}

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.withLock { cancels += 1 }
    }

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        if case .string(let text) = message {
            lock.withLock { sentFrames.append(text) }
        }
        completionHandler(nil)
    }

    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {
        let immediate: Result<URLSessionWebSocketTask.Message, Error>? = lock.withLock {
            if !queuedInbound.isEmpty {
                return queuedInbound.removeFirst()
            }
            receiveHandler = completionHandler
            return nil
        }
        if let immediate {
            completionHandler(immediate)
        }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        pongReceiveHandler(nil)
    }

    func emitOK(eventID: String, accepted: Bool) throws {
        let data = try JSONSerialization.data(withJSONObject: ["OK", eventID, accepted, ""])
        let handler = lock.withLock { () -> (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)? in
            if let current = receiveHandler {
                receiveHandler = nil
                return current
            }
            queuedInbound.append(.success(.data(data)))
            return nil
        }
        handler?(.success(.data(data)))
    }

    /// Ends the connection from the relay's side.
    func failReceive(_ error: Error) {
        let handler = lock.withLock { () -> (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)? in
            if let current = receiveHandler {
                receiveHandler = nil
                return current
            }
            queuedInbound.append(.failure(error))
            return nil
        }
        handler?(.failure(error))
    }

    private func frames() -> [[Any]] {
        lock.withLock { sentFrames }.compactMap { raw in
            guard let data = raw.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [Any]
        }
    }

    /// The ids of the subscriptions this connection asked for.
    func requestIDs() -> [String] {
        frames().compactMap { frame in
            guard frame.count >= 2, frame[0] as? String == "REQ" else { return nil }
            return frame[1] as? String
        }
    }

    /// The `since` of every filter this connection sent.
    func requestedSinceValues() -> [Int] {
        frames().filter { $0.count >= 3 && $0[0] as? String == "REQ" }.flatMap { frame in
            frame.dropFirst(2).compactMap { ($0 as? [String: Any])?["since"] as? Int }
        }
    }

    /// Every courier tag this connection ever named in an `#x` filter.
    func requestedTags() -> Set<String> {
        var tags = Set<String>()
        for frame in frames() where frame.count >= 3 && frame[0] as? String == "REQ" {
            for filter in frame.dropFirst(2) {
                tags.formUnion((filter as? [String: Any])?["#x"] as? [String] ?? [])
            }
        }
        return tags
    }

    /// The ids of the courier drops this connection published.
    func sentDropIDs() -> [String] {
        frames().compactMap { frame in
            guard frame.count >= 2,
                  frame[0] as? String == "EVENT",
                  let event = frame[1] as? [String: Any],
                  event["kind"] as? Int == NostrProtocol.EventKind.courierDrop.rawValue else {
                return nil
            }
            return event["id"] as? String
        }
    }
}
