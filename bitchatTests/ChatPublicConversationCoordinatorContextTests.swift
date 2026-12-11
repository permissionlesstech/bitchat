//
// ChatPublicConversationCoordinatorContextTests.swift
// bitchatTests
//
// Exercises `ChatPublicConversationCoordinator` against a mock
// `ChatPublicConversationContext` — proving the coordinator works without a
// `ChatViewModel`, following the `ChatDeliveryCoordinatorContextTests` /
// `ChatPrivateConversationCoordinatorContextTests` exemplars.
//
// Scope note: haptics (UIApplication) and the geohash branch of
// `sendPublicRaw` (NostrRelayManager.shared, GeoRelayDirectory.shared) are
// intentionally not exercised here. `checkForMentions` posts through the
// injected context (`notifyMention(from:message:)`) and is covered, as are
// the mesh branch of `sendPublicRaw` and all timeline/store/blocking flows.
//

import Testing
import Foundation
import BitFoundation
@testable import bitchat

// MARK: - Mock Context

/// Lightweight stand-in for `ChatPublicConversationContext` proving that
/// `ChatPublicConversationCoordinator` is testable without a `ChatViewModel`.
@MainActor
private final class MockChatPublicConversationContext: ChatPublicConversationContext {
    // Channel state
    var activeChannel: ChannelID = .mesh
    var currentGeohash: String?
    var nickname = "me"
    var myPeerID = PeerID(str: "0011223344556677")


    // Public conversation store (single-writer intents)
    var conversations: [ConversationID: [BitchatMessage]] = [:]

    func publicMessages(in conversationID: ConversationID) -> [BitchatMessage] {
        conversations[conversationID] ?? []
    }

    @discardableResult
    func appendPublicMessage(_ message: BitchatMessage, to conversationID: ConversationID) -> Bool {
        guard conversations[conversationID]?.contains(where: { $0.id == message.id }) != true else {
            return false
        }
        conversations[conversationID, default: []].append(message)
        return true
    }

    func publicConversationContainsMessage(withID messageID: String, in conversationID: ConversationID) -> Bool {
        conversations[conversationID]?.contains(where: { $0.id == messageID }) == true
    }

    @discardableResult
    func removePublicMessage(withID messageID: String) -> BitchatMessage? {
        for (conversationID, timeline) in conversations {
            guard let index = timeline.firstIndex(where: { $0.id == messageID }) else { continue }
            var updated = timeline
            let removed = updated.remove(at: index)
            conversations[conversationID] = updated
            return removed
        }
        return nil
    }

    func removePublicMessages(fromGeohash geohash: String, where predicate: (BitchatMessage) -> Bool) {
        conversations[.geohash(geohash.lowercased())]?.removeAll(where: predicate)
    }

    private(set) var clearedConversations: [ConversationID] = []
    private(set) var archivePurgeCount = 0

    func clearPublicConversation(_ conversationID: ConversationID) {
        clearedConversations.append(conversationID)
        conversations[conversationID] = []
    }

    func purgeArchivedPublicMessages() {
        archivePurgeCount += 1
    }

    // Private chats
    var privateChats: [PeerID: [BitchatMessage]] = [:]
    var unreadPrivateMessages: Set<PeerID> = []
    private(set) var removedPrivateChats: [PeerID] = []
    private(set) var cleanedUpFileMessageIDs: [String] = []

    func removePrivateChat(_ peerID: PeerID) {
        removedPrivateChats.append(peerID)
        privateChats.removeValue(forKey: peerID)
        unreadPrivateMessages.remove(peerID)
    }

    @discardableResult
    func removePrivateMessage(withID messageID: String) -> BitchatMessage? {
        var removed: BitchatMessage?
        for (peerID, chat) in privateChats {
            guard let message = chat.first(where: { $0.id == messageID }) else { continue }
            removed = removed ?? message
            let remaining = chat.filter { $0.id != messageID }
            if remaining.isEmpty {
                privateChats.removeValue(forKey: peerID)
            } else {
                privateChats[peerID] = remaining
            }
        }
        return removed
    }

    func cleanupLocalFile(forMessage message: BitchatMessage) {
        cleanedUpFileMessageIDs.append(message.id)
    }

    // Geohash participants & presence
    var geoNicknames: [String: String] = [:]
    var isTeleported = false
    var nostrKeyMapping: [PeerID: String] = [:]
    var geoDMGeohashes: [PeerID: String] = [:]
    var geoPeople: [GeoPerson] = []
    var geoParticipantCounts: [String: Int] = [:]
    private(set) var removedGeoParticipants: [String] = []

    func geohashForGeoDM(_ peerID: PeerID) -> String? {
        geoDMGeohashes[peerID]
    }

    // Mirrors `ChatViewModel.removeNostrKeyMappings`: drops only key mappings
    // while leaving `geoDMGeohashes` intact for follow-up unblock routing.
    func removeNostrKeyMappings(matchingPubkeyHexLowercased hex: String) {
        for (key, value) in nostrKeyMapping where value.lowercased() == hex {
            nostrKeyMapping.removeValue(forKey: key)
        }
    }

    func visibleGeoPeople() -> [GeoPerson] {
        geoPeople
    }

    func geoParticipantCount(for geohash: String) -> Int {
        geoParticipantCounts[geohash] ?? 0
    }

    func removeGeoParticipant(pubkeyHex: String) {
        removedGeoParticipants.append(pubkeyHex)
    }

    // Nostr identity & blocking
    var blockedNostrPubkeys: Set<String> = []

    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity {
        Self.dummyIdentity
    }

    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool {
        blockedNostrPubkeys.contains(pubkeyHexLowercased)
    }

    func setNostrBlocked(_ pubkeyHexLowercased: String, isBlocked: Bool) {
        if isBlocked {
            blockedNostrPubkeys.insert(pubkeyHexLowercased)
        } else {
            blockedNostrPubkeys.remove(pubkeyHexLowercased)
        }
    }

    // Mesh transport
    var meshNicknames: [PeerID: String] = [:]
    private(set) var sentMeshMessages: [(content: String, messageID: String)] = []

    func meshPeerNicknames() -> [PeerID: String] {
        meshNicknames
    }

