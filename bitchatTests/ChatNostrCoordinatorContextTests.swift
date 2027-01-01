//
// ChatNostrCoordinatorContextTests.swift
// bitchatTests
//
// Exercises the `ChatNostrCoordinator` facade and its components
// (`NostrInboundPipeline`, `GeohashSubscriptionManager`, `GeoPresenceTracker`)
// against a mock `ChatNostrContext` — proving the stack works without a
// `ChatViewModel`, following the `ChatDeliveryCoordinatorContextTests` /
// `ChatPrivateConversationCoordinatorContextTests` exemplars.
//

import BitNostrCore
import Testing
import Combine
import Foundation
import BitFoundation
import Tor
@testable import bitchat

// MARK: - Mock Context

/// Lightweight stand-in for `ChatNostrContext` (and, via protocol
/// inheritance, the component contexts) proving that the Nostr stack is
/// testable without a `ChatViewModel`.
@MainActor
private final class MockChatNostrContext: ChatNostrContext {
    // Channel & subscription state
    var activeChannel: ChannelID = .mesh
    var currentGeohash: String?
    var geoSubscriptionID: String?
    var geoDmSubscriptionID: String?
    var geoSamplingSubs: [String: String] = [:]
    var lastGeoNotificationAt: [String: Date] = [:]
    var nostrRelayManager: NostrRelayManager?

    func setGeoChatSubscriptionID(_ id: String?) { geoSubscriptionID = id }
    func setGeoDmSubscriptionID(_ id: String?) { geoDmSubscriptionID = id }
    func addGeoSamplingSub(_ subID: String, forGeohash geohash: String) { geoSamplingSubs[subID] = geohash }
    func removeGeoSamplingSub(_ subID: String) { geoSamplingSubs.removeValue(forKey: subID) }

    func clearGeoSamplingSubs() -> [String] {
        defer { geoSamplingSubs.removeAll() }
        return Array(geoSamplingSubs.keys)
    }

    // Public timeline & pipeline
    var messages: [BitchatMessage] = []
    private(set) var pipelineFlushCount = 0
    private(set) var refreshedChannels: [ChannelID?] = []
    private(set) var publicSystemMessages: [String] = []
    private(set) var appendedGeohashMessages: [(message: BitchatMessage, geohash: String)] = []

    func flushPublicMessagePipeline() { pipelineFlushCount += 1 }
    func refreshVisibleMessages(from channel: ChannelID?) { refreshedChannels.append(channel) }
    func addPublicSystemMessage(_ content: String) { publicSystemMessages.append(content) }

    func appendGeohashMessageIfAbsent(_ message: BitchatMessage, toGeohash geohash: String) -> Bool {
        guard !appendedGeohashMessages.contains(where: { $0.message.id == message.id && $0.geohash == geohash }) else {
            return false
        }
        appendedGeohashMessages.append((message, geohash))
        return true
    }

    // Inbound public messages
    private(set) var handledPublicMessages: [BitchatMessage] = []
    private(set) var mentionCheckedMessageIDs: [String] = []
    private(set) var hapticMessageIDs: [String] = []

    @discardableResult
    func handlePublicMessage(_ message: BitchatMessage) -> Bool {
        handledPublicMessages.append(message)
        return true
    }
    func checkForMentions(_ message: BitchatMessage) { mentionCheckedMessageIDs.append(message.id) }
    func sendHapticFeedback(for message: BitchatMessage) { hapticMessageIDs.append(message.id) }
    func parseMentions(from content: String) -> [String] { [] }
    let spamFilter = SpamFilter()

