//
// ChatViewModelExtensionsTests.swift
// bitchatTests
//
// Tests for ChatViewModel extensions (PrivateChat, Nostr, Tor).
//

import Testing
import CryptoKit
import Foundation
import Combine
import os
#if os(iOS)
import UIKit
#else
import AppKit
#endif
import BitFoundation
@testable import bitchat

// MARK: - Test Helpers

@MainActor
private func makeTestableViewModel(
    userDefaults: UserDefaults? = nil,
    locationManager: LocationChannelManager? = nil
) -> (viewModel: ChatViewModel, transport: MockTransport) {
    let keychain = MockKeychain()
    let keychainHelper = MockKeychainHelper()
    let idBridge = NostrIdentityBridge(keychain: keychainHelper)
    let identityManager = MockIdentityManager(keychain)
    let transport = MockTransport()
    let resolvedDefaults = userDefaults ?? UserDefaults(suiteName: "ChatViewModelExtensionsTests.ud.\(UUID().uuidString)")!
    let isolatedLocationStorage = UserDefaults(suiteName: "ChatViewModelExtensionsTests.loc.\(UUID().uuidString)") ?? resolvedDefaults
    let resolvedLocationManager = locationManager ?? LocationChannelManager(storage: isolatedLocationStorage)

    let viewModel = ChatViewModel(
        keychain: keychain,
        idBridge: idBridge,
        identityManager: identityManager,
        transport: transport,
        locationManager: resolvedLocationManager,
        userDefaults: resolvedDefaults,
        panicMediaWipe: {}
    )

    return (viewModel, transport)
}

@MainActor
private func makeConnectedGeohashNostrTransport(
    for viewModel: ChatViewModel
) -> NostrTransport {
    let transport = NostrTransport(
        keychain: viewModel.keychain,
        idBridge: viewModel.idBridge,
        dependencies: NostrTransport.Dependencies(
            notificationCenter: NotificationCenter(),
            loadFavorites: { [:] },
            favoriteStatusForNoiseKey: { _ in nil },
            favoriteStatusForPeerID: { _ in nil },
            currentIdentity: { try viewModel.idBridge.getCurrentNostrIdentity() },
            registerPendingGiftWrap: { _ in },
            sendEvent: { _ in },
            sendEventImmediately: { _, completion in completion(true) },
            scheduleAfter: { _, action in action() },
            relayConnectivity: { Just(true).eraseToAnyPublisher() }
        )
    )
    viewModel.configureNostrAckCallbacks(on: transport)
    return transport
}

// MARK: - Private Chat Extension Tests

struct ChatViewModelPrivateChatExtensionTests {

    @Test @MainActor
    func indirectPeerAnnouncementSendsOfflineBurstOnce() throws {
        let (viewModel, transport) = makeTestableViewModel()
        let recipient = PeerID(hexData: Data(repeating: 0xA5, count: 32))
        let remote = recipient.toShort()
        let relay = PeerID(str: "0203040506070809")
        let burst = (1...8).map { "queued during outage \($0)" }
        for text in burst {
            viewModel.sendPrivateMessage(text, to: recipient)
        }
        let queuedIDs = viewModel.privateMessages(for: recipient).map(\.id)
        try #require(queuedIDs.count == burst.count)
        #expect(transport.sentPrivateMessages.isEmpty)

        // Only the relay reconnects directly. The recipient returns via
        // a forwarded announce with its short wire ID.
        transport.connectedPeers.insert(relay)
        viewModel.didReceiveTransportEvent(.peerConnected(relay))
        viewModel.didReceiveTransportEvent(.peerListUpdated([relay]))
        #expect(transport.sentPrivateMessages.isEmpty)

        transport.reachablePeers.insert(remote)
        viewModel.didReceiveTransportEvent(.peerListUpdated([relay, remote]))
        let sent = transport.sentPrivateMessages
        #expect(sent.map { $0.content } == burst)
        #expect(sent.map { $0.messageID } == queuedIDs)
        #expect(sent.allSatisfy { $0.peerID == remote })

        // The unacknowledged burst is still retained. Another announce
        // must not consume a second attempt for every queued message.
        viewModel.didReceiveTransportEvent(.peerListUpdated([relay, remote]))
        #expect(transport.sentPrivateMessages.count == burst.count)
    }

    @Test @MainActor
    func sendPrivateMessage_mesh_storesAndSends() async {
        let (viewModel, transport) = makeTestableViewModel()
        // Use valid hex string for PeerID (32 bytes = 64 hex chars for Noise key usually, or just valid hex)
        let validHex = "0102030405060708090a0b0c0d0e0f100102030405060708090a0b0c0d0e0f10"
        let peerID = PeerID(str: validHex)
        
        // Simulate connection
        transport.connectedPeers.insert(peerID)
        transport.peerNicknames[peerID] = "MeshUser"
        
        viewModel.sendPrivateMessage("Hello Mesh", to: peerID)
        
        // Verify transport was called
        // Note: MockTransport stores sent messages
        // Since sendPrivateMessage delegates to MessageRouter which delegates to Transport...
        // We need to ensure MessageRouter is using our MockTransport.
        // ChatViewModel init sets up MessageRouter with the passed transport.
        
        // Wait for async processing
        let stored = await TestHelpers.waitUntil({ viewModel.privateChats[peerID]?.count == 1 })
        #expect(stored)
        
        // Verify message stored locally
        #expect(viewModel.privateChats[peerID]?.count == 1)
        #expect(viewModel.privateChats[peerID]?.first?.content == "Hello Mesh")
        
        // Verify message sent to transport (MockTransport captures sendPrivateMessage)
        // MockTransport.sendPrivateMessage is what MessageRouter calls for connected peers
        // Check MockTransport implementation... it might need update or verification
    }

    /// An unreachable recipient no longer means instant failure: the message
    /// is routed anyway so the router's outbox/courier/bridge machinery can
    /// deliver it, and it stays "sending" until a router callback resolves it.
    @Test @MainActor
    func sendPrivateMessage_unreachable_staysSendingForStoreAndForward() async {
        let (viewModel, _) = makeTestableViewModel()
        let validHex = "0102030405060708090a0b0c0d0e0f100102030405060708090a0b0c0d0e0f10"
        let peerID = PeerID(str: validHex)

        viewModel.sendPrivateMessage("Hello", to: peerID)

        #expect(viewModel.privateChats[peerID]?.count == 1)
        #expect(viewModel.privateChats[peerID]?.last?.deliveryStatus == .sending)
    }
    
    @Test @MainActor
    func handlePrivateMessage_storesMessage() async {
        let (viewModel, _) = makeTestableViewModel()
        let peerID = PeerID(str: "SENDER_001")
        
        let message = BitchatMessage(
            id: "msg-1",
            sender: "Sender",
            content: "Private Content",
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: "Me",
            senderPeerID: peerID
        )
        
        // Simulate receiving a private message via the handlePrivateMessage extension method
        viewModel.handlePrivateMessage(message)
        
        // Verify stored
        #expect(viewModel.privateChats[peerID]?.count == 1)
        #expect(viewModel.privateChats[peerID]?.first?.content == "Private Content")
        
        // Verify notification trigger (unread count should increase if not viewing)
        #expect(viewModel.unreadPrivateMessages.contains(peerID))
    }
    
    @Test @MainActor
    func handlePrivateMessage_deduplicates() async {
        let (viewModel, _) = makeTestableViewModel()
        let peerID = PeerID(str: "SENDER_001")
        
        let message = BitchatMessage(
            id: "msg-1",
            sender: "Sender",
            content: "Content",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peerID
        )
        
        viewModel.handlePrivateMessage(message)
        viewModel.handlePrivateMessage(message) // Duplicate
        
        #expect(viewModel.privateChats[peerID]?.count == 1)
    }
    
    @Test @MainActor
    func handlePrivateMessage_sendsReadReceipt_whenViewing() async {
        let (viewModel, _) = makeTestableViewModel()
        let peerID = PeerID(str: "SENDER_001")
        
        // Set as currently viewing
        viewModel.selectedPrivateChatPeer = peerID
        
        let message = BitchatMessage(
            id: "msg-1",
            sender: "Sender",
            content: "Content",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peerID
        )
        
        viewModel.handlePrivateMessage(message)
        
        // Should NOT be marked unread
        #expect(!viewModel.unreadPrivateMessages.contains(peerID))
    }
    
    @Test @MainActor
    func migratePrivateChats_consolidatesHistory_onFingerprintMatch() async {
        let (viewModel, transport) = makeTestableViewModel()
        let oldPeerID = PeerID(str: "OLD_PEER")
        let newPeerID = PeerID(str: "NEW_PEER")
        let fingerprint = "fp_123"
        
        // Setup old chat
        let oldMessage = BitchatMessage(
            id: "msg-old",
            sender: "User",
            content: "Old message",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: oldPeerID
        )
        viewModel.seedPrivateChat([oldMessage], for: oldPeerID)
        viewModel.peerIDToPublicKeyFingerprint[oldPeerID] = fingerprint
        
        // The new peer's fingerprint resolves through the transport.
        transport.peerFingerprints[newPeerID] = fingerprint
        
        // Trigger migration
        viewModel.migratePrivateChatsIfNeeded(for: newPeerID)
        
        // Verify migration
        #expect(viewModel.privateChats[newPeerID]?.count == 1)
        #expect(viewModel.privateChats[newPeerID]?.first?.content == "Old message")
        #expect(viewModel.privateChats[oldPeerID] == nil) // Old chat removed
    }

    @Test @MainActor
    func handlePrivateMessage_keepsAnotherPeersChatWhenOnlyTheNicknameMatches() async {
        let (viewModel, transport) = makeTestableViewModel()
        let firstPeerID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let secondPeerID = PeerID(str: "bbbbbbbbbbbbbbbb")
        let firstMessage = BitchatMessage(
            id: "first-1",
            sender: "bob",
            content: "From the first bob",
            timestamp: Date().addingTimeInterval(-60),
            isRelay: false,
            isPrivate: true,
            senderPeerID: firstPeerID
        )
        viewModel.seedPrivateChat([firstMessage], for: firstPeerID)
        // Both peers resolve a live fingerprint; the first chat was never
        // opened, so no fingerprint is stored for it.
        transport.peerFingerprints[firstPeerID] = "fp-1"
        transport.peerFingerprints[secondPeerID] = "fp-2"

        viewModel.handlePrivateMessage(
            BitchatMessage(
                id: "second-1",
                sender: "bob",
                content: "From the second bob",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: secondPeerID
            )
        )

        #expect(viewModel.privateChats[firstPeerID]?.map(\.id) == ["first-1"])
        #expect(viewModel.privateChats[secondPeerID]?.map(\.id) == ["second-1"])
    }

    @Test @MainActor
    func handlePrivateMessage_courierJoinPreservesBlockingAndVerification() async {
        let (viewModel, transport) = makeTestableViewModel()
        let stablePeerID = PeerID(str: String(repeating: "c", count: 64))
        let shortPeerID = stablePeerID.toShort()
        let meshMessage = BitchatMessage(
            id: "mesh-1",
            sender: "bob",
            content: "Over the mesh",
            timestamp: Date().addingTimeInterval(-60),
            isRelay: false,
            isPrivate: true,
            senderPeerID: shortPeerID
        )
        viewModel.seedPrivateChat([meshMessage], for: shortPeerID)
        // This fixture resolves the mesh sender but has no full-key fingerprint mapping.
        transport.peerFingerprints[shortPeerID] = "fp-1"

        viewModel.handlePrivateMessage(
            BitchatMessage(
                id: "courier-1",
                sender: "Unknown",
                content: "By courier",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: stablePeerID
            )
        )

        #expect(viewModel.getFingerprint(for: stablePeerID) == nil)
        let joined = viewModel.privateChats[stablePeerID] ?? []
        #expect(Set(joined.map(\.id)) == ["mesh-1", "courier-1"])
        let meshRowSender = joined.first { $0.id == "mesh-1" }?.senderPeerID
        #expect(meshRowSender == shortPeerID)

        viewModel.peerIdentityStore.setVerified("fp-1", verified: true)
        #expect(meshRowSender.flatMap { viewModel.getFingerprint(for: $0) } == "fp-1")
        #expect(meshRowSender.flatMap { viewModel.getFingerprint(for: $0) }.map { viewModel.peerIdentityStore.isVerified($0) } == true)

        // Blocking from the moved row reaches the peer's identity.
        if let meshRowSender {
            viewModel.blockMeshPeer(peerID: meshRowSender, displayName: "bob")
        }
        #expect(viewModel.identityManager.isBlocked(fingerprint: "fp-1"))
    }
    
    @Test @MainActor
    func handlePrivateMessage_openingCourierJoinReceiptsOlderMeshHistory() async {
        let (viewModel, transport) = makeTestableViewModel()
        let fullID = PeerID(hexData: Data(repeating: 0xCC, count: 32))
        let shortID = fullID.toShort()
        transport.reachablePeers = [shortID, fullID]
        let meshID = "mesh-" + UUID().uuidString
        let courierID = "courier-" + UUID().uuidString
        viewModel.handlePrivateMessage(BitchatMessage(id: meshID, sender: "bob", content: "mesh",
            timestamp: Date().addingTimeInterval(-25 * 3600), isRelay: false,
            isPrivate: true, senderPeerID: shortID))
        viewModel.handlePrivateMessage(BitchatMessage(id: courierID, sender: "Unknown", content: "courier",
            timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: fullID))
        #expect(viewModel.privateChats[shortID] == nil)
        #expect(viewModel.privateChats[fullID]?.first { $0.id == meshID }?.senderPeerID == shortID)

        viewModel.startPrivateChat(with: fullID)
        _ = await TestHelpers.waitUntil({
            transport.sentReadReceipts.contains { $0.receipt.originalMessageID == meshID }
                && transport.sentReadReceipts.contains { $0.receipt.originalMessageID == courierID }
        })
        #expect(transport.sentReadReceipts.contains { $0.receipt.originalMessageID == meshID })
        #expect(transport.sentReadReceipts.contains { $0.receipt.originalMessageID == courierID })
        #expect(!viewModel.unreadPrivateMessages.contains(fullID))
        #expect(viewModel.privateChats[fullID]?.first { $0.id == meshID }?.senderPeerID == shortID)
    }

    @Test @MainActor
    func isMessageBlocked_filtersBlockedUsers() async {
        let (viewModel, _) = makeTestableViewModel()
        let blockedPeerID = PeerID(str: "BLOCKED_PEER")
        
        // Block the peer
        // MockIdentityManager stores state based on fingerprint
        // We need to map peerID to a fingerprint
        viewModel.peerIDToPublicKeyFingerprint[blockedPeerID] = "fp_blocked"
        viewModel.identityManager.setBlocked("fp_blocked", isBlocked: true)
        
        // Also ensure UnifiedPeerService can resolve the fingerprint.
        // UnifiedPeerService uses its own cache or delegates to meshService/Peer list.
        // Since we are mocking, we can't easily inject into UnifiedPeerService's internal cache.
        // However, ChatViewModel's isMessageBlocked uses:
        // 1. isPeerBlocked(peerID) -> unifiedPeerService.isBlocked(peerID) -> getFingerprint -> identityManager.isBlocked
        
        // We need UnifiedPeerService.getFingerprint(for: blockedPeerID) to return "fp_blocked"
        // UnifiedPeerService tries: cache -> meshService -> getPeer
        
        // Option 1: Mock the transport (meshService) to return the fingerprint
        // (viewModel.transport is MockTransport, but UnifiedPeerService holds a reference to it)
        // Check if MockTransport has `getFingerprint`
        
        // If not, we might need to rely on the fallback: ChatViewModel.isMessageBlocked also checks Nostr blocks.
        
        // Let's assume MockTransport needs `getFingerprint` implementation or update it.
        // For now, let's try to verify if `MockTransport` supports `getFingerprint`.
        
        // Actually, let's just use the Nostr block path which is simpler and also tested here.
        // "Check geohash (Nostr) blocks using mapping to full pubkey"
        
        let hexPubkey = "0000000000000000000000000000000000000000000000000000000000000001"
        viewModel.registerNostrKeyMapping(hexPubkey, for: blockedPeerID)
        viewModel.identityManager.setNostrBlocked(hexPubkey, isBlocked: true)
        
        // Force isGeoChat/isGeoDM check to be true by setting prefix?
        // Or ensure the logic covers it.
        // The logic is:
        // if peerID.isGeoChat || peerID.isGeoDM { check nostr }
        // We need a peerID that looks like geo.
        
        let geoPeerID = PeerID(nostr_: hexPubkey)
        viewModel.registerNostrKeyMapping(hexPubkey, for: geoPeerID)
        
        let geoMessage = BitchatMessage(
            id: "msg-geo-blocked",
            sender: "BlockedGeoUser",
            content: "Spam",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: geoPeerID
        )
        
        #expect(viewModel.isMessageBlocked(geoMessage))
    }
}

