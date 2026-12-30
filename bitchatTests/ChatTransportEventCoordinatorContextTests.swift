//
// ChatTransportEventCoordinatorContextTests.swift
// bitchatTests
//
// Exercises `ChatTransportEventCoordinator` against a mock
// `ChatTransportEventContext` — proving the coordinator works without a
// `ChatViewModel`, following the `ChatDeliveryCoordinatorContextTests` /
// `ChatPrivateConversationCoordinatorContextTests` exemplars.
//
// Scope note: the coordinator hops every event onto the main actor via an
// internal `Task`; tests drain those tasks with `Task.yield()`. All flows are
// mockable — no singletons are involved at this layer.
//

import Testing
import Foundation
import BitFoundation
@testable import bitchat

// MARK: - Mock Context

/// Lightweight stand-in for `ChatTransportEventContext` proving that
/// `ChatTransportEventCoordinator` is testable without a `ChatViewModel`.
@MainActor
private final class MockChatTransportEventContext: ChatTransportEventContext {
    // Connection & chat state
    var nickname = "me"
    var myPeerID = PeerID(str: "0011223344556677")
    var privateChats: [PeerID: [BitchatMessage]] = [:]

    func privateMessages(for peerID: PeerID) -> [BitchatMessage] {
        privateChats[peerID] ?? []
    }
    var unreadPrivateMessages: Set<PeerID> = []
    var selectedPrivateChatPeer: PeerID?
    private(set) var unmarkedReadReceiptBatches: [[String]] = []

    // Conversation store intents (mirror `ConversationStore` semantics)
    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool {
        var chat = privateChats[peerID] ?? []
        guard !chat.contains(where: { $0.id == message.id }) else { return false }
        let index = chat.firstIndex(where: { $0.timestamp > message.timestamp }) ?? chat.count
        chat.insert(message, at: index)
        privateChats[peerID] = chat
        return true
    }

    func migratePrivateChat(from source: PeerID, to destination: PeerID) {
        for message in privateChats.removeValue(forKey: source) ?? [] {
            appendPrivateMessage(message, to: destination)
        }
        if unreadPrivateMessages.remove(source) != nil {
            unreadPrivateMessages.insert(destination)
        }
        if selectedPrivateChatPeer == source {
            selectedPrivateChatPeer = destination
        }
    }

    func upsertPrivateMessage(_ message: BitchatMessage, in peerID: PeerID) {
        if let index = privateChats[peerID]?.firstIndex(where: { $0.id == message.id }) {
            privateChats[peerID]?[index] = message
        } else {
            appendPrivateMessage(message, to: peerID)
        }
    }

    func unmarkReadReceiptsSent(_ ids: [String]) {
        unmarkedReadReceiptBatches.append(ids)
    }


    // Inbound message handling
    var blockedMessageIDs: Set<String> = []
    private(set) var handledPrivateMessages: [BitchatMessage] = []
    private(set) var handledPublicMessages: [BitchatMessage] = []
    /// The radio-copy tag handed over with each of `handledPublicMessages`.
    private(set) var handledRadioCopyTags: [String?] = []
    private(set) var mentionCheckedMessageIDs: [String] = []
    private(set) var hapticMessageIDs: [String] = []

    func isMessageBlocked(_ message: BitchatMessage) -> Bool {
        blockedMessageIDs.contains(message.id)
    }

    func handlePrivateMessage(_ message: BitchatMessage) {
        handledPrivateMessages.append(message)
    }

    var rejectPublicMessages = false

    @discardableResult
    func handlePublicMessage(_ message: BitchatMessage, radioCopyTag: String?) -> Bool {
        handledPublicMessages.append(message)
        handledRadioCopyTags.append(radioCopyTag)
        return !rejectPublicMessages
    }

    func checkForMentions(_ message: BitchatMessage) {
        mentionCheckedMessageIDs.append(message.id)
    }

    func sendHapticFeedback(for message: BitchatMessage) {
        hapticMessageIDs.append(message.id)
    }

    func parseMentions(from content: String) -> [String] {
        content.contains("@me") ? ["me"] : []
    }

    // Peer identity & sessions
    var blockedPeers: Set<PeerID> = []
    var peersByID: [PeerID: BitchatPeer] = [:]
    var noiseSessionKeysByPeerID: [PeerID: Data] = [:]
    private(set) var stablePeerIDCache: [PeerID: PeerID] = [:]

