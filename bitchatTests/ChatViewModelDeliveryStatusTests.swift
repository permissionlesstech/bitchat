//
// ChatViewModelDeliveryStatusTests.swift
// bitchatTests
//
// Tests for ChatViewModel delivery status state machine.
//

import Combine
import Testing
import Foundation
import BitFoundation
@testable import bitchat

// MARK: - Test Helpers

@MainActor
private func makeTestableViewModel(
    keychain injectedKeychain: MockKeychain? = nil,
    outboxStore: MessageOutboxStore? = nil
) -> (viewModel: ChatViewModel, transport: MockTransport) {
    let keychain = injectedKeychain ?? MockKeychain()
    let keychainHelper = MockKeychainHelper()
    let idBridge = NostrIdentityBridge(keychain: keychainHelper)
    let identityManager = MockIdentityManager(keychain)
    let transport = MockTransport()
    let suiteName = "ChatViewModelDeliveryStatusTests.\(UUID().uuidString)"
    let storage = UserDefaults(suiteName: suiteName) ?? .standard
    storage.removePersistentDomain(forName: suiteName)

    let viewModel = ChatViewModel(
        keychain: keychain,
        idBridge: idBridge,
        identityManager: identityManager,
        transport: transport,
        locationManager: LocationChannelManager(storage: storage),
        userDefaults: storage,
        outboxStore: outboxStore,
        panicMediaWipe: {}
    )

    return (viewModel, transport)
}

// MARK: - Delivery Status Tests

struct ChatViewModelDeliveryStatusTests {

    // MARK: - Status Transition Tests

    @Test @MainActor
    func deliveryStatus_noDowngrade_readToDelivered() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0102030405060708")
        let messageID = "test-msg-1"

        // Setup: create a message with .read status
        let message = BitchatMessage(
            id: messageID,
            sender: viewModel.nickname,
            content: "Test message",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .read(by: "Peer", at: Date())
        )
        viewModel.seedPrivateChat([message], for: peerID)

        // Action: try to downgrade to .delivered
        viewModel.didUpdateMessageDeliveryStatus(messageID, status: .delivered(to: "Peer", at: Date()))