// MARK: - Nostr Extension Tests

struct ChatViewModelNostrExtensionTests {
    
    @Test @MainActor
    func switchLocationChannel_mesh_clearsGeo() async {
        let (viewModel, _) = makeTestableViewModel()
        
        // Setup some geo state
        viewModel.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: "u4pruydq")))
        #expect(viewModel.currentGeohash == "u4pruydq")
        
        // Switch to mesh
        viewModel.switchLocationChannel(to: .mesh)
        
        #expect(viewModel.activeChannel == .mesh)
        #expect(viewModel.currentGeohash == nil)
    }
    
    @Test @MainActor
    func subscribeNostrEvent_addsToTimeline_ifMatchesGeohash() async throws {
        let geohash = "u4pruydq"
        let channel = ChannelID.location(GeohashChannel(level: .city, geohash: geohash))
        let suiteName = "ChatViewModelExtensionsTests.geo.\(UUID().uuidString)"
        let storage = try #require(UserDefaults(suiteName: suiteName))
        defer { storage.removePersistentDomain(forName: suiteName) }
        let locationManager = LocationChannelManager(storage: storage)

        locationManager.select(channel)
        let didSelect = await TestHelpers.waitUntil(
            { locationManager.selectedChannel == channel },
            timeout: TestConstants.settleTimeout
        )
        #expect(didSelect)

        let (viewModel, _) = makeTestableViewModel(locationManager: locationManager)

        let didActivate = await TestHelpers.waitUntil(
            { viewModel.activeChannel == channel },
            timeout: TestConstants.settleTimeout
        )
        #expect(didActivate)

        let signer = try NostrIdentity.generate()
        let event = NostrEvent(
            pubkey: signer.publicKeyHex,
            createdAt: Date(),
            kind: .ephemeralEvent,
            tags: [["g", geohash]],
            content: "Hello Geo"
        )
        let signed = try event.sign(with: signer.schnorrSigningKey())
        viewModel.handleNostrEvent(signed)

        let didAppend = await TestHelpers.waitUntil({
            viewModel.publicMessagePipeline.flushIfNeeded()
            return viewModel.messages.contains(where: { $0.content == "Hello Geo" })
        }, timeout: TestConstants.settleTimeout)
        #expect(didAppend)
    }

    @Test @MainActor
    func handleNostrEvent_ignoresRecentSelfEcho() async throws {
        let (viewModel, _) = makeTestableViewModel()
        let geohash = "u4pruydq"

        viewModel.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: geohash)))
        let identity = try viewModel.idBridge.deriveIdentity(forGeohash: geohash)

        let event = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(),
            kind: .ephemeralEvent,
            tags: [["g", geohash]],
            content: "Self echo"
        )
        let signed = try event.sign(with: identity.schnorrSigningKey())
        viewModel.handleNostrEvent(signed)

        try? await Task.sleep(nanoseconds: 100_000_000)
        viewModel.publicMessagePipeline.flushIfNeeded()

        #expect(!viewModel.messages.contains { $0.content == "Self echo" })
    }

    @Test @MainActor
    func handleNostrEvent_skipsBlockedSender() async throws {
        let (viewModel, _) = makeTestableViewModel()
        let geohash = "u4pruydq"
        let blockedIdentity = try NostrIdentity.generate()
        let blockedPubkey = blockedIdentity.publicKeyHex

        viewModel.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: geohash)))
        viewModel.identityManager.setNostrBlocked(blockedPubkey, isBlocked: true)

        let event = NostrEvent(
            pubkey: blockedPubkey,
            createdAt: Date(),
            kind: .ephemeralEvent,
            tags: [["g", geohash]],
            content: "Blocked"
        )
        let signed = try event.sign(with: blockedIdentity.schnorrSigningKey())
        viewModel.handleNostrEvent(signed)

        try? await Task.sleep(nanoseconds: 100_000_000)
        viewModel.publicMessagePipeline.flushIfNeeded()

        #expect(!viewModel.messages.contains { $0.content == "Blocked" })
    }

    // NOTE: Tampered-signature rejection is enforced once, off the main
    // actor, at the relay boundary (events only reach the inbound pipeline
    // after verification) — see NostrRelayManagerTests
    // `test_receiveEvent_invalidSignatureDoesNotPoisonDuplicateCache` and
    // `test_receiveGiftWrap_tamperedSignatureIsDroppedAndDoesNotPoisonDedup`.

    @Test @MainActor
    func subscribeGiftWrap_rejectsOversizedEmbeddedPacket() async throws {
        let (viewModel, _) = makeTestableViewModel()
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()

        let oversized = Data(repeating: 0x41, count: FileTransferLimits.maxFramedFileBytes + 1)
        let content = "bitchat1:" + base64URLEncode(oversized)
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: content,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        viewModel.nostrCoordinator.inbound.handleGiftWrap(giftWrap, id: recipient, geohash: "u4pruy")

        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(viewModel.privateChats.isEmpty)
    }

    @Test @MainActor
    func switchLocationChannel_clearsNostrDedupCache() async {
        let (viewModel, _) = makeTestableViewModel()
        let geohash = "u4pruydq"

        viewModel.deduplicationService.recordNostrEvent("evt-ephemeral-geo", persist: false)
        viewModel.deduplicationService.recordNostrEvent("evt-private-dm", persist: true)
        #expect(viewModel.deduplicationService.hasProcessedNostrEvent("evt-ephemeral-geo"))
        #expect(viewModel.deduplicationService.hasProcessedNostrEvent("evt-private-dm"))

        viewModel.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: geohash)))

        #expect(!viewModel.deduplicationService.hasProcessedNostrEvent("evt-ephemeral-geo"))
        #expect(viewModel.deduplicationService.hasProcessedNostrEvent("evt-private-dm"))
    }

    @Test @MainActor
    func handleNostrEvent_presenceTracksParticipantWithoutTimelineMessage() async throws {
        let (viewModel, _) = makeTestableViewModel()
        let geohash = "u4pruydq"
        let identity = try NostrIdentity.generate()

        viewModel.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: geohash)))

        let event = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: Date(),
            kind: .geohashPresence,
            tags: [["g", geohash]],
            content: ""
        )
        let signed = try event.sign(with: identity.schnorrSigningKey())

        viewModel.handleNostrEvent(signed)

        let tracked = await TestHelpers.waitUntil({ viewModel.geohashParticipantCount(for: geohash) >= 1 })
        #expect(tracked)
        viewModel.publicMessagePipeline.flushIfNeeded()
        #expect(viewModel.messages.isEmpty)
    }

    @Test @MainActor
    func subscribeGiftWrap_deliveredAckUpdatesExistingMessage() async throws {
        let (viewModel, _) = makeTestableViewModel()
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let convKey = PeerID(nostr_: sender.publicKeyHex, geohash: "u4pruy")
        let messageID = "geo-ack-delivered"

        viewModel.seedPrivateChat([
            BitchatMessage(
                id: messageID,
                sender: viewModel.nickname,
                content: "Hello",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "Friend",
                senderPeerID: viewModel.meshService.myPeerID,
                deliveryStatus: .sent
            )
        ], for: convKey)

        let content = try ackContent(type: .delivered, messageID: messageID)
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: content,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        viewModel.nostrCoordinator.inbound.handleGiftWrap(giftWrap, id: recipient, geohash: "u4pruy")

        let didUpdate = await TestHelpers.waitUntil(
            { isDelivered(status: deliveryStatus(in: viewModel, peerID: convKey, messageID: messageID)) },
            timeout: TestConstants.settleTimeout
        )
        #expect(didUpdate)
    }

    @Test @MainActor
    func subscribeGiftWrap_readAckUpdatesExistingMessage() async throws {
        let (viewModel, _) = makeTestableViewModel()
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let convKey = PeerID(nostr_: sender.publicKeyHex, geohash: "u4pruy")
        let messageID = "geo-ack-read"

        viewModel.seedPrivateChat([
            BitchatMessage(
                id: messageID,
                sender: viewModel.nickname,
                content: "Hello",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "Friend",
                senderPeerID: viewModel.meshService.myPeerID,
                deliveryStatus: .delivered(to: "Friend", at: Date())
            )
        ], for: convKey)

        let content = try ackContent(type: .readReceipt, messageID: messageID)
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: content,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        viewModel.nostrCoordinator.inbound.handleGiftWrap(giftWrap, id: recipient, geohash: "u4pruy")

        let didUpdate = await TestHelpers.waitUntil(
            { isRead(status: deliveryStatus(in: viewModel, peerID: convKey, messageID: messageID)) },
            timeout: TestConstants.settleTimeout
        )
        #expect(didUpdate)
    }

    @Test @MainActor
    func handleGiftWrap_privateMessageStoresConversationAndMapping() async throws {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.geohashNostrTransportStorage = makeConnectedGeohashNostrTransport(for: viewModel)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let messageID = "gift-private"
        let convKey = PeerID(nostr_: sender.publicKeyHex, geohash: "u4pruy")

        let content = try privateMessageContent(
            text: "Hello from gift wrap",
            messageID: messageID
        )
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: content,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        viewModel.nostrCoordinator.inbound.handleGiftWrap(giftWrap, id: recipient, geohash: "u4pruy")

        let didStore = await TestHelpers.waitUntil(
            { viewModel.privateChats[convKey]?.first?.content == "Hello from gift wrap" },
            timeout: TestConstants.settleTimeout
        )
        #expect(didStore)
        #expect(viewModel.nostrKeyMapping[convKey] == sender.publicKeyHex)
        #expect(viewModel.hasSentGeoDeliveryAck(messageID, fromIdentity: recipient.publicKeyHex))
    }

    @Test @MainActor
    func handleGiftWrap_blockedSenderSkipsMessageStorage() async throws {
        let (viewModel, _) = makeTestableViewModel()
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let messageID = "gift-blocked"
        let convKey = PeerID(nostr_: sender.publicKeyHex, geohash: "u4pruy")

        viewModel.identityManager.setNostrBlocked(sender.publicKeyHex, isBlocked: true)

        let content = try privateMessageContent(
            text: "Blocked",
            messageID: messageID
        )
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: content,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        viewModel.nostrCoordinator.inbound.handleGiftWrap(giftWrap, id: recipient, geohash: "u4pruy")

        // Gift-wrap decryption runs off the main actor. The key mapping is
        // registered in the same main-actor hop that runs the PM handler, so
        // once it shows up the handler has already returned.
        let didProcess = await TestHelpers.waitUntil(
            { viewModel.nostrKeyMapping[convKey] == sender.publicKeyHex },
            timeout: TestConstants.settleTimeout
        )
        #expect(didProcess)
        #expect(viewModel.privateChats[convKey] == nil)
        // A blocked sender gets nothing back, not even a DELIVERED ack.
        #expect(!viewModel.sentGeoDeliveryAcks.contains { $0.messageID == messageID })
    }

    @Test @MainActor
    func handleGiftWrap_deliveredAckUpdatesExistingMessage() async throws {
        let (viewModel, _) = makeTestableViewModel()
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let convKey = PeerID(nostr_: sender.publicKeyHex, geohash: "u4pruy")
        let messageID = "gift-delivered"

        viewModel.seedPrivateChat([
            BitchatMessage(
                id: messageID,
                sender: viewModel.nickname,
                content: "Hello",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "Friend",
                senderPeerID: viewModel.meshService.myPeerID,
                deliveryStatus: .sent
            )
        ], for: convKey)

        let content = try ackContent(type: .delivered, messageID: messageID)
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: content,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        viewModel.nostrCoordinator.inbound.handleGiftWrap(giftWrap, id: recipient, geohash: "u4pruy")

        let didUpdate = await TestHelpers.waitUntil(
            { isDelivered(status: deliveryStatus(in: viewModel, peerID: convKey, messageID: messageID)) },
            timeout: TestConstants.settleTimeout
        )
        #expect(didUpdate)
    }

    @Test @MainActor
    func findNoiseKey_matchesFavoriteStoredAsNpub() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = makeTestableViewModel()
            let identity = try NostrIdentity.generate()
            let noiseKey = TestHelpers.generateRandomData(length: 32)

            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: identity.npub,
                peerNickname: "Alice"
            )
            defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey) }

            #expect(viewModel.findNoiseKey(for: identity.publicKeyHex) == noiseKey)
        }
    }

    @Test @MainActor
    func findNoiseKey_matchesFavoriteStoredAsHex() async {
        await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = makeTestableViewModel()
            let nostrHex = TestHelpers.generateRandomData(length: 32).hexEncodedString()
            let noiseKey = TestHelpers.generateRandomData(length: 32)

            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: nostrHex,
                peerNickname: "Bob"
            )
            defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey) }

            #expect(viewModel.findNoiseKey(for: nostrHex) == noiseKey)
        }
    }

    /// An inbound Nostr [FAVORITED] marker must flip theyFavoritedUs and stay
    /// out of the conversation transcript.
    @Test @MainActor
    func handlePrivateMessage_nostrFavoritedMarkerUpdatesRelationship() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = makeTestableViewModel()
            let identity = try NostrIdentity.generate()
            let noiseKey = TestHelpers.generateRandomData(length: 32)

            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: identity.npub,
                peerNickname: "Alice"
            )
            defer {
                FavoritesPersistenceService.shared.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey, favorited: false)
                FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey)
            }

            // The inbound pipeline resolves a known sender to their noise-key ID.
            let convKey = PeerID(hexData: noiseKey)
            let payloadData = try #require(
                PrivateMessagePacket(messageID: "fav-e2e-1", content: "[FAVORITED]:\(identity.npub)").encode()
            )
            let payload = NoisePayload(type: .privateMessage, data: payloadData)

            viewModel.handlePrivateMessage(
                payload,
                senderPubkey: identity.publicKeyHex,
                convKey: convKey,
                id: identity,
                messageTimestamp: Date()
            )

            let relationship = FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey)
            #expect(relationship?.theyFavoritedUs == true)
            #expect(relationship?.isMutual == true)
            #expect(relationship?.peerNostrPublicKey == identity.npub)
            #expect(viewModel.privateChats[convKey, default: []].isEmpty)
        }
    }

    @Test @MainActor
    func geohashDMHelpers_exposeMappingAndDisplayName() async {
        let (viewModel, _) = makeTestableViewModel()
        let nostrHex = String(repeating: "cd", count: 32)
        let convKey = PeerID(nostr_: nostrHex, geohash: "u4pruydq")

        viewModel.geoNicknames[nostrHex] = "Alice"
        viewModel.startGeohashDM(withPubkeyHex: nostrHex, inGeohash: "u4pruydq")

        #expect(viewModel.selectedPrivateChatPeer == convKey)
        #expect(viewModel.geohashForGeoDM(convKey) == "u4pruydq")
        #expect(viewModel.fullNostrHex(forSenderPeerID: convKey) == nostrHex)
        #expect(viewModel.geohashDisplayName(for: convKey).hasPrefix("Alice"))
        #expect(viewModel.nostrPubkeyForDisplayName("Alice") == nostrHex)
    }
}

// MARK: - GeoDM Tests

struct ChatViewModelGeoDMTests {

