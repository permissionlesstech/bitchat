//
// ChatLifecycleCoordinatorContextTests.swift
// bitchatTests
//
// Exercises `ChatLifecycleCoordinator` against a mock `ChatLifecycleContext`
// — proving the coordinator works without a `ChatViewModel`, following the
// `ChatDeliveryCoordinatorContextTests` /
// `ChatPrivateConversationCoordinatorContextTests` exemplars.
//
// Scope note: the GeoDM read pass, the favorites-backed mesh/Nostr
// read-receipt branch (favorites are injected through the context), message
// merging, DM screenshot notices, and lifecycle persistence flows are
// covered here. Screenshots are never announced to public channels.
//

import Testing
import Foundation
import BitFoundation
@testable import bitchat

// MARK: - Mock Context

/// Lightweight stand-in for `ChatLifecycleContext` proving that
/// `ChatLifecycleCoordinator` is testable without a `ChatViewModel`.
@MainActor
private final class MockChatLifecycleContext: ChatLifecycleContext {
    // Chat & receipt state
    var privateChats: [PeerID: [BitchatMessage]] = [:]

    func privateMessages(for peerID: PeerID) -> [BitchatMessage] {
        privateChats[peerID] ?? []
    }
    var unreadPrivateMessages: Set<PeerID> = []
    var selectedPrivateChatPeer: PeerID?
    var isAppActive = true
    var sendReadReceiptsEnabled = true
    var canSendGeohashReadReceipt = true
    var sentReadReceipts: Set<String> = []
    var nickname = "me"
    var myPeerID = PeerID(str: "0011223344556677")
    var activeChannel: ChannelID = .mesh
    var nostrKeyMapping: [PeerID: String] = [:]
    var geoDMGeohashByPeerID: [PeerID: String] = [:]
    var peerAliasesByPeerID: [PeerID: (noiseKeyPeerID: PeerID?, nostrPeerID: PeerID?)] = [:]
    private(set) var ownerLevelReadPasses: [PeerID] = []
    private(set) var managerReadMarks: [PeerID] = []

    func geohashForGeoDM(_ peerID: PeerID) -> String? {
        geoDMGeohashByPeerID[peerID]
    }

    func peerUnreadAliases(for peerID: PeerID) -> (noiseKeyPeerID: PeerID?, nostrPeerID: PeerID?) {
        peerAliasesByPeerID[peerID] ?? (nil, nil)
    }

    // Conversation store intents
    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool {
        var chat = privateChats[peerID] ?? []
        guard !chat.contains(where: { $0.id == message.id }) else { return false }
        let index = chat.firstIndex(where: { $0.timestamp > message.timestamp }) ?? chat.count
        chat.insert(message, at: index)
        privateChats[peerID] = chat
        return true
    }

    func markPrivateChatRead(_ peerID: PeerID) {
        unreadPrivateMessages.remove(peerID)
    }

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

    func markPrivateMessagesAsRead(from peerID: PeerID) {
        ownerLevelReadPasses.append(peerID)
    }

    func markChatAsRead(from peerID: PeerID) {
        managerReadMarks.append(peerID)
    }

    // Scheduled work runs synchronously by default so tests never poll wall-clock queues.
    private(set) var scheduledDelays: [TimeInterval] = []
    var deferScheduledWork: ((@escaping @MainActor () -> Void) -> Void)?
    func scheduleOnMainAfter(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) {
        scheduledDelays.append(delay)
        if let deferScheduledWork {
            deferScheduledWork(work)
        } else {
            work()
        }
    }

    // Peers & sessions
    var nicknamesByPeerID: [PeerID: String] = [:]
    var peersByID: [PeerID: BitchatPeer] = [:]
    var noiseSessionStates: [PeerID: LazyHandshakeState] = [:]
    var blockedPeerIDs: Set<PeerID> = []
    var blockedNostrPubkeysLowercased: Set<String> = []
    private(set) var stopMeshServicesCount = 0
    private(set) var refreshBluetoothStateCount = 0

    func peerNickname(for peerID: PeerID) -> String? { nicknamesByPeerID[peerID] }
    func unifiedPeer(for peerID: PeerID) -> BitchatPeer? { peersByID[peerID] }
    func noiseSessionState(for peerID: PeerID) -> LazyHandshakeState {
        noiseSessionStates[peerID] ?? .none
    }
    func isPeerBlocked(_ peerID: PeerID) -> Bool { blockedPeerIDs.contains(peerID) }
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool {
        blockedNostrPubkeysLowercased.contains(pubkeyHexLowercased.lowercased())
    }
    func stopMeshServices() { stopMeshServicesCount += 1 }
    func refreshBluetoothState() { refreshBluetoothStateCount += 1 }

    // Routing & receipts
    private(set) var routedPrivateMessages: [(content: String, peerID: PeerID, recipientNickname: String)] = []
    private(set) var routedReadReceipts: [(messageID: String, peerID: PeerID)] = []
    private(set) var geoReadReceipts: [(messageID: String, recipientHex: String)] = []
    private(set) var accountReadReceipts: [(messageID: String, recipientHex: String)] = []
    var sendAccountReadReceiptResult = true