        // Assert: status should remain .read (no downgrade)
        let currentStatus = viewModel.privateChats[peerID]?.first?.deliveryStatus
        #expect({
            if case .read = currentStatus { return true }
            return false
        }())
    }

    @Test @MainActor
    func deliveryStatus_upgrade_carriedToSent_andNoDowngrade_sentToCarried() async {
        // A physical courier handoff (`.carried`) is an offline fallback; once a
        // live transport or Nostr relay accepts the message (`.sent`), `.sent`
        // supersedes `.carried`, and a late courier callback must never downgrade
        // `.sent` back to `.carried`.
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0102030405060708")
        let messageID = "test-msg-carried"

        let message = BitchatMessage(
            id: messageID,
            sender: viewModel.nickname,
            content: "Test message",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .carried
        )
        viewModel.seedPrivateChat([message], for: peerID)

        viewModel.didUpdateMessageDeliveryStatus(messageID, status: .sent)
        #expect(viewModel.privateChats[peerID]?.first?.deliveryStatus == .sent)

        // Late courier callback must not downgrade `.sent` back to `.carried`.
        viewModel.didUpdateMessageDeliveryStatus(messageID, status: .carried)
        #expect(viewModel.privateChats[peerID]?.first?.deliveryStatus == .sent)
        #expect(Conversation.shouldSkipStatusUpdate(current: .sent, new: .carried))
        #expect(!Conversation.shouldSkipStatusUpdate(current: .carried, new: .sent))
    }

    @Test @MainActor
    func deliveryStatus_noDowngrade_carriedToSending() async {
        // Regression: a pre-handshake resend stamps `.sending`; it must not
        // wipe the 📦 carried indicator (nor a delivered/read ack).
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0102030405060708")
        let messageID = "test-msg-carried-sending"

        let message = BitchatMessage(
            id: messageID,
            sender: viewModel.nickname,
            content: "Test message",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .carried
        )
        viewModel.seedPrivateChat([message], for: peerID)

        viewModel.didUpdateMessageDeliveryStatus(messageID, status: .sending)

        let currentStatus = viewModel.privateChats[peerID]?.first?.deliveryStatus
        #expect({
            if case .carried = currentStatus { return true }
            return false
        }())

        #expect(Conversation.shouldSkipStatusUpdate(current: .delivered(to: "Peer", at: Date()), new: .sending))
        #expect(Conversation.shouldSkipStatusUpdate(current: .read(by: "Peer", at: Date()), new: .sending))
        #expect(Conversation.shouldSkipStatusUpdate(
            current: .delivered(to: "Peer", at: Date()),
            new: .failed(reason: "late transport failure")
        ))
        #expect(Conversation.shouldSkipStatusUpdate(
            current: .read(by: "Peer", at: Date()),
            new: .failed(reason: "late transfer failure")
        ))
        // A late async `.sending` (pre-handshake resend) must not visibly
        // downgrade a truthful "Sent" either...
        #expect(Conversation.shouldSkipStatusUpdate(current: .sent, new: .sending))
        // ...but a retry after a real failure stays visible.
        #expect(!Conversation.shouldSkipStatusUpdate(current: .failed(reason: "no route"), new: .sending))
        // .notSentYet is the pre-transport initial state: leaving it is always
        // allowed, returning to it never is.
        #expect(!Conversation.shouldSkipStatusUpdate(current: .notSentYet, new: .sending))
        #expect(Conversation.shouldSkipStatusUpdate(current: .sent, new: .notSentYet))
    }

    @Test @MainActor
    func deliveryStatus_upgrade_carriedToDelivered() async {
        // A delivery ack must still promote a carried message.
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0102030405060708")
        let messageID = "test-msg-carried-delivered"

        let message = BitchatMessage(
            id: messageID,
            sender: viewModel.nickname,
            content: "Test message",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .carried
        )
        viewModel.seedPrivateChat([message], for: peerID)

        viewModel.didUpdateMessageDeliveryStatus(messageID, status: .delivered(to: "Peer", at: Date()))

        let currentStatus = viewModel.privateChats[peerID]?.first?.deliveryStatus
        #expect({
            if case .delivered = currentStatus { return true }
            return false
        }())
    }

    @Test @MainActor
    func deliveryStatus_upgrade_sentToDelivered() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0102030405060708")
        let messageID = "test-msg-2"

        // Setup: create a message with .sent status
        let message = BitchatMessage(
            id: messageID,
            sender: viewModel.nickname,
            content: "Test message",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .sent
        )
        viewModel.seedPrivateChat([message], for: peerID)

        // Action: upgrade to .delivered
        viewModel.didUpdateMessageDeliveryStatus(messageID, status: .delivered(to: "Peer", at: Date()))

        // Assert: status should be .delivered
        let currentStatus = viewModel.privateChats[peerID]?.first?.deliveryStatus
        #expect({
            if case .delivered = currentStatus { return true }
            return false
        }())
    }

    @Test @MainActor
    func deliveryStatus_identicalUpdateIsNoop() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0102030405060708")
        let messageID = "test-msg-identical"
        let message = BitchatMessage(
            id: messageID,
            sender: viewModel.nickname,
            content: "Test message",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .sent
        )
        viewModel.seedPrivateChat([message], for: peerID)

        let didUpdate = viewModel.deliveryCoordinator.updateMessageDeliveryStatus(messageID, status: .sent)

        #expect(!didUpdate)
        #expect(isSent(viewModel.privateChats[peerID]?.first?.deliveryStatus))
    }

    @Test @MainActor
    func deliveryStatus_upgrade_deliveredToRead() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0102030405060708")
        let messageID = "test-msg-3"

        // Setup: create a message with .delivered status
        let message = BitchatMessage(
            id: messageID,
            sender: viewModel.nickname,
            content: "Test message",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .delivered(to: "Peer", at: Date().addingTimeInterval(-60))
        )
        viewModel.seedPrivateChat([message], for: peerID)

        // Action: upgrade to .read
        viewModel.didUpdateMessageDeliveryStatus(messageID, status: .read(by: "Peer", at: Date()))

        // Assert: status should be .read
        let currentStatus = viewModel.privateChats[peerID]?.first?.deliveryStatus
        #expect({
            if case .read = currentStatus { return true }
            return false
        }())
    }

    // MARK: - Read Receipt Handling

    @Test @MainActor
    func authenticatedNoiseAckCannotClearAnotherPeersRetryState() async {
        let (viewModel, transport) = makeTestableViewModel()
        let intendedPeer = PeerID(str: "0102030405060708")
        let otherPeer = PeerID(str: "1112131415161718")
        let messageID = "noise-peer-bound-ack"

        viewModel.seedPrivateChat(
            [
                BitchatMessage(
                    id: messageID,
                    sender: viewModel.nickname,
                    content: "Keep retrying",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: "Intended",
                    senderPeerID: viewModel.myPeerID,
                    deliveryStatus: .sent
                )
            ],
            for: intendedPeer
        )
        transport.reachablePeers.insert(intendedPeer)
        viewModel.messageRouter.sendPrivate(
            "Keep retrying",
            to: intendedPeer,
            recipientNickname: "Intended",
            messageID: messageID
        )
        #expect(transport.sentPrivateMessages.count == 1)

        // This models a decrypted Noise receipt: the transport-authenticated
        // peer is authoritative, not the attacker-controlled message ID.
        viewModel.didReceiveTransportEvent(.noisePayloadReceived(
            peerID: otherPeer,
            type: .delivered,
            payload: Data(messageID.utf8),
            timestamp: Date()
        ))
        for _ in 0..<10 { await Task.yield() }

        #expect(isSent(viewModel.conversations.deliveryStatus(forMessageID: messageID)))
        viewModel.messageRouter.flushOutbox(for: intendedPeer)
        #expect(transport.sentPrivateMessages.count == 2)

        viewModel.didReceiveTransportEvent(.noisePayloadReceived(
            peerID: intendedPeer,
            type: .delivered,
            payload: Data(messageID.utf8),
            timestamp: Date()
        ))
        #expect(await TestHelpers.waitUntil({
            isDelivered(viewModel.conversations.deliveryStatus(forMessageID: messageID))
        }))
        viewModel.messageRouter.flushOutbox(for: intendedPeer)
        #expect(transport.sentPrivateMessages.count == 2)
    }

    @Test @MainActor
    func authenticatedNoiseAckClearsOnlyIntendedPeersPrivateMediaRetry() async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let intendedPeer = PeerID(str: "0102030405060708")
        let otherPeer = PeerID(str: "1112131415161718")
        let fileName = "voice_0011223344556677.m4a"
        let content = Data("voice".utf8)

        transport.privateMediaPolicies[intendedPeer] = .encrypted
        transport.privateMediaReceiptSessionGenerations[intendedPeer] = UUID()
        viewModel.selectedPrivateChatPeer = intendedPeer
        let coordinator = ChatMediaTransferCoordinator(
            context: viewModel,
            prepareVoiceNotePacket: { _ in
                BitchatFilePacket(
                    fileName: fileName,
                    fileSize: UInt64(content.count),
                    mimeType: "audio/mp4",
                    content: content
                )
            },
            transferIDFactory: { "\($0)-receipt-ack" }
        )
        viewModel.mediaTransferCoordinator = coordinator

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "scoped-media-ack-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let sourceURL = directory.appendingPathComponent(fileName)
        try content.write(to: sourceURL)
        defer { try? FileManager.default.removeItem(at: directory) }

        coordinator.sendVoiceNote(at: sourceURL)
        #expect(await TestHelpers.waitUntil(
            {
                transport.sentPrivateFiles.count == 1
                    && coordinator.retainedReconnectRetryCount == 1
            },
            timeout: TestConstants.longTimeout
        ))
        let messageID = try #require(
            viewModel.privateChats[intendedPeer]?.first?.id
        )
        let transferID = try #require(
            transport.sentPrivateFiles.first?.transferID
        )

        #expect(!viewModel.deliveryCoordinator
            .updateAcknowledgedMessageDeliveryStatus(
                messageID,
                status: .delivered(to: "Other", at: Date()),
                from: [otherPeer]
            ))
        #expect(coordinator.retainedReconnectRetryCount == 1)
        #expect(transport.cancelledTransfers.isEmpty)

        #expect(viewModel.deliveryCoordinator
            .updateAcknowledgedMessageDeliveryStatus(
                messageID,
                status: .delivered(to: "Intended", at: Date()),
                from: [intendedPeer]
            ))
        #expect(coordinator.retainedReconnectRetryCount == 0)
        #expect(transport.cancelledTransfers == [transferID])
    }

    @Test @MainActor
    func cleanupOldReadReceipts_removesReceiptIDsWithoutMessages() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0102030405060709")

        let message = BitchatMessage(
            id: "keep-receipt",
            sender: viewModel.nickname,
            content: "Keep me",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .sent
        )
        viewModel.seedPrivateChat([message], for: peerID)
        viewModel.sentReadReceipts = ["keep-receipt", "drop-receipt"]
        viewModel.isStartupPhase = false

        viewModel.cleanupOldReadReceipts()

        #expect(viewModel.sentReadReceipts == ["keep-receipt"])

        // Clearing all private chats must prune sentReadReceipts all the way to empty.
        viewModel.conversations.clear(.directPeer(peerID))
        viewModel.cleanupOldReadReceipts()
        #expect(viewModel.sentReadReceipts.isEmpty)
    }

    // MARK: - Relaunch-Restored Outbox Tests

    @Test @MainActor
    func deliveryAckAfterRelaunchClearsRestoredOutboxWithoutConversation() async {
        // Force-quit → relaunch: the durable outbox restores the retained DM,
        // but the in-memory conversation store starts empty. The delivery ack
        // must still clear the router's retained copy — gating it on the
        // conversation lookup would leave the entry re-sending on every
        // flush/auth event until the attempt cap marks it failed despite
        // delivery.
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("relaunch-ack-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let keychain = MockKeychain()
        let peerID = PeerID(str: "0102030405060708")
        let messageID = "relaunch-retained-dm"

        // Pre-quit state: one retained private message on disk.
        MessageOutboxStore(keychain: keychain, fileURL: fileURL).save([
            peerID: [MessageOutboxStore.QueuedMessage(
                content: "Sent before force-quit",
                nickname: "Peer",
                messageID: messageID,
                timestamp: Date()
            )]
        ])

        // Relaunch: fresh view model over the same durable store.
        let (viewModel, transport) = makeTestableViewModel(
            keychain: keychain,
            outboxStore: MessageOutboxStore(keychain: keychain, fileURL: fileURL)
        )
        #expect(viewModel.privateChats[peerID] == nil)

        // The peer's delivery ack arrives with no conversation in the store.
        // No UI transition is possible (and none must crash), but the durable
        // retry state has to clear.
        let didUpdate = viewModel.deliveryCoordinator
            .updateAcknowledgedMessageDeliveryStatus(
                messageID,
                status: .delivered(to: "Peer", at: Date()),
                from: [peerID]
            )
        #expect(!didUpdate)
        #expect(viewModel.privateChats[peerID] == nil)

        // Neither a flush nor a replacement-handshake auth event may re-send
        // the already-delivered message.
        transport.connectedPeers.insert(peerID)
        transport.securePeers = [peerID]
        viewModel.messageRouter.flushOutbox(for: peerID)
        viewModel.messageRouter.retrySecurePrivateMessagesAfterAuthentication(for: [peerID])
        #expect(transport.sentPrivateMessages.isEmpty)

        // The clear reached the durable snapshot: the next relaunch restores
        // nothing.
        #expect(MessageOutboxStore(keychain: keychain, fileURL: fileURL).load().isEmpty)
    }

    // MARK: - Public Timeline Status Tests

    @Test @MainActor
    func deliveryStatus_publicTimeline_updatesCorrectly() async {
        let (viewModel, _) = makeTestableViewModel()
        let messageID = "public-msg-1"

        // Setup: add a message to public timeline with .sending status
        let message = BitchatMessage(
            id: messageID,
            sender: viewModel.nickname,
            content: "Public message",
            timestamp: Date(),
            isRelay: false,
            isPrivate: false,
            deliveryStatus: .sending
        )
        viewModel.seedPublicMessages([message])

        // Action: update to .sent
        viewModel.didUpdateMessageDeliveryStatus(messageID, status: .sent)

        // Assert
        let updatedMessage = viewModel.messages.first(where: { $0.id == messageID })
        #expect({
            if case .sent = updatedMessage?.deliveryStatus { return true }
            return false
        }())
    }

    @Test @MainActor
    func deliveryStatus_updatesPublicAndMirroredPrivateMessages() async {
        let (viewModel, transport) = makeTestableViewModel()
        let messageID = "mirrored-msg-1"
        let firstPeerID = PeerID(str: "0102030405060708")
        let secondPeerID = PeerID(str: "1112131415161718")

        viewModel.seedPublicMessages([
            BitchatMessage(
                id: messageID,
                sender: viewModel.nickname,
                content: "Public copy",
                timestamp: Date(),
                isRelay: false,
                isPrivate: false,
                senderPeerID: transport.myPeerID,
                deliveryStatus: .sent
            )
        ])
        viewModel.seedPrivateChat([
            BitchatMessage(
                id: messageID,
                sender: viewModel.nickname,
                content: "Private copy A",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "Peer A",
                senderPeerID: transport.myPeerID,
                deliveryStatus: .sent
            )
        ], for: firstPeerID)
        viewModel.seedPrivateChat([
            BitchatMessage(
                id: messageID,
                sender: viewModel.nickname,
                content: "Private copy B",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "Peer B",
                senderPeerID: transport.myPeerID,
                deliveryStatus: .sent
            )
        ], for: secondPeerID)

        let didUpdate = viewModel.deliveryCoordinator.updateMessageDeliveryStatus(
            messageID,
            status: .delivered(to: "Peer", at: Date())
        )

        #expect(didUpdate)
        #expect(isDelivered(viewModel.messages.first?.deliveryStatus))
        #expect(isDelivered(viewModel.privateChats[firstPeerID]?.first?.deliveryStatus))
        #expect(isDelivered(viewModel.privateChats[secondPeerID]?.first?.deliveryStatus))
    }

    @Test @MainActor
    func deliveryStatus_survivesPrivateChatReorder() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0102030405060708")
        let messageID = "reordered-msg-1"
        let olderMessage = BitchatMessage(
            id: "older-msg",
            sender: viewModel.nickname,
            content: "Older message",
            timestamp: Date(timeIntervalSince1970: 1),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .sent
        )
        let targetMessage = BitchatMessage(
            id: messageID,
            sender: viewModel.nickname,
            content: "Target message",
            timestamp: Date(timeIntervalSince1970: 2),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .sent
        )

        viewModel.seedPrivateChat([targetMessage], for: peerID)
        #expect(isSent(viewModel.deliveryCoordinator.deliveryStatus(for: messageID)))

        // A late arrival with an older timestamp is inserted before the
        // target by the store, shifting its position; the store's ID-keyed
        // indexes must keep the target updatable.
        viewModel.seedPrivateChat([olderMessage], for: peerID)
        #expect(viewModel.privateChats[peerID]?.map(\.id) == ["older-msg", messageID])

        let didUpdate = viewModel.deliveryCoordinator.updateMessageDeliveryStatus(
            messageID,
            status: .read(by: "Peer", at: Date())
        )

        #expect(didUpdate)
        #expect(isRead(viewModel.privateChats[peerID]?.last?.deliveryStatus))
    }

    // MARK: - MessageRouter Drop Wiring Tests

    /// Drives a real outbox drop (per-peer overflow eviction with no
    /// reachable transport) and proves the bootstrapper wiring marks the
    /// dropped message `.failed` in the conversation store.
    @Test @MainActor
    func messageRouterDrop_marksMessageFailedInStore() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0102030405060708")
        let droppedID = "router-drop-0"

        let message = BitchatMessage(
            id: droppedID,
            sender: viewModel.nickname,
            content: "Will be dropped",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .sent
        )
        viewModel.seedPrivateChat([message], for: peerID)

        // No transport is reachable, so every send is queued; the 101st
        // enqueue for this peer evicts the oldest queued message.
        viewModel.messageRouter.sendPrivate("Will be dropped", to: peerID, recipientNickname: "Peer", messageID: droppedID)
        for i in 1...100 {
            viewModel.messageRouter.sendPrivate("Filler \(i)", to: peerID, recipientNickname: "Peer", messageID: "router-drop-\(i)")
        }

        let status = viewModel.conversations.deliveryStatus(forMessageID: droppedID)
        #expect({
            if case .failed = status { return true }
            return false
        }())
    }

    /// The store's no-downgrade rule does not cover `.failed` over confirmed
    /// receipts, so the wiring guards it: a drop of an already-delivered
    /// message must not downgrade its status.
    @Test @MainActor
    func messageRouterDrop_doesNotDowngradeDeliveredStatus() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0102030405060708")
        let droppedID = "router-drop-delivered"

        let message = BitchatMessage(
            id: droppedID,
            sender: viewModel.nickname,
            content: "Already delivered",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .delivered(to: "Peer", at: Date())
        )
        viewModel.seedPrivateChat([message], for: peerID)

        // Same eviction-driven drop as above, but the store already recorded
        // a delivery confirmation for the message.
        viewModel.messageRouter.sendPrivate("Already delivered", to: peerID, recipientNickname: "Peer", messageID: droppedID)
        for i in 1...100 {
            viewModel.messageRouter.sendPrivate("Filler \(i)", to: peerID, recipientNickname: "Peer", messageID: "router-keep-\(i)")
        }

        let status = viewModel.conversations.deliveryStatus(forMessageID: droppedID)
        #expect({
            if case .delivered = status { return true }
            return false
        }())
    }

    // MARK: - Status Rank Tests (for deduplication)

    @Test @MainActor
    func statusRank_orderingIsCorrect() async {
        // This tests the implicit ordering used in refreshVisibleMessages
        // notSentYet < failed < sending < carried < sent < partiallyDelivered < delivered < read

        let statuses: [DeliveryStatus] = [
            .notSentYet,
            .failed(reason: "test"),
            .sending,
            .carried,
            .sent,
            .partiallyDelivered(reached: 1, total: 3),
            .delivered(to: "B", at: Date()),
            .read(by: "C", at: Date())
        ]

        // Verify each status has a logical progression
        // This is more of a documentation test to ensure the ranking logic is understood
        for (index, status) in statuses.enumerated() {
            switch status {
            case .notSentYet: #expect(index == 0)
            case .failed: #expect(index == 1)
            case .sending: #expect(index == 2)
            case .carried: #expect(index == 3)
            case .sent: #expect(index == 4)
            case .partiallyDelivered: #expect(index == 5)
            case .delivered: #expect(index == 6)
            case .read: #expect(index == 7)
            }
        }
    }

    @Test("Unconfirmed Nostr READ receipt is excluded from persistence until NIP-01 OK and unmarks on failure without touching withheld reads")
    @MainActor
    func unconfirmedNostrReadReceiptUnmarksOnFailureAndExcludesPersistenceUntilOK() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        _ = try idBridge.importNostrIdentity(sender)

        let peerKey = Data(repeating: 0x6B, count: 32)
        let peerID = PeerID(hexData: peerKey)
        var pendingConfirmations: [@MainActor (Bool) -> Void] = []

        let nostr = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in
                    pendingConfirmations.append(completion)
                },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { Just(true).eraseToAnyPublisher() }
            )
        )
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            nostrTransport: nostr
        )
        _ = vm.nostrPeerRouteStore.upsert(
            noisePublicKey: peerKey,
            nostrPubkey: peer.npub,
            nickname: "lulu",
            authenticatedOverNoise: true
        )
        vm.syncDirectNostrRoutes()
        #expect(await TestHelpers.waitUntil({ nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))
        vm.setAppActive(true)
        vm.markReadReceiptWithheld("withheld-msg", in: peerID)
        vm.seedPrivateChat([
            BitchatMessage(
                id: "incoming-read-1",
                sender: "lulu",
                content: "Hey",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: vm.nickname,
                senderPeerID: peerID
            )
        ], for: peerID)

        // 1. Opening/reading sends READ via Nostr; in-RAM handled is true, but disk persistence excludes it until OK.
        vm.markPrivateMessagesAsRead(from: peerID)
        #expect(vm.hasHandledRead("incoming-read-1", in: peerID))
        #expect(!vm.persistedSentReadReceipts.contains("incoming-read-1"))
        #expect(vm.persistedSentReadReceipts.contains("withheld-msg"))
        try #require(await TestHelpers.waitUntil({ pendingConfirmations.count == 1 }, timeout: TestConstants.settleTimeout))

        // 2. Relay disconnects / rejects -> READ unmarks for retry, withheld read stays untouched.
        pendingConfirmations.removeFirst()(false)
        #expect(!vm.hasHandledRead("incoming-read-1", in: peerID))
        #expect(vm.hasHandledRead("withheld-msg", in: peerID))

        // 3. Re-scan retries READ; relay OK commits it into persistedSentReadReceipts.
        vm.markPrivateMessagesAsRead(from: peerID)
        try #require(await TestHelpers.waitUntil({ pendingConfirmations.count == 1 }, timeout: TestConstants.settleTimeout))
        pendingConfirmations.removeFirst()(true)
        #expect(vm.hasHandledRead("incoming-read-1", in: peerID))
        #expect(vm.persistedSentReadReceipts.contains("incoming-read-1"))
    }

    @Test("Purging queued READ receipts in AckPacer settles pending confirmation as withheld so re-enabling receipts never replays them")
    @MainActor
    func purgedQueuedReadReceiptsSettlePendingTrackingAndStayPersistedAfterReenable() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let sender = try NostrIdentity.generate()
        let peer = try NostrIdentity.generate()
        _ = try idBridge.importNostrIdentity(sender)

        let peerKey = Data(repeating: 0x6E, count: 32)
        let peerID = PeerID(hexData: peerKey)
        let suiteName = "ChatViewModelDeliveryStatusTests.purge.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        PrivacyModeSettings.setSendReadReceipts(true, in: defaults)

        // Do not run pacing callbacks so message #2 stays queued inside AckPacer when purged.
        let pacer = NostrTransport.AckPacer(scheduleAfter: { _, _ in })
        var pendingConfirmations: [@MainActor (Bool) -> Void] = []
        var readReceiptsAllowed = true

        let nostr = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { sender },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in
                    pendingConfirmations.append(completion)
                },
                scheduleAfter: { _, _ in },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                ackPacer: pacer,
                readReceiptsAllowed: { readReceiptsAllowed }
            )
        )

        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            nostrTransport: nostr
        )
        _ = vm.nostrPeerRouteStore.upsert(
            noisePublicKey: peerKey,
            nostrPubkey: peer.npub,
            nickname: "lulu",
            authenticatedOverNoise: true
        )
        vm.syncDirectNostrRoutes()
        #expect(await TestHelpers.waitUntil({ nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))

        vm.setAppActive(true)
        vm.seedPrivateChat([
            BitchatMessage(
                id: "purge-msg-1",
                sender: "lulu",
                content: "First",
                timestamp: Date(timeIntervalSince1970: 100),
                isRelay: false,
                isPrivate: true,
                recipientNickname: vm.nickname,
                senderPeerID: peerID
            ),
            BitchatMessage(
                id: "purge-msg-2",
                sender: "lulu",
                content: "Second",
                timestamp: Date(timeIntervalSince1970: 101),
                isRelay: false,
                isPrivate: true,
                recipientNickname: vm.nickname,
                senderPeerID: peerID
            )
        ], for: peerID)

        // Open chat: msg-1 starts wrapping/sending, msg-2 stays queued in AckPacer.
        vm.markPrivateMessagesAsRead(from: peerID)
        try #require(await TestHelpers.waitUntil({ pendingConfirmations.count == 1 }, timeout: TestConstants.settleTimeout))
        #expect(vm.pendingConfirmedPlainReadReceipts.contains("purge-msg-2"))

        // User disables read receipts while msg-2 is still waiting in AckPacer:
        // purgeReadReceipts() must synchronously settle msg-2 as suppressed/withheld.
        readReceiptsAllowed = false
        PrivacyModeSettings.setSendReadReceipts(false, in: defaults)
        pacer.purgeReadReceipts()
        pendingConfirmations.removeFirst()(false)

        #expect(!vm.pendingConfirmedPlainReadReceipts.contains("purge-msg-1"))
        #expect(!vm.pendingConfirmedPlainReadReceipts.contains("purge-msg-2"))
        #expect(vm.hasWithheldReadReceipt("purge-msg-1"))
        #expect(vm.hasWithheldReadReceipt("purge-msg-2"))

        // Re-enabling read receipts must still persist both handled markers so a
        // subsequent restart/reopen never replays the cancelled READ receipts.
        readReceiptsAllowed = true
        PrivacyModeSettings.setSendReadReceipts(true, in: defaults)
        #expect(vm.persistedSentReadReceipts.contains("purge-msg-1"))
        #expect(vm.persistedSentReadReceipts.contains("purge-msg-2"))

        // Even a subsequent BLE disconnect unmark cannot clear withheld markers.
        vm.unmarkReadReceiptsSent(["purge-msg-1", "purge-msg-2"])
        #expect(vm.hasHandledRead("purge-msg-1", in: peerID))
        #expect(vm.hasHandledRead("purge-msg-2", in: peerID))
    }

    @Test("Early Nostr READ receipt arriving before encrypted history restore completes upgrades the restored message")
    @MainActor
    func earlyNostrReceiptDuringPendingHistoryRestoreReplaysOnRestore() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let peerIdentity = try NostrIdentity.generate()
        let peerKey = Data(repeating: 0x6C, count: 32)
        let stablePeerID = PeerID(hexData: peerKey)
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport()
        )
        let messageID = "early-receipt-msg-1"

        // Simulate cold launch while async encrypted history load is still in flight.
        vm.isInitialPrivateHistoryRestorePending = true
        let readPayload = NoisePayload(type: .readReceipt, data: Data(messageID.utf8))
        vm.handleReadReceipt(readPayload, senderPubkey: peerIdentity.publicKeyHex, convKey: stablePeerID)
        #expect(vm.pendingDeliveryReceipts.count == 1)

        // History restore finishes loading the outgoing message at `.sent`, then replays buffered receipts.
        vm.isInitialPrivateHistoryRestorePending = false
        vm.seedPrivateChat([
            BitchatMessage(
                id: messageID,
                sender: vm.nickname,
                content: "Like bad man",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "lulu",
                senderPeerID: vm.myPeerID,
                deliveryStatus: .sent
            )
        ], for: stablePeerID)

        let applied = vm.replayPendingDeliveryReceiptsAfterHistoryRestore()
        #expect(applied)
        #expect(vm.pendingDeliveryReceipts.isEmpty)
        #expect(isRead(vm.conversations.deliveryStatus(forMessageID: messageID)))
    }

    @Test("Buffered early receipts with colliding message IDs stay isolated per authenticated peer")
    @MainActor
    func bufferedEarlyReceiptsWithCollidingMessageIDsStayIsolatedPerPeer() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let peerAIdentity = try NostrIdentity.generate()
        let peerBIdentity = try NostrIdentity.generate()
        let peerA = PeerID(hexData: Data(repeating: 0xA1, count: 32))
        let peerB = PeerID(hexData: Data(repeating: 0xB2, count: 32))
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport()
        )
        let collidingID = "colliding-early-receipt-id"

        // Peer A sends READ, Peer B sends DELIVERED for the same message ID while history is restoring.
        vm.isInitialPrivateHistoryRestorePending = true
        vm.handleReadReceipt(
            NoisePayload(type: .readReceipt, data: Data(collidingID.utf8)),
            senderPubkey: peerAIdentity.publicKeyHex,
            convKey: peerA
        )
        vm.handleDelivered(
            NoisePayload(type: .delivered, data: Data(collidingID.utf8)),
            senderPubkey: peerBIdentity.publicKeyHex,
            convKey: peerB
        )
        #expect(vm.pendingDeliveryReceipts.count == 2)

        vm.isInitialPrivateHistoryRestorePending = false
        vm.seedPrivateChat([
            BitchatMessage(
                id: collidingID,
                sender: vm.nickname,
                content: "To A",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "PeerA",
                senderPeerID: vm.myPeerID,
                deliveryStatus: .sent
            )
        ], for: peerA)
        vm.seedPrivateChat([
            BitchatMessage(
                id: collidingID,
                sender: vm.nickname,
                content: "To B",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "PeerB",
                senderPeerID: vm.myPeerID,
                deliveryStatus: .sent
            )
        ], for: peerB)

        _ = vm.replayPendingDeliveryReceiptsAfterHistoryRestore()
        #expect(isRead(vm.conversations.conversation(for: .directPeer(peerA)).message(withID: collidingID)?.deliveryStatus))
        #expect(isDelivered(vm.conversations.conversation(for: .directPeer(peerB)).message(withID: collidingID)?.deliveryStatus))
    }

    @Test("Buffered location GeoDM receipt preserves location scope and does not bleed into account DM or clear account outbox")
    @MainActor
    func bufferedLocationGeoDMReceiptPreservesLocationScope() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let peerIdentity = try NostrIdentity.generate()
        let peerNoiseKey = Data(repeating: 0xC4, count: 32)
        let accountPeerID = PeerID(hexData: peerNoiseKey)
        let locationPeerID = PeerID(nostr_: peerIdentity.publicKeyHex, geohash: "u4pru")
        let transport = MockTransport()
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: MockIdentityManager(keychain),
            transport: transport
        )
        _ = vm.nostrPeerRouteStore.upsert(
            noisePublicKey: peerNoiseKey,
            nostrPubkey: peerIdentity.npub,
            nickname: "lulu",
            authenticatedOverNoise: true
        )
        vm.syncDirectNostrRoutes()
        vm.registerGeoDMGeohash("u4pru", for: locationPeerID)
        vm.registerNostrKeyMapping(peerIdentity.publicKeyHex, for: locationPeerID)

        let sharedMessageID = "location-vs-account-shared-id"
        // Queue an outgoing account DM in the router outbox under the same message ID.
        vm.messageRouter.sendPrivate("account body", to: accountPeerID, recipientNickname: "lulu", messageID: sharedMessageID)

        // Location-DM READ arrives before history finishes restoring.
        vm.isInitialPrivateHistoryRestorePending = true
        vm.handleReadReceipt(
            NoisePayload(type: .readReceipt, data: Data(sharedMessageID.utf8)),
            senderPubkey: peerIdentity.publicKeyHex,
            convKey: locationPeerID
        )
        #expect(vm.pendingDeliveryReceipts.count == 1)

        // History finishes restoring both the location GeoDM and the account DM at `.sent`.
        vm.isInitialPrivateHistoryRestorePending = false
        vm.seedPrivateChat([
            BitchatMessage(
                id: sharedMessageID,
                sender: vm.nickname,
                content: "location body",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "lulu",
                senderPeerID: vm.myPeerID,
                deliveryStatus: .sent
            )
        ], for: locationPeerID)
        vm.seedPrivateChat([
            BitchatMessage(
                id: sharedMessageID,
                sender: vm.nickname,
                content: "account body",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "lulu",
                senderPeerID: vm.myPeerID,
                deliveryStatus: .sent
            )
        ], for: accountPeerID)

        _ = vm.replayPendingDeliveryReceiptsAfterHistoryRestore()

        // Location thread upgrades to `.read`; account thread stays `.sent`.
        #expect(isRead(vm.conversations.conversation(for: .directPeer(locationPeerID)).message(withID: sharedMessageID)?.deliveryStatus))
        #expect(isSent(vm.conversations.conversation(for: .directPeer(accountPeerID)).message(withID: sharedMessageID)?.deliveryStatus))

        // Account router outbox entry must NOT have been cleared by the location receipt.
        transport.connectedPeers = [accountPeerID]
        transport.securePeers = [accountPeerID]
        vm.messageRouter.flushOutbox(for: accountPeerID)
        #expect(transport.sentPrivateMessages.contains { $0.messageID == sharedMessageID && $0.peerID == accountPeerID })
    }

    @Test("Migrating a nostr_ account alias while a READ awaits confirmation carries pending state and unmarks both scopes on failure")
    @MainActor
    func migratingAccountNostrAliasDuringPendingReadReconcilesPendingPersistenceAndFailure() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let myIdentity = try NostrIdentity.generate()
        let peerIdentity = try NostrIdentity.generate()
        _ = try idBridge.importNostrIdentity(myIdentity)

        let peerKey = Data(repeating: 0x7E, count: 32)
        let stablePeerID = PeerID(hexData: peerKey)
        let nostrAlias = PeerID(nostr_: peerIdentity.publicKeyHex)
        var pendingConfirmations: [@MainActor (Bool) -> Void] = []

        let geoTransport = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { myIdentity },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in
                    pendingConfirmations.append(completion)
                },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { Just(true).eraseToAnyPublisher() }
            )
        )

        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport()
        )
        vm.configureNostrAckCallbacks(on: geoTransport)
        vm.geohashNostrTransportStorage = geoTransport
        #expect(await TestHelpers.waitUntil({ geoTransport.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))

        let messageID = "migrate-pending-read-1"
        vm.seedPrivateChat([
            BitchatMessage(
                id: messageID,
                sender: "lulu",
                content: "Hey",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: vm.nickname,
                senderPeerID: nostrAlias
            )
        ], for: nostrAlias)

        // 1. Send confirmed READ on the `nostr_` account alias thread (awaiting NIP-01 OK).
        vm.privateConversationCoordinator.sendReadReceiptIfNeeded(
            to: messageID,
            senderPubKey: peerIdentity.publicKeyHex,
            from: myIdentity,
            in: nostrAlias
        )
        try #require(await TestHelpers.waitUntil({ pendingConfirmations.count == 1 }, timeout: TestConstants.settleTimeout))
        #expect(vm.hasHandledRead(messageID, in: nostrAlias))

        // 2. While in-flight, alias consolidates into the Noise-key thread via `carryReadRecords`.
        //    The migrated plain marker must stay excluded from persistence while still awaiting OK.
        vm.carryReadRecords(from: nostrAlias, to: stablePeerID)
        #expect(vm.hasHandledRead(messageID, in: stablePeerID))
        #expect(!vm.persistedSentReadReceipts.contains(messageID))

        // 3. Relay rejects -> BOTH the original scoped alias AND the migrated plain scope unmark cleanly.
        pendingConfirmations.removeFirst()(false)
        #expect(!vm.hasHandledRead(messageID, in: nostrAlias))
        #expect(!vm.hasHandledRead(messageID, in: stablePeerID))
        #expect(!vm.pendingConfirmedPlainReadReceipts.contains(messageID))
    }

    @Test("Courier private message routes DELIVERED ACK via live Nostr when off-mesh and records pending ACK when offline")
    @MainActor
    func courierPrivateMessageRoutesDeliveredAckViaNostrOrTracksPendingAck() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let myIdentity = try NostrIdentity.generate()
        let peerIdentity = try NostrIdentity.generate()
        _ = try idBridge.importNostrIdentity(myIdentity)

        let peerKey = Data(repeating: 0x6D, count: 32)
        let stablePeerID = PeerID(hexData: peerKey)
        let relaySubject = CurrentValueSubject<Bool, Never>(true)
        var nostrAckCount = 0

        let nostr = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { myIdentity },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in
                    nostrAckCount += 1
                    completion(true)
                },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            nostrTransport: nostr
        )
        _ = vm.nostrPeerRouteStore.upsert(
            noisePublicKey: peerKey,
            nostrPubkey: peerIdentity.npub,
            nickname: "lulu",
            authenticatedOverNoise: true
        )
        vm.syncDirectNostrRoutes()
        #expect(await TestHelpers.waitUntil({ nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))

        // 1. Courier envelope opens while off-mesh with Nostr live -> DELIVERED ACK goes over Nostr.
        let payload1 = try #require(PrivateMessagePacket(messageID: "courier-online-1", content: "hi via courier").encode())
        vm.didReceiveTransportEvent(.noisePayloadReceived(
            peerID: stablePeerID,
            type: .privateMessage,
            payload: payload1,
            timestamp: Date()
        ))
        #expect(await TestHelpers.waitUntil({ nostrAckCount == 1 }, timeout: TestConstants.settleTimeout))
        #expect(!vm.hasPendingPushHandoffAck("courier-online-1"))

        // 2. Courier envelope opens while completely offline -> records pending ACK for later NIP-17 replay.
        relaySubject.send(false)
        #expect(await TestHelpers.waitUntil({ !nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))
        let payload2 = try #require(PrivateMessagePacket(messageID: "courier-offline-2", content: "hi offline").encode())
        vm.didReceiveTransportEvent(.noisePayloadReceived(
            peerID: stablePeerID,
            type: .privateMessage,
            payload: payload2,
            timestamp: Date()
        ))
        #expect(vm.hasPendingPushHandoffAck("courier-offline-2"))
    }

    @Test("A mesh DM from a live multi-hop peer is acknowledged over the mesh while Nostr is live")
    @MainActor
    func multiHopMeshMessageIsAcknowledgedOverMesh() async throws {
        let keychain = MockKeychain()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let myIdentity = try NostrIdentity.generate()
        let peerIdentity = try NostrIdentity.generate()
        _ = try idBridge.importNostrIdentity(myIdentity)

        let peerKey = Data(repeating: 0x6E, count: 32)
        let stablePeerID = PeerID(hexData: peerKey)
        let relaySubject = CurrentValueSubject<Bool, Never>(true)
        var nostrAckCount = 0
        let nostr = NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { myIdentity },
                registerPendingGiftWrap: { _ in },
                sendEvent: { _ in },
                sendEventImmediately: { _, completion in
                    nostrAckCount += 1
                    completion(true)
                },
                scheduleAfter: { _, action in action() },
                relayConnectivity: { relaySubject.eraseToAnyPublisher() }
            )
        )
        let mesh = MockTransport()
        let peerIDs: Set<PeerID> = [stablePeerID, stablePeerID.toShort()]
        mesh.reachablePeers = peerIDs
        mesh.securePeers = peerIDs
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: MockIdentityManager(keychain),
            transport: mesh,
            nostrTransport: nostr
        )
        _ = vm.nostrPeerRouteStore.upsert(
            noisePublicKey: peerKey,
            nostrPubkey: peerIdentity.npub,
            nickname: "lulu",
            authenticatedOverNoise: true
        )
        vm.syncDirectNostrRoutes()
        #expect(await TestHelpers.waitUntil({ nostr.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))

        func receive(_ messageID: String) throws {
            let payload = try #require(PrivateMessagePacket(messageID: messageID, content: "hi over mesh").encode())
            vm.didReceiveTransportEvent(.noisePayloadReceived(
                peerID: stablePeerID,
                type: .privateMessage,
                payload: payload,
                timestamp: Date()
            ))
        }

        try receive("multi-hop-1")
        #expect(mesh.sentDeliveryAcks.map(\.messageID) == ["multi-hop-1"])

        // The peer walks away and the mesh only retains them: Nostr takes over.
        // The one relay event below also proves that the first ACK made none.
        mesh.retainedPeers = peerIDs
        try receive("walked-away-2")
        #expect(await TestHelpers.waitUntil({ nostrAckCount > 0 }, timeout: TestConstants.settleTimeout))
        #expect(nostrAckCount == 1)
        #expect(mesh.sentDeliveryAcks.map(\.messageID) == ["multi-hop-1"])
    }
}