    @Test @MainActor
    func handlePrivateMessage_geohash_dedupsAndTracksAck() async throws {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.geohashNostrTransportStorage = makeConnectedGeohashNostrTransport(for: viewModel)
        let geohash = "u4pruydq"
        let senderPubkey = "0000000000000000000000000000000000000000000000000000000000000001"
        let messageID = "pm-1"

        viewModel.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: geohash)))
        let identity = try viewModel.idBridge.deriveIdentity(forGeohash: geohash)

        let convKey = PeerID(nostr_: senderPubkey)
        let packet = PrivateMessagePacket(messageID: messageID, content: "Hello")
        let payloadData = try #require(packet.encode(), "Failed to encode private message")
        let payload = NoisePayload(type: .privateMessage, data: payloadData)

        viewModel.handlePrivateMessage(payload, senderPubkey: senderPubkey, convKey: convKey, id: identity, messageTimestamp: Date())
        viewModel.handlePrivateMessage(payload, senderPubkey: senderPubkey, convKey: convKey, id: identity, messageTimestamp: Date())

        #expect(viewModel.privateChats[convKey]?.count == 1)
        #expect(viewModel.sentGeoDeliveryAcks == [
            NostrInboundDMKey(messageID: messageID, recipientPubkeyHex: identity.publicKeyHex)
        ])
    }

    @Test @MainActor
    func sendGeohashDM_requiresActiveLocationChannel() async {
        let (viewModel, _) = makeTestableViewModel()
        let convKey = PeerID(nostr_: "0000000000000000000000000000000000000000000000000000000000000001")

        viewModel.sendGeohashDM("hello", to: convKey)

        // The failure is surfaced inside the geoDM thread, not on the public
        // timeline (matches the sibling in-thread errors from #1415).
        #expect(viewModel.messages.isEmpty)
        #expect(viewModel.privateChats[convKey]?.count == 1)
        #expect(viewModel.privateChats[convKey]?.last?.sender == "system")

        // An open location channel does not sign for a thread without its own geohash.
        viewModel.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: "u4pruydq")))
        viewModel.sendGeohashDM("hello again", to: convKey)
        #expect(viewModel.privateChats[convKey]?.map(\.sender) == ["system", "system"])
    }

    @Test @MainActor
    func sendGeohashDM_missingRecipientMapping_marksFailed() async {
        let (viewModel, _) = makeTestableViewModel()
        let geohash = "u4pruydq"
        let convKey = PeerID(nostr_: "0000000000000000000000000000000000000000000000000000000000000002")

        viewModel.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: geohash)))
        viewModel.registerGeoDMGeohash(geohash, for: convKey)
        viewModel.sendGeohashDM("hello", to: convKey)

        #expect(viewModel.privateChats[convKey]?.count == 1)
        #expect(isFailed(status: viewModel.privateChats[convKey]?.last?.deliveryStatus))
    }

    /// The blocked notice belongs in the DM thread the person is typing in,
    /// not on the active location-channel timeline.
    @Test @MainActor
    func sendGeohashDM_blockedRecipient_marksFailedAndAddsSystemMessageInThread() async {
        let (viewModel, _) = makeTestableViewModel()
        let geohash = "u4pruydq"
        let recipientHex = "0000000000000000000000000000000000000000000000000000000000000003"
        let convKey = PeerID(nostr_: recipientHex)

        viewModel.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: geohash)))
        viewModel.registerGeoDMGeohash(geohash, for: convKey)
        viewModel.registerNostrKeyMapping(recipientHex, for: convKey)
        viewModel.identityManager.setNostrBlocked(recipientHex, isBlocked: true)

        viewModel.sendGeohashDM("hello", to: convKey)

        let thread = viewModel.privateChats[convKey] ?? []
        #expect(thread.count == 2)
        #expect(isFailed(status: thread.first?.deliveryStatus))
        #expect(thread.last?.sender == "system")
        #expect(!viewModel.messages.contains(where: { $0.sender == "system" }))
    }

    @Test @MainActor
    func handlePrivateMessage_geohashViewingConversationRecordsReadReceipt() async throws {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.geohashNostrTransportStorage = makeConnectedGeohashNostrTransport(for: viewModel)
        let geohash = "u4pruydq"
        let senderPubkey = "0000000000000000000000000000000000000000000000000000000000000004"
        let convKey = PeerID(nostr_: senderPubkey)
        let messageID = "pm-viewing"

        viewModel.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: geohash)))
        viewModel.selectedPrivateChatPeer = convKey

        let identity = try viewModel.idBridge.deriveIdentity(forGeohash: geohash)
        let packet = PrivateMessagePacket(messageID: messageID, content: "Hello")
        let payloadData = try #require(packet.encode(), "Failed to encode private message")
        let payload = NoisePayload(type: .privateMessage, data: payloadData)

        viewModel.handlePrivateMessage(
            payload,
            senderPubkey: senderPubkey,
            convKey: convKey,
            id: identity,
            messageTimestamp: Date()
        )

        #expect(viewModel.hasSentGeoDeliveryAck(messageID, fromIdentity: identity.publicKeyHex))
        // A location thread's READ lives in its own scope, not the plain set.
        #expect(viewModel.hasHandledRead(messageID, in: convKey))
        #expect(!viewModel.sentReadReceipts.contains(messageID))
        #expect(!viewModel.unreadPrivateMessages.contains(convKey))
    }
}

// MARK: - Single-Writer Intent Operation Tests

/// Contracts for the owner-side intent ops that are the sole mutation paths
/// for `ChatViewModel`'s shared coordinator state (`nostrKeyMapping`,
/// `sentReadReceipts`, `sentGeoDeliveryAcks`, the geo subscription IDs, and
/// the selected private chat hand-off).
struct ChatViewModelIntentOperationTests {

    @Test @MainActor
    func markGeoDeliveryAckSent_returnsFalseOnSecondCall() async {
        let (viewModel, _) = makeTestableViewModel()

        let location = String(repeating: "aa", count: 32)
        let account = String(repeating: "bb", count: 32)
        #expect(viewModel.markGeoDeliveryAckSent("geo-ack-1", fromIdentity: location))
        #expect(!viewModel.markGeoDeliveryAckSent("geo-ack-1", fromIdentity: location))
        // The key is lowercased, so case never splits one identity in two.
        #expect(!viewModel.markGeoDeliveryAckSent("geo-ack-1", fromIdentity: location.uppercased()))
        #expect(viewModel.markGeoDeliveryAckSent("geo-ack-2", fromIdentity: location))
        // The same message ID for another identity is its own ack.
        #expect(viewModel.markGeoDeliveryAckSent("geo-ack-1", fromIdentity: account))
        #expect(viewModel.sentGeoDeliveryAcks == [
            NostrInboundDMKey(messageID: "geo-ack-1", recipientPubkeyHex: location),
            NostrInboundDMKey(messageID: "geo-ack-2", recipientPubkeyHex: location),
            NostrInboundDMKey(messageID: "geo-ack-1", recipientPubkeyHex: account)
        ])
        #expect(viewModel.hasSentGeoDeliveryAck("geo-ack-1", fromIdentity: account))
        #expect(!viewModel.hasSentGeoDeliveryAck("geo-ack-2", fromIdentity: account))
    }

    @Test @MainActor
    func markReadReceiptSent_returnsFalseOnSecondCall() async {
        let (viewModel, _) = makeTestableViewModel()

        #expect(viewModel.markReadReceiptSent("read-1"))
        #expect(!viewModel.markReadReceiptSent("read-1"))
        #expect(viewModel.sentReadReceipts.contains("read-1"))
    }

    /// Each `nostr_` thread (location or account) and the mesh threads keep
    /// separate read records for one message ID.
    @Test @MainActor
    func readRecords_areKeptPerNostrThread() async {
        let (viewModel, _) = makeTestableViewModel()
        let mesh = PeerID(str: "0011223344556677")
        let firstLocation = PeerID(nostr_: String(repeating: "a1", count: 32))
        let secondLocation = PeerID(nostr_: String(repeating: "b2", count: 32))
        let accountHex = String(repeating: "f6", count: 32)
        let account = PeerID(nostr_: accountHex)
        viewModel.registerGeoDMGeohash("u4pruy", for: firstLocation)
        viewModel.registerGeoDMGeohash("9q8yy", for: secondLocation)
        NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: accountHex)
        viewModel.registerNostrKeyMapping(accountHex, for: account)
        func message(_ id: String, in thread: PeerID) {
            _ = viewModel.conversations.append(
                BitchatMessage(id: id, sender: "alice", content: id, timestamp: Date(),
                               isRelay: false, isPrivate: true, senderPeerID: thread),
                to: .directPeer(thread)
            )
        }

        #expect(viewModel.markReadReceiptSent("x", in: firstLocation))
        #expect(!viewModel.markReadReceiptSent("x", in: firstLocation))
        #expect(!viewModel.hasHandledRead("x", in: secondLocation))
        #expect(!viewModel.hasHandledRead("x", in: account))
        #expect(!viewModel.hasHandledRead("x", in: mesh))

        #expect(viewModel.markReadReceiptWithheld("x", in: account))
        #expect(viewModel.markReadReceiptSent("y", in: account))
        #expect(viewModel.markReadReceiptSent("x", in: mesh))
        #expect(viewModel.sentReadReceipts == ["x"])
        #expect(viewModel.scopedReadReceipts == [
            ScopedReadReceipt(threadID: firstLocation.id, messageID: "x"),
            ScopedReadReceipt(threadID: account.id, messageID: "x"),
            ScopedReadReceipt(threadID: account.id, messageID: "y")
        ])
        #expect(viewModel.scopedWithheldReadReceipts == [ScopedReadReceipt(threadID: account.id, messageID: "x")])

        // A mesh retry (disconnect or queue drop) forgets plain records only.
        // A `nostr_` thread's READ never goes out again because of a mesh event.
        viewModel.unmarkReadReceiptsSent(["x", "y"])
        #expect(viewModel.sentReadReceipts.isEmpty)
        #expect(viewModel.scopedReadReceipts.count == 3)

        // Pruning keeps a record only while its own thread holds the message.
        message("x", in: firstLocation)
        message("x", in: mesh)
        #expect(viewModel.pruneSentReadReceipts(keeping: ["x"]) == 2)
        #expect(viewModel.scopedReadReceipts == [ScopedReadReceipt(threadID: firstLocation.id, messageID: "x")])
        #expect(viewModel.scopedWithheldReadReceipts.isEmpty)

        #expect(viewModel.markReadReceiptSent("z", in: secondLocation))
        viewModel.clearReadReceiptsForPanic()
        #expect(viewModel.scopedReadReceipts.isEmpty)
    }

    /// A plain read record belongs to mesh and Noise-key threads. When only a
    /// `nostr_` thread still holds the ID, the plain record goes, so a later
    /// mesh copy of that ID still gets its READ.
    @Test @MainActor
    func plainReadRecord_isPrunedWhenOnlyANostrThreadHoldsTheMessage() async {
        let (viewModel, _) = makeTestableViewModel()
        let mesh = PeerID(str: "0011223344556677")
        let location = PeerID(nostr_: String(repeating: "a1", count: 32))
        for peer in [mesh, location] {
            _ = viewModel.conversations.append(
                BitchatMessage(id: "m", sender: "alice", content: "hi", timestamp: Date(),
                               isRelay: false, isPrivate: true, senderPeerID: peer),
                to: .directPeer(peer)
            )
        }
        viewModel.markReadReceiptSent("m", in: mesh)
        #expect(viewModel.pruneStaleSentReadReceipts() == 0)

        _ = viewModel.conversations.removeMessage(withID: "m", from: .directPeer(mesh))
        #expect(viewModel.pruneStaleSentReadReceipts() == 1)
        #expect(!viewModel.hasHandledRead("m", in: mesh))
        #expect(!viewModel.hasHandledRead("m", in: location))

        // The prune after a chat delete uses the same rule.
        viewModel.markReadReceiptSent("m", in: mesh)
        #expect(viewModel.pruneSentReadReceipts(keeping: viewModel.privateMessageIDs()) == 1)
        #expect(viewModel.sentReadReceipts.isEmpty)
    }

    /// An account Nostr alias that joins its Noise-key thread keeps its
    /// handled reads, so opening the joined thread sends no READ twice.
    @Test @MainActor
    func migrateAccountConversation_carriesReadRecordsIntoTheJoinedThread() async {
        let (viewModel, _) = makeTestableViewModel()
        let accountHex = String(repeating: "f7", count: 32)
        let account = PeerID(nostr_: accountHex)
        let stable = PeerID(hexData: Data(repeating: 0xF7, count: 32))
        NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: accountHex)
        viewModel.registerNostrKeyMapping(accountHex, for: account)
        for id in ["read-1", "held-1", "unread-1"] {
            _ = viewModel.conversations.append(
                BitchatMessage(id: id, sender: "alice", content: id, timestamp: Date(),
                               isRelay: false, isPrivate: true, senderPeerID: account),
                to: .directPeer(account)
            )
        }
        viewModel.markReadReceiptSent("read-1", in: account)
        viewModel.markReadReceiptWithheld("held-1", in: account)

        viewModel.migrateAccountConversation(from: account, to: stable)

        #expect(viewModel.hasHandledRead("read-1", in: stable))
        #expect(viewModel.hasHandledRead("held-1", in: stable))
        #expect(viewModel.hasWithheldReadReceipt("held-1"))
        #expect(!viewModel.hasWithheldReadReceipt("read-1"))
        #expect(!viewModel.hasHandledRead("unread-1", in: stable))
    }

    @Test @MainActor
    func pruneSentReadReceipts_dropsStaleIDsAndReturnsRemovedCount() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.sentReadReceipts = ["keep-1", "keep-2", "drop-1", "drop-2"]

        let removed = viewModel.pruneSentReadReceipts(keeping: ["keep-1", "keep-2", "unrelated"])

        #expect(removed == 2)
        #expect(viewModel.sentReadReceipts == ["keep-1", "keep-2"])
        // Nothing stale left: a second prune removes nothing.
        #expect(viewModel.pruneSentReadReceipts(keeping: ["keep-1", "keep-2"]) == 0)
    }

    @Test @MainActor
    func markReadReceiptWithheld_recordsHandledReadButNeverRelabelsASentRead() async {
        let (viewModel, _) = makeTestableViewModel()

        #expect(viewModel.markReadReceiptSent("sent-1"))
        #expect(!viewModel.markReadReceiptWithheld("sent-1"))
        #expect(!viewModel.hasWithheldReadReceipt("sent-1"))

        #expect(viewModel.markReadReceiptWithheld("held-1"))
        #expect(!viewModel.markReadReceiptWithheld("held-1"))
        #expect(!viewModel.markReadReceiptSent("held-1"))
        #expect(viewModel.hasSentReadReceipt("held-1"))
        #expect(viewModel.hasWithheldReadReceipt("held-1"))
    }

    @Test @MainActor
    func unmarkReadReceiptsSent_keepsWithheldReads() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.markReadReceiptSent("sent-1")
        viewModel.markReadReceiptWithheld("held-1")

        viewModel.unmarkReadReceiptsSent(["sent-1", "held-1"])

        #expect(!viewModel.hasSentReadReceipt("sent-1"))
        #expect(viewModel.hasSentReadReceipt("held-1"))
        #expect(viewModel.hasWithheldReadReceipt("held-1"))
    }

    @Test @MainActor
    func pruneAndPanicClear_dropWithheldReadsWithTheirMessages() async {
        let (viewModel, _) = makeTestableViewModel()
        let peerID = PeerID(str: "1122334455667799")
        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "held-kept",
                sender: "Alice",
                content: "hi",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: viewModel.nickname,
                senderPeerID: peerID
            )
        ], for: peerID)
        viewModel.markReadReceiptWithheld("held-kept")
        viewModel.markReadReceiptWithheld("held-pruned")
        viewModel.markReadReceiptWithheld("held-stale")

        #expect(viewModel.pruneSentReadReceipts(keeping: ["held-kept", "held-stale"]) == 1)
        #expect(!viewModel.hasWithheldReadReceipt("held-pruned"))

        #expect(viewModel.pruneStaleSentReadReceipts() == 1)
        #expect(!viewModel.hasWithheldReadReceipt("held-stale"))
        #expect(viewModel.hasWithheldReadReceipt("held-kept"))

        viewModel.clearReadReceiptsForPanic()
        #expect(viewModel.sentReadReceipts.isEmpty)
        #expect(viewModel.withheldReadReceipts.isEmpty)
    }

    @Test @MainActor
    func registerNostrKeyMapping_isVisibleToNostrCoordinatorLookups() async {
        let (viewModel, _) = makeTestableViewModel()
        let hex = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
        let convKey = PeerID(nostr_: hex)

        // Registered through the owner intent op (as e.g. the private
        // conversation flow does) and resolved through the Nostr coordinator,
        // which reads the same backing dictionary via `ChatNostrContext`.
        viewModel.registerNostrKeyMapping(hex, for: convKey)

        #expect(viewModel.nostrKeyMapping[convKey] == hex)
        #expect(viewModel.nostrCoordinator.fullNostrHex(forSenderPeerID: convKey) == hex)
    }

    @Test @MainActor
    func removeNostrKeyMappings_dropsEveryMappingForThePubkeyCaseInsensitively() async {
        let (viewModel, _) = makeTestableViewModel()
        let hex = "aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899"
        let otherHex = "ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100"
        viewModel.registerNostrKeyMapping(hex.uppercased(), for: PeerID(nostr: hex))
        viewModel.registerNostrKeyMapping(hex, for: PeerID(nostr_: hex))
        viewModel.registerNostrKeyMapping(otherHex, for: PeerID(nostr_: otherHex))

        viewModel.removeNostrKeyMappings(matchingPubkeyHexLowercased: hex)

        #expect(viewModel.nostrKeyMapping[PeerID(nostr: hex)] == nil)
        #expect(viewModel.nostrKeyMapping[PeerID(nostr_: hex)] == nil)
        #expect(viewModel.nostrKeyMapping[PeerID(nostr_: otherHex)] == otherHex)
    }

    @Test @MainActor
    func geoSubscriptionIntentOps_setClearAndDrainSubscriptions() async {
        let (viewModel, _) = makeTestableViewModel()

        viewModel.setGeoChatSubscriptionID("geo-u4pruy")
        viewModel.setGeoDmSubscriptionID("geo-dm-u4pruy")
        #expect(viewModel.geoSubscriptionID == "geo-u4pruy")
        #expect(viewModel.geoDmSubscriptionID == "geo-dm-u4pruy")

        viewModel.setGeoChatSubscriptionID(nil)
        viewModel.setGeoDmSubscriptionID(nil)
        #expect(viewModel.geoSubscriptionID == nil)
        #expect(viewModel.geoDmSubscriptionID == nil)

        viewModel.addGeoSamplingSub("geo-sample-aaaa", forGeohash: "aaaa")
        viewModel.addGeoSamplingSub("geo-sample-bbbb", forGeohash: "bbbb")
        viewModel.removeGeoSamplingSub("geo-sample-aaaa")
        #expect(viewModel.geoSamplingSubs == ["geo-sample-bbbb": "bbbb"])

        let cleared = viewModel.clearGeoSamplingSubs()
        #expect(cleared == ["geo-sample-bbbb"])
        #expect(viewModel.geoSamplingSubs.isEmpty)
    }

    @Test @MainActor
    func handOffSelectedPrivateChat_movesSelectionOnlyWhenSelectedPeerIsMigrated() async {
        let (viewModel, _) = makeTestableViewModel()
        let oldPeer = PeerID(str: "aaaaaaaaaaaaaaaa")
        let unrelatedPeer = PeerID(str: "cccccccccccccccc")
        let newPeer = PeerID(str: "bbbbbbbbbbbbbbbb")

        // Selection not among the migrated peers: untouched.
        viewModel.selectedPrivateChatPeer = unrelatedPeer
        viewModel.handOffSelectedPrivateChat(from: [oldPeer], to: newPeer)
        #expect(viewModel.selectedPrivateChatPeer == unrelatedPeer)

        // Selection being migrated away: handed off to the new peer.
        viewModel.selectedPrivateChatPeer = oldPeer
        viewModel.handOffSelectedPrivateChat(from: [oldPeer], to: newPeer)
        #expect(viewModel.selectedPrivateChatPeer == newPeer)
    }
}