    func sendMeshMessage(_ content: String, mentions: [String], messageID: String, timestamp: Date) {
        sentMeshMessages.append((content, messageID))
    }

    // Inbound public message processing
    var blockedMessageIDs: Set<String> = []
    var rateLimitAllowed = true
    var rateLimiter: MessageRateLimiter?
    var rateLimitNow: ContinuousClock.Instant?
    private(set) var rateLimitChecks: [(senderKey: String, contentKey: String?)] = []
    private(set) var enqueuedMessages: [(messageID: String, conversationID: ConversationID)] = []
    var enqueuedMessageIDs: [String] { enqueuedMessages.map(\.messageID) }
    var stablePeerIDs: [PeerID: PeerID] = [:]

    func isMessageBlocked(_ message: BitchatMessage) -> Bool {
        blockedMessageIDs.contains(message.id)
    }

    func allowPublicMessage(senderKey: String, contentKey: String?) -> Bool {
        rateLimitChecks.append((senderKey, contentKey))
        if rateLimiter != nil {
            let now = rateLimitNow ?? ContinuousClock.now
            return rateLimiter?.allow(senderKey: senderKey, contentKey: contentKey, now: now) ?? true
        }
        return rateLimitAllowed
    }

    let spamFilter = SpamFilter()
    var publicPipeline: PublicMessagePipeline?

    func enqueuePublicMessage(_ message: BitchatMessage, to conversationID: ConversationID) {
        enqueuedMessages.append((message.id, conversationID))
        publicPipeline?.enqueue(message, to: conversationID)
    }

    func cachedStablePeerID(for shortPeerID: PeerID) -> PeerID? {
        stablePeerIDs[shortPeerID]
    }

    // Content dedup & formatting
    var contentTimestamps: [String: Date] = [:]
    private(set) var recordedContentKeys: [(key: String, timestamp: Date)] = []
    private(set) var prewarmedMessageIDs: [String] = []

    func normalizedContentKey(_ content: String) -> String {
        content.lowercased()
    }

    func contentTimestamp(forKey key: String) -> Date? {
        contentTimestamps[key]
    }

    func recordContentKey(_ key: String, timestamp: Date) {
        recordedContentKeys.append((key, timestamp))
    }

    func prewarmMessageFormatting(_ message: BitchatMessage) {
        prewarmedMessageIDs.append(message.id)
    }

    // Notifications
    private(set) var mentionNotifications: [(sender: String, message: String)] = []

    func notifyMention(from sender: String, message: String) {
        mentionNotifications.append((sender, message))
    }

    static let dummyIdentity = NostrIdentity(
        privateKey: Data(repeating: 0x11, count: 32),
        publicKey: Data(repeating: 0x22, count: 32),
        npub: "npub1mock",
        createdAt: Date(timeIntervalSince1970: 0)
    )
}

// MARK: - Helpers

@MainActor
private func makePublicMessage(
    id: String = UUID().uuidString,
    sender: String = "alice",
    content: String = "hello world",
    timestamp: Date = Date(),
    senderPeerID: PeerID? = PeerID(str: "aabbccddeeff0011")
) -> BitchatMessage {
    BitchatMessage(
        id: id,
        sender: sender,
        content: content,
        timestamp: timestamp,
        isRelay: false,
        isPrivate: false,
        senderPeerID: senderPeerID
    )
}

// MARK: - Coordinator Tests Against Mock Context

/// Exercises `ChatPublicConversationCoordinator` against
/// `MockChatPublicConversationContext` — no `ChatViewModel` involved.
struct ChatPublicConversationCoordinatorContextTests {

    @Test @MainActor
    func handlePublicMessage_meshMessage_enqueuesForBatchedStoreCommit() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let message = makePublicMessage(id: "mesh-msg-1", content: "Hello Mesh")

        coordinator.handlePublicMessage(message)

        // Visible-channel arrival: buffered for the batched pipeline flush
        // (which commits to the store), not appended directly.
        #expect(context.rateLimitChecks.count == 1)
        #expect(context.rateLimitChecks.first?.senderKey == "mesh:aabbccddeeff0011")
        #expect(context.rateLimitChecks.first?.contentKey == "hello mesh")
        #expect(context.enqueuedMessages.map(\.messageID) == ["mesh-msg-1"])
        #expect(context.enqueuedMessages.first?.conversationID == .mesh)
        #expect(context.publicMessages(in: .mesh).isEmpty)