// MARK: - Mock Delivery Context

/// Lightweight stand-in for `ChatDeliveryContext` proving that
/// `ChatDeliveryCoordinator` is testable without constructing a
/// `ChatViewModel`: the delivery surface forwards to a real
/// `ConversationStore` (the coordinator is a thin mapper over store
/// intents), and assertions read store state.
@MainActor
private final class MockChatDeliveryContext: ChatDeliveryContext {
    let store = ConversationStore()
    var sentReadReceipts: Set<String> = []
    var isStartupPhase = false
    private(set) var markedDeliveredMessageIDs: [String] = []
    private(set) var peerBoundDeliveredMessages: [(messageID: String, peerIDs: Set<PeerID>)] = []
    private(set) var confirmedMediaMessageIDs: [String] = []

    @discardableResult
    func setDeliveryStatus(_ status: DeliveryStatus, forMessageID messageID: String) -> Bool {
        store.setDeliveryStatus(status, forMessageID: messageID)
    }

    @discardableResult
    func setDeliveryStatus(
        _ status: DeliveryStatus,
        forMessageID messageID: String,
        inDirectPeerAliases peerIDs: Set<PeerID>
    ) -> Bool {
        store.setDeliveryStatus(
            status,
            forMessageID: messageID,
            inDirectPeerAliases: peerIDs
        )
    }