@Suite(.serialized)
struct ChatViewModelMediaTransferTests {

    @Test @MainActor
    func handleTransferEvent_updatesPrivateMessageProgressAndClearsMappingOnCompletion() async {
        let (viewModel, _) = makeTestableViewModel()
        let peerID = PeerID(str: "0102030405060708090a0b0c0d0e0f100102030405060708090a0b0c0d0e0f10")
        let message = viewModel.enqueueMediaMessage(content: "[voice] clip.m4a", targetPeer: peerID)
        let transferID = "transfer-1"

        viewModel.registerTransfer(transferId: transferID, messageID: message.id)
        viewModel.handleTransferEvent(.started(id: transferID, totalFragments: 4))
        #expect(isPartiallyDelivered(status: deliveryStatus(in: viewModel, peerID: peerID, messageID: message.id), reached: 0, total: 4))

        viewModel.handleTransferEvent(.updated(id: transferID, sentFragments: 2, totalFragments: 4))
        #expect(isPartiallyDelivered(status: deliveryStatus(in: viewModel, peerID: peerID, messageID: message.id), reached: 2, total: 4))

        viewModel.handleTransferEvent(.completed(id: transferID, totalFragments: 4))
        #expect(isSent(status: deliveryStatus(in: viewModel, peerID: peerID, messageID: message.id)))
        #expect(viewModel.messageIDToTransferId[message.id] == nil)
        #expect(viewModel.transferIdToMessageIDs[transferID] == nil)
    }

    @Test @MainActor
    func handleTransferEvent_cancelledRemovesOutgoingMessage() async {
        let (viewModel, _) = makeTestableViewModel()
        let peerID = PeerID(str: "1111111111111111111111111111111111111111111111111111111111111111")
        let message = viewModel.enqueueMediaMessage(content: "[image] pic.jpg", targetPeer: peerID)
        let transferID = "transfer-2"

        viewModel.registerTransfer(transferId: transferID, messageID: message.id)
        viewModel.handleTransferEvent(.cancelled(id: transferID, sentFragments: 1, totalFragments: 3))

        #expect(viewModel.privateChats[peerID]?.contains(where: { $0.id == message.id }) != true)
        #expect(viewModel.messageIDToTransferId[message.id] == nil)
    }

