//
// BridgeCourierServiceTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
@testable import bitchat

@Suite("Courier over the bridge")
@MainActor
struct BridgeCourierServiceTests {
    private static func makeIsolatedDefaults() -> (
        defaults: UserDefaults,
        suiteName: String,
        notificationCenter: NotificationCenter
    ) {
        let suiteName = "bridge-courier-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName, NotificationCenter())
    }

    /// Closure-injected harness around `BridgeCourierService`.
    @MainActor
    private final class Fixture {
        var bridgeOn = true
        var relaysConnected = true
        var myKey: Data? = Fixture.randomKey()
        var localPeers: [(peerID: PeerID, noiseKey: Data)] = []
        var held: [CourierEnvelope] = []
        var sealResult: CourierEnvelope?
        var deliverResult = true
        var openResult = true
        /// nil leaves the simulated relay confirmation in flight.
        var automaticPublishResult: Bool? = true

        private(set) var publishedEvents: [NostrEvent] = []
        private(set) var openedSubscriptions: [[String]] = []
        private(set) var openedWatches: [BridgeCourierService.DropWatch] = []
        private(set) var closedWatchKeys: [String] = []
        var closedSubscriptions: Int { closedWatchKeys.count }
        private(set) var openedEnvelopes: [CourierEnvelope] = []
        private(set) var delivered: [(envelope: CourierEnvelope, peer: PeerID)] = []
        private(set) var sealRequests: [(content: String, messageID: String, key: Data)] = []
        private(set) var heldCooldowns: [TimeInterval] = []
        private(set) var markedHeldEnvelopes: [CourierEnvelope] = []
        private(set) var scheduledTimers: [(delay: TimeInterval, fire: @MainActor () -> Void)] = []
        private(set) var pendingPublishCompletions: [@MainActor (Bool) -> Void] = []

        let service: BridgeCourierService
        private nonisolated let ownedSuiteName: String?

        init(
            now: @escaping () -> Date = Date.init,
            dedupStore: BridgeDropDedupStore? = nil,
            fileURL: URL? = nil,
            defaults: UserDefaults? = nil,
            notificationCenter: NotificationCenter? = nil
        ) {
            let resolvedDefaults: UserDefaults
            let ownedSuite: String?
            if let defaults {
                resolvedDefaults = defaults
                ownedSuite = nil
            } else {
                let suite = "bridge-courier-fixture-\(UUID().uuidString)"
                let isolated = UserDefaults(suiteName: suite)!
                isolated.removePersistentDomain(forName: suite)
                resolvedDefaults = isolated
                ownedSuite = suite
            }
            let resolvedCenter = notificationCenter ?? NotificationCenter()
            self.ownedSuiteName = ownedSuite
            let resolvedStore = dedupStore ?? fileURL.map {
                BridgeDropDedupStore(
                    fileURL: $0,
                    defaults: resolvedDefaults,
                    notificationCenter: resolvedCenter
                )
            }
            service = BridgeCourierService(
                now: now,
                dedupStore: resolvedStore,
                defaults: resolvedDefaults,
                notificationCenter: resolvedCenter
            )
            service.bridgeEnabled = { [weak self] in self?.bridgeOn ?? false }
            service.relaysConnected = { [weak self] in self?.relaysConnected ?? false }
            service.publishEvent = { [weak self] event, completion in
                guard let self else {
                    completion(false)
                    return
                }
                self.publishedEvents.append(event)
                if let result = self.automaticPublishResult {
                    completion(result)
                } else {
                    self.pendingPublishCompletions.append(completion)
                }
            }
            service.openSubscription = { [weak self] watch in
                self?.openedSubscriptions.append(watch.tagsHex)
                self?.openedWatches.append(watch)
            }
            service.closeSubscription = { [weak self] watch in self?.closedWatchKeys.append(watch.key) }
            service.myNoiseKey = { [weak self] in self?.myKey }
            service.localVerifiedPeers = { [weak self] in self?.localPeers ?? [] }
            service.sealEnvelope = { [weak self] content, messageID, key in
                self?.sealRequests.append((content, messageID, key))
                return self?.sealResult
            }
            service.openEnvelope = { [weak self] envelope in
                self?.openedEnvelopes.append(envelope)
                return self?.openResult ?? false
            }
            service.deliverToPeer = { [weak self] envelope, peer in
                self?.delivered.append((envelope, peer))
                return self?.deliverResult ?? false
            }
            service.heldEnvelopes = { [weak self] cooldown in
                self?.heldCooldowns.append(cooldown)
                return self?.held ?? []
            }
            service.markHeldEnvelopePublished = { [weak self] envelope in
                self?.markedHeldEnvelopes.append(envelope)
            }
            service.scheduleTimer = { [weak self] delay, fire in
                self?.scheduledTimers.append((delay, fire))
            }
        }

        deinit {
            if let ownedSuiteName {
                UserDefaults(suiteName: ownedSuiteName)?.removePersistentDomain(forName: ownedSuiteName)
            }
        }

        func resolveNextPublish(_ succeeded: Bool) {
            guard !pendingPublishCompletions.isEmpty else { return }
            pendingPublishCompletions.removeFirst()(succeeded)
        }

        static func randomKey() -> Data {
            Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        }
    }

    private func makeEnvelope(recipientKey: Data, ciphertext: Data = Data(repeating: 7, count: 64)) -> CourierEnvelope {
        CourierEnvelope(
            recipientTag: CourierEnvelope.recipientTag(
                noiseStaticKey: recipientKey,
                epochDay: CourierEnvelope.epochDay(for: Date())
            ),
            expiry: UInt64((Date().timeIntervalSince1970 + 3600) * 1000),
            ciphertext: ciphertext,
            copies: 1
        )
    }

    private func makeDropEvent(for envelope: CourierEnvelope) throws -> NostrEvent {
        let encoded = try #require(envelope.encode())
        let identity = try #require(BridgeCourierService.makeThrowawayIdentity())
        return try NostrProtocol.createCourierDropEvent(
            envelope: encoded,
            recipientTagHex: envelope.recipientTag.hexEncodedString(),
            expiresAt: Date(timeIntervalSince1970: TimeInterval(envelope.expiry) / 1000),
            senderIdentity: identity
        )
    }

    // MARK: - Sender role

    @Test func depositSealsAndPublishesOnce() throws {
        let fixture = Fixture()
        let recipientKey = Fixture.randomKey()
        fixture.sealResult = makeEnvelope(recipientKey: recipientKey)
        let messageID = UUID().uuidString

        fixture.service.depositDrop(content: "hello", messageID: messageID, recipientNoiseKey: recipientKey)
        fixture.service.depositDrop(content: "hello", messageID: messageID, recipientNoiseKey: recipientKey)

        #expect(fixture.sealRequests.count == 1)
        #expect(fixture.publishedEvents.count == 1)
        let event = try #require(fixture.publishedEvents.first)
        #expect(event.kind == NostrProtocol.EventKind.courierDrop.rawValue)
        #expect(event.isValidSignature())
        #expect(event.tags.contains { $0.count >= 2 && $0[0] == "x" && $0[1] == fixture.sealResult?.recipientTag.hexEncodedString() })
        #expect(event.tags.contains { $0.count >= 2 && $0[0] == "expiration" })
    }

    @Test func depositRequiresBridgeToggle() {
        let fixture = Fixture()
        fixture.bridgeOn = false
        let key = Fixture.randomKey()
        fixture.sealResult = makeEnvelope(recipientKey: key)

        fixture.service.depositDrop(content: "hi", messageID: UUID().uuidString, recipientNoiseKey: key)

        #expect(fixture.publishedEvents.isEmpty)
        #expect(fixture.sealRequests.isEmpty)
    }