    func deliveryStatus(forMessageID messageID: String) -> DeliveryStatus? {
        store.deliveryStatus(forMessageID: messageID)
    }

    func privateMessageIDs() -> Set<String> {
        store.directMessageIDs()
    }

    func pruneSentReadReceipts(keeping validMessageIDs: Set<String>) -> Int {
        let oldCount = sentReadReceipts.count
        sentReadReceipts = sentReadReceipts.intersection(validMessageIDs)
        return oldCount - sentReadReceipts.count
    }


    func markMessageDelivered(_ messageID: String) {
        markedDeliveredMessageIDs.append(messageID)
    }

    func markMessageDelivered(_ messageID: String, from peerIDs: Set<PeerID>) {
        peerBoundDeliveredMessages.append((messageID, peerIDs))
    }

    func confirmPrivateMediaDelivery(_ messageID: String) {
        confirmedMediaMessageIDs.append(messageID)
    }

    func isOutgoingPrivateMessage(_ messageID: String, toAny peerIDs: Set<PeerID>) -> Bool {
        peerIDs.contains { peerID in
            contextMessages(for: peerID).contains { message in
                message.id == messageID && message.senderPeerID == localPeerID
            }
        }
    }

    private let localPeerID = PeerID(str: "aabbccddeeff0011")