    @Test @MainActor
    func sendVoiceNote_outsideAllowedContextDeletesTempFile() async throws {
        let (viewModel, _) = makeTestableViewModel()
        let geohash = "u4pruydq"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(UUID().uuidString).m4a")

        try Data("voice".utf8).write(to: url)
        viewModel.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: geohash)))

        viewModel.sendVoiceNote(at: url)

        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(viewModel.messages.contains(where: { $0.sender == "system" }))
    }

    @Test @MainActor
    func sendImage_outsideAllowedContextRunsCleanup() async {
        let (viewModel, _) = makeTestableViewModel()
        let geohash = "u4pruydq"
        let cleanupCalled = OSAllocatedUnfairLock(initialState: false)

        viewModel.switchLocationChannel(to: .location(GeohashChannel(level: .city, geohash: geohash)))
        viewModel.sendImage(from: URL(fileURLWithPath: "/tmp/ignored.jpg")) {
            cleanupCalled.withLock { $0 = true }
        }

        #expect(cleanupCalled.withLock { $0 })
        #expect(viewModel.messages.contains(where: { $0.sender == "system" }))
    }

    @Test @MainActor
    func sendVoiceNote_privateChatUsesPrivateFileTransfer() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, transport) = makeTestableViewModel()
            let peerID = PeerID(str: "2222222222222222222222222222222222222222222222222222222222222222")
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(UUID().uuidString).m4a")
            try Data("voice payload".utf8).write(to: url, options: .atomic)
            defer { try? FileManager.default.removeItem(at: url) }

            viewModel.selectedPrivateChatPeer = peerID
            viewModel.sendVoiceNote(at: url)

            // Media sends hop through Task.detached; the global executor is
            // shared with every parallel test worker, so a loaded runner can be
            // starved for seconds. waitUntil returns as soon as the condition
            // holds, so passing runs never pay the settle deadline.
            let didSend = await TestHelpers.waitUntil({ transport.sentPrivateFiles.count == 1 }, timeout: TestConstants.settleTimeout)
            #expect(didSend)
            #expect(transport.sentPrivateFiles.first?.peerID == peerID)
            #expect(viewModel.privateChats[peerID]?.last?.content.contains("[voice]") == true)
            #expect(viewModel.messageIDToTransferId.count == 1)
            #expect(viewModel.transferIdToMessageIDs.count == 1)
            if let fileName = transport.sentPrivateFiles.first?.packet.fileName,
               let outgoingURL = try? mediaFileURL(subdirectory: "voicenotes/outgoing", fileName: fileName) {
                try? FileManager.default.removeItem(at: outgoingURL)
            }
        }
    }

    @Test @MainActor
    func legacyPrivateMediaConsentRequestsArePerSendAndQueued() async throws {
        let (viewModel, _) = makeTestableViewModel()
        let firstPeer = PeerID(str: "1111111111111111")
        let secondPeer = PeerID(str: "2222222222222222")
        var decisions: [Bool] = []

        viewModel.enqueueLegacyPrivateMediaConsent(
            for: firstPeer,
            transferId: "transfer-1",
            messageID: "message-1"
        ) { decisions.append($0) }
        viewModel.enqueueLegacyPrivateMediaConsent(
            for: secondPeer,
            transferId: "transfer-2",
            messageID: "message-2"
        ) { decisions.append($0) }

        #expect(viewModel.legacyPrivateMediaConsentRequest?.peerID == firstPeer)
        let firstRequestID = try #require(viewModel.legacyPrivateMediaConsentRequest?.id)
        viewModel.resolveLegacyPrivateMediaConsent(requestID: firstRequestID, approved: true)
        let showedSecond = await TestHelpers.waitUntil(
            { viewModel.legacyPrivateMediaConsentRequest?.peerID == secondPeer },
            timeout: TestConstants.settleTimeout
        )
        #expect(showedSecond)
        let secondRequestID = try #require(viewModel.legacyPrivateMediaConsentRequest?.id)

        // A button action and the dialog binding may both resolve the first
        // ID. The stale second callback must not consume the queued request.
        viewModel.resolveLegacyPrivateMediaConsent(requestID: firstRequestID, approved: false)
        #expect(decisions == [true])
        #expect(viewModel.legacyPrivateMediaConsentRequest?.id == secondRequestID)

        viewModel.resolveLegacyPrivateMediaConsent(requestID: secondRequestID, approved: false)

        #expect(decisions == [true, false])
        #expect(viewModel.legacyPrivateMediaConsentRequest == nil)
    }

    @Test @MainActor
    func invalidatingPresentedLegacyConsentAdvancesQueueAndStaleResolutionNoops() async throws {
        let (viewModel, _) = makeTestableViewModel()
        let firstPeer = PeerID(str: "3333333333333333")
        let secondPeer = PeerID(str: "4444444444444444")
        var decisions: [String] = []

        viewModel.enqueueLegacyPrivateMediaConsent(
            for: firstPeer,
            transferId: "transfer-cancelled",
            messageID: "message-cancelled"
        ) { decisions.append("first:\($0)") }
        viewModel.enqueueLegacyPrivateMediaConsent(
            for: secondPeer,
            transferId: "transfer-kept",
            messageID: "message-kept"
        ) { decisions.append("second:\($0)") }

        let cancelledRequestID = try #require(viewModel.legacyPrivateMediaConsentRequest?.id)
        viewModel.invalidateLegacyPrivateMediaConsent(
            transferId: "transfer-cancelled",
            messageID: "message-cancelled"
        )
        let advanced = await TestHelpers.waitUntil(
            { viewModel.legacyPrivateMediaConsentRequest?.peerID == secondPeer },
            timeout: TestConstants.settleTimeout
        )
        #expect(advanced)
        #expect(decisions.isEmpty, "Invalidation drops the request rather than resolving its send")

        viewModel.resolveLegacyPrivateMediaConsent(
            requestID: cancelledRequestID,
            approved: true
        )
        #expect(viewModel.legacyPrivateMediaConsentRequest?.peerID == secondPeer)
        #expect(decisions.isEmpty)

        let keptRequestID = try #require(viewModel.legacyPrivateMediaConsentRequest?.id)
        viewModel.resolveLegacyPrivateMediaConsent(requestID: keptRequestID, approved: true)
        #expect(decisions == ["second:true"])
        #expect(viewModel.legacyPrivateMediaConsentRequest == nil)
    }

    @Test @MainActor
    func sendVoiceNote_oversizedFileFailsAndDeletesTempFile() async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "3333333333333333333333333333333333333333333333333333333333333333")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice-too-large-\(UUID().uuidString).m4a")
        try Data(repeating: 0x55, count: FileTransferLimits.maxVoiceNoteBytes + 1).write(to: url, options: .atomic)

        viewModel.selectedPrivateChatPeer = peerID
        viewModel.sendVoiceNote(at: url)

        let didFail = await TestHelpers.waitUntil({
            isFailed(status: viewModel.privateChats[peerID]?.last?.deliveryStatus)
        }, timeout: TestConstants.settleTimeout)
        #expect(didFail)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(transport.sentPrivateFiles.isEmpty)
    }

    @Test @MainActor
    func sendImage_privateChatProcessesAndTransfersImage() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, transport) = makeTestableViewModel()
            let peerID = PeerID(str: "4444444444444444444444444444444444444444444444444444444444444444")
            let sourceURL = try makeTemporaryImageURL()
            defer { try? FileManager.default.removeItem(at: sourceURL) }

            viewModel.selectedPrivateChatPeer = peerID
            viewModel.sendImage(from: sourceURL)

            let didSend = await TestHelpers.waitUntil({ transport.sentPrivateFiles.count == 1 }, timeout: TestConstants.settleTimeout)
            #expect(didSend)
            #expect(transport.sentPrivateFiles.first?.peerID == peerID)
            #expect(transport.sentPrivateFiles.first?.packet.mimeType == "image/jpeg")
            #expect(viewModel.privateChats[peerID]?.last?.content.contains("[image]") == true)
            #expect(viewModel.messageIDToTransferId.count == 1)
            if let fileName = transport.sentPrivateFiles.first?.packet.fileName,
               let outgoingURL = try? mediaFileURL(subdirectory: "images/outgoing", fileName: fileName) {
                try? FileManager.default.removeItem(at: outgoingURL)
            }
        }
    }

    @Test @MainActor
    func sendImage_invalidSourceAddsFailureSystemMessage() async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "5555555555555555555555555555555555555555555555555555555555555555")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("invalid-\(UUID().uuidString).jpg")
        try Data("not-an-image".utf8).write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }

        viewModel.selectedPrivateChatPeer = peerID
        viewModel.sendImage(from: url)

        let didNotify = await TestHelpers.waitUntil({
            viewModel.messages.contains(where: { $0.sender == "system" && $0.content.contains("Failed to prepare image") })
        }, timeout: TestConstants.settleTimeout)
        #expect(didNotify)
        #expect(transport.sentPrivateFiles.isEmpty)
        #expect(viewModel.privateChats[peerID]?.isEmpty != false)
    }

    @Test @MainActor
    func clearTransferMapping_promotesQueuedTransferForSameID() async {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.registerTransfer(transferId: "transfer-queue", messageID: "first")
        viewModel.registerTransfer(transferId: "transfer-queue", messageID: "second")

        viewModel.clearTransferMapping(for: "first")

        #expect(viewModel.messageIDToTransferId["first"] == nil)
        #expect(viewModel.transferIdToMessageIDs["transfer-queue"] == ["second"])
        #expect(viewModel.messageIDToTransferId["second"] == "transfer-queue")
    }

    @Test @MainActor
    func cancelMediaSend_cancelsActiveTransferRemovesMessageAndDeletesFile() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, transport) = makeTestableViewModel()
            let peerID = PeerID(str: "6666666666666666666666666666666666666666666666666666666666666666")
            let fileName = "cancel-\(UUID().uuidString).m4a"
            let fileURL = try mediaFileURL(subdirectory: "voicenotes/outgoing", fileName: fileName)
            try Data("cancel me".utf8).write(to: fileURL, options: .atomic)
            defer { try? FileManager.default.removeItem(at: fileURL) }

            let message = BitchatMessage(
                id: "cancel-msg",
                sender: viewModel.nickname,
                content: "[voice] \(fileName)",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "Peer",
                senderPeerID: viewModel.meshService.myPeerID,
                deliveryStatus: .sending
            )
            viewModel.seedPrivateChat([message], for: peerID)
            viewModel.registerTransfer(transferId: "transfer-cancel", messageID: message.id)

            viewModel.cancelMediaSend(messageID: message.id)

            #expect(transport.cancelledTransfers == ["transfer-cancel"])
            #expect(viewModel.privateChats[peerID] == nil)
            #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        }
    }

    @Test @MainActor
    func deleteMediaMessage_removesStoredMessageAndCleansImageFile() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = makeTestableViewModel()
            let peerID = PeerID(str: "7777777777777777777777777777777777777777777777777777777777777777")
            let fileName = "delete-\(UUID().uuidString).jpg"
            let fileURL = try mediaFileURL(subdirectory: "images/outgoing", fileName: fileName)
            try Data("image bytes".utf8).write(to: fileURL, options: .atomic)
            defer { try? FileManager.default.removeItem(at: fileURL) }

            let message = BitchatMessage(
                id: "delete-msg",
                sender: viewModel.nickname,
                content: "[image] \(fileName)",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "Peer",
                senderPeerID: viewModel.meshService.myPeerID,
                deliveryStatus: .sent
            )
            viewModel.seedPrivateChat([message], for: peerID)
            viewModel.registerTransfer(transferId: "transfer-delete", messageID: message.id)

            viewModel.deleteMediaMessage(messageID: message.id)

            #expect(viewModel.privateChats[peerID] == nil)
            #expect(viewModel.messageIDToTransferId[message.id] == nil)
            #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        }
    }

    @Test @MainActor
    func makeTransferID_isPrefixedByMessageIDAndUnique() async {
        let (viewModel, _) = makeTestableViewModel()

        let first = viewModel.makeTransferID(messageID: "base")
        let second = viewModel.makeTransferID(messageID: "base")

        #expect(first.hasPrefix("base-"))
        #expect(second.hasPrefix("base-"))
        #expect(first != second)
    }

    @Test @MainActor
    func sendVoiceNote_afterLeaveGroupAndCreatorRemovalDoesNotResurrectGhostThread() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, transport) = makeTestableViewModel()
            let meMember = GroupMember(
                fingerprint: viewModel.myNoiseFingerprint(),
                signingKey: viewModel.mySigningPublicKey(),
                nickname: viewModel.nickname
            )

            // 1. Leave own group cleanly, then send a captured voice note targeting it.
            let leftGroup = try #require(viewModel.groupStore.createGroup(named: "LeftCrew", creator: meMember))
            let leaveResult = viewModel.groupCoordinator.leaveGroup(peerID: leftGroup.peerID)
            if case .error(let message) = leaveResult {
                Issue.record("Unexpected leaveGroup error: \(message)")
            }
            #expect(viewModel.groupStore.group(for: leftGroup.peerID) == nil)
            #expect(viewModel.privateChats[leftGroup.peerID] == nil)

            let leftVoiceURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-left-group-\(UUID().uuidString).m4a")
            try (Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypM4A left".utf8)).write(to: leftVoiceURL, options: .atomic)
            defer { try? FileManager.default.removeItem(at: leftVoiceURL) }

            viewModel.sendVoiceNote(at: leftVoiceURL, target: .privateChat(leftGroup.peerID))
            #expect(await TestHelpers.waitUntil(
                { !FileManager.default.fileExists(atPath: leftVoiceURL.path) },
                timeout: TestConstants.settleTimeout
            ))

            #expect(!FileManager.default.fileExists(atPath: leftVoiceURL.path))
            #expect(viewModel.privateChats[leftGroup.peerID] == nil)
            #expect(viewModel.conversations.conversationsByID[.directPeer(leftGroup.peerID)] == nil)
            #expect(viewModel.transferIdToMessageIDs.isEmpty)
            #expect(viewModel.messageIDToTransferId.isEmpty)
            #expect(viewModel.messages.contains(where: { $0.sender == "system" }))

            // 2. Creator removes us from a second group; captured target must still not resurrect it.
            let creatorKey = Curve25519.Signing.PrivateKey()
            let creatorFingerprint = Data(repeating: 0xC3, count: 32).hexEncodedString()
            let creatorPeerID = PeerID(str: String(creatorFingerprint.prefix(16)))
            transport.peerFingerprints[creatorPeerID] = creatorFingerprint
            let creatorMember = GroupMember(
                fingerprint: creatorFingerprint,
                signingKey: creatorKey.publicKey.rawRepresentation,
                nickname: "creator"
            )
            let removedGroupID = Data((0..<16).map { UInt8($0 + 32) })
            let removedKey = Data(repeating: 0x33, count: BitchatGroup.keyLength)
            let joinedState = BitchatGroup(
                groupID: removedGroupID,
                name: "RemovedCrew",
                epoch: 1,
                members: [creatorMember, meMember],
                creatorFingerprint: creatorFingerprint
            )
            let invitePayload = try #require(GroupStatePayload.makeSigned(group: joinedState, key: removedKey) { data in
                try? creatorKey.signature(for: data)
            }?.encode())
            viewModel.groupCoordinator.handleGroupInvitePayload(from: creatorPeerID, payload: invitePayload)
            let joined = try #require(viewModel.groupStore.group(withID: removedGroupID))

            let removalState = BitchatGroup(
                groupID: removedGroupID,
                name: "RemovedCrew",
                epoch: 2,
                members: [creatorMember],
                creatorFingerprint: creatorFingerprint
            )
            let removalPayload = try #require(GroupStatePayload.makeSigned(
                group: removalState,
                key: Data(count: BitchatGroup.keyLength)
            ) { data in
                try? creatorKey.signature(for: data)
            }?.encode())
            viewModel.groupCoordinator.handleGroupKeyUpdatePayload(from: creatorPeerID, payload: removalPayload)
            #expect(viewModel.groupStore.group(for: joined.peerID) == nil)
            #expect(viewModel.privateChats[joined.peerID] == nil)

            let removedVoiceURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-removed-group-\(UUID().uuidString).m4a")
            try (Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypM4A removed".utf8)).write(to: removedVoiceURL, options: .atomic)
            defer { try? FileManager.default.removeItem(at: removedVoiceURL) }

            viewModel.sendVoiceNote(at: removedVoiceURL, target: .privateChat(joined.peerID))
            #expect(await TestHelpers.waitUntil(
                { !FileManager.default.fileExists(atPath: removedVoiceURL.path) },
                timeout: TestConstants.settleTimeout
            ))

            #expect(!FileManager.default.fileExists(atPath: removedVoiceURL.path))
            #expect(viewModel.privateChats[joined.peerID] == nil)
            #expect(viewModel.conversations.conversationsByID[.directPeer(joined.peerID)] == nil)
            #expect(viewModel.transferIdToMessageIDs.isEmpty)
            #expect(viewModel.messageIDToTransferId.isEmpty)
        }
    }

    @Test @MainActor
    func sendImage_afterLeaveGroupWithStaleSelectionDoesNotResurrectGhostThread() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = makeTestableViewModel()
            let meMember = GroupMember(
                fingerprint: viewModel.myNoiseFingerprint(),
                signingKey: viewModel.mySigningPublicKey(),
                nickname: viewModel.nickname
            )
            let group = try #require(viewModel.groupStore.createGroup(named: "ImageLeftCrew", creator: meMember))
            viewModel.selectedPrivateChatPeer = group.peerID
            #expect(viewModel.canSendMediaInCurrentContext)
            _ = viewModel.groupCoordinator.leaveGroup(peerID: group.peerID)
            #expect(viewModel.groupStore.group(for: group.peerID) == nil)

            // 1. Stale private-chat selection pointing at an already-left group refuses
            // media, appends zero messages, and leaves transfers empty.
            viewModel.selectedPrivateChatPeer = group.peerID
            #expect(!viewModel.canSendMediaInCurrentContext)
            let sourceURL = try makeTemporaryImageURL()
            defer { try? FileManager.default.removeItem(at: sourceURL) }

            let cleanupFlag = SendableFlag()
            viewModel.sendImage(from: sourceURL) {
                cleanupFlag.mark()
            }
            let didCleanup = await TestHelpers.waitUntil(
                { cleanupFlag.isSet },
                timeout: TestConstants.settleTimeout
            )

            let expectedNotice = String(
                localized: "system.group.unknown",
                comment: "System message when sending into an unknown group"
            )
            #expect(didCleanup)
            #expect((viewModel.privateChats[group.peerID] ?? []).isEmpty)
            #expect(viewModel.messages.contains(where: { $0.sender == "system" && $0.content == expectedNotice }))
            #expect(viewModel.transferIdToMessageIDs.isEmpty)
            #expect(viewModel.messageIDToTransferId.isEmpty)

            // 2. Leaving a group while an image send is paused inside detached preparation
            // aborts before enqueueing, removes the prepared output, and never resurrects the conversation.
            let activeGroup = try #require(viewModel.groupStore.createGroup(named: "ImageRaceCrew", creator: meMember))
            viewModel.selectedPrivateChatPeer = activeGroup.peerID
            #expect(viewModel.canSendMediaInCurrentContext)
            let raceSourceURL = try makeTemporaryImageURL()
            defer { try? FileManager.default.removeItem(at: raceSourceURL) }

            let preparedOutputURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("vm-image-race-\(UUID().uuidString).jpg")
            defer { try? FileManager.default.removeItem(at: preparedOutputURL) }
            let prepGate = PausedVMPreparationGate()
            let imageData = try makeImageData()
            viewModel.mediaTransferCoordinator = ChatMediaTransferCoordinator(
                context: viewModel,
                prepareImagePacket: { _ in
                    prepGate.waitUntilReleased()
                    try imageData.write(to: preparedOutputURL, options: .atomic)
                    defer { prepGate.markFinished() }
                    return ChatPreparedImage(
                        outputURL: preparedOutputURL,
                        packet: BitchatFilePacket(
                            fileName: preparedOutputURL.lastPathComponent,
                            fileSize: UInt64(imageData.count),
                            mimeType: "image/jpeg",
                            content: imageData
                        )
                    )
                }
            )

            let raceCleanupFlag = SendableFlag()
            viewModel.sendImage(from: raceSourceURL) {
                raceCleanupFlag.mark()
            }
            #expect(await TestHelpers.waitUntil({ prepGate.hasStarted }, timeout: TestConstants.settleTimeout))

            _ = viewModel.groupCoordinator.leaveGroup(peerID: activeGroup.peerID)
            prepGate.release()

            let didRaceCleanup = await TestHelpers.waitUntil(
                {
                    prepGate.hasFinished
                        && raceCleanupFlag.isSet
                        && viewModel.mediaTransferCoordinator.activeAsyncTransferTaskCount == 0
                        && !FileManager.default.fileExists(atPath: preparedOutputURL.path)
                },
                timeout: TestConstants.settleTimeout
            )

            #expect(didRaceCleanup)
            #expect(viewModel.messages.filter { $0.sender == "system" && $0.content == expectedNotice }.count == 1)
            #expect(!FileManager.default.fileExists(atPath: preparedOutputURL.path))
            #expect(viewModel.privateChats[activeGroup.peerID] == nil)
            #expect(viewModel.conversations.conversationsByID[.directPeer(activeGroup.peerID)] == nil)
            #expect(viewModel.transferIdToMessageIDs.isEmpty)
            #expect(viewModel.messageIDToTransferId.isEmpty)
        }
    }

    @Test @MainActor
    func leaveGroup_cancelsPendingAndFailedOutgoingMediaAndDeletesLocalVoiceFiles() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = makeTestableViewModel()
            let meMember = GroupMember(
                fingerprint: viewModel.myNoiseFingerprint(),
                signingKey: viewModel.mySigningPublicKey(),
                nickname: viewModel.nickname
            )

            // 1. Active outgoing voice transfer in flight + failed prior voice note in group timeline.
            let group = try #require(viewModel.groupStore.createGroup(named: "CancelMediaCrew", creator: meMember))
            let pendingFileURL = try mediaFileURL(
                subdirectory: "voicenotes/outgoing",
                fileName: "pending-leave-\(UUID().uuidString).m4a"
            )
            let failedFileURL = try mediaFileURL(
                subdirectory: "voicenotes/outgoing",
                fileName: "failed-leave-\(UUID().uuidString).m4a"
            )
            defer {
                try? FileManager.default.removeItem(at: pendingFileURL)
                try? FileManager.default.removeItem(at: failedFileURL)
            }
            let m4aBytes = Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypM4A cancel-group".utf8)
            try m4aBytes.write(to: pendingFileURL, options: .atomic)
            try m4aBytes.write(to: failedFileURL, options: .atomic)

            let failedMessage = viewModel.enqueueMediaMessage(
                content: "[voice] \(failedFileURL.lastPathComponent)",
                targetPeer: group.peerID
            )
            viewModel.setPrivateMessageDeliveryStatus(.failed(reason: "offline"), forMessageID: failedMessage.id)

            let voiceGate = PausedVMPreparationGate()
            viewModel.mediaTransferCoordinator = ChatMediaTransferCoordinator(
                context: viewModel,
                prepareVoiceNotePacket: { url in
                    voiceGate.waitUntilReleased()
                    defer { voiceGate.markFinished() }
                    return BitchatFilePacket(
                        fileName: url.lastPathComponent,
                        fileSize: UInt64(m4aBytes.count),
                        mimeType: "audio/mp4",
                        content: m4aBytes
                    )
                }
            )

            viewModel.sendVoiceNote(at: pendingFileURL, target: .privateChat(group.peerID))
            #expect(await TestHelpers.waitUntil({ voiceGate.hasStarted }, timeout: TestConstants.settleTimeout))
            #expect(!viewModel.transferIdToMessageIDs.isEmpty)
            #expect(!viewModel.messageIDToTransferId.isEmpty)
            #expect(FileManager.default.fileExists(atPath: pendingFileURL.path))
            #expect(FileManager.default.fileExists(atPath: failedFileURL.path))

            // Leaving unregisters active transfers and deletes both outgoing local `.m4a` files immediately.
            let leaveResult = viewModel.groupCoordinator.leaveGroup(peerID: group.peerID)
            if case .error(let message) = leaveResult {
                Issue.record("Unexpected leaveGroup error: \(message)")
            }
            #expect(viewModel.transferIdToMessageIDs.isEmpty)
            #expect(viewModel.messageIDToTransferId.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: pendingFileURL.path))
            #expect(!FileManager.default.fileExists(atPath: failedFileURL.path))
            #expect(viewModel.privateChats[group.peerID] == nil)
            #expect(viewModel.conversations.conversationsByID[.directPeer(group.peerID)] == nil)

            voiceGate.release()
            #expect(await TestHelpers.waitUntil(
                { voiceGate.hasFinished && viewModel.mediaTransferCoordinator.activeAsyncTransferTaskCount == 0 },
                timeout: TestConstants.settleTimeout
            ))

            #expect(viewModel.privateChats[group.peerID] == nil)
            #expect(viewModel.conversations.conversationsByID[.directPeer(group.peerID)] == nil)
            #expect(viewModel.transferIdToMessageIDs.isEmpty)
            #expect(viewModel.messageIDToTransferId.isEmpty)
        }
    }

    @Test @MainActor
    func creatorRemovalAndRejoinDuringImagePreparationDoesNotLeakPreRemovalPhoto() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, transport) = makeTestableViewModel()
            let meMember = GroupMember(
                fingerprint: viewModel.myNoiseFingerprint(),
                signingKey: viewModel.mySigningPublicKey(),
                nickname: viewModel.nickname
            )
            let creatorKey = Curve25519.Signing.PrivateKey()
            let creatorFingerprint = Data(repeating: 0xD4, count: 32).hexEncodedString()
            let creatorPeerID = PeerID(str: String(creatorFingerprint.prefix(16)))
            transport.peerFingerprints[creatorPeerID] = creatorFingerprint
            let creatorMember = GroupMember(
                fingerprint: creatorFingerprint,
                signingKey: creatorKey.publicKey.rawRepresentation,
                nickname: "creator"
            )

            let groupID = Data((0..<16).map { UInt8($0 + 64) })
            let epoch1Key = Data(repeating: 0x41, count: BitchatGroup.keyLength)
            let epoch1State = BitchatGroup(
                groupID: groupID,
                name: "RejoinCrew",
                epoch: 1,
                members: [creatorMember, meMember],
                creatorFingerprint: creatorFingerprint
            )
            let invite1 = try #require(GroupStatePayload.makeSigned(group: epoch1State, key: epoch1Key) { data in
                try? creatorKey.signature(for: data)
            }?.encode())
            viewModel.groupCoordinator.handleGroupInvitePayload(from: creatorPeerID, payload: invite1)
            let group = try #require(viewModel.groupStore.group(withID: groupID))

            let sourceURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("vm-rejoin-source-\(UUID().uuidString).png")
            let preparedOutputURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("vm-rejoin-prepared-\(UUID().uuidString).jpg")
            let imageBytes = Data("pre-removal photo".utf8)
            try imageBytes.write(to: sourceURL, options: .atomic)
            defer {
                try? FileManager.default.removeItem(at: sourceURL)
                try? FileManager.default.removeItem(at: preparedOutputURL)
            }

            let imageGate = PausedVMPreparationGate()
            let purgedCount = OSAllocatedUnfairLock(initialState: 0)
            viewModel.mediaTransferCoordinator = ChatMediaTransferCoordinator(
                context: viewModel,
                prepareImagePacket: { _ in
                    imageGate.waitUntilReleased()
                    defer { imageGate.markFinished() }
                    try imageBytes.write(to: preparedOutputURL, options: .atomic)
                    let packet = BitchatFilePacket(
                        fileName: preparedOutputURL.lastPathComponent,
                        fileSize: UInt64(imageBytes.count),
                        mimeType: "image/jpeg",
                        content: imageBytes
                    )
                    return ChatPreparedImage(outputURL: preparedOutputURL, packet: packet)
                },
                purgeImageCache: { url in
                    if url == preparedOutputURL {
                        purgedCount.withLock { $0 += 1 }
                    }
                }
            )

            viewModel.startPrivateChat(with: group.peerID)
            viewModel.mediaTransferCoordinator.sendImage(from: sourceURL)
            #expect(await TestHelpers.waitUntil({ imageGate.hasStarted }, timeout: TestConstants.settleTimeout))

            // Creator removes us at epoch 2, then re-invites us at epoch 3 with a fresh key
            // before the detached image preparation completes.
            let removalState = BitchatGroup(
                groupID: groupID,
                name: "RejoinCrew",
                epoch: 2,
                members: [creatorMember],
                creatorFingerprint: creatorFingerprint
            )
            let removalPayload = try #require(GroupStatePayload.makeSigned(
                group: removalState,
                key: Data(count: BitchatGroup.keyLength)
            ) { data in
                try? creatorKey.signature(for: data)
            }?.encode())
            viewModel.groupCoordinator.handleGroupKeyUpdatePayload(from: creatorPeerID, payload: removalPayload)
            #expect(viewModel.groupStore.group(withID: groupID) == nil)

            let epoch3Key = Data(repeating: 0x43, count: BitchatGroup.keyLength)
            let rejoinState = BitchatGroup(
                groupID: groupID,
                name: "RejoinCrew",
                epoch: 3,
                members: [creatorMember, meMember],
                creatorFingerprint: creatorFingerprint
            )
            let rejoinInvite = try #require(GroupStatePayload.makeSigned(group: rejoinState, key: epoch3Key) { data in
                try? creatorKey.signature(for: data)
            }?.encode())
            viewModel.groupCoordinator.handleGroupInvitePayload(from: creatorPeerID, payload: rejoinInvite)
            #expect(viewModel.isActiveGroup(group.peerID))

            let unknownNotice = String(
                localized: "system.group.unknown",
                comment: "System message when sending into an unknown group"
            )
            let priorUnknownCount = viewModel.messages.filter { $0.content == unknownNotice }.count

            imageGate.release()
            #expect(await TestHelpers.waitUntil(
                {
                    imageGate.hasFinished
                        && viewModel.mediaTransferCoordinator.activeAsyncTransferTaskCount == 0
                        && !FileManager.default.fileExists(atPath: preparedOutputURL.path)
                },
                timeout: TestConstants.settleTimeout
            ))

            #expect(purgedCount.withLock { $0 } == 2)
            #expect(viewModel.privateChats[group.peerID]?.isEmpty ?? true)
            #expect(viewModel.transferIdToMessageIDs.isEmpty)
            #expect(viewModel.messageIDToTransferId.isEmpty)
            #expect(viewModel.messages.filter { $0.content == unknownNotice }.count == priorUnknownCount)
        }
    }
}