    func isPeerBlocked(_ peerID: PeerID) -> Bool { blockedPeers.contains(peerID) }
    func unifiedPeer(for peerID: PeerID) -> BitchatPeer? { peersByID[peerID] }
    func resolveNickname(for peerID: PeerID) -> String { "anon\(peerID.id.prefix(4))" }
    func noiseSessionPublicKeyData(for peerID: PeerID) -> Data? { noiseSessionKeysByPeerID[peerID] }
    func cacheStablePeerID(_ stablePeerID: PeerID, for shortPeerID: PeerID) {
        stablePeerIDCache[shortPeerID] = stablePeerID
    }
    func cachedStablePeerID(for shortPeerID: PeerID) -> PeerID? { stablePeerIDCache[shortPeerID] }

    // Routing & acknowledgements
    private(set) var flushedOutboxPeerIDs: [PeerID] = []
    private(set) var failedOverOutboxAliases: [[PeerID]] = []
    private(set) var readReceiptRetryAliases: [[PeerID]] = []
    private(set) var courierRetryPeerIDs: [PeerID] = []
    private(set) var meshDeliveryAcks: [(messageID: String, peerID: PeerID)] = []

    func flushRouterOutbox(for peerID: PeerID) { flushedOutboxPeerIDs.append(peerID) }
    func failOverRouterOutboxAfterMeshDisconnect(for peerIDAliases: [PeerID]) {
        failedOverOutboxAliases.append(peerIDAliases)
    }
    func retryPendingReadReceiptsIfViewing(peerIDAliases: [PeerID]) {
        readReceiptRetryAliases.append(peerIDAliases)
    }
    func retryCourierDeposits(via peerID: PeerID) { courierRetryPeerIDs.append(peerID) }
    func sendMeshDeliveryAck(for messageID: String, to peerID: PeerID) {
        meshDeliveryAcks.append((messageID, peerID))
    }

    // Delivery status
    var applyMessageDeliveryStatusResult = true
    var deliveryStatusesByMessageID: [String: DeliveryStatus] = [:]
    private(set) var appliedDeliveryStatuses: [
        (messageID: String, status: DeliveryStatus, peerIDAliases: Set<PeerID>)
    ] = []

    @discardableResult
    func applyAcknowledgedMessageDeliveryStatus(
        _ messageID: String,
        status: DeliveryStatus,
        from peerIDAliases: Set<PeerID>
    ) -> Bool {
        appliedDeliveryStatuses.append((messageID, status, peerIDAliases))
        return applyMessageDeliveryStatusResult
    }

    func deliveryStatus(for messageID: String) -> DeliveryStatus? {
        deliveryStatusesByMessageID[messageID]
    }

    // Verification payloads
    private(set) var verifyChallengePayloads: [(peerID: PeerID, payload: Data)] = []
    private(set) var verifyResponsePayloads: [(peerID: PeerID, payload: Data)] = []

    func handleVerifyChallengePayload(from peerID: PeerID, payload: Data) {
        verifyChallengePayloads.append((peerID, payload))
    }

    func handleVerifyResponsePayload(from peerID: PeerID, payload: Data) {
        verifyResponsePayloads.append((peerID, payload))
    }

    // Group payloads
    private(set) var groupInvitePayloads: [(peerID: PeerID, payload: Data)] = []
    private(set) var groupKeyUpdatePayloads: [(peerID: PeerID, payload: Data)] = []

    func handleGroupInvitePayload(from peerID: PeerID, payload: Data) {
        groupInvitePayloads.append((peerID, payload))
    }

    func handleGroupKeyUpdatePayload(from peerID: PeerID, payload: Data) {
        groupKeyUpdatePayloads.append((peerID, payload))
    }

    private(set) var vouchPayloads: [(peerID: PeerID, payload: Data)] = []

    func handleVouchPayload(from peerID: PeerID, payload: Data) {
        vouchPayloads.append((peerID, payload))
    }

    // Live voice payloads
    private(set) var voiceFramePayloads: [(peerID: PeerID, payload: Data, timestamp: Date)] = []

    func handleVoiceFramePayload(from peerID: PeerID, payload: Data, timestamp: Date) {
        voiceFramePayloads.append((peerID, payload, timestamp))
    }

    // Nostr route exchange payloads
    private(set) var nostrRouteExchangePayloads: [(peerID: PeerID, payload: Data)] = []
    private(set) var clearedNostrRouteExchangeNoiseKeys: [Data] = []

    func handleNostrRouteExchangePayload(from peerID: PeerID, payload: Data) {
        nostrRouteExchangePayloads.append((peerID, payload))
    }