    private func contextMessages(for peerID: PeerID) -> [BitchatMessage] {
        store.conversationsByID[.directPeer(peerID)]?.messages ?? []
    }
}

@MainActor
private func makePrivateMessage(
    id: String,
    status: DeliveryStatus,
    timestamp: Date = Date()
) -> BitchatMessage {
    BitchatMessage(
        id: id,
        sender: "me",
        content: "Test message",
        timestamp: timestamp,
        isRelay: false,
        isPrivate: true,
        recipientNickname: "Peer",
        senderPeerID: PeerID(str: "aabbccddeeff0011"),
        deliveryStatus: status
    )
}

@MainActor
private func makePublicMessage(
    id: String,
    status: DeliveryStatus,
    timestamp: Date = Date()
) -> BitchatMessage {
    BitchatMessage(
        id: id,
        sender: "me",
        content: "Public message",
        timestamp: timestamp,
        isRelay: false,
        isPrivate: false,
        deliveryStatus: status
    )
}

// MARK: - Coordinator Tests Against Mock Context

/// Exercises `ChatDeliveryCoordinator` against `MockChatDeliveryContext` —
/// the exemplar for the narrow-dependency coordinator pattern. State is
/// seeded into and asserted against the mock's `ConversationStore`.
struct ChatDeliveryCoordinatorContextTests {