    func routePrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String) {
        routedPrivateMessages.append((content, peerID, recipientNickname))
    }

    var routeReadReceiptResult = true
    func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool {
        routedReadReceipts.append((receipt.originalMessageID, peerID))
        return routeReadReceiptResult
    }

    func sendGeohashReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity) {
        geoReadReceipts.append((messageID, recipientHex))
    }

    func sendAccountReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, in peerID: PeerID) -> Bool {
        guard canSendGeohashReadReceipt, sendAccountReadReceiptResult else { return false }
        accountReadReceipts.append((messageID, recipientHex))
        return true
    }

    // Nostr & geohash
    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity { Self.dummyIdentity }

    // Identity persistence
    private(set) var forceSaveIdentityCount = 0
    private(set) var verifyIdentityKeyExistsCount = 0

    func forceSaveIdentity() { forceSaveIdentityCount += 1 }

    @discardableResult
    func verifyIdentityKeyExists() -> Bool {
        verifyIdentityKeyExistsCount += 1
        return true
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
private func makePrivateMessage(
    id: String,
    sender: String = "alice",
    timestamp: Date = Date(),
    senderPeerID: PeerID? = nil,
    isRelay: Bool = false,
    deliveryStatus: DeliveryStatus? = nil
) -> BitchatMessage {
    BitchatMessage(
        id: id,
        sender: sender,
        content: "hello",
        timestamp: timestamp,
        isRelay: isRelay,
        isPrivate: true,
        recipientNickname: "me",
        senderPeerID: senderPeerID,
        deliveryStatus: deliveryStatus
    )
}

// MARK: - Coordinator Tests Against Mock Context

/// Exercises `ChatLifecycleCoordinator` against `MockChatLifecycleContext`
/// with no `ChatViewModel`.
struct ChatLifecycleCoordinatorContextTests {

    @Test @MainActor
    func getPrivateChatMessages_mergesEphemeralAndStableKeepingBestStatus() async {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        let noiseKey = Data(repeating: 0xAB, count: 32)
        let stablePeerID = PeerID(hexData: noiseKey)
        context.peersByID[peerID] = BitchatPeer(peerID: peerID, noisePublicKey: noiseKey, nickname: "alice")

        let t1 = Date(timeIntervalSince1970: 1)
        let t2 = Date(timeIntervalSince1970: 2)
        // Same message under both keys: the read copy must win over sent.
        context.privateChats[peerID] = [
            makePrivateMessage(id: "m1", timestamp: t1, deliveryStatus: .sent),
            makePrivateMessage(id: "m2", timestamp: t2)
        ]
        context.privateChats[stablePeerID] = [
            makePrivateMessage(id: "m1", timestamp: t1, deliveryStatus: .read(by: "alice", at: t2))
        ]

        let merged = coordinator.getPrivateChatMessages(for: peerID)
        #expect(merged.map(\.id) == ["m1", "m2"])
        if case .read? = merged.first?.deliveryStatus {
        } else {
            Issue.record("expected the .read copy of m1 to win the merge")
        }
    }

    @Test @MainActor
    func markPrivateMessagesAsRead_geoDM_sendsReadReceiptsOnce() async {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let convKey = PeerID(nostr_: "feedface00112233")
        let recipientHex = "feedface00112233"
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        context.nostrKeyMapping[convKey] = recipientHex
        context.markReadReceiptSent("already-acked", in: convKey)
        context.privateChats[convKey] = [
            makePrivateMessage(id: "m1", senderPeerID: convKey),
            makePrivateMessage(id: "already-acked", senderPeerID: convKey),
            makePrivateMessage(id: "relay", senderPeerID: convKey, isRelay: true),
            makePrivateMessage(id: "mine", sender: "me", senderPeerID: context.myPeerID)
        ]

        // The open location channel never signs for a thread it does not own.
        coordinator.markPrivateMessagesAsRead(from: convKey)
        #expect(context.geoReadReceipts.isEmpty)
        #expect(!context.sentReadReceipts.contains("m1"))

        context.geoDMGeohashByPeerID[convKey] = "u4pruy"
        coordinator.markPrivateMessagesAsRead(from: convKey)

        #expect(context.managerReadMarks == [convKey, convKey])
        // Only the peer's own un-acked, non-relay message gets a READ.
        #expect(context.geoReadReceipts.map(\.messageID) == ["m1"])
        #expect(context.geoReadReceipts.first?.recipientHex == recipientHex)
        #expect(context.hasHandledRead("m1", in: convKey))
        // A `nostr_` thread keeps its own read records.
        #expect(context.scopedReadReceipts.contains(ScopedReadReceipt(threadID: convKey.id, messageID: "m1")))
        #expect(context.sentReadReceipts.isEmpty)

        // Second pass: nothing new to send.
        coordinator.markPrivateMessagesAsRead(from: convKey)
        #expect(context.geoReadReceipts.count == 1)
    }

    @Test @MainActor
    func handleScreenshotCaptured_privateChat_echoesOnlyWhenPeerWasNotified() async {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        context.selectedPrivateChatPeer = peerID
        context.nicknamesByPeerID[peerID] = "alice"

        // No established session: nothing goes out, so nothing is echoed —
        // a local "you took a screenshot" would imply the peer was told.
        coordinator.handleScreenshotCaptured()
        #expect(context.routedPrivateMessages.isEmpty)
        #expect(context.privateChats.isEmpty)

        // Established session: the peer is notified and the echo appears.
        context.noiseSessionStates[peerID] = .established
        coordinator.handleScreenshotCaptured()
        #expect(context.routedPrivateMessages.count == 1)
        #expect(context.routedPrivateMessages.first?.content == "* me took a screenshot *")
        #expect(context.routedPrivateMessages.first?.recipientNickname == "alice")
        #expect(context.privateChats[peerID]?.map(\.content) == ["you took a screenshot"])
        #expect(context.privateChats[peerID]?.first?.sender == "system")
    }

    @Test @MainActor
    func handleScreenshotCaptured_debouncesRapidDuplicateNotificationsPerPeer() {
        let context = MockChatLifecycleContext()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        let coordinator = ChatLifecycleCoordinator(context: context, now: { currentTime })
        let peerA = PeerID(str: "1122334455667788")
        let peerB = PeerID(str: "99aabbccddeeff00")
        context.selectedPrivateChatPeer = peerA
        context.nicknamesByPeerID[peerA] = "alice"
        context.nicknamesByPeerID[peerB] = "bob"
        context.noiseSessionStates[peerA] = .established
        context.noiseSessionStates[peerB] = .established

        // Two rapid triggers within the debounce window send only one notice for peerA.
        coordinator.handleScreenshotCaptured()
        currentTime = currentTime.addingTimeInterval(0.2)
        coordinator.handleScreenshotCaptured()

        #expect(context.routedPrivateMessages.count == 1)
        #expect(context.privateChats[peerA]?.count == 1)

        // Switching to peerB within peerA's cooldown window still sends immediately
        // for peerB (per-peer isolation).
        currentTime = currentTime.addingTimeInterval(0.8) // t + 1.0s
        context.selectedPrivateChatPeer = peerB
        coordinator.handleScreenshotCaptured()
        #expect(context.routedPrivateMessages.count == 2)
        #expect(context.privateChats[peerB]?.count == 1)

        // At t + 1.6s, peerA's 1.5s window has expired while peerB's (0.6s old) is still
        // active: partial-expiry pruning evicts peerA without clearing peerB's cooldown.
        currentTime = currentTime.addingTimeInterval(0.6) // t + 1.6s
        coordinator.handleScreenshotCaptured()
        #expect(context.routedPrivateMessages.count == 2)
        #expect(context.privateChats[peerB]?.count == 1)

        context.selectedPrivateChatPeer = peerA
        coordinator.handleScreenshotCaptured()
        #expect(context.routedPrivateMessages.count == 3)
        #expect(context.privateChats[peerA]?.count == 2)

        // Backward wall-clock step does not wedge the debounce window, and re-arms
        // the 1.5s cooldown at the stepped-back timestamp.
        currentTime = currentTime.addingTimeInterval(-60)
        coordinator.handleScreenshotCaptured()
        #expect(context.routedPrivateMessages.count == 4)
        #expect(context.privateChats[peerA]?.count == 3)

        currentTime = currentTime.addingTimeInterval(0.2)
        coordinator.handleScreenshotCaptured()
        #expect(context.routedPrivateMessages.count == 4)

        currentTime = currentTime.addingTimeInterval(ChatLifecycleCoordinator.screenshotDebounceSeconds)
        coordinator.handleScreenshotCaptured()
        #expect(context.routedPrivateMessages.count == 5)
        #expect(context.privateChats[peerA]?.count == 4)
    }

    @Test @MainActor
    func resetForPanic_clearsScreenshotDebounceAndPendingActiveReadPass() {
        let context = MockChatLifecycleContext()
        let fixedTime = Date(timeIntervalSince1970: 1_700_000_000)
        let coordinator = ChatLifecycleCoordinator(context: context, now: { fixedTime })
        let peerID = PeerID(hexData: Data(repeating: 0xAA, count: 32))
        var deferredWork: [@MainActor () -> Void] = []
        context.selectedPrivateChatPeer = peerID
        context.nicknamesByPeerID[peerID] = "alice"
        context.noiseSessionStates[peerID] = .established
        context.deferScheduledWork = { deferredWork.append($0) }

        coordinator.handleScreenshotCaptured()
        #expect(context.routedPrivateMessages.count == 1)

        coordinator.handleDidBecomeActive()
        #expect(deferredWork.count == 1)

        // Panic reset drops both the screenshot cooldown entry and any queued
        // delayed read pass before its 0.2s timer fires.
        coordinator.resetForPanic()

        deferredWork.removeFirst()()
        #expect(context.ownerLevelReadPasses.isEmpty)

        // Same frozen timestamp sends immediately because the pre-wipe peer
        // entry was removed from RAM.
        coordinator.handleScreenshotCaptured()
        #expect(context.routedPrivateMessages.count == 2)

        // Activating with no selected private chat also fences any earlier
        // delayed read pass even if the user re-selects `peerID` before the
        // old timer callback runs.
        coordinator.handleDidBecomeActive()
        #expect(deferredWork.count == 1)
        context.selectedPrivateChatPeer = nil
        coordinator.handleDidBecomeActive()
        context.selectedPrivateChatPeer = peerID
        deferredWork.removeFirst()()
        #expect(context.ownerLevelReadPasses.isEmpty)
    }

    @Test @MainActor
    func handleScreenshotCaptured_publicChannel_staysSilent() async {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)

        // No DM selected: screenshots must never announce presence to a
        // public channel (mesh broadcast or Nostr relays).
        coordinator.handleScreenshotCaptured()

        #expect(context.routedPrivateMessages.isEmpty)
        #expect(context.privateChats.isEmpty)
    }

    @Test @MainActor
    func lifecycleEvents_persistIdentityAndScheduleReadPasses() async {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)

        coordinator.applicationWillTerminate()
        #expect(context.stopMeshServicesCount == 1)
        #expect(context.forceSaveIdentityCount == 1)
        #expect(context.verifyIdentityKeyExistsCount == 1)

        // Becoming active with no open chat only refreshes Bluetooth state.
        coordinator.handleDidBecomeActive()
        #expect(context.refreshBluetoothStateCount == 1)
        #expect(context.managerReadMarks.isEmpty)

        // With an open chat the read pass runs immediately (manager-level) and
        // a delayed owner-level pass is scheduled.
        let peerID = PeerID(nostr_: "feedface00112233")
        context.selectedPrivateChatPeer = peerID
        coordinator.handleDidBecomeActive()
        #expect(context.refreshBluetoothStateCount == 2)
        #expect(context.managerReadMarks == [peerID])

        // The mock executes scheduled work synchronously, so the delayed
        // owner-level pass has already run - no wall-clock polling.
        #expect(context.scheduledDelays == [TransportConfig.uiAnimationMediumSeconds])
        #expect(context.ownerLevelReadPasses == [peerID])
    }
    @Test(arguments: [false, true]) @MainActor
    func markPrivateMessagesAsRead_keyAliasesRetryAndDeduplicate(useShortConversation: Bool) {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let key = Data(repeating: 0xCC, count: 32)
        let fullID = PeerID(hexData: key)
        let shortID = fullID.toShort()
        let otherID = PeerID(hexData: Data(repeating: 0xDD, count: 32)).toShort()
        let conversationID = useShortConversation ? shortID : fullID
        if useShortConversation {
            context.peersByID[shortID] = BitchatPeer(peerID: shortID, noisePublicKey: key, nickname: "bob")
        }
        context.privateChats[conversationID] = [
            makePrivateMessage(id: "mesh", senderPeerID: shortID),
            makePrivateMessage(id: "courier", senderPeerID: fullID),
            makePrivateMessage(id: "other", senderPeerID: otherID),
            makePrivateMessage(id: "self", senderPeerID: context.myPeerID),
            makePrivateMessage(id: "relay", senderPeerID: shortID, isRelay: true),
            makePrivateMessage(id: "missing")
        ]
        context.routeReadReceiptResult = false
        coordinator.markPrivateMessagesAsRead(from: conversationID)
        #expect(context.sentReadReceipts.isEmpty)
        #expect(Set(context.routedReadReceipts.map(\.messageID)) == ["mesh", "courier"])

        context.routeReadReceiptResult = true
        coordinator.markPrivateMessagesAsRead(from: conversationID)
        #expect(context.sentReadReceipts == ["mesh", "courier"])
        #expect(context.routedReadReceipts.count == 4)
        #expect(context.routedReadReceipts.allSatisfy { $0.peerID == conversationID })
        coordinator.markPrivateMessagesAsRead(from: conversationID)
        #expect(context.routedReadReceipts.count == 4)
    }

    @Test @MainActor
    func markPrivateMessagesAsRead_routesReceiptsForStableNoiseKeyPeers() {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let noiseKey = Data(repeating: 0xAB, count: 32)
        let peerID = PeerID(hexData: noiseKey)
        context.privateChats[peerID] = [
            makePrivateMessage(id: "in-1", senderPeerID: peerID),
            makePrivateMessage(id: "in-relay", senderPeerID: peerID, isRelay: true)
        ]

        coordinator.markPrivateMessagesAsRead(from: peerID)

        // READ receipts route for non-relay inbound messages and record as sent.
        #expect(context.managerReadMarks == [peerID])
        #expect(context.routedReadReceipts.map(\.messageID) == ["in-1"])
        #expect(context.routedReadReceipts.map(\.peerID) == [peerID])
        #expect(context.sentReadReceipts.contains("in-1"))

        let otherKey = Data(repeating: 0xCD, count: 32)
        let otherPeer = PeerID(hexData: otherKey)
        context.privateChats[otherPeer] = [makePrivateMessage(id: "in-2", senderPeerID: otherPeer)]
        coordinator.markPrivateMessagesAsRead(from: otherPeer)
        #expect(context.routedReadReceipts.map(\.messageID) == ["in-1", "in-2"])
        #expect(context.sentReadReceipts.contains("in-2"))
    }

    @Test @MainActor
    func markPrivateMessagesAsRead_respectsSendReadReceiptsDisabledAndInactiveApp() {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        context.privateChats[peerID] = [makePrivateMessage(id: "in-1", senderPeerID: peerID)]

        // Inactive app: clears unread via manager, emits no read receipts.
        context.isAppActive = false
        coordinator.markPrivateMessagesAsRead(from: peerID)
        #expect(context.managerReadMarks == [peerID])
        #expect(context.routedReadReceipts.isEmpty)
        #expect(context.sentReadReceipts.isEmpty)

        // Active app, read receipts disabled: emits nothing, but records the
        // read as handled so turning receipts on later never sends it.
        context.isAppActive = true
        context.sendReadReceiptsEnabled = false
        coordinator.markPrivateMessagesAsRead(from: peerID)
        #expect(context.routedReadReceipts.isEmpty)
        #expect(context.sentReadReceipts == ["in-1"])
        #expect(context.withheldReadReceipts == ["in-1"])

        // Re-enabled: the withheld read stays silent; only a new read emits.
        context.sendReadReceiptsEnabled = true
        coordinator.markPrivateMessagesAsRead(from: peerID)
        #expect(context.routedReadReceipts.isEmpty)
        context.privateChats[peerID]?.append(makePrivateMessage(id: "in-2", senderPeerID: peerID))
        coordinator.markPrivateMessagesAsRead(from: peerID)
        #expect(context.routedReadReceipts.map(\.messageID) == ["in-2"])
        #expect(context.sentReadReceipts == ["in-1", "in-2"])
        #expect(context.withheldReadReceipts == ["in-1"])
    }

    @Test @MainActor
    func readReceiptUsesAccountRouteEvenWhileViewingALocationChannel() throws {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let pubkey = try NostrIdentity.generate().publicKeyHex
        let peerID = PeerID(nostr_: pubkey)
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        context.nostrKeyMapping[peerID] = pubkey
        context.privateChats[peerID] = [makePrivateMessage(id: "account-dm", senderPeerID: peerID)]
        NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: pubkey)

        coordinator.markPrivateMessagesAsRead(from: peerID)
        #expect(context.routedReadReceipts.map(\.messageID) == ["account-dm"])
        #expect(context.routedReadReceipts.map(\.peerID) == [peerID])
        #expect(context.geoReadReceipts.isEmpty)
    }

    @Test @MainActor
    func markPrivateMessagesAsRead_geoDM_usesBoundGeohashAndNeverFallsThroughToBLE() {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let convKey = PeerID(nostr_: "feedface00112233")
        let recipientHex = "feedface00112233"
        context.nostrKeyMapping[convKey] = recipientHex
        context.privateChats[convKey] = [makePrivateMessage(id: "geo-1", senderPeerID: convKey)]

        // Active channel is .mesh and no geohash bound yet: must NEVER fall through
        // into the BLE/favorite router path.
        context.activeChannel = .mesh
        coordinator.markPrivateMessagesAsRead(from: convKey)
        #expect(context.routedReadReceipts.isEmpty)
        #expect(context.geoReadReceipts.isEmpty)
        #expect(context.sentReadReceipts.isEmpty)
        #expect(context.scopedReadReceipts.isEmpty)

        // Bound geohash succeeds even while activeChannel is .mesh, unless
        // network activation disallows sending.
        context.geoDMGeohashByPeerID[convKey] = "u4pruy"
        context.canSendGeohashReadReceipt = false
        coordinator.markPrivateMessagesAsRead(from: convKey)
        #expect(context.geoReadReceipts.isEmpty)
        #expect(context.scopedReadReceipts.isEmpty)

        context.canSendGeohashReadReceipt = true
        coordinator.markPrivateMessagesAsRead(from: convKey)
        #expect(context.geoReadReceipts.map(\.messageID) == ["geo-1"])
        #expect(context.routedReadReceipts.isEmpty)
        // The READ is recorded for this thread only.
        #expect(context.scopedReadReceipts == [ScopedReadReceipt(threadID: convKey.id, messageID: "geo-1")])
        #expect(context.sentReadReceipts.isEmpty)
    }

    /// A thread's read records do not depend on its current mode: after an
    /// account thread later gets a geohash, a message read before is still
    /// read, so no second READ goes out for it from another key.
    @Test @MainActor
    func markPrivateMessagesAsRead_threadKeepsReadRecordsWhenItGetsAGeohash() {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let senderHex = String(repeating: "c7", count: 32)
        let thread = PeerID(nostr_: senderHex)
        context.nostrKeyMapping[thread] = senderHex
        NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: senderHex)
        context.privateChats[thread] = [makePrivateMessage(id: "m1", senderPeerID: thread)]

        coordinator.markPrivateMessagesAsRead(from: thread)
        #expect(context.routedReadReceipts.map(\.messageID) == ["m1"])

        context.geoDMGeohashByPeerID[thread] = "u4pruy"
        context.privateChats[thread]?.append(makePrivateMessage(id: "m2", senderPeerID: thread))
        coordinator.markPrivateMessagesAsRead(from: thread)
        #expect(context.geoReadReceipts.map(\.messageID) == ["m2"])
        #expect(context.routedReadReceipts.count == 1)
    }

    /// The same message ID in two location threads (two location keys) and
    /// in an account Nostr thread is three separate reads: reading one
    /// thread must not use up the READ of the others.
    @Test @MainActor
    func markPrivateMessagesAsRead_sameIDInOtherIdentityThreads_sendsEachRead() {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let firstLocationHex = String(repeating: "a1", count: 32)
        let secondLocationHex = String(repeating: "b2", count: 32)
        let accountHex = String(repeating: "d4", count: 32)
        let firstLocation = PeerID(nostr_: firstLocationHex)
        let secondLocation = PeerID(nostr_: secondLocationHex)
        let account = PeerID(nostr_: accountHex)
        context.nostrKeyMapping = [firstLocation: firstLocationHex, secondLocation: secondLocationHex, account: accountHex]
        context.geoDMGeohashByPeerID = [firstLocation: "u4pruy", secondLocation: "9q8yy"]
        NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: accountHex)
        for thread in [firstLocation, secondLocation, account] {
            context.privateChats[thread] = [makePrivateMessage(id: "same-id", senderPeerID: thread)]
        }

        coordinator.markPrivateMessagesAsRead(from: firstLocation)
        coordinator.markPrivateMessagesAsRead(from: secondLocation)
        coordinator.markPrivateMessagesAsRead(from: account)

        #expect(context.geoReadReceipts.map(\.recipientHex) == [firstLocationHex, secondLocationHex])
        #expect(context.routedReadReceipts.map(\.peerID) == [account])
        #expect(context.scopedReadReceipts == [
            ScopedReadReceipt(threadID: firstLocation.id, messageID: "same-id"),
            ScopedReadReceipt(threadID: secondLocation.id, messageID: "same-id"),
            ScopedReadReceipt(threadID: account.id, messageID: "same-id")
        ])

        // Reading again sends nothing new.
        coordinator.markPrivateMessagesAsRead(from: firstLocation)
        coordinator.markPrivateMessagesAsRead(from: account)
        #expect(context.geoReadReceipts.count == 2)
        #expect(context.routedReadReceipts.count == 1)
    }

    @Test @MainActor
    func markPrivateMessagesAsRead_geoDM_recordsWithheldReadWhenReceiptsOff() {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let convKey = PeerID(nostr_: "feedface00112233")
        context.nostrKeyMapping[convKey] = "feedface00112233"
        context.geoDMGeohashByPeerID[convKey] = "u4pruy"
        context.privateChats[convKey] = [makePrivateMessage(id: "geo-1", senderPeerID: convKey)]

        // Receipts off: no READ, but the read is recorded as handled.
        context.sendReadReceiptsEnabled = false
        coordinator.markPrivateMessagesAsRead(from: convKey)
        #expect(context.geoReadReceipts.isEmpty)
        let record = ScopedReadReceipt(threadID: convKey.id, messageID: "geo-1")
        #expect(context.scopedReadReceipts == [record])
        #expect(context.scopedWithheldReadReceipts == [record])
        #expect(context.sentReadReceipts.isEmpty)

        // Re-enabled: the withheld read stays silent; only a new read emits.
        context.sendReadReceiptsEnabled = true
        context.privateChats[convKey]?.append(makePrivateMessage(id: "geo-2", senderPeerID: convKey))
        coordinator.markPrivateMessagesAsRead(from: convKey)
        #expect(context.geoReadReceipts.map(\.messageID) == ["geo-2"])
        #expect(context.routedReadReceipts.isEmpty)
    }

    @Test @MainActor
    func handleDidBecomeActive_delayedPassGuardsActiveStateAndSelection() {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let peerA = PeerID(str: "1111111111111111")
        let peerB = PeerID(str: "2222222222222222")
        var deferredWork: [@MainActor () -> Void] = []
        context.selectedPrivateChatPeer = peerA
        context.deferScheduledWork = { deferredWork.append($0) }

        coordinator.handleDidBecomeActive()
        #expect(deferredWork.count == 1)

        // Switching away before the delayed pass fires suppresses the stale pass.
        context.selectedPrivateChatPeer = peerB
        deferredWork.removeFirst()()
        #expect(context.ownerLevelReadPasses.isEmpty)

        // Backgrounding before the delayed pass fires also suppresses it.
        context.selectedPrivateChatPeer = peerA
        coordinator.handleDidBecomeActive()
        context.isAppActive = false
        deferredWork.removeFirst()()
        #expect(context.ownerLevelReadPasses.isEmpty)
    }

    @Test @MainActor
    func handleDidBecomeActive_groupChatClearsUnreadWithoutSchedulingRetry() {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let groupPeerID = PeerID(groupID: Data((0..<16).map(UInt8.init)))
        context.selectedPrivateChatPeer = groupPeerID

        coordinator.handleDidBecomeActive()

        #expect(context.managerReadMarks == [groupPeerID])
        #expect(context.scheduledDelays.isEmpty)
        #expect(context.routedReadReceipts.isEmpty)
        #expect(context.geoReadReceipts.isEmpty)
    }

    @Test @MainActor
    func markPrivateMessagesAsRead_clearsAccountNostrAliasUnreadAndIsolatesGeoDM() {
        let context = MockChatLifecycleContext()
        let coordinator = ChatLifecycleCoordinator(context: context)
        let noiseKey = Data((10..<42).map(UInt8.init))
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        let noisePrefixedPeerID = PeerID(str: "noise:\(stablePeerID.id)")
        let nostrHex = String(repeating: "ab", count: 32)
        let nostrAlias = PeerID(nostr_: nostrHex)
        let unrelatedGeoDM = PeerID(nostr_: String(repeating: "cd", count: 32))

        context.peerAliasesByPeerID[stablePeerID] = (stablePeerID, nostrAlias)
        context.unreadPrivateMessages = [stablePeerID, nostrAlias, unrelatedGeoDM]
        context.privateChats[nostrAlias] = [
            makePrivateMessage(id: "nostr-msg-1", sender: "alice", senderPeerID: nostrAlias)
        ]

        coordinator.markPrivateMessagesAsRead(from: stablePeerID)

        #expect(!context.unreadPrivateMessages.contains(nostrAlias))
        #expect(context.unreadPrivateMessages.contains(unrelatedGeoDM))
        #expect(context.routedReadReceipts.map(\.messageID) == ["nostr-msg-1"])
        // A row of the not yet folded Nostr alias keeps that thread's READ scope.
        #expect(context.hasHandledRead("nostr-msg-1", in: nostrAlias))
        #expect(!context.hasHandledRead("nostr-msg-1", in: stablePeerID))
        #expect(!context.sentReadReceipts.contains("nostr-msg-1"))

        // Offline 16-hex short ID (no unifiedPeer) still clears 64-hex and nostr_ unread and reads messages.
        context.peerAliasesByPeerID[shortPeerID] = (stablePeerID, nostrAlias)
        context.unreadPrivateMessages = [stablePeerID, nostrAlias, unrelatedGeoDM]
        context.privateChats[stablePeerID] = [
            makePrivateMessage(id: "stable-msg-1", sender: "alice", senderPeerID: stablePeerID)
        ]
        coordinator.markPrivateMessagesAsRead(from: shortPeerID)
        #expect(!context.unreadPrivateMessages.contains(stablePeerID))
        #expect(!context.unreadPrivateMessages.contains(nostrAlias))
        #expect(context.unreadPrivateMessages.contains(unrelatedGeoDM))
        #expect(context.sentReadReceipts.contains("stable-msg-1"))

        // `noise:<64hex>` clears unprefixed 64-hex, 16-hex short, and nostr_ aliases,
        // and routes read receipts to the unprefixed canonical Noise-key peer ID.
        context.peerAliasesByPeerID[noisePrefixedPeerID] = (stablePeerID, nostrAlias)
        context.unreadPrivateMessages = [stablePeerID, shortPeerID, nostrAlias, unrelatedGeoDM]
        context.privateChats[noisePrefixedPeerID] = [
            makePrivateMessage(id: "prefixed-msg-1", sender: "alice", senderPeerID: noisePrefixedPeerID)
        ]
        coordinator.markPrivateMessagesAsRead(from: noisePrefixedPeerID)
        #expect(!context.unreadPrivateMessages.contains(stablePeerID))
        #expect(!context.unreadPrivateMessages.contains(shortPeerID))
        #expect(!context.unreadPrivateMessages.contains(nostrAlias))
        #expect(context.unreadPrivateMessages.contains(unrelatedGeoDM))
        #expect(context.routedReadReceipts.last?.messageID == "prefixed-msg-1")
        #expect(context.routedReadReceipts.last?.peerID == stablePeerID)

        // Account-DM `nostr_<16hex>` with plaintext interop clears bound Noise/short unread without emitting receipts.
        let plaintextNostrHex = String(repeating: "7e", count: 32)
        let plaintextNostrAlias = PeerID(nostr_: plaintextNostrHex)
        NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: plaintextNostrHex)
        context.nostrKeyMapping[plaintextNostrAlias] = plaintextNostrHex
        context.peerAliasesByPeerID[plaintextNostrAlias] = (stablePeerID, plaintextNostrAlias)
        context.unreadPrivateMessages = [stablePeerID, shortPeerID, unrelatedGeoDM]
        context.privateChats[stablePeerID] = [
            makePrivateMessage(id: "plaintext-alias-msg", sender: "alice", senderPeerID: stablePeerID)
        ]
        coordinator.markPrivateMessagesAsRead(from: plaintextNostrAlias)
        #expect(!context.unreadPrivateMessages.contains(stablePeerID))
        #expect(!context.unreadPrivateMessages.contains(shortPeerID))
        #expect(context.unreadPrivateMessages.contains(unrelatedGeoDM))
        #expect(!context.sentReadReceipts.contains("plaintext-alias-msg"))
    }

    @Test @MainActor
    func markPrivateMessagesAsRead_fallsBackToRecipientlessAccountReadWhenDirectRouteUnavailable() {
        let context = MockChatLifecycleContext()
        context.routeReadReceiptResult = false
        let coordinator = ChatLifecycleCoordinator(context: context)

        let oneSidedNoiseKey = Data((50..<82).map(UInt8.init))
        let oneSidedPeerID = PeerID(hexData: oneSidedNoiseKey)
        let senderHex = String(repeating: "e5", count: 32)
        NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: senderHex)
        context.nostrKeyMapping[oneSidedPeerID] = senderHex
        context.privateChats[oneSidedPeerID] = [
            makePrivateMessage(id: "onesided-msg-1", senderPeerID: oneSidedPeerID)
        ]

        // Offline `.nostrDM`: leaves read unmarked so reconnect retries it.
        context.canSendGeohashReadReceipt = false
        coordinator.markPrivateMessagesAsRead(from: oneSidedPeerID)
        #expect(context.accountReadReceipts.isEmpty)
        #expect(!context.hasHandledRead("onesided-msg-1", in: oneSidedPeerID))

        // Connected `.nostrDM`: sends recipient-less account READ and records thread read.
        context.canSendGeohashReadReceipt = true
        coordinator.markPrivateMessagesAsRead(from: oneSidedPeerID)
        #expect(context.accountReadReceipts.count == 1)
        #expect(context.accountReadReceipts.first?.messageID == "onesided-msg-1")
        #expect(context.accountReadReceipts.first?.recipientHex == senderHex)
        #expect(context.hasHandledRead("onesided-msg-1", in: oneSidedPeerID))
    }

    @Test @MainActor
    func markPrivateMessagesAsRead_rejectsBlockedPeerBeforeAccountReadFallback() {
        let context = MockChatLifecycleContext()
        context.routeReadReceiptResult = false
        let coordinator = ChatLifecycleCoordinator(context: context)

        let peerNoiseKey = Data((90..<122).map(UInt8.init))
        let peerID = PeerID(hexData: peerNoiseKey)
        let senderHex = String(repeating: "f6", count: 32)
        NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: senderHex)
        context.nostrKeyMapping[peerID] = senderHex
        context.privateChats[peerID] = [
            makePrivateMessage(id: "blocked-msg-1", senderPeerID: peerID)
        ]

        // 1. Open chat offline, then block peer on Noise blocklist and reconnect.
        context.canSendGeohashReadReceipt = false
        coordinator.markPrivateMessagesAsRead(from: peerID)
        context.blockedPeerIDs = [peerID]
        context.canSendGeohashReadReceipt = true
        coordinator.markPrivateMessagesAsRead(from: peerID)
        #expect(context.accountReadReceipts.isEmpty)
        #expect(!context.hasHandledRead("blocked-msg-1", in: peerID))

        // 2. Nostr pubkey blocklist also prevents fallback READ emissions.
        context.blockedPeerIDs.removeAll()
        context.blockedNostrPubkeysLowercased = [senderHex]
        coordinator.markPrivateMessagesAsRead(from: peerID)
        #expect(context.accountReadReceipts.isEmpty)
        #expect(!context.hasHandledRead("blocked-msg-1", in: peerID))

        // 3. Unblocking both allows the fallback READ to proceed.
        context.blockedNostrPubkeysLowercased.removeAll()
        coordinator.markPrivateMessagesAsRead(from: peerID)
        #expect(context.accountReadReceipts.count == 1)
        #expect(context.accountReadReceipts.first?.messageID == "blocked-msg-1")
        #expect(context.hasHandledRead("blocked-msg-1", in: peerID))
    }

}

