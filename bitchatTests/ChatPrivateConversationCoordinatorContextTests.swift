//
// ChatPrivateConversationCoordinatorContextTests.swift
// bitchatTests
//
// Exercises `ChatPrivateConversationCoordinator` against a mock
// `ChatPrivateConversationContext` — proving the coordinator works without a
// `ChatViewModel`, following the `ChatDeliveryCoordinatorContextTests` exemplar.
//

import Testing
import CryptoKit
import Foundation
import BitFoundation
@testable import bitchat

// MARK: - Mock Context

/// Lightweight stand-in for `ChatPrivateConversationContext` proving that
/// `ChatPrivateConversationCoordinator` is testable without a `ChatViewModel`.
@MainActor
private final class MockChatPrivateConversationContext: ChatPrivateConversationContext {
    // Conversation state
    var privateChats: [PeerID: [BitchatMessage]] = [:]
    var sentReadReceipts: Set<String> = []
    var sentGeoDeliveryAcks: Set<NostrInboundDMKey> = []
    var pendingPushHandoffAckIDs: Set<String> = []
    var unreadPrivateMessages: Set<PeerID> = []
    var selectedPrivateChatPeer: PeerID?
    var isAppActive = true
    var sendReadReceiptsEnabled = true
    var nickname = "me"
    var activeChannel: ChannelID = .mesh
    var nostrKeyMapping: [PeerID: String] = [:]

    private(set) var withheldReadReceipts: Set<String> = []
    // Mirrors `ChatViewModel`: each `nostr_` thread keeps its own records;
    // mesh and Noise-key threads use the plain sets.
    private(set) var scopedReadReceipts: Set<ScopedReadReceipt> = []
    private(set) var scopedWithheldReadReceipts: Set<ScopedReadReceipt> = []

    private func readRecord(_ messageID: String, in peerID: PeerID) -> ScopedReadReceipt? {
        ScopedReadReceipt.threadID(for: peerID).map { ScopedReadReceipt(threadID: $0, messageID: messageID) }
    }

    func hasHandledRead(_ messageID: String, in peerID: PeerID) -> Bool {
        guard let record = readRecord(messageID, in: peerID) else { return sentReadReceipts.contains(messageID) }
        return scopedReadReceipts.contains(record)
    }

    @discardableResult
    func markReadReceiptSent(_ messageID: String, in peerID: PeerID) -> Bool {
        guard let record = readRecord(messageID, in: peerID) else { return sentReadReceipts.insert(messageID).inserted }
        return scopedReadReceipts.insert(record).inserted
    }

    @discardableResult
    func markReadReceiptWithheld(_ messageID: String, in peerID: PeerID) -> Bool {
        guard let record = readRecord(messageID, in: peerID) else {
            guard sentReadReceipts.insert(messageID).inserted else { return false }
            withheldReadReceipts.insert(messageID)
            return true
        }
        guard scopedReadReceipts.insert(record).inserted else { return false }
        scopedWithheldReadReceipts.insert(record)
        return true
    }