    func clearNostrRouteExchangeSent(for peerNoiseKey: Data) {
        clearedNostrRouteExchangeNoiseKeys.append(peerNoiseKey)
    }
}

// MARK: - Helpers

private func makeMessage(
    id: String,
    sender: String = "alice",
    content: String = "hello",
    timestamp: Date = Date(),
    isPrivate: Bool = false,
    senderPeerID: PeerID? = nil
) -> BitchatMessage {
    BitchatMessage(
        id: id,
        sender: sender,
        content: content,
        timestamp: timestamp,
        isRelay: false,
        isPrivate: isPrivate,
        recipientNickname: isPrivate ? "me" : nil,
        senderPeerID: senderPeerID
    )
}

// MARK: - Coordinator Tests Against Mock Context

/// Exercises `ChatTransportEventCoordinator` against
/// `MockChatTransportEventContext` with no `ChatViewModel`.
struct ChatTransportEventCoordinatorContextTests {

    @Test @MainActor
    func didReceiveMessage_routesPrivateAndPublic_skipsBlockedAndEmpty() {
        let context = MockChatTransportEventContext()
        let coordinator = ChatTransportEventCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")

        // Blocked messages are dropped before any handling.
        context.blockedMessageIDs = ["blocked", "blocked-private"]
        coordinator.didReceiveMessageSynchronously(makeMessage(id: "blocked"))
        coordinator.didReceiveMessageSynchronously(makeMessage(
            id: "blocked-private",
            isPrivate: true,
            senderPeerID: peerID
        ))
        // Empty public content is dropped too.
        coordinator.didReceiveMessageSynchronously(makeMessage(id: "empty", content: "   "))
        #expect(context.handledPublicMessages.isEmpty)
        #expect(context.handledPrivateMessages.isEmpty)
        #expect(context.mentionCheckedMessageIDs.isEmpty)
        #expect(context.meshDeliveryAcks.isEmpty)

        // Private goes to the private handler, public to the public handler;
        // both get mention checks and haptics. Stable-media ACK authorization
        // belongs to BLEFileTransferHandler after its durable commit and this
        // synchronous acceptance result, not to the generic UI coordinator.
        let stableMediaID = "media-\(String(repeating: "a", count: 32))"
        coordinator.didReceiveMessageSynchronously(makeMessage(
            id: stableMediaID,
            isPrivate: true,
            senderPeerID: peerID
        ))
        coordinator.didReceiveMessageSynchronously(makeMessage(
            id: "legacy-media",
            isPrivate: true,
            senderPeerID: peerID
        ))
        coordinator.didReceiveMessageSynchronously(makeMessage(id: "pm-missing-sender", isPrivate: true))
        coordinator.didReceiveMessageSynchronously(makeMessage(id: "pub"))
        #expect(context.handledPrivateMessages.map(\.id) == [
            stableMediaID,
            "legacy-media",
            "pm-missing-sender"
        ])
        #expect(context.handledPublicMessages.map(\.id) == ["pub"])
        // A message that arrives whole comes without a radio-copy tag.
        #expect(context.handledRadioCopyTags == [nil])
        #expect(context.mentionCheckedMessageIDs == ["pub"])
        #expect(context.hapticMessageIDs == [
            stableMediaID,
            "legacy-media",
            "pm-missing-sender",
            "pub"
        ])
        #expect(context.meshDeliveryAcks.isEmpty)
    }

    @Test @MainActor
    func synchronousMessageDeliveryReportsAcceptanceForAckGating() {
        let context = MockChatTransportEventContext()
        let coordinator = ChatTransportEventCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        let blocked = makeMessage(
            id: "blocked-private-media",
            isPrivate: true,
            senderPeerID: peerID
        )
        context.blockedMessageIDs = [blocked.id]

        #expect(coordinator.didReceiveMessageSynchronously(blocked) == false)
        #expect(context.handledPrivateMessages.isEmpty)

        let accepted = makeMessage(
            id: "accepted-private-media",
            isPrivate: true,
            senderPeerID: peerID
        )
        #expect(coordinator.didReceiveMessageSynchronously(accepted) == true)
        #expect(context.handledPrivateMessages.map(\.id) == [accepted.id])
    }

    @Test @MainActor
    func didReceivePublicMessage_trimsContentAndParsesMentions() {
        let context = MockChatTransportEventContext()
        let coordinator = ChatTransportEventCoordinator(context: context)
        let peerID = PeerID(str: "aabbccdd00112233")

        coordinator.didReceivePublicMessageSynchronously(
            from: peerID,
            nickname: "alice",
            content: "  hi @me  ",
            timestamp: Date(),
            messageID: "m1",
            radioCopyTag: "5a619f7ce4b4f3ac3fd57046f0ff44a9"
        )

        #expect(context.handledPublicMessages.count == 1)
        let message = context.handledPublicMessages[0]
        #expect(message.content == "hi @me")
        #expect(message.mentions == ["me"])
        #expect(message.senderPeerID == peerID)
        #expect(context.hapticMessageIDs == ["m1"])
        // The tag of the radio packet is handed on next to the message it
        // came with, for the bridge.
        #expect(context.handledRadioCopyTags == ["5a619f7ce4b4f3ac3fd57046f0ff44a9"])

        // Rejected public messages (blocked/duplicate/rate-limited) must not
        // trigger mention notifications or haptics.
        context.rejectPublicMessages = true
        coordinator.didReceivePublicMessageSynchronously(
            from: peerID,
            nickname: "alice",
            content: "spam @me",
            timestamp: Date(),
            messageID: "m2",
            radioCopyTag: nil
        )
        #expect(context.mentionCheckedMessageIDs == ["m1"])
        #expect(context.hapticMessageIDs == ["m1"])
    }

    @Test @MainActor
    func didConnectAndDisconnect_manageSessionsStableIDsAndReadReceipts() {
        let context = MockChatTransportEventContext()
        let coordinator = ChatTransportEventCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        let noiseKey = Data(repeating: 0xAB, count: 32)
        context.peersByID[peerID] = BitchatPeer(peerID: peerID, noisePublicKey: noiseKey, nickname: "alice")

        let stablePeerID = PeerID(hexData: noiseKey)

        coordinator.didConnectToPeerSynchronously(peerID)
        #expect(context.stablePeerIDCache[peerID] == stablePeerID)
        #expect(context.flushedOutboxPeerIDs == [peerID])
        #expect(context.readReceiptRetryAliases == [[peerID, stablePeerID]])

        // Their messages' read receipts are un-marked on disconnect so READ
        // acks can be re-sent after reconnect; our own messages are not.
        context.privateChats[peerID] = [
            makeMessage(id: "theirs-1", isPrivate: true, senderPeerID: peerID),
            makeMessage(id: "mine-1", sender: "me", isPrivate: true, senderPeerID: context.myPeerID),
            makeMessage(id: "theirs-2", isPrivate: true, senderPeerID: peerID)
        ]
        coordinator.didDisconnectFromPeerSynchronously(peerID)
        #expect(context.unmarkedReadReceiptBatches == [["theirs-1", "theirs-2"]])
        #expect(context.failedOverOutboxAliases == [[peerID, stablePeerID]])
    }

    @Test @MainActor
    func synchronousConnectAndDisconnect_applyBeforeReturning() {
        let context = MockChatTransportEventContext()
        let coordinator = ChatTransportEventCoordinator(context: context)
        let peerID = PeerID(str: "2233445566778899")
        let incoming = makeMessage(
            id: "incoming-receipt",
            isPrivate: true,
            senderPeerID: peerID
        )
        context.privateChats[peerID] = [incoming]

        coordinator.didConnectToPeerSynchronously(peerID)

        #expect(context.flushedOutboxPeerIDs == [peerID])
        #expect(context.courierRetryPeerIDs == [peerID])
        // An unknown peer has no stable ID, so its short ID is the only alias.
        #expect(context.readReceiptRetryAliases == [[peerID]])

        coordinator.didDisconnectFromPeerSynchronously(peerID)

        #expect(context.unmarkedReadReceiptBatches == [[incoming.id]])
        #expect(context.failedOverOutboxAliases == [[peerID]])
    }

    @Test @MainActor
    func didDisconnect_whileViewingChat_migratesConversationToStablePeerID() {
        let context = MockChatTransportEventContext()
        let coordinator = ChatTransportEventCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        let noiseKey = Data(repeating: 0xCD, count: 32)
        let stablePeerID = PeerID(hexData: noiseKey)

        // No cached stable ID: it must be derived from the Noise session key.
        context.noiseSessionKeysByPeerID[peerID] = noiseKey
        context.selectedPrivateChatPeer = peerID
        context.unreadPrivateMessages = [peerID]
        context.privateChats[peerID] = [
            makeMessage(id: "m1", isPrivate: true, senderPeerID: peerID),
            makeMessage(id: "mine", sender: "me", isPrivate: true, senderPeerID: context.myPeerID)
        ]

        coordinator.didDisconnectFromPeerSynchronously(peerID)

        #expect(context.privateChats[peerID] == nil)
        #expect(context.privateChats[stablePeerID]?.map(\.id) == ["m1", "mine"])
        // Recent incoming receipt IDs must be captured BEFORE migration deletes the short-ID chat.
        #expect(context.unmarkedReadReceiptBatches == [["m1"]])
        #expect(context.readReceiptRetryAliases == [[peerID, stablePeerID]])
        // Sender IDs migrate to the stable peer ID, except our own.
        #expect(context.privateChats[stablePeerID]?.first?.senderPeerID == stablePeerID)
        #expect(context.privateChats[stablePeerID]?.last?.senderPeerID == context.myPeerID)
        #expect(context.selectedPrivateChatPeer == stablePeerID)
        #expect(context.unreadPrivateMessages == [stablePeerID])
        #expect(context.stablePeerIDCache[peerID] == stablePeerID)
    }

    @Test @MainActor
    func didDisconnect_skipsHistoricalMessagesOutsideRetryWindow() {
        let context = MockChatTransportEventContext()
        let coordinator = ChatTransportEventCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        let oldTimestamp = Date().addingTimeInterval(-(TransportConfig.bleReadReceiptDisconnectRetryWindowSeconds + 60))

        context.privateChats[peerID] = [
            makeMessage(id: "old-msg", timestamp: oldTimestamp, isPrivate: true, senderPeerID: peerID),
            makeMessage(id: "recent-msg", timestamp: Date(), isPrivate: true, senderPeerID: peerID)
        ]

        coordinator.didDisconnectFromPeerSynchronously(peerID)

        #expect(context.unmarkedReadReceiptBatches == [["recent-msg"]])
    }

    @Test @MainActor
    func noisePayloads_driveDeliveryStatusAcksAndVerification() {
        let context = MockChatTransportEventContext()
        let coordinator = ChatTransportEventCoordinator(context: context)
        let peerID = PeerID(str: "99aabbccddeeff00")
        let noiseKey = Data(repeating: 0x44, count: 32)
        context.peersByID[peerID] = BitchatPeer(peerID: peerID, noisePublicKey: noiseKey, nickname: "alice")
        let stablePeerID = PeerID(hexData: noiseKey)
        let staleStablePeerID = PeerID(hexData: Data(repeating: 0x55, count: 32))
        context.cacheStablePeerID(staleStablePeerID, for: peerID)
        context.noiseSessionKeysByPeerID[peerID] = noiseKey

        // Inbound private message: decoded, handled, and delivery-acked.
        let packet = PrivateMessagePacket(messageID: "pm-1", content: "hi there")
        coordinator.didReceiveNoisePayloadSynchronously(
            from: peerID,
            type: .privateMessage,
            payload: packet.encode() ?? Data(),
            timestamp: Date()
        )
        #expect(context.handledPrivateMessages.map(\.id) == ["pm-1"])
        #expect(context.handledPrivateMessages.first?.sender == "alice")
        #expect(context.meshDeliveryAcks.count == 1)
        #expect(context.meshDeliveryAcks.first?.messageID == "pm-1")

        // Delivered / read acks resolve the display name from the unified peer.
        coordinator.didReceiveNoisePayloadSynchronously(from: peerID, type: .delivered, payload: Data("m-1".utf8), timestamp: Date())
        coordinator.didReceiveNoisePayloadSynchronously(from: peerID, type: .readReceipt, payload: Data("m-2".utf8), timestamp: Date())
        #expect(context.appliedDeliveryStatuses.count == 2)
        #expect(context.appliedDeliveryStatuses[0].messageID == "m-1")
        #expect(context.appliedDeliveryStatuses[0].peerIDAliases == [peerID, stablePeerID])
        #expect(!context.appliedDeliveryStatuses[0].peerIDAliases.contains(staleStablePeerID))
        if case .delivered(let to, _) = context.appliedDeliveryStatuses[0].status {
            #expect(to == "alice")
        } else {
            Issue.record("expected .delivered status")
        }
        if case .read(let by, _) = context.appliedDeliveryStatuses[1].status {
            #expect(by == "alice")
        } else {
            Issue.record("expected .read status")
        }

        // Verification and Nostr route exchange payloads are forwarded untouched.
        coordinator.didReceiveNoisePayloadSynchronously(from: peerID, type: .verifyChallenge, payload: Data([0x01]), timestamp: Date())
        coordinator.didReceiveNoisePayloadSynchronously(from: peerID, type: .verifyResponse, payload: Data([0x02]), timestamp: Date())
        coordinator.didReceiveNoisePayloadSynchronously(from: peerID, type: .nostrRouteExchange, payload: Data([0x03]), timestamp: Date())
        #expect(context.verifyChallengePayloads.count == 1)
        #expect(context.verifyResponsePayloads.count == 1)
        #expect(context.nostrRouteExchangePayloads.count == 1)
        #expect(context.nostrRouteExchangePayloads.first?.peerID == peerID)
        #expect(context.nostrRouteExchangePayloads.first?.payload == Data([0x03]))

        // Blocked peers' private messages are dropped (no handling, no ack).
        context.blockedPeers = [peerID]
        coordinator.didReceiveNoisePayloadSynchronously(
            from: peerID,
            type: .privateMessage,
            payload: packet.encode() ?? Data(),
            timestamp: Date()
        )
        #expect(context.handledPrivateMessages.count == 1)
        #expect(context.meshDeliveryAcks.count == 1)
    }

    @Test @MainActor
    func privateTextMessageCannotCarryAReceivedMediaID() {
        let context = MockChatTransportEventContext()
        let coordinator = ChatTransportEventCoordinator(context: context)
        let peerID = PeerID(str: "99aabbccddeeff00")
        context.peersByID[peerID] = BitchatPeer(
            peerID: peerID,
            noisePublicKey: Data(repeating: 0x44, count: 32),
            nickname: "alice"
        )

        // Each device derives this ID itself from a file it received. A text
        // message that carries one is dropped: no row, no delivery ack.
        let receivedMediaID = "media-\(String(repeating: "a", count: 32))"
        let textWithMediaID = PrivateMessagePacket(messageID: receivedMediaID, content: "hi there")
        coordinator.didReceiveNoisePayloadSynchronously(
            from: peerID,
            type: .privateMessage,
            payload: textWithMediaID.encode() ?? Data(),
            timestamp: Date()
        )
        #expect(context.handledPrivateMessages.isEmpty)
        #expect(context.meshDeliveryAcks.isEmpty)

        // The same sender's ordinary message still arrives.
        let ordinaryID = UUID().uuidString
        let ordinary = PrivateMessagePacket(messageID: ordinaryID, content: "hi there")
        coordinator.didReceiveNoisePayloadSynchronously(
            from: peerID,
            type: .privateMessage,
            payload: ordinary.encode() ?? Data(),
            timestamp: Date()
        )
        #expect(context.handledPrivateMessages.map(\.id) == [ordinaryID])
        #expect(context.meshDeliveryAcks.map(\.messageID) == [ordinaryID])
    }

    @Test @MainActor
    func didConnectAndDisconnect_ignoresEmptyNoiseKeyAndFallsBackToUnifiedPeerKey() {
        let context = MockChatTransportEventContext()
        let coordinator = ChatTransportEventCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        let validNoiseKey = Data(repeating: 0xEF, count: 32)
        let stablePeerID = PeerID(hexData: validNoiseKey)

        // Connect before the peer's Noise key is known (empty Data): must not
        // poison the stable-ID cache with an empty PeerID.
        context.peersByID[peerID] = BitchatPeer(peerID: peerID, noisePublicKey: Data(), nickname: "lulu")
        coordinator.didConnectToPeerSynchronously(peerID)
        #expect(context.stablePeerIDCache[peerID] == nil)

        // Later the unified peer learns the valid 32-byte Noise key, and then
        // BLE disconnects after the Noise session was already cleared.
        context.peersByID[peerID] = BitchatPeer(peerID: peerID, noisePublicKey: validNoiseKey, nickname: "lulu")
        context.selectedPrivateChatPeer = peerID
        context.privateChats[peerID] = [
            BitchatMessage(
                id: "bridged-1",
                sender: "lulu",
                content: "still here",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "me",
                senderPeerID: peerID,
                isBridged: true
            )
        ]

        coordinator.didDisconnectFromPeerSynchronously(peerID)

        #expect(context.selectedPrivateChatPeer == stablePeerID)
        #expect(context.privateChats[peerID] == nil)
        #expect(context.privateChats[stablePeerID]?.map(\.id) == ["bridged-1"])
        #expect(context.privateChats[stablePeerID]?.first?.isBridged == true)
        #expect(context.failedOverOutboxAliases == [[peerID, stablePeerID]])
        #expect(context.clearedNostrRouteExchangeNoiseKeys == [validNoiseKey])
    }
}