    // Inbound private (geohash DM) payloads
    var nostrKeyMapping: [PeerID: String] = [:]
    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID) { nostrKeyMapping[peerID] = pubkey }
    private(set) var geoDMGeohashes: [PeerID: String] = [:]
    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID) { geoDMGeohashes[peerID] = geohash }
    private(set) var handledPrivateMessages: [(payload: NoisePayload, senderPubkey: String, convKey: PeerID, timestamp: Date)] = []
    private(set) var handledDelivered: [(senderPubkey: String, convKey: PeerID)] = []
    private(set) var handledReadReceipts: [(senderPubkey: String, convKey: PeerID)] = []
    private(set) var startedPrivateChats: [PeerID] = []

    func handlePrivateMessage(
        _ payload: NoisePayload,
        senderPubkey: String,
        convKey: PeerID,
        id: NostrIdentity,
        messageTimestamp: Date
    ) {
        handledPrivateMessages.append((payload, senderPubkey, convKey, messageTimestamp))
    }

    func handleDelivered(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID) {
        handledDelivered.append((senderPubkey, convKey))
    }

    func handleReadReceipt(_ payload: NoisePayload, senderPubkey: String, convKey: PeerID) {
        handledReadReceipts.append((senderPubkey, convKey))
    }

    func startPrivateChat(with peerID: PeerID) { startedPrivateChats.append(peerID) }

    // Nostr identity & blocking
    var geohashIdentities: [String: NostrIdentity] = [:]
    var nostrIdentity: NostrIdentity?
    var blockedNostrPubkeys: Set<String> = []
    var displayNamesByPubkey: [String: String] = [:]

    private struct NoIdentity: Error {}

    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity {
        guard let identity = geohashIdentities[geohash] else { throw NoIdentity() }
        return identity
    }

    func currentNostrIdentity() -> NostrIdentity? { nostrIdentity }

    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool {
        blockedNostrPubkeys.contains(pubkeyHexLowercased.lowercased())
    }

    func displayNameForNostrPubkey(_ pubkeyHex: String) -> String {
        displayNamesByPubkey[pubkeyHex] ?? "anon"
    }

    // Event dedup
    private(set) var recordedNostrEventIDs: [String] = []
    private var processedNostrEventIDs: Set<String> = []
    private(set) var clearProcessedNostrEventsCount = 0
    var onWaitForNostrEventPreload: (@MainActor () async -> Void)?

    func hasProcessedNostrEvent(_ eventID: String) -> Bool { processedNostrEventIDs.contains(eventID) }

    var isNostrEventPreloadSettled: Bool { onWaitForNostrEventPreload == nil }

    func waitForNostrEventPreload() async {
        await onWaitForNostrEventPreload?()
    }

    func markPreloadedNostrEventID(_ eventID: String) {
        processedNostrEventIDs.insert(eventID)
    }

    func recordProcessedNostrEvent(_ eventID: String) {
        processedNostrEventIDs.insert(eventID)
        recordedNostrEventIDs.append(eventID)
    }

    func recordProcessedEphemeralNostrEvent(_ eventID: String) {
        recordProcessedNostrEvent(eventID)
    }

    func clearProcessedNostrEvents() {
        processedNostrEventIDs.removeAll()
        clearProcessedNostrEventsCount += 1
    }

    // Geo participants & presence
    var geoNicknames: [String: String] = [:]
    private(set) var teleportedKeys: Set<String> = []
    var teleportedGeoCount: Int { teleportedKeys.count }
    private(set) var refreshTimerStartCount = 0
    private(set) var refreshTimerStopCount = 0
    private(set) var activeParticipantGeohashes: [String?] = []
    private(set) var recordedParticipants: [String] = []
    private(set) var recordedParticipantTimes: [Date] = []
    private(set) var recordedSampledParticipants: [(pubkeyHex: String, geohash: String)] = []
    /// "nickname:<pubkey>" / "record:<pubkey>" in call order.
    private(set) var presenceCallLog: [String] = []
    private(set) var clearTeleportedGeoCount = 0
    private(set) var clearGeoNicknamesCount = 0
    var visiblePeople: [GeoPerson] = []

    func startGeoParticipantRefreshTimer() { refreshTimerStartCount += 1 }
    func stopGeoParticipantRefreshTimer() { refreshTimerStopCount += 1 }
    func setActiveParticipantGeohash(_ geohash: String?) { activeParticipantGeohashes.append(geohash) }
    func recordGeoParticipant(pubkeyHex: String, seenAt: Date) -> Bool {
        recordedParticipants.append(pubkeyHex)
        recordedParticipantTimes.append(seenAt)
        presenceCallLog.append("record:\(pubkeyHex)")
        // Like the tracker: activity older than the window doesn't count.
        return seenAt >= Date().addingTimeInterval(-TransportConfig.uiRecentCutoffFiveMinutesSeconds)
    }

    func recordGeoParticipant(pubkeyHex: String, geohash: String, seenAt: Date) {
        recordedSampledParticipants.append((pubkeyHex, geohash))
    }

    func geoParticipantCount(for geohash: String) -> Int {
        recordedSampledParticipants.filter { $0.geohash == geohash }.count
    }

    func setGeoNickname(_ nickname: String, forPubkey pubkeyHex: String) {
        geoNicknames[pubkeyHex.lowercased()] = nickname
        presenceCallLog.append("nickname:\(pubkeyHex)")
    }
    func markGeoTeleported(_ pubkeyHexLowercased: String) { teleportedKeys.insert(pubkeyHexLowercased) }
    func clearGeoTeleported(_ pubkeyHexLowercased: String) { teleportedKeys.remove(pubkeyHexLowercased) }

    func clearTeleportedGeo() {
        teleportedKeys.removeAll()
        clearTeleportedGeoCount += 1
    }

    func clearGeoNicknames() {
        geoNicknames.removeAll()
        clearGeoNicknamesCount += 1
    }

    func visibleGeohashPeople() -> [GeoPerson] { visiblePeople }

    // Location channels
    var isTeleported = false
    var regionalGeohashes: Set<String> = []

    func isGeohashOutsideRegionalChannels(_ geohash: String) -> Bool {
        !regionalGeohashes.contains(geohash)
    }

    // Favorites & notifications
    var favoriteRelationshipsByNoiseKey: [Data: FavoritesPersistenceService.FavoriteRelationship] = [:]
    private(set) var geohashActivityNotifications: [(geohash: String, bodyPreview: String)] = []

    func favoriteNoiseKey(forNostrPubkey nostrPubkey: String) -> Data? {
        for relationship in favoriteRelationshipsByNoiseKey.values {
            if let stored = relationship.peerNostrPublicKey, stored == nostrPubkey {
                return relationship.peerNoisePublicKey
            }
            if let stored = relationship.peerNostrPublicKey,
               !nostrPubkey.hasPrefix("npub"),
               let data = Data(hexString: nostrPubkey),
               let npub = try? Bech32.encode(hrp: "npub", data: data),
               stored == npub {
                return relationship.peerNoisePublicKey
            }
        }
        return nil
    }

    func notifyGeohashActivity(geohash: String, bodyPreview: String) {
        geohashActivityNotifications.append((geohash, bodyPreview))
    }
}

// MARK: - Helpers

/// Let the inner `Task { @MainActor in ... }` hops the coordinator schedules
/// run to completion.
@MainActor
private func drainMainQueue() async {
    for _ in 0..<5 {
        await Task.yield()
    }
}

/// A signed geohash message carrying the teleport tag, sent at `sentAt`
/// (the `NostrProtocol` builder always stamps now).
private func teleportedGeohashEvent(from sender: NostrIdentity, sentAt: Date) throws -> NostrEvent {
    try NostrEvent(
        pubkey: sender.publicKeyHex,
        createdAt: sentAt,
        kind: .ephemeralEvent,
        tags: [["g", "u4pruyd"], ["t", "teleport"]],
        content: "from earlier"
    ).sign(with: sender.schnorrSigningKey())
}

/// A signed geohash message with any content: the `NostrProtocol` builder
/// refuses what this app would not send, but other clients can still sign it.
private func geohashEvent(content: String) throws -> NostrEvent {
    let sender = try NostrIdentity.generate()
    return try NostrEvent(
        pubkey: sender.publicKeyHex,
        createdAt: Date(),
        kind: .ephemeralEvent,
        tags: [["g", "u4pruyd"]],
        content: content
    ).sign(with: sender.schnorrSigningKey())
}

// MARK: - Coordinator Tests Against Mock Context

/// Exercises `ChatNostrCoordinator` against `MockChatNostrContext` with no
/// `ChatViewModel`. Scoped to the inbound event pipeline (dedup, presence,
/// public-message ingest), gift-wrap DM ingest, key mapping, channel-switch
/// teardown, embedded ack flows, and — now that favorites and notifications
/// are injected through the context — the favorite-notification ingest and
/// the sampled-geohash notification cooldown. Flows that hit live singletons
/// (`NostrRelayManager.shared` subscriptions, `TorManager`) remain covered by
/// the full view-model tests.
struct ChatNostrCoordinatorContextTests {