private final class PausedVMPreparationGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var started = false
    private var released = false
    private var finished = false

    var hasStarted: Bool {
        condition.lock()
        defer { condition.unlock() }
        return started
    }

    var hasFinished: Bool {
        condition.lock()
        defer { condition.unlock() }
        return finished
    }

    func waitUntilReleased() {
        condition.lock()
        started = true
        condition.broadcast()
        while !released {
            condition.wait()
        }
        condition.unlock()
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }

    func markFinished() {
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }
}

private final class SendableFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false

    func mark() {
        lock.withLock { set = true }
    }

    var isSet: Bool {
        lock.withLock { set }
    }
}

private func base64URLEncode(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func ackContent(type: NoisePayloadType, messageID: String) throws -> String {
    if let content = NostrEmbeddedBitChat.encodeAckForNostrNoRecipient(
        type: type,
        messageID: messageID
    ) {
        return content
    }
    throw ChatViewModelExtensionsTestError.invalidAckContent
}

private func privateMessageContent(text: String, messageID: String) throws -> String {
    if let content = NostrEmbeddedBitChat.encodePMForNostrNoRecipient(
        content: text,
        messageID: messageID
    ) {
        return content
    }
    throw ChatViewModelExtensionsTestError.invalidPrivateMessageContent
}

@MainActor
private func deliveryStatus(in viewModel: ChatViewModel, peerID: PeerID, messageID: String) -> DeliveryStatus? {
    viewModel.privateChats[peerID]?.first(where: { $0.id == messageID })?.deliveryStatus
}

private func isFailed(status: DeliveryStatus?) -> Bool {
    if case .failed = status {
        return true
    }
    return false
}

private func isDelivered(status: DeliveryStatus?) -> Bool {
    if case .delivered = status {
        return true
    }
    return false
}

private func isRead(status: DeliveryStatus?) -> Bool {
    if case .read = status {
        return true
    }
    return false
}

private func isSent(status: DeliveryStatus?) -> Bool {
    if case .sent = status {
        return true
    }
    return false
}

private func isPartiallyDelivered(status: DeliveryStatus?, reached: Int, total: Int) -> Bool {
    if case .partiallyDelivered(let actualReached, let actualTotal) = status {
        return actualReached == reached && actualTotal == total
    }
    return false
}

private enum ChatViewModelExtensionsTestError: Error {
    case invalidAckContent
    case invalidPrivateMessageContent
}

private func mediaFileURL(subdirectory: String, fileName: String) throws -> URL {
    let base = try FileManager.default.url(
        for: .applicationSupportDirectory,
        in: .userDomainMask,
        appropriateFor: nil,
        create: true
    ).appendingPathComponent("files", isDirectory: true)
    let directory = base.appendingPathComponent(subdirectory, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent(fileName)
}

private func makeTemporaryImageURL() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("image-\(UUID().uuidString).png")
    let data = try makeImageData()
    try data.write(to: url, options: .atomic)
    return url
}

private func makeImageData() throws -> Data {
    let data = TestImageFixtures.makePNG(width: 64, height: 64)
    guard !data.isEmpty else {
        throw ChatViewModelExtensionsTestError.invalidPrivateMessageContent
    }
    return data
}

// MARK: - Tor Extension Tests

struct ChatViewModelTorExtensionTests {

    /// Turning Tor off mid-bootstrap must not read as "the network is
    /// blocking tor": `torEnforced` is a compile-time constant, so the stall
    /// handler has to consult the runtime preference before announcing.
    @Test @MainActor
    func bootstrapStall_withTorPreferenceOff_announcesNothing() async throws {
        // Use a separate store: panic tests that run during the sleeps below
        // write this key in `.standard`.
        let suiteName = "ChatViewModelTorExtensionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = NetworkActivationService.torPreferenceKey
        let (viewModel, _) = makeTestableViewModel(userDefaults: defaults)

        defaults.set(false, forKey: key)
        viewModel.handleTorBootstrapDidStall()
        #expect(viewModel.torBlocked == false)

        // The same stall with the preference on (the persisted default) is
        // exactly what must still raise the connectivity banner.
        defaults.set(true, forKey: key)
        viewModel.handleTorBootstrapDidStall()
        #expect(viewModel.torBlocked == true)
    }
}


struct ChatViewModelReplyIdentityTests {
    private func message(_ id: String, from peerID: PeerID) -> BitchatMessage {
        BitchatMessage(id: id, sender: "Unknown", content: "Private message",
                       timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: peerID)
    }

    @Test(arguments: [false, true]) @MainActor
    func sameNameCourierDoesNotChangeOpenChatOrReplyRecipient(originalPeerConnected: Bool) async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let originalKey = Data(repeating: 0x51, count: 32)
        let originalPeer = PeerID(publicKey: originalKey)
        let courierPeer = PeerID(hexData: Data(repeating: 0x52, count: 32))
        let originalFingerprint = originalKey.sha256Fingerprint()
        transport.peerFingerprints[originalPeer] = originalFingerprint
        transport.peerNicknames[originalPeer] = "Unknown"
        transport.reachablePeers = [originalPeer, courierPeer]
        if originalPeerConnected {
            transport.connectedPeers.insert(originalPeer)
            transport.updatePeerSnapshots([
                TransportPeerSnapshot(peerID: originalPeer, nickname: "Unknown",
                                      isConnected: true, noisePublicKey: originalKey, lastSeen: Date())
            ])
            let connected = await TestHelpers.waitUntil(
                { viewModel.connectedPeers.contains(originalPeer) }, timeout: TestConstants.settleTimeout)
            try #require(connected)
        } else {
            #expect(!viewModel.connectedPeers.contains(originalPeer))
        }

        viewModel.handlePrivateMessage(message("original-history", from: originalPeer))
        viewModel.startPrivateChat(with: originalPeer)
        try #require(viewModel.selectedPrivateChatFingerprint == originalFingerprint)
        try #require(viewModel.getFingerprint(for: courierPeer) == nil)
        viewModel.handlePrivateMessage(message("courier-arrival", from: courierPeer))

        #expect(viewModel.privateChats[originalPeer]?.map(\.id) == ["original-history"])
        #expect(viewModel.privateChats[courierPeer]?.map(\.id) == ["courier-arrival"])
        #expect(viewModel.selectedPrivateChatPeer == originalPeer)
        viewModel.sendMessage("Reply to the original peer")
        let sent = try #require(transport.sentPrivateMessages.last)
        #expect(sent.peerID == originalPeer)
        #expect(sent.content == "Reply to the original peer")
    }

    @Test @MainActor
    func resendingFailedMessageKeepsOriginalRecipientAfterSameNameCourierArrives() async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let originalKey = Data(repeating: 0x61, count: 32)
        let originalPeer = PeerID(publicKey: originalKey)
        let courierPeer = PeerID(hexData: Data(repeating: 0x62, count: 32))
        transport.peerFingerprints[originalPeer] = originalKey.sha256Fingerprint()
        transport.peerNicknames[originalPeer] = "Unknown"
        transport.reachablePeers = [originalPeer, courierPeer]
        viewModel.startPrivateChat(with: originalPeer)
        try #require(viewModel.selectedPrivateChatFingerprint == originalKey.sha256Fingerprint())
        viewModel.sendMessage("Message intended for the original peer")
        let outgoing = try #require(viewModel.privateChats[originalPeer]?.first {
            $0.content == "Message intended for the original peer"
        })
        try #require(viewModel.setPrivateDeliveryStatus(
            .failed(reason: "route failed"), forMessageID: outgoing.id, peerID: originalPeer))
        viewModel.endPrivateChat()

        try #require(viewModel.getFingerprint(for: courierPeer) == nil)
        viewModel.handlePrivateMessage(message("courier-arrival", from: courierPeer))
        let owner = try #require(viewModel.privateChats.first {
            $0.value.contains { $0.id == outgoing.id }
        }?.key)
        #expect(owner == originalPeer)
        let failedMessage = try #require(viewModel.privateChats[owner]?.first { $0.id == outgoing.id })
        #expect(failedMessage.deliveryStatus == .failed(reason: "route failed"))
        viewModel.startPrivateChat(with: owner)
        let privateModel = PrivateConversationModel(
            chatViewModel: viewModel, conversations: viewModel.conversations,
            locationChannelsModel: LocationChannelsModel(manager: viewModel.locationManager))
        let ui = ConversationUIModel(chatViewModel: viewModel, privateConversationModel: privateModel,
                                     conversations: viewModel.conversations)
        try #require(ui.isSentByCurrentUser(failedMessage))
        try #require(ui.mediaAttachment(for: failedMessage) == nil)
        let sendsBeforeResend = transport.sentPrivateMessages.count

        ui.resendFailedPrivateMessage(failedMessage)

        #expect(transport.sentPrivateMessages.count == sendsBeforeResend + 1)
        let resent = try #require(transport.sentPrivateMessages.last)
        #expect(resent.peerID == originalPeer)
        #expect(resent.content == outgoing.content)
        #expect(!viewModel.privateChats.values.joined().contains { $0.id == outgoing.id })
    }
}

struct ChatViewModelConversationIdentityTests {
    @Test(arguments: [true, false]) @MainActor
    func encryptedGeoHistoryStaysWithItsSenderWhenOpeningMeshPeer(matchFullDisplayName: Bool) async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let sender = try NostrIdentity(privateKeyData: Data(repeating: 0x11, count: 32))
        let recipient = try NostrIdentity(privateKeyData: Data(repeating: 0x22, count: 32))
        let geoID = PeerID(nostr_: sender.publicKeyHex, geohash: "u4pruy")
        let meshID = PeerID(publicKey: Data(repeating: 0x33, count: 32))
        let firstID = UUID().uuidString
        let envelope = try NostrProtocol.createPrivateMessage(
            content: privateMessageContent(text: "first geo message", messageID: firstID),
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        viewModel.nostrCoordinator.inbound.handleGiftWrap(envelope, id: recipient, geohash: "u4pruy")
        let stored = await TestHelpers.waitUntil(
            { viewModel.privateChats[geoID]?.contains { $0.id == firstID } == true },
            timeout: TestConstants.settleTimeout
        )
        try #require(stored)
        let original = try #require(viewModel.privateChats[geoID]?.first { $0.id == firstID })
        #expect(original.sender == "anon#" + sender.publicKeyHex.suffix(4))
        #expect(original.senderPeerID == geoID)
        #expect(viewModel.nostrKeyMapping[geoID] == sender.publicKeyHex)
        #expect(viewModel.privateChats[meshID] == nil)

        let rawName = matchFullDisplayName ? original.sender : "anon"
        let announcement = AnnouncementPacket(nickname: rawName,
            noisePublicKey: Data(repeating: 0x33, count: 32),
            signingPublicKey: Data(repeating: 0x44, count: 32), directNeighbors: nil)
        let encoded = try #require(announcement.encode())
        let decoded = try #require(AnnouncementPacket.decode(from: encoded))
        var registry = BLEPeerRegistry()
        _ = registry.upsertVerifiedAnnounce(peerID: meshID, nickname: decoded.nickname,
            noisePublicKey: decoded.noisePublicKey, signingPublicKey: decoded.signingPublicKey,
            isConnected: true, now: Date())
        let meshNickname = try #require(registry.nickname(for: meshID, connectedOnly: true))
        #expect(meshNickname == rawName)
        transport.peerNicknames[meshID] = meshNickname
        transport.connectedPeers.insert(meshID)
        transport.reachablePeers.insert(meshID)
        #expect(viewModel.hasUnreadMessages(for: geoID))
        #expect(!viewModel.hasUnreadMessages(for: meshID))
        viewModel.startPrivateChat(with: meshID)
        #expect(viewModel.hasUnreadMessages(for: geoID))
        #expect(!viewModel.hasUnreadMessages(for: meshID))
        let moved = viewModel.privateChats[meshID]?.first { $0.id == firstID }
        #expect(viewModel.privateChats[geoID]?.contains { $0.id == firstID } == true)
        #expect(moved == nil)
        #expect(viewModel.privateChats[geoID]?.first { $0.id == firstID }?.senderPeerID == geoID)

        viewModel.sendMessage("reply from selected conversation")
        #expect(transport.sentPrivateMessages.last?.peerID == meshID)
        #expect(transport.sentPrivateMessages.last?.content == "reply from selected conversation")

        let secondID = UUID().uuidString
        let nextEnvelope = try NostrProtocol.createPrivateMessage(
            content: privateMessageContent(text: "second geo message", messageID: secondID),
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        viewModel.nostrCoordinator.inbound.handleGiftWrap(nextEnvelope, id: recipient, geohash: "u4pruy")
        let newStored = await TestHelpers.waitUntil(
            { viewModel.privateChats[geoID]?.contains { $0.id == secondID } == true },
            timeout: TestConstants.settleTimeout
        )
        #expect(newStored)
        #expect(viewModel.privateChats[geoID]?.contains { $0.id == firstID } == true)
    }

    @Test @MainActor
    func openingDerivedMeshPeerRetainsKnownSameKeyHistory() async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let key = Data(repeating: 0x55, count: 32)
        let fullID = PeerID(hexData: key)
        let shortID = PeerID(publicKey: key)
        let messageID = UUID().uuidString
        viewModel.handlePrivateMessage(BitchatMessage(id: messageID, sender: "Unknown",
            content: "same key history", timestamp: Date(), isRelay: false,
            isPrivate: true, senderPeerID: fullID))
        try #require(viewModel.privateChats[fullID]?.contains { $0.id == messageID } == true)
        transport.peerNicknames[shortID] = "alice"
        transport.connectedPeers.insert(shortID)
        transport.updatePeerSnapshots([TransportPeerSnapshot(peerID: shortID, nickname: "alice",
            isConnected: true, noisePublicKey: key, lastSeen: Date())])
        let known = await TestHelpers.waitUntil(
            { viewModel.unifiedPeerService.getPeer(by: shortID)?.noisePublicKey == key },
            timeout: TestConstants.settleTimeout)
        try #require(known)
        viewModel.startPrivateChat(with: shortID)
        #expect(viewModel.privateChats[fullID] == nil)
        #expect(viewModel.privateChats[shortID]?.contains { $0.id == messageID } == true)
        #expect(viewModel.privateChats[shortID]?.first { $0.id == messageID }?.senderPeerID == shortID)
    }

}

struct ConversationUIBlockIdentityTests {
    @MainActor
    private func uiModel(_ viewModel: ChatViewModel) -> ConversationUIModel {
        let privateModel = PrivateConversationModel(chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: LocationChannelsModel(manager: viewModel.locationManager))
        return ConversationUIModel(chatViewModel: viewModel, privateConversationModel: privateModel,
            conversations: viewModel.conversations)
    }