    @Test @MainActor
    func updateDeliveryStatus_updatesPrivateChatNotifiesAndMarksDelivered() async {
        let context = MockChatDeliveryContext()
        let coordinator = ChatDeliveryCoordinator(context: context)
        let peerID = PeerID(str: "0102030405060708")
        let messageID = "mock-msg-1"
        context.store.append(makePrivateMessage(id: messageID, status: .sent), to: .directPeer(peerID))

        let didUpdate = coordinator.updateMessageDeliveryStatus(
            messageID,
            status: .delivered(to: "Peer", at: Date())
        )

        #expect(didUpdate)
        #expect(isDelivered(context.store.conversation(for: .directPeer(peerID)).message(withID: messageID)?.deliveryStatus))
        #expect(context.markedDeliveredMessageIDs == [messageID])
    }

    @Test @MainActor
    func readReceipt_marksDeliveredAndUpgradesStatus() async {
        let context = MockChatDeliveryContext()
        let coordinator = ChatDeliveryCoordinator(context: context)
        let peerID = PeerID(str: "0102030405060708")
        let messageID = "mock-msg-2"
        context.store.append(
            makePrivateMessage(id: messageID, status: .delivered(to: "Peer", at: Date())),
            to: .directPeer(peerID)
        )

        coordinator.updateAcknowledgedMessageDeliveryStatus(
            messageID,
            status: .read(by: "Peer", at: Date()),
            from: [peerID]
        )

        #expect(isRead(coordinator.deliveryStatus(for: messageID)))
        #expect(context.markedDeliveredMessageIDs.isEmpty)
        #expect(context.peerBoundDeliveredMessages.count == 1)
        #expect(context.peerBoundDeliveredMessages[0].messageID == messageID)
        #expect(context.peerBoundDeliveredMessages[0].peerIDs == [peerID])
    }