    @Test @MainActor
    func handleNostrEvent_ingestsPublicMessageOnceAndDeduplicates() async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)

        let sender = try NostrIdentity.generate()
        let event = try NostrProtocol.createEphemeralGeohashEvent(
            content: "hello geohash",
            geohash: "u4pruyd",
            senderIdentity: sender,
            nickname: "alice"
        )
        context.displayNamesByPubkey[event.pubkey] = "alice#1234"

        coordinator.inbound.handleNostrEvent(event)
        await drainMainQueue()

        // Dedup recorded exactly once, presence and key mapping updated.
        #expect(context.recordedNostrEventIDs == [event.id])
        #expect(context.geoNicknames[event.pubkey.lowercased()] == "alice")
        #expect(context.recordedParticipants == [event.pubkey])
        #expect(context.nostrKeyMapping[PeerID(nostr: event.pubkey)] == event.pubkey)
        #expect(context.nostrKeyMapping[PeerID(nostr_: event.pubkey)] == event.pubkey)

        // The message reached the public ingest path with the resolved name.
        #expect(context.handledPublicMessages.map(\.id) == [event.id])
        #expect(context.handledPublicMessages.first?.sender == "alice#1234")
        #expect(context.handledPublicMessages.first?.content == "hello geohash")
        #expect(context.mentionCheckedMessageIDs == [event.id])
        #expect(context.hapticMessageIDs == [event.id])

        // A replay of the same event is dropped before any processing.
        coordinator.inbound.handleNostrEvent(event)
        await drainMainQueue()
        #expect(context.recordedNostrEventIDs == [event.id])
        #expect(context.handledPublicMessages.count == 1)
        #expect(context.recordedParticipants.count == 1)
    }

    @Test @MainActor
    func handleNostrEvent_marksTeleportedPeerWithoutIngestingEmptyContent() async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)

        let sender = try NostrIdentity.generate()
        let event = try NostrProtocol.createEphemeralGeohashEvent(
            content: "",
            geohash: "u4pruyd",
            senderIdentity: sender,
            teleported: true
        )

        coordinator.inbound.handleNostrEvent(event)
        await drainMainQueue()

        // Teleport detection fires even though the empty message is dropped.
        #expect(context.teleportedKeys == [event.pubkey.lowercased()])
        #expect(context.recordedParticipants == [event.pubkey])
        #expect(context.handledPublicMessages.isEmpty)
    }

    @Test @MainActor
    func handleNostrEvent_skipsBlockedSender() async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)

        let sender = try NostrIdentity.generate()
        let event = try NostrProtocol.createEphemeralGeohashEvent(
            content: "spam",
            geohash: "u4pruyd",
            senderIdentity: sender
        )
        context.blockedNostrPubkeys.insert(event.pubkey.lowercased())

        coordinator.inbound.handleNostrEvent(event)
        await drainMainQueue()

        // The event is still recorded for dedup but nothing else happens.
        #expect(context.recordedNostrEventIDs == [event.id])
        #expect(context.recordedParticipants.isEmpty)
        #expect(context.handledPublicMessages.isEmpty)
    }

    /// The size bound counts bytes: one character can hold thousands of
    /// combining marks, so a character count lets a huge message through.
    @Test(arguments: [false, true]) @MainActor
    func handleNostrEvent_dropsContentOverTheByteLimit(isHistoryReplay: Bool) async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)

        let stacked = "a" + String(repeating: "\u{0301}", count: 8_000)
        #expect(stacked.count == 1)
        #expect(stacked.utf8.count == String.maxFeedContentUTF8Bytes + 1)
        let tooManyBytes = try geohashEvent(content: stacked)
        let atLimit = try geohashEvent(content: String(repeating: "x", count: String.maxFeedContentUTF8Bytes))

        coordinator.inbound.handleNostrEvent(tooManyBytes, isHistoryReplay: isHistoryReplay)
        coordinator.inbound.handleNostrEvent(atLimit, isHistoryReplay: isHistoryReplay)
        await drainMainQueue()

        #expect(context.handledPublicMessages.map(\.id) == [atLimit.id])
        // As on the sampled path, the author still counts as present.
        #expect(context.recordedParticipants == [tooManyBytes.pubkey, atLimit.pubkey])
    }

    @Test(arguments: [false, true]) @MainActor
    func handleNostrEvent_limitsStackedCombiningMarks(isHistoryReplay: Bool) async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)

        let event = try geohashEvent(content: "a" + String(repeating: "\u{0301}", count: 1_000) + "b")
        coordinator.inbound.handleNostrEvent(event, isHistoryReplay: isHistoryReplay)
        await drainMainQueue()

        let delivered = try #require(context.handledPublicMessages.first)
        let kept = "a" + String(repeating: "\u{0301}", count: String.maxCombiningMarksPerCluster) + "b"
        #expect(Array(delivered.content.unicodeScalars) == Array(kept.unicodeScalars))
    }

    @Test(arguments: [false, true]) @MainActor
    func handleNostrEvent_deliversMultilingualTextUnchanged(isHistoryReplay: Bool) async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)

        let sample = "漢字仮名 नमस्ते ที่นี่ שָׁלוֹם مُحَمَّد Vie\u{0323}\u{0302}t 👩‍👩‍👧‍👦 1️⃣ "
        let text = String(repeating: sample, count: 100).trimmed
        #expect(text.utf8.count > 10_000)
        #expect(text.utf8.count <= String.maxFeedContentUTF8Bytes)
        let event = try geohashEvent(content: text)
        coordinator.inbound.handleNostrEvent(event, isHistoryReplay: isHistoryReplay)
        await drainMainQueue()

        let delivered = try #require(context.handledPublicMessages.first)
        #expect(Array(delivered.content.unicodeScalars) == Array(text.unicodeScalars))
    }

    /// A newcomer's nickname is known before they're recorded, so they enter
    /// the roster under their name. Live events count as activity when they
    /// arrive (keeping senders with skewed clocks visible).
    @Test @MainActor
    func handleNostrEvent_learnsTheNicknameBeforeRecordingTheSender() async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)

        let sender = try NostrIdentity.generate()
        let event = try NostrProtocol.createEphemeralGeohashEvent(
            content: "hello",
            geohash: "u4pruyd",
            senderIdentity: sender,
            nickname: "alice"
        )

        let beforeArrival = Date()
        coordinator.inbound.handleNostrEvent(event)
        await drainMainQueue()

        #expect(context.presenceCallLog == ["nickname:\(event.pubkey)", "record:\(event.pubkey)"])
        #expect(context.recordedParticipantTimes.first.map { $0 >= beforeArrival } == true)
    }

    /// Stored history relays replay before EOSE counts as activity at the
    /// time it happened, so joining doesn't mark an hour of authors present.
    @Test @MainActor
    func handleNostrEvent_stampsReplayedHistoryWithTheEventTime() async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)

        let sender = try NostrIdentity.generate()
        let event = try NostrProtocol.createEphemeralGeohashEvent(
            content: "from earlier",
            geohash: "u4pruyd",
            senderIdentity: sender
        )

        coordinator.inbound.handleNostrEvent(event, isHistoryReplay: true)
        await drainMainQueue()

        #expect(context.recordedParticipantTimes == [Date(timeIntervalSince1970: TimeInterval(event.created_at))])
    }

    /// A teleport tag on replayed history too old to count as presence must
    /// not mark its author, on either inbound path: markers are pruned only
    /// as the roster changes, so one set for someone absent would still be
    /// there when they came back. Recent history still marks.
    @Test @MainActor
    func replayedTeleportTag_marksOnlyAuthorsWhoseActivityStillCounts() async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)

        let longGone = try NostrIdentity.generate()
        let alsoLongGone = try NostrIdentity.generate()
        let stillHere = try NostrIdentity.generate()
        // Ten minutes old: past the five-minute activity window.
        let expired = try teleportedGeohashEvent(from: longGone, sentAt: Date().addingTimeInterval(-600))
        let expiredOnResubscribe = try teleportedGeohashEvent(from: alsoLongGone, sentAt: Date().addingTimeInterval(-600))
        let recent = try teleportedGeohashEvent(from: stillHere, sentAt: Date().addingTimeInterval(-60))

        coordinator.inbound.handleNostrEvent(expired, isHistoryReplay: true)
        coordinator.inbound.handleNostrEvent(expiredOnResubscribe, isHistoryReplay: true)
        coordinator.inbound.handleNostrEvent(recent, isHistoryReplay: true)
        await drainMainQueue()

        #expect(context.teleportedKeys == [stillHere.publicKeyHex.lowercased()])
    }

    /// The open channel is usually also a sampled cell. Its own subscription
    /// records senders, so the sampled copy must not record them again
    /// (that ran the roster bookkeeping twice per event); other sampled
    /// cells still count.
    @Test @MainActor
    func presenceSampling_skipsTheOpenChannelButCountsOtherCells() async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)
        context.activeChannel = .location(GeohashChannel(level: .neighborhood, geohash: "u4pruy"))

        let sender = try NostrIdentity.generate()
        let inOpenChannel = try NostrProtocol.createEphemeralGeohashEvent(
            content: "here",
            geohash: "u4pruy",
            senderIdentity: sender
        )
        let elsewhere = try NostrProtocol.createEphemeralGeohashEvent(
            content: "there",
            geohash: "u4pruz",
            senderIdentity: sender
        )

        coordinator.presence.subscribeNostrEvent(inOpenChannel, gh: "u4pruy")
        coordinator.presence.subscribeNostrEvent(elsewhere, gh: "u4pruz")
        await drainMainQueue()

        #expect(context.recordedSampledParticipants.map(\.geohash) == ["u4pruz"])
    }

    @Test @MainActor
    func handleGiftWrap_routesEmbeddedPrivateMessageAndDeduplicates() async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)

        let recipient = try NostrIdentity.generate()
        let sender = try NostrIdentity.generate()
        let embedded = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(
            content: "psst",
            messageID: "gm-1"
        ))
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: embedded,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        coordinator.inbound.handleGiftWrap(giftWrap, id: recipient, geohash: "u4pruy")

        // The NIP-17 unwrap runs off the main actor; wait for the hop back.
        let convKey = PeerID(nostr_: sender.publicKeyHex, geohash: "u4pruy")
        let routed = await TestHelpers.waitUntil({ context.handledPrivateMessages.count == 1 }, timeout: TestConstants.settleTimeout)
        #expect(routed)
        #expect(context.recordedNostrEventIDs == [giftWrap.id])
        #expect(context.nostrKeyMapping[convKey] == sender.publicKeyHex)
        #expect(context.handledPrivateMessages.first?.senderPubkey == sender.publicKeyHex)
        #expect(context.handledPrivateMessages.first?.convKey == convKey)

        // The embedded Noise payload survives the round trip intact.
        let payload = try #require(context.handledPrivateMessages.first?.payload)
        #expect(payload.type == .privateMessage)
        let pm = try #require(PrivateMessagePacket.decode(from: payload.data))
        #expect(pm.messageID == "gm-1")
        #expect(pm.content == "psst")

        // The same gift wrap is dropped on replay.
        coordinator.inbound.handleGiftWrap(giftWrap, id: recipient, geohash: "u4pruy")
        await drainMainQueue()
        #expect(context.recordedNostrEventIDs == [giftWrap.id])
        #expect(context.handledPrivateMessages.count == 1)
    }

    @Test @MainActor
    func handleGiftWrap_waitsForNostrEventPreloadBeforeDecryptingPersistedDM() async throws {
        final class PreloadGate: @unchecked Sendable {
            private let lock = NSLock()
            private var entered = false
            private var released = false
            private var enteredCont: CheckedContinuation<Void, Never>?
            private var releaseCont: CheckedContinuation<Void, Never>?

            func waitForPreload() async {
                await withCheckedContinuation { cont in
                    lock.lock()
                    entered = true
                    let enteredCallback = enteredCont
                    enteredCont = nil
                    if released {
                        lock.unlock()
                        enteredCallback?.resume()
                        cont.resume()
                    } else {
                        releaseCont = cont
                        lock.unlock()
                        enteredCallback?.resume()
                    }
                }
            }

            func awaitEntered() async {
                await withCheckedContinuation { cont in
                    lock.lock()
                    if entered {
                        lock.unlock()
                        cont.resume()
                    } else {
                        enteredCont = cont
                        lock.unlock()
                    }
                }
            }

            func release() {
                lock.lock()
                released = true
                let cont = releaseCont
                releaseCont = nil
                lock.unlock()
                cont?.resume()
            }
        }

        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)
        let recipient = try NostrIdentity.generate()
        let sender = try NostrIdentity.generate()
        let embedded = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(
            content: "already processed before relaunch",
            messageID: "gm-preloaded-1"
        ))
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: embedded,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        let gate = PreloadGate()
        context.onWaitForNostrEventPreload = {
            await gate.waitForPreload()
            context.markPreloadedNostrEventID(giftWrap.id)
        }

        coordinator.inbound.handleGiftWrap(giftWrap, id: recipient)
        await gate.awaitEntered()
        gate.release()
        try? await Task.sleep(nanoseconds: 50_000_000)
        await drainMainQueue()

        #expect(context.handledPrivateMessages.isEmpty)
        #expect(context.recordedNostrEventIDs.isEmpty)
    }

    @Test @MainActor
    func handleGiftWrap_panicWipeAfterSpawnDropsDecryptedResult() async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)

        let recipient = try NostrIdentity.generate()
        let sender = try NostrIdentity.generate()
        let embedded = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(
            content: "pre-wipe secret",
            messageID: "gm-wipe-1"
        ))
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: embedded,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        // Spawn the detached decrypt (it strongly captures the pre-wipe
        // identity), then panic-wipe in the SAME main-actor turn — guaranteed
        // to land before the task's first main-actor hop.
        coordinator.inbound.handleGiftWrap(giftWrap, id: recipient, geohash: "u4pruy")
        coordinator.inbound.invalidateInFlightDecrypts()

        // Give the detached task ample time to have delivered if the wipe
        // guard were broken.
        try? await Task.sleep(nanoseconds: 200_000_000)
        await drainMainQueue()

        #expect(context.handledPrivateMessages.isEmpty)
        #expect(context.recordedNostrEventIDs.isEmpty)

        // The pipeline itself stays usable: a gift wrap spawned AFTER the
        // wipe (new generation) still decrypts and delivers.
        coordinator.inbound.handleGiftWrap(giftWrap, id: recipient, geohash: "u4pruy")
        let delivered = await TestHelpers.waitUntil({ context.handledPrivateMessages.count == 1 }, timeout: TestConstants.settleTimeout)
        #expect(delivered)
    }

    // NOTE: Inbound Schnorr signature verification (and the forged-copy
    // dedup-poisoning invariant) is enforced once, off the main actor, at the
    // relay boundary — see NostrRelayManagerTests
    // `test_receiveEvent_invalidSignatureDoesNotPoisonDuplicateCache` and
    // `test_receiveGiftWrap_tamperedSignatureIsDroppedAndDoesNotPoisonDedup`.
    // The inbound pipeline only ever sees verified events.

    @Test @MainActor
    func processNostrMessage_duplicateDeliveryProcessesOnce() async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)

        let recipient = try NostrIdentity.generate()
        let sender = try NostrIdentity.generate()
        context.nostrIdentity = recipient
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: "verify:noop",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        // Fan-in of the same (already verified) gift wrap from several relays
        // records and processes exactly once.
        await coordinator.inbound.processNostrMessage(giftWrap)
        #expect(context.recordedNostrEventIDs == [giftWrap.id])

        await coordinator.inbound.processNostrMessage(giftWrap)
        #expect(context.recordedNostrEventIDs == [giftWrap.id])
    }

    @Test @MainActor
    func switchLocationChannel_toMesh_tearsDownGeohashState() async {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)
        context.activeChannel = .mesh
        context.currentGeohash = "u4pruyd"
        context.geoNicknames = ["abcd": "alice"]

        coordinator.subscriptions.switchLocationChannel(to: .mesh)

        #expect(context.pipelineFlushCount == 1)
        #expect(context.activeChannel == .mesh)
        #expect(context.clearProcessedNostrEventsCount == 1)
        #expect(context.refreshedChannels == [.mesh])
        #expect(context.refreshTimerStopCount == 1)
        #expect(context.clearTeleportedGeoCount == 1)
        // Cleared once in the mesh branch, once in the shared teardown.
        #expect(context.activeParticipantGeohashes == [nil, nil])
        #expect(context.currentGeohash == nil)
        #expect(context.geoSubscriptionID == nil)
        #expect(context.geoDmSubscriptionID == nil)
        #expect(context.clearGeoNicknamesCount == 1)
        #expect(context.geoNicknames.isEmpty)
        // Mesh never starts a geohash subscription or refresh timer.
        #expect(context.refreshTimerStartCount == 0)
    }

    @Test @MainActor
    func switchLocationChannel_dropsActiveSamplingAndRestoresDepartedGeohash() async throws {
        TorManager.shared.setAppForeground(true)
        let relayManager = makeIsolatedRelayManager()
        let context = MockChatNostrContext()
        context.nostrRelayManager = relayManager
        let coordinator = ChatNostrCoordinator(context: context)

        // Start sampling two bookmarked geohashes while on Mesh.
        coordinator.subscriptions.beginGeohashSampling(for: ["u4pru", "dr5ru"])
        #expect(Set(context.geoSamplingSubs.values) == ["u4pru", "dr5ru"])
        let u4pruInitialSubID = try #require(context.geoSamplingSubs.first { $0.value == "u4pru" }?.key)
        #expect(relayManager.hasRegisteredSubscription(id: u4pruInitialSubID))

        // Opening u4pru drops its duplicate sampling subscription while keeping dr5ru.
        coordinator.subscriptions.switchLocationChannel(
            to: .location(GeohashChannel(level: .city, geohash: "u4pru"))
        )
        #expect(Set(context.geoSamplingSubs.values) == ["dr5ru"])
        #expect(!relayManager.hasRegisteredSubscription(id: u4pruInitialSubID))

        // Switching to dr5ru drops dr5ru's sampling subscription and restores u4pru.
        coordinator.subscriptions.switchLocationChannel(
            to: .location(GeohashChannel(level: .city, geohash: "dr5ru"))
        )
        #expect(Set(context.geoSamplingSubs.values) == ["u4pru"])
        let u4pruRestoredSubID = try #require(context.geoSamplingSubs.first { $0.value == "u4pru" }?.key)
        #expect(relayManager.hasRegisteredSubscription(id: u4pruRestoredSubID))

        // Returning to Mesh restores dr5ru as well.
        coordinator.subscriptions.switchLocationChannel(to: .mesh)
        #expect(Set(context.geoSamplingSubs.values) == ["u4pru", "dr5ru"])
        for subID in context.geoSamplingSubs.keys {
            #expect(relayManager.hasRegisteredSubscription(id: subID))
        }

        // Ending sampling clears desired geohashes so later switches stay quiet.
        coordinator.subscriptions.endGeohashSampling()
        #expect(context.geoSamplingSubs.isEmpty)
        coordinator.subscriptions.switchLocationChannel(to: .mesh)
        #expect(context.geoSamplingSubs.isEmpty)
    }

    @Test @MainActor
    func geohashSubscriptionManager_resubscribeEnsureAndSendGeohash() async throws {
        let context = MockChatNostrContext()
        let relayManager = makeIsolatedRelayManager(hasLocationPermission: true)
        context.nostrRelayManager = relayManager
        let coordinator = ChatNostrCoordinator(context: context)

        let channel = GeohashChannel(level: .city, geohash: "u4pru")
        context.geohashIdentities[channel.geohash] = try NostrIdentity.generate()
        // 1. Switching to location channel subscribes both geo chat and geo DM with opaque IDs.
        coordinator.subscriptions.switchLocationChannel(to: .location(channel))
        let initialGeoSub = try #require(context.geoSubscriptionID)
        let initialDmSub = try #require(context.geoDmSubscriptionID)
        #expect(relayManager.hasRegisteredSubscription(id: initialGeoSub))
        #expect(relayManager.hasRegisteredSubscription(id: initialDmSub))

        // 2. ensureCurrentGeohashSubscribed is a no-op when both subs are already registered.
        coordinator.subscriptions.ensureCurrentGeohashSubscribed()
        #expect(context.geoSubscriptionID == initialGeoSub)
        #expect(context.geoDmSubscriptionID == initialDmSub)

        // 3. Unsubscribing only DM sub makes ensureCurrentGeohashSubscribed re-register DM without churning the live chat sub;
        //    unsubscribing both triggers resubscribeCurrentGeohash and rotates both IDs.
        relayManager.unsubscribe(id: initialDmSub)
        coordinator.subscriptions.ensureCurrentGeohashSubscribed()
        let refreshedGeoSub = try #require(context.geoSubscriptionID)
        let refreshedDmSub = try #require(context.geoDmSubscriptionID)
        #expect(refreshedGeoSub == initialGeoSub)
        #expect(refreshedDmSub != initialDmSub)
        #expect(relayManager.hasRegisteredSubscription(id: refreshedGeoSub))
        #expect(relayManager.hasRegisteredSubscription(id: refreshedDmSub))

        relayManager.unsubscribe(id: refreshedGeoSub)
        relayManager.unsubscribe(id: refreshedDmSub)
        coordinator.subscriptions.ensureCurrentGeohashSubscribed()
        let rotatedGeoSub = try #require(context.geoSubscriptionID)
        let rotatedDmSub = try #require(context.geoDmSubscriptionID)
        #expect(rotatedGeoSub != refreshedGeoSub)
        #expect(rotatedDmSub != refreshedDmSub)
        #expect(relayManager.hasRegisteredSubscription(id: rotatedGeoSub))
        #expect(relayManager.hasRegisteredSubscription(id: rotatedDmSub))

        // 4. sendGeohash records participant, key mapping, processed event ID, and marks self teleported when outside region.
        let identity = try NostrIdentity.generate()
        let event = try NostrProtocol.createEphemeralGeohashEvent(
            content: "hello teleport",
            geohash: channel.geohash,
            senderIdentity: identity,
            nickname: "me"
        )
        let geoCtx = ChatViewModel.GeoOutgoingContext(
            channel: channel,
            event: event,
            identity: identity,
            teleported: true
        )
        coordinator.subscriptions.sendGeohash(context: geoCtx)

        #expect(context.nostrKeyMapping[PeerID(nostr: identity.publicKeyHex)] == identity.publicKeyHex)
        #expect(context.recordedNostrEventIDs.contains(event.id))
        #expect(context.teleportedKeys.contains(identity.publicKeyHex.lowercased()))
    }

    @MainActor
    private func makeIsolatedRelayManager(hasLocationPermission: Bool = false) -> NostrRelayManager {
        let session = StubRelaySession()
        return NostrRelayManager(
            dependencies: NostrRelayManagerDependencies(
                activationAllowed: { true },
                userTorEnabled: { false },
                hasMutualFavorites: { false },
                hasLocationPermission: { hasLocationPermission },
                mutualFavoritesPublisher: Just(Set<Data>()).eraseToAnyPublisher(),
                locationPermissionPublisher: Just(hasLocationPermission ? .authorized : .denied).eraseToAnyPublisher(),
                torEnforced: { false },
                torIsReady: { true },
                torIsForeground: { true },
                awaitTorReady: { $0(true) },
                makeSession: { session },
                scheduleAfter: { _, _ in },
                now: { Date() },
                jitterUnit: { 0.5 },
                notificationCenter: NotificationCenter(),
                customRelays: { [] }
            )
        )
    }

    @Test @MainActor
    func geohashDMKeyMappingHelpers_resolveAndStartChats() async {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)
        let hex = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
        let convKey = PeerID(nostr_: hex, geohash: "u4pruy")
        context.displayNamesByPubkey[hex] = "bob#eeff"

        // Without a location channel there is no identity to sign with.
        coordinator.startGeohashDM(withPubkeyHex: hex)
        #expect(context.startedPrivateChats.isEmpty)
        #expect(context.nostrKeyMapping.isEmpty)

        // The thread is keyed and bound to the channel's geohash, never the
        // bare `nostr_` key that an account DM thread uses.
        context.currentGeohash = "u4pruy"
        coordinator.startGeohashDM(withPubkeyHex: hex)
        #expect(convKey != PeerID(nostr_: hex))
        #expect(context.nostrKeyMapping[convKey] == hex)
        #expect(context.geoDMGeohashes == [convKey: "u4pruy"])
        #expect(context.startedPrivateChats == [convKey])

        // An explicit geohash wins over the current one.
        let otherKey = PeerID(nostr_: hex, geohash: "9q8yy")
        coordinator.startGeohashDM(withPubkeyHex: hex, inGeohash: "9q8yy")
        #expect(context.geoDMGeohashes[otherKey] == "9q8yy")
        #expect(context.startedPrivateChats == [convKey, otherKey])

        #expect(coordinator.fullNostrHex(forSenderPeerID: convKey) == hex)
        #expect(coordinator.geohashDisplayName(for: convKey) == "bob#eeff")

        // Unmapped conversation keys fall back to the bare peer ID.
        let unknown = PeerID(nostr_: "ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100")
        #expect(coordinator.geohashDisplayName(for: unknown) == unknown.bare)

        // Display-name lookup prefers visible people, then nicknames.
        context.visiblePeople = [GeoPerson(id: "aa11", displayName: "carol#aa11", lastSeen: Date())]
        context.geoNicknames = ["bb22": "dave"]
        #expect(coordinator.nostrPubkeyForDisplayName("carol#aa11") == "aa11")
        #expect(coordinator.nostrPubkeyForDisplayName("dave") == "bb22")
        #expect(coordinator.nostrPubkeyForDisplayName("nobody") == nil)
    }

    @Test @MainActor
    func subscriptionManager_rejectsInvalidGeohashAndAvoidsDmSubChurnWhenGeoRelaysEmpty() async throws {
        let relayManager = makeIsolatedRelayManager(hasLocationPermission: true)
        let context = MockChatNostrContext()
        context.nostrRelayManager = relayManager

        let badChannel = GeohashChannel(level: .city, geohash: "!!!")
        let identity = try NostrIdentity.generate()
        context.geohashIdentities["!!!"] = identity
        context.geohashIdentities["9q8yy"] = identity

        @MainActor
        final class RelayState {
            var uplinkCalls = 0
            var relaysByGeohash: [String: [String]] = [:]
        }
        let state = RelayState()
        let presence = GeoPresenceTracker(context: context)
        let inbound = NostrInboundPipeline(context: context, presence: presence)
        let subscriptions = GeohashSubscriptionManager(
            context: context,
            inbound: inbound,
            presence: presence,
            dependencies: GeohashSubscriptionDependencies(
                defaultRelayManager: { relayManager },
                closestRelays: { gh, _ in state.relaysByGeohash[gh] ?? [] },
                isTorReady: { true },
                isForeground: { true },
                rebroadcastRelayEvent: { _, _, _ in },
                uplinkViaMesh: { _, _ in
                    state.uplinkCalls += 1
                    return true
                }
            )
        )

        // 1. Invalid geohash (including Unicode Kelvin sign U+212A) must fail closed without mutating visible channel to .location, registering subs, or uplinking.
        subscriptions.switchLocationChannel(to: ChannelID.location(badChannel))
        #expect(context.activeChannel == .mesh)
        #expect(context.refreshedChannels == [.mesh])
        #expect(context.currentGeohash == nil)
        #expect(context.geoSubscriptionID == nil)
        #expect(context.geoDmSubscriptionID == nil)

        subscriptions.switchLocationChannel(to: ChannelID.location(GeohashChannel(level: .city, geohash: "9q8yy\u{212A}")))
        #expect(context.activeChannel == .mesh)
        #expect(context.currentGeohash == nil)

        let badEvent = try NostrProtocol.createEphemeralGeohashEvent(
            content: "hello",
            geohash: "!!!",
            senderIdentity: identity,
            nickname: "alice"
        )
        subscriptions.sendGeohash(
            context: ChatViewModel.GeoOutgoingContext(
                channel: badChannel,
                event: badEvent,
                identity: identity,
                teleported: false
            )
        )
        #expect(state.uplinkCalls == 0)

        subscriptions.beginGeohashSampling(for: ["!!!", "u4pr!!", "9q8yy\u{212A}"])
        #expect(context.geoSamplingSubs.isEmpty)

        // 2. Valid geohash (even uppercase) canonicalizes to lowercase, registers dmSub once, and keeps dmSub intact both while geo relays are empty and when chatSub later comes up.
        subscriptions.switchLocationChannel(to: ChannelID.location(GeohashChannel(level: .city, geohash: "9Q8YY")))
        #expect(context.currentGeohash == "9q8yy")
        let initialDmSub = try #require(context.geoDmSubscriptionID)
        #expect(relayManager.hasRegisteredSubscription(id: initialDmSub))

        subscriptions.ensureCurrentGeohashSubscribed()
        #expect(context.geoDmSubscriptionID == initialDmSub)
        #expect(relayManager.hasRegisteredSubscription(id: initialDmSub))

        // Once geo relays load, ensureCurrentGeohashSubscribed registers chatSub without tearing down initialDmSub.
        state.relaysByGeohash["9q8yy"] = ["wss://relay.primal.net"]
        subscriptions.ensureCurrentGeohashSubscribed()
        let chatSub = try #require(context.geoSubscriptionID)
        #expect(relayManager.hasRegisteredSubscription(id: chatSub))
        #expect(context.geoDmSubscriptionID == initialDmSub)
        #expect(relayManager.hasRegisteredSubscription(id: initialDmSub))

        // 3. Bridge rendezvous subscription helper fails closed on empty geo-relay lookup instead of subscribing on defaultRelays.
        ChatViewModelBootstrapper.subscribeBridgeRendezvous(
            cells: ["9q8yyk"],
            closestRelays: { _, _ in [] },
            relayManager: relayManager,
            onEvent: { _ in }
        )
        #expect(!relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))

        ChatViewModelBootstrapper.subscribeBridgeRendezvous(
            cells: ["9q8yyk"],
            closestRelays: { _, _ in ["wss://relay.primal.net"] },
            relayManager: relayManager,
            onEvent: { _ in }
        )
        #expect(relayManager.hasRegisteredSubscription(id: "bridge-rendezvous"))
    }
}