    @Test func missingRelayPublisherDoesNotConsumeDurableDedupSlot() {
        let fixture = Fixture()
        let key = Fixture.randomKey()
        fixture.sealResult = makeEnvelope(recipientKey: key)
        fixture.service.publishEvent = nil
        let messageID = UUID().uuidString
        var results: [Bool] = []

        fixture.service.depositDrop(content: "retry", messageID: messageID, recipientNoiseKey: key) { results.append($0) }
        fixture.service.depositDrop(content: "retry", messageID: messageID, recipientNoiseKey: key) { results.append($0) }
        #expect(fixture.sealRequests.count == 2)
        #expect(fixture.publishedEvents.isEmpty)
        #expect(results == [false, false])
    }

    @Test func relayRejectionDoesNotPersistDedupAndRetryCanSucceed() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let key = Fixture.randomKey()
        let messageID = UUID().uuidString

        let failed = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        failed.sealResult = makeEnvelope(recipientKey: key)
        failed.automaticPublishResult = false
        var failedResults: [Bool] = []
        failed.service.depositDrop(content: "retry", messageID: messageID, recipientNoiseKey: key) {
            failedResults.append($0)
        }
        failed.service.flushDedupSnapshot()
        #expect(failedResults == [false])
        #expect(failed.publishedEvents.count == 1)

        // A relaunch over the failed attempt must be allowed to send again.
        let retry = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        retry.sealResult = makeEnvelope(recipientKey: key)
        var retryResults: [Bool] = []
        retry.service.depositDrop(content: "retry", messageID: messageID, recipientNoiseKey: key) {
            retryResults.append($0)
        }
        retry.service.flushDedupSnapshot()
        #expect(retryResults == [true])
        #expect(retry.publishedEvents.count == 1)