        // Already committed to the store: not re-enqueued.
        context.appendPublicMessage(message, to: .mesh)
        coordinator.handlePublicMessage(message)
        #expect(context.enqueuedMessageIDs == ["mesh-msg-1"])
    }

    @Test @MainActor
    func handlePublicMessage_blockedOrRateLimited_dropsMessage() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)

        // Blocked sender: dropped before rate limiting and storage.
        context.blockedMessageIDs = ["blocked-msg"]
        coordinator.handlePublicMessage(makePublicMessage(id: "blocked-msg"))
        #expect(context.rateLimitChecks.isEmpty)
        #expect(context.publicMessages(in: .mesh).isEmpty)
        #expect(context.enqueuedMessageIDs.isEmpty)

        // Rate limited: consulted, then dropped before storage.
        context.rateLimitAllowed = false
        coordinator.handlePublicMessage(makePublicMessage(id: "limited-msg"))
        #expect(context.rateLimitChecks.count == 1)
        #expect(context.publicMessages(in: .mesh).isEmpty)
        #expect(context.enqueuedMessageIDs.isEmpty)
    }

    @Test @MainActor
    func handlePublicMessage_geoMessage_respectsActiveChannel() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let geohash = "u4pruy"
        context.currentGeohash = geohash
        let senderHex = String(repeating: "ab", count: 32)
        let geoMessage = makePublicMessage(
            id: "geo-msg-1",
            content: "geo hello",
            senderPeerID: PeerID(nostr: senderHex)
        )

        // On mesh channel: a background-channel arrival lands in the geohash
        // conversation immediately, with no pipeline batching.
        context.activeChannel = .mesh
        coordinator.handlePublicMessage(geoMessage)
        #expect(context.publicMessages(in: .geohash(geohash)).map(\.id) == ["geo-msg-1"])
        #expect(context.publicMessages(in: .mesh).isEmpty)
        #expect(context.enqueuedMessageIDs.isEmpty)

        // On the matching location channel: enqueued for the batched flush.
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: geohash))
        let second = makePublicMessage(
            id: "geo-msg-2",
            content: "geo again",
            senderPeerID: PeerID(nostr: senderHex)
        )
        coordinator.handlePublicMessage(second)
        #expect(context.enqueuedMessages.map(\.messageID) == ["geo-msg-2"])
        #expect(context.enqueuedMessages.first?.conversationID == .geohash(geohash))
    }

    /// A peer-chosen wire timestamp near UInt64.max comes back from Date as
    /// 2^64 ms; keying an archived echo on it used to trap the main actor —
    /// a remote crash on receipt, and on every launch once archived.
    @Test @MainActor
    func handlePublicMessage_uint64MaxTimestamp_neitherTrapsNorBreaksEchoDedup() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let senderPeerID = PeerID(str: "aabbccddeeff0011")
        // Same conversion as BLEPublicMessageHandler / the archive decoder.
        let wireMax = Date(timeIntervalSince1970: Double(UInt64.max) / 1000)

        // Launch-time echo seeding path.
        coordinator.registerArchivedEcho(senderPeerID: senderPeerID, timestamp: wireMax, content: "echoed")
        // Live path: a copy of the seeded echo is still recognized...
        coordinator.handlePublicMessage(BitchatMessage(
            id: "live-copy",
            sender: "alice",
            content: "echoed",
            timestamp: wireMax,
            isRelay: false,
            senderPeerID: senderPeerID
        ))
        #expect(context.enqueuedMessageIDs.isEmpty)

        // ...and a fresh message with the same timestamp is delivered.
        coordinator.handlePublicMessage(BitchatMessage(
            id: "live-new",
            sender: "alice",
            content: "new",
            timestamp: wireMax,
            isRelay: false,
            senderPeerID: senderPeerID
        ))
        #expect(context.enqueuedMessageIDs == ["live-new"])
    }

    @Test @MainActor
    func archivedEchoKey_isTotalForAnyDate() async {
        let sender = PeerID(str: "aabbccddeeff0011")
        func key(_ date: Date) -> String {
            ChatPublicConversationCoordinator.archivedEchoKey(senderPeerID: sender, timestamp: date, content: "x")
        }

        // Ordinary timestamps keep the integer-millisecond key.
        #expect(key(Date(timeIntervalSince1970: 1_700_000_000.123)) == "aabbccddeeff0011|1700000000123|x")

        // Out-of-range dates key deterministically instead of trapping.
        let extremes = [
            Date(timeIntervalSince1970: Double(UInt64.max) / 1000),
            Date(timeIntervalSince1970: -1),
            Date(timeIntervalSince1970: .infinity),
            Date(timeIntervalSince1970: -.infinity),
            Date(timeIntervalSince1970: .nan),
            .distantFuture,
            .distantPast
        ]
        for date in extremes {
            #expect(key(date).hasPrefix("aabbccddeeff0011|"))
        }
        #expect(key(extremes[0]) != key(Date(timeIntervalSince1970: 1_700_000_000)))
    }

    /// `/clear` on the mesh timeline used to only record a watermark, leaving
    /// the archive on disk for up to its freshness window — so someone who
    /// cleared before a police stop had deleted nothing. It must now erase the
    /// archive behind the timeline.
    @Test @MainActor
    func clearCurrentPublicTimeline_onMesh_erasesTheArchive() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        context.activeChannel = .mesh
        // Clearing the mesh timeline writes MeshEchoSettings.clearedThrough to
        // UserDefaults.standard; don't leak that into other tests or the host app.
        defer { MeshEchoSettings.reset() }

        coordinator.clearCurrentPublicTimeline()

        #expect(context.clearedConversations == [.mesh])
        #expect(context.archivePurgeCount == 1)
    }

    /// Geohash timelines are Nostr-backed and carry no mesh gossip archive, so
    /// clearing one must not reach for it.
    @Test @MainActor
    func clearCurrentPublicTimeline_onGeohash_leavesTheArchiveAlone() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruy"))

        coordinator.clearCurrentPublicTimeline()

        #expect(context.clearedConversations == [.geohash("u4pruy")])
        #expect(context.archivePurgeCount == 0)
    }

    @Test @MainActor
    func blockGeohashUser_purgesMessagesMappingsAndPrivateChats() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let geohash = "u4pruy"
        let hex = String(repeating: "cd", count: 32)
        let senderPeerID = PeerID(nostr: hex)
        let convKey = PeerID(nostr_: hex)
        let geoMessage = makePublicMessage(id: "geo-bad-1", sender: "rude", senderPeerID: senderPeerID)

        context.currentGeohash = geohash
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: geohash))
        context.conversations[.geohash(geohash)] = [geoMessage]
        context.nostrKeyMapping = [senderPeerID: hex, convKey: hex]
        context.privateChats[convKey] = [geoMessage]
        context.unreadPrivateMessages = [convKey]

        coordinator.blockGeohashUser(pubkeyHexLowercased: hex, displayName: "rude#abcd")

        #expect(context.blockedNostrPubkeys.contains(hex))
        #expect(context.removedGeoParticipants == [hex])
        #expect(context.privateChats[convKey] == nil)
        #expect(context.unreadPrivateMessages.isEmpty)
        #expect(context.nostrKeyMapping.isEmpty)
        // The blocked user's message is purged from the geohash conversation
        // (the visible timeline is the same conversation now); a system
        // notice was appended to the active conversation.
        #expect(!context.publicMessages(in: .geohash(geohash)).contains(where: { $0.id == "geo-bad-1" }))
        #expect(context.publicMessages(in: .geohash(geohash)).last?.sender == "system")

        coordinator.unblockGeohashUser(pubkeyHexLowercased: hex, displayName: "rude#abcd")
        #expect(!context.blockedNostrPubkeys.contains(hex))
    }

    @Test @MainActor
    func removeMessage_removesEverywhereAndCleansUpFile() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let peerID = PeerID(str: "0102030405060708")
        let message = makePublicMessage(id: "doomed-msg")
        context.conversations[.mesh] = [message]
        context.privateChats[peerID] = [message]

        coordinator.removeMessage(withID: "doomed-msg", cleanupFile: true)

        #expect(context.publicMessages(in: .mesh).isEmpty)
        #expect(context.privateChats[peerID] == nil)
        #expect(context.cleanedUpFileMessageIDs == ["doomed-msg"])
    }

    @Test @MainActor
    func addPublicSystemMessage_appendsToActiveConversationAndRecordsContentKey() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)

        coordinator.addPublicSystemMessage("Tor Ready")

        #expect(context.publicMessages(in: .mesh).count == 1)
        #expect(context.publicMessages(in: .mesh).first?.sender == "system")
        #expect(context.recordedContentKeys.map(\.key) == ["tor ready"])
    }

    @Test @MainActor
    func sendPublicRaw_onMeshChannel_sendsViaMeshTransport() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)

        coordinator.sendPublicRaw("raw mesh payload")

        #expect(context.sentMeshMessages.count == 1)
        #expect(context.sentMeshMessages.first?.content == "raw mesh payload")
    }

    @Test @MainActor
    func pipelineDelegate_readsAndWritesContextState() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let pipeline = PublicMessagePipeline()
        let message = makePublicMessage(id: "pipeline-msg")
        context.contentTimestamps["key-1"] = Date(timeIntervalSince1970: 42)

        #expect(coordinator.pipeline(pipeline, normalizeContent: "HeLLo") == "hello")
        #expect(coordinator.pipeline(pipeline, contentTimestampForKey: "key-1") == Date(timeIntervalSince1970: 42))

        // Commit lands in the store via the append intent; a duplicate ID
        // reports `false` (the store's dedup contract).
        #expect(coordinator.pipeline(pipeline, commit: message, to: .mesh))
        #expect(context.publicMessages(in: .mesh).map(\.id) == ["pipeline-msg"])
        #expect(!coordinator.pipeline(pipeline, commit: message, to: .mesh))

        coordinator.pipeline(pipeline, recordContentKey: "key-2", timestamp: Date(timeIntervalSince1970: 7))
        #expect(context.recordedContentKeys.map(\.key) == ["key-2"])

        coordinator.pipelinePrewarmMessage(pipeline, message: message)
        #expect(context.prewarmedMessageIDs == ["pipeline-msg"])
    }

    @Test @MainActor
    func currentPublicSenderAndDisplayName_deriveGeoSuffixedIdentity() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let identityHex = MockChatPublicConversationContext.dummyIdentity.publicKeyHex
        let suffix = String(identityHex.suffix(4))

        // Mesh: plain nickname and mesh peer ID.
        let meshSender = coordinator.currentPublicSender()
        #expect(meshSender.name == "me")
        #expect(meshSender.peerID == context.myPeerID)

        // Location channel: suffixed nickname and nostr peer ID.
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        let geoSender = coordinator.currentPublicSender()
        #expect(geoSender.name == "me#\(suffix)")
        #expect(geoSender.peerID == PeerID(nostr: identityHex))

        // Display names: own geo identity, known nickname, and anon fallback.
        context.currentGeohash = "u4pruy"
        #expect(coordinator.displayNameForNostrPubkey(identityHex) == "me#\(suffix)")
        let otherHex = String(repeating: "ef", count: 32)
        context.geoNicknames[otherHex] = "bob"
        #expect(coordinator.displayNameForNostrPubkey(otherHex) == "bob#" + otherHex.suffix(4))
        let unknownHex = String(repeating: "12", count: 32)
        #expect(coordinator.displayNameForNostrPubkey(unknownHex) == "anon#" + unknownHex.suffix(4))
    }
    @Test @MainActor
    func checkForMentions_postsMentionNotificationOnlyForOthersMentioningMe() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)

        // A mention of my nickname from someone else notifies.
        coordinator.checkForMentions(
            BitchatMessage(
                id: "mention-1",
                sender: "alice",
                content: "hey @me",
                timestamp: Date(),
                isRelay: false,
                mentions: ["me"]
            )
        )
        #expect(context.mentionNotifications.count == 1)
        #expect(context.mentionNotifications.first?.sender == "alice")
        #expect(context.mentionNotifications.first?.message == "hey @me")

        // Mentioning someone else does not notify.
        coordinator.checkForMentions(
            BitchatMessage(
                id: "mention-2",
                sender: "alice",
                content: "hey @bob",
                timestamp: Date(),
                isRelay: false,
                mentions: ["bob"]
            )
        )
        #expect(context.mentionNotifications.count == 1)

        // My own message mentioning myself (a gossip replay of my mesh text,
        // stamped with my peer ID) does not notify.
        coordinator.checkForMentions(
            BitchatMessage(
                id: "mention-3",
                sender: "me",
                content: "talking about @me",
                timestamp: Date(),
                isRelay: false,
                senderPeerID: context.myPeerID,
                mentions: ["me"]
            )
        )
        #expect(context.mentionNotifications.count == 1)
    }

    @Test @MainActor
    func checkForMentions_tellsMyOwnMessagesFromNamesakesBySenderID() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let myGeoHex = MockChatPublicConversationContext.dummyIdentity.publicKeyHex
        let namesakeHex = String(repeating: "ef", count: 32)

        // A namesake shown by my bare nickname (multi-hop mesh, or the
        // signed-name fallback) mentioning me still notifies.
        coordinator.checkForMentions(
            BitchatMessage(
                id: "namesake-mesh",
                sender: "me",
                content: "hi @me",
                timestamp: Date(),
                isRelay: false,
                senderPeerID: PeerID(str: "8899aabbccddeeff"),
                mentions: ["me"]
            )
        )
        #expect(context.mentionNotifications.map(\.message) == ["hi @me"])

        // In a location channel, a relay echo of my own geochat message
        // (NostrInboundPipeline.subscribeNostrEvent) stays quiet...
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        context.currentGeohash = "u4pruy"
        coordinator.checkForMentions(
            BitchatMessage(
                id: "own-geo-echo",
                sender: "me#\(myGeoHex.suffix(4))",
                content: "note to @me",
                timestamp: Date(),
                isRelay: false,
                senderPeerID: PeerID(nostr: myGeoHex),
                mentions: ["me"]
            )
        )
        #expect(context.mentionNotifications.map(\.message) == ["hi @me"])

        // ...while a geochat namesake mentioning me notifies.
        coordinator.checkForMentions(
            BitchatMessage(
                id: "namesake-geo",
                sender: "me#\(namesakeHex.suffix(4))",
                content: "yo @me",
                timestamp: Date(),
                isRelay: false,
                senderPeerID: PeerID(nostr: namesakeHex),
                mentions: ["me"]
            )
        )
        #expect(context.mentionNotifications.map(\.message) == ["hi @me", "yo @me"])
    }

    @Test @MainActor
    func checkForMentions_matchesGeohashSuffixAndIgnoresPrivateMessages() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let myGeoHex = MockChatPublicConversationContext.dummyIdentity.publicKeyHex
        let myGeoSuffix = String(myGeoHex.suffix(4))
        let otherHex = String(repeating: "ef", count: 32)
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        context.currentGeohash = "u4pruy"

        // Autocomplete geohash mention (`@me#<geoSuffix>`) must trigger a notification.
        coordinator.checkForMentions(
            BitchatMessage(
                id: "geo-suffix-mention",
                sender: "bob#efef",
                content: "hey @me#\(myGeoSuffix)",
                timestamp: Date(),
                isRelay: false,
                senderPeerID: PeerID(nostr: otherHex),
                mentions: ["me#\(myGeoSuffix)"]
            )
        )
        #expect(context.mentionNotifications.map(\.message) == ["hey @me#\(myGeoSuffix)"])

        // Private messages must never trigger public mention notifications.
        coordinator.checkForMentions(
            BitchatMessage(
                id: "pm-mention",
                sender: "bob",
                content: "hey @me",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: PeerID(str: "1122334455667788"),
                mentions: ["me"]
            )
        )
        #expect(context.mentionNotifications.count == 1)
    }

    @Test @MainActor
    func handlePublicMessage_returnsFalseWhenBlockedRateLimitedOrDuplicate() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)

        let msg = BitchatMessage(
            id: "pub-ret-1",
            sender: "alice",
            content: "hello",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: PeerID(str: "1122334455667788")
        )
        context.blockedMessageIDs = ["pub-ret-1"]
        #expect(!coordinator.handlePublicMessage(msg))

        context.blockedMessageIDs = []
        context.rateLimitAllowed = false
        #expect(!coordinator.handlePublicMessage(msg))

        context.rateLimitAllowed = true
        #expect(coordinator.handlePublicMessage(msg))
        // Duplicate already in store returns false.
        context.appendPublicMessage(msg, to: .mesh)
        #expect(!coordinator.handlePublicMessage(msg))
    }

    // MARK: - Spam filter

    @Test @MainActor
    func handlePublicMessage_floodFromOneSender_hidesSpamAndItsMention() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let words = ["apple", "bridge", "candle", "dolphin", "engine", "forest", "garden"]
        let messages = words.enumerated().map { i, word in
            BitchatMessage(
                id: "flood-\(i)",
                sender: "flooder",
                content: "@me \(word) \(i)",
                timestamp: Date(),
                isRelay: false,
                senderPeerID: PeerID(str: "aabbccddeeff0011"),
                mentions: ["me"]
            )
        }

        for message in messages {
            coordinator.handlePublicMessage(message)
            coordinator.checkForMentions(message)
        }

        // A burst of 6, then the 7th is over the message budget.
        #expect(context.enqueuedMessageIDs == (0..<6).map { "flood-\($0)" })
        #expect(context.mentionNotifications.count == 6)

        // A duplicate of the hidden message keeps its verdict.
        coordinator.handlePublicMessage(messages[6])
        #expect(context.enqueuedMessageIDs.count == 6)
    }

    @Test @MainActor
    func handlePublicMessage_sameTextFromManyGeohashIdentities_hidesTheFourth() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        context.currentGeohash = "u4pruy"

        for i in 0..<5 {
            let pubkey = String(repeating: String(format: "%02x", i + 1), count: 32)
            coordinator.handlePublicMessage(makePublicMessage(
                id: "swarm-\(i)",
                content: "Free sats for everyone at freesats dot example",
                senderPeerID: PeerID(nostr: pubkey)
            ))
        }

        #expect(context.enqueuedMessageIDs == ["swarm-0", "swarm-1", "swarm-2"])
    }

    @Test @MainActor
    func handlePublicMessage_ownEchoesAndLocalNotices_areNotJudged() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)

        // Gossip replays of my own text, stamped with my peer ID.
        for i in 0..<10 {
            coordinator.handlePublicMessage(makePublicMessage(
                id: "own-\(i)",
                sender: "me",
                content: "my own message number \(i)",
                senderPeerID: context.myPeerID
            ))
        }
        #expect(context.enqueuedMessageIDs.count == 10)
        #expect(!context.spamFilter.wasHidden(messageID: "own-9"))
    }

    @Test @MainActor
    func handlePublicMessage_filterOff_letsFloodThrough() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        context.spamFilter.enabled = false

        for i in 0..<10 {
            coordinator.handlePublicMessage(makePublicMessage(id: "off-\(i)", content: String(repeating: "A", count: 40) + "\(i)"))
        }
        #expect(context.enqueuedMessageIDs.count == 10)
    }

    @Test @MainActor
    func clearCurrentPublicTimeline_meshPurgesArchiveButLocationPreservesMeshArchive() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)

        // 1. Clearing a location channel clears only that location timeline and never purges mesh archives.
        let channel = GeohashChannel(level: .city, geohash: "u4pru")
        let geoConv = ConversationID(channelID: .location(channel))
        context.activeChannel = .location(channel)
        context.conversations[geoConv] = [makePublicMessage(id: "geo-1", content: "in city")]
        context.conversations[.mesh] = [makePublicMessage(id: "mesh-1", content: "on mesh")]

        coordinator.clearCurrentPublicTimeline()
        #expect(context.publicMessages(in: geoConv).isEmpty)
        #expect(context.publicMessages(in: .mesh).count == 1)
        #expect(context.archivePurgeCount == 0)

        // 2. Clearing mesh clears .mesh timeline and purges archived public messages.
        context.activeChannel = .mesh
        coordinator.addMeshOnlySystemMessage("mesh notice")
        #expect(context.publicMessages(in: .mesh).count == 2)

        coordinator.clearCurrentPublicTimeline()
        #expect(context.publicMessages(in: .mesh).isEmpty)
        #expect(context.archivePurgeCount == 1)

        // 3. sendPublicRaw targeting a location channel does not route over mesh transport.
        coordinator.sendPublicRaw("hello geo", to: .location(channel))
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(context.sentMeshMessages.isEmpty)
    }

    @Test @MainActor
    func blockAndUnblockGeoDM_routesNoticeToRegisteredGeohashInsteadOfMesh() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let geohash = "u4pruy"
        let hex = String(repeating: "ef", count: 32)
        let senderPeerID = PeerID(nostr: hex)
        let convKey = PeerID(nostr_: hex)
        let geoMessage = makePublicMessage(id: "geo-dm-block-1", sender: "rude", senderPeerID: senderPeerID)

        // Simulates blocking a GeoDM from PrivateMessageListView while the root
        // active channel is .mesh (selectedPublicChannel == nil -> .privateChat(convKey, .mesh)).
        context.activeChannel = .mesh
        context.currentGeohash = nil
        context.geoDMGeohashes[convKey] = geohash
        context.conversations[.geohash(geohash)] = [geoMessage]
        context.nostrKeyMapping = [senderPeerID: hex, convKey: hex]
        context.privateChats[convKey] = [geoMessage]

        let privateTarget = ConversationTarget.privateChat(peerID: convKey, channel: .mesh)
        coordinator.blockGeohashUser(
            pubkeyHexLowercased: hex,
            displayName: "rude#efef",
            target: privateTarget
        )

        #expect(context.publicMessages(in: .mesh).isEmpty)
        #expect(!context.publicMessages(in: .geohash(geohash)).contains(where: { $0.id == "geo-dm-block-1" }))
        #expect(context.publicMessages(in: .geohash(geohash)).last?.sender == "system")

        coordinator.unblockGeohashUser(
            pubkeyHexLowercased: hex,
            displayName: "rude#efef",
            target: privateTarget
        )

        #expect(context.publicMessages(in: .mesh).isEmpty)
        #expect(context.publicMessages(in: .geohash(geohash)).count == 2)
    }

    @Test @MainActor
    func blockGeoDM_withoutKnownGeohash_queuesNoticeInsteadOfPostingToMesh() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let hex = String(repeating: "ab", count: 32)
        let convKey = PeerID(nostr_: hex)

        context.activeChannel = .mesh
        context.currentGeohash = nil

        let privateTarget = ConversationTarget.privateChat(peerID: convKey, channel: .mesh)
        coordinator.blockGeohashUser(
            pubkeyHexLowercased: hex,
            displayName: "anon#abab",
            target: privateTarget
        )
        coordinator.unblockGeohashUser(
            pubkeyHexLowercased: hex,
            displayName: "anon#abab",
            target: privateTarget
        )

        #expect(context.publicMessages(in: .mesh).isEmpty)
    }

    @Test @MainActor
    func blockAndUnblockUnmappedGeoDM_whileAnotherPlaceIsActive_suppressesNoticeAndLeavesCurrentPlaceUntouched() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let activePlace = "9q8yy"
        let hex = String(repeating: "ab", count: 32)
        let senderPeerID = PeerID(nostr: hex)
        let convKey = PeerID(nostr_: hex)
        let unrelatedPlaceMessage = makePublicMessage(
            id: "unrelated-place-msg",
            sender: "anon#abab",
            senderPeerID: senderPeerID
        )

        // Simulates a legacy/unmapped GeoDM (`geoDMGeohashes[convKey] == nil`)
        // while an unrelated Place is active in `currentGeohash`.
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: activePlace))
        context.currentGeohash = activePlace
        context.conversations[.geohash(activePlace)] = [unrelatedPlaceMessage]
        context.nostrKeyMapping = [senderPeerID: hex, convKey: hex]
        context.privateChats[convKey] = [unrelatedPlaceMessage]

        let privateTarget = ConversationTarget.privateChat(peerID: convKey, channel: .mesh)
        coordinator.blockGeohashUser(
            pubkeyHexLowercased: hex,
            displayName: "anon#abab",
            target: privateTarget
        )

        #expect(context.blockedNostrPubkeys.contains(hex))
        #expect(context.privateChats[convKey] == nil)
        #expect(context.publicMessages(in: .geohash(activePlace)).map(\.id) == ["unrelated-place-msg"])
        #expect(context.publicMessages(in: .mesh).isEmpty)

        coordinator.unblockGeohashUser(
            pubkeyHexLowercased: hex,
            displayName: "anon#abab",
            target: privateTarget
        )

        #expect(!context.blockedNostrPubkeys.contains(hex))
        #expect(context.publicMessages(in: .geohash(activePlace)).map(\.id) == ["unrelated-place-msg"])
        #expect(context.publicMessages(in: .mesh).isEmpty)
    }

    @Test @MainActor
    func blockGeohashUser_fromExplicitPublicPlace_routesToTargetPlaceEvenWhenCurrentGeohashDiffers() async {
        let context = MockChatPublicConversationContext()
        let coordinator = ChatPublicConversationCoordinator(context: context)
        let originPlace = GeohashChannel(level: .city, geohash: "u4pruy")
        let otherPlace = GeohashChannel(level: .city, geohash: "9q8yy")
        let hex = String(repeating: "cd", count: 32)
        let senderPeerID = PeerID(nostr: hex)
        let originMessage = makePublicMessage(id: "origin-msg", sender: "rude#cdcd", senderPeerID: senderPeerID)
        let otherMessage = makePublicMessage(id: "other-msg", sender: "rude#cdcd", senderPeerID: senderPeerID)

        context.activeChannel = .location(otherPlace)
        context.currentGeohash = otherPlace.geohash
        context.conversations[.geohash(originPlace.geohash)] = [originMessage]
        context.conversations[.geohash(otherPlace.geohash)] = [otherMessage]
        context.nostrKeyMapping = [senderPeerID: hex]

        coordinator.blockGeohashUser(
            pubkeyHexLowercased: hex,
            displayName: "rude#cdcd",
            target: .publicChannel(.location(originPlace))
        )

        #expect(!context.publicMessages(in: .geohash(originPlace.geohash)).contains(where: { $0.id == "origin-msg" }))
        #expect(context.publicMessages(in: .geohash(originPlace.geohash)).last?.sender == "system")
        #expect(context.publicMessages(in: .geohash(otherPlace.geohash)).map(\.id) == ["other-msg"])
    }

    @Test @MainActor
    func handlePublicMessage_productionLimiterAndPipeline_retainPublicReactionsWhileBlockingSpam() async {
        let context = MockChatPublicConversationContext()
        let pipeline = PublicMessagePipeline()
        context.publicPipeline = pipeline
        context.rateLimiter = MessageRateLimiter(
            senderCapacity: TransportConfig.uiSenderRateBucketCapacity,
            senderRefillPerSec: TransportConfig.uiSenderRateBucketRefillPerSec,
            contentCapacity: TransportConfig.uiContentRateBucketCapacity,
            contentRefillPerSec: TransportConfig.uiContentRateBucketRefillPerSec
        )
        let coordinator = ChatPublicConversationCoordinator(context: context)
        pipeline.delegate = coordinator
        defer { pipeline.reset() }

        let channel = GeohashChannel(level: .city, geohash: "u4pruy")
        let geoConv = ConversationID(channelID: .location(channel))
        context.activeChannel = .location(channel)
        context.currentGeohash = "u4pruy"

        let now = Date()
        let clockStart = ContinuousClock.now
        context.rateLimitNow = clockStart
        let targetID = "7831339C-1111-2222-3333-444455556666"
        let reactionPayload = MessageInteractionCodec.encodeReaction(emoji: "👍", toMessageID: targetID)

        // Rapid same-sender reaction toggles (<1s) + 5 other users sending identical reactions all commit.
        let bobKey = String(repeating: "11", count: 32)
        for i in 0..<3 {
            let offset = Double(i) * 0.1
            context.rateLimitNow = clockStart.advanced(by: .milliseconds(Int(offset * 1_000)))
            coordinator.handlePublicMessage(makePublicMessage(
                id: "react-toggle-\(i)",
                sender: "bob#1111",
                content: reactionPayload,
                timestamp: now.addingTimeInterval(offset),
                senderPeerID: PeerID(nostr: bobKey)
            ))
        }
        for i in 0..<5 {
            let pubkey = String(repeating: String(format: "%02x", i + 2), count: 32)
            let offset = 0.4 + Double(i) * 0.05
            context.rateLimitNow = clockStart.advanced(by: .milliseconds(Int(offset * 1_000)))
            coordinator.handlePublicMessage(makePublicMessage(
                id: "react-peer-\(i)",
                sender: "peer\(i)",
                content: reactionPayload,
                timestamp: now.addingTimeInterval(offset),
                senderPeerID: PeerID(nostr: pubkey)
            ))
        }

        pipeline.flushIfNeeded()
        let committedIDs = Set(context.publicMessages(in: geoConv).map(\.id))
        for i in 0..<3 { #expect(committedIDs.contains("react-toggle-\(i)")) }
        for i in 0..<5 { #expect(committedIDs.contains("react-peer-\(i)")) }

        // Negative guards: identical trailing-text reaction spam still hits contentBuckets on the 4th sender,
        // and a single sender flooding >5 rapid valid reactions hits senderBuckets.
        let later = now.addingTimeInterval(2.0)
        context.rateLimitNow = clockStart.advanced(by: .seconds(2))
        for i in 0..<4 {
            let pubkey = String(repeating: String(format: "%02x", i + 40), count: 32)
            coordinator.handlePublicMessage(makePublicMessage(
                id: "fake-react-\(i)",
                sender: "faker\(i)",
                content: "[react:7831339C:👍] buy widgets now",
                timestamp: later,
                senderPeerID: PeerID(nostr: pubkey)
            ))
        }
        let burstFlooder = String(repeating: "bb", count: 32)
        for i in 0..<6 {
            coordinator.handlePublicMessage(makePublicMessage(
                id: "react-flood-\(i)",
                sender: "flooder",
                content: "[react:7831339C:🔥]",
                timestamp: later,
                senderPeerID: PeerID(nostr: burstFlooder)
            ))
        }

        pipeline.flushIfNeeded()
        let afterSpamIDs = Set(context.publicMessages(in: geoConv).map(\.id))
        #expect(afterSpamIDs.contains("fake-react-2"))
        #expect(!afterSpamIDs.contains("fake-react-3"))
        #expect(afterSpamIDs.contains("react-flood-4"))
        #expect(!afterSpamIDs.contains("react-flood-5"))
    }

    @Test @MainActor
    func handlePublicMessage_remoteSystemSenderReactionSpoofIsRateLimitedAndFiltered() {
        let context = MockChatPublicConversationContext()
        let pipeline = PublicMessagePipeline()
        context.publicPipeline = pipeline
        context.rateLimiter = MessageRateLimiter(
            senderCapacity: TransportConfig.uiSenderRateBucketCapacity,
            senderRefillPerSec: TransportConfig.uiSenderRateBucketRefillPerSec,
            contentCapacity: TransportConfig.uiContentRateBucketCapacity,
            contentRefillPerSec: TransportConfig.uiContentRateBucketRefillPerSec
        )
        let coordinator = ChatPublicConversationCoordinator(context: context)
        pipeline.delegate = coordinator
        defer { pipeline.reset() }

        context.activeChannel = .mesh
        let baseDate = Date().addingTimeInterval(-120)
        let clockStart = ContinuousClock.now
        context.rateLimitNow = clockStart

        // 1. Remote peers announcing nickname "system" get a non-nil contentKey and hit contentBuckets on the 4th peer.
        for i in 0..<4 {
            let peerID = PeerID(str: String(format: "cc%014x", i + 1))
            let accepted = coordinator.handlePublicMessage(makePublicMessage(
                id: "sys-rate-\(i)",
                sender: "system",
                content: "[react:7831339C:👍]",
                timestamp: baseDate,
                senderPeerID: peerID
            ))
            #expect(accepted == (i < 3))
        }
        #expect(context.rateLimitChecks.count == 4)
        #expect(context.rateLimitChecks.allSatisfy { $0.contentKey != nil })
        #expect(!context.spamFilter.wasHidden(messageID: "sys-rate-3"))

        // 2. Spaced past MessageRateLimiter refill, SpamFilter still treats "system" reaction payloads as text.
        for i in 0..<4 {
            let offsetSeconds = 10 * (i + 1)
            context.rateLimitNow = clockStart.advanced(by: .seconds(offsetSeconds))
            let peerID = PeerID(str: String(format: "dd%014x", i + 1))
            let accepted = coordinator.handlePublicMessage(makePublicMessage(
                id: "sys-spam-\(i)",
                sender: "system",
                content: "[react:AABBCCDD:🔥]",
                timestamp: baseDate.addingTimeInterval(TimeInterval(offsetSeconds)),
                senderPeerID: peerID
            ))
            #expect(accepted == (i < 3))
        }
        #expect(context.spamFilter.wasHidden(messageID: "sys-spam-3"))

        // 3. Same-sender rapid duplicates from a "system" peer still collapse in PublicMessagePipeline.
        let dupPeer = PeerID(str: "ee00000000000001")
        let dupTime = baseDate.addingTimeInterval(60)
        context.rateLimitNow = clockStart.advanced(by: .seconds(60))
        #expect(coordinator.handlePublicMessage(makePublicMessage(
            id: "sys-dup-0",
            sender: "system",
            content: "[react:11223344:🎉]",
            timestamp: dupTime,
            senderPeerID: dupPeer
        )))
        #expect(coordinator.handlePublicMessage(makePublicMessage(
            id: "sys-dup-1",
            sender: "system",
            content: "[react:11223344:🎉]",
            timestamp: dupTime.addingTimeInterval(0.2),
            senderPeerID: dupPeer
        )))

        pipeline.flushIfNeeded()
        let committedIDs = Set(context.publicMessages(in: .mesh).map(\.id))
        #expect(committedIDs.contains("sys-dup-0"))
        #expect(!committedIDs.contains("sys-dup-1"))
    }

    @Test @MainActor
    func handlePublicMessage_forgedReactionMentionsAndHapticsAreSuppressedAndThrottled() {
        let context = MockChatPublicConversationContext()
        let pipeline = PublicMessagePipeline()
        context.publicPipeline = pipeline
        context.rateLimiter = MessageRateLimiter(
            senderCapacity: TransportConfig.uiSenderRateBucketCapacity,
            senderRefillPerSec: TransportConfig.uiSenderRateBucketRefillPerSec,
            contentCapacity: TransportConfig.uiContentRateBucketCapacity,
            contentRefillPerSec: TransportConfig.uiContentRateBucketRefillPerSec
        )
        let coordinator = ChatPublicConversationCoordinator(context: context)
        pipeline.delegate = coordinator
        defer { pipeline.reset() }

        context.activeChannel = .mesh
        let now = Date()
        let clockStart = ContinuousClock.now
        context.rateLimitNow = clockStart

        let mentionSpoofs = [
            ("[react:@me:👍]", ["me"]),
            ("[react:7831339C:@me]", ["me"]),
            ("[react:@me:👍" + String(repeating: "\u{0301}", count: 90) + "]", ["me"])
        ]
        for (idx, (payload, mentions)) in mentionSpoofs.enumerated() {
            for sybil in 0..<4 {
                let msg = BitchatMessage(
                    id: "mention-spoof-\(idx)-\(sybil)",
                    sender: "sybil\(sybil)",
                    content: payload,
                    timestamp: now,
                    isRelay: false,
                    senderPeerID: PeerID(str: String(format: "e%x%014x", idx, sybil + 1)),
                    mentions: mentions
                )
                let accepted = coordinator.handlePublicMessage(msg)
                #expect(accepted == (sybil < 3))
                coordinator.checkForMentions(msg)
            }
        }
        #expect(context.mentionNotifications.isEmpty)

        // Real non-reaction mention still notifies.
        let genuineMention = BitchatMessage(
            id: "genuine-mention",
            sender: "alice",
            content: "hello @me",
            timestamp: now,
            isRelay: false,
            senderPeerID: PeerID(str: "f100000000000001"),
            mentions: ["me"]
        )
        #expect(coordinator.handlePublicMessage(genuineMention))
        coordinator.checkForMentions(genuineMention)
        #expect(context.mentionNotifications.count == 1)

        // Hug/slap payloads hidden as reaction syntax never trigger haptics, and hit contentBuckets on the 4th sybil.
        let hapticSpoofs = ["[react:hugs you:🫂]", "[react:slaps you around:🐟]"]
        for (idx, payload) in hapticSpoofs.enumerated() {
            for sybil in 0..<4 {
                let msg = BitchatMessage(
                    id: "haptic-spoof-\(idx)-\(sybil)",
                    sender: "sybil\(sybil)",
                    content: payload,
                    timestamp: now,
                    isRelay: false,
                    senderPeerID: PeerID(str: String(format: "f%x%014x", idx + 2, sybil + 1))
                )
                let accepted = coordinator.handlePublicMessage(msg)
                #expect(accepted == (sybil < 3))
                #expect(coordinator.actionHapticKind(for: msg) == nil)
            }
        }

        // Genuine hug/slap action messages still resolve their haptic kind.
        let genuineHug = makePublicMessage(id: "genuine-hug", sender: "alice", content: "alice hugs you 🫂", timestamp: now)
        let genuineSlap = makePublicMessage(id: "genuine-slap", sender: "alice", content: "alice slaps you around 🐟", timestamp: now)
        #expect(coordinator.actionHapticKind(for: genuineHug) == .hug)
        #expect(coordinator.actionHapticKind(for: genuineSlap) == .slap)
    }
}