// MARK: - GeoPresenceTracker Tests

/// Focused tests for seams the coordinator split made independently
/// testable: the sampling-event LRU dedup and the per-geohash notification
/// cooldown. The cooldown tests stop short of the live notification center by
/// pre-seeding the timeline append as a duplicate.
struct GeoPresenceTrackerTests {

    @Test @MainActor
    func samplingEventDedup_evictsOldestBeyondLRUCap() {
        let context = MockChatNostrContext()
        let tracker = GeoPresenceTracker(context: context)
        let cap = TransportConfig.geoSamplingEventLRUCap

        // Empty IDs are never deduplicated.
        #expect(tracker.shouldProcessGeoSamplingEvent(""))
        #expect(tracker.shouldProcessGeoSamplingEvent(""))

        // First sight passes; a replay is rejected.
        #expect(tracker.shouldProcessGeoSamplingEvent("ev-0"))
        #expect(!tracker.shouldProcessGeoSamplingEvent("ev-0"))

        // Fill one past the cap: the oldest entry is evicted and accepted
        // again, while a still-resident entry stays deduplicated.
        for i in 1...cap {
            #expect(tracker.shouldProcessGeoSamplingEvent("ev-\(i)"))
        }
        #expect(tracker.shouldProcessGeoSamplingEvent("ev-0"))
        #expect(!tracker.shouldProcessGeoSamplingEvent("ev-\(cap)"))

        // Clearing resets the dedup entirely.
        tracker.clearGeoSamplingEventDedup()
        #expect(tracker.shouldProcessGeoSamplingEvent("ev-\(cap)"))
    }