    @Test @MainActor
    func authenticatedReceiptWithCollidingIDUpdatesOnlyAuthenticatedAliases() async {
        let context = MockChatDeliveryContext()
        let coordinator = ChatDeliveryCoordinator(context: context)
        let ephemeralPeerID = PeerID(str: "0102030405060708")
        let stablePeerID = PeerID(hexData: Data(repeating: 0x08, count: 32))
        let otherPeerID = PeerID(str: "1112131415161718")
        let messageID = "authenticated-receipt-collision"
        let mirroredMessage = makePrivateMessage(id: messageID, status: .sent)

        context.store.append(mirroredMessage, to: .directPeer(ephemeralPeerID))
        context.store.append(mirroredMessage, to: .directPeer(stablePeerID))
        context.store.append(
            makePrivateMessage(id: messageID, status: .sent),
            to: .directPeer(otherPeerID)
        )
        context.store.append(makePublicMessage(id: messageID, status: .sent), to: .mesh)

        let aliases: Set<PeerID> = [ephemeralPeerID, stablePeerID]
        let didUpdate = coordinator.updateAcknowledgedMessageDeliveryStatus(
            messageID,
            status: .delivered(to: "Peer", at: Date()),
            from: aliases
        )

        #expect(didUpdate)
        #expect(isDelivered(
            context.store.conversation(for: .directPeer(ephemeralPeerID))
                .message(withID: messageID)?.deliveryStatus
        ))
        #expect(isDelivered(
            context.store.conversation(for: .directPeer(stablePeerID))
                .message(withID: messageID)?.deliveryStatus
        ))
        #expect(isSent(
            context.store.conversation(for: .directPeer(otherPeerID))
                .message(withID: messageID)?.deliveryStatus
        ))
        #expect(isSent(
            context.store.conversation(for: .mesh)
                .message(withID: messageID)?.deliveryStatus
        ))
        #expect(context.peerBoundDeliveredMessages.count == 1)
        #expect(context.peerBoundDeliveredMessages[0].messageID == messageID)
        #expect(context.peerBoundDeliveredMessages[0].peerIDs == aliases)
    }

    @Test @MainActor
    func authenticatedReceiptRemainsScopedAfterPeerAliasMigration() async {
        let context = MockChatDeliveryContext()
        let coordinator = ChatDeliveryCoordinator(context: context)
        let ephemeralPeerID = PeerID(str: "2122232425262728")
        let stablePeerID = PeerID(hexData: Data(repeating: 0x28, count: 32))
        let otherPeerID = PeerID(str: "3132333435363738")
        let messageID = "authenticated-receipt-after-migration"

        context.store.append(
            makePrivateMessage(id: messageID, status: .sent),
            to: .directPeer(ephemeralPeerID)
        )
        context.store.append(
            makePrivateMessage(id: messageID, status: .sent),
            to: .directPeer(otherPeerID)
        )
        context.store.migrateConversation(
            from: .directPeer(ephemeralPeerID),
            to: .directPeer(stablePeerID)
        )

        let didUpdate = coordinator.updateAcknowledgedMessageDeliveryStatus(
            messageID,
            status: .read(by: "Peer", at: Date()),
            from: [ephemeralPeerID, stablePeerID]
        )

        #expect(didUpdate)
        #expect(context.store.conversationsByID[.directPeer(ephemeralPeerID)] == nil)
        #expect(isRead(
            context.store.conversation(for: .directPeer(stablePeerID))
                .message(withID: messageID)?.deliveryStatus
        ))
        #expect(isSent(
            context.store.conversation(for: .directPeer(otherPeerID))
                .message(withID: messageID)?.deliveryStatus
        ))
    }

    @Test @MainActor
    func receiptFromWrongPeerDoesNotUpdateOrTerminalizeOutgoingMessage() async {
        let context = MockChatDeliveryContext()
        let coordinator = ChatDeliveryCoordinator(context: context)
        let intendedPeer = PeerID(str: "0102030405060708")
        let otherPeer = PeerID(str: "1112131415161718")
        let messageID = "wrong-peer-receipt"
        context.store.append(
            makePrivateMessage(id: messageID, status: .sent),
            to: .directPeer(intendedPeer)
        )

        coordinator.updateAcknowledgedMessageDeliveryStatus(
            messageID,
            status: .read(by: "Other", at: Date()),
            from: [otherPeer]
        )

        #expect(isSent(coordinator.deliveryStatus(for: messageID)))
        // The router-side clear runs, but bound only to the wrong peer's own
        // aliases — a scoped no-op that cannot touch the intended peer's
        // retained copy. Status, media retry, and UI stay untouched.
        #expect(context.peerBoundDeliveredMessages.count == 1)
        #expect(context.peerBoundDeliveredMessages[0].messageID == messageID)
        #expect(context.peerBoundDeliveredMessages[0].peerIDs == [otherPeer])
        #expect(context.markedDeliveredMessageIDs.isEmpty)
        #expect(context.confirmedMediaMessageIDs.isEmpty)
    }

    @Test @MainActor
    func rejectedStaleReceiptDoesNotDowngradeStatusOrNotify() async {
        let context = MockChatDeliveryContext()
        let coordinator = ChatDeliveryCoordinator(context: context)
        let peerID = PeerID(str: "0102030405060708")
        let messageID = "stale-receipt"
        context.store.append(
            makePrivateMessage(
                id: messageID,
                status: .read(by: "Peer", at: Date())
            ),
            to: .directPeer(peerID)
        )

        let didUpdate = coordinator.updateAcknowledgedMessageDeliveryStatus(
            messageID,
            status: .delivered(to: "Peer", at: Date()),
            from: [peerID]
        )

        #expect(!didUpdate)
        #expect(isRead(coordinator.deliveryStatus(for: messageID)))
        // The peer-scoped router clear re-runs (idempotent: the earlier read
        // receipt already emptied this peer's retained copy), but the stale
        // delivered ack must not downgrade the read status or release media.
        #expect(context.peerBoundDeliveredMessages.count == 1)
        #expect(context.peerBoundDeliveredMessages[0].peerIDs == [peerID])
        #expect(context.markedDeliveredMessageIDs.isEmpty)
        #expect(context.confirmedMediaMessageIDs.isEmpty)
    }

    @Test @MainActor
    func sentStatus_doesNotMarkDeliveredAndUnknownMessageDoesNotNotify() async {
        let context = MockChatDeliveryContext()
        let coordinator = ChatDeliveryCoordinator(context: context)
        context.store.append(makePublicMessage(id: "public-mock-1", status: .sending), to: .mesh)

        // .sent is not a confirmed receipt — must not reach markMessageDelivered.
        let didUpdate = coordinator.updateMessageDeliveryStatus("public-mock-1", status: .sent)
        #expect(didUpdate)
        #expect(isSent(context.store.conversation(for: .mesh).message(withID: "public-mock-1")?.deliveryStatus))
        #expect(context.markedDeliveredMessageIDs.isEmpty)

        // Unknown message: no state change.
        let didUpdateUnknown = coordinator.updateMessageDeliveryStatus("missing-msg", status: .sent)
        #expect(!didUpdateUnknown)
    }

    // The old positional `messageLocationIndex` could go stale when a late
    // arrival was inserted mid-array (count grew but indexed locations
    // shifted). The store's per-conversation ID index is reindexed inside the
    // same mutation, so staleness is structurally impossible — these tests
    // pin the equivalent behavior through the new path: after out-of-order
    // insertion, updates keyed by ID still land on the right messages.

    @Test @MainActor
    func middleInsertedMessage_isStillUpdatableByID() async {
        let context = MockChatDeliveryContext()
        let coordinator = ChatDeliveryCoordinator(context: context)
        context.store.append(
            makePublicMessage(id: "public-a", status: .sending, timestamp: Date(timeIntervalSince1970: 10)),
            to: .mesh
        )
        context.store.append(
            makePublicMessage(id: "public-b", status: .sending, timestamp: Date(timeIntervalSince1970: 30)),
            to: .mesh
        )

        #expect(coordinator.updateMessageDeliveryStatus("public-a", status: .sent))

        // Out-of-order arrival: the store inserts by timestamp, shifting the
        // tail's position.
        context.store.append(
            makePublicMessage(id: "public-mid", status: .sending, timestamp: Date(timeIntervalSince1970: 20)),
            to: .mesh
        )
        let mesh = context.store.conversation(for: .mesh)
        #expect(mesh.messages.map(\.id) == ["public-a", "public-mid", "public-b"])

        // Both the inserted message and the shifted tail stay updatable.
        #expect(coordinator.updateMessageDeliveryStatus("public-mid", status: .sent))
        #expect(isSent(mesh.message(withID: "public-mid")?.deliveryStatus))
        #expect(coordinator.updateMessageDeliveryStatus("public-b", status: .sent))
        #expect(isSent(mesh.message(withID: "public-b")?.deliveryStatus))
    }

    @Test @MainActor
    func middleInsertedPrivateMessage_isStillUpdatableByID() async {
        let context = MockChatDeliveryContext()
        let coordinator = ChatDeliveryCoordinator(context: context)
        let peerID = PeerID(str: "0102030405060708")
        let conversationID = ConversationID.directPeer(peerID)
        context.store.append(
            makePrivateMessage(id: "pm-a", status: .sending, timestamp: Date(timeIntervalSince1970: 10)),
            to: conversationID
        )
        context.store.append(
            makePrivateMessage(id: "pm-b", status: .sending, timestamp: Date(timeIntervalSince1970: 30)),
            to: conversationID
        )

        #expect(coordinator.updateMessageDeliveryStatus("pm-a", status: .sent))

        // A late arrival with an older timestamp lands mid-array.
        context.store.append(
            makePrivateMessage(id: "pm-mid", status: .sending, timestamp: Date(timeIntervalSince1970: 20)),
            to: conversationID
        )
        let chat = context.store.conversation(for: conversationID)
        #expect(chat.messages.map(\.id) == ["pm-a", "pm-mid", "pm-b"])

        #expect(coordinator.updateMessageDeliveryStatus("pm-mid", status: .sent))
        #expect(isSent(chat.message(withID: "pm-mid")?.deliveryStatus))
        #expect(coordinator.updateMessageDeliveryStatus("pm-b", status: .sent))
        #expect(isSent(chat.message(withID: "pm-b")?.deliveryStatus))
    }

    @Test @MainActor
    func mirroredPrivateCopies_bothReceiveDeliveryUpdate() async {
        let context = MockChatDeliveryContext()
        let coordinator = ChatDeliveryCoordinator(context: context)
        let stablePeerID = PeerID(str: String(repeating: "ab", count: 32))
        let ephemeralPeerID = PeerID(str: "0102030405060708")
        let messageID = "mirrored-mock-1"

        // Step 2's keying mirrors a private message into both the stable-key
        // and ephemeral-peer conversations (distinct copies here to prove
        // per-conversation application, not shared-reference aliasing).
        context.store.append(makePrivateMessage(id: messageID, status: .sent), to: .directPeer(stablePeerID))
        context.store.append(makePrivateMessage(id: messageID, status: .sent), to: .directPeer(ephemeralPeerID))

        let didUpdate = coordinator.updateMessageDeliveryStatus(
            messageID,
            status: .delivered(to: "Peer", at: Date())
        )

        #expect(didUpdate)
        #expect(isDelivered(context.store.conversation(for: .directPeer(stablePeerID)).message(withID: messageID)?.deliveryStatus))
        #expect(isDelivered(context.store.conversation(for: .directPeer(ephemeralPeerID)).message(withID: messageID)?.deliveryStatus))
        #expect(context.markedDeliveredMessageIDs == [messageID])
    }

    @Test @MainActor
    func cleanupOldReadReceipts_prunesReceiptsAgainstMockContext() async {
        let context = MockChatDeliveryContext()
        let coordinator = ChatDeliveryCoordinator(context: context)
        let peerID = PeerID(str: "0102030405060708")
        context.store.append(makePrivateMessage(id: "keep-receipt", status: .sent), to: .directPeer(peerID))
        context.sentReadReceipts = ["keep-receipt", "drop-receipt"]

        // Startup phase: cleanup must be a no-op.
        context.isStartupPhase = true
        coordinator.cleanupOldReadReceipts()
        #expect(context.sentReadReceipts == ["keep-receipt", "drop-receipt"])

        context.isStartupPhase = false
        coordinator.cleanupOldReadReceipts()
        #expect(context.sentReadReceipts == ["keep-receipt"])
    }
}

private func isSent(_ status: DeliveryStatus?) -> Bool {
    if case .sent = status { return true }
    return false
}

private func isDelivered(_ status: DeliveryStatus?) -> Bool {
    if case .delivered = status { return true }
    return false
}

private func isRead(_ status: DeliveryStatus?) -> Bool {
    if case .read = status { return true }
    return false
}