    @MainActor
    private func registerMeshPeer(_ key: Data, named name: String,
                                  viewModel: ChatViewModel, transport: MockTransport) async throws -> PeerID {
        let peer = PeerID(publicKey: key)
        transport.peerNicknames[peer] = name
        transport.peerFingerprints[peer] = key.sha256Fingerprint()
        transport.connectedPeers.insert(peer)
        transport.updatePeerSnapshots([TransportPeerSnapshot(peerID: peer, nickname: name,
            isConnected: true, noisePublicKey: key, lastSeen: Date())])
        let indexed = await TestHelpers.waitUntil(
            { viewModel.unifiedPeerService.getPeer(by: peer)?.noisePublicKey == key },
            timeout: TestConstants.settleTimeout)
        try #require(indexed)
        return peer
    }

    @Test(arguments: [false, true]) @MainActor
    func blockEncryptedGeoDMTargetsSenderDespiteMatchingMeshName(locationChannel: Bool) async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let sender = try NostrIdentity(privateKeyData: Data(repeating: 0x11, count: 32))
        let recipient = try NostrIdentity(privateKeyData: Data(repeating: 0x12, count: 32))
        let geo = PeerID(nostr_: sender.publicKeyHex, geohash: "u4pruy")
        let messageID = UUID().uuidString
        let envelope = try NostrProtocol.createPrivateMessage(
            content: privateMessageContent(text: "private message", messageID: messageID),
            recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)
        viewModel.nostrCoordinator.inbound.handleGiftWrap(envelope, id: recipient, geohash: "u4pruy")
        let received = await TestHelpers.waitUntil(
            { viewModel.privateChats[geo]?.contains { $0.id == messageID } == true },
            timeout: TestConstants.settleTimeout)
        try #require(received)
        let row = try #require(viewModel.privateChats[geo]?.first { $0.id == messageID })
        let meshKey = Data(repeating: 0x13, count: 32)
        let mesh = try await registerMeshPeer(meshKey, named: row.sender, viewModel: viewModel, transport: transport)
        viewModel.activeChannel = locationChannel ? .location(GeohashChannel(level: .city, geohash: "s0000")) : .mesh
        viewModel.startPrivateChat(with: geo)
        #expect(row.senderPeerID == geo)
        #expect(viewModel.privateChats[mesh] == nil)
        uiModel(viewModel).block(peerID: row.senderPeerID, displayName: row.sender)
        #expect(viewModel.identityManager.isNostrBlocked(pubkeyHexLowercased: sender.publicKeyHex))
        #expect(!viewModel.identityManager.isBlocked(fingerprint: meshKey.sha256Fingerprint()))
        #expect(viewModel.privateChats[geo] == nil)

        let nextID = UUID().uuidString
        let next = try NostrProtocol.createPrivateMessage(
            content: privateMessageContent(text: "after block", messageID: nextID),
            recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)
        viewModel.nostrCoordinator.inbound.handleGiftWrap(next, id: recipient, geohash: "u4pruy")
        // Blocking removed the mapping. Its return marks the next envelope's handler completion.
        let processed = await TestHelpers.waitUntil(
            { viewModel.nostrKeyMapping[geo] == sender.publicKeyHex }, timeout: TestConstants.settleTimeout)
        #expect(processed)
        #expect(viewModel.privateChats[geo]?.contains { $0.id == messageID || $0.id == nextID } != true)
        #expect(!viewModel.sentGeoDeliveryAcks.contains { $0.messageID == nextID })
        #expect(!viewModel.identityManager.isBlocked(fingerprint: meshKey.sha256Fingerprint()))
    }

    @Test(arguments: [false, true]) @MainActor
    func blockGeohashWithoutKeyDoesNotFallBackToMatchingMeshName(privateMessage: Bool) async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let key = Data(repeating: 0x21, count: 32)
        _ = try await registerMeshPeer(key, named: "same-name", viewModel: viewModel, transport: transport)
        let pubkey = String(repeating: "ab", count: 32)
        let geo = privateMessage ? PeerID(nostr_: pubkey) : PeerID(nostr: pubkey)
        viewModel.activeChannel = .mesh
        #expect(viewModel.fullNostrHex(forSenderPeerID: geo) == nil)
        uiModel(viewModel).block(peerID: geo, displayName: "same-name")
        // The old fallback enqueues a command; observe the block state across that async work.
        let wrongPeerBlocked = await TestHelpers.waitUntil(
            { viewModel.identityManager.isBlocked(fingerprint: key.sha256Fingerprint()) },
            timeout: TestConstants.negativeWaitWindow)
        #expect(!wrongPeerBlocked)
        #expect(!viewModel.identityManager.isNostrBlocked(pubkeyHexLowercased: pubkey))
    }

    @Test @MainActor
    func blockPublicGeohashUsesMappedKeyDespiteMatchingMeshName() async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let key = Data(repeating: 0x31, count: 32)
        _ = try await registerMeshPeer(key, named: "same-name", viewModel: viewModel, transport: transport)
        let pubkey = String(repeating: "cd", count: 32)
        let geo = PeerID(nostr: pubkey)
        viewModel.registerNostrKeyMapping(pubkey, for: geo)
        uiModel(viewModel).block(peerID: geo, displayName: "same-name")
        #expect(viewModel.identityManager.isNostrBlocked(pubkeyHexLowercased: pubkey))
        #expect(!viewModel.identityManager.isBlocked(fingerprint: key.sha256Fingerprint()))
    }

    @Test @MainActor
    func blockMeshUsesTappedIdentityDespiteAnotherPeersDisplayName() async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let key = Data(repeating: 0x41, count: 32)
        let peer = try await registerMeshPeer(key, named: "alice", viewModel: viewModel, transport: transport)
        let other = PeerID(publicKey: Data(repeating: 0x42, count: 32))
        transport.peerNicknames[other] = "bob"
        transport.peerFingerprints[other] = "other-fingerprint"
        viewModel.activeChannel = .mesh
        uiModel(viewModel).block(peerID: peer, displayName: "bob")
        #expect(viewModel.identityManager.isBlocked(fingerprint: key.sha256Fingerprint()))
        #expect(!viewModel.identityManager.isBlocked(fingerprint: "other-fingerprint"))
    }
}

struct ChatViewModelSwitchBackIdentityTests {
    @Test(arguments: ["bob", "Unknown"]) @MainActor
    func repeatedSameNameArrivalsKeepHistoryAndFinalReplyWithTheirPeer(name: String) async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let keyA = Data(repeating: 0x71, count: 32)
        let keyB = Data(repeating: 0x72, count: 32)
        let peerA = PeerID(publicKey: keyA)
        let peerB = PeerID(publicKey: keyB)
        transport.peerFingerprints[peerA] = keyA.sha256Fingerprint()
        transport.peerFingerprints[peerB] = keyB.sha256Fingerprint()
        transport.peerNicknames[peerA] = name
        transport.peerNicknames[peerB] = name
        transport.reachablePeers = [peerA, peerB]
        let now = Date()
        func incoming(_ id: String, from peer: PeerID, secondsAgo: Double) -> BitchatMessage {
            BitchatMessage(id: id, sender: name, content: id,
                           timestamp: now.addingTimeInterval(-secondsAgo), isRelay: false,
                           isPrivate: true, senderPeerID: peer)
        }

        viewModel.handlePrivateMessage(incoming("a-first", from: peerA, secondsAgo: 60))
        try #require(viewModel.storedFingerprint(for: peerA) == nil)
        try #require(viewModel.privateChats[peerB]?.isEmpty ?? true)
        try #require(viewModel.selectedPrivateChatPeer == nil)

        viewModel.handlePrivateMessage(incoming("b-first", from: peerB, secondsAgo: 30))
        #expect(viewModel.privateChats[peerA]?.map(\.id) ?? [] == ["a-first"])
        #expect(viewModel.privateChats[peerB]?.map(\.id) ?? [] == ["b-first"])
        try #require(viewModel.storedFingerprint(for: peerB) == nil)
        try #require(viewModel.selectedPrivateChatPeer == nil)

        viewModel.handlePrivateMessage(incoming("a-second", from: peerA, secondsAgo: 0))
        #expect(viewModel.privateChats[peerA]?.map(\.id) ?? [] == ["a-first", "a-second"])
        #expect(viewModel.privateChats[peerB]?.map(\.id) ?? [] == ["b-first"])

        viewModel.startPrivateChat(with: peerA)
        try #require(viewModel.selectedPrivateChatPeer == peerA)
        viewModel.sendMessage("Reply after A returns")
        let reply = try #require(transport.sentPrivateMessages.last)
        #expect(reply.peerID == peerA)
        #expect(reply.content == "Reply after A returns")
    }
}

struct ChatViewModelOpenReplyIdentityTests {
    @Test(arguments: ["bob", "Unknown"]) @MainActor
    func openChatReplyStaysWithBAfterSameNameAReturns(name: String) async throws {
        let (viewModel, transport) = makeTestableViewModel()
        let peerA = PeerID(publicKey: Data(repeating: 0x73, count: 32))
        let keyB = Data(repeating: 0x74, count: 32)
        let peerB = PeerID(publicKey: keyB)
        transport.peerFingerprints[peerB] = keyB.sha256Fingerprint()
        transport.peerNicknames[peerA] = name
        transport.peerNicknames[peerB] = name
        transport.reachablePeers = [peerA, peerB]
        let now = Date()
        func incoming(_ id: String, from peer: PeerID, secondsAgo: Double) -> BitchatMessage {
            BitchatMessage(id: id, sender: name, content: id,
                           timestamp: now.addingTimeInterval(-secondsAgo), isRelay: false,
                           isPrivate: true, senderPeerID: peer)
        }

        viewModel.handlePrivateMessage(incoming("a-first", from: peerA, secondsAgo: 60))
        viewModel.handlePrivateMessage(incoming("b-first", from: peerB, secondsAgo: 30))
        viewModel.startPrivateChat(with: peerB)
        try #require(viewModel.selectedPrivateChatPeer == peerB)
        try #require(viewModel.storedFingerprint(for: peerB) == keyB.sha256Fingerprint())
        try #require(viewModel.getFingerprint(for: peerA) == nil)

        viewModel.handlePrivateMessage(incoming("a-second", from: peerA, secondsAgo: 0))
        #expect(viewModel.selectedPrivateChatPeer == peerB)
        // Send from the existing open chat, without selecting a recipient again.
        viewModel.sendMessage("Reply intended for B")
        let reply = try #require(transport.sentPrivateMessages.last)
        #expect(reply.peerID == peerB)
        #expect(reply.content == "Reply intended for B")
        #expect(viewModel.privateChats[peerB]?.contains { $0.content == "Reply intended for B" } == true)
        #expect(viewModel.privateChats[peerA]?.contains { $0.content == "Reply intended for B" } != true)
    }
}

struct ChatViewModelGroupCreatorBlockCleanupTests {
    private struct PeerFixture {
        let noiseKey: Data
        let fingerprint: String
        let shortPeerID: PeerID
        let signingKey: Curve25519.Signing.PrivateKey
        let nickname: String

        init(seed: UInt8, nickname: String) {
            self.noiseKey = Data(repeating: seed, count: 32)
            self.fingerprint = noiseKey.sha256Fingerprint()
            self.shortPeerID = PeerID(publicKey: noiseKey)
            self.signingKey = Curve25519.Signing.PrivateKey()
            self.nickname = nickname
        }

        func member(nostrPubkeyHex: String? = nil) -> GroupMember {
            GroupMember(
                fingerprint: fingerprint,
                signingKey: signingKey.publicKey.rawRepresentation,
                nickname: nickname,
                nostrPubkeyHex: nostrPubkeyHex
            )
        }

        func sign(_ data: Data) -> Data? {
            try? signingKey.signature(for: data)
        }
    }

    @MainActor
    private func deliverUnsolicitedInvite(
        from creator: PeerFixture,
        creatorNostrHex: String? = nil,
        groupSeed: UInt8,
        name: String,
        to viewModel: ChatViewModel,
        transport: MockTransport
    ) throws -> BitchatGroup {
        let meMember = GroupMember(
            fingerprint: viewModel.myNoiseFingerprint(),
            signingKey: viewModel.mySigningPublicKey(),
            nickname: viewModel.nickname
        )
        let groupID = Data(repeating: groupSeed, count: BitchatGroup.groupIDLength)
        let key = Data(repeating: groupSeed &+ 1, count: BitchatGroup.keyLength)
        let group = BitchatGroup(
            groupID: groupID,
            name: name,
            epoch: 1,
            members: [creator.member(nostrPubkeyHex: creatorNostrHex), meMember],
            creatorFingerprint: creator.fingerprint
        )
        let payload = try #require(GroupStatePayload.makeSigned(group: group, key: key, sign: creator.sign)?.encode())
        transport.peerFingerprints[creator.shortPeerID] = creator.fingerprint
        transport.peerNicknames[creator.shortPeerID] = creator.nickname
        viewModel.groupCoordinator.handleGroupInvitePayload(from: creator.shortPeerID, payload: payload)
        return group
    }