    @Test @MainActor
    func notificationCooldown_skipsWithinWindow() async throws {
        let context = MockChatNostrContext()
        let tracker = GeoPresenceTracker(context: context)
        let sender = try NostrIdentity.generate()
        let event = try NostrProtocol.createEphemeralGeohashEvent(
            content: "sampled activity",
            geohash: "9q8yy",
            senderIdentity: sender,
            nickname: "alice"
        )

        // Within the cooldown window nothing is appended or re-stamped.
        let recent = Date()
        context.lastGeoNotificationAt["9q8yy"] = recent
        tracker.cooldownPerGeohash("9q8yy", content: "sampled activity", event: event)
        await drainMainQueue()
        #expect(context.appendedGeohashMessages.isEmpty)
        #expect(context.lastGeoNotificationAt["9q8yy"] == recent)
    }

    @Test @MainActor
    func notificationCooldown_stampsGeohashOnceWindowElapses() async throws {
        let context = MockChatNostrContext()
        let tracker = GeoPresenceTracker(context: context)
        let sender = try NostrIdentity.generate()
        let event = try NostrProtocol.createEphemeralGeohashEvent(
            content: "sampled activity",
            geohash: "9q8yy",
            senderIdentity: sender,
            nickname: "alice"
        )

        // Pre-seed the same event ID so the timeline append reports a
        // duplicate and the flow never reaches the live notification center.
        let placeholder = BitchatMessage(
            id: event.id,
            sender: "seed",
            content: "seed",
            timestamp: Date(),
            isRelay: false
        )
        #expect(context.appendGeohashMessageIfAbsent(placeholder, toGeohash: "9q8yy"))

        // Cooldown elapsed: the geohash is re-stamped and the append is
        // attempted (and rejected as a duplicate, so no notification either).
        let stale = Date().addingTimeInterval(-TransportConfig.uiGeoNotifyCooldownSeconds - 1)
        context.lastGeoNotificationAt["9q8yy"] = stale
        tracker.cooldownPerGeohash("9q8yy", content: "sampled activity", event: event)
        await drainMainQueue()

        let stamped = try #require(context.lastGeoNotificationAt["9q8yy"])
        #expect(stamped > stale)
        #expect(context.appendedGeohashMessages.count == 1)
    }