// MARK: - Screenshot Routing

/// Pins `AppRuntime`'s screenshot decision table: the geohash warn path,
/// the App Info exemption, and the deliberate mesh silence. Combined with
/// `handleScreenshotCaptured_publicChannel_staysSilent` above, this proves
/// location + screenshot → local privacy alert, and nothing sent anywhere.
struct ScreenshotCaptureRoutingTests {

    @Test("Location channels warn locally")
    func locationScreenshotsWarnLocally() {
        // Geohash timeline, no DM open: warn the person, tell no one.
        #expect(AppRuntime.resolveScreenshotResponse(
            isAppInfoPresented: false,
            hasPrivateChatOpen: false,
            isLocationChannelActive: true
        ) == .warnLocally)
    }

    @Test("App Info is exempt; mesh and DMs forward to the chat layer")
    func nonLocationScreenshotsForwardOrIgnore() {
        #expect(AppRuntime.resolveScreenshotResponse(
            isAppInfoPresented: true,
            hasPrivateChatOpen: false,
            isLocationChannelActive: true
        ) == .ignore)

        // Mesh timeline: forwarded, where the coordinator stays silent for
        // public channels — no local alert either (nothing is sent and no
        // place is revealed; see ScreenshotCaptureResponse docs).
        #expect(AppRuntime.resolveScreenshotResponse(
            isAppInfoPresented: false,
            hasPrivateChatOpen: false,
            isLocationChannelActive: false
        ) == .forwardToChat)

        // An open DM keeps its peer notice even from a location channel.
        #expect(AppRuntime.resolveScreenshotResponse(
            isAppInfoPresented: false,
            hasPrivateChatOpen: true,
            isLocationChannelActive: true
        ) == .forwardToChat)
    }
}