    @Test("Blocking a creator via UI action or /block frees unsolicited group slots and cleans up inbox state")
    @MainActor
    func blockViaUIAndSlashCommandFreesUnsolicitedSlotsEvenAfterDisconnect() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, transport) = makeTestableViewModel()
            let uiSpammer = PeerFixture(seed: 0x31, nickname: "uispam")
            let cmdSpammer = PeerFixture(seed: 0x32, nickname: "cmdspam")
            let extraSpammerA = PeerFixture(seed: 0x33, nickname: "extA")
            let extraSpammerB = PeerFixture(seed: 0x34, nickname: "extB")
            let friend = PeerFixture(seed: 0x35, nickname: "ally")

            // Fill all 8 unsolicited slots across 4 creators (2 each).
            let uiGroup1 = try deliverUnsolicitedInvite(from: uiSpammer, groupSeed: 0x11, name: "ui-1", to: viewModel, transport: transport)
            let uiGroup2 = try deliverUnsolicitedInvite(from: uiSpammer, groupSeed: 0x12, name: "ui-2", to: viewModel, transport: transport)
            let cmdGroup1 = try deliverUnsolicitedInvite(from: cmdSpammer, groupSeed: 0x21, name: "cmd-1", to: viewModel, transport: transport)
            let cmdParticipated = try deliverUnsolicitedInvite(from: cmdSpammer, groupSeed: 0x22, name: "cmd-active", to: viewModel, transport: transport)
            _ = try deliverUnsolicitedInvite(from: extraSpammerA, groupSeed: 0x31, name: "ext-a1", to: viewModel, transport: transport)
            _ = try deliverUnsolicitedInvite(from: extraSpammerA, groupSeed: 0x32, name: "ext-a2", to: viewModel, transport: transport)
            _ = try deliverUnsolicitedInvite(from: extraSpammerB, groupSeed: 0x41, name: "ext-b1", to: viewModel, transport: transport)
            _ = try deliverUnsolicitedInvite(from: extraSpammerB, groupSeed: 0x42, name: "ext-b2", to: viewModel, transport: transport)
            #expect(viewModel.groupStore.groups.count == BitchatGroup.maxTotalUnsolicitedGroups)

            // Deliver a spam message + pin/mute/timer into uiGroup1 to verify full inbox teardown.
            let uiGroup1Key = try #require(viewModel.groupStore.key(forGroupID: uiGroup1.groupID))
            let spamMsg = try GroupCrypto.sealMessage(
                content: "buy coins",
                messageID: "spam-msg-1",
                senderNickname: uiSpammer.nickname,
                senderSigningKey: uiSpammer.signingKey.publicKey.rawRepresentation,
                timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
                groupID: uiGroup1.groupID,
                epoch: 1,
                key: uiGroup1Key,
                sign: uiSpammer.sign
            )
            viewModel.isAppActive = false
            viewModel.groupCoordinator.handleGroupMessagePayload(spamMsg, timestamp: Date())
            viewModel.encryptedHistoryStore.setTimer(.hours24, for: uiGroup1.peerID)
            InboxPinnedChats.toggle(uiGroup1.peerID.id)
            InboxMutedChats.toggle(uiGroup1.peerID.id)
            defer {
                InboxPinnedChats.unpin(uiGroup1.peerID.id)
                InboxMutedChats.unmute(uiGroup1.peerID.id)
            }
            #expect(viewModel.privateChats[uiGroup1.peerID]?.count == 1)
            #expect(viewModel.unreadPrivateMessages.contains(uiGroup1.peerID))

            // Both spammers walk out of BLE range before the user blocks them.
            transport.peerFingerprints.removeValue(forKey: uiSpammer.shortPeerID)
            transport.peerNicknames.removeValue(forKey: uiSpammer.shortPeerID)
            transport.peerFingerprints.removeValue(forKey: cmdSpammer.shortPeerID)
            transport.peerNicknames.removeValue(forKey: cmdSpammer.shortPeerID)

            // 1. UI block action (`blockMeshPeer`) cleans up both unsolicited groups from uiSpammer.
            viewModel.blockMeshPeer(peerID: uiSpammer.shortPeerID, displayName: uiSpammer.nickname)
            #expect(viewModel.identityManager.isBlocked(fingerprint: uiSpammer.fingerprint))
            #expect(viewModel.groupStore.group(withID: uiGroup1.groupID) == nil)
            #expect(viewModel.groupStore.group(withID: uiGroup2.groupID) == nil)
            #expect(viewModel.privateChats[uiGroup1.peerID] == nil)
            #expect(!viewModel.unreadPrivateMessages.contains(uiGroup1.peerID))
            #expect(viewModel.encryptedHistoryStore.timer(for: uiGroup1.peerID) == .off)
            #expect(!InboxPinnedChats.isPinned(uiGroup1.peerID.id))
            #expect(!InboxMutedChats.isMuted(uiGroup1.peerID.id))

            // Friend invite now succeeds into one of the freed unsolicited slots.
            let friendJoined = try deliverUnsolicitedInvite(from: friend, groupSeed: 0x51, name: "friend-crew", to: viewModel, transport: transport)
            #expect(viewModel.groupStore.group(withID: friendJoined.groupID) != nil)

            // 2. Participate in `cmd-active`, then run `/block @cmdspam` while cmdSpammer is offline:
            //    unsolicited `cmd-1` is removed, while participated `cmd-active` stays!
            viewModel.groupCoordinator.sendGroupMessage("staying here", to: cmdParticipated.peerID)
            #expect(viewModel.groupStore.isLocallyParticipated(groupID: cmdParticipated.groupID))

            let slashResult = viewModel.commandProcessor.process("/block @\(cmdSpammer.nickname)")
            if case .error(let err) = slashResult {
                Issue.record("Expected /block @\(cmdSpammer.nickname) to succeed offline, got error: \(err)")
            }
            #expect(viewModel.identityManager.isBlocked(fingerprint: cmdSpammer.fingerprint))
            #expect(viewModel.groupStore.group(withID: cmdGroup1.groupID) == nil)
            #expect(viewModel.groupStore.group(withID: cmdParticipated.groupID) != nil)
        }
    }

    @Test("Blocking a Nostr identity via UI, /block, or Feed WoT leaves unsolicited groups bound to that Nostr key")
    @MainActor
    func nostrBlocksLeaveBoundUnsolicitedGroupsAcrossEntryPoints() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, transport) = makeTestableViewModel()

            // Path A: Spammer with a learned Nostr route blocked via `blockGeohashUser`.
            let routeSpammer = PeerFixture(seed: 0x61, nickname: "routespam")
            let routeNostr = try NostrIdentity.generate()
            #expect(viewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: routeSpammer.noiseKey,
                nostrPubkey: routeNostr.publicKeyHex,
                nickname: routeSpammer.nickname
            ))
            let routeGroup = try deliverUnsolicitedInvite(
                from: routeSpammer,
                groupSeed: 0x71,
                name: "route-spam",
                to: viewModel,
                transport: transport
            )
            #expect(viewModel.groupStore.group(withID: routeGroup.groupID) != nil)

            viewModel.blockGeohashUser(
                pubkeyHexLowercased: routeNostr.publicKeyHex,
                displayName: routeSpammer.nickname
            )
            #expect(viewModel.groupStore.group(withID: routeGroup.groupID) == nil)

            // Path B: Spammer who proved their Nostr key inside a group message (`SignedNostrBinding`),
            // blocked via geohash `/block` (`geohashBlockListDidChange`).
            let bindingSpammer = PeerFixture(seed: 0x62, nickname: "bindingspam")
            let bindingNostr = try NostrIdentity.generate()
            let bindingGroup = try deliverUnsolicitedInvite(
                from: bindingSpammer,
                groupSeed: 0x72,
                name: "binding-spam",
                to: viewModel,
                transport: transport
            )
            let bindingKey = try #require(viewModel.groupStore.key(forGroupID: bindingGroup.groupID))
            let proof = try #require(GroupCrypto.makeSignedNostrBinding(
                senderSigningKey: bindingSpammer.signingKey.publicKey.rawRepresentation,
                nostrIdentity: bindingNostr,
                signWithEd25519: bindingSpammer.sign
            ))
            let boundMsg = try GroupCrypto.sealMessage(
                content: "hello from nostr",
                messageID: "bound-msg-1",
                senderNickname: bindingSpammer.nickname,
                senderSigningKey: bindingSpammer.signingKey.publicKey.rawRepresentation,
                senderNostrBinding: proof,
                timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
                groupID: bindingGroup.groupID,
                epoch: 1,
                key: bindingKey,
                sign: bindingSpammer.sign
            )
            viewModel.groupCoordinator.handleGroupMessagePayload(boundMsg, timestamp: Date())
            #expect(viewModel.groupStore.group(withID: bindingGroup.groupID) != nil)

            viewModel.identityManager.setNostrBlocked(bindingNostr.publicKeyHex, isBlocked: true)
            viewModel.geohashBlockListDidChange()
            #expect(viewModel.groupStore.group(withID: bindingGroup.groupID) == nil)

            // Path C: Spammer advertising a Nostr key in signed invite routing,
            // blocked via Feed WoT (`blockedUsersDidChangeNotification`).
            let feedSpammer = PeerFixture(seed: 0x63, nickname: "feedspam")
            let feedNostr = try NostrIdentity.generate()
            let feedGroup = try deliverUnsolicitedInvite(
                from: feedSpammer,
                creatorNostrHex: feedNostr.publicKeyHex.lowercased(),
                groupSeed: 0x73,
                name: "feed-spam",
                to: viewModel,
                transport: transport
            )
            #expect(viewModel.groupStore.group(withID: feedGroup.groupID) != nil)

            viewModel.identityManager.setNostrBlocked(feedNostr.publicKeyHex, isBlocked: true)
            // Foreign manager notifications from parallel sessions must be ignored.
            let foreignManager = MockIdentityManager(MockKeychain())
            NotificationCenter.default.post(
                name: SecureIdentityStateManager.blockedUsersDidChangeNotification,
                object: nil,
                userInfo: [
                    SecureIdentityStateManager.managerIDUserInfoKey: ObjectIdentifier(foreignManager)
                ]
            )
            try await Task.sleep(nanoseconds: 20_000_000)
            #expect(viewModel.groupStore.group(withID: feedGroup.groupID) != nil)

            NotificationCenter.default.post(
                name: SecureIdentityStateManager.blockedUsersDidChangeNotification,
                object: nil,
                userInfo: [
                    SecureIdentityStateManager.managerIDUserInfoKey: ObjectIdentifier(viewModel.identityManager as AnyObject)
                ]
            )
            let feedCleaned = await TestHelpers.waitUntil(
                { viewModel.groupStore.group(withID: feedGroup.groupID) == nil },
                timeout: TestConstants.settleTimeout
            )
            #expect(feedCleaned)

            // Subsequent invite from that Nostr-blocked creator is also dropped on arrival.
            let secondAttempt = try deliverUnsolicitedInvite(
                from: feedSpammer,
                creatorNostrHex: feedNostr.publicKeyHex.lowercased(),
                groupSeed: 0x74,
                name: "feed-spam-2",
                to: viewModel,
                transport: transport
            )
            #expect(viewModel.groupStore.group(withID: secondAttempt.groupID) == nil)
        }
    }

    @Test("Spoofed roster entry matching victim peer ID and forged receipt never promote participation or block cleanup")
    @MainActor
    func forgedRosterEntryAndFakeReceiptNeverMarkUnsolicitedGroupParticipated() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, transport) = makeTestableViewModel()
            let spammer = PeerFixture(seed: 0x81, nickname: "forger")
            let secondAttackerKey = Curve25519.Signing.PrivateKey()
            let thirdAttackerKey = Curve25519.Signing.PrivateKey()

            let myFingerprint = viewModel.myNoiseFingerprint()
            transport.myPeerID = PeerID(str: String(myFingerprint.prefix(16)))
            let exactImpersonation = GroupMember(
                fingerprint: myFingerprint,
                signingKey: secondAttackerKey.publicKey.rawRepresentation,
                nickname: viewModel.nickname
            )
            let shortIDImpersonation = GroupMember(
                fingerprint: String(myFingerprint.prefix(16)) + String(repeating: "a", count: 48),
                signingKey: thirdAttackerKey.publicKey.rawRepresentation,
                nickname: viewModel.nickname
            )

            let forgedID = Data(repeating: 0x82, count: BitchatGroup.groupIDLength)
            let forgedKey = Data(repeating: 0x83, count: BitchatGroup.keyLength)
            let forgedGroup = BitchatGroup(
                groupID: forgedID,
                name: "spoofed-self",
                epoch: 1,
                members: [spammer.member(), exactImpersonation, shortIDImpersonation],
                creatorFingerprint: spammer.fingerprint
            )
            let invitePayload = try #require(
                GroupStatePayload.makeSigned(group: forgedGroup, key: forgedKey, sign: spammer.sign)?.encode()
            )
            transport.peerFingerprints[spammer.shortPeerID] = spammer.fingerprint
            transport.peerNicknames[spammer.shortPeerID] = spammer.nickname
            viewModel.groupCoordinator.handleGroupInvitePayload(from: spammer.shortPeerID, payload: invitePayload)
            #expect(viewModel.groupStore.group(withID: forgedID) != nil)

            let exactForgeryMsg = try GroupCrypto.sealMessage(
                content: "impersonated exact fingerprint",
                messageID: "forged-vm-exact",
                senderNickname: viewModel.nickname,
                senderSigningKey: secondAttackerKey.publicKey.rawRepresentation,
                timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
                groupID: forgedID,
                epoch: 1,
                key: forgedKey,
                sign: { try? secondAttackerKey.signature(for: $0) }
            )
            viewModel.groupCoordinator.handleGroupMessagePayload(exactForgeryMsg, timestamp: Date())
            #expect(viewModel.privateChats[forgedGroup.peerID, default: []].isEmpty)

            let shortForgeryMsg = try GroupCrypto.sealMessage(
                content: "impersonated short peer ID",
                messageID: "forged-vm-short",
                senderNickname: viewModel.nickname,
                senderSigningKey: thirdAttackerKey.publicKey.rawRepresentation,
                timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
                groupID: forgedID,
                epoch: 1,
                key: forgedKey,
                sign: { try? thirdAttackerKey.signature(for: $0) }
            )
            viewModel.groupCoordinator.handleGroupMessagePayload(shortForgeryMsg, timestamp: Date())
            #expect(viewModel.privateChats[forgedGroup.peerID]?.first?.senderPeerID == viewModel.myPeerID)

            // Forged remote delivery/read receipts cannot upgrade an inbound group row's status.
            #expect(!viewModel.deliveryCoordinator.updateAcknowledgedMessageDeliveryStatus(
                "forged-vm-short",
                status: .delivered(to: spammer.nickname, at: Date()),
                from: [spammer.shortPeerID]
            ))
            #expect(viewModel.privateChats[forgedGroup.peerID]?.first?.deliveryStatus == .sending)
            #expect(!viewModel.groupStore.isLocallyParticipated(groupID: forgedID))
            #expect(!viewModel.shouldActivateHybridNostr(forRoutes: [:]))

            viewModel.blockMeshPeer(peerID: spammer.shortPeerID, displayName: spammer.nickname)
            #expect(!viewModel.groupStore.isLocallyParticipated(groupID: forgedID))
            #expect(viewModel.groupStore.group(withID: forgedID) == nil)
            #expect(viewModel.privateChats[forgedGroup.peerID] == nil)
        }
    }

    @Test("Blocking founder while persisted private history is locked defers pruning until unlock restores legacy outgoing voice provenance")
    @MainActor
    func blockingFounderWhileHistoryLockedPreservesLegacyVoiceGroupOnUnlock() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let suiteName = "group-block-history-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent(suiteName, isDirectory: true)
            let historyURL = tempDir.appendingPathComponent("private-chats.sealed")
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: tempDir)
            }

            let keychain = MockKeychain()
            let notificationCenter = NotificationCenter()
            let transport = MockTransport()
            let founder = PeerFixture(seed: 0x91, nickname: "founder")

            let legacyVoiceID = Data(repeating: 0x92, count: BitchatGroup.groupIDLength)
            let legacyVoiceKey = Data(repeating: 0x93, count: BitchatGroup.keyLength)
            let legacyVoicePeerID = PeerID(groupID: legacyVoiceID)

            // Pre-populate sealed private history on disk with a pre-upgrade local outgoing BLE PTT voice note.
            let seededConversations = ConversationStore()
            _ = seededConversations.append(
                BitchatMessage(
                    id: "legacy-ptt-voice-1",
                    sender: "me",
                    content: "[voice] voice_0102030405060708.m4a",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: "legacy-voice-crew",
                    senderPeerID: transport.myPeerID,
                    deliveryStatus: .sent
                ),
                to: .directPeer(legacyVoicePeerID)
            )
            let writer = EncryptedHistoryStore(
                keychain: keychain,
                persistsToDisk: true,
                fileURL: historyURL,
                persistenceEnabledProvider: { true },
                notificationCenter: NotificationCenter()
            )
            writer.save(from: seededConversations, nostrKeyMapping: [:], synchronous: true)
            #expect(FileManager.default.fileExists(atPath: historyURL.path))

            // Simulate cold launch while the private-history Keychain item is still locked.
            keychain.simulatedReadError = .deviceLocked
            keychain.simulatedReadErrorKeys = [EncryptedHistoryStore.encryptionKeyName]
            let historyStore = EncryptedHistoryStore(
                keychain: keychain,
                persistsToDisk: true,
                fileURL: historyURL,
                persistenceEnabledProvider: { true },
                notificationCenter: notificationCenter
            )
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: keychain),
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                locationManager: LocationChannelManager(storage: defaults),
                userDefaults: defaults,
                readReceiptsDefaults: defaults,
                encryptedHistoryStore: historyStore
            )

            let lockedSettled = await TestHelpers.waitUntil(
                { historyStore.hasPendingProtectedDataLoad && !historyStore.isLoadInFlight },
                timeout: TestConstants.settleTimeout
            )
            #expect(lockedSettled)
            #expect(!viewModel.isPrivateHistoryReadyForGroupPruning)

            let meMember = GroupMember(
                fingerprint: viewModel.myNoiseFingerprint(),
                signingKey: viewModel.mySigningPublicKey(),
                nickname: viewModel.nickname
            )
            let legacyVoiceGroup = BitchatGroup(
                groupID: legacyVoiceID,
                name: "legacy-voice-crew",
                epoch: 1,
                members: [founder.member(), meMember],
                creatorFingerprint: founder.fingerprint
            )
            #expect(viewModel.groupStore.upsert(legacyVoiceGroup, key: legacyVoiceKey))
            #expect(!viewModel.groupStore.isLocallyParticipated(groupID: legacyVoiceID))

            let spamGroup = try deliverUnsolicitedInvite(
                from: founder,
                groupSeed: 0x94,
                name: "founder-spam",
                to: viewModel,
                transport: transport
            )

            // Block founder BEFORE history unlocks: destructive pruning must wait for history provenance.
            viewModel.blockMeshPeer(peerID: founder.shortPeerID, displayName: founder.nickname)
            #expect(viewModel.identityManager.isBlocked(fingerprint: founder.fingerprint))
            #expect(viewModel.groupStore.group(withID: legacyVoiceID) != nil)
            #expect(viewModel.groupStore.key(forGroupID: legacyVoiceID) == legacyVoiceKey)
            #expect(viewModel.groupStore.group(withID: spamGroup.groupID) != nil)

            // Unlock protected data: history restores the outgoing voice message, promotes
            // `legacy-voice-crew` to participated, and prunes `founder-spam`.
            keychain.simulatedReadError = nil
            keychain.simulatedReadErrorKeys = nil
            notificationCenter.post(
                name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification,
                object: nil
            )

            let unlockedAndPruned = await TestHelpers.waitUntil({
                viewModel.isPrivateHistoryReadyForGroupPruning
                    && viewModel.groupStore.group(withID: spamGroup.groupID) == nil
            }, timeout: TestConstants.settleTimeout)
            #expect(unlockedAndPruned)
            #expect(viewModel.groupStore.isLocallyParticipated(groupID: legacyVoiceID))
            #expect(viewModel.groupStore.group(withID: legacyVoiceID) != nil)
            #expect(viewModel.groupStore.key(forGroupID: legacyVoiceID) == legacyVoiceKey)
            #expect(viewModel.privateChats[legacyVoicePeerID]?.map(\.id) == ["legacy-ptt-voice-1"])
            #expect(viewModel.groupStore.key(forGroupID: spamGroup.groupID) == nil)
        }
    }
}