    @Test @MainActor
    func geoPresence_sampledActivityNotificationRespectsPerGeohashCooldown() async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)
        let sender = try NostrIdentity.generate()
        context.geoNicknames[sender.publicKeyHex.lowercased()] = "alice"

        let first = try NostrProtocol.createEphemeralGeohashEvent(
            content: "hello geohash",
            geohash: "u4pruyd",
            senderIdentity: sender,
            nickname: "alice"
        )
        coordinator.presence.cooldownPerGeohash("u4pruyd", content: "hello geohash", event: first)
        await drainMainQueue()

        // Sampled message recorded in the store and notification posted.
        #expect(context.appendedGeohashMessages.map(\.message.id) == [first.id])
        #expect(context.appendedGeohashMessages.first?.message.sender == "alice#" + String(first.pubkey.suffix(4)))
        #expect(context.geohashActivityNotifications.count == 1)
        #expect(context.geohashActivityNotifications.first?.geohash == "u4pruyd")
        #expect(context.geohashActivityNotifications.first?.bodyPreview == "hello geohash")
        #expect(context.lastGeoNotificationAt["u4pruyd"] != nil)

        // A second sampled event inside the cooldown window is fully suppressed.
        let second = try NostrProtocol.createEphemeralGeohashEvent(
            content: "again",
            geohash: "u4pruyd",
            senderIdentity: sender,
            nickname: "alice"
        )
        coordinator.presence.cooldownPerGeohash("u4pruyd", content: "again", event: second)
        await drainMainQueue()
        #expect(context.geohashActivityNotifications.count == 1)
        #expect(context.appendedGeohashMessages.count == 1)

        // Long previews are truncated to the snippet cap with an ellipsis.
        let longContent = String(repeating: "x", count: TransportConfig.uiGeoNotifySnippetMaxLen + 20)
        let third = try NostrProtocol.createEphemeralGeohashEvent(
            content: longContent,
            geohash: "9q8yyk",
            senderIdentity: sender,
            nickname: "alice"
        )
        coordinator.presence.cooldownPerGeohash("9q8yyk", content: longContent, event: third)
        await drainMainQueue()
        #expect(
            context.geohashActivityNotifications.last?.bodyPreview
                == String(repeating: "x", count: TransportConfig.uiGeoNotifySnippetMaxLen) + "…"
        )

        // Wire reaction syntax is formatted into human-readable preview copy.
        let reactionEvent = try NostrProtocol.createEphemeralGeohashEvent(
            content: "[react:12345678:🔥]",
            geohash: "dr5reg",
            senderIdentity: sender,
            nickname: "alice"
        )
        coordinator.presence.cooldownPerGeohash("dr5reg", content: "[react:12345678:🔥]", event: reactionEvent)
        await drainMainQueue()
        #expect(context.geohashActivityNotifications.last?.bodyPreview == "Reacted 🔥")
    }

    @Test @MainActor
    func handleNostrEvent_historyReplayDoesNotTriggerMentionsOrHaptics() async throws {
        let context = MockChatNostrContext()
        let coordinator = ChatNostrCoordinator(context: context)
        let sender = try NostrIdentity.generate()

        let event = try NostrProtocol.createEphemeralGeohashEvent(
            content: "old mention @me",
            geohash: "u4pruyd",
            senderIdentity: sender,
            nickname: "alice"
        )
        coordinator.inbound.handleNostrEvent(event, isHistoryReplay: true)

        #expect(context.handledPublicMessages.count == 1)
        #expect(context.mentionCheckedMessageIDs.isEmpty)
        #expect(context.hapticMessageIDs.isEmpty)
    }

}

private final class StubRelaySession: NostrRelaySessionProtocol {
    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        StubRelayConnection()
    }
}

private final class StubRelayConnection: NostrRelayConnectionProtocol {
    func resume() {}
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {}
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping (Error?) -> Void) {
        completionHandler(nil)
    }
    func receive(completionHandler: @escaping (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {}
    func sendPing(pongReceiveHandler: @escaping (Error?) -> Void) {
        pongReceiveHandler(nil)
    }
}