    @discardableResult
    func markGeoDeliveryAckSent(_ messageID: String, fromIdentity identityPubkeyHex: String) -> Bool {
        sentGeoDeliveryAcks.insert(
            NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identityPubkeyHex)
        ).inserted
    }

    func hasSentGeoDeliveryAck(_ messageID: String, fromIdentity identityPubkeyHex: String) -> Bool {
        sentGeoDeliveryAcks.contains(
            NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identityPubkeyHex)
        )
    }

    func unmarkGeoDeliveryAckSent(_ messageID: String, fromIdentity identityPubkeyHex: String) {
        sentGeoDeliveryAcks.remove(
            NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identityPubkeyHex)
        )
    }

    func recordPendingPushHandoffAck(_ messageID: String) {
        pendingPushHandoffAckIDs.insert(messageID)
    }

    func hasPendingPushHandoffAck(_ messageID: String) -> Bool {
        pendingPushHandoffAckIDs.contains(messageID)
    }

    @discardableResult
    func consumePendingPushHandoffAck(_ messageID: String) -> Bool {
        pendingPushHandoffAckIDs.remove(messageID) != nil
    }

    func handOffSelectedPrivateChat(from oldPeerIDs: [PeerID], to newPeerID: PeerID) {
        guard oldPeerIDs.contains(where: { selectedPrivateChatPeer == $0 }) else { return }
        selectedPrivateChatPeer = newPeerID
    }


    // Conversation store intents (mirror `ConversationStore` semantics:
    // ordered insert, dedup by ID, no-downgrade status, unread carry on
    // migrate) while recording calls for assertions.
    private(set) var upsertedMessages: [(messageID: String, peerID: PeerID)] = []
    private(set) var migratedChats: [(from: PeerID, to: PeerID)] = []

    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool {
        var chat = privateChats[peerID] ?? []
        guard !chat.contains(where: { $0.id == message.id }) else {
            privateChats[peerID] = chat
            return false
        }
        let index = chat.firstIndex(where: { $0.timestamp > message.timestamp }) ?? chat.count
        chat.insert(message, at: index)
        privateChats[peerID] = chat
        return true
    }

    func upsertPrivateMessage(_ message: BitchatMessage, in peerID: PeerID) {
        upsertedMessages.append((message.id, peerID))
        if var chat = privateChats[peerID],
           let index = chat.firstIndex(where: { $0.id == message.id }) {
            chat[index] = message
            privateChats[peerID] = chat
        } else {
            appendPrivateMessage(message, to: peerID)
        }
    }

    @discardableResult
    func setPrivateDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String, peerID: PeerID) -> Bool {
        guard var chat = privateChats[peerID],
              let index = chat.firstIndex(where: { $0.id == messageID }) else {
            return false
        }
        if Conversation.shouldSkipStatusUpdate(current: chat[index].deliveryStatus, new: status) {
            return false
        }
        chat[index].deliveryStatus = status
        privateChats[peerID] = chat
        return true
    }

    func markPrivateChatUnread(_ peerID: PeerID) {
        unreadPrivateMessages.insert(peerID)
    }

    func markPrivateChatRead(_ peerID: PeerID) {
        unreadPrivateMessages.remove(peerID)
    }

    func migratePrivateChat(from oldPeerID: PeerID, to newPeerID: PeerID) {
        migratedChats.append((oldPeerID, newPeerID))
        guard oldPeerID != newPeerID, let source = privateChats[oldPeerID] else { return }
        for message in source {
            appendPrivateMessage(message, to: newPeerID)
        }
        if privateChats[newPeerID] == nil {
            privateChats[newPeerID] = []
        }
        let wasUnread = unreadPrivateMessages.contains(oldPeerID)
        privateChats.removeValue(forKey: oldPeerID)
        unreadPrivateMessages.remove(oldPeerID)
        if wasUnread {
            unreadPrivateMessages.insert(newPeerID)
        }
    }

    var deletedMessageIDs: Set<String> = []
    func isDeletedPrivateMessage(messageID: String, peerID: PeerID, senderPubkey: String?, timestamp: Date) -> Bool {
        deletedMessageIDs.contains(messageID)
    }

    // Peers & identity
    var myPeerID = PeerID(str: "0011223344556677")
    var nicknamesByPeerID: [PeerID: String] = [:]
    var connectedPeers: Set<PeerID> = []
    var reachablePeers: Set<PeerID> = []
    var blockedPeers: Set<PeerID> = []
    var noiseKeysByPeerID: [PeerID: Data] = [:]
    var offlineStablePeerIDs: [PeerID: PeerID] = [:]
    var fingerprintsByPeerID: [PeerID: String] = [:]
    private(set) var clearedFingerprints: [PeerID] = []

    func peerNickname(for peerID: PeerID) -> String? { nicknamesByPeerID[peerID] }
    func isPeerConnected(_ peerID: PeerID) -> Bool { connectedPeers.contains(peerID) }
    func isPeerReachable(_ peerID: PeerID) -> Bool { reachablePeers.contains(peerID) }
    func isPeerBlocked(_ peerID: PeerID) -> Bool { blockedPeers.contains(peerID) }
    func noisePublicKey(for peerID: PeerID) -> Data? { noiseKeysByPeerID[peerID] }
    func offlineStablePeerID(for shortPeerID: PeerID) -> PeerID? { offlineStablePeerIDs[shortPeerID] }
    func getFingerprint(for peerID: PeerID) -> String? { fingerprintsByPeerID[peerID] }
    func storedFingerprint(for peerID: PeerID) -> String? { fingerprintsByPeerID[peerID] }

    func clearStoredFingerprint(for peerID: PeerID) {
        fingerprintsByPeerID.removeValue(forKey: peerID)
        clearedFingerprints.append(peerID)
    }

    // Nostr identity
    var blockedNostrPubkeys: Set<String> = []
    var displayNamesByPubkey: [String: String] = [:]
    var geohashesByGeoDM: [PeerID: String] = [:]
    var nostrRelayConnected = true
    var nostrOutboundAllowed = true
    var myNostrIdentityOverride: NostrIdentity?
    let mySigningPrivateKey = Curve25519.Signing.PrivateKey()
    lazy var mySigningKeyOverride: Data = mySigningPrivateKey.publicKey.rawRepresentation
    private(set) var sentNostrRouteExchanges: [(payload: Data, peerID: PeerID)] = []
    private(set) var storedNostrPeerRoutes: [(noiseKey: Data, nostrPubkey: String, nickname: String)] = []

    var isStealthMode = false
    private(set) var currentNostrIdentityCallCount = 0

    var isNostrRelayConnected: Bool { nostrRelayConnected }
    var isNostrOutboundAllowed: Bool { nostrOutboundAllowed }
    func currentNostrIdentity() -> NostrIdentity? {
        currentNostrIdentityCallCount += 1
        return myNostrIdentityOverride
    }
    func geohashForGeoDM(_ peerID: PeerID) -> String? { geohashesByGeoDM[peerID] }
    func isOutgoingPrivateMessage(_ messageID: String, toAny peerIDs: Set<PeerID>) -> Bool {
        peerIDs.contains { peerID in
            privateMessages(for: peerID).contains { $0.id == messageID && $0.senderPeerID == myPeerID }
        }
    }
    func mySigningPublicKey() -> Data { mySigningKeyOverride }
    func noiseSignData(_ data: Data) -> Data? {
        try? mySigningPrivateKey.signature(for: data)
    }
    func sendNostrRouteExchangePayload(_ payload: Data, to peerID: PeerID) {
        sentNostrRouteExchanges.append((payload, peerID))
    }
    func storeNostrPeerRoute(noiseKey: Data, nostrPubkey: String, nickname: String, authenticatedOverNoise: Bool) {
        storedNostrPeerRoutes.append((noiseKey, nostrPubkey, nickname))
    }
    func hasStoredNostrPeerRoute(forNoiseKey noiseKey: Data) -> Bool {
        storedNostrPeerRoutes.contains { $0.noiseKey == noiseKey }
    }
    func storedNostrPubkeyDiffers(forNoiseKey _: Data, from _: String) -> Bool { false }
    var nostrBindingStoresLoaded: Bool { true }
    func waitForNostrBindingStores() async -> Bool { true }

    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool {
        blockedNostrPubkeys.contains(pubkeyHexLowercased)
    }

    func displayNameForNostrPubkey(_ pubkeyHex: String) -> String {
        displayNamesByPubkey[pubkeyHex] ?? "anon"
    }

    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity { Self.dummyIdentity }

    // Routing & acknowledgements
    private(set) var routedPrivateMessages: [(content: String, peerID: PeerID, messageID: String)] = []
    private(set) var meshReadReceipts: [(messageID: String, peerID: PeerID)] = []
    var routeReadReceiptResult = true
    private(set) var geoPrivateMessages: [(content: String, recipientHex: String, messageID: String)] = []
    private(set) var geoDeliveryAcks: [(messageID: String, recipientHex: String, fromPubkeyHex: String)] = []
    private(set) var geoReadReceipts: [(messageID: String, recipientHex: String)] = []
    var queuedMessageIDsByPeerID: [PeerID: Set<String>] = [:]
    private(set) var deliveryAckAttempts: [(messageID: String, peerIDs: [PeerID])] = []
    private(set) var deliveredMessageIDs: [String] = []

    func routePrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String) {
        routedPrivateMessages.append((content, peerID, messageID))
    }

    @discardableResult
    func markMessageDelivered(_ messageID: String, for peerIDs: [PeerID]) -> Bool {
        deliveryAckAttempts.append((messageID, peerIDs))
        var cleared = false
        for peerID in Set(peerIDs) {
            guard var queued = queuedMessageIDsByPeerID[peerID],
                  queued.remove(messageID) != nil else { continue }
            queuedMessageIDsByPeerID[peerID] = queued.isEmpty ? nil : queued
            cleared = true
        }
        if cleared {
            deliveredMessageIDs.append(messageID)
        }
        return cleared
    }

    @discardableResult
    func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool {
        meshReadReceipts.append((receipt.originalMessageID, peerID))
        return routeReadReceiptResult
    }

    var geoDMConfirmDecision: Bool = true
    var deferGeoDMConfirmation = false
    private(set) var pendingGeoDMConfirmations: [@MainActor (Bool) -> Void] = []

    func sendGeohashPrivateMessage(_ content: String, toRecipientHex recipientHex: String, from identity: NostrIdentity, messageID: String) {
        geoPrivateMessages.append((content, recipientHex, messageID))
    }

    func sendGeohashPrivateMessageConfirmed(
        _ content: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        messageID: String,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        geoPrivateMessages.append((content, recipientHex, messageID))
        if deferGeoDMConfirmation {
            pendingGeoDMConfirmations.append(completion)
        } else {
            completion(geoDMConfirmDecision)
        }
    }

    func sendGeohashDeliveryAck(for messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity) {
        geoDeliveryAcks.append((messageID, recipientHex, identity.publicKeyHex))
    }

    func sendGeohashReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity) {
        geoReadReceipts.append((messageID, recipientHex))
    }

    // Favorites & notifications
    var favoriteRelationshipsByNoiseKey: [Data: FavoritesPersistenceService.FavoriteRelationship] = [:]
    var favoritesClearGeneration: UInt64 = 0
    var favoriteNoiseKeysByNostrKey: [String: Data] = [:]
    var myNoiseKey = Data(repeating: 0x01, count: 32)
    private(set) var registeredFriendInvites: [FriendInvite] = []
    private(set) var peerFavoritedUsUpdates: [(noiseKey: Data, favorited: Bool, nickname: String, nostrPublicKey: String?)] = []
    private(set) var privateMessageNotifications: [(senderName: String, message: String, peerID: PeerID)] = []

    func registerVerifiedFriendInviteIdentity(_ invite: FriendInvite, pinSigningKey _: Bool) {
        registeredFriendInvites.append(invite)
    }

    func favoriteNoiseKey(forNostrPubkey nostrPubkey: String) -> Data? {
        favoriteNoiseKeysByNostrKey[nostrPubkey] ?? favoriteNoiseKeysByNostrKey[nostrPubkey.lowercased()]
    }

    func myNoisePublicKey() -> Data {
        myNoiseKey
    }

    func favoriteRelationship(forNoiseKey noiseKey: Data) -> FavoritesPersistenceService.FavoriteRelationship? {
        favoriteRelationshipsByNoiseKey[noiseKey]
    }

    func favoriteRelationship(forPeerID peerID: PeerID) -> FavoritesPersistenceService.FavoriteRelationship? {
        favoriteRelationshipsByNoiseKey.first(where: { PeerID(publicKey: $0.key) == peerID })?.value
    }

    func updatePeerFavoritedUs(noiseKey: Data, favorited: Bool, nickname: String, nostrPublicKey: String?) {
        peerFavoritedUsUpdates.append((noiseKey, favorited, nickname, nostrPublicKey))
    }

    private(set) var privateMessageCatchUpFlags: [Bool] = []

    func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID) {
        privateMessageNotifications.append((senderName, message, peerID))
        privateMessageCatchUpFlags.append(false)
    }

    func notifyPrivateMessage(from senderName: String, message: String, peerID: PeerID, isCatchUp: Bool) {
        privateMessageNotifications.append((senderName, message, peerID))
        privateMessageCatchUpFlags.append(isCatchUp)
    }

    // System messages
    private(set) var privateSystemMessages: [(content: String, peerID: PeerID)] = []
    private(set) var absorbedPrivateVoiceNotes: [BitchatMessage] = []
    var shouldAbsorbPrivateVoiceNote: (BitchatMessage) -> Bool = { _ in false }

    func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID) {
        privateSystemMessages.append((content, peerID))
    }

    func absorbFinalizedPrivateVoiceNote(_ message: BitchatMessage) -> Bool {
        absorbedPrivateVoiceNotes.append(message)
        return shouldAbsorbPrivateVoiceNote(message)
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
private func makeIncomingMessage(
    id: String,
    sender: String = "alice",
    content: String = "hello",
    timestamp: Date = Date(),
    senderPeerID: PeerID? = nil,
    recipientNickname: String? = "me"
) -> BitchatMessage {
    BitchatMessage(
        id: id,
        sender: sender,
        content: content,
        timestamp: timestamp,
        isRelay: false,
        isPrivate: true,
        recipientNickname: recipientNickname,
        senderPeerID: senderPeerID,
        deliveryStatus: .delivered(to: "me", at: timestamp)
    )
}

/// A fixed local Nostr identity. Nothing in these tests checks the keys.
private func makeLocalIdentity(_ byte: UInt8, npub: String) -> NostrIdentity {
    NostrIdentity(
        privateKey: Data(repeating: byte, count: 32),
        publicKey: Data(repeating: byte &+ 1, count: 32),
        npub: npub,
        createdAt: Date(timeIntervalSince1970: 0)
    )
}

private func privateMessagePayload(id: String, content: String = "hi") throws -> NoisePayload {
    NoisePayload(
        type: .privateMessage,
        data: try #require(PrivateMessagePacket(messageID: id, content: content).encode())
    )
}

private func isDelivered(_ status: DeliveryStatus?, to expected: String) -> Bool {
    if case .delivered(let to, _) = status { return to == expected }
    return false
}

private func isRead(_ status: DeliveryStatus?, by expected: String) -> Bool {
    if case .read(let by, _) = status { return by == expected }
    return false
}

private func makeFavoriteRelationship(
    noiseKey: Data,
    nostrPublicKey: String? = nil,
    nickname: String = "alice",
    isFavorite: Bool = false,
    theyFavoritedUs: Bool = false
) -> FavoritesPersistenceService.FavoriteRelationship {
    FavoritesPersistenceService.FavoriteRelationship(
        peerNoisePublicKey: noiseKey,
        peerNostrPublicKey: nostrPublicKey,
        peerNickname: nickname,
        isFavorite: isFavorite,
        theyFavoritedUs: theyFavoritedUs,
        favoritedAt: Date(timeIntervalSince1970: 0),
        lastUpdated: Date(timeIntervalSince1970: 0)
    )
}

// MARK: - Coordinator Tests Against Mock Context

/// Exercises `ChatPrivateConversationCoordinator` against
/// `MockChatPrivateConversationContext` with no `ChatViewModel`. Scoped to the
/// pure-state and ack flows plus — now that notifications and favorites are
/// injected through the context (`notifyPrivateMessage`,
/// `favoriteRelationship(forNoiseKey:)`, `updatePeerFavoritedUs`) — the
/// notification and favorite-transition flows that previously required the
/// live singletons.
struct ChatPrivateConversationCoordinatorContextTests {

    @Test @MainActor
    func addMessageToPrivateChats_upsertsByIdAndSanitizes() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let peerID = PeerID(str: "0102030405060708")

        let original = makeIncomingMessage(id: "m1", content: "first")
        coordinator.addMessageToPrivateChatsIfNeeded(original, targetPeerID: peerID)
        #expect(context.privateChats[peerID]?.map(\.id) == ["m1"])

        // Same id again must replace in place, not append a duplicate.
        let updated = makeIncomingMessage(id: "m1", content: "edited")
        coordinator.addMessageToPrivateChatsIfNeeded(updated, targetPeerID: peerID)
        #expect(context.privateChats[peerID]?.count == 1)
        #expect(context.privateChats[peerID]?.first?.content == "edited")

        // A different id appends.
        coordinator.addMessageToPrivateChatsIfNeeded(makeIncomingMessage(id: "m2"), targetPeerID: peerID)
        #expect(context.privateChats[peerID]?.map(\.id) == ["m1", "m2"])
        // Every add went through the store's upsert intent.
        #expect(context.upsertedMessages.map(\.peerID) == [peerID, peerID, peerID])
        #expect(context.upsertedMessages.map(\.messageID) == ["m1", "m1", "m2"])

        #expect(coordinator.isDuplicateMessage("m1", targetPeerID: peerID))
        #expect(!coordinator.isDuplicateMessage("m3", targetPeerID: peerID))
        // Another peer's thread may hold the same ID as a different message.
        #expect(!coordinator.isDuplicateMessage("m1", targetPeerID: PeerID(str: "1112131415161718")))
    }

    /// A mesh resend of a message that first came over Nostr into a `nostr_`
    /// account thread, before that sender key was bound to the peer, is not
    /// shown twice. A location thread with the same key stays apart.
    @Test @MainActor
    func meshPrivateMessage_dedupsAgainstBoundAccountThreadButNotLocationThread() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xE2, count: 32)
        let shortPeerID = PeerID(hexData: noiseKey).toShort()
        context.noiseKeysByPeerID[shortPeerID] = noiseKey
        let accountPubkey = String(repeating: "e2", count: 32)
        let accountThread = PeerID(nostr_: accountPubkey)
        context.nostrKeyMapping[accountThread] = accountPubkey
        context.favoriteNoiseKeysByNostrKey[accountPubkey] = noiseKey
        context.privateChats[accountThread] = [makeIncomingMessage(id: "over-nostr", senderPeerID: accountThread)]
        #expect(coordinator.isDuplicateMessage("over-nostr", targetPeerID: shortPeerID))

        // The same key's thread on a location identity is another identity's thread.
        context.geohashesByGeoDM[accountThread] = "u4pruy"
        #expect(!coordinator.isDuplicateMessage("over-nostr", targetPeerID: shortPeerID))
    }

    /// Dedup still spans one peer's own aliases: a mesh copy of a message that
    /// already arrived on the peer's stable Noise-key thread is not shown twice,
    /// while the same ID from another peer shows in that peer's thread.
    @Test @MainActor
    func meshPrivateMessage_dedupsAcrossOwnAliasesButNotAcrossPeers() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xE1, count: 32)
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        context.noiseKeysByPeerID[shortPeerID] = noiseKey
        context.privateChats[stablePeerID] = [makeIncomingMessage(id: "dup", senderPeerID: stablePeerID)]

        // Over mesh from the same peer: a duplicate of its stable-thread copy.
        #expect(coordinator.isDuplicateMessage("dup", targetPeerID: shortPeerID))

        // From another mesh peer: its own message, shown in its own thread.
        let otherPeerID = PeerID(str: "2122232425262728")
        coordinator.handlePrivateMessage(makeIncomingMessage(id: "dup", sender: "bob", senderPeerID: otherPeerID))
        #expect(context.privateChats[otherPeerID]?.map(\.id) == ["dup"])
        #expect(context.privateChats[stablePeerID]?.map(\.id) == ["dup"])
    }

    @Test @MainActor
    func geoDeliveredAndReadAcks_updateStatusAndNotify() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let convKey = PeerID(str: "nostr_abcdef12")
        let senderPubkey = "feedface00112233"
        context.displayNamesByPubkey[senderPubkey] = "alice#1234"
        context.privateChats[convKey] = [
            makeIncomingMessage(id: "mine-1", sender: "me", senderPeerID: context.myPeerID),
            makeIncomingMessage(id: "mine-2", sender: "me", senderPeerID: context.myPeerID)
        ]

        coordinator.handleDelivered(
            NoisePayload(type: .delivered, data: Data("mine-1".utf8)),
            senderPubkey: senderPubkey,
            convKey: convKey
        )
        #expect(isDelivered(context.privateChats[convKey]?.first?.deliveryStatus, to: "alice#1234"))

        coordinator.handleReadReceipt(
            NoisePayload(type: .readReceipt, data: Data("mine-2".utf8)),
            senderPubkey: senderPubkey,
            convKey: convKey
        )
        #expect(isRead(context.privateChats[convKey]?.last?.deliveryStatus, by: "alice#1234"))

        // Unknown message id: no state change.
        coordinator.handleDelivered(
            NoisePayload(type: .delivered, data: Data("missing".utf8)),
            senderPubkey: senderPubkey,
            convKey: convKey
        )
        #expect(context.deliveryAckAttempts.isEmpty)
        #expect(context.deliveredMessageIDs.isEmpty)
    }

    @Test @MainActor
    func accountDMAcks_findShortIDMessageAndHandConversationToStable() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xD5, count: 32)
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        let senderPubkey = "feedface00112233"
        context.displayNamesByPubkey[senderPubkey] = "alice"
        context.selectedPrivateChatPeer = shortPeerID
        context.privateChats[shortPeerID] = [
            makeIncomingMessage(id: "mine-short-1", sender: "me", senderPeerID: context.myPeerID),
            makeIncomingMessage(id: "mine-short-2", sender: "me", senderPeerID: context.myPeerID)
        ]
        context.queuedMessageIDsByPeerID[shortPeerID] = ["mine-short-1", "mine-short-2"]

        coordinator.handleDelivered(
            NoisePayload(type: .delivered, data: Data("mine-short-1".utf8)),
            senderPubkey: senderPubkey,
            convKey: stablePeerID
        )
        coordinator.handleReadReceipt(
            NoisePayload(type: .readReceipt, data: Data("mine-short-2".utf8)),
            senderPubkey: senderPubkey,
            convKey: stablePeerID
        )

        #expect(context.privateChats[shortPeerID] == nil)
        #expect(isDelivered(context.privateChats[stablePeerID]?.first?.deliveryStatus, to: "alice"))
        #expect(isRead(context.privateChats[stablePeerID]?.last?.deliveryStatus, by: "alice"))
        #expect(context.selectedPrivateChatPeer == stablePeerID)
        #expect(context.deliveredMessageIDs == ["mine-short-1", "mine-short-2"])
    }

    @Test @MainActor
    func accountDMAck_doesNotTouchAnUnrelatedConversationWithTheSameMessageID() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let stablePeerID = PeerID(hexData: Data(repeating: 0xC1, count: 32))
        let unrelatedPeerID = PeerID(str: "1111222233334444")
        context.privateChats[unrelatedPeerID] = [
            makeIncomingMessage(id: "collision", sender: "me", senderPeerID: context.myPeerID)
        ]
        context.queuedMessageIDsByPeerID[unrelatedPeerID] = ["collision"]

        coordinator.handleDelivered(
            NoisePayload(type: .delivered, data: Data("collision".utf8)),
            senderPubkey: "feedface00112233",
            convKey: stablePeerID
        )

        #expect(isDelivered(context.privateChats[unrelatedPeerID]?.first?.deliveryStatus, to: "me"))
        #expect(context.deliveredMessageIDs.isEmpty)
        #expect(context.queuedMessageIDsByPeerID[unrelatedPeerID] == ["collision"])
    }

    @Test @MainActor
    func geoPrivateMessage_sendsDeliveryAckOnceAndDeduplicates() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let convKey = PeerID(str: "nostr_abcdef12")
        let senderPubkey = "feedface00112233"
        context.displayNamesByPubkey[senderPubkey] = "bob#5678"
        let payloadData = PrivateMessagePacket(messageID: "geo-1", content: "hi there").encode()!
        let payload = NoisePayload(type: .privateMessage, data: payloadData)
        // Delayed Nostr/offline DM (>30s old): still newly received, so it must
        // mark unread and post a notification when the thread is not open.
        let delayedTimestamp = Date().addingTimeInterval(-3600)

        coordinator.handlePrivateMessage(
            payload,
            senderPubkey: senderPubkey,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: delayedTimestamp
        )

        #expect(context.geoDeliveryAcks.map(\.messageID) == ["geo-1"])
        #expect(context.geoDeliveryAcks.first?.recipientHex == senderPubkey)
        #expect(context.sentGeoDeliveryAcks == [
            NostrInboundDMKey(
                messageID: "geo-1",
                recipientPubkeyHex: MockChatPrivateConversationContext.dummyIdentity.publicKeyHex
            )
        ])
        #expect(context.privateChats[convKey]?.map(\.id) == ["geo-1"])
        #expect(context.privateChats[convKey]?.first?.sender == "bob#5678")
        #expect(context.unreadPrivateMessages == [convKey])
        #expect(context.privateMessageNotifications.count == 1)

        // Redelivery: ack is deduplicated and the message is not appended twice.
        coordinator.handlePrivateMessage(
            payload,
            senderPubkey: senderPubkey,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: delayedTimestamp
        )
        #expect(context.geoDeliveryAcks.count == 1)
        #expect(context.privateChats[convKey]?.count == 1)
        #expect(context.privateMessageNotifications.count == 1)
    }

    @Test @MainActor
    func geoPrivateMessage_blockedSenderGetsNoAckOrReadReceipt() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let convKey = PeerID(str: "nostr_abcdef12")
        let senderPubkey = "feedface00112233"
        context.blockedNostrPubkeys = [senderPubkey]
        // Viewing the chat: an admitted message would also get a READ ack.
        context.selectedPrivateChatPeer = convKey
        let payloadData = PrivateMessagePacket(messageID: "geo-blocked", content: "you there?").encode()!
        let payload = NoisePayload(type: .privateMessage, data: payloadData)

        coordinator.handlePrivateMessage(
            payload,
            senderPubkey: senderPubkey,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date()
        )

        // Nothing goes back to a blocked sender, not even a DELIVERED ack
        // that would confirm this identity is online.
        #expect(context.geoDeliveryAcks.isEmpty)
        #expect(context.geoReadReceipts.isEmpty)
        #expect(context.sentGeoDeliveryAcks.isEmpty)
        #expect(context.privateChats[convKey] == nil)
        #expect(context.privateMessageNotifications.isEmpty)

        // The dropped copy didn't consume the dedup slot: after unblocking, a
        // retry of the same message is admitted and acked exactly once.
        context.blockedNostrPubkeys = []
        coordinator.handlePrivateMessage(
            payload,
            senderPubkey: senderPubkey,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date()
        )
        #expect(context.geoDeliveryAcks.map(\.messageID) == ["geo-blocked"])
        #expect(context.geoReadReceipts.map(\.messageID) == ["geo-blocked"])
        #expect(context.privateChats[convKey]?.map(\.id) == ["geo-blocked"])
    }

    /// One message ID sent to a location identity and then to the account
    /// identity must get a DELIVERED ack from each. A missing second ack
    /// would show the sender that both identities are on one device.
    @Test @MainActor
    func nostrPrivateMessage_sameIDToTwoLocalIdentities_acksFromEachIdentity() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let locationIdentity = makeLocalIdentity(0x31, npub: "npub1location")
        let accountIdentity = makeLocalIdentity(0x41, npub: "npub1account")
        let senderLocationPubkey = String(repeating: "a1", count: 32)
        let senderAccountPubkey = String(repeating: "c3", count: 32)
        let payload = try privateMessagePayload(id: "same-id")

        coordinator.handlePrivateMessage(
            payload,
            senderPubkey: senderLocationPubkey,
            convKey: PeerID(nostr_: senderLocationPubkey),
            id: locationIdentity,
            messageTimestamp: Date(),
            isGeohashDM: true
        )
        coordinator.handlePrivateMessage(
            payload,
            senderPubkey: senderAccountPubkey,
            convKey: PeerID(nostr_: senderAccountPubkey),
            id: accountIdentity,
            messageTimestamp: Date(),
            isGeohashDM: false
        )

        #expect(context.geoDeliveryAcks.map(\.messageID) == ["same-id", "same-id"])
        #expect(context.geoDeliveryAcks.map(\.fromPubkeyHex) == [
            locationIdentity.publicKeyHex, accountIdentity.publicKeyHex
        ])
        #expect(context.geoDeliveryAcks.map(\.recipientHex) == [senderLocationPubkey, senderAccountPubkey])
        // Each copy shows in its own thread, so each can get its own READ.
        #expect(context.privateChats[PeerID(nostr_: senderLocationPubkey)]?.map(\.id) == ["same-id"])
        #expect(context.privateChats[PeerID(nostr_: senderAccountPubkey)]?.map(\.id) == ["same-id"])
        #expect(context.privateMessageNotifications.count == 2)

        // An outbox retry to the same identity is still deduplicated.
        coordinator.handlePrivateMessage(
            payload,
            senderPubkey: senderAccountPubkey,
            convKey: PeerID(nostr_: senderAccountPubkey),
            id: accountIdentity,
            messageTimestamp: Date(),
            isGeohashDM: false
        )
        #expect(context.geoDeliveryAcks.count == 2)
    }

    /// A plaintext NIP-17 DM to the account must not use up the message ID
    /// for a location identity: the location copy still gets its ack.
    @Test @MainActor
    func standardNIP17ThenPrivateMessage_sameIDToOtherIdentity_stillAcks() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let locationIdentity = makeLocalIdentity(0x31, npub: "npub1location")
        let accountIdentity = makeLocalIdentity(0x41, npub: "npub1account")
        let senderAccountPubkey = String(repeating: "c3", count: 32)
        let senderLocationPubkey = String(repeating: "a1", count: 32)
        let accountThread = PeerID(nostr_: senderAccountPubkey)

        coordinator.handleStandardNIP17Message(
            messageID: "rumor-x",
            content: "hello",
            senderPubkey: senderAccountPubkey,
            convKey: accountThread,
            recipientPubkeyHex: accountIdentity.publicKeyHex,
            messageTimestamp: Date(),
            isSelfCopy: false
        )
        coordinator.handlePrivateMessage(
            try privateMessagePayload(id: "rumor-x"),
            senderPubkey: senderLocationPubkey,
            convKey: PeerID(nostr_: senderLocationPubkey),
            id: locationIdentity,
            messageTimestamp: Date(),
            isGeohashDM: true
        )

        #expect(context.geoDeliveryAcks.map(\.fromPubkeyHex) == [locationIdentity.publicKeyHex])
        #expect(context.geoDeliveryAcks.map(\.recipientHex) == [senderLocationPubkey])

        // A relay replay of the NIP-17 DM to the same identity is still dropped.
        coordinator.handleStandardNIP17Message(
            messageID: "rumor-x",
            content: "hello",
            senderPubkey: senderAccountPubkey,
            convKey: accountThread,
            recipientPubkeyHex: accountIdentity.publicKeyHex.uppercased(),
            messageTimestamp: Date(),
            isSelfCopy: false
        )
        #expect(context.privateChats[accountThread]?.map(\.id) == ["rumor-x"])
        #expect(context.privateMessageNotifications.count == 2)
    }

    @Test @MainActor
    func accountDM_handsOpenShortIDConversationToStableWhenOffline() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xA7, count: 32)
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        let senderPubkey = "feedface00112233"
        let now = Date()
        context.displayNamesByPubkey[senderPubkey] = "bob"
        context.selectedPrivateChatPeer = shortPeerID
        context.privateChats[shortPeerID] = [
            makeIncomingMessage(
                id: "short-history",
                sender: "me",
                timestamp: now.addingTimeInterval(-30),
                senderPeerID: context.myPeerID
            ),
            makeIncomingMessage(
                id: "short-inbound",
                sender: "bob",
                timestamp: now.addingTimeInterval(-25),
                senderPeerID: shortPeerID
            )
        ]
        context.privateChats[stablePeerID] = [
            makeIncomingMessage(
                id: "stable-history",
                sender: "bob",
                timestamp: now.addingTimeInterval(-20),
                senderPeerID: stablePeerID
            )
        ]
        let payloadData = PrivateMessagePacket(messageID: "account-live-1", content: "live reply").encode()!

        coordinator.handlePrivateMessage(
            NoisePayload(type: .privateMessage, data: payloadData),
            senderPubkey: senderPubkey,
            convKey: stablePeerID,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: now
        )

        #expect(context.privateChats[shortPeerID] == nil)
        #expect(context.privateChats[stablePeerID]?.map(\.id) == [
            "short-history",
            "short-inbound",
            "stable-history",
            "account-live-1"
        ])
        #expect(context.privateChats[stablePeerID]?[1].senderPeerID == stablePeerID)
        #expect(context.privateChats[stablePeerID]?.last?.senderPeerID == stablePeerID)
        #expect(context.migratedChats.contains(where: { $0.from == shortPeerID && $0.to == stablePeerID }))
        #expect(context.selectedPrivateChatPeer == stablePeerID)
        #expect(context.geoReadReceipts.map(\.messageID) == ["account-live-1"])
        #expect(context.unreadPrivateMessages.isEmpty)
    }

    @Test @MainActor
    func delayedPrivateSendsStayInTheOpenConversationAfterEachHandoff() {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let stable = PeerID(hexData: Data(repeating: 0x37, count: 32))
        let short = stable.toShort()
        context.selectedPrivateChatPeer = stable
        coordinator.sendPrivateMessage("upload finished after disconnect", to: short)
        #expect(context.privateChats[stable]?.count == 1)
        #expect(context.privateChats[short] == nil)
        #expect(context.routedPrivateMessages.last?.peerID == stable)

        context.migratePrivateChat(from: stable, to: short)
        context.selectedPrivateChatPeer = short
        context.connectedPeers = [short]
        coordinator.sendPrivateMessage("upload finished after reconnect", to: stable)
        #expect(context.privateChats[short]?.count == 2)
        #expect(context.privateChats[stable] == nil)
        #expect(context.routedPrivateMessages.last?.peerID == short)

        // Disconnect removes the live Noise key and short-keyed chat. Only
        // the identity retained from the mesh session can resolve the upload.
        context.offlineStablePeerIDs[short] = stable
        context.migratePrivateChat(from: short, to: stable)
        context.connectedPeers = []
        context.selectedPrivateChatPeer = nil
        #expect(context.noisePublicKey(for: short) == nil)
        #expect(context.privateChats[short] == nil)
        coordinator.sendPrivateMessage("upload finished after closing chat", to: short)
        #expect(context.privateChats[stable]?.count == 3)
        #expect(context.privateChats[short] == nil)
        #expect(context.routedPrivateMessages.last?.peerID == stable)
    }

    @Test @MainActor
    func delayedPrivateSendRejectsAnUnrelatedOfflineIdentity() {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let requested = PeerID(hexData: Data(repeating: 0x37, count: 32)).toShort()
        let other = PeerID(hexData: Data(repeating: 0x38, count: 32))
        coordinator.sendPrivateMessage("other conversation", to: other)
        context.offlineStablePeerIDs[requested] = other

        coordinator.sendPrivateMessage("upload complete", to: requested)

        #expect(context.routedPrivateMessages.last?.peerID == requested)
        #expect(context.privateChats[requested]?.map(\.content) == ["upload complete"])
        #expect(context.privateChats[other]?.map(\.content) == ["other conversation"])
    }

    @Test @MainActor
    func delayedPrivateSendsHonorTheOriginalRecipientsBlockAfterHandoff() {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let stable = PeerID(hexData: Data(repeating: 0x37, count: 32))
        let short = stable.toShort()
        coordinator.sendPrivateMessage("before block", to: stable)
        context.offlineStablePeerIDs[short] = stable
        context.blockedPeers = [short]

        coordinator.sendPrivateMessage("upload complete", to: short)
        coordinator.sendPrivateEmote("waves", localEcho: "wave", to: short)

        #expect(context.routedPrivateMessages.count == 1)
        #expect(context.privateChats[stable]?.map(\.content) == ["before block"])
        #expect(context.privateSystemMessages.map(\.peerID) == [stable, stable])
    }

    @Test @MainActor
    func nativeAccountConversationKeepsReplyAndReadStatusAcrossIdentityBinding() throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let pubkey = try NostrIdentity.generate().publicKeyHex
        let accountID = PeerID(nostr_: pubkey)
        let noiseKey = Data(repeating: 0x75, count: 32)
        let stableID = PeerID(hexData: noiseKey)
        let shortID = stableID.toShort()
        context.nostrKeyMapping[accountID] = pubkey
        NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: pubkey)
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        context.selectedPrivateChatPeer = accountID

        coordinator.sendPrivateMessage("before exchanging mesh keys", to: accountID)
        let reply = try #require(context.routedPrivateMessages.first)
        #expect(reply.peerID == accountID)
        #expect(context.geoPrivateMessages.isEmpty)
        context.queuedMessageIDsByPeerID[accountID] = [reply.messageID]

        context.connectedPeers = [shortID]
        coordinator.handleReadReceipt(
            NoisePayload(type: .readReceipt, data: Data(reply.messageID.utf8)),
            senderPubkey: pubkey, convKey: stableID
        )
        #expect(context.selectedPrivateChatPeer == shortID)
        #expect(context.privateChats[accountID] == nil)
        #expect(context.privateChats[shortID]?.count == 1)
        #expect(context.privateChats[shortID]?.first?.senderPeerID == context.myPeerID)
        #expect(isRead(context.privateChats[shortID]?.first?.deliveryStatus, by: "anon"))
        #expect(context.queuedMessageIDsByPeerID[accountID]?.contains(reply.messageID) != true)
    }

    @Test @MainActor
    func meshRedeliveryDoesNotRestoreADeletedNostrMessageOrRecreateTheShortAlias() {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let key = Data(repeating: 0xAB, count: 32)
        let stableID = PeerID(hexData: key)
        let shortID = stableID.toShort()
        context.noiseKeysByPeerID[shortID] = key
        context.reachablePeers = [shortID]
        context.deletedMessageIDs = ["deleted"]
        coordinator.handlePrivateMessage(makeIncomingMessage(id: "deleted", senderPeerID: shortID))
        #expect(context.privateChats.isEmpty)
        #expect(context.privateMessageNotifications.isEmpty)

        coordinator.handlePrivateMessage(makeIncomingMessage(id: "current", senderPeerID: shortID))
        #expect(context.privateChats[stableID]?.map(\.id) == ["current"])
        #expect(context.privateChats[shortID] == nil)
    }

    @Test @MainActor
    func accountDM_aliasMergePreservesTheCanonicalDestinationCopy() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xA8, count: 32)
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        let senderPubkey = "feedface00112233"
        var olderSource = makeIncomingMessage(
            id: "duplicate-history",
            sender: "bob",
            content: "older source copy",
            senderPeerID: shortPeerID
        )
        olderSource.deliveryStatus = .delivered(to: "me", at: Date(timeIntervalSince1970: 10))
        var newerDestination = makeIncomingMessage(
            id: "duplicate-history",
            sender: "bob",
            content: "newer destination copy",
            senderPeerID: shortPeerID
        )
        newerDestination.deliveryStatus = .read(by: "me", at: Date(timeIntervalSince1970: 20))
        context.privateChats[shortPeerID] = [olderSource]
        context.privateChats[stablePeerID] = [newerDestination]
        context.displayNamesByPubkey[senderPubkey] = "bob"
        let payloadData = PrivateMessagePacket(messageID: "after-merge", content: "new reply").encode()!

        coordinator.handlePrivateMessage(
            NoisePayload(type: .privateMessage, data: payloadData),
            senderPubkey: senderPubkey,
            convKey: stablePeerID,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date()
        )

        let merged = context.privateChats[stablePeerID]?.first
        #expect(context.privateChats[shortPeerID] == nil)
        #expect(merged?.content == "newer destination copy")
        #expect(isRead(merged?.deliveryStatus, by: "me"))
        #expect(merged?.senderPeerID == stablePeerID)
    }

    @Test @MainActor
    func accountDM_keepsTheConnectedShortIDConversationCanonical() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xB8, count: 32)
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        let senderPubkey = "feedface00112233"
        context.connectedPeers = [shortPeerID]
        context.selectedPrivateChatPeer = stablePeerID
        context.displayNamesByPubkey[senderPubkey] = "bob"
        context.privateChats[stablePeerID] = [
            makeIncomingMessage(id: "stable-history", senderPeerID: stablePeerID)
        ]
        let payloadData = PrivateMessagePacket(messageID: "connected-live-1", content: "still nearby").encode()!

        coordinator.handlePrivateMessage(
            NoisePayload(type: .privateMessage, data: payloadData),
            senderPubkey: senderPubkey,
            convKey: stablePeerID,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date()
        )

        #expect(context.privateChats[stablePeerID] == nil)
        #expect(context.privateChats[shortPeerID]?.map(\.id) == ["stable-history", "connected-live-1"])
        #expect(context.privateChats[shortPeerID]?.first?.senderPeerID == shortPeerID)
        #expect(context.privateChats[shortPeerID]?.last?.senderPeerID == shortPeerID)
        #expect(context.selectedPrivateChatPeer == shortPeerID)
        #expect(context.geoReadReceipts.map(\.messageID) == ["connected-live-1"])
    }

    @Test @MainActor
    func accountDM_offlineShortIDDeliveryFoldsIntoStableNotBackwardsIntoShortID() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xB9, count: 32)
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        let senderPubkey = "feedface00112233"
        // Peer is NOT connected over BLE, but we know its Noise key for shortPeerID.
        context.noiseKeysByPeerID[shortPeerID] = noiseKey
        context.selectedPrivateChatPeer = stablePeerID
        context.displayNamesByPubkey[senderPubkey] = "bob"
        context.privateChats[stablePeerID] = [
            makeIncomingMessage(id: "stable-history", senderPeerID: stablePeerID)
        ]
        context.privateChats[shortPeerID] = [
            makeIncomingMessage(id: "short-history", senderPeerID: shortPeerID)
        ]
        let payloadData = PrivateMessagePacket(messageID: "late-short-msg", content: "relayed").encode()!

        coordinator.handlePrivateMessage(
            NoisePayload(type: .privateMessage, data: payloadData),
            senderPubkey: senderPubkey,
            convKey: shortPeerID,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date()
        )

        // Must consolidate INTO stablePeerID while offline, never backwards into shortPeerID!
        #expect(context.privateChats[shortPeerID] == nil)
        #expect(context.privateChats[stablePeerID]?.map(\.id) == ["stable-history", "short-history", "late-short-msg"])
        #expect(context.selectedPrivateChatPeer == stablePeerID)
    }

    @Test @MainActor
    func accountDM_duplicateDowngradeAckStillClearsTheRetainedOutbox() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let stablePeerID = PeerID(hexData: Data(repeating: 0xE2, count: 32))
        var message = makeIncomingMessage(id: "already-read", sender: "me")
        message.deliveryStatus = .read(by: "bob", at: Date())
        context.privateChats[stablePeerID] = [message]
        context.queuedMessageIDsByPeerID[stablePeerID] = ["already-read"]

        coordinator.handleDelivered(
            NoisePayload(type: .delivered, data: Data("already-read".utf8)),
            senderPubkey: "feedface00112233",
            convKey: stablePeerID
        )

        #expect(isRead(context.privateChats[stablePeerID]?.first?.deliveryStatus, by: "bob"))
        #expect(context.deliveredMessageIDs == ["already-read"])
    }

    @Test @MainActor
    func accountDMAck_clearsRetainedMessageAfterConversationWasRemoved() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let stablePeerID = PeerID(hexData: Data(repeating: 0xE3, count: 32))
        let shortPeerID = stablePeerID.toShort()
        context.queuedMessageIDsByPeerID[shortPeerID] = ["cleared-bubble"]

        coordinator.handleDelivered(
            NoisePayload(type: .delivered, data: Data("cleared-bubble".utf8)),
            senderPubkey: "feedface00112233",
            convKey: stablePeerID
        )

        #expect(context.privateChats.isEmpty)
        #expect(context.queuedMessageIDsByPeerID[shortPeerID] == nil)
        #expect(context.deliveredMessageIDs == ["cleared-bubble"])
    }

    @Test @MainActor
    func migratePrivateChats_movesMessagesOnFingerprintMatchAndClearsOldPeer() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let oldPeerID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let newPeerID = PeerID(str: "bbbbbbbbbbbbbbbb")
        context.fingerprintsByPeerID[oldPeerID] = "fp-1"
        context.fingerprintsByPeerID[newPeerID] = "fp-1"
        let older = makeIncomingMessage(id: "old-1", timestamp: Date().addingTimeInterval(-60))
        let newer = makeIncomingMessage(id: "old-2", timestamp: Date().addingTimeInterval(-30))
        context.privateChats[oldPeerID] = [newer, older]
        context.unreadPrivateMessages = [oldPeerID]
        context.selectedPrivateChatPeer = oldPeerID

        coordinator.migratePrivateChatsIfNeeded(for: newPeerID)

        #expect(context.privateChats[oldPeerID] == nil)
        #expect(context.privateChats[newPeerID]?.map(\.id) == ["old-1", "old-2"])
        #expect(context.unreadPrivateMessages.isEmpty)
        #expect(context.clearedFingerprints == [oldPeerID])
        #expect(context.selectedPrivateChatPeer == newPeerID)
        // The wholesale move went through the store's migrate intent.
        #expect(context.migratedChats.map(\.from) == [oldPeerID])
        #expect(context.migratedChats.map(\.to) == [newPeerID])
    }

    @Test @MainActor
    func handlePrivateMessage_keepsAnotherPeersChatWhenOnlyTheNicknameMatches() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let firstPeerID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let secondPeerID = PeerID(str: "bbbbbbbbbbbbbbbb")
        context.fingerprintsByPeerID[secondPeerID] = "fp-2"
        context.privateChats[firstPeerID] = [
            makeIncomingMessage(id: "first-1", sender: "bob", timestamp: Date().addingTimeInterval(-60), senderPeerID: firstPeerID)
        ]
        context.unreadPrivateMessages = [firstPeerID]

        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "second-1", sender: "bob", senderPeerID: secondPeerID)
        )

        #expect(context.privateChats[firstPeerID]?.map(\.id) == ["first-1"])
        #expect(context.privateChats[secondPeerID]?.map(\.id) == ["second-1"])
        #expect(context.unreadPrivateMessages == [firstPeerID, secondPeerID])
    }

    @Test @MainActor
    func handlePrivateMessage_keepsAnOfflineFavoritesChatWhenOnlyTheNicknameMatches() async {
        // An offline favorite's Nostr DMs sit on its noise-key ID, with the
        // favorite's stored nickname as sender.
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let favoritePeerID = PeerID(str: String(repeating: "c", count: 64))
        let meshPeerID = PeerID(str: "bbbbbbbbbbbbbbbb")
        context.fingerprintsByPeerID[meshPeerID] = "fp-2"
        context.privateChats[favoritePeerID] = [
            makeIncomingMessage(id: "fav-1", sender: "bob", timestamp: Date().addingTimeInterval(-60), senderPeerID: favoritePeerID)
        ]

        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "mesh-1", sender: "bob", senderPeerID: meshPeerID)
        )

        #expect(context.privateChats[favoritePeerID]?.map(\.id) == ["fav-1"])
        #expect(context.privateChats[meshPeerID]?.map(\.id) == ["mesh-1"])
    }

    @Test @MainActor
    func handlePrivateMessage_keepsUnresolvedCourierSendersApart() async {
        // Model two courier senders with no peer or fingerprint lookup result.
        // The transport event handler labels unresolved senders "Unknown".
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let firstSender = PeerID(str: String(repeating: "d", count: 64))
        let secondSender = PeerID(str: String(repeating: "e", count: 64))
        context.privateChats[firstSender] = [
            makeIncomingMessage(id: "first-1", sender: "Unknown", timestamp: Date().addingTimeInterval(-60), senderPeerID: firstSender)
        ]

        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "second-1", sender: "Unknown", senderPeerID: secondSender)
        )

        #expect(context.privateChats[firstSender]?.map(\.id) == ["first-1"])
        #expect(context.privateChats[secondSender]?.map(\.id) == ["second-1"])
    }

    @Test @MainActor
    func handlePrivateMessage_courierDMFromAnAbsentPeerJoinsItsMeshChat() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let stablePeerID = PeerID(str: String(repeating: "c", count: 64))
        let shortPeerID = stablePeerID.toShort()
        context.privateChats[shortPeerID] = [
            makeIncomingMessage(id: "mesh-1", sender: "bob", timestamp: Date().addingTimeInterval(-60), senderPeerID: shortPeerID)
        ]

        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "courier-1", sender: "Unknown", senderPeerID: stablePeerID)
        )

        #expect(context.privateChats[shortPeerID] == nil)
        let joined = context.privateChats[stablePeerID] ?? []
        #expect(Set(joined.map(\.id)) == ["mesh-1", "courier-1"])
        // The mesh row keeps its short sender ID.
        #expect(joined.first { $0.id == "mesh-1" }?.senderPeerID == shortPeerID)
    }

    @Test @MainActor
    func handlePrivateMessage_courierDMWhileTheShortIDIsConnectedLandsInTheMeshChat() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let stablePeerID = PeerID(str: String(repeating: "c", count: 64))
        let shortPeerID = stablePeerID.toShort()
        context.connectedPeers = [shortPeerID]
        context.privateChats[shortPeerID] = [
            makeIncomingMessage(id: "mesh-1", sender: "bob", timestamp: Date().addingTimeInterval(-60), senderPeerID: shortPeerID)
        ]

        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "courier-1", sender: "bob", senderPeerID: stablePeerID)
        )

        #expect(context.privateChats[stablePeerID] == nil)
        #expect(Set(context.privateChats[shortPeerID]?.map(\.id) ?? []) == ["mesh-1", "courier-1"])
    }

    @Test @MainActor
    func migratePrivateChats_leavesMyGeoDMThreadOutOfANamesakesChat() async {
        // My reply to a geohash stranger names me as its recipient
        // (sendGeohashDM), so by nickname it reads as written to any mesh
        // peer called "alice". That namesake's first DM must not take the
        // thread along, or my next reply there would go to them.
        let context = MockChatPrivateConversationContext()
        context.nickname = "alice"
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let geoThread = PeerID(nostr_: String(repeating: "42", count: 32))
        let namesakePeerID = PeerID(str: "8899aabbccddeeff")
        context.privateChats[geoThread] = [
            makeIncomingMessage(
                id: "stranger-1",
                sender: "carol#4242",
                timestamp: Date().addingTimeInterval(-120),
                senderPeerID: geoThread,
                recipientNickname: "alice"
            ),
            BitchatMessage(
                id: "my-reply",
                sender: "alice",
                content: "hi carol",
                timestamp: Date().addingTimeInterval(-60),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "alice",
                senderPeerID: context.myPeerID,
                deliveryStatus: .sent
            )
        ]
        context.selectedPrivateChatPeer = geoThread

        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "namesake-1", sender: "alice", senderPeerID: namesakePeerID, recipientNickname: "alice")
        )

        #expect(context.privateChats[geoThread]?.map(\.id) == ["stranger-1", "my-reply"])
        #expect(context.privateChats[namesakePeerID]?.map(\.id) == ["namesake-1"])
        #expect(context.migratedChats.isEmpty)
        // The open thread is still the stranger's, and the namesake's message
        // waits unread rather than being read receipted from my thread.
        #expect(context.selectedPrivateChatPeer == geoThread)
        #expect(context.meshReadReceipts.isEmpty)
        #expect(context.unreadPrivateMessages == [namesakePeerID])
    }

    @Test @MainActor
    func migratePrivateChats_leavesMyThreadAloneWhenAStrangerTakesMyOldName() async {
        // I was "alice" and am now "alicia". My reply to bob still carries the
        // old name, but it is mine by its sender ID, so a stranger who now
        // calls themselves "alice" is not its author and must not take the
        // thread (and with it my next reply) along.
        let context = MockChatPrivateConversationContext()
        context.nickname = "alicia"
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let bobThread = PeerID(str: "1122334455667788")
        let strangerPeerID = PeerID(str: "8899aabbccddeeff")
        context.privateChats[bobThread] = [
            makeIncomingMessage(
                id: "bob-1",
                sender: "bob",
                timestamp: Date().addingTimeInterval(-120),
                senderPeerID: bobThread,
                recipientNickname: "alice"
            ),
            BitchatMessage(
                id: "my-old-reply",
                sender: "alice",
                content: "hi bob",
                timestamp: Date().addingTimeInterval(-60),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "bob",
                senderPeerID: context.myPeerID,
                deliveryStatus: .sent
            )
        ]
        context.selectedPrivateChatPeer = bobThread

        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "stranger-1", sender: "alice", senderPeerID: strangerPeerID, recipientNickname: "alicia")
        )

        #expect(context.privateChats[bobThread]?.map(\.id) == ["bob-1", "my-old-reply"])
        #expect(context.privateChats[strangerPeerID]?.map(\.id) == ["stranger-1"])
        #expect(context.migratedChats.isEmpty)
        #expect(context.selectedPrivateChatPeer == bobThread)
    }

    @Test @MainActor
    func migratePrivateChats_leavesMyGeoDMThreadAloneWhenAStrangerTakesMyOldName() async {
        // My geo-DM replies name me as their recipient, under the name I had
        // then. After a rename, a stranger who takes that old name must not
        // match them and take the thread along.
        let context = MockChatPrivateConversationContext()
        context.nickname = "alicia"
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let geoThread = PeerID(nostr_: String(repeating: "45", count: 32))
        let strangerPeerID = PeerID(str: "8899aabbccddeeff")
        context.privateChats[geoThread] = [
            makeIncomingMessage(
                id: "carol-1",
                sender: "carol#4545",
                timestamp: Date().addingTimeInterval(-120),
                senderPeerID: geoThread,
                recipientNickname: "alice"
            ),
            BitchatMessage(
                id: "my-old-reply",
                sender: "alice",
                content: "hi carol",
                timestamp: Date().addingTimeInterval(-60),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "alice",
                senderPeerID: context.myPeerID,
                deliveryStatus: .sent
            )
        ]
        context.selectedPrivateChatPeer = geoThread

        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "stranger-1", sender: "alice", senderPeerID: strangerPeerID, recipientNickname: "alicia")
        )

        #expect(context.privateChats[geoThread]?.map(\.id) == ["carol-1", "my-old-reply"])
        #expect(context.privateChats[strangerPeerID]?.map(\.id) == ["stranger-1"])
        #expect(context.migratedChats.isEmpty)
        #expect(context.selectedPrivateChatPeer == geoThread)
    }

    @Test @MainActor
    func migratePrivateChats_keepsAGeoDMThreadWithMyRepliesWithoutIdentityProof() async {
        // Neither my replies nor the peer's display name establishes that
        // the geohash sender and mesh peer share an identity.
        let context = MockChatPrivateConversationContext()
        context.nickname = "alice"
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let theirThread = PeerID(nostr_: String(repeating: "44", count: 32))
        let bobPeerID = PeerID(str: "8899aabbccddeeff")
        context.privateChats[theirThread] = [
            makeIncomingMessage(
                id: "bob-earlier",
                sender: "bob",
                timestamp: Date().addingTimeInterval(-120),
                senderPeerID: theirThread,
                recipientNickname: "alice"
            ),
            BitchatMessage(
                id: "my-reply",
                sender: "alice",
                content: "hi bob",
                timestamp: Date().addingTimeInterval(-60),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "alice",
                senderPeerID: context.myPeerID,
                deliveryStatus: .sent
            )
        ]

        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "bob-1", sender: "bob", senderPeerID: bobPeerID, recipientNickname: "alice")
        )

        #expect(context.privateChats[theirThread]?.map(\.id) == ["bob-earlier", "my-reply"])
        #expect(context.privateChats[bobPeerID]?.map(\.id) == ["bob-1"])
        #expect(context.migratedChats.isEmpty)
    }

    @Test @MainActor
    func migratePrivateChats_keepsAGeoDMThreadWithoutMyRowsWithoutIdentityProof() async {
        // A matching display name does not establish identity even when
        // every stored row was sent by the geohash peer.
        let context = MockChatPrivateConversationContext()
        context.nickname = "alice"
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let theirThread = PeerID(nostr_: String(repeating: "43", count: 32))
        let bobPeerID = PeerID(str: "8899aabbccddeeff")
        context.privateChats[theirThread] = [
            makeIncomingMessage(
                id: "bob-earlier",
                sender: "bob",
                timestamp: Date().addingTimeInterval(-60),
                senderPeerID: theirThread,
                recipientNickname: "alice"
            )
        ]

        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "bob-1", sender: "bob", senderPeerID: bobPeerID, recipientNickname: "alice")
        )

        #expect(context.privateChats[theirThread]?.map(\.id) == ["bob-earlier"])
        #expect(context.privateChats[bobPeerID]?.map(\.id) == ["bob-1"])
        #expect(context.migratedChats.isEmpty)
    }

    @Test @MainActor
    func migratePrivateChats_keepsMyMeshThreadWithoutIdentityProof() async {
        // A stored recipient nickname does not establish that a new mesh
        // peer owns this conversation.
        let context = MockChatPrivateConversationContext()
        context.nickname = "alice"
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let previousPeerID = PeerID(str: "1122334455667788")
        let bobPeerID = PeerID(str: "8899aabbccddeeff")
        context.privateChats[previousPeerID] = [
            makeIncomingMessage(
                id: "bob-earlier",
                sender: "bob",
                timestamp: Date().addingTimeInterval(-120),
                senderPeerID: previousPeerID,
                recipientNickname: "alice"
            ),
            BitchatMessage(
                id: "my-reply",
                sender: "alice",
                content: "hi bob",
                timestamp: Date().addingTimeInterval(-60),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "bob",
                senderPeerID: context.myPeerID,
                deliveryStatus: .sent
            )
        ]

        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "bob-1", sender: "bob", senderPeerID: bobPeerID, recipientNickname: "alice")
        )

        #expect(context.privateChats[previousPeerID]?.map(\.id) == ["bob-earlier", "my-reply"])
        #expect(context.privateChats[bobPeerID]?.map(\.id) == ["bob-1"])
        #expect(context.migratedChats.isEmpty)
    }

    @Test @MainActor
    func handlePrivateMessage_postsNotificationOnlyWhenNotViewingChat() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let peerID = PeerID(str: "0102030405060708")

        // Not viewing: marked unread and a local notification is posted.
        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "pm-1", content: "hi there", senderPeerID: peerID)
        )
        #expect(context.unreadPrivateMessages == [peerID])
        #expect(context.privateMessageNotifications.count == 1)
        #expect(context.privateMessageNotifications.first?.senderName == "alice")
        #expect(context.privateMessageNotifications.first?.message == "hi there")
        #expect(context.privateMessageNotifications.first?.peerID == peerID)
        #expect(context.meshReadReceipts.isEmpty)

        // Viewing the chat: a READ ack is sent instead and no notification fires.
        context.selectedPrivateChatPeer = peerID
        coordinator.handlePrivateMessage(makeIncomingMessage(id: "pm-2", senderPeerID: peerID))
        #expect(context.meshReadReceipts.map(\.messageID) == ["pm-2"])
        #expect(context.sentReadReceipts.contains("pm-2"))
        #expect(context.privateMessageNotifications.count == 1)
    }

    @Test @MainActor
    func handlePrivateMessage_backgroundedOpenChatMarksUnreadAndSkipsReadReceipt() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let meshPeerID = PeerID(str: "0102030405060708")
        let geoConvKey = PeerID(str: "nostr_abcdef12")
        let senderPubkey = "feedface00112233"
        context.displayNamesByPubkey[senderPubkey] = "bob#5678"

        // BLE path: chat is selected, but app is backgrounded/inactive.
        context.selectedPrivateChatPeer = meshPeerID
        context.isAppActive = false
        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "bg-mesh-1", content: "ping while locked", senderPeerID: meshPeerID)
        )
        #expect(context.meshReadReceipts.isEmpty)
        #expect(context.unreadPrivateMessages.contains(meshPeerID))
        #expect(context.privateMessageNotifications.count == 1)

        // Nostr/GeoDM path: chat is selected, app is backgrounded/inactive.
        context.selectedPrivateChatPeer = geoConvKey
        let payloadData = PrivateMessagePacket(messageID: "bg-geo-1", content: "nostr while locked").encode()!
        coordinator.handlePrivateMessage(
            NoisePayload(type: .privateMessage, data: payloadData),
            senderPubkey: senderPubkey,
            convKey: geoConvKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date()
        )
        #expect(context.geoReadReceipts.isEmpty)
        #expect(context.unreadPrivateMessages.contains(geoConvKey))
        #expect(context.privateMessageNotifications.count == 2)
    }

    @Test @MainActor
    func handleNostrPrivateMessage_receiptsOffWhileViewingRecordsReadWithoutSending() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let geoConvKey = PeerID(str: "nostr_abcdef12")
        context.selectedPrivateChatPeer = geoConvKey
        context.sendReadReceiptsEnabled = false

        let payloadData = PrivateMessagePacket(messageID: "geo-muted-rr", content: "hi").encode()!
        coordinator.handlePrivateMessage(
            NoisePayload(type: .privateMessage, data: payloadData),
            senderPubkey: "feedface00112233",
            convKey: geoConvKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date()
        )
        #expect(context.geoReadReceipts.isEmpty)
        // A `nostr_` thread keeps its own read records.
        #expect(context.scopedWithheldReadReceipts == [
            ScopedReadReceipt(threadID: geoConvKey.id, messageID: "geo-muted-rr")
        ])
        #expect(context.withheldReadReceipts.isEmpty)
        #expect(!context.unreadPrivateMessages.contains(geoConvKey))
    }

    /// While a location thread is open, a READ goes out for its copy even
    /// when the same ID was already read in the account thread, and the
    /// copy is not shown as read before the user sees it.
    @Test @MainActor
    func nostrPrivateMessage_viewingLocationThread_readIsSeparateFromAccountThread() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let locationIdentity = makeLocalIdentity(0x31, npub: "npub1location")
        let accountIdentity = makeLocalIdentity(0x41, npub: "npub1account")
        let senderAccountPubkey = String(repeating: "e5", count: 32)
        let senderLocationPubkey = String(repeating: "a1", count: 32)
        let accountThread = PeerID(nostr_: senderAccountPubkey)
        let locationThread = PeerID(nostr_: senderLocationPubkey)
        context.geohashesByGeoDM[locationThread] = "u4pruy"
        let payload = try privateMessagePayload(id: "same-id")

        // The account thread is open: its copy is read at once.
        context.selectedPrivateChatPeer = accountThread
        coordinator.handlePrivateMessage(
            payload, senderPubkey: senderAccountPubkey, convKey: accountThread,
            id: accountIdentity, messageTimestamp: Date(), isGeohashDM: false
        )
        #expect(context.geoReadReceipts.map(\.recipientHex) == [senderAccountPubkey])

        // The location copy lands unread while another thread is open.
        coordinator.handlePrivateMessage(
            payload, senderPubkey: senderLocationPubkey, convKey: locationThread,
            id: locationIdentity, messageTimestamp: Date(), isGeohashDM: true
        )
        #expect(context.unreadPrivateMessages.contains(locationThread))
        #expect(context.privateMessageNotifications.map(\.peerID) == [locationThread])
        #expect(context.hasHandledRead("same-id", in: accountThread))
        #expect(!context.hasHandledRead("same-id", in: locationThread))
        #expect(context.scopedReadReceipts == [ScopedReadReceipt(threadID: accountThread.id, messageID: "same-id")])
    }

    @Test @MainActor
    func nostrReceipts_rejectBlockedSenderAndNonOutgoingMessagesAndPreferFavoriteNickname() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xE1, count: 32)
        let stablePeerID = PeerID(hexData: noiseKey)
        let senderPubkey = "feedface00112233"
        context.displayNamesByPubkey[senderPubkey] = "anon#2233"
        context.favoriteRelationshipsByNoiseKey[noiseKey] = makeFavoriteRelationship(
            noiseKey: noiseKey,
            nickname: "Alice"
        )
        let outgoing = BitchatMessage(
            id: "out-1",
            sender: "me",
            content: "hello",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Alice",
            senderPeerID: context.myPeerID,
            deliveryStatus: .sent
        )
        let incoming = makeIncomingMessage(
            id: "in-1",
            sender: "Alice",
            content: "reply",
            senderPeerID: stablePeerID
        )
        context.privateChats[stablePeerID] = [outgoing, incoming]

        // Blocked sender cannot mutate delivery/read status.
        context.blockedNostrPubkeys = [senderPubkey]
        coordinator.handleReadReceipt(
            NoisePayload(type: .readReceipt, data: Data("out-1".utf8)),
            senderPubkey: senderPubkey,
            convKey: stablePeerID
        )
        #expect(context.privateChats[stablePeerID]?.first?.deliveryStatus == .sent)

        // Unblocked sender cannot forge a read receipt against their own incoming message.
        context.blockedNostrPubkeys = []
        coordinator.handleReadReceipt(
            NoisePayload(type: .readReceipt, data: Data("in-1".utf8)),
            senderPubkey: senderPubkey,
            convKey: stablePeerID
        )
        #expect(!isRead(context.privateChats[stablePeerID]?.last?.deliveryStatus, by: "Alice"))
        #expect(!isRead(context.privateChats[stablePeerID]?.last?.deliveryStatus, by: "anon#2233"))

        // Valid outgoing message uses favorite nickname ("Alice"), not "anon#2233".
        coordinator.handleReadReceipt(
            NoisePayload(type: .readReceipt, data: Data("out-1".utf8)),
            senderPubkey: senderPubkey,
            convKey: stablePeerID
        )
        #expect(isRead(context.privateChats[stablePeerID]?.first?.deliveryStatus, by: "Alice"))
    }

    @Test @MainActor
    func handlePrivateMessage_sendReadReceiptsDisabledAndUnroutableMeshRetry() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let peerID = PeerID(str: "0102030405060708")
        context.selectedPrivateChatPeer = peerID

        // Disabled read receipts: viewing suppresses unread/notification, sends no
        // receipt, and records the read so turning receipts on later never sends it.
        context.sendReadReceiptsEnabled = false
        coordinator.handlePrivateMessage(makeIncomingMessage(id: "pm-muted-rr", senderPeerID: peerID))
        #expect(context.meshReadReceipts.isEmpty)
        #expect(context.withheldReadReceipts.contains("pm-muted-rr"))
        #expect(!context.unreadPrivateMessages.contains(peerID))

        // Enabled read receipts but router reports unroutable (e.g. courier mail with peer offline):
        // must not mark sent so a later read scan retries once a route returns.
        context.sendReadReceiptsEnabled = true
        context.routeReadReceiptResult = false
        coordinator.handlePrivateMessage(makeIncomingMessage(id: "pm-unroutable-live", senderPeerID: peerID))
        #expect(context.meshReadReceipts.map(\.messageID) == ["pm-unroutable-live"])
        #expect(!context.sentReadReceipts.contains("pm-unroutable-live"))
    }

    @Test @MainActor
    func handleFavoriteNotification_persistsAndAnnouncesTransitionsOnly() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xAB, count: 32)
        let signingKey = Data(repeating: 0xBC, count: 32)
        let peerID = PeerID(hexData: noiseKey)
        let aliceIdentity = try NostrIdentity.generate()
        let signedInvite = try #require(FriendInvite.makeSigned(
            nickname: "alice",
            noisePublicKey: noiseKey,
            signingPublicKey: signingKey,
            nostrIdentity: aliceIdentity
        ))
        let signedPayload = signedInvite.favoriteAcceptancePayload()

        // First signed mesh [FAVORITED] silently flips theyFavoritedUs, binds the
        // verified npub, and stores the contact route without noisy chat banners.
        coordinator.handleFavoriteNotification(signedPayload, from: peerID, senderNickname: "alice")
        #expect(context.peerFavoritedUsUpdates.count == 1)
        #expect(context.peerFavoritedUsUpdates.first?.noiseKey == noiseKey)
        #expect(context.peerFavoritedUsUpdates.first?.favorited == true)
        #expect(context.peerFavoritedUsUpdates.first?.nostrPublicKey == aliceIdentity.npub)
        #expect(context.storedNostrPeerRoutes.count == 1)
        #expect(context.storedNostrPeerRoutes.first?.nostrPubkey == aliceIdentity.npub)

        // Repeat state and [UNFAVORITED] update silently without system message spam.
        context.favoriteRelationshipsByNoiseKey[noiseKey] = makeFavoriteRelationship(
            noiseKey: noiseKey,
            theyFavoritedUs: true
        )
        coordinator.handleFavoriteNotification(signedPayload, from: peerID, senderNickname: "alice")
        #expect(context.peerFavoritedUsUpdates.count == 2)

        coordinator.handleFavoriteNotification("[UNFAVORITED]", from: peerID, senderNickname: "alice")
        #expect(context.peerFavoritedUsUpdates.last?.favorited == false)
    }

    @Test @MainActor
    func handleFavoriteNotification_rejectsUnauthenticatedMeshAndSpoofedNostrNpubs() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let aliceKey = Data(repeating: 0xA1, count: 32)
        let bobKey = Data(repeating: 0xB2, count: 32)
        let signingKey = Data(repeating: 0xC3, count: 32)
        let aliceIdentity = try NostrIdentity.generate()
        let bobIdentity = try NostrIdentity.generate()
        let victimIdentity = try NostrIdentity.generate()
        context.favoriteNoiseKeysByNostrKey[bobIdentity.npub] = bobKey

        // Over Nostr: Alice cannot claim Bob's npub (mismatched with NIP-17 senderPubkey).
        coordinator.handleFavoriteNotification(
            "[FAVORITED]:\(bobIdentity.npub)",
            from: PeerID(hexData: aliceKey),
            senderNickname: "alice",
            senderNostrPubkeyHex: aliceIdentity.publicKeyHex
        )
        #expect(context.peerFavoritedUsUpdates.isEmpty)

        // Over BLE mesh: an unsigned bare [FAVORITED]:<victim_npub> must NEVER
        // bind even an unbound victim npub; theyFavoritedUs still updates for
        // legacy 1.x mesh compatibility, with nostrPublicKey == nil.
        coordinator.handleFavoriteNotification(
            "[FAVORITED]:\(victimIdentity.npub)",
            from: PeerID(hexData: aliceKey),
            senderNickname: "alice"
        )
        #expect(context.peerFavoritedUsUpdates.count == 1)
        #expect(context.peerFavoritedUsUpdates.last?.favorited == true)
        #expect(context.peerFavoritedUsUpdates.last?.nostrPublicKey == nil)

        // Over BLE mesh: replaying a valid signed bundle belonging to a
        // DIFFERENT Noise key must not bind that npub to Alice's Noise key.
        let victimsSignedBundle = try #require(FriendInvite.makeSigned(
            nickname: "victim",
            noisePublicKey: Data(repeating: 0xD4, count: 32),
            signingPublicKey: signingKey,
            nostrIdentity: victimIdentity
        )).favoriteAcceptancePayload()
        coordinator.handleFavoriteNotification(
            victimsSignedBundle,
            from: PeerID(hexData: aliceKey),
            senderNickname: "alice"
        )
        #expect(context.peerFavoritedUsUpdates.count == 2)
        #expect(context.peerFavoritedUsUpdates.last?.nostrPublicKey == nil)

        // Over BLE mesh: a signed bundle matching Alice's Noise key binds
        // cleanly, unless the npub is already owned by another peer.
        let bobSignedForAliceKey = try #require(FriendInvite.makeSigned(
            nickname: "alice",
            noisePublicKey: aliceKey,
            signingPublicKey: signingKey,
            nostrIdentity: bobIdentity
        )).favoriteAcceptancePayload()
        coordinator.handleFavoriteNotification(
            bobSignedForAliceKey,
            from: PeerID(hexData: aliceKey),
            senderNickname: "alice"
        )
        #expect(context.peerFavoritedUsUpdates.count == 3)
        #expect(context.peerFavoritedUsUpdates.last?.nostrPublicKey == nil)
    }

    @Test @MainActor
    func nostrPrivateMessage_geoDMNeverMutatesFavoritesOrIdentities() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let strangerIdentity = try NostrIdentity.generate()
        let strangerNoise = Data(repeating: 0x77, count: 32)
        let strangerSigning = Data(repeating: 0x88, count: 32)
        let invite = try #require(FriendInvite.makeSigned(
            nickname: "stranger",
            noisePublicKey: strangerNoise,
            signingPublicKey: strangerSigning,
            nostrIdentity: strangerIdentity
        ))
        let convKey = PeerID(nostr_: strangerIdentity.publicKeyHex)
        let payloadData = PrivateMessagePacket(
            messageID: "geo-fav-inject",
            content: invite.favoriteAcceptancePayload()
        ).encode()!

        coordinator.handlePrivateMessage(
            NoisePayload(type: .privateMessage, data: payloadData),
            senderPubkey: strangerIdentity.publicKeyHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date(),
            isGeohashDM: true
        )

        #expect(context.registeredFriendInvites.isEmpty)
        #expect(context.peerFavoritedUsUpdates.isEmpty)
    }

    @Test @MainActor
    func nostrPrivateMessage_unknownSenderLeavesNoRecordInStealthMode() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let strangerIdentity = try NostrIdentity.generate()
        let invite = try #require(FriendInvite.makeSigned(
            nickname: "stranger",
            noisePublicKey: Data(repeating: 0x77, count: 32),
            signingPublicKey: Data(repeating: 0x88, count: 32),
            nostrIdentity: strangerIdentity
        ))
        func receive(messageID: String) {
            let payloadData = PrivateMessagePacket(
                messageID: messageID,
                content: invite.favoriteAcceptancePayload()
            ).encode()!
            coordinator.handlePrivateMessage(
                NoisePayload(type: .privateMessage, data: payloadData),
                senderPubkey: strangerIdentity.publicKeyHex,
                convKey: PeerID(nostr_: strangerIdentity.publicKeyHex),
                id: MockChatPrivateConversationContext.dummyIdentity,
                messageTimestamp: Date()
            )
        }

        context.isStealthMode = true
        receive(messageID: "stealth-fav")

        #expect(context.peerFavoritedUsUpdates.isEmpty)
        #expect(context.storedNostrPeerRoutes.isEmpty)

        // Everyday Mode still records the sender.
        context.isStealthMode = false
        receive(messageID: "everyday-fav")

        #expect(context.peerFavoritedUsUpdates.count == 1)
        #expect(context.storedNostrPeerRoutes.count == 1)
    }

    @Test @MainActor
    func favoriteNotification_inStealthModeRecordsOnlyPeersTheUserFavorited() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let strangerNoiseKey = Data(repeating: 0x21, count: 32)
        let favoriteNoiseKey = Data(repeating: 0x22, count: 32)
        context.favoriteRelationshipsByNoiseKey[favoriteNoiseKey] = .init(
            peerNoisePublicKey: favoriteNoiseKey,
            peerNostrPublicKey: nil,
            peerNickname: "friend",
            isFavorite: true,
            theyFavoritedUs: false,
            favoritedAt: Date(),
            lastUpdated: Date()
        )
        context.isStealthMode = true
        let strangerIdentity = try NostrIdentity.generate()
        let favoriteIdentity = try NostrIdentity.generate()

        // A sender whose Noise key is known, but whom the user has not favorited.
        coordinator.handleFavoriteNotification(
            "[FAVORITED]:\(strangerIdentity.npub)",
            from: PeerID(hexData: strangerNoiseKey),
            senderNickname: "stranger",
            senderNostrPubkeyHex: strangerIdentity.publicKeyHex
        )
        #expect(context.peerFavoritedUsUpdates.isEmpty)
        #expect(context.storedNostrPeerRoutes.isEmpty)

        coordinator.handleFavoriteNotification(
            "[FAVORITED]:\(favoriteIdentity.npub)",
            from: PeerID(hexData: favoriteNoiseKey),
            senderNickname: "friend",
            senderNostrPubkeyHex: favoriteIdentity.publicKeyHex
        )
        #expect(context.peerFavoritedUsUpdates.count == 1)
        #expect(context.peerFavoritedUsUpdates.first?.noiseKey == favoriteNoiseKey)
    }

    /// A signed `[FAVORITED]` notice, as a friend sends it after an invite.
    private func makeSignedFavoriteNotice(noiseKey: Data, identity: NostrIdentity) throws -> String {
        try #require(FriendInvite.makeSigned(
            nickname: "friend",
            noisePublicKey: noiseKey,
            signingPublicKey: Data(repeating: 0x88, count: 32),
            nostrIdentity: identity
        )).favoriteAcceptancePayload()
    }

    @Test @MainActor
    func stealthNoticeCountsWhenTheUserFavoritesItsSenderLater() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0x23, count: 32)
        let identity = try NostrIdentity.generate()
        context.isStealthMode = true

        coordinator.handleFavoriteNotification(
            "[FAVORITED]:\(identity.npub)",
            from: PeerID(hexData: noiseKey),
            senderNickname: "old name",
            senderNostrPubkeyHex: identity.publicKeyHex
        )
        coordinator.applyHeldFavoriteNotices()
        #expect(context.peerFavoritedUsUpdates.isEmpty)
        #expect(context.storedNostrPeerRoutes.isEmpty)

        context.favoriteRelationshipsByNoiseKey[noiseKey] = makeFavoriteRelationship(
            noiseKey: noiseKey,
            nickname: "new name",
            isFavorite: true
        )
        coordinator.applyHeldFavoriteNotices()
        coordinator.applyHeldFavoriteNotices()

        #expect(context.peerFavoritedUsUpdates.count == 1)
        #expect(context.peerFavoritedUsUpdates.first?.noiseKey == noiseKey)
        #expect(context.peerFavoritedUsUpdates.first?.favorited == true)
        #expect(context.peerFavoritedUsUpdates.first?.nickname == "new name")
        #expect(context.peerFavoritedUsUpdates.first?.nostrPublicKey == identity.npub)
        #expect(context.storedNostrPeerRoutes.count == 1)
    }

    @Test @MainActor
    func heldNoticeIsCheckedAgainWhenItIsUsed() async throws {
        let noiseKey = Data(repeating: 0x24, count: 32)
        let identity = try NostrIdentity.generate()
        func contextAfterUse(
            change: (MockChatPrivateConversationContext) -> Void
        ) -> MockChatPrivateConversationContext {
            let context = MockChatPrivateConversationContext()
            let coordinator = ChatPrivateConversationCoordinator(context: context)
            context.isStealthMode = true
            coordinator.handleFavoriteNotification(
                "[FAVORITED]:\(identity.npub)",
                from: PeerID(hexData: noiseKey),
                senderNickname: "friend",
                senderNostrPubkeyHex: identity.publicKeyHex
            )
            change(context)
            context.favoriteRelationshipsByNoiseKey[noiseKey] = makeFavoriteRelationship(
                noiseKey: noiseKey,
                isFavorite: true
            )
            coordinator.applyHeldFavoriteNotices()
            return context
        }

        // Another peer owns the Nostr key by now.
        let takenKey = contextAfterUse {
            $0.favoriteNoiseKeysByNostrKey[identity.npub] = Data(repeating: 0x25, count: 32)
        }
        #expect(takenKey.peerFavoritedUsUpdates.count == 1)
        #expect(takenKey.peerFavoritedUsUpdates.first?.nostrPublicKey == nil)
        #expect(takenKey.storedNostrPeerRoutes.isEmpty)

        let blockedNostrKey = contextAfterUse { $0.blockedNostrPubkeys = [identity.publicKeyHex] }
        #expect(blockedNostrKey.peerFavoritedUsUpdates.isEmpty)

        let blockedPeer = contextAfterUse { $0.blockedPeers = [PeerID(hexData: noiseKey)] }
        #expect(blockedPeer.peerFavoritedUsUpdates.isEmpty)
    }

    @Test @MainActor
    func newNostrKeysCannotPushOutAKnownPeersHeldNotice() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let cap = ChatPrivateConversationCoordinator.heldFavoriteNoticeCap
        let knownNoiseKey = Data(repeating: 0x26, count: 32)
        let strangerNoiseKey = Data(repeating: 0x27, count: 32)
        context.isStealthMode = true
        func receiveInvite(from identity: NostrIdentity) throws {
            coordinator.handleFavoriteNotification(
                try makeSignedFavoriteNotice(noiseKey: strangerNoiseKey, identity: identity),
                from: PeerID(nostr_: identity.publicKeyHex),
                senderNickname: "stranger",
                senderNostrPubkeyHex: identity.publicKeyHex
            )
        }

        coordinator.handleFavoriteNotification(
            "[FAVORITED]",
            from: PeerID(hexData: knownNoiseKey),
            senderNickname: "friend"
        )
        let senders = try (0...cap).map { _ in try NostrIdentity.generate() }
        for sender in senders {
            try receiveInvite(from: sender)
        }
        // A sender that repeats itself takes only one place.
        try receiveInvite(from: senders[cap])

        let held = coordinator.heldFavoriteNotices
        #expect(held.filter { !$0.isFromKnownPeer }.map(\.senderNostrPubkeyHex) == senders.dropFirst().map(\.publicKeyHex))
        #expect(held.filter(\.isFromKnownPeer).map(\.noiseKey) == [knownNoiseKey])

        // Known peers have the same limit, and a very long notice is not kept.
        for index in 0..<cap {
            coordinator.handleFavoriteNotification(
                "[FAVORITED]",
                from: PeerID(hexData: Data(repeating: 0x40 + UInt8(index), count: 32)),
                senderNickname: "peer"
            )
        }
        coordinator.handleFavoriteNotification(
            "[FAVORITED]:" + String(repeating: "x", count: ChatPrivateConversationCoordinator.heldFavoriteNoticeMaxBytes),
            from: PeerID(hexData: strangerNoiseKey),
            senderNickname: "stranger"
        )
        let heldKnown = coordinator.heldFavoriteNotices.filter(\.isFromKnownPeer).map(\.noiseKey)
        #expect(heldKnown.count == cap)
        #expect(!heldKnown.contains(knownNoiseKey))
        #expect(!heldKnown.contains(strangerNoiseKey))
        #expect(coordinator.heldFavoriteNotices.count == 2 * cap)
    }

    @Test @MainActor
    func unfavoriteOrPanicRemovesAHeldNotice() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let knownNoiseKey = Data(repeating: 0x28, count: 32)
        let strangerNoiseKey = Data(repeating: 0x29, count: 32)
        let stranger = try NostrIdentity.generate()
        let strangerPeerID = PeerID(nostr_: stranger.publicKeyHex)
        let invite = try makeSignedFavoriteNotice(noiseKey: strangerNoiseKey, identity: stranger)
        context.isStealthMode = true
        func receiveBoth() {
            coordinator.handleFavoriteNotification(
                "[FAVORITED]",
                from: PeerID(hexData: knownNoiseKey),
                senderNickname: "friend"
            )
            coordinator.handleFavoriteNotification(
                invite,
                from: strangerPeerID,
                senderNickname: "stranger",
                senderNostrPubkeyHex: stranger.publicKeyHex
            )
        }

        receiveBoth()
        #expect(coordinator.heldFavoriteNotices.map(\.noiseKey) == [knownNoiseKey, strangerNoiseKey])

        coordinator.handleFavoriteNotification(
            "[UNFAVORITED]",
            from: PeerID(hexData: knownNoiseKey),
            senderNickname: "friend"
        )
        #expect(coordinator.heldFavoriteNotices.map(\.noiseKey) == [strangerNoiseKey])
        coordinator.handleFavoriteNotification(
            "[UNFAVORITED]",
            from: strangerPeerID,
            senderNickname: "stranger",
            senderNostrPubkeyHex: stranger.publicKeyHex
        )
        #expect(coordinator.heldFavoriteNotices.isEmpty)

        receiveBoth()
        coordinator.resetForPanic()
        #expect(coordinator.heldFavoriteNotices.isEmpty)
    }

    @Test @MainActor
    func nostrUnfavoriteRemovesOnlyTheMeshNoticeThatItsKeySigned() async throws {
        let noiseKey = Data(repeating: 0x2D, count: 32)
        let otherNoiseKey = Data(repeating: 0x2E, count: 32)
        let identity = try NostrIdentity.generate()
        let signedNotice = try makeSignedFavoriteNotice(noiseKey: noiseKey, identity: identity)
        func heldAfterUnfavorite(
            notice: String,
            unfavoriteFrom peerID: PeerID,
            prepare: (MockChatPrivateConversationContext) -> Void = { _ in }
        ) -> [Data] {
            let context = MockChatPrivateConversationContext()
            let coordinator = ChatPrivateConversationCoordinator(context: context)
            context.isStealthMode = true
            prepare(context)
            coordinator.handleFavoriteNotification(notice, from: PeerID(hexData: noiseKey), senderNickname: "friend")
            #expect(coordinator.heldFavoriteNotices.map(\.noiseKey) == [noiseKey])
            coordinator.handleFavoriteNotification(
                "[UNFAVORITED]:\(identity.npub)",
                from: peerID,
                senderNickname: "friend",
                senderNostrPubkeyHex: identity.publicKeyHex
            )
            return coordinator.heldFavoriteNotices.map(\.noiseKey)
        }
        let unknownSender = PeerID(nostr_: identity.publicKeyHex)

        #expect(heldAfterUnfavorite(notice: signedNotice, unfavoriteFrom: unknownSender).isEmpty)
        // The device ties the Nostr key to another Noise key.
        #expect(heldAfterUnfavorite(notice: signedNotice, unfavoriteFrom: PeerID(hexData: otherNoiseKey)) {
            $0.favoriteNoiseKeysByNostrKey[identity.npub] = otherNoiseKey
        }.isEmpty)

        // The Nostr key signed another Noise key, or signed nothing.
        let noticeForAnotherKey = try makeSignedFavoriteNotice(noiseKey: otherNoiseKey, identity: identity)
        #expect(heldAfterUnfavorite(notice: noticeForAnotherKey, unfavoriteFrom: unknownSender) == [noiseKey])
        #expect(heldAfterUnfavorite(notice: "[FAVORITED]:\(identity.npub)", unfavoriteFrom: unknownSender) == [noiseKey])
    }

    @Test @MainActor
    func blockDiscardsTheHeldNoticesOfTheBlockedPersonOnly() async throws {
        // One notice came over the mesh, one over Nostr from a known Noise
        // key, and one over Nostr with an invite that names the Noise key.
        let noiseKeys = (0..<3).map { Data(repeating: 0x50 + UInt8($0), count: 32) }
        let identities = try (0..<3).map { _ in try NostrIdentity.generate() }
        let invites = try zip(noiseKeys, identities).map { try makeSignedFavoriteNotice(noiseKey: $0, identity: $1) }
        func received() -> (MockChatPrivateConversationContext, ChatPrivateConversationCoordinator) {
            let context = MockChatPrivateConversationContext()
            let coordinator = ChatPrivateConversationCoordinator(context: context)
            context.isStealthMode = true
            coordinator.handleFavoriteNotification(invites[0], from: PeerID(hexData: noiseKeys[0]), senderNickname: "friend")
            coordinator.handleFavoriteNotification(
                "[FAVORITED]:\(identities[1].npub)",
                from: PeerID(hexData: noiseKeys[1]),
                senderNickname: "friend",
                senderNostrPubkeyHex: identities[1].publicKeyHex
            )
            coordinator.handleFavoriteNotification(
                invites[2],
                from: PeerID(nostr_: identities[2].publicKeyHex),
                senderNickname: "friend",
                senderNostrPubkeyHex: identities[2].publicKeyHex
            )
            #expect(coordinator.heldFavoriteNotices.map(\.noiseKey) == noiseKeys)
            return (context, coordinator)
        }

        for blocked in 0..<3 {
            for byNostrKey in [false, true] {
                let (context, coordinator) = received()
                if byNostrKey {
                    context.blockedNostrPubkeys = [identities[blocked].publicKeyHex]
                } else {
                    context.blockedPeers = [PeerID(hexData: noiseKeys[blocked])]
                }
                coordinator.discardHeldFavoriteNoticesOfBlockedPeers()
                let others = noiseKeys.filter { $0 != noiseKeys[blocked] }
                #expect(coordinator.heldFavoriteNotices.map(\.noiseKey) == others)

                // The user unblocks the person and favorites all three.
                context.blockedNostrPubkeys = []
                context.blockedPeers = []
                for noiseKey in noiseKeys {
                    context.favoriteRelationshipsByNoiseKey[noiseKey] = makeFavoriteRelationship(
                        noiseKey: noiseKey,
                        isFavorite: true
                    )
                }
                coordinator.applyHeldFavoriteNotices()
                #expect(context.peerFavoritedUsUpdates.map(\.noiseKey) == others)
            }
        }
    }

    @Test @MainActor
    func heldNoticeIsDroppedWhenTheContactsWereErasedSince() async throws {
        let noiseKey = Data(repeating: 0x2C, count: 32)
        let identity = try NostrIdentity.generate()
        func receiveNotice(_ coordinator: ChatPrivateConversationCoordinator) {
            coordinator.handleFavoriteNotification(
                "[FAVORITED]:\(identity.npub)",
                from: PeerID(hexData: noiseKey),
                senderNickname: "friend",
                senderNostrPubkeyHex: identity.publicKeyHex
            )
        }

        // The store's own notice of the erase reaches the coordinator before
        // the contacts of the other identity arrive, or it does not.
        for erasureIsNoticed in [true, false] {
            let context = MockChatPrivateConversationContext()
            let coordinator = ChatPrivateConversationCoordinator(context: context)
            context.isStealthMode = true
            receiveNotice(coordinator)
            #expect(coordinator.heldFavoriteNotices.count == 1)

            context.favoritesClearGeneration += 1
            if erasureIsNoticed {
                coordinator.applyHeldFavoriteNotices()
                #expect(coordinator.heldFavoriteNotices.isEmpty)
            }
            context.favoriteRelationshipsByNoiseKey[noiseKey] = makeFavoriteRelationship(
                noiseKey: noiseKey,
                isFavorite: true
            )
            coordinator.applyHeldFavoriteNotices()

            #expect(context.peerFavoritedUsUpdates.isEmpty)
            #expect(context.storedNostrPeerRoutes.isEmpty)
            #expect(coordinator.heldFavoriteNotices.isEmpty)
        }

        // A notice that arrives after the erase is for the new contacts.
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        context.isStealthMode = true
        context.favoritesClearGeneration += 1
        receiveNotice(coordinator)
        context.favoriteRelationshipsByNoiseKey[noiseKey] = makeFavoriteRelationship(
            noiseKey: noiseKey,
            isFavorite: true
        )
        coordinator.applyHeldFavoriteNotices()

        #expect(context.peerFavoritedUsUpdates.map(\.noiseKey) == [noiseKey])
        #expect(context.peerFavoritedUsUpdates.first?.favorited == true)
    }

    @Test @MainActor
    func signedInviteInStealthModeCountsForAFavoriteAndWaitsForAStranger() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let favoriteNoiseKey = Data(repeating: 0x2A, count: 32)
        let strangerNoiseKey = Data(repeating: 0x2B, count: 32)
        let favorite = try NostrIdentity.generate()
        let stranger = try NostrIdentity.generate()
        context.favoriteRelationshipsByNoiseKey[favoriteNoiseKey] = makeFavoriteRelationship(
            noiseKey: favoriteNoiseKey,
            isFavorite: true
        )
        context.isStealthMode = true
        // Only the invite names the Noise key of these Nostr senders.
        for (noiseKey, identity) in [(favoriteNoiseKey, favorite), (strangerNoiseKey, stranger)] {
            coordinator.handleFavoriteNotification(
                try makeSignedFavoriteNotice(noiseKey: noiseKey, identity: identity),
                from: PeerID(nostr_: identity.publicKeyHex),
                senderNickname: "friend",
                senderNostrPubkeyHex: identity.publicKeyHex
            )
        }

        #expect(context.registeredFriendInvites.map(\.noisePublicKey) == [favoriteNoiseKey])
        #expect(context.peerFavoritedUsUpdates.map(\.noiseKey) == [favoriteNoiseKey])
        #expect(context.peerFavoritedUsUpdates.first?.nostrPublicKey == favorite.npub)
        #expect(context.storedNostrPeerRoutes.map(\.noiseKey) == [favoriteNoiseKey])

        context.favoriteRelationshipsByNoiseKey[strangerNoiseKey] = makeFavoriteRelationship(
            noiseKey: strangerNoiseKey,
            isFavorite: true
        )
        coordinator.applyHeldFavoriteNotices()

        #expect(context.registeredFriendInvites.map(\.noisePublicKey) == [favoriteNoiseKey, strangerNoiseKey])
        #expect(context.peerFavoritedUsUpdates.last?.noiseKey == strangerNoiseKey)
        #expect(context.peerFavoritedUsUpdates.last?.nostrPublicKey == stranger.npub)
    }

    @Test @MainActor
    func nostrPrivateMessage_blockedNoisePeerIsDroppedWithoutNostrBlockEntry() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let blockedNoise = Data(repeating: 0x99, count: 32)
        let convKey = PeerID(hexData: blockedNoise)
        let sender = try NostrIdentity.generate()
        context.blockedPeers = [convKey]
        let payloadData = PrivateMessagePacket(messageID: "blocked-dm-1", content: "hi").encode()!

        coordinator.handlePrivateMessage(
            NoisePayload(type: .privateMessage, data: payloadData),
            senderPubkey: sender.publicKeyHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date()
        )

        #expect(context.geoDeliveryAcks.isEmpty)
        #expect(context.privateChats[convKey] == nil)
        #expect(context.privateMessageNotifications.isEmpty)
    }

    /// A Nostr DM whose sender resolved to a known noise key must be labeled
    /// with the favorite's nickname, not the geohash-scoped anon fallback.
    @Test @MainActor
    func nostrPrivateMessage_noiseKeyedConversationUsesFavoriteNickname() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xDA, count: 32)
        let convKey = PeerID(hexData: noiseKey)
        let senderPubkey = "0badc0de00112233"
        // No displayNamesByPubkey entry: the geo fallback would be "anon".
        context.favoriteRelationshipsByNoiseKey[noiseKey] = makeFavoriteRelationship(
            noiseKey: noiseKey,
            nostrPublicKey: "npub1bob",
            nickname: "bob",
            isFavorite: true,
            theyFavoritedUs: true
        )

        let payloadData = PrivateMessagePacket(messageID: "nostr-dm-1", content: "hello from afar").encode()!
        let payload = NoisePayload(type: .privateMessage, data: payloadData)

        coordinator.handlePrivateMessage(
            payload,
            senderPubkey: senderPubkey,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date()
        )

        #expect(context.privateChats[convKey]?.first?.sender == "bob")
    }

    @Test(arguments: ["[FAVORITED] looks awesome", "[UNFAVORITED] is a label", "  [FAVORITED]ish\n"]) @MainActor
    func favoriteMarkerProseStaysChatTextAcrossPushReplayAndMesh(_ body: String) throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let peer = PeerID(hexData: Data(repeating: 0xEE, count: 32))
        let sender = String(repeating: "d", count: 64)
        let now = Date()

        let handoff = coordinator.ingestPushDecryptedBitChatMessage(
            messageID: "prose", content: body, senderPubkey: sender, convKey: peer, messageTimestamp: now
        )
        #expect(handoff.didInsert)
        coordinator.handlePrivateMessage(
            try privateMessagePayload(id: "prose", content: body),
            senderPubkey: sender, convKey: peer, id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: now
        )
        #expect(context.privateChats[peer]?.map(\.content) == [body])
        #expect(context.geoDeliveryAcks.map(\.messageID) == ["prose"])

        coordinator.handlePrivateMessage(makeIncomingMessage(id: "mesh-prose", content: body, senderPeerID: peer))
        #expect(context.privateChats[peer]?.map(\.id) == ["prose", "mesh-prose"])
        #expect(context.peerFavoritedUsUpdates.isEmpty)
    }

    /// Over Nostr, [FAVORITED] markers arrive as embedded PMs on the convKey
    /// path; they must update the relationship, not render as chat text.
    @Test @MainActor
    func nostrPrivateMessage_favoritedMarkerUpdatesRelationshipInsteadOfAppending() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xEE, count: 32)
        // The inbound pipeline resolves known favorites to their noise-key ID.
        let convKey = PeerID(hexData: noiseKey)
        let aliceIdentity = try NostrIdentity.generate()
        let senderPubkey = aliceIdentity.publicKeyHex
        context.displayNamesByPubkey[senderPubkey] = "alice#1234"

        let payloadData = PrivateMessagePacket(messageID: "fav-1", content: "[FAVORITED]:\(aliceIdentity.npub)").encode()!
        let payload = NoisePayload(type: .privateMessage, data: payloadData)

        coordinator.handlePrivateMessage(
            payload,
            senderPubkey: senderPubkey,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date()
        )

        #expect(context.peerFavoritedUsUpdates.count == 1)
        #expect(context.peerFavoritedUsUpdates.first?.noiseKey == noiseKey)
        #expect(context.peerFavoritedUsUpdates.first?.favorited == true)
        #expect(context.peerFavoritedUsUpdates.first?.nostrPublicKey == aliceIdentity.npub)
        #expect(context.storedNostrPeerRoutes.count == 1)
        #expect(context.privateChats[convKey, default: []].isEmpty)
    }

    @Test @MainActor
    func sendPrivateMessage_routesViaMutualFavoriteNostrWhenPeerOffline() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xCD, count: 32)
        let peerID = PeerID(hexData: noiseKey)
        context.favoriteRelationshipsByNoiseKey[noiseKey] = makeFavoriteRelationship(
            noiseKey: noiseKey,
            nostrPublicKey: "npub1bob",
            nickname: "bob",
            isFavorite: true,
            theyFavoritedUs: true
        )

        coordinator.sendPrivateMessage("hello bob", to: peerID)

        // Offline but mutual favorite with a Nostr key: routed, marked sent,
        // and the nickname falls back to the favorite relationship.
        #expect(context.routedPrivateMessages.map(\.content) == ["hello bob"])
        #expect(context.privateChats[peerID]?.first?.deliveryStatus == .sent)
        #expect(context.privateChats[peerID]?.first?.recipientNickname == "bob")
    }

    /// Same as above, but the conversation is keyed by the SHORT mesh ID —
    /// the DM window was opened while the peer was on mesh, then they went
    /// out of range. The favorite must resolve via the derived short ID and
    /// route over Nostr instead of failing "peer not reachable".
    @Test @MainActor
    func sendPrivateMessage_routesViaNostrWhenMeshKeyedPeerGoesOffline() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let noiseKey = Data(repeating: 0xCE, count: 32)
        let shortID = PeerID(publicKey: noiseKey)
        context.favoriteRelationshipsByNoiseKey[noiseKey] = makeFavoriteRelationship(
            noiseKey: noiseKey,
            nostrPublicKey: "npub1bob",
            nickname: "bob",
            isFavorite: true,
            theyFavoritedUs: true
        )

        coordinator.sendPrivateMessage("hello again", to: shortID)

        #expect(context.routedPrivateMessages.map(\.content) == ["hello again"])
        #expect(context.privateChats[shortID]?.first?.deliveryStatus == .sent)
        #expect(context.privateChats[shortID]?.first?.recipientNickname == "bob")
    }

    /// Field-found: pre-judging reachability here marked the message failed
    /// without ever routing it, so the router's retained outbox, courier
    /// deposits, and bridge drops never got a chance. A fully unreachable
    /// non-favorite must still be routed and stay "sending" (the router's
    /// callbacks later move it to carried/delivered or expire it as failed).
    @Test @MainActor
    func sendPrivateMessage_routesAndStaysSendingWhenOfflineWithoutMutualFavorite() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let peerID = PeerID(hexData: Data(repeating: 0xCD, count: 32))

        coordinator.sendPrivateMessage("hello?", to: peerID)

        #expect(context.routedPrivateMessages.map(\.content) == ["hello?"])
        #expect(context.privateChats[peerID]?.first?.deliveryStatus == .sending)
    }

    @Test(arguments: [false, true]) @MainActor
    func oversizedPrivateMessageFailsWithoutRouting(isGeohash: Bool) {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let peerID: PeerID
        if isGeohash {
            let pubkey = String(repeating: "a", count: 64)
            peerID = PeerID(str: "nostr_" + String(pubkey.prefix(16)))
            context.geohashesByGeoDM[peerID] = "0000"
            context.nostrKeyMapping[peerID] = pubkey
        } else {
            peerID = PeerID(str: "abcd1234abcd1234")
        }

        let content = String(repeating: "é", count: 128)
        coordinator.sendPrivateMessage(content, to: peerID)

        #expect(context.privateChats[peerID]?.map(\.content) == [content])
        #expect(context.privateChats[peerID]?.first?.deliveryStatus == .failed(
            reason: String(localized: "content.delivery.reason.too_long", defaultValue: "message too long")
        ))
        #expect(context.routedPrivateMessages.isEmpty)
        #expect(context.geoPrivateMessages.isEmpty)

        // The multibyte UTF-8 boundary still sends: 127 × 2 + 1 = 255 bytes.
        let boundaryContent = String(repeating: "é", count: 127) + "a"
        #expect(boundaryContent.utf8.count == PrivateMessagePacket.maxContentUTF8Bytes)
        coordinator.sendPrivateMessage(boundaryContent, to: peerID)

        #expect(context.privateChats[peerID]?.map(\.content) == [content, boundaryContent])
        #expect(context.privateChats[peerID]?.last?.deliveryStatus == (isGeohash ? .sent : .sending))
        #expect(context.routedPrivateMessages.map(\.content) == (isGeohash ? [] : [boundaryContent]))
        #expect(context.geoPrivateMessages.map(\.content) == (isGeohash ? [boundaryContent] : []))
    }

    @Test @MainActor
    func sendGeohashDM_usesBoundGeohashFromMeshAndQueuesWhileOffline() throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let recipientHex = String(repeating: "b", count: 64)
        let convKey = PeerID(nostr_: recipientHex)

        // Active public tab is `#mesh`, but this GeoDM thread already knows its geohash.
        context.activeChannel = .mesh
        context.geohashesByGeoDM[convKey] = "u4pruydq"
        context.nostrKeyMapping[convKey] = recipientHex
        context.nostrRelayConnected = false

        coordinator.sendGeohashDM("still works from mesh!", to: convKey)

        // Queued (stays `.sending`) instead of failing with "not in location channel" or dropping.
        #expect(context.privateChats[convKey]?.count == 1)
        #expect(context.privateChats[convKey]?.first?.content == "still works from mesh!")
        #expect(context.privateChats[convKey]?.first?.deliveryStatus == .sending)
        #expect(context.geoPrivateMessages.isEmpty)

        // Relays come online -> flushes queued GeoDM and advances `.sending` -> `.sent`.
        context.nostrRelayConnected = true
        coordinator.flushPendingGeohashDMs()

        #expect(context.geoPrivateMessages.map(\.content) == ["still works from mesh!"])
        #expect(context.privateChats[convKey]?.first?.deliveryStatus == .sent)
    }

    @Test @MainActor
    func mutualBLEDM_autoExchangesSignedNostrRouteAndVerifiesInboundProof() throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let myNostr = try NostrIdentity.generate()
        let bobNostr = try NostrIdentity.generate()
        let bobNoiseKey = Data(repeating: 0x77, count: 32)
        let bobSigningKey = Data(repeating: 0x88, count: 32)
        let bobShortID = PeerID(publicKey: bobNoiseKey)

        context.myNostrIdentityOverride = myNostr
        context.connectedPeers.insert(bobShortID)
        context.noiseKeysByPeerID[bobShortID] = bobNoiseKey
        context.nicknamesByPeerID[bobShortID] = "bob"

        // 1. Unilateral DM from us -> no route exchange yet (no spam to one-way contacts).
        coordinator.sendPrivateMessage("hey bob", to: bobShortID)
        #expect(context.sentNostrRouteExchanges.isEmpty)

        // 2. Bob replies over BLE -> mutual conversation consent exists -> we emit signed route exchange.
        let bobReply = BitchatMessage(
            id: "bob-reply-1",
            sender: "bob",
            content: "yo!",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: context.nickname,
            senderPeerID: bobShortID
        )
        coordinator.handlePrivateMessage(bobReply)
        #expect(context.sentNostrRouteExchanges.count == 1)
        #expect(context.sentNostrRouteExchanges.first?.peerID == bobShortID)

        // 3. Valid signed route exchange from Bob is accepted and stored.
        let bobSigned = try #require(FriendInvite.makeSigned(
            nickname: "bob",
            noisePublicKey: bobNoiseKey,
            signingPublicKey: bobSigningKey,
            nostrIdentity: bobNostr
        ))
        let bobPayload = try #require(bobSigned.favoriteAcceptancePayload().data(using: .utf8))
        coordinator.handleNostrRouteExchangePayload(from: bobShortID, payload: bobPayload)
        #expect(context.storedNostrPeerRoutes.count == 1)
        #expect(context.storedNostrPeerRoutes.first?.noiseKey == bobNoiseKey)
        #expect(context.storedNostrPeerRoutes.first?.nostrPubkey == bobNostr.npub)

        // 4. Forged route exchange claiming a mismatched Noise key is rejected.
        let wrongNoiseSigned = try #require(FriendInvite.makeSigned(
            nickname: "evil",
            noisePublicKey: Data(repeating: 0x99, count: 32),
            signingPublicKey: bobSigningKey,
            nostrIdentity: try NostrIdentity.generate()
        ))
        let wrongPayload = try #require(wrongNoiseSigned.favoriteAcceptancePayload().data(using: .utf8))
        coordinator.handleNostrRouteExchangePayload(from: bobShortID, payload: wrongPayload)
        #expect(context.storedNostrPeerRoutes.count == 1)
    }

    @Test @MainActor
    func nostrPeerRouteStore_persistsEncryptedAcrossRestartAndBlocksHijack() throws {
        let keychain = MockKeychain()
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nostr-peer-routes-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let aliceNoise = Data(repeating: 0x11, count: 32)
        let bobNoise = Data(repeating: 0x22, count: 32)
        let aliceNostrHex = String(repeating: "aa", count: 32)

        let store = NostrPeerRouteStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        #expect(store.upsert(noisePublicKey: aliceNoise, nostrPubkey: aliceNostrHex, nickname: "alice"))
        // Another peer cannot claim Alice's Nostr pubkey.
        #expect(!store.upsert(noisePublicKey: bobNoise, nostrPubkey: aliceNostrHex, nickname: "bob"))
        AppSupportFileStore.drainPendingWrites()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        let reloaded = NostrPeerRouteStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        #expect(reloaded.nostrPubkeyHex(forNoiseKey: aliceNoise) == aliceNostrHex)
        #expect(reloaded.noisePublicKey(forNostrPubkey: aliceNostrHex) == aliceNoise)
        #expect(reloaded.nickname(forNoiseKey: aliceNoise) == "alice")

        // Turning off history persistence deletes disk/keychain data while keeping active RAM routes.
        reloaded.clearPersistedData()
        #expect(reloaded.nostrPubkeyHex(forNoiseKey: aliceNoise) == aliceNostrHex)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // RAM-only / Stealth mode never writes peer_routes.sealed or loads surviving disk files.
        let privacyCenter = NotificationCenter()
        var persistenceEnabled = false
        let ramOnly = NostrPeerRouteStore(
            keychain: keychain,
            notificationCenter: privacyCenter,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { persistenceEnabled }
        )
        #expect(ramOnly.upsert(noisePublicKey: bobNoise, nostrPubkey: String(repeating: "bb", count: 32), nickname: "bob"))
        AppSupportFileStore.drainPendingWrites()
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        persistenceEnabled = true
        privacyCenter.post(name: PrivacyModeSettings.didChangeNotification, object: nil)
        AppSupportFileStore.drainPendingWrites()
        let afterReenable = NostrPeerRouteStore(
            keychain: keychain,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        #expect(afterReenable.nostrPubkeyHex(forNoiseKey: bobNoise) == String(repeating: "bb", count: 32))

        reloaded.wipe()
        #expect(reloaded.routes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test @MainActor
    func privateMessage_reactionToggleOffSuppressesNotificationAndOldNostrMarksCatchUp() async {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = nil

        // First reaction notifies; toggling it off does not.
        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "react-1", sender: "bob", content: "[react:abcd1234:👍]", senderPeerID: peerID)
        )
        #expect(context.privateMessageNotifications.count == 1)

        coordinator.handlePrivateMessage(
            makeIncomingMessage(id: "react-2", sender: "bob", content: "[react:abcd1234:👍]", senderPeerID: peerID)
        )
        #expect(context.privateMessageNotifications.count == 1)

        // Old Nostr DM (>30s) marks isCatchUp = true so reconnect bursts coalesce.
        let senderPubkey = String(repeating: "ab", count: 32)
        let convKey = PeerID(nostr_: senderPubkey)
        let payloadData = PrivateMessagePacket(messageID: "nostr-old-1", content: "earlier note").encode()!
        coordinator.handlePrivateMessage(
            NoisePayload(type: .privateMessage, data: payloadData),
            senderPubkey: senderPubkey,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date().addingTimeInterval(-120)
        )
        #expect(context.privateMessageNotifications.count == 2)
        #expect(context.privateMessageCatchUpFlags.last == true)
    }

    @Test @MainActor
    func nostrRouteExchange_requiresBilateralConsentRespectsStealthAndDropsUnsolicitedInbound() async throws {
        let context = MockChatPrivateConversationContext()
        let myIdentity = try NostrIdentity.generate()
        let peerNostr = try NostrIdentity.generate()
        context.myNostrIdentityOverride = myIdentity
        let coordinator = ChatPrivateConversationCoordinator(context: context)

        let peerNoiseKey = Data((0..<32).map { UInt8($0 &+ 19) })
        let peerSigningKey = Data((0..<32).map { UInt8($0 &+ 51) })
        let shortPeerID = PeerID(publicKey: peerNoiseKey)
        context.noiseKeysByPeerID[shortPeerID] = peerNoiseKey
        context.connectedPeers = [shortPeerID]

        let peerSigned = try #require(FriendInvite.makeSigned(
            nickname: "peer",
            noisePublicKey: peerNoiseKey,
            signingPublicKey: peerSigningKey,
            nostrIdentity: peerNostr
        ))
        let peerPayload = try #require(peerSigned.favoriteAcceptancePayload().data(using: .utf8))

        // 0. Unsolicited BLE stranger (no DM sent by us and not favorited) cannot plant a route.
        coordinator.handleNostrRouteExchangePayload(from: shortPeerID, payload: peerPayload)
        #expect(context.storedNostrPeerRoutes.isEmpty)
        #expect(context.sentNostrRouteExchanges.isEmpty)

        // 1. One-way outgoing DM or unilateral favorite alone must NOT disclose our npub yet.
        coordinator.sendPrivateMessage("hey", to: shortPeerID)
        #expect(context.sentNostrRouteExchanges.isEmpty)
        context.favoriteRelationshipsByNoiseKey[peerNoiseKey] = .init(
            peerNoisePublicKey: peerNoiseKey,
            peerNostrPublicKey: nil,
            peerNickname: "peer",
            isFavorite: true,
            theyFavoritedUs: false,
            favoritedAt: Date(),
            lastUpdated: Date()
        )
        coordinator.maybeExchangeNostrRouteOverNoise(with: shortPeerID)
        #expect(context.sentNostrRouteExchanges.isEmpty)

        // 2. Stealth Mode suppresses both outbound disclosure (without even touching currentNostrIdentity)
        // and inbound route acceptance, even when mutual consent exists.
        context.favoriteRelationshipsByNoiseKey[peerNoiseKey] = .init(
            peerNoisePublicKey: peerNoiseKey,
            peerNostrPublicKey: nil,
            peerNickname: "peer",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(),
            lastUpdated: Date()
        )
        context.isStealthMode = true
        let identityCallsBeforeStealth = context.currentNostrIdentityCallCount
        coordinator.maybeExchangeNostrRouteOverNoise(with: shortPeerID)
        coordinator.handleNostrRouteExchangePayload(from: shortPeerID, payload: peerPayload)
        #expect(context.currentNostrIdentityCallCount == identityCallsBeforeStealth)
        #expect(context.sentNostrRouteExchanges.isEmpty)
        #expect(context.storedNostrPeerRoutes.isEmpty)
        context.isStealthMode = false

        // 3. Blocked Nostr pubkey on inbound 0x22 is rejected even when peer is locally initiated.
        context.blockedNostrPubkeys.insert(peerNostr.publicKeyHex.lowercased())
        coordinator.handleNostrRouteExchangePayload(from: shortPeerID, payload: peerPayload)
        #expect(context.storedNostrPeerRoutes.isEmpty)
        context.blockedNostrPubkeys.removeAll()

        // 4. In Everyday Mode with mutual favorite consent, Noise auth exchanges once per connection
        // and retries after BLE disconnect clears the sent guard.
        coordinator.maybeExchangeNostrRouteOverNoise(with: shortPeerID)
        #expect(context.sentNostrRouteExchanges.count == 1)
        #expect(context.sentNostrRouteExchanges.first?.peerID == shortPeerID)
        coordinator.maybeExchangeNostrRouteOverNoise(with: shortPeerID)
        #expect(context.sentNostrRouteExchanges.count == 1)

        coordinator.clearNostrRouteExchangeSent(for: peerNoiseKey)
        coordinator.maybeExchangeNostrRouteOverNoise(with: shortPeerID)
        #expect(context.sentNostrRouteExchanges.count == 2)

        // A connected peer that already sent once can reply to a refresh.
        let refresh = peerPayload + Data(":route-refresh-v1".utf8)
        coordinator.handleNostrRouteExchangePayload(from: shortPeerID, payload: refresh)
        #expect(context.sentNostrRouteExchanges.count == 3)
        let response = context.sentNostrRouteExchanges.last.flatMap { String(data: $0.payload, encoding: .utf8) }
        #expect(response?.hasSuffix(":route-refresh-v1") == false)
        coordinator.handleNostrRouteExchangePayload(from: shortPeerID, payload: refresh)
        #expect(context.sentNostrRouteExchanges.count == 3)

        // The local transition starts a new exchange without reconnecting.
        coordinator.resetNostrRouteExchangesForStealth(learnedRouteNoiseKeys: [peerNoiseKey])
        coordinator.maybeExchangeNostrRouteOverNoise(with: shortPeerID)
        #expect(context.sentNostrRouteExchanges.count == 4)
        let request = context.sentNostrRouteExchanges.last.flatMap { String(data: $0.payload, encoding: .utf8) }
        #expect(request?.hasSuffix(":route-refresh-v1") == true)

        // 5. Blocked peers (short OR stable ID) never receive our signed Nostr bundle.
        coordinator.clearNostrRouteExchangeSent(for: peerNoiseKey)
        context.blockedPeers.insert(PeerID(hexData: peerNoiseKey))
        coordinator.maybeExchangeNostrRouteOverNoise(with: shortPeerID)
        #expect(context.sentNostrRouteExchanges.count == 4)
    }

    @Test @MainActor
    func sendGeohashDM_guardsQueueExpiryConfirmationAndMaxRetries() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let recipientIdentity = try NostrIdentity.generate()
        let recipientHex = recipientIdentity.publicKeyHex
        let peerID = PeerID(nostr_: recipientHex)

        // 1. Not in a location channel and no mapped geohash -> posts local thread system error.
        context.activeChannel = .mesh
        coordinator.sendGeohashDM("orphan msg", to: peerID)
        #expect(context.privateSystemMessages.last?.peerID == peerID)

        // An open location channel does not sign for a thread it does not own.
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pru"))
        coordinator.sendGeohashDM("still orphan", to: peerID)
        #expect(context.privateSystemMessages.map(\.peerID) == [peerID, peerID])
        #expect(context.privateChats[peerID] == nil)
        #expect(context.geoPrivateMessages.isEmpty)

        // Bind the thread to its geohash.
        context.geohashesByGeoDM[peerID] = "u4pru"

        // 2. Unknown recipient (no nostrKeyMapping) -> marks .failed.
        coordinator.sendGeohashDM("who?", to: peerID)
        if case .failed = context.privateChats[peerID]?.last?.deliveryStatus {} else {
            Issue.record("Expected failed status for unknown recipient")
        }

        // Register mapping, then test blocked recipient -> .failed + blocked notice.
        context.nostrKeyMapping[peerID] = recipientHex
        context.blockedNostrPubkeys.insert(recipientHex)
        coordinator.sendGeohashDM("blocked msg", to: peerID)
        #expect(context.privateChats[peerID]?.contains(where: {
            if case .failed = $0.deliveryStatus { return true }
            return false
        }) == true)
        context.blockedNostrPubkeys.remove(recipientHex)

        // 3. Self-DM (recipientHex == own geohash identity) -> .failed.
        let selfHex = MockChatPrivateConversationContext.dummyIdentity.publicKeyHex
        let selfPeer = PeerID(nostr_: selfHex)
        context.nostrKeyMapping[selfPeer] = selfHex
        context.geohashesByGeoDM[selfPeer] = "u4pru"
        coordinator.sendGeohashDM("self msg", to: selfPeer)
        if case .failed = context.privateChats[selfPeer]?.last?.deliveryStatus {} else {
            Issue.record("Expected failed status for self-DM")
        }

        // 4. Offline relay queues pending GeoDM; flushing >24h later expires it to .failed.
        context.nostrRelayConnected = false
        coordinator.sendGeohashDM("queued offline", to: peerID)
        let queuedMsgID = try #require(context.privateChats[peerID]?.last?.id)
        #expect(context.geoPrivateMessages.isEmpty)

        coordinator.flushPendingGeohashDMs(now: Date().addingTimeInterval(25 * 3600))
        let expiredStatus = context.privateChats[peerID]?.first(where: { $0.id == queuedMsgID })?.deliveryStatus
        if case .failed = expiredStatus {} else {
            Issue.record("Expected expired queued GeoDM to fail after 24h")
        }

        // 5. Online relay with OK confirmation transitions .sending -> .sent.
        context.nostrRelayConnected = true
        context.geoDMConfirmDecision = true
        coordinator.sendGeohashDM("confirmed online", to: peerID)
        let confirmedMsgID = try #require(context.privateChats[peerID]?.last?.id)
        #expect(context.privateChats[peerID]?.first(where: { $0.id == confirmedMsgID })?.deliveryStatus == .sent)

        // 6. Repeated relay rejections (8 attempts) fail terminally.
        context.geoDMConfirmDecision = false
        coordinator.sendGeohashDM("flaky relay", to: peerID)
        let flakyMsgID = try #require(context.privateChats[peerID]?.last?.id)
        for _ in 0..<7 {
            coordinator.flushPendingGeohashDMs()
        }
        let finalStatus = context.privateChats[peerID]?.first(where: { $0.id == flakyMsgID })?.deliveryStatus
        if case .failed = finalStatus {} else {
            Issue.record("Expected terminal failure after 8 rejected GeoDM attempts")
        }
    }

    @Test @MainActor
    func handlePrivateMessage_formatsValidActionMessagesAsSystemAcrossBLEAndNostr() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let blePeerID = PeerID(str: "1122334455667788")
        context.nicknamesByPeerID[blePeerID] = "jack"

        // 1. BLE inbound screenshot notice becomes a system line while notifications keep the peer's display name.
        let bleScreenshot = BitchatMessage(
            id: "ble-ss-1",
            sender: "jack",
            content: "* jack took a screenshot *",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: context.nickname,
            senderPeerID: blePeerID
        )
        coordinator.handlePrivateMessage(bleScreenshot)

        let storedBLE = try #require(context.privateChats[blePeerID]?.first(where: { $0.id == "ble-ss-1" }))
        #expect(storedBLE.sender == "system")
        #expect(storedBLE.content == "jack took a screenshot")
        #expect(storedBLE.senderPeerID == blePeerID)
        #expect(context.privateMessageNotifications.last?.senderName == "jack")
        #expect(context.privateMessageNotifications.last?.message == "jack took a screenshot")

        // 2. Spoofed actor name over BLE stays a regular peer message.
        let spoofedBLE = BitchatMessage(
            id: "ble-ss-spoof",
            sender: "jack",
            content: "* alice took a screenshot *",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: context.nickname,
            senderPeerID: blePeerID
        )
        coordinator.handlePrivateMessage(spoofedBLE)

        let storedSpoof = try #require(context.privateChats[blePeerID]?.first(where: { $0.id == "ble-ss-spoof" }))
        #expect(storedSpoof.sender == "jack")
        #expect(storedSpoof.content == "* alice took a screenshot *")

        // 3. Nostr BitChat embedded DM action notice formats as system too.
        let nostrPubkey = String(repeating: "a", count: 64)
        let nostrNoiseKey = Data(repeating: 0x33, count: 32)
        let nostrConvKey = PeerID(hexData: nostrNoiseKey)
        context.favoriteRelationshipsByNoiseKey[nostrNoiseKey] = makeFavoriteRelationship(
            noiseKey: nostrNoiseKey,
            nostrPublicKey: nostrPubkey,
            nickname: "jack"
        )
        let pmPacket = PrivateMessagePacket(messageID: "nostr-ss-1", content: "* jack took a screenshot *")
        let encodedPM = try #require(pmPacket.encode())
        let payload = NoisePayload(type: .privateMessage, data: encodedPM)

        coordinator.handlePrivateMessage(
            payload,
            senderPubkey: nostrPubkey,
            convKey: nostrConvKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date(),
            isGeohashDM: false
        )

        let storedNostr = try #require(context.privateChats[nostrConvKey]?.first(where: { $0.id == "nostr-ss-1" }))
        #expect(storedNostr.sender == "system")
        #expect(storedNostr.content == "jack took a screenshot")
        #expect(context.privateMessageNotifications.last?.senderName == "jack")
        #expect(context.privateMessageNotifications.last?.message == "jack took a screenshot")

        // 4. Standard NIP-17 plaintext DM emote formats as system.
        coordinator.handleStandardNIP17Message(
            messageID: "nip17-hug-1",
            content: "* 🫂 jack hugs you *",
            senderPubkey: nostrPubkey,
            convKey: nostrConvKey,
            recipientPubkeyHex: MockChatPrivateConversationContext.dummyIdentity.publicKeyHex,
            messageTimestamp: Date(),
            isSelfCopy: false
        )

        let storedNIP17 = try #require(context.privateChats[nostrConvKey]?.first(where: { $0.id == "nip17-hug-1" }))
        #expect(storedNIP17.sender == "system")
        #expect(storedNIP17.content == "🫂 jack hugs you")
        #expect(context.privateMessageNotifications.last?.senderName == "jack")
        #expect(context.privateMessageNotifications.last?.message == "🫂 jack hugs you")
    }

    @Test @MainActor
    func nostrPrivateVoiceNoteAbsorptionPreventsDuplicateBubbles() async throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let nostrPubkey = String(repeating: "b", count: 64)
        let nostrNoiseKey = Data(repeating: 0x44, count: 32)
        let nostrConvKey = PeerID(hexData: nostrNoiseKey)
        context.favoriteRelationshipsByNoiseKey[nostrNoiseKey] = makeFavoriteRelationship(
            noiseKey: nostrNoiseKey,
            nostrPublicKey: nostrPubkey,
            nickname: "lulu"
        )
        context.shouldAbsorbPrivateVoiceNote = { $0.content.hasPrefix("[voice] ") }

        // 1. Embedded BitChat Nostr DM finalized voice note absorbs cleanly without appending a duplicate.
        let pmPacket = PrivateMessagePacket(
            messageID: "nostr-voice-1",
            content: "[voice] \(UUID().uuidString)_voice_0011223344556677.m4a"
        )
        let payload = NoisePayload(type: .privateMessage, data: try #require(pmPacket.encode()))
        coordinator.handlePrivateMessage(
            payload,
            senderPubkey: nostrPubkey,
            convKey: nostrConvKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date(),
            isGeohashDM: false
        )

        #expect(context.absorbedPrivateVoiceNotes.map(\.id) == ["nostr-voice-1"])
        #expect(context.privateChats[nostrConvKey] == nil)
        #expect(context.privateMessageNotifications.isEmpty)

        // 2. Standard NIP-17 DM finalized voice note also absorbs cleanly without duplicating.
        coordinator.handleStandardNIP17Message(
            messageID: "nip17-voice-2",
            content: "[voice] \(UUID().uuidString)_voice_8899aabbccddeeff.m4a",
            senderPubkey: nostrPubkey,
            convKey: nostrConvKey,
            recipientPubkeyHex: MockChatPrivateConversationContext.dummyIdentity.publicKeyHex,
            messageTimestamp: Date(),
            isSelfCopy: false
        )

        #expect(context.absorbedPrivateVoiceNotes.map(\.id) == ["nostr-voice-1", "nip17-voice-2"])
        #expect(context.privateChats[nostrConvKey] == nil)
        #expect(context.privateMessageNotifications.isEmpty)
    }

    @Test @MainActor
    func encryptedRemoteMediaMarkerFitsAndRoundTripsIn1to1NostrDM() throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let peerNoiseKey = Data(repeating: 0x55, count: 32)
        let peerID = PeerID(hexData: peerNoiseKey)
        context.favoriteRelationshipsByNoiseKey[peerNoiseKey] = makeFavoriteRelationship(
            noiseKey: peerNoiseKey,
            nostrPublicKey: String(repeating: "c", count: 64),
            nickname: "jack",
            isFavorite: true,
            theyFavoritedUs: true
        )

        let imageBytes = Data(repeating: 0xAB, count: 2048)
        let sealed = try EncryptedRemoteMedia.seal(plaintext: imageBytes)
        let descriptor = EncryptedRemoteMediaDescriptor(
            v: EncryptedRemoteMediaDescriptor.currentVersion,
            u: "https://blossom.primal.net/\(sealed.cipherSha256Hex)",
            k: Base64URLCoding.encode(sealed.keyData),
            h: sealed.cipherSha256Hex,
            p: sealed.plainSha256Hex,
            m: "image/jpeg",
            n: "photo.jpg",
            s: imageBytes.count
        )
        let marker = try EncryptedRemoteMedia.encodeMarker(descriptor)
        #expect(marker.utf8.count > PrivateMessagePacket.maxContentUTF8Bytes)
        #expect(!PrivateMessagePacket.contentFitsOnWire(marker))
        #expect(PrivateMessagePacket.contentFitsOnNostrWire(marker))

        // Regular >255-byte text must still fail fast with "message too long"
        // (and never encode as 0x02 over Nostr or BLE) so older clients never silently drop it.
        let longPlainText = String(repeating: "x", count: 300)
        #expect(!PrivateMessagePacket.contentFitsOnNostrWire(longPlainText))
        #expect(
            NostrEmbeddedBitChat.encodePMForNostr(
                content: longPlainText,
                messageID: "long-text-1",
                recipientPeerID: peerID,
                senderPeerID: context.myPeerID
            ) == nil
        )
        #expect(BLENoisePayloadFactory.privateMessage(content: marker, messageID: "ble-marker-1") == nil)

        // 1. Sending the ~470-byte remote media marker to a Nostr-routed peer succeeds
        //    and stays `.sending` while Nostr relays are offline (even if BLE is connected).
        context.nostrRelayConnected = false
        context.connectedPeers.insert(peerID)
        coordinator.sendPrivateMessage(marker, to: peerID)
        let appended = try #require(context.privateChats[peerID]?.last)
        #expect(appended.content == marker)
        #expect(appended.deliveryStatus == .sending)
        #expect(context.routedPrivateMessages.count == 1)
        let routed = try #require(context.routedPrivateMessages.first)
        #expect(routed.content == marker)

        // A BLE-only peer (no Nostr route) still rejects >255-byte markers cleanly.
        let bleOnlyPeerID = PeerID(str: "1122334455667788")
        coordinator.sendPrivateMessage(marker, to: bleOnlyPeerID)
        #expect(context.privateChats[bleOnlyPeerID]?.last?.deliveryStatus == .failed(
            reason: String(localized: "content.delivery.reason.too_long", defaultValue: "message too long")
        ))
        #expect(context.routedPrivateMessages.count == 1)

        // 2. NostrEmbeddedBitChat encodes and decodes the marker cleanly across bitchat1: framing.
        let embedded = try #require(
            NostrEmbeddedBitChat.encodePMForNostr(
                content: routed.content,
                messageID: routed.messageID,
                recipientPeerID: peerID,
                senderPeerID: context.myPeerID
            )
        )
        let packetData = try #require(Base64URLCoding.decode(String(embedded.dropFirst("bitchat1:".count))))
        let decodedPacket = try #require(BitchatPacket.from(packetData))
        let noisePayload = try #require(NoisePayload.decode(decodedPacket.payload))
        #expect(noisePayload.type == NoisePayloadType.privateMessage)
        let pm = try #require(PrivateMessagePacket.decode(from: noisePayload.data))
        #expect(pm.messageID == routed.messageID)
        #expect(EncryptedRemoteMedia.parseMarker(from: pm.content) == descriptor)
    }

    @Test @MainActor
    func pushDecryptedBitChatMessageRelayReplayDeduplicatesBubbleAndEmitsDeliveryAndReadAcks() throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let senderHex = String(repeating: "d", count: 64)
        let convKey = PeerID(nostr_: senderHex)
        let timestamp = Date()

        context.isAppActive = true
        context.selectedPrivateChatPeer = convKey
        context.sendReadReceiptsEnabled = true

        // 1. Push handoff inserts the message immediately before relays connect.
        let inserted = coordinator.ingestPushDecryptedBitChatMessage(
            messageID: "push-bitchat-1",
            content: "You smell",
            senderPubkey: senderHex,
            convKey: convKey,
            messageTimestamp: timestamp
        )
        #expect(inserted.didInsert)
        #expect(inserted.conversationPeerID == convKey)
        #expect(context.privateChats[convKey]?.map(\.id) == ["push-bitchat-1"])
        #expect(context.pendingPushHandoffAckIDs == ["push-bitchat-1"])
        #expect(context.geoDeliveryAcks.isEmpty)
        #expect(context.geoReadReceipts.isEmpty)

        // 2. When relays reconnect and replay the same PrivateMessagePacket, it
        //    must NOT duplicate the bubble, and MUST emit both DELIVERED and READ.
        let pm = PrivateMessagePacket(messageID: "push-bitchat-1", content: "You smell")
        let payload = NoisePayload(type: .privateMessage, data: try #require(pm.encode()))
        coordinator.handlePrivateMessage(
            payload,
            senderPubkey: senderHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: timestamp,
            isGeohashDM: false
        )
        #expect(context.privateChats[convKey]?.map(\.id) == ["push-bitchat-1"])
        #expect(context.pendingPushHandoffAckIDs.isEmpty)
        #expect(context.geoDeliveryAcks.map(\.messageID) == ["push-bitchat-1"])
        #expect(context.geoReadReceipts.map(\.messageID) == ["push-bitchat-1"])

        // 3. When read receipts are disabled, replay still sends DELIVERED and
        //    withholds READ without transmitting a read receipt.
        context.sendReadReceiptsEnabled = false
        let inserted2 = coordinator.ingestPushDecryptedBitChatMessage(
            messageID: "push-bitchat-2",
            content: "No read receipt",
            senderPubkey: senderHex,
            convKey: convKey,
            messageTimestamp: timestamp.addingTimeInterval(5)
        )
        #expect(inserted2.didInsert)

        let pm2 = PrivateMessagePacket(messageID: "push-bitchat-2", content: "No read receipt")
        let payload2 = NoisePayload(type: .privateMessage, data: try #require(pm2.encode()))
        coordinator.handlePrivateMessage(
            payload2,
            senderPubkey: senderHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: timestamp.addingTimeInterval(5),
            isGeohashDM: false
        )
        #expect(context.privateChats[convKey]?.map(\.id) == ["push-bitchat-1", "push-bitchat-2"])
        #expect(context.geoDeliveryAcks.map(\.messageID) == ["push-bitchat-1", "push-bitchat-2"])
        #expect(context.geoReadReceipts.map(\.messageID) == ["push-bitchat-1"])
        #expect(context.hasHandledRead("push-bitchat-2", in: convKey))
    }

    @Test @MainActor
    func nostrPrivateMessageCannotCarryAReceivedMediaID() throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let senderHex = String(repeating: "d", count: 64)
        let convKey = PeerID(nostr_: senderHex)
        // Each device derives this ID itself from a file it received.
        let receivedMediaID = "media-\(String(repeating: "b", count: 32))"

        // Handed over by the notification extension.
        let handoff = coordinator.ingestPushDecryptedBitChatMessage(
            messageID: receivedMediaID,
            content: "hi there",
            senderPubkey: senderHex,
            convKey: convKey,
            messageTimestamp: Date()
        )
        #expect(!handoff.didInsert)

        // Replayed by a relay.
        let textWithMediaID = PrivateMessagePacket(messageID: receivedMediaID, content: "hi there")
        coordinator.handlePrivateMessage(
            NoisePayload(type: .privateMessage, data: try #require(textWithMediaID.encode())),
            senderPubkey: senderHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date(),
            isGeohashDM: false
        )
        #expect((context.privateChats[convKey] ?? []).isEmpty)
        #expect(context.pendingPushHandoffAckIDs.isEmpty)
        #expect(context.geoDeliveryAcks.isEmpty)

        // The same sender's ordinary message still arrives.
        let ordinaryID = UUID().uuidString
        let ordinary = coordinator.ingestPushDecryptedBitChatMessage(
            messageID: ordinaryID,
            content: "hi there",
            senderPubkey: senderHex,
            convKey: convKey,
            messageTimestamp: Date()
        )
        #expect(ordinary.didInsert)
        #expect(context.privateChats[convKey]?.map(\.id) == [ordinaryID])
    }

    @Test @MainActor
    func nostrPrivateMessage_skipsRedundantDeliveryAcksForHistoryReplaysDeletedAndFavoriteControls() throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let senderHex = String(repeating: "c", count: 64)
        let convKey = PeerID(nostr_: senderHex)
        let now = Date()

        // 1. Message already present from restored encrypted history (not push handoff):
        //    relay replay must NOT re-emit a DELIVERED ACK storm.
        context.privateChats[convKey] = [
            makeIncomingMessage(id: "hist-1", sender: "alice", content: "old msg", timestamp: now.addingTimeInterval(-600), senderPeerID: convKey)
        ]
        coordinator.handlePrivateMessage(
            try privateMessagePayload(id: "hist-1", content: "old msg"),
            senderPubkey: senderHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: now.addingTimeInterval(-600),
            isGeohashDM: false
        )
        #expect(context.geoDeliveryAcks.isEmpty)
        // A second distinct gift-wrap replay of the same restored-history / BLE-delivered message
        // must ALSO emit zero DELIVERED ACKs since activation never deferred an ACK for it.
        coordinator.handlePrivateMessage(
            try privateMessagePayload(id: "hist-1", content: "old msg"),
            senderPubkey: senderHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: now.addingTimeInterval(-600),
            isGeohashDM: false
        )
        #expect(context.geoDeliveryAcks.isEmpty)

        // 2. Deleted message: relay replay must NOT emit a DELIVERED ACK.
        context.deletedMessageIDs.insert("deleted-1")
        coordinator.handlePrivateMessage(
            try privateMessagePayload(id: "deleted-1", content: "deleted msg"),
            senderPubkey: senderHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: now,
            isGeohashDM: false
        )
        #expect(context.geoDeliveryAcks.isEmpty)

        // 3. [FAVORITED] / [UNFAVORITED] control packets must NOT emit DELIVERED ACKs.
        coordinator.handlePrivateMessage(
            try privateMessagePayload(id: "fav-ctrl-1", content: "[FAVORITED]"),
            senderPubkey: senderHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: now,
            isGeohashDM: false
        )
        #expect(context.geoDeliveryAcks.isEmpty)

        // 4. Genuine brand-new DM still emits a single DELIVERED ACK.
        coordinator.handlePrivateMessage(
            try privateMessagePayload(id: "fresh-1", content: "brand new"),
            senderPubkey: senderHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: now,
            isGeohashDM: false
        )
        #expect(context.geoDeliveryAcks.map(\.messageID) == ["fresh-1"])
    }

    @Test @MainActor
    func inboundNostrDM_whenNostrOutboundDisallowed_withholdsDeliveryAndReadAcksWithoutBurningReadReceipt() throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let senderHex = String(repeating: "c", count: 64)
        let convKey = PeerID(nostr_: senderHex)

        context.nostrOutboundAllowed = false
        context.isAppActive = true
        context.sendReadReceiptsEnabled = true
        context.selectedPrivateChatPeer = convKey
        context.recordPendingPushHandoffAck("handoff-pre-1")
        _ = context.appendPrivateMessage(
            BitchatMessage(
                id: "handoff-pre-1",
                sender: "Alice",
                content: "from push handoff",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: convKey
            ),
            to: convKey
        )

        // Replay of push-handoff message while Nostr outbound is disallowed must keep pending handoff ACK and not burn READ.
        coordinator.handlePrivateMessage(
            try privateMessagePayload(id: "handoff-pre-1", content: "from push handoff"),
            senderPubkey: senderHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date(),
            isGeohashDM: false
        )
        #expect(context.geoDeliveryAcks.isEmpty)
        #expect(context.geoReadReceipts.isEmpty)
        #expect(context.pendingPushHandoffAckIDs.contains("handoff-pre-1"))
        #expect(!context.hasHandledRead("handoff-pre-1", in: convKey))

        // Brand-new inbound GeoDM while Nostr outbound is disallowed appends locally without emitting wire ACKs or burning READ.
        coordinator.handlePrivateMessage(
            try privateMessagePayload(id: "gated-in-1", content: "hello"),
            senderPubkey: senderHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date(),
            isGeohashDM: true
        )
        #expect(context.privateMessages(for: convKey).map(\.id).contains("gated-in-1"))
        #expect(context.geoDeliveryAcks.isEmpty)
        #expect(context.geoReadReceipts.isEmpty)
        #expect(!context.hasHandledRead("gated-in-1", in: convKey))
        #expect(!context.sentGeoDeliveryAcks.contains(
            NostrInboundDMKey(messageID: "gated-in-1", recipientPubkeyHex: MockChatPrivateConversationContext.dummyIdentity.publicKeyHex)
        ))

        // Reopening Nostr outbound while Tor/DM relays are still reconnecting must keep both
        // deferred ACK records and persisted push-handoff markers intact until a relay is live.
        context.nostrOutboundAllowed = true
        context.nostrRelayConnected = false
        coordinator.flushPendingGeohashDMs()
        #expect(context.geoDeliveryAcks.isEmpty)
        #expect(context.pendingPushHandoffAckIDs.contains("handoff-pre-1"))

        // Once a live relay connects, recovery flush emits both deferred DELIVERED ACKs
        // and consumes the preserved push-handoff ACK marker.
        context.nostrRelayConnected = true
        coordinator.flushPendingGeohashDMs()
        #expect(Set(context.geoDeliveryAcks.map(\.messageID)) == ["handoff-pre-1", "gated-in-1"])
        #expect(!context.pendingPushHandoffAckIDs.contains("handoff-pre-1"))

        // Deduplicated sender retry after a gated receive also emits its withheld DELIVERED ACK once without duplicating the row.
        context.nostrOutboundAllowed = false
        coordinator.handlePrivateMessage(
            try privateMessagePayload(id: "gated-retry-1", content: "needs retry ack"),
            senderPubkey: senderHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date(),
            isGeohashDM: true
        )
        #expect(!context.geoDeliveryAcks.map(\.messageID).contains("gated-retry-1"))
        context.nostrOutboundAllowed = true
        coordinator.handlePrivateMessage(
            try privateMessagePayload(id: "gated-retry-1", content: "needs retry ack"),
            senderPubkey: senderHex,
            convKey: convKey,
            id: MockChatPrivateConversationContext.dummyIdentity,
            messageTimestamp: Date(),
            isGeohashDM: true
        )
        #expect(context.geoDeliveryAcks.filter { $0.messageID == "gated-retry-1" }.count == 1)
        #expect(context.privateMessages(for: convKey).filter { $0.id == "gated-retry-1" }.count == 1)
    }

    @Test @MainActor
    func flushPendingGeohashDMs_dropsBlockedRecipientsBeforeSendAndSurvivesLaterUnblock() throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let bobHex = String(repeating: "a", count: 64).uppercased()
        let carolHex = String(repeating: "b", count: 64)
        let bobPeer = PeerID(nostr_: bobHex)
        let carolPeer = PeerID(nostr_: carolHex)

        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pru"))
        context.geohashesByGeoDM[bobPeer] = "u4pru"
        context.geohashesByGeoDM[carolPeer] = "u4pru"
        context.nostrKeyMapping[bobPeer] = bobHex
        context.nostrKeyMapping[carolPeer] = carolHex
        context.nostrRelayConnected = false

        coordinator.sendGeohashDM("secret for bob", to: bobPeer)
        coordinator.sendGeohashDM("hello carol", to: carolPeer)
        let bobMessageID = try #require(context.privateChats[bobPeer]?.last?.id)
        let carolMessageID = try #require(context.privateChats[carolPeer]?.last?.id)

        // Block Bob while offline and flush before relay reconnects.
        context.blockedNostrPubkeys.insert(bobHex.lowercased())
        coordinator.flushPendingGeohashDMs()

        #expect(context.geoPrivateMessages.isEmpty)
        #expect(context.privateChats[bobPeer]?.first(where: { $0.id == bobMessageID })?.deliveryStatus == .failed(
            reason: String(localized: "content.delivery.reason.blocked", comment: "Failure reason when the user is blocked")
        ))
        #expect(context.privateChats[carolPeer]?.first(where: { $0.id == carolMessageID })?.deliveryStatus == .sending)

        // Unblock Bob before relays reconnect -> previously pruned GeoDM must never resurrect.
        context.blockedNostrPubkeys.remove(bobHex.lowercased())
        context.nostrRelayConnected = true
        coordinator.flushPendingGeohashDMs()

        #expect(context.geoPrivateMessages.map(\.content) == ["hello carol"])
        #expect(context.privateChats[carolPeer]?.first(where: { $0.id == carolMessageID })?.deliveryStatus == .sent)
        #expect(context.privateChats[bobPeer]?.first(where: { $0.id == bobMessageID })?.deliveryStatus == .failed(
            reason: String(localized: "content.delivery.reason.blocked", comment: "Failure reason when the user is blocked")
        ))
    }

    @Test @MainActor
    func discardPendingGeohashDMs_clearsThreadAndMessageEntriesWithoutSendingOnReconnect() throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let bobHex = String(repeating: "c", count: 64)
        let carolHex = String(repeating: "d", count: 64)
        let bobPeer = PeerID(nostr_: bobHex)
        let carolPeer = PeerID(nostr_: carolHex)

        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pru"))
        context.geohashesByGeoDM[bobPeer] = "u4pru"
        context.geohashesByGeoDM[carolPeer] = "u4pru"
        context.nostrKeyMapping[bobPeer] = bobHex
        context.nostrKeyMapping[carolPeer] = carolHex
        context.nostrRelayConnected = false

        coordinator.sendGeohashDM("bob thread msg", to: bobPeer)
        coordinator.sendPrivateEmote("* me waves *", localEcho: "me waves", to: bobPeer)
        coordinator.sendGeohashDM("carol msg 1", to: carolPeer)
        coordinator.sendGeohashDM("carol msg 2", to: carolPeer)
        let carolFirstID = try #require(context.privateChats[carolPeer]?.first?.id)

        coordinator.discardPendingGeohashDMs(for: bobPeer)
        coordinator.discardPendingGeohashDM(messageID: carolFirstID)

        context.nostrRelayConnected = true
        coordinator.flushPendingGeohashDMs()

        #expect(context.geoPrivateMessages.map(\.content) == ["carol msg 2"])
    }

    @Test @MainActor
    func inFlightGeoDMCompletion_ignoresStaleCallbacksAfterDiscardAndFailsImmediatelyOnBlock() throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let bobHex = String(repeating: "e", count: 64)
        let carolHex = String(repeating: "f", count: 64)
        let bobPeer = PeerID(nostr_: bobHex)
        let carolPeer = PeerID(nostr_: carolHex)

        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pru"))
        context.geohashesByGeoDM[bobPeer] = "u4pru"
        context.geohashesByGeoDM[carolPeer] = "u4pru"
        context.nostrKeyMapping[bobPeer] = bobHex
        context.nostrKeyMapping[carolPeer] = carolHex
        context.nostrRelayConnected = true
        context.deferGeoDMConfirmation = true

        coordinator.sendGeohashDM("in flight discard", to: bobPeer)
        coordinator.sendGeohashDM("in flight block", to: carolPeer)
        let bobMessageID = try #require(context.privateChats[bobPeer]?.last?.id)
        let carolMessageID = try #require(context.privateChats[carolPeer]?.last?.id)
        #expect(context.pendingGeoDMConfirmations.count == 2)

        // 1. Thread cleared/discarded while publish is in flight: late OK must not mark `.sent`.
        coordinator.discardPendingGeohashDMs(for: bobPeer)
        context.pendingGeoDMConfirmations[0](true)
        #expect(context.privateChats[bobPeer]?.first(where: { $0.id == bobMessageID })?.deliveryStatus == .sending)

        // 2. Recipient blocked while publish is in flight and relay rejects (`accepted == false`):
        // fails immediately with blocked reason instead of scheduling retries.
        context.blockedNostrPubkeys.insert(carolHex)
        context.pendingGeoDMConfirmations[1](false)
        #expect(context.privateChats[carolPeer]?.first(where: { $0.id == carolMessageID })?.deliveryStatus == .failed(
            reason: String(localized: "content.delivery.reason.blocked", comment: "Failure reason when the user is blocked")
        ))

        context.blockedNostrPubkeys.remove(carolHex)
        coordinator.flushPendingGeohashDMs()
        #expect(context.geoPrivateMessages.count == 2)
    }

    @Test("sendDeliveryAckIfNeeded and sendReadReceiptIfNeeded defer while DM relays are disconnected and retry failed DELIVERED ACKs")
    @MainActor
    func deliveryAckAndReadReceiptRespectRelayConnectivityAndRetryFailure() throws {
        let context = MockChatPrivateConversationContext()
        let coordinator = ChatPrivateConversationCoordinator(context: context)
        let myIdentity = try NostrIdentity.generate()
        let senderHex = String(repeating: "a", count: 64)
        let peerID = PeerID(nostr_: senderHex, geohash: "u4pru")
        context.myNostrIdentityOverride = myIdentity
        context.nostrRelayConnected = false

        // 1. Disconnected DM relays: DELIVERED defers, READ stays unmarked.
        coordinator.sendDeliveryAckIfNeeded(
            to: "ack-offline-1",
            senderPubKey: senderHex,
            from: myIdentity,
            in: peerID,
            isGeohashDM: true
        )
        coordinator.sendReadReceiptIfNeeded(
            to: "ack-offline-1",
            senderPubKey: senderHex,
            from: myIdentity,
            in: peerID
        )
        #expect(context.geoDeliveryAcks.isEmpty)
        #expect(context.geoReadReceipts.isEmpty)
        #expect(!context.hasSentGeoDeliveryAck("ack-offline-1", fromIdentity: myIdentity.publicKeyHex))
        #expect(!context.hasHandledRead("ack-offline-1", in: peerID))

        // 2. Relays reconnect: deferred DELIVERED flushes, READ now marks & sends.
        context.nostrRelayConnected = true
        coordinator.flushPendingGeohashDMs()
        coordinator.sendReadReceiptIfNeeded(
            to: "ack-offline-1",
            senderPubKey: senderHex,
            from: myIdentity,
            in: peerID
        )
        #expect(context.geoDeliveryAcks.map(\.messageID) == ["ack-offline-1"])
        #expect(context.geoReadReceipts.map(\.messageID) == ["ack-offline-1"])
        #expect(context.hasSentGeoDeliveryAck("ack-offline-1", fromIdentity: myIdentity.publicKeyHex))
        #expect(context.hasHandledRead("ack-offline-1", in: peerID))

        // 3. Confirmed DELIVERED ACK failure unmarks and re-queues for reconnect retry.
        context.nostrRelayConnected = false
        coordinator.handleDeliveryAckSendFailed(
            messageID: "ack-offline-1",
            senderPubKey: senderHex,
            from: myIdentity
        )
        #expect(!context.hasSentGeoDeliveryAck("ack-offline-1", fromIdentity: myIdentity.publicKeyHex))

        context.nostrRelayConnected = true
        coordinator.flushPendingGeohashDMs()
        #expect(context.geoDeliveryAcks.map(\.messageID) == ["ack-offline-1", "ack-offline-1"])
        #expect(context.hasSentGeoDeliveryAck("ack-offline-1", fromIdentity: myIdentity.publicKeyHex))
    }
}