        // Only confirmed relay acceptance consumes durable dedup.
        let confirmed = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        confirmed.sealResult = makeEnvelope(recipientKey: key)
        confirmed.service.depositDrop(content: "retry", messageID: messageID, recipientNoiseKey: key)
        #expect(confirmed.publishedEvents.isEmpty)
        #expect(confirmed.sealRequests.isEmpty)
    }

    @Test func sameMessageIDIsScopedByRecipientAcrossRejectedActiveAndPersistedState() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let rejectedKey = Fixture.randomKey()
        let firstKey = Fixture.randomKey()
        let secondKey = Fixture.randomKey()
        let thirdKey = Fixture.randomKey()
        let messageID = "recipient-scoped-collision"

        let fixture = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        fixture.sealResult = makeEnvelope(
            recipientKey: rejectedKey,
            ciphertext: Data(
                repeating: 7,
                count: BridgeCourierService.Limits.maxDropEnvelopeBytes + 1
            )
        )
        var rejectedResults: [Bool] = []
        fixture.service.depositDrop(
            content: "rejected",
            messageID: messageID,
            recipientNoiseKey: rejectedKey
        ) { rejectedResults.append($0) }
        #expect(rejectedResults == [false])

        fixture.sealResult = makeEnvelope(recipientKey: firstKey)
        fixture.automaticPublishResult = nil
        var firstResults: [Bool] = []
        var secondResults: [Bool] = []
        var duplicateFirstResults: [Bool] = []
        fixture.service.depositDrop(
            content: "first",
            messageID: messageID,
            recipientNoiseKey: firstKey
        ) { firstResults.append($0) }
        fixture.service.depositDrop(
            content: "second",
            messageID: messageID,
            recipientNoiseKey: secondKey
        ) { secondResults.append($0) }
        fixture.service.depositDrop(
            content: "first duplicate",
            messageID: messageID,
            recipientNoiseKey: firstKey
        ) { duplicateFirstResults.append($0) }

        #expect(fixture.publishedEvents.count == 2)
        #expect(fixture.pendingPublishCompletions.count == 2)
        #expect(duplicateFirstResults == [false])
        #expect(firstResults.isEmpty)
        #expect(secondResults.isEmpty)

        fixture.resolveNextPublish(true)
        fixture.resolveNextPublish(true)
        #expect(firstResults == [true])
        #expect(secondResults == [true])
        fixture.service.flushDedupSnapshot()

        let relaunched = Fixture(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        relaunched.sealResult = makeEnvelope(recipientKey: thirdKey)
        var relaunchResults: [Bool] = []
        relaunched.service.depositDrop(
            content: "first",
            messageID: messageID,
            recipientNoiseKey: firstKey
        ) { relaunchResults.append($0) }
        relaunched.service.depositDrop(
            content: "second",
            messageID: messageID,
            recipientNoiseKey: secondKey
        ) { relaunchResults.append($0) }
        relaunched.service.depositDrop(
            content: "third",
            messageID: messageID,
            recipientNoiseKey: thirdKey
        ) { relaunchResults.append($0) }

        #expect(relaunchResults == [false, false, true])
        #expect(relaunched.sealRequests.count == 1)
        #expect(relaunched.sealRequests.first?.key == thirdKey)
        #expect(relaunched.publishedEvents.count == 1)
    }

    @Test func legacyPublishedMessageIDIsWildcardUntilItsOriginalExpiry() {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        var date = Date()
        let messageID = "legacy-wildcard"
        let recipientKey = Fixture.randomKey()
        let store = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        store.save(BridgeDropDedupStore.Snapshot(
            publishedDropKeys: [messageID: date],
            seenDropEventIDs: [:]
        ))

        let fixture = Fixture(
            now: { date },
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        )
        fixture.sealResult = makeEnvelope(recipientKey: recipientKey)
        var results: [Bool] = []
        fixture.service.depositDrop(
            content: "legacy",
            messageID: messageID,
            recipientNoiseKey: recipientKey
        ) { results.append($0) }
        #expect(results == [false])
        #expect(fixture.sealRequests.isEmpty)

        date = date.addingTimeInterval(CourierEnvelope.maxLifetimeSeconds + 1)
        fixture.service.depositDrop(
            content: "after expiry",
            messageID: messageID,
            recipientNoiseKey: recipientKey
        ) { results.append($0) }
        #expect(results == [false, true])
        #expect(fixture.publishedEvents.count == 1)
        fixture.service.flushDedupSnapshot()

        let snapshot = BridgeDropDedupStore(
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter
        ).load()
        #expect(snapshot.publishedDropKeys[messageID] == nil)
        #expect(snapshot.publishedDropKeys.count == 1)
    }

    @Test func panicWipeInvalidatesInFlightPublishCompletion() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let key = Fixture.randomKey()
        let messageID = UUID().uuidString
        let fixture = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        fixture.sealResult = makeEnvelope(recipientKey: key)
        fixture.automaticPublishResult = nil
        var results: [Bool] = []

        fixture.service.depositDrop(content: "in flight", messageID: messageID, recipientNoiseKey: key) {
            results.append($0)
        }
        let staleCompletion = try #require(fixture.pendingPublishCompletions.first)
        fixture.service.wipe()
        #expect(results == [false])

        // The pre-wipe relay completion cannot resurrect durable dedup or
        // complete the caller a second time.
        staleCompletion(true)
        fixture.service.flushDedupSnapshot()
        #expect(results == [false])

        let relaunched = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        relaunched.sealResult = makeEnvelope(recipientKey: key)
        relaunched.service.depositDrop(content: "retry", messageID: messageID, recipientNoiseKey: key)
        #expect(relaunched.publishedEvents.count == 1)
    }

    @Test func bridgeDisableCancelsPendingAndInFlightPublishes() throws {
        let fixture = Fixture()
        let key = Fixture.randomKey()
        fixture.sealResult = makeEnvelope(recipientKey: key)
        fixture.automaticPublishResult = nil
        var results: [Bool] = []

        fixture.service.depositDrop(content: "in flight", messageID: "in-flight", recipientNoiseKey: key) {
            results.append($0)
        }
        let staleCompletion = try #require(fixture.pendingPublishCompletions.first)

        fixture.relaysConnected = false
        fixture.service.depositDrop(content: "pending", messageID: "pending", recipientNoiseKey: key) {
            results.append($0)
        }
        #expect(fixture.service.pendingDrops.count == 1)

        fixture.bridgeOn = false
        fixture.service.refresh()
        #expect(results == [false, false])
        #expect(fixture.service.pendingDrops.isEmpty)

        staleCompletion(true)
        #expect(results == [false, false])
    }

    @Test func depositQueuesWithoutRelaysAndFlushesOnReconnect() {
        let fixture = Fixture()
        fixture.relaysConnected = false
        let key = Fixture.randomKey()
        fixture.sealResult = makeEnvelope(recipientKey: key)

        fixture.service.depositDrop(content: "later", messageID: UUID().uuidString, recipientNoiseKey: key)
        #expect(fixture.publishedEvents.isEmpty)
        #expect(fixture.service.pendingDrops.count == 1)

        fixture.relaysConnected = true
        fixture.service.flushPendingDrops()
        #expect(fixture.publishedEvents.count == 1)
        #expect(fixture.service.pendingDrops.isEmpty)
    }

    @Test("A drop that still waits for a relay is not published after a block or a clear", arguments: [true, false])
    func withdrawnMessageCancelsItsQueuedDrop(byBlock: Bool) {
        let fixture = Fixture()
        fixture.relaysConnected = false
        let key = Fixture.randomKey()
        let recipient = PeerID(hexData: key)
        fixture.sealResult = makeEnvelope(recipientKey: key)
        let router = MessageRouter(
            transports: [MockTransport()],
            courierDirectory: CourierDirectory(
                noiseKey: { $0 == recipient ? key : nil },
                isTrustedCourier: { _ in false }
            )
        )
        router.bridgeCourierDeposit = { content, messageID, recipientKey, completion in
            fixture.service.depositDrop(
                content: content,
                messageID: messageID,
                recipientNoiseKey: recipientKey,
                completion: completion
            )
        }
        router.cancelQueuedBridgeDeposit = { messageID, recipientKey in
            fixture.service.cancelQueuedDrop(messageID: messageID, recipientNoiseKey: recipientKey)
        }
        var isBlocked = false
        router.isRecipientBlocked = { _ in isBlocked }
        var dropped: [String] = []
        router.onMessageDropped = { messageID, _ in dropped.append(messageID) }

        router.sendPrivate("secret", to: recipient, recipientNickname: "Mallory", messageID: "queued-drop")
        #expect(fixture.service.pendingDrops.count == 1)

        if byBlock {
            isBlocked = true
            router.dropMessagesToBlockedPeers()
            #expect(dropped == ["queued-drop"])
        } else {
            router.markDelivered(["queued-drop"], for: [recipient])
        }

        fixture.relaysConnected = true
        fixture.service.flushPendingDrops()
        #expect(fixture.publishedEvents.isEmpty)
    }

    @Test func evictedPendingDropStaysRetryable() {
        // Regression: a drop queued while relays are down but then evicted
        // (oldest-out at capacity) before it ever published must release its
        // sender-side dedup slot, or the router marks it "carried" and can
        // never re-deposit it.
        let fixture = Fixture()
        fixture.relaysConnected = false
        let key = Fixture.randomKey()
        fixture.sealResult = makeEnvelope(recipientKey: key)

        let firstID = UUID().uuidString
        var firstResults: [Bool] = []
        fixture.service.depositDrop(content: "0", messageID: firstID, recipientNoiseKey: key) { firstResults.append($0) }
        // Fill past capacity so the first drop is evicted.
        for i in 1...BridgeCourierService.Limits.maxPendingDrops {
            fixture.service.depositDrop(content: "\(i)", messageID: UUID().uuidString, recipientNoiseKey: key)
        }
        #expect(fixture.service.pendingDrops.count == BridgeCourierService.Limits.maxPendingDrops)
        #expect(firstResults == [false])

        // The evicted first drop is deposit-able again (slot released).
        let sealCountBeforeRetry = fixture.sealRequests.count
        fixture.service.depositDrop(content: "0-retry", messageID: firstID, recipientNoiseKey: key)
        #expect(fixture.sealRequests.count == sealCountBeforeRetry + 1)
        #expect(fixture.service.pendingDrops.count == BridgeCourierService.Limits.maxPendingDrops)
    }

    @Test func oversizeDropConsumesSlotInsteadOfChurning() {
        // An envelope that encodes over the size cap fails identically on
        // every attempt; the dedup slot must be consumed so the retry sweep
        // doesn't re-run Noise sealing forever.
        let fixture = Fixture()
        let key = Fixture.randomKey()
        fixture.sealResult = makeEnvelope(
            recipientKey: key,
            ciphertext: Data(repeating: 7, count: BridgeCourierService.Limits.maxDropEnvelopeBytes + 1)
        )
        let messageID = UUID().uuidString
        var results: [Bool] = []

        fixture.service.depositDrop(content: "big", messageID: messageID, recipientNoiseKey: key) { results.append($0) }
        #expect(fixture.publishedEvents.isEmpty)

        // The retry sweep must not seal the same payload again.
        fixture.service.depositDrop(content: "big", messageID: messageID, recipientNoiseKey: key) { results.append($0) }
        #expect(fixture.sealRequests.count == 1)
        #expect(results == [false, false])
    }

    @Test func rejectedOversizeDropKeysExpireAndStayBounded() {
        var date = Date(timeIntervalSince1970: 1_750_000_000)
        let fixture = Fixture(now: { date })
        let key = Fixture.randomKey()
        fixture.sealResult = makeEnvelope(
            recipientKey: key,
            ciphertext: Data(repeating: 7, count: BridgeCourierService.Limits.maxDropEnvelopeBytes + 1)
        )

        let firstID = "oversize-0"
        fixture.service.depositDrop(content: "big", messageID: firstID, recipientNoiseKey: key)
        for index in 1...BridgeCourierService.Limits.maxTrackedIDs {
            date = date.addingTimeInterval(1)
            fixture.service.depositDrop(content: "big", messageID: "oversize-\(index)", recipientNoiseKey: key)
        }
        let afterCapacityFill = fixture.sealRequests.count
        date = date.addingTimeInterval(1)
        fixture.service.depositDrop(content: "big", messageID: firstID, recipientNoiseKey: key)
        #expect(fixture.sealRequests.count == afterCapacityFill + 1)

        let newestID = "oversize-\(BridgeCourierService.Limits.maxTrackedIDs)"
        let beforeExpiry = fixture.sealRequests.count
        fixture.service.depositDrop(content: "big", messageID: newestID, recipientNoiseKey: key)
        #expect(fixture.sealRequests.count == beforeExpiry)

        date = date.addingTimeInterval(CourierEnvelope.maxLifetimeSeconds + 1)
        fixture.service.depositDrop(content: "big", messageID: newestID, recipientNoiseKey: key)
        #expect(fixture.sealRequests.count == beforeExpiry + 1)
    }

    @Test func publishedDropDedupSurvivesRelaunch() throws {
        // Regression (field-verified amplification storm): the outbox that
        // drives re-deposits is persisted, but the sender-side drop dedup was
        // in-memory only — every relaunch republished the same undelivered
        // message as a fresh drop, and relays hold each for 24h.
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let recipientKey = Fixture.randomKey()
        let messageID = UUID().uuidString

        let fixture = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        fixture.sealResult = makeEnvelope(recipientKey: recipientKey)
        var publishResults: [Bool] = []
        fixture.service.depositDrop(content: "hello", messageID: messageID, recipientNoiseKey: recipientKey) { publishResults.append($0) }
        #expect(fixture.publishedEvents.count == 1)
        #expect(publishResults == [true])
        // Persistence is coalesced; a real launch flushes within a second or
        // on backgrounding — tests flush explicitly.
        fixture.service.flushDedupSnapshot()

        // "Relaunch": a fresh service over the same store must refuse to
        // publish the same message ID again (before even re-sealing it).
        let relaunched = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        relaunched.sealResult = makeEnvelope(recipientKey: recipientKey)
        var relaunchResults: [Bool] = []
        relaunched.service.depositDrop(content: "hello", messageID: messageID, recipientNoiseKey: recipientKey) { relaunchResults.append($0) }
        #expect(relaunched.publishedEvents.isEmpty)
        #expect(relaunched.sealRequests.isEmpty)
        #expect(relaunchResults == [false])
    }

    @Test func seenDropEventDedupSurvivesRelaunch() throws {
        // Same storm, gateway side: relays redeliver the whole 24h drop
        // backlog on every launch; a relaunch must not re-open (and re-ack)
        // events it already handled.
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }

        let fixture = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let myKey = try #require(fixture.myKey)
        fixture.service.refresh()
        let event = try makeDropEvent(for: makeEnvelope(recipientKey: myKey))
        fixture.service.handleDropEvent(event)
        #expect(fixture.openedEnvelopes.count == 1)
        fixture.service.flushDedupSnapshot()

        let relaunched = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        relaunched.myKey = myKey
        relaunched.service.refresh()
        relaunched.service.handleDropEvent(event)
        #expect(relaunched.openedEnvelopes.isEmpty)
    }

    @Test func handledDropsStayHandledAfterRelaunchWithHistoryOff() throws {
        // The bridge stays on in Everyday Mode with local history off, and
        // relays send the 24h backlog again on every launch. A relaunch must
        // not open our own old drops again or hand old drops to mesh peers.
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: notificationCenter)
        let peer = (peerID: PeerID(str: "aabbccdd00112233"), noiseKey: Fixture.randomKey())

        let fixture = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let myKey = try #require(fixture.myKey)
        fixture.localPeers = [peer]
        fixture.service.refresh()
        let ownDrop = try makeDropEvent(for: makeEnvelope(recipientKey: myKey))
        let peerDrop = try makeDropEvent(for: makeEnvelope(recipientKey: peer.noiseKey))
        fixture.service.handleDropEvent(ownDrop)
        fixture.service.handleDropEvent(peerDrop)
        #expect(fixture.openedEnvelopes.count == 1)
        #expect(fixture.delivered.count == 1)
        fixture.service.flushDedupSnapshot()

        let relaunched = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        relaunched.myKey = myKey
        relaunched.localPeers = [peer]
        relaunched.service.refresh()
        relaunched.service.handleDropEvent(ownDrop)
        relaunched.service.handleDropEvent(peerDrop)
        #expect(relaunched.openedEnvelopes.isEmpty)
        #expect(relaunched.delivered.isEmpty)
    }

    @Test func offlineQueuedDropStaysRedepositableAfterRelaunch() throws {
        // A deposit made while relays are down only joins the in-memory
        // pending queue. Its dedup key must NOT be durable yet: if the app is
        // killed before relays connect, the relaunch loses the queued drop —
        // a persisted key would then block every 120s re-deposit for 24h and
        // the message would silently never reach a relay.
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let recipientKey = Fixture.randomKey()
        let messageID = UUID().uuidString

        let fixture = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        fixture.relaysConnected = false
        fixture.sealResult = makeEnvelope(recipientKey: recipientKey)
        fixture.service.depositDrop(content: "later", messageID: messageID, recipientNoiseKey: recipientKey)
        #expect(fixture.publishedEvents.isEmpty)
        // Even a flush while the drop is still pending must exclude its key.
        fixture.service.flushDedupSnapshot()

        // "App killed before relays connected": pendingDrops were memory-only.
        let relaunched = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        relaunched.sealResult = makeEnvelope(recipientKey: recipientKey)
        relaunched.service.depositDrop(content: "later", messageID: messageID, recipientNoiseKey: recipientKey)
        #expect(relaunched.publishedEvents.count == 1)
    }

    @Test func publishedPendingDropBecomesDurableAfterFlush() throws {
        // Counterpart: once the queued drop actually publishes on reconnect,
        // its key becomes durable and a relaunch must not republish.
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let recipientKey = Fixture.randomKey()
        let messageID = UUID().uuidString

        let fixture = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        fixture.relaysConnected = false
        fixture.sealResult = makeEnvelope(recipientKey: recipientKey)
        fixture.service.depositDrop(content: "later", messageID: messageID, recipientNoiseKey: recipientKey)
        fixture.relaysConnected = true
        fixture.service.flushPendingDrops()
        #expect(fixture.publishedEvents.count == 1)
        fixture.service.flushDedupSnapshot()

        let relaunched = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        relaunched.sealResult = makeEnvelope(recipientKey: recipientKey)
        var relaunchResults: [Bool] = []
        relaunched.service.depositDrop(content: "later", messageID: messageID, recipientNoiseKey: recipientKey) { relaunchResults.append($0) }
        #expect(relaunched.publishedEvents.isEmpty)
        #expect(relaunchResults == [false])
    }

    @Test func failedGatewayHandoffReleasesSeenSlot() throws {
        // A gateway's deliverToPeer handoff is best-effort: when it fails
        // (the peer walked away between relay fetch and mesh send), the drop
        // event must stay retryable — for a single-gateway mesh island this
        // gateway is the recipient's only carrier.
        let fixture = Fixture()
        let peerKey = Fixture.randomKey()
        let peer = PeerID(str: "aabbccdd00112233")
        fixture.localPeers = [(peer, peerKey)]
        fixture.service.refresh()
        let event = try makeDropEvent(for: makeEnvelope(recipientKey: peerKey))

        fixture.deliverResult = false
        fixture.service.handleDropEvent(event)
        #expect(fixture.delivered.count == 1)

        // Redelivery (relaunch/backlog re-fetch) retries the handoff …
        fixture.deliverResult = true
        fixture.service.handleDropEvent(event)
        #expect(fixture.delivered.count == 2)

        // … and a successful handoff consumes the event for good.
        fixture.service.handleDropEvent(event)
        #expect(fixture.delivered.count == 2)
    }

    @Test func staleWatchSetDeliveryIsNotConsumedBeforePeerBecomesCurrent() throws {
        let fixture = Fixture()
        let peerKey = Fixture.randomKey()
        let peer = PeerID(str: "aabbccdd00112233")
        let event = try makeDropEvent(for: makeEnvelope(recipientKey: peerKey))

        // A callback from the previous relay subscription can land after its
        // peer was removed from the bounded watch set. Ignore it without
        // poisoning the persistent event-ID dedup record.
        fixture.service.refresh()
        fixture.service.handleDropEvent(event)
        #expect(fixture.delivered.isEmpty)

        fixture.localPeers = [(peer, peerKey)]
        fixture.service.refresh()
        fixture.service.handleDropEvent(event)
        #expect(fixture.delivered.count == 1)

        // Once the current peer's physical handoff succeeds, normal durable
        // dedup applies.
        fixture.service.handleDropEvent(event)
        #expect(fixture.delivered.count == 1)
    }

    @Test func distinctDropsUseDistinctThrowawayKeys() {
        let fixture = Fixture()
        let keyA = Fixture.randomKey()
        let keyB = Fixture.randomKey()
        fixture.sealResult = makeEnvelope(recipientKey: keyA)
        fixture.service.depositDrop(content: "a", messageID: UUID().uuidString, recipientNoiseKey: keyA)
        fixture.sealResult = makeEnvelope(recipientKey: keyB)
        fixture.service.depositDrop(content: "b", messageID: UUID().uuidString, recipientNoiseKey: keyB)

        #expect(fixture.publishedEvents.count == 2)
        #expect(fixture.publishedEvents[0].pubkey != fixture.publishedEvents[1].pubkey)
    }

    @Test func bridgingPublishesHeldEnvelopesWithCooldown() {
        let fixture = Fixture()
        fixture.held = [makeEnvelope(recipientKey: Fixture.randomKey())]

        fixture.service.publishHeldEnvelopes()

        #expect(fixture.publishedEvents.count == 1)
        #expect(fixture.heldCooldowns == [BridgeCourierService.Limits.heldEnvelopePublishCooldown])
        #expect(fixture.markedHeldEnvelopes == fixture.held)
    }

    @Test func rejectedHeldPublishDoesNotStartCooldown() {
        let fixture = Fixture()
        fixture.automaticPublishResult = false
        fixture.held = [makeEnvelope(recipientKey: Fixture.randomKey())]

        fixture.service.publishHeldEnvelopes()

        #expect(fixture.publishedEvents.count == 1)
        #expect(fixture.markedHeldEnvelopes.isEmpty)
    }

    @Test func heldPublishIsSingleFlightAndRetryableAfterRejection() {
        let fixture = Fixture()
        fixture.automaticPublishResult = nil
        fixture.held = [makeEnvelope(recipientKey: Fixture.randomKey())]

        fixture.service.publishHeldEnvelopes()
        fixture.service.publishHeldEnvelopes()
        #expect(fixture.publishedEvents.count == 1)

        fixture.resolveNextPublish(false)
        fixture.service.publishHeldEnvelopes()
        #expect(fixture.publishedEvents.count == 2)
        #expect(fixture.markedHeldEnvelopes.isEmpty)

        fixture.resolveNextPublish(true)
        #expect(fixture.markedHeldEnvelopes == fixture.held)
    }

    @Test func failedHeldPublishGetsOneMoreTryWithoutARefresh() throws {
        let fixture = Fixture()
        fixture.automaticPublishResult = false
        let failed = makeEnvelope(recipientKey: Fixture.randomKey())
        fixture.held = [failed]

        fixture.service.publishHeldEnvelopes()
        #expect(fixture.publishedEvents.count == 1)
        let retry = try #require(fixture.scheduledTimers.last)
        #expect(retry.delay == BridgeCourierService.Limits.heldDropRetrySeconds)

        // The second try sends only the envelope that failed.
        fixture.held.append(makeEnvelope(
            recipientKey: Fixture.randomKey(),
            ciphertext: Data(repeating: 8, count: 64)
        ))
        retry.fire()
        #expect(fixture.publishedEvents.count == 2)
        #expect(fixture.publishedEvents.last?.content == failed.encode()?.base64EncodedString())
        // It opens no watch, and its own failure plans no third try.
        #expect(fixture.openedWatches.isEmpty)
        #expect(fixture.scheduledTimers.count == 1)
    }

    @Test func heldRetrySendsNothingWhileRelaysAreDown() throws {
        let fixture = Fixture()
        fixture.automaticPublishResult = false
        fixture.held = [makeEnvelope(recipientKey: Fixture.randomKey())]
        fixture.service.publishHeldEnvelopes()
        let retry = try #require(fixture.scheduledTimers.last)

        fixture.relaysConnected = false
        retry.fire()
        #expect(fixture.publishedEvents.count == 1)
        #expect(fixture.scheduledTimers.count == 1)
    }

    @Test func bridgeDisableCancelsTheHeldRetry() throws {
        let fixture = Fixture()
        fixture.automaticPublishResult = false
        fixture.held = [makeEnvelope(recipientKey: Fixture.randomKey())]
        fixture.service.publishHeldEnvelopes()
        let retry = try #require(fixture.scheduledTimers.last)

        fixture.bridgeOn = false
        fixture.service.refresh()
        fixture.bridgeOn = true
        retry.fire()
        #expect(fixture.publishedEvents.count == 1)
    }

    @Test func bridgeDisableInvalidatesHeldPublishOperation() throws {
        let fixture = Fixture()
        fixture.automaticPublishResult = nil
        fixture.held = [makeEnvelope(recipientKey: Fixture.randomKey())]

        fixture.service.publishHeldEnvelopes()
        let staleCompletion = try #require(fixture.pendingPublishCompletions.first)
        fixture.bridgeOn = false
        fixture.service.refresh()
        staleCompletion(true)

        #expect(fixture.markedHeldEnvelopes.isEmpty)
    }

    // MARK: - Subscription management

    private static func tagHex(_ key: Data, day: UInt32) -> String {
        CourierEnvelope.recipientTag(noiseStaticKey: key, epochDay: day).hexEncodedString()
    }

    @Test func refreshSubscribesOwnTagsOfYesterdayAndTodayInSeparateWatches() throws {
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let today = CourierEnvelope.epochDay(for: date)
        let fixture = Fixture(now: { date })
        fixture.service.refresh()

        let myKey = try #require(fixture.myKey)
        #expect(BridgeCourierService.watchedDays(around: date) == [today - 1, today])
        #expect(fixture.openedWatches.map(\.key) == ["own-\(today - 1)", "own-\(today)"])
        #expect(fixture.openedSubscriptions == [
            [Self.tagHex(myKey, day: today - 1)],
            [Self.tagHex(myKey, day: today)]
        ])
        #expect(fixture.service.myTagsHex == Set(fixture.openedSubscriptions.joined()))
        // The relay sees a subscription ID made from the token, not the key.
        #expect(Set(fixture.openedWatches.map(\.token)).count == 2)
        // It also sees `since`. That value follows from the watched day alone,
        // so it is the same on every device and does not tell a relay that
        // two connections opened at the same moment belong together.
        #expect(fixture.openedWatches.map(\.since) == [today - 1, today].map {
            Date(timeIntervalSince1970: TimeInterval($0) * 86_400 - BridgeCourierService.Limits.watchSinceSlackSeconds)
        })
    }

    @Test func refreshWatchesLocalVerifiedPeersApartFromOwnTags() throws {
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let today = CourierEnvelope.epochDay(for: date)
        let fixture = Fixture(now: { date })
        let peerKeys = [Fixture.randomKey(), Fixture.randomKey()]
        fixture.localPeers = [
            (PeerID(str: "aabbccdd00112233"), peerKeys[0]),
            (PeerID(str: "aabbccdd00112244"), peerKeys[1])
        ]

        fixture.service.refresh()

        let myKey = try #require(fixture.myKey)
        #expect(fixture.openedWatches.map(\.key) == [
            "own-\(today - 1)", "own-\(today)", "watch-\(today - 1)", "watch-\(today)"
        ])
        #expect(fixture.openedSubscriptions == [
            [Self.tagHex(myKey, day: today - 1)],
            [Self.tagHex(myKey, day: today)],
            peerKeys.map { Self.tagHex($0, day: today - 1) }.sorted(),
            peerKeys.map { Self.tagHex($0, day: today) }.sorted()
        ])
    }

    @Test func refreshDoesNotResubscribeAnUnchangedWatch() {
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let fixture = Fixture(now: { date })
        fixture.service.refresh()
        fixture.service.refresh()

        #expect(fixture.openedSubscriptions.count == 2)
        #expect(fixture.closedSubscriptions == 0)
    }

    @Test func refreshClosesEveryWatchWhenBridgeOff() {
        let fixture = Fixture()
        fixture.service.refresh()
        #expect(fixture.openedSubscriptions.count == 2)

        fixture.bridgeOn = false
        fixture.service.refresh()
        #expect(fixture.closedSubscriptions == 2)
    }

    @Test func dayChangeClosesTheOldestDayAndOpensTheNewOneWithoutTouchingTheOther() {
        var date = Date(timeIntervalSince1970: 1_750_000_000)
        let firstDay = CourierEnvelope.epochDay(for: date)
        let fixture = Fixture(now: { date })
        fixture.service.refresh()

        date = date.addingTimeInterval(86_400)
        fixture.service.refresh()

        // The watch for the day in the middle keeps its subscription, and so
        // its connection: it is not asked for again next to the new day's tag.
        #expect(fixture.closedWatchKeys == ["own-\(firstDay - 1)"])
        #expect(fixture.openedWatches.map(\.key) == [
            "own-\(firstDay - 1)", "own-\(firstDay)", "own-\(firstDay + 1)"
        ])
    }

    @Test func refreshTimerFiresOneSecondIntoTheNextUTCDay() throws {
        // Ten minutes before the UTC day changes.
        var date = Date(timeIntervalSince1970: 20_000 * 86_400 - 600)
        let fixture = Fixture(now: { date })
        fixture.service.refresh()
        #expect(fixture.openedWatches.map(\.key) == ["own-19998", "own-19999"])

        let dayChange = try #require(fixture.scheduledTimers.last)
        #expect(dayChange.delay == 601)
        date = date.addingTimeInterval(601)
        dayChange.fire()

        #expect(fixture.closedWatchKeys == ["own-19998"])
        #expect(fixture.openedWatches.map(\.key) == ["own-19998", "own-19999", "own-20000"])
        // Far from the next day change, the periodic refresh is the next timer.
        #expect(fixture.scheduledTimers.last?.delay == BridgeCourierService.Limits.refreshIntervalSeconds)
    }

    @Test func announceDebounceSchedulesTrailingRefreshForPeersLearnedInsideWindow() throws {
        var date = Date(timeIntervalSince1970: 1_750_000_000)
        let fixture = Fixture(now: { date })

        // Leading edge opens the own-tag watches (yesterday, today) immediately.
        fixture.service.refreshAfterVerifiedAnnounce()
        #expect(fixture.openedSubscriptions.count == 2)

        // A second peer learned inside the debounce window must not wait for
        // the 30-minute periodic timer.
        date = date.addingTimeInterval(10)
        fixture.localPeers = [(PeerID(str: "aabbccdd00112233"), Fixture.randomKey())]
        fixture.service.refreshAfterVerifiedAnnounce()
        fixture.service.refreshAfterVerifiedAnnounce() // coalesces, not a second timer

        let trailingTimers = fixture.scheduledTimers.filter { $0.delay < 100 }
        #expect(trailingTimers.count == 1)
        let trailing = try #require(trailingTimers.first)
        #expect(trailing.delay == 50)
        date = date.addingTimeInterval(50)
        trailing.fire()

        // The peer's two day-tags open two more watches. The own-tag watches
        // did not change and are not asked for again.
        #expect(fixture.openedSubscriptions.count == 4)
        #expect(fixture.openedWatches.suffix(2).allSatisfy { $0.key.hasPrefix("watch-") && $0.tagsHex.count == 1 })
    }

    // MARK: - Drop connections

    @Test func dropConnectionsCloseOnlyAfterTheLastPublishReportsBack() throws {
        let fixture = Fixture()
        var closes = 0
        fixture.service.closeDropConnections = { closes += 1 }
        fixture.automaticPublishResult = nil
        for messageID in ["m-1", "m-2"] {
            let recipientKey = Fixture.randomKey()
            fixture.sealResult = makeEnvelope(recipientKey: recipientKey)
            fixture.service.depositDrop(content: "hello", messageID: messageID, recipientNoiseKey: recipientKey)
        }
        #expect(fixture.publishedEvents.count == 2)

        // One relay answer is still outstanding: nothing is scheduled.
        fixture.resolveNextPublish(true)
        #expect(fixture.scheduledTimers.isEmpty)

        fixture.resolveNextPublish(true)
        let linger = try #require(fixture.scheduledTimers.last)
        #expect(fixture.scheduledTimers.count == 1)
        #expect(linger.delay == BridgeCourierService.Limits.dropConnectionLingerSeconds)
        #expect(closes == 0)
        linger.fire()
        #expect(closes == 1)
    }

    @Test func failedPublishKeepsTheDropConnectionsOpenForItsRetry() throws {
        var date = Date(timeIntervalSince1970: 1_750_000_000)
        let fixture = Fixture(now: { date })
        var closes = 0
        fixture.service.closeDropConnections = { closes += 1 }
        fixture.automaticPublishResult = nil
        let recipientKey = Fixture.randomKey()
        fixture.sealResult = makeEnvelope(recipientKey: recipientKey)

        // No relay accepted the drop, for example because the relays took
        // too long to connect.
        fixture.service.depositDrop(content: "hello", messageID: "m-1", recipientNoiseKey: recipientKey)
        fixture.resolveNextPublish(false)
        let retryWindow = try #require(fixture.scheduledTimers.last)
        #expect(retryWindow.delay == BridgeCourierService.Limits.failedDropRetryWindowSeconds)

        // The owner deposits it again two minutes later, as the message
        // router's sweep does, and a relay accepts it.
        date = date.addingTimeInterval(120)
        fixture.service.depositDrop(content: "hello", messageID: "m-1", recipientNoiseKey: recipientKey)
        #expect(fixture.publishedEvents.count == 2)
        fixture.resolveNextPublish(true)

        // The connections were still open for it, and close when the window ends.
        let afterRetry = try #require(fixture.scheduledTimers.last)
        #expect(afterRetry.delay == BridgeCourierService.Limits.failedDropRetryWindowSeconds - 120)
        retryWindow.fire()
        #expect(closes == 0)
        afterRetry.fire()
        #expect(closes == 1)
    }

    @Test func dropPublishedDuringTheLingerKeepsTheConnectionsOpen() throws {
        let fixture = Fixture()
        var closes = 0
        fixture.service.closeDropConnections = { closes += 1 }
        fixture.automaticPublishResult = nil
        func deposit(_ messageID: String) {
            let recipientKey = Fixture.randomKey()
            fixture.sealResult = makeEnvelope(recipientKey: recipientKey)
            fixture.service.depositDrop(content: "hello", messageID: messageID, recipientNoiseKey: recipientKey)
        }

        deposit("m-1")
        fixture.resolveNextPublish(true)
        let firstLinger = try #require(fixture.scheduledTimers.last)

        // A second drop goes out before the linger ends.
        deposit("m-2")
        firstLinger.fire()
        #expect(closes == 0)

        fixture.resolveNextPublish(true)
        let secondLinger = try #require(fixture.scheduledTimers.last)
        // The first timer is stale by now, whenever it fires.
        firstLinger.fire()
        #expect(closes == 0)
        secondLinger.fire()
        #expect(closes == 1)
    }

    @Test func bridgeDisableClosesTheDropConnections() throws {
        let fixture = Fixture()
        var closes = 0
        // As the relay manager does: a close reports the sends in flight.
        fixture.service.closeDropConnections = { [weak fixture] in
            closes += 1
            fixture?.resolveNextPublish(false)
        }
        fixture.automaticPublishResult = nil
        var results: [Bool] = []
        func deposit(_ messageID: String) {
            let recipientKey = Fixture.randomKey()
            fixture.sealResult = makeEnvelope(recipientKey: recipientKey)
            fixture.service.depositDrop(content: "hello", messageID: messageID, recipientNoiseKey: recipientKey) {
                results.append($0)
            }
        }

        deposit("m-1")
        fixture.bridgeOn = false
        fixture.service.refresh()
        #expect(closes == 1)
        // The sender hears about the cancelled drop once.
        #expect(results == [false])

        // The cancelled drop does not count as a failed publish: the next
        // drop keeps its connections open for the short linger only.
        fixture.bridgeOn = true
        fixture.automaticPublishResult = true
        deposit("m-2")
        #expect(results == [false, true])
        let linger = try #require(fixture.scheduledTimers.last)
        #expect(linger.delay == BridgeCourierService.Limits.dropConnectionLingerSeconds)
    }

    // MARK: - Inbound drops

    @Test func dropForUsIsOpened() throws {
        let fixture = Fixture()
        let myKey = try #require(fixture.myKey)
        fixture.service.refresh()
        let envelope = makeEnvelope(recipientKey: myKey)

        fixture.service.handleDropEvent(try makeDropEvent(for: envelope))

        #expect(fixture.openedEnvelopes.count == 1)
        #expect(fixture.delivered.isEmpty)
    }

    @Test func transientOwnDropOpenFailureRemainsRetryable() throws {
        let fixture = Fixture()
        let myKey = try #require(fixture.myKey)
        fixture.service.refresh()
        let event = try makeDropEvent(for: makeEnvelope(recipientKey: myKey))

        fixture.openResult = false
        fixture.service.handleDropEvent(event)
        fixture.openResult = true
        fixture.service.handleDropEvent(event)
        fixture.service.handleDropEvent(event)

        #expect(fixture.openedEnvelopes.count == 2)
    }

    @Test func duplicateDropEventOpensOnce() throws {
        let fixture = Fixture()
        let myKey = try #require(fixture.myKey)
        fixture.service.refresh()
        let event = try makeDropEvent(for: makeEnvelope(recipientKey: myKey))

        fixture.service.handleDropEvent(event)
        fixture.service.handleDropEvent(event)

        #expect(fixture.openedEnvelopes.count == 1)
    }

    @Test func dropForWatchedLocalPeerIsDelivered() throws {
        let fixture = Fixture()
        let peerKey = Fixture.randomKey()
        let peer = PeerID(str: "aabbccdd00112233")
        fixture.localPeers = [(peer, peerKey)]
        fixture.service.refresh()
        let envelope = makeEnvelope(recipientKey: peerKey)

        fixture.service.handleDropEvent(try makeDropEvent(for: envelope))

        #expect(fixture.delivered.count == 1)
        #expect(fixture.delivered.first?.peer == peer)
        #expect(fixture.openedEnvelopes.isEmpty)
    }

    @Test func dropForStrangerIsIgnored() throws {
        let fixture = Fixture()
        fixture.service.refresh()
        let envelope = makeEnvelope(recipientKey: Fixture.randomKey())

        fixture.service.handleDropEvent(try makeDropEvent(for: envelope))

        #expect(fixture.openedEnvelopes.isEmpty)
        #expect(fixture.delivered.isEmpty)
    }

    @Test func mislabeledDropTagIsRejected() throws {
        // The event's filterable #x tag must match the envelope's own tag.
        let fixture = Fixture()
        let myKey = try #require(fixture.myKey)
        fixture.service.refresh()
        let envelope = makeEnvelope(recipientKey: Fixture.randomKey())
        let encoded = try #require(envelope.encode())
        let identity = try #require(BridgeCourierService.makeThrowawayIdentity())
        let mislabeled = try NostrProtocol.createCourierDropEvent(
            envelope: encoded,
            recipientTagHex: CourierEnvelope.recipientTag(
                noiseStaticKey: myKey,
                epochDay: CourierEnvelope.epochDay(for: Date())
            ).hexEncodedString(), // labeled for us, addressed to a stranger
            expiresAt: Date().addingTimeInterval(3600),
            senderIdentity: identity
        )

        fixture.service.handleDropEvent(mislabeled)

        #expect(fixture.openedEnvelopes.isEmpty)
        #expect(fixture.delivered.isEmpty)
    }

    @Test func expiredDropIsIgnored() throws {
        let fixture = Fixture()
        let myKey = try #require(fixture.myKey)
        fixture.service.refresh()
        let expired = CourierEnvelope(
            recipientTag: CourierEnvelope.recipientTag(noiseStaticKey: myKey, epochDay: CourierEnvelope.epochDay(for: Date())),
            expiry: UInt64((Date().timeIntervalSince1970 - 60) * 1000),
            ciphertext: Data(repeating: 1, count: 32),
            copies: 1
        )

        fixture.service.handleDropEvent(try makeDropEvent(for: expired))

        #expect(fixture.openedEnvelopes.isEmpty)
    }

    // MARK: - Stealth & RAM-only persistence policy

    private var lifecycleFlushNotifications: [Notification.Name] {
        #if os(iOS)
        [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification]
        #else
        [NSApplication.willTerminateNotification]
        #endif
    }

    /// Reads the file itself, not through the store, which filters on load.
    private func snapshotOnDisk(_ fileURL: URL) throws -> BridgeDropDedupStore.Snapshot {
        try JSONDecoder().decode(BridgeDropDedupStore.Snapshot.self, from: Data(contentsOf: fileURL))
    }

    @Test func historyOffColdLaunchKeepsOnlyHandledDropsAndStealthColdLaunchScrubs() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-cold-launch-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let recipientKey = Fixture.randomKey()
        let staleMessageID = "stale-everyday-message"

        // Seed durable Everyday records on disk first.
        let everyday = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let myKey = try #require(everyday.myKey)
        everyday.sealResult = makeEnvelope(recipientKey: recipientKey)
        everyday.service.refresh()
        everyday.service.depositDrop(content: "stale", messageID: staleMessageID, recipientNoiseKey: recipientKey)
        let staleEvent = try makeDropEvent(for: makeEnvelope(recipientKey: myKey))
        everyday.service.handleDropEvent(staleEvent)
        everyday.service.flushDedupSnapshot()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // Everyday launch with history off: removes the sent-drop keys from the
        // file at once and keeps the handled event IDs.
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: NotificationCenter())
        let ramOnly = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        ramOnly.myKey = myKey
        ramOnly.sealResult = makeEnvelope(recipientKey: recipientKey)
        ramOnly.service.refresh()
        #expect(try snapshotOnDisk(fileURL).publishedDropKeys.isEmpty)
        #expect(try Set(snapshotOnDisk(fileURL).seenDropEventIDs.keys) == [staleEvent.id])

        // The sent-drop key is gone, so the message publishes once more and
        // then dedups in memory.
        ramOnly.service.depositDrop(content: "ram-only", messageID: staleMessageID, recipientNoiseKey: recipientKey)
        ramOnly.service.depositDrop(content: "ram-only-dup", messageID: staleMessageID, recipientNoiseKey: recipientKey)
        #expect(ramOnly.publishedEvents.count == 1)

        ramOnly.service.handleDropEvent(staleEvent)
        #expect(ramOnly.openedEnvelopes.isEmpty)

        for name in lifecycleFlushNotifications {
            notificationCenter.post(name: name, object: nil)
        }
        AppSupportFileStore.drainPendingWrites()
        #expect(try snapshotOnDisk(fileURL).publishedDropKeys.isEmpty)
        #expect(try Set(snapshotOnDisk(fileURL).seenDropEventIDs.keys) == [staleEvent.id])

        // Re-seed and verify Stealth cold launch also scrubs stale disk and refuses background/terminate writes.
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: NotificationCenter())
        let reseeded = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())
        reseeded.sealResult = makeEnvelope(recipientKey: recipientKey)
        reseeded.service.depositDrop(content: "reseeded", messageID: staleMessageID, recipientNoiseKey: recipientKey)
        reseeded.service.flushDedupSnapshot()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        let stealth = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        stealth.service.flushDedupSnapshot()
        for name in lifecycleFlushNotifications {
            notificationCenter.post(name: name, object: nil)
        }
        AppSupportFileStore.drainPendingWrites()
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func runtimeSwitchToStealthAndRamOnlyCancelsPendingTaskAndScrubsDisk() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-runtime-switch-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let recipientKey = Fixture.randomKey()

        let fixture = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let myKey = try #require(fixture.myKey)
        fixture.sealResult = makeEnvelope(recipientKey: recipientKey)
        fixture.service.refresh()

        // Persist first entry to disk, then record a second drop to leave a coalesced 1s Task pending.
        fixture.service.depositDrop(content: "first", messageID: "msg-first", recipientNoiseKey: recipientKey)
        fixture.service.flushDedupSnapshot()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        fixture.service.depositDrop(content: "second", messageID: "msg-second", recipientNoiseKey: recipientKey)

        // Turning history off removes the sent-drop keys at once. No drop was
        // handled yet, so no file is left, and the pending write is canceled.
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: notificationCenter)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // Wait past Limits.dedupPersistCoalesceSeconds (1.0s) to confirm cancelled persist Task stays silent.
        try await Task.sleep(nanoseconds: 1_200_000_000)
        AppSupportFileStore.drainPendingWrites()
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // The session still dedups sent drops in memory, and only the handled
        // event ID reaches the disk.
        fixture.service.depositDrop(content: "dup-second", messageID: "msg-second", recipientNoiseKey: recipientKey)
        #expect(fixture.publishedEvents.count == 2)
        let ramEvent = try makeDropEvent(for: makeEnvelope(recipientKey: myKey))
        fixture.service.handleDropEvent(ramEvent)
        fixture.service.handleDropEvent(ramEvent)
        #expect(fixture.openedEnvelopes.count == 1)
        for name in lifecycleFlushNotifications {
            notificationCenter.post(name: name, object: nil)
        }
        AppSupportFileStore.drainPendingWrites()
        #expect(try snapshotOnDisk(fileURL).publishedDropKeys.isEmpty)
        #expect(try Set(snapshotOnDisk(fileURL).seenDropEventIDs.keys) == [ramEvent.id])

        // Switch back to Everyday, publish & flush to seed disk again, then test Everyday -> Stealth.
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: notificationCenter)
        fixture.service.depositDrop(content: "third", messageID: "msg-third", recipientNoiseKey: recipientKey)
        fixture.service.flushDedupSnapshot()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        fixture.service.depositDrop(content: "fourth", messageID: "msg-fourth", recipientNoiseKey: recipientKey)
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        try await Task.sleep(nanoseconds: 1_200_000_000)
        for name in lifecycleFlushNotifications {
            notificationCenter.post(name: name, object: nil)
        }
        AppSupportFileStore.drainPendingWrites()
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func returnFromStealthToEverydayReenablesPersistenceWithoutResurrectingStaleEntries() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-re-enable-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let recipientKey = Fixture.randomKey()
        let staleID = "stale-before-stealth"
        let freshID = "fresh-after-everyday"

        // Seed stale record while in Everyday mode.
        let seeder = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())
        seeder.sealResult = makeEnvelope(recipientKey: recipientKey)
        seeder.service.depositDrop(content: "stale", messageID: staleID, recipientNoiseKey: recipientKey)
        seeder.service.flushDedupSnapshot()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // Cold-launch in Stealth, then switch Stealth -> Everyday in the same session.
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        let serviceFixture = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // Stale pre-switch entry was not resurrected; new Everyday drop persists on lifecycle flush.
        serviceFixture.sealResult = makeEnvelope(recipientKey: recipientKey)
        serviceFixture.service.depositDrop(content: "stale-again", messageID: staleID, recipientNoiseKey: recipientKey)
        serviceFixture.service.depositDrop(content: "fresh", messageID: freshID, recipientNoiseKey: recipientKey)
        #expect(serviceFixture.publishedEvents.count == 2)

        for name in lifecycleFlushNotifications {
            notificationCenter.post(name: name, object: nil)
        }
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        let relaunched = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        relaunched.sealResult = makeEnvelope(recipientKey: recipientKey)
        relaunched.service.depositDrop(content: "fresh-dup", messageID: freshID, recipientNoiseKey: recipientKey)
        #expect(relaunched.publishedEvents.isEmpty)
    }

    @Test func returnFromRamOnlyToEverydayPersistsActiveSessionDedupEntries() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-ram-to-everyday-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let recipientKey = Fixture.randomKey()
        let ramMessageID = "ram-session-msg"

        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: NotificationCenter())
        let fixture = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        fixture.sealResult = makeEnvelope(recipientKey: recipientKey)
        fixture.service.depositDrop(content: "ram", messageID: ramMessageID, recipientNoiseKey: recipientKey)
        #expect(fixture.publishedEvents.count == 1)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // Turning persistence back on schedules coalesced persistence for active RAM-only dedup state.
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: notificationCenter)
        let persisted = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return FileManager.default.fileExists(atPath: fileURL.path)
        }
        #expect(persisted)

        let relaunched = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        relaunched.sealResult = makeEnvelope(recipientKey: recipientKey)
        relaunched.service.depositDrop(content: "ram-dup", messageID: ramMessageID, recipientNoiseKey: recipientKey)
        #expect(relaunched.publishedEvents.isEmpty)
    }

    @Test func wipeCancelsPendingPersistTaskAndDeinitDetachesObservers() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-dedup-wipe-deinit-\(UUID().uuidString).json")
        let (defaults, suiteName, notificationCenter) = Self.makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL)
        }
        let recipientKey = Fixture.randomKey()

        weak var weakService: BridgeCourierService?
        do {
            let fixture = Fixture(fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
            weakService = fixture.service
            fixture.sealResult = makeEnvelope(recipientKey: recipientKey)

            fixture.service.depositDrop(content: "queued-persist", messageID: "wipe-msg", recipientNoiseKey: recipientKey)
            fixture.service.wipe()
            try await Task.sleep(nanoseconds: 1_200_000_000)
            AppSupportFileStore.drainPendingWrites()
            #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        }
        #expect(weakService == nil)

        // Posting lifecycle and privacy notifications after deinit must not crash or write files.
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
        for name in lifecycleFlushNotifications {
            notificationCenter.post(name: name, object: nil)
        }
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }
}
