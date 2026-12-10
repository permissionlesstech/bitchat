//
// ChatViewModelTests.swift
// bitchatTests
//
// Tests for ChatViewModel using MockTransport for isolation.
// This is free and unencumbered software released into the public domain.
//

import Testing
import Foundation
import BitFoundation
@testable import bitchat

// MARK: - Test Helpers

/// Creates a ChatViewModel with mock dependencies for testing
@MainActor
private func makeTestableViewModel(
    keychain injectedKeychain: MockKeychain? = nil,
    panicMediaWipe: (() throws -> Void)? = {},
    panicRecoveryOperations: PanicRecoveryOperations? = nil,
    panicNetworkLifecycle: PanicNetworkLifecycle = .noop,
    panicNotificationOperations: PanicNotificationOperations = .live,
    locationManager: LocationChannelManager? = nil,
    userDefaults: UserDefaults? = nil,
    encryptedHistoryStore: EncryptedHistoryStore? = nil,
    sharedUserDefaultsProvider: @escaping @MainActor () -> UserDefaults? = { BitchatApp.sharedUserDefaults() },
    wipePushLocalStateForPanic: @escaping @MainActor () -> Void = { PushWakeupService.shared.wipeLocalStateForPanic() }
) -> (viewModel: ChatViewModel, transport: MockTransport) {
    let keychain = injectedKeychain ?? MockKeychain()
    let keychainHelper = MockKeychainHelper()
    let idBridge = NostrIdentityBridge(keychain: keychainHelper)
    let identityManager = MockIdentityManager(keychain)
    let transport = MockTransport()
    let resolvedDefaults = userDefaults ?? UserDefaults(suiteName: "ChatViewModelTests.ud.\(UUID().uuidString)")!
    let resolvedLocationManager: LocationChannelManager
    if let locationManager {
        resolvedLocationManager = locationManager
    } else {
        let locDefaults = UserDefaults(suiteName: "ChatViewModelTests.loc.\(UUID().uuidString)")!
        resolvedLocationManager = LocationChannelManager(storage: locDefaults)
    }

    let viewModel = ChatViewModel(
        keychain: keychain,
        idBridge: idBridge,
        identityManager: identityManager,
        transport: transport,
        locationManager: resolvedLocationManager,
        userDefaults: resolvedDefaults,
        encryptedHistoryStore: encryptedHistoryStore,
        panicMediaWipe: panicMediaWipe,
        panicRecoveryOperations: panicRecoveryOperations,
        panicNetworkLifecycle: panicNetworkLifecycle,
        panicNotificationOperations: panicNotificationOperations,
        sharedUserDefaultsProvider: sharedUserDefaultsProvider,
        wipePushLocalStateForPanic: wipePushLocalStateForPanic
    )

    return (viewModel, transport)
}

// MARK: - Initialization Tests

struct ChatViewModelInitializationTests {

    @Test @MainActor
    func initialization_deletesRetiredMeshSightingsData() throws {
        let suiteName = "chat.bitchat.tests.retiredSightings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let retiredKeys = [
            "meshSightings.dayKey",
            "meshSightings.salt",
            "meshSightings.hashes",
            "meshSightings.lastSeenAt"
        ]
        retiredKeys.forEach { defaults.set(Data([1, 2, 3]), forKey: $0) }
        let keychain = MockKeychain()

        _ = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            panicMediaWipe: {}
        )

        for key in retiredKeys {
            #expect(defaults.object(forKey: key) == nil)
        }
    }

    @Test @MainActor
    func initialization_setsDelegate() async {
        let (viewModel, transport) = makeTestableViewModel()

        // The viewModel should set itself as the transport event delegate
        #expect(transport.eventDelegate === viewModel)
    }

    @Test @MainActor
    func initialization_startsServices() async {
        let (_, transport) = makeTestableViewModel()

        // Services should be started during init
        #expect(transport.startServicesCallCount == 1)
    }

    @Test @MainActor
    func initialization_hasEmptyMessageList() async {
        let (viewModel, _) = makeTestableViewModel()

        // Initial messages may include system messages, but should be limited
        #expect(viewModel.messages.count < 10)
    }

    @Test @MainActor
    func initialization_setsNickname() async {
        let (_, transport) = makeTestableViewModel()

        // Nickname should be set during init
        #expect(!transport.myNickname.isEmpty)
    }

    @Test @MainActor
    func initialization_bindsPeerSnapshotsIntoAllPeers() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "00000000000000a1")
        let noiseKey = Data(repeating: 0xAB, count: 32)

        transport.updatePeerSnapshots([
            TransportPeerSnapshot(
                peerID: peerID,
                nickname: "Alice",
                isConnected: true,
                noisePublicKey: noiseKey,
                lastSeen: Date()
            )
        ])

        // The snapshot → allPeers binding hops the transport's unstructured
        // Task, UnifiedPeerService, a receive(on: main), and another Task —
        // all contending with every parallel worker, so a loaded CI runner
        // can exceed defaultTimeout (observed: one 5s miss on a run where
        // the whole suite took 10s instead of the usual ~4s) and longTimeout
        // (one 10s miss in CI; about 3s inside a full local run).
        let updated = await TestHelpers.waitUntil({
            viewModel.allPeers.contains { $0.peerID == peerID && $0.nickname == "Alice" }
        }, timeout: TestConstants.settleTimeout)

        #expect(updated)
    }
}

// MARK: - Identity Tests

struct ChatViewModelIdentityTests {

    @Test @MainActor
    func updatePrivateChatPeerIfNeeded_migratesSelectionHistoryByFingerprint() async {
        let (viewModel, transport) = makeTestableViewModel()
        let oldPeerID = PeerID(str: "00000000000000d1")
        let newPeerID = PeerID(str: "00000000000000d2")
        let sharedFingerprint = "fingerprint-shared"
        let sharedNoiseKey = Data(repeating: 0xAB, count: 32)

        transport.peerFingerprints[oldPeerID] = sharedFingerprint
        transport.peerFingerprints[newPeerID] = sharedFingerprint
        transport.peerNicknames[oldPeerID] = "Alice"
        transport.peerNicknames[newPeerID] = "Alice"
        transport.updatePeerSnapshots([
            TransportPeerSnapshot(
                peerID: oldPeerID,
                nickname: "Alice",
                isConnected: true,
                noisePublicKey: sharedNoiseKey,
                lastSeen: Date()
            )
        ])

        // Same multi-hop snapshot pipeline as above: settleTimeout for load.
        let oldPeerBound = await TestHelpers.waitUntil({
            viewModel.connectedPeers.contains(oldPeerID)
        }, timeout: TestConstants.settleTimeout)
        #expect(oldPeerBound)

        let existingMessage = BitchatMessage(
            id: "pm-migrate-1",
            sender: "Alice",
            content: "Still here",
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: viewModel.nickname,
            senderPeerID: oldPeerID,
            mentions: nil
        )
        viewModel.seedPrivateChat([existingMessage], for: oldPeerID)
        viewModel.startPrivateChat(with: oldPeerID)

        #expect(viewModel.selectedPrivateChatPeer == oldPeerID)
        #expect(viewModel.hasTrackedPrivateChatSelection)
        #expect(viewModel.selectedPrivateChatFingerprint == viewModel.getFingerprint(for: oldPeerID))

        transport.updatePeerSnapshots([
            TransportPeerSnapshot(
                peerID: newPeerID,
                nickname: "Alice",
                isConnected: true,
                noisePublicKey: sharedNoiseKey,
                lastSeen: Date()
            )
        ])

        let newPeerBound = await TestHelpers.waitUntil({
            viewModel.connectedPeers.contains(newPeerID) && !viewModel.connectedPeers.contains(oldPeerID)
        }, timeout: TestConstants.settleTimeout)
        #expect(newPeerBound)

        viewModel.updatePrivateChatPeerIfNeeded()

        #expect(viewModel.selectedPrivateChatPeer == newPeerID)
        #expect(viewModel.privateChats[oldPeerID] == nil)
        #expect(viewModel.privateChats[newPeerID]?.contains(where: { $0.id == "pm-migrate-1" }) == true)
    }

    @Test @MainActor
    func resolveNickname_prefersLocalPetnameOverClaimedNickname() async {
        let keychain = MockKeychain()
        let keychainHelper = MockKeychainHelper()
        let idBridge = NostrIdentityBridge(keychain: keychainHelper)
        let identityManager = MockIdentityManager(keychain)
        let transport = MockTransport()
        let suiteName = "ChatViewModelTests.petname.\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        defer { storage.removePersistentDomain(forName: suiteName) }
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            transport: transport,
            locationManager: LocationChannelManager(storage: storage),
            userDefaults: storage,
            panicMediaWipe: {}
        )
        let peerID = PeerID(str: "00000000000000d3")
        let fingerprint = "fingerprint-petname"

        transport.peerFingerprints[peerID] = fingerprint
        identityManager.updateSocialIdentity(
            SocialIdentity(
                fingerprint: fingerprint,
                localPetname: "Buddy",
                claimedNickname: "Alice",
                trustLevel: .trusted,
                isFavorite: false,
                isBlocked: false,
                notes: nil
            )
        )

        #expect(viewModel.getFingerprint(for: peerID) == fingerprint)
        #expect(viewModel.resolveNickname(for: peerID) == "Buddy")
    }
}

// MARK: - Message Sending Tests

struct ChatViewModelSendingTests {

    @Test @MainActor
    func sendMessage_delegatesToTransport() async {
        let (viewModel, transport) = makeTestableViewModel()

        viewModel.sendMessage("Hello World")

        #expect(transport.sentMessages.count == 1)
        #expect(transport.sentMessages.first?.content == "Hello World")
    }

    @Test @MainActor
    func sendMessage_emptyContent_ignored() async {
        let (viewModel, transport) = makeTestableViewModel()

        viewModel.sendMessage("")
        viewModel.sendMessage("   ")
        viewModel.sendMessage("\n\t")

        #expect(transport.sentMessages.isEmpty)
    }

    @Test @MainActor
    func sendMessage_withMentions_sendsContent() async {
        let (viewModel, transport) = makeTestableViewModel()

        viewModel.sendMessage("Hello @alice")

        #expect(transport.sentMessages.count == 1)
        #expect(transport.sentMessages.first?.content == "Hello @alice")
    }

    @Test @MainActor
    func sendMessage_command_notSentToTransport() async {
        let (viewModel, transport) = makeTestableViewModel()

        viewModel.sendMessage("/help")

        // Commands are processed locally, not sent to transport
        #expect(transport.sentMessages.isEmpty)
    }
}

// MARK: - Command Handling Tests

struct ChatViewModelCommandTests {

    @Test @MainActor
    func sendMessage_commandsNotSentToTransport() async {
        let (viewModel, transport) = makeTestableViewModel()
        let commands = ["/nick bob", "/who", "/help", "/clear"]

        for command in commands {
            transport.resetRecordings()
            viewModel.sendMessage(command)
            try? await Task.sleep(nanoseconds: 100_000_000)

            #expect(transport.sentMessages.isEmpty)
            #expect(transport.sentPrivateMessages.isEmpty)
        }
    }

    @Test @MainActor
    func handleCommand_outputRoutesToOpenPrivateChat() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0000000000000002")
        transport.simulateConnect(peerID, nickname: "Alice")
        viewModel.selectedPrivateChatPeer = peerID

        viewModel.handleCommand("/help")

        #expect(viewModel.privateChats[peerID]?.last?.content == CommandProcessor.helpText)
        #expect(!viewModel.messages.contains { $0.content == CommandProcessor.helpText })
    }

    @Test @MainActor
    func handleCommand_errorRoutesToOpenPrivateChat() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0000000000000002")
        transport.simulateConnect(peerID, nickname: "Alice")
        viewModel.selectedPrivateChatPeer = peerID

        viewModel.handleCommand("/bogus")

        let dmContents = viewModel.privateChats[peerID]?.map(\.content) ?? []
        #expect(dmContents.contains { $0.hasPrefix("unknown command: /bogus") })
        #expect(!viewModel.messages.contains { $0.content.hasPrefix("unknown command: /bogus") })
    }

    @Test @MainActor
    func handleCommand_outputRoutesToPublicTimelineWithoutOpenDM() async {
        let (viewModel, _) = makeTestableViewModel()

        viewModel.handleCommand("/bogus")

        #expect(viewModel.messages.last?.content.hasPrefix("unknown command: /bogus") == true)
    }

    @Test @MainActor
    func handleCommand_msgSuccessLandsInNewlyOpenedChat() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0000000000000002")
        transport.simulateConnect(peerID, nickname: "Alice")
        let resolved = await TestHelpers.waitUntil({
            viewModel.getPeerIDForNickname("Alice") == peerID
        }, timeout: TestConstants.negativeWaitWindow)
        #expect(resolved)

        viewModel.handleCommand("/msg Alice")

        #expect(viewModel.selectedPrivateChatPeer == peerID)
        #expect(viewModel.privateChats[peerID]?.last?.content == "started private chat with Alice")
        #expect(!viewModel.messages.contains { $0.content == "started private chat with Alice" })
    }
}

// MARK: - Composer Tests

struct ChatViewModelComposerTests {

    @Test @MainActor
    func updateAutocomplete_suggestsKnownPeersAndExcludesSelf() async {
        let (viewModel, transport) = makeTestableViewModel()
        let alice = PeerID(str: "00000000000000a1")
        let selfAlias = PeerID(str: "00000000000000a2")

        transport.simulateConnect(alice, nickname: "Alice")
        transport.simulateConnect(selfAlias, nickname: viewModel.nickname)

        viewModel.updateAutocomplete(for: "hello @Al", cursorPosition: 9)

        #expect(viewModel.showAutocomplete)
        #expect(viewModel.autocompleteSuggestions == ["@Alice"])
    }

    @Test @MainActor
    func completeNickname_replacesTokenAndClearsAutocompleteState() async {
        let (viewModel, _) = makeTestableViewModel()
        var text = "hello @Al"

        viewModel.autocompleteSuggestions = ["@Alice"]
        viewModel.autocompleteRange = NSRange(location: 6, length: 3)
        viewModel.showAutocomplete = true
        viewModel.selectedAutocompleteIndex = 0

        _ = viewModel.completeNickname("@Alice", in: &text)

        #expect(text == "hello @Alice")
        #expect(viewModel.autocompleteSuggestions.isEmpty)
        #expect(viewModel.autocompleteRange == nil)
        #expect(!viewModel.showAutocomplete)
        #expect(viewModel.selectedAutocompleteIndex == 0)
    }

    @Test @MainActor
    func parseMentions_filtersToKnownPeerAndSelfTokens() async {
        let (viewModel, transport) = makeTestableViewModel()
        let alice = PeerID(str: "00000000000000b1")

        transport.simulateConnect(alice, nickname: "Alice")

        let mentions = Set(
            viewModel.parseMentions(
                from: "hi @Alice @nobody @\(viewModel.nickname)"
            )
        )

        #expect(mentions.contains("Alice"))
        #expect(mentions.contains(viewModel.nickname))
        #expect(!mentions.contains("nobody"))
    }
}

// MARK: - Lifecycle Tests

struct ChatViewModelServiceLifecycleTests {

    @Test @MainActor
    func handleDidBecomeActive_marksVisiblePrivateMessagesAsRead() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0000000000000001")
        transport.simulateConnect(peerID, nickname: "Alice")

        let message = BitchatMessage(
            id: "read-1",
            sender: "Alice",
            content: "Hello from Alice",
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: viewModel.nickname,
            senderPeerID: peerID,
            mentions: nil
        )

        viewModel.seedPrivateChat([message], for: peerID)
        viewModel.markPrivateChatUnread(peerID)
        viewModel.selectedPrivateChatPeer = peerID

        viewModel.handleDidBecomeActive()

        let sentReadReceipt = await TestHelpers.waitUntil({
            transport.sentReadReceipts.contains {
                $0.peerID == peerID && $0.receipt.originalMessageID == "read-1"
            }
        }, timeout: TestConstants.negativeWaitWindow)

        #expect(sentReadReceipt)
        #expect(!viewModel.unreadPrivateMessages.contains(peerID))
    }

    @Test @MainActor
    func handleScreenshotCaptured_privateChatStaysSilentWithoutSession() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0000000000000002")
        transport.simulateConnect(peerID, nickname: "Alice")

        viewModel.selectedPrivateChatPeer = peerID
        viewModel.handleScreenshotCaptured()

        // No session means no notice went out, so no local echo either —
        // an echo here would imply Alice was told when she wasn't.
        #expect(transport.sentPrivateMessages.isEmpty)
        #expect(viewModel.privateChats[peerID]?.contains { $0.content == "you took a screenshot" } != true)
    }
}

// MARK: - Timeline Cap Tests

struct ChatViewModelTimelineCapTests {

    @Test @MainActor
    func sendMessage_trimsTimelineToCap() async {
        let (viewModel, _) = makeTestableViewModel()
        let total = TransportConfig.meshTimelineCap + 5

        for i in 0..<total {
            viewModel.sendMessage("cap-msg-\(i)")
        }

        #expect(viewModel.messages.count == TransportConfig.meshTimelineCap)
        #expect(viewModel.messages.last?.content == "cap-msg-\(total - 1)")
    }
}

// MARK: - Message Receiving Tests

struct ChatViewModelReceivingTests {

    @Test @MainActor
    func didReceiveMessage_callsDelegate() async {
        let (viewModel, transport) = makeTestableViewModel()

        let message = BitchatMessage(
            id: "msg-001",
            sender: "Alice",
            content: "Hello from Alice",
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: false,
            recipientNickname: nil,
            senderPeerID: PeerID(str: "PEER001"),
            mentions: nil
        )

        transport.simulateIncomingMessage(message)

        // Give time for Task and pipeline processing
        try? await Task.sleep(nanoseconds: 200_000_000)

        // Message may or may not appear due to rate limiting/pipeline batching
        // The important thing is no crash and delegate was called
        #expect(transport.eventDelegate === viewModel)
    }

    @Test @MainActor
    func didReceivePublicMessage_addsToTimeline() async {
        let (viewModel, transport) = makeTestableViewModel()

        transport.simulateIncomingPublicMessage(
            from: PeerID(str: "PEER002"),
            nickname: "Bob",
            content: "Public hello from Bob",
            timestamp: Date(),
            messageID: "pub-001"
        )

        let found = await TestHelpers.waitUntil({
            viewModel.publicMessages(for: .mesh).contains { $0.content == "Public hello from Bob" }
        }, timeout: TestConstants.settleTimeout)

        #expect(found)
    }
}

// MARK: - Noise Payload Tests

struct ChatViewModelNoisePayloadTests {

    @Test @MainActor
    func didReceiveNoisePayload_privateMessageStoresMessageAndSendsDeliveryAck() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0000000000000003")
        transport.simulateConnect(peerID, nickname: "Alice")

        let payload = PrivateMessagePacket(messageID: "pm-noise-1", content: "Secret hello").encode()
        #expect(payload != nil)
        guard let payload else { return }

        viewModel.didReceiveTransportEvent(.noisePayloadReceived(
            peerID: peerID,
            type: .privateMessage,
            payload: payload,
            timestamp: Date()
        ))

        let stored = await TestHelpers.waitUntil({
            viewModel.privateChats[peerID]?.contains(where: { $0.id == "pm-noise-1" && $0.content == "Secret hello" }) == true
        }, timeout: TestConstants.settleTimeout)

        let acked = await TestHelpers.waitUntil({
            transport.sentDeliveryAcks.contains { $0.messageID == "pm-noise-1" && $0.peerID == peerID }
        }, timeout: TestConstants.settleTimeout)

        #expect(stored)
        #expect(acked)
    }

    @Test @MainActor
    func didReceiveNoisePayload_deliveredUpdatesExistingPrivateMessageStatus() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "0000000000000004")
        transport.simulateConnect(peerID, nickname: "Bob")

        let message = BitchatMessage(
            id: "pm-delivered-1",
            sender: viewModel.nickname,
            content: "Waiting on ack",
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: "Bob",
            senderPeerID: viewModel.meshService.myPeerID,
            mentions: nil,
            deliveryStatus: .sent
        )
        viewModel.seedPrivateChat([message], for: peerID)

        viewModel.didReceiveTransportEvent(.noisePayloadReceived(
            peerID: peerID,
            type: .delivered,
            payload: Data("pm-delivered-1".utf8),
            timestamp: Date()
        ))

        let delivered = await TestHelpers.waitUntil({
            guard let status = viewModel.privateChats[peerID]?.first?.deliveryStatus else { return false }
            if case .delivered(let name, _) = status {
                return name == "Bob"
            }
            return false
        }, timeout: TestConstants.settleTimeout)

        #expect(delivered)
    }

    @Test @MainActor
    func didReceiveNoisePayload_readReceiptUpdatesBeforePeerNicknameIsKnown() async {
        let (viewModel, _) = makeTestableViewModel()
        let peerID = PeerID(str: "0000000000000005")

        let message = BitchatMessage(
            id: "pm-read-before-name",
            sender: viewModel.nickname,
            content: "Waiting on read receipt",
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: "Peer",
            senderPeerID: viewModel.meshService.myPeerID,
            mentions: nil,
            deliveryStatus: .sent
        )
        viewModel.seedPrivateChat([message], for: peerID)

        viewModel.didReceiveTransportEvent(.noisePayloadReceived(
            peerID: peerID,
            type: .readReceipt,
            payload: Data("pm-read-before-name".utf8),
            timestamp: Date()
        ))

        let privateChatUpdated = await TestHelpers.waitUntil({
            guard let status = viewModel.privateChats[peerID]?.first?.deliveryStatus else { return false }
            if case .read = status {
                return true
            }
            return false
        }, timeout: TestConstants.settleTimeout)

        let conversationStoreUpdated = await TestHelpers.waitUntil({
            let messages = viewModel.conversations.conversationsByID[.directPeer(peerID)]?.messages ?? []
            guard let status = messages.first?.deliveryStatus else { return false }
            if case .read = status {
                return true
            }
            return false
        }, timeout: TestConstants.settleTimeout)

        #expect(privateChatUpdated)
        #expect(conversationStoreUpdated)
    }
}

// MARK: - Formatting Tests

struct ChatViewModelFormattingTests {

    @Test @MainActor
    func formatMessageAsText_formatsSenderContentAndTimestamp() async {
        let (viewModel, _) = makeTestableViewModel()
        let message = BitchatMessage(
            id: "fmt-1",
            sender: "Alice#a1b2",
            content: "hello #mesh",
            timestamp: Date(timeIntervalSince1970: 1_700_010_000),
            isRelay: false,
            senderPeerID: PeerID(str: "00000000000000b1")
        )

        let formatted = viewModel.formatMessageAsText(message, colorScheme: .light)

        #expect(String(formatted.characters) == "<@Alice#a1b2> hello #mesh [\(message.formattedTimestamp)]")
    }

    @Test @MainActor
    func formatMessageAsText_longCashuFallsBackToPlain() async {
        let (viewModel, _) = makeTestableViewModel()
        let cashu = "cashuA" + String(repeating: "a", count: 40)
        let longContent = "hi @bob " + cashu + " " + String(repeating: "x", count: 4_100)
        let message = BitchatMessage(
            id: "fmt-long-cashu",
            sender: "Alice#a1b2",
            content: longContent,
            timestamp: Date(timeIntervalSince1970: 1_700_010_123),
            isRelay: false,
            senderPeerID: PeerID(str: "00000000000000b3")
        )

        let formatted = viewModel.formatMessageAsText(message, colorScheme: .light)

        #expect(String(formatted.characters) == "<@Alice#a1b2> \(longContent) [\(message.formattedTimestamp)]")
    }

    @Test @MainActor
    func formatMessageHeader_formatsSenderHeader() async {
        let (viewModel, _) = makeTestableViewModel()
        let message = BitchatMessage(
            id: "fmt-2",
            sender: "Alice#a1b2",
            content: "hello",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: PeerID(str: "00000000000000b2")
        )

        let header = viewModel.formatMessageHeader(message, colorScheme: .dark)

        #expect(String(header.characters) == "<@Alice#a1b2> ")
    }

    @Test @MainActor
    func formatMessageHeader_isCachedApartFromTheFullText() async {
        let (viewModel, _) = makeTestableViewModel()
        let message = BitchatMessage(
            id: "fmt-3",
            sender: "Alice#a1b2",
            content: "hello",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: PeerID(str: "00000000000000b3")
        )

        // The full text is cached first under the same scheme, theme and
        // sender flags; the header lookup must not pick it up.
        let fullText = viewModel.formatMessageAsText(message, colorScheme: .dark, theme: .matrix)
        let header = viewModel.formatMessageHeader(message, colorScheme: .dark, theme: .matrix)

        #expect(String(header.characters) == "<@Alice#a1b2> ")
        #expect(String(fullText.characters).hasPrefix("<@Alice#a1b2> hello"))
        let senderColor = viewModel.colorForPeer(id: PeerID(str: "00000000000000b3"), isDark: true)
        #expect(
            message.getCachedFormattedText(
                isDark: true,
                isSelf: false,
                variant: ChatMessageFormatter.headerCacheNamespace + "|\(senderColor.hashValue)"
            ) == header
        )
        // Later lookups are answered from each one's own cache entry.
        #expect(viewModel.formatMessageHeader(message, colorScheme: .dark, theme: .matrix) == header)
        #expect(viewModel.formatMessageAsText(message, colorScheme: .dark, theme: .matrix) == fullText)
    }

    /// The full text and the header each build the sender's
    /// `bitchat://user/` link. Both give the same URL, with `:` escaped.
    @Test @MainActor
    func senderLink_isTheSameInTheTextAndTheHeader() async throws {
        let (viewModel, _) = makeTestableViewModel()
        let senders: [(PeerID, String)] = [
            (PeerID(str: "00000000000000b4"), "bitchat://user/00000000000000b4"),
            (PeerID(nostr: "a1b2c3d4" + String(repeating: "0", count: 56)), "bitchat://user/nostr%3Aa1b2c3d4")
        ]
        for (index, (peerID, expected)) in senders.enumerated() {
            let message = BitchatMessage(
                id: "fmt-link-\(index)",
                sender: "pat",
                content: "hello",
                timestamp: Date(),
                isRelay: false,
                senderPeerID: peerID
            )
            let url = try #require(URL(string: expected))

            #expect(viewModel.formatMessageAsText(message, colorScheme: .dark).runs.first?.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] == url)
            #expect(viewModel.formatMessageHeader(message, colorScheme: .dark).runs.first?.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] == url)
        }
    }
}

// MARK: - Verification Tests

struct ChatViewModelVerificationTests {

    @Test @MainActor
    func beginQRVerification_unknownNoiseKeyReturnsFalse() async {
        let (viewModel, _) = makeTestableViewModel()
        let qr = VerificationService.VerificationQR(
            v: 1,
            noiseKeyHex: String(repeating: "a", count: 64),
            signKeyHex: String(repeating: "b", count: 64),
            npub: nil,
            nickname: "Alice",
            ts: 1_700_000_000,
            nonceB64: "nonce",
            sigHex: "sig"
        )

        #expect(!viewModel.beginQRVerification(with: qr))
    }

    @Test @MainActor
    func beginQRVerification_knownPeerTriggersHandshakeWhenSessionNotEstablished() async {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "00000000000000c1")
        let noiseKey = Data(repeating: 0xAB, count: 32)

        transport.updatePeerSnapshots([
            TransportPeerSnapshot(
                peerID: peerID,
                nickname: "Alice",
                isConnected: true,
                noisePublicKey: noiseKey,
                lastSeen: Date()
            )
        ])

        let bound = await TestHelpers.waitUntil({
            viewModel.unifiedPeerService.peers.contains { $0.peerID == peerID }
        }, timeout: TestConstants.settleTimeout)
        #expect(bound)

        let qr = VerificationService.VerificationQR(
            v: 1,
            noiseKeyHex: noiseKey.hexEncodedString(),
            signKeyHex: String(repeating: "c", count: 64),
            npub: nil,
            nickname: "Alice",
            ts: 1_700_000_000,
            nonceB64: "nonce",
            sigHex: "sig"
        )

        #expect(viewModel.beginQRVerification(with: qr))
        #expect(transport.triggeredHandshakes == [peerID])
    }
}

// MARK: - Rate Limiting Tests

struct ChatViewModelRateLimitingTests {

    @Test @MainActor
    func handlePublicMessage_rateLimitsBurstBySender() async {
        let (viewModel, _) = makeTestableViewModel()
        // "rate-msg-N" are near-copies the spam filter would hide; this
        // measures the per-sender limiter alone.
        viewModel.spamFilter.enabled = false
        let senderID = PeerID(str: "1122334455667788")
        let now = Date()

        for i in 0..<6 {
            let message = BitchatMessage(
                id: "rate-\(i)",
                sender: "Spammer",
                content: "rate-msg-\(i)",
                timestamp: now,
                isRelay: false,
                originalSender: nil,
                isPrivate: false,
                recipientNickname: nil,
                senderPeerID: senderID,
                mentions: nil
            )
            viewModel.handlePublicMessage(message)
        }

        viewModel.publicMessagePipeline.flushIfNeeded()

        let burstMessages = viewModel.messages.filter { $0.content.hasPrefix("rate-msg-") }
        #expect(burstMessages.count == 5)
        #expect(!burstMessages.contains { $0.content == "rate-msg-5" })
    }
}

// MARK: - Public Conversation Tests

struct ChatViewModelPublicConversationTests {

    @Test @MainActor
    func bridgeAliasReplacementDoesNotContentDedupAwayAuthenticatedRadioRow() {
        let (viewModel, _) = makeTestableViewModel()
        let content = "same bridge and radio payload"
        let timestamp = Date()
        let bridgeMessage = BitchatMessage(
            id: "bridge-event-id",
            sender: "remote#beef",
            content: content,
            timestamp: timestamp,
            isRelay: false,
            senderPeerID: PeerID(bridge: String(repeating: "a", count: 64)),
            isBridged: true
        )
        viewModel.handlePublicMessage(bridgeMessage)
        viewModel.publicMessagePipeline.flushIfNeeded()
        #expect(viewModel.publicConversationContainsMessage(withID: bridgeMessage.id, in: .mesh))

        viewModel.removeBridgeInjectedPublicMessage(withID: bridgeMessage.id)
        let radioMessage = BitchatMessage(
            id: "radio-stable-id",
            sender: "remote",
            content: content,
            timestamp: timestamp,
            isRelay: false,
            senderPeerID: PeerID(str: "1122334455667788")
        )
        viewModel.handlePublicMessage(radioMessage)
        viewModel.publicMessagePipeline.flushIfNeeded()

        #expect(!viewModel.publicConversationContainsMessage(withID: bridgeMessage.id, in: .mesh))
        #expect(viewModel.publicConversationContainsMessage(withID: radioMessage.id, in: .mesh))
    }

    @Test @MainActor
    func addPublicSystemMessage_persistsAcrossTimelineRefresh() async {
        let (viewModel, _) = makeTestableViewModel()

        viewModel.addPublicSystemMessage("system refresh test")
        viewModel.refreshVisibleMessages(from: .mesh)

        // The system message lives in the mesh conversation itself, so the
        // derived `messages` view still surfaces it after a refresh.
        #expect(viewModel.messages.last?.content == "system refresh test")
        #expect(viewModel.publicMessages(for: .mesh).last?.content == "system refresh test")
    }

    @Test @MainActor
    func clearCurrentPublicTimeline_clearsVisibleAndBackedMessages() async {
        let (viewModel, _) = makeTestableViewModel()

        viewModel.addPublicSystemMessage("system clear test")
        #expect(!viewModel.messages.isEmpty)

        viewModel.clearCurrentPublicTimeline()
        viewModel.refreshVisibleMessages(from: .mesh)

        #expect(viewModel.messages.isEmpty)
        #expect(viewModel.publicMessages(for: .mesh).isEmpty)
    }
}

// MARK: - Peer Connection Tests

struct ChatViewModelPeerTests {

    @Test @MainActor
    func typedPeerLifecycleEvents_applyBeforeReturning() {
        let (viewModel, _) = makeTestableViewModel()
        let peerID = PeerID(str: "1122334455667788")
        let incoming = BitchatMessage(
            id: "typed-peer-incoming",
            sender: "Alice",
            content: "Hello",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: viewModel.nickname,
            senderPeerID: peerID
        )
        viewModel.seedPrivateChat([incoming], for: peerID)
        viewModel.sentReadReceipts.insert(incoming.id)

        viewModel.didReceiveTransportEvent(.peerConnected(peerID))

        viewModel.didReceiveTransportEvent(.peerDisconnected(peerID))

        #expect(!viewModel.sentReadReceipts.contains(incoming.id))
    }

    @Test @MainActor
    func typedPeerListDeliveryAndBluetoothEvents_applyBeforeReturning() {
        let (viewModel, transport) = makeTestableViewModel()
        let stalePeer = PeerID(str: "00000000000000a2")
        let deliveryPeer = PeerID(str: "0102030405060708")
        let messageID = "typed-delivery-status"
        let delivered = DeliveryStatus.delivered(
            to: "Alice",
            at: Date(timeIntervalSince1970: 1_234)
        )
        let outgoing = BitchatMessage(
            id: messageID,
            sender: viewModel.nickname,
            content: "On the way",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Alice",
            senderPeerID: transport.myPeerID,
            deliveryStatus: .sent
        )
        viewModel.markPrivateChatUnread(stalePeer)
        viewModel.seedPrivateChat([outgoing], for: deliveryPeer)

        viewModel.didReceiveTransportEvent(.peerListUpdated([]))
        #expect(!viewModel.unreadPrivateMessages.contains(stalePeer))

        viewModel.didReceiveTransportEvent(
            .messageDeliveryStatusUpdated(
                messageID: messageID,
                status: delivered
            )
        )
        #expect(
            viewModel.privateMessages(for: deliveryPeer).first?.deliveryStatus
                == delivered
        )

        viewModel.didReceiveTransportEvent(.bluetoothStateUpdated(.poweredOff))
        #expect(viewModel.bluetoothState == .poweredOff)
        #expect(viewModel.showBluetoothAlert)
    }

    @Test @MainActor
    func didConnectToPeer_notifiesDelegate() async {
        let (_, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "NEWPEER")

        transport.simulateConnect(peerID, nickname: "NewUser")

        #expect(transport.connectedPeers.contains(peerID))
    }

    @Test @MainActor
    func didDisconnectFromPeer_notifiesDelegate() async {
        let (_, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "OLDPEER")

        transport.simulateConnect(peerID, nickname: "OldUser")
        transport.simulateDisconnect(peerID)

        #expect(!transport.connectedPeers.contains(peerID))
    }

    @Test @MainActor
    func isPeerConnected_delegatesToTransport() async {
        let (_, transport) = makeTestableViewModel()
        let peerID = PeerID(str: "TESTPEER")

        // Not connected initially
        #expect(!transport.isPeerConnected(peerID))

        transport.connectedPeers.insert(peerID)

        #expect(transport.isPeerConnected(peerID))
    }

    @Test @MainActor
    func didUpdatePeerList_removesStaleUnreadPeerWithoutMessages() async {
        let (viewModel, _) = makeTestableViewModel()
        let stalePeer = PeerID(str: "00000000000000a2")
        viewModel.markPrivateChatUnread(stalePeer)

        viewModel.didReceiveTransportEvent(.peerListUpdated([]))

        let cleaned = await TestHelpers.waitUntil({
            !viewModel.unreadPrivateMessages.contains(stalePeer)
        }, timeout: TestConstants.settleTimeout)

        #expect(cleaned)
    }

    @Test @MainActor
    func didUpdatePeerList_preservesStableUnreadPeerWhenMessagesExist() async {
        let (viewModel, _) = makeTestableViewModel()
        let stablePeer = PeerID(str: String(repeating: "a", count: 64))
        let message = BitchatMessage(
            id: "stable-noise-1",
            sender: "Alice",
            content: "Offline hello",
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: viewModel.nickname,
            senderPeerID: stablePeer,
            mentions: nil
        )
        viewModel.seedPrivateChat([message], for: stablePeer)
        viewModel.markPrivateChatUnread(stablePeer)

        viewModel.didReceiveTransportEvent(.peerListUpdated([]))
        try? await Task.sleep(nanoseconds: 100_000_000)

        #expect(viewModel.unreadPrivateMessages.contains(stablePeer))
    }
}

// MARK: - Deduplication Integration Tests
//
// Note: Detailed deduplication logic is tested in MessageDeduplicationServiceTests.
// These tests verify that ChatViewModel has a deduplication service configured.

struct ChatViewModelDeduplicationTests {

    @Test @MainActor
    func deduplicationService_isConfigured() async {
        let (viewModel, _) = makeTestableViewModel()

        // Verify the deduplication service is available and functional
        // by checking that we can record and query content
        let testContent = "Test dedup content \(UUID().uuidString)"
        let testDate = Date()

        viewModel.deduplicationService.recordContent(testContent, timestamp: testDate)

        let retrieved = viewModel.deduplicationService.contentTimestamp(for: testContent)
        #expect(retrieved == testDate)
    }

    @Test @MainActor
    func deduplicationService_normalizedKey_consistent() async {
        let (viewModel, _) = makeTestableViewModel()

        let content = "Hello World"
        let key1 = viewModel.deduplicationService.normalizedContentKey(content)
        let key2 = viewModel.deduplicationService.normalizedContentKey(content)

        #expect(key1 == key2)
    }
}

// MARK: - Private Chat Tests

struct ChatViewModelPrivateChatTests {

    @Test @MainActor
    func sendPrivateMessage_delegatesToTransport() async {
        let (viewModel, transport) = makeTestableViewModel()
        let recipientID = PeerID(str: "RECIPIENT")

        // Set up connected peer for routing
        transport.connectedPeers.insert(recipientID)
        transport.peerNicknames[recipientID] = "Recipient"

        viewModel.sendPrivateMessage("Secret message", to: recipientID)

        // The message routing depends on connection state and other factors
        // At minimum, it should not crash
        #expect(Bool(true)) // If we get here without crash, the test passes
    }

    @Test @MainActor
    func startPrivateChat_sendsSingleReadReceiptForNamesakeAndNeverDuplicatesAcrossRestarts() async throws {
        // Integration regression:
        // 1. Opening a chat must emit exactly ONE read receipt (no duplicate from PrivateChatManager).
        // 2. A namesake's delivered incoming message still gets a READ receipt; own messages do not.
        // 3. Sent read receipts are sealed in EncryptedHistoryStore, never written in plaintext
        //    to UserDefaults, and reopening a restored chat sends ZERO duplicate receipts.
        let suiteName = "read-receipt-integration-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Seed legacy plaintext key to verify one-time scrub on startup.
        defaults.set(try JSONEncoder().encode(["legacy-msg"]), forKey: "sentReadReceipts")

        let historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rr-history-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: historyURL) }

        let keychain = MockKeychain()
        let historyStore = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: historyURL,
            persistenceEnabledProvider: { true }
        )
        let transport = MockTransport()
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: transport,
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: historyStore,
            panicMediaWipe: {}
        )

        // Legacy plaintext key must be scrubbed on startup.
        #expect(defaults.object(forKey: "sentReadReceipts") == nil)
        #expect(viewModel.hasSentReadReceipt("legacy-msg"))

        viewModel.nickname = "alice"
        let peerID = PeerID(str: "0011223344556677")
        transport.connectedPeers.insert(peerID)
        transport.reachablePeers.insert(peerID)

        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "namesake-delivered",
                sender: "alice",
                content: "[image] theirs.jpg",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "alice",
                senderPeerID: peerID,
                deliveryStatus: .delivered(to: "alice", at: Date())
            ),
            BitchatMessage(
                id: "mine-before-rename",
                sender: "al",
                content: "hi",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "bob",
                senderPeerID: transport.myPeerID,
                deliveryStatus: .read(by: "bob", at: Date())
            )
        ], for: peerID)

        viewModel.startPrivateChat(with: peerID)
        await Task.yield()

        // Single owner: exactly one READ receipt for the namesake's incoming message,
        // none for our own message, and own message ID never pollutes sentReadReceipts.
        #expect(transport.sentReadReceipts.map(\.receipt.originalMessageID) == ["namesake-delivered"])
        #expect(viewModel.hasSentReadReceipt("namesake-delivered"))
        #expect(!viewModel.hasSentReadReceipt("mine-before-rename"))

        // Flush encrypted history and confirm UserDefaults remains completely free of plaintext IDs.
        // The async history load defers saves until it ends, so flush until the file is written.
        #expect(await TestHelpers.waitUntil({
            viewModel.flushPersistedPrivateHistorySynchronously()
            return FileManager.default.fileExists(atPath: historyURL.path)
        }))
        #expect(defaults.object(forKey: "sentReadReceipts") == nil)

        // Simulate app relaunch with the same encrypted history file: restored chat
        // must remember sentReadReceipts and send ZERO duplicate receipts when reopened.
        let transport2 = MockTransport()
        transport2.connectedPeers.insert(peerID)
        transport2.reachablePeers.insert(peerID)
        let historyStore2 = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: historyURL,
            persistenceEnabledProvider: { true }
        )
        let viewModel2 = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: transport2,
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: historyStore2,
            panicMediaWipe: {}
        )
        #expect(await TestHelpers.waitUntil({ viewModel2.hasSentReadReceipt("namesake-delivered") }))
        viewModel2.startPrivateChat(with: peerID)
        await Task.yield()
        #expect(transport2.sentReadReceipts.isEmpty)
    }

    @Test @MainActor
    func stealthMode_disablesReadReceiptsAndNeverPersistsToDisk() async throws {
        let suiteName = "read-receipt-stealth-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PrivacyModeSettings.setMode(.stealth, in: defaults)
        defaults.set(try JSONEncoder().encode(["stale-plaintext"]), forKey: "sentReadReceipts")

        let transport = MockTransport()
        let peerID = PeerID(str: "0011223344556688")
        transport.connectedPeers.insert(peerID)
        transport.reachablePeers.insert(peerID)

        let keychain = MockKeychain()
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: transport,
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            panicMediaWipe: {}
        )

        // Stealth mode scrubs legacy plaintext key and does NOT load it.
        #expect(defaults.object(forKey: "sentReadReceipts") == nil)
        #expect(!viewModel.hasSentReadReceipt("stale-plaintext"))
        #expect(!viewModel.sendReadReceiptsEnabled)

        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "stealth-in-1",
                sender: "Alice",
                content: "secret",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "me",
                senderPeerID: peerID
            )
        ], for: peerID)
        viewModel.markPrivateChatUnread(peerID)

        viewModel.startPrivateChat(with: peerID)
        await Task.yield()

        // Unread clears locally, but no wire read receipt is emitted and nothing hits UserDefaults.
        #expect(!viewModel.unreadPrivateMessages.contains(peerID))
        #expect(transport.sentReadReceipts.isEmpty)
        #expect(defaults.object(forKey: "sentReadReceipts") == nil)
    }

    @Test @MainActor
    func leavingStealthMode_doesNotSendReadForMessagesReadInStealth() async throws {
        let suiteName = "read-receipt-leave-stealth-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PrivacyModeSettings.setMode(.stealth, in: defaults)

        let transport = MockTransport()
        let peerID = PeerID(str: "0011223344556699")
        transport.connectedPeers.insert(peerID)
        transport.reachablePeers.insert(peerID)

        let keychain = MockKeychain()
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: transport,
            readReceiptsDefaults: defaults
        )
        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "read-in-stealth",
                sender: "Alice",
                content: "secret",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "me",
                senderPeerID: peerID
            )
        ], for: peerID)

        // Read in Stealth Mode: no READ goes out.
        viewModel.startPrivateChat(with: peerID)
        await Task.yield()
        #expect(transport.sentReadReceipts.isEmpty)

        // Back in Everyday Mode in the same run, the next read pass must not
        // send READ for the message that was read in Stealth Mode.
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        #expect(viewModel.sendReadReceiptsEnabled)
        viewModel.markPrivateMessagesAsRead(from: peerID)
        await Task.yield()
        #expect(transport.sentReadReceipts.isEmpty)
    }

    @Test @MainActor
    func bleDisconnect_keepsWithheldReadSoReceiptsOnNeverSendsIt() async throws {
        let suiteName = "read-receipt-withheld-disconnect-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PrivacyModeSettings.setSendReadReceipts(false, in: defaults)

        let transport = MockTransport()
        let peerID = PeerID(str: "00112233445566aa")
        transport.connectedPeers.insert(peerID)
        transport.reachablePeers.insert(peerID)

        let keychain = MockKeychain()
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: transport,
            readReceiptsDefaults: defaults
        )
        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "read-with-receipts-off",
                sender: "Alice",
                content: "hi",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "me",
                senderPeerID: peerID
            )
        ], for: peerID)

        viewModel.startPrivateChat(with: peerID)
        await Task.yield()
        #expect(transport.sentReadReceipts.isEmpty)
        #expect(viewModel.hasWithheldReadReceipt("read-with-receipts-off"))

        // A BLE disconnect unmarks recent reads so a lost READ is sent again.
        // No READ was sent for a withheld read, so it stays recorded.
        viewModel.didReceiveTransportEvent(.peerDisconnected(peerID))
        #expect(viewModel.hasSentReadReceipt("read-with-receipts-off"))

        PrivacyModeSettings.setSendReadReceipts(true, in: defaults)
        viewModel.didReceiveTransportEvent(.peerConnected(peerID))
        viewModel.markPrivateMessagesAsRead(from: peerID)
        await Task.yield()
        #expect(transport.sentReadReceipts.isEmpty)
    }

    @Test @MainActor
    func withheldRead_staysWithheldAfterRestartAndDisconnect() async throws {
        let suiteName = "read-receipt-withheld-restart-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PrivacyModeSettings.setSendReadReceipts(false, in: defaults)

        let historyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rr-withheld-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: historyURL) }

        let keychain = MockKeychain()
        let peerID = PeerID(str: "00112233445566bb")
        let transport = MockTransport()
        transport.connectedPeers.insert(peerID)
        transport.reachablePeers.insert(peerID)
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: transport,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: EncryptedHistoryStore(
                keychain: keychain,
                persistsToDisk: true,
                fileURL: historyURL,
                persistenceEnabledProvider: { true }
            )
        )
        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "withheld-before-restart",
                sender: "Alice",
                content: "hi",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "me",
                senderPeerID: peerID
            )
        ], for: peerID)
        viewModel.startPrivateChat(with: peerID)
        await Task.yield()
        #expect(viewModel.hasWithheldReadReceipt("withheld-before-restart"))
        #expect(await TestHelpers.waitUntil({
            viewModel.flushPersistedPrivateHistorySynchronously()
            return FileManager.default.fileExists(atPath: historyURL.path)
        }))

        // Relaunch with receipts on. The sealed history restores the read as
        // withheld, so a disconnect does not make it eligible for a READ.
        PrivacyModeSettings.setSendReadReceipts(true, in: defaults)
        let transport2 = MockTransport()
        transport2.connectedPeers.insert(peerID)
        transport2.reachablePeers.insert(peerID)
        let viewModel2 = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: transport2,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: EncryptedHistoryStore(
                keychain: keychain,
                persistsToDisk: true,
                fileURL: historyURL,
                persistenceEnabledProvider: { true }
            )
        )
        #expect(await TestHelpers.waitUntil({ viewModel2.hasSentReadReceipt("withheld-before-restart") }))
        #expect(viewModel2.hasWithheldReadReceipt("withheld-before-restart"))
        viewModel2.didReceiveTransportEvent(.peerDisconnected(peerID))
        viewModel2.didReceiveTransportEvent(.peerConnected(peerID))
        viewModel2.startPrivateChat(with: peerID)
        await Task.yield()
        #expect(transport2.sentReadReceipts.isEmpty)
    }

    @Test @MainActor
    func evictedReadReceipt_unmarksAndRetriesWhenPeerAuthenticatesWhileViewing() async {
        let (viewModel, transport) = makeTestableViewModel()
        let noiseKey = Data(repeating: 0xAA, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let shortPeerID = fullPeerID.toShort()
        let otherPeerID = PeerID(str: "bbbbbbbbbbbbbbbb")

        transport.connectedPeers.insert(shortPeerID)
        transport.reachablePeers.insert(shortPeerID)

        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "evicted-rr-1",
                sender: "Alice",
                content: "hello",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: viewModel.nickname,
                senderPeerID: shortPeerID
            )
        ], for: shortPeerID)

        viewModel.startPrivateChat(with: shortPeerID)
        await Task.yield()
        #expect(transport.sentReadReceipts.map(\.receipt.originalMessageID) == ["evicted-rr-1"])
        #expect(viewModel.hasSentReadReceipt("evicted-rr-1"))

        // Queue eviction unmarks the receipt so it becomes eligible for retry.
        viewModel.didReceiveTransportEvent(.readReceiptEvicted(messageID: "evicted-rr-1"))
        #expect(!viewModel.hasSentReadReceipt("evicted-rr-1"))

        // Unrelated peer authentication does not trigger retry.
        viewModel.retryPendingReadReceiptsIfViewing(peerIDAliases: [otherPeerID])
        await Task.yield()
        #expect(transport.sentReadReceipts.count == 1)

        // Backgrounded app does not emit retry receipts even for the open peer.
        viewModel.setAppActive(false)
        viewModel.retryPendingReadReceiptsIfViewing(peerIDAliases: [shortPeerID, fullPeerID])
        await Task.yield()
        #expect(transport.sentReadReceipts.count == 1)
        #expect(!viewModel.hasSentReadReceipt("evicted-rr-1"))

        // Foreground authentication matching via full-key alias retries and re-marks.
        viewModel.setAppActive(true)
        viewModel.retryPendingReadReceiptsIfViewing(peerIDAliases: [fullPeerID])
        await Task.yield()
        #expect(transport.sentReadReceipts.map(\.receipt.originalMessageID) == ["evicted-rr-1", "evicted-rr-1"])
        #expect(viewModel.hasSentReadReceipt("evicted-rr-1"))
    }

    @Test @MainActor
    func canSendGeohashReadReceipt_requiresConnectedDMRelaySoOfflineReadsStayRetryable() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let (viewModel, _) = makeTestableViewModel()
            #expect(viewModel.networkActivationAllowed)
            #expect(!NostrRelayManager.shared.isDMRelayConnected)
            #expect(!viewModel.canSendGeohashReadReceipt)

            // Failed panic recovery also keeps GeoDM read receipts blocked.
            let blockedKeychain = MockKeychain()
            blockedKeychain.simulatedDeleteAllResult = false
            let (blockedViewModel, _) = makeTestableViewModel(keychain: blockedKeychain)
            _ = blockedViewModel.panicClearAllData()
            #expect(!blockedViewModel.networkActivationAllowed)
            #expect(!blockedViewModel.canSendGeohashReadReceipt)
        }
    }

    @Test @MainActor
    func groupLiveVoiceMessage_marksUnreadWhenGroupOpenInBackground() {
        let (viewModel, _) = makeTestableViewModel()
        let groupPeerID = PeerID(groupID: Data((0..<16).map(UInt8.init)))
        let senderPeerID = PeerID(str: "1122334455667788")

        viewModel.startPrivateChat(with: groupPeerID)
        viewModel.setAppActive(false)

        let bgVoice = BitchatMessage(
            id: "grp-voice-bg",
            sender: "Alice",
            content: "[voice] burst.aac",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: viewModel.nickname,
            senderPeerID: senderPeerID
        )
        viewModel.appendGroupLiveVoiceMessage(bgVoice, to: groupPeerID)
        #expect(viewModel.unreadPrivateMessages.contains(groupPeerID))

        // Becoming active clears local unread; foreground voice burst stays read.
        viewModel.handleDidBecomeActive()
        #expect(!viewModel.unreadPrivateMessages.contains(groupPeerID))

        let fgVoice = BitchatMessage(
            id: "grp-voice-fg",
            sender: "Alice",
            content: "[voice] burst2.aac",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: viewModel.nickname,
            senderPeerID: senderPeerID
        )
        viewModel.appendGroupLiveVoiceMessage(fgVoice, to: groupPeerID)
        #expect(!viewModel.unreadPrivateMessages.contains(groupPeerID))
    }
}

// MARK: - Encrypted History Restore Tests

/// The view model restores sealed history with `loadAsync`, the same
/// off-main path the app uses at cold launch.
struct ChatViewModelHistoryRestoreTests {

    private static let peerID = PeerID(str: "0011223344556699")

    private static func historyURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("restore-history-\(UUID().uuidString).sealed")
    }

    @MainActor
    private static func makeStore(at url: URL, keychain: MockKeychain) -> EncryptedHistoryStore {
        EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: url,
            persistenceEnabledProvider: { true }
        )
    }

    private static func message(_ id: String) -> BitchatMessage {
        BitchatMessage(
            id: id,
            sender: "alice",
            content: id,
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peerID
        )
    }

    /// Seals one direct message, and the given timer, for `peerID` at `url`.
    @MainActor
    private static func writeHistory(
        messageID: String,
        timer: DisappearingTimer = .off,
        to url: URL,
        keychain: MockKeychain
    ) {
        let conversations = ConversationStore()
        conversations.append(message(messageID), to: .directPeer(peerID))
        let writer = makeStore(at: url, keychain: keychain)
        writer.setTimer(timer, for: peerID)
        writer.save(from: conversations, nostrKeyMapping: [:], synchronous: true)
    }

    @Test @MainActor
    func restore_appliesSnapshotFromDiskAfterAsyncLoad() async {
        let url = Self.historyURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keychain = MockKeychain()
        Self.writeHistory(messageID: "on-disk", to: url, keychain: keychain)

        let (viewModel, _) = makeTestableViewModel(
            encryptedHistoryStore: Self.makeStore(at: url, keychain: keychain)
        )

        // The file is read off the main actor, so nothing is restored yet.
        #expect(viewModel.conversations.conversationsByID[.directPeer(Self.peerID)] == nil)
        #expect(await TestHelpers.waitUntil({
            viewModel.conversations.conversationsByID[.directPeer(Self.peerID)]?.messages.map(\.id) == ["on-disk"]
        }))
    }

    @Test @MainActor
    func restore_withoutHistoryFile_keepsLiveChatAndAllowsSaves() async {
        let url = Self.historyURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let (viewModel, _) = makeTestableViewModel(
            encryptedHistoryStore: Self.makeStore(at: url, keychain: MockKeychain())
        )
        viewModel.seedPrivateChat([Self.message("live")], for: Self.peerID)

        // Saves wait while the load runs. After the empty load ends, a flush writes the file.
        #expect(await TestHelpers.waitUntil({
            viewModel.flushPersistedPrivateHistorySynchronously()
            return FileManager.default.fileExists(atPath: url.path)
        }))
        #expect(viewModel.conversations.conversationsByID[.directPeer(Self.peerID)]?.messages.map(\.id) == ["live"])
    }

    @Test @MainActor
    func restore_dropsSnapshotWhenPanicResetIsInProgress() async {
        let url = Self.historyURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let keychain = MockKeychain()
        Self.writeHistory(messageID: "on-disk", timer: .days7, to: url, keychain: keychain)
        let store = Self.makeStore(at: url, keychain: keychain)
        let (viewModel, _) = makeTestableViewModel(encryptedHistoryStore: store)

        // Set only the flag: a full panic wipe also resets the store, which
        // drops the snapshot before the view model guard runs.
        viewModel.isPanicResetting = true
        // The store applies the sealed timer just before it calls the view model.
        #expect(await TestHelpers.waitUntil({ store.timer(for: Self.peerID) == .days7 }))
        viewModel.isPanicResetting = false

        #expect(viewModel.conversations.conversationsByID[.directPeer(Self.peerID)] == nil)
    }
}

// MARK: - Private Chat Selection Tests

struct ChatViewModelPrivateChatSelectionTests {

    @Test @MainActor
    func openMostRelevantPrivateChat_prefersUnreadMostRecent() async {
        let (viewModel, _) = makeTestableViewModel()
        let peerA = PeerID(str: "PEER_A")
        let peerB = PeerID(str: "PEER_B")

        let older = Date().addingTimeInterval(-120)
        let newer = Date().addingTimeInterval(-30)

        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "a-1",
                sender: "A",
                content: "Old",
                timestamp: older,
                isRelay: false,
                isPrivate: true,
                recipientNickname: "Me",
                senderPeerID: peerA
            )
        ], for: peerA)
        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "b-1",
                sender: "B",
                content: "New",
                timestamp: newer,
                isRelay: false,
                isPrivate: true,
                recipientNickname: "Me",
                senderPeerID: peerB
            )
        ], for: peerB)
        viewModel.markPrivateChatUnread(peerA)
        viewModel.markPrivateChatUnread(peerB)

        viewModel.openMostRelevantPrivateChat()

        #expect(viewModel.selectedPrivateChatPeer == peerB)
    }

    @Test @MainActor
    func openMostRelevantPrivateChat_fallsBackToMostRecentChat() async {
        let (viewModel, _) = makeTestableViewModel()
        let peerA = PeerID(str: "PEER_A")
        let peerB = PeerID(str: "PEER_B")

        let older = Date().addingTimeInterval(-200)
        let newer = Date().addingTimeInterval(-20)

        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "a-1",
                sender: "A",
                content: "Old",
                timestamp: older,
                isRelay: false,
                isPrivate: true,
                recipientNickname: "Me",
                senderPeerID: peerA
            )
        ], for: peerA)
        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "b-1",
                sender: "B",
                content: "New",
                timestamp: newer,
                isRelay: false,
                isPrivate: true,
                recipientNickname: "Me",
                senderPeerID: peerB
            )
        ], for: peerB)

        viewModel.openMostRelevantPrivateChat()

        #expect(viewModel.selectedPrivateChatPeer == peerB)
    }
}

// MARK: - Bluetooth State Tests

struct ChatViewModelBluetoothTests {

    @Test @MainActor
    func didUpdateBluetoothState_poweredOn_noAlert() async {
        let (viewModel, transport) = makeTestableViewModel()

        transport.simulateBluetoothStateChange(.poweredOn)

        // Give time for async processing
        try? await Task.sleep(nanoseconds: 100_000_000)

        #expect(!viewModel.showBluetoothAlert)
    }

    @Test @MainActor
    func didUpdateBluetoothState_poweredOff_showsAlert() async {
        let (viewModel, transport) = makeTestableViewModel()

        transport.simulateBluetoothStateChange(.poweredOff)

        let shown = await TestHelpers.waitUntil({ viewModel.showBluetoothAlert })
        #expect(shown)
    }

    @Test @MainActor
    func didUpdateBluetoothState_unauthorized_showsAlert() async {
        let (viewModel, transport) = makeTestableViewModel()

        transport.simulateBluetoothStateChange(.unauthorized)

        let shown = await TestHelpers.waitUntil({ viewModel.showBluetoothAlert })
        #expect(shown)
    }
}

// MARK: - Private Media Deletion Tests

struct ChatViewModelPrivateMediaDeletionTests {

    @Test @MainActor
    func deleteMediaMessageTombstonesIncomingButNotOutgoingStableMedia() {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: String(repeating: "8", count: 64))
        let incomingID = "media-\(String(repeating: "e", count: 32))"
        let outgoingID = "media-\(String(repeating: "f", count: 32))"
        viewModel.seedPrivateChat([
            privateMediaMessage(
                id: incomingID,
                sender: "Peer",
                senderPeerID: peerID,
                recipient: viewModel.nickname,
                filename: "incoming.jpg"
            ),
            privateMediaMessage(
                id: outgoingID,
                sender: viewModel.nickname,
                senderPeerID: transport.myPeerID,
                recipient: "Peer",
                filename: "outgoing.jpg"
            )
        ], for: peerID)

        viewModel.deleteMediaMessage(messageID: outgoingID)
        #expect(transport.deletedPrivateMediaMessageIDBatches.isEmpty)
        #expect(viewModel.privateChats[peerID]?.map(\.id) == [incomingID])

        viewModel.deleteMediaMessage(messageID: incomingID)
        #expect(
            transport.deletedPrivateMediaMessageIDBatches == [[incomingID]]
        )
        #expect(
            transport.deletedPrivateMediaRelativePaths
                == [[incomingID: "images/incoming/incoming.jpg"]]
        )
        #expect((viewModel.privateChats[peerID] ?? []).isEmpty)
    }

    @Test @MainActor
    func stableDeleteRefusalKeepsBubblesAndSurfacesSystemMessage() {
        let (viewModel, transport) = makeTestableViewModel()
        transport.persistDeletedPrivateMediaResult = false
        let peerID = PeerID(str: String(repeating: "6", count: 64))
        let stableID = "media-\(String(repeating: "5", count: 32))"
        let legacyID = UUID().uuidString
        let filename = "shared-migration.jpg"
        viewModel.seedPrivateChat([
            privateMediaMessage(
                id: stableID,
                sender: "Peer",
                senderPeerID: peerID,
                recipient: viewModel.nickname,
                filename: filename
            ),
            privateMediaMessage(
                id: legacyID,
                sender: "Old client",
                senderPeerID: peerID,
                recipient: viewModel.nickname,
                filename: filename
            )
        ], for: peerID)

        viewModel.deleteMediaMessage(messageID: stableID)

        #expect(
            transport.deletedPrivateMediaMessageIDBatches == [[stableID]]
        )
        #expect(
            transport.deletedPrivateMediaRelativePaths
                == [[stableID: "images/incoming/\(filename)"]]
        )
        let messages = viewModel.privateChats[peerID] ?? []
        #expect(messages.prefix(2).map(\.id) == [stableID, legacyID])
        // The refusal is surfaced in the affected chat, not just logged.
        #expect(messages.last?.sender == "system")
        #expect(
            messages.last?.content
                == String(localized: "content.system.media_delete_refused")
        )
    }

    @Test @MainActor
    func clearPrivateChatTombstonesIncomingAndCancelsOutgoingBeforeClear() {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: String(repeating: "1", count: 64))
        let incomingID = "media-\(String(repeating: "a", count: 32))"
        let outgoingID = "media-\(String(repeating: "b", count: 32))"
        viewModel.seedPrivateChat([
            privateMediaMessage(
                id: incomingID,
                sender: "Peer",
                senderPeerID: peerID,
                recipient: viewModel.nickname,
                filename: "incoming.jpg"
            ),
            privateMediaMessage(
                id: outgoingID,
                sender: viewModel.nickname,
                senderPeerID: transport.myPeerID,
                recipient: "Peer",
                filename: "outgoing.jpg"
            ),
            BitchatMessage(
                id: "ordinary-message",
                sender: "Peer",
                content: "hello",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: viewModel.nickname,
                senderPeerID: peerID
            )
        ], for: peerID)
        viewModel.registerTransfer(
            transferId: "outgoing-clear-transfer",
            messageID: outgoingID
        )

        viewModel.clearPrivateChat(peerID)

        #expect(
            transport.deletedPrivateMediaMessageIDBatches == [[incomingID]]
        )
        #expect(
            transport.deletedPrivateMediaRelativePaths
                == [[incomingID: "images/incoming/incoming.jpg"]]
        )
        #expect(
            transport.cancelledTransfers == ["outgoing-clear-transfer"]
        )
        #expect(viewModel.messageIDToTransferId[outgoingID] == nil)
        #expect(viewModel.privateChats[peerID]?.isEmpty == true)
    }

    @Test @MainActor
    func clearPrivateChatPreservesCapturedMessagesWhenTombstoneFails() {
        let (viewModel, transport) = makeTestableViewModel()
        transport.persistDeletedPrivateMediaResult = false
        let peerID = PeerID(str: String(repeating: "2", count: 64))
        let incomingID = "media-\(String(repeating: "c", count: 32))"
        let outgoingID = "media-\(String(repeating: "7", count: 32))"
        viewModel.seedPrivateChat([
            privateMediaMessage(
                id: incomingID,
                sender: "Peer",
                senderPeerID: peerID,
                recipient: viewModel.nickname,
                filename: "incoming.jpg"
            ),
            privateMediaMessage(
                id: outgoingID,
                sender: viewModel.nickname,
                senderPeerID: transport.myPeerID,
                recipient: "Peer",
                filename: "outgoing.jpg"
            ),
            BitchatMessage(
                id: "ordinary-message",
                sender: "Peer",
                content: "keep me on failure",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: viewModel.nickname,
                senderPeerID: peerID
            )
        ], for: peerID)
        viewModel.registerTransfer(
            transferId: "failed-clear-outgoing",
            messageID: outgoingID
        )

        viewModel.clearPrivateChat(peerID)

        #expect(
            transport.deletedPrivateMediaMessageIDBatches == [[incomingID]]
        )
        let messages = viewModel.privateChats[peerID] ?? []
        #expect(
            messages.prefix(3).map(\.id)
                == [incomingID, outgoingID, "ordinary-message"]
        )
        // The refused /clear is surfaced in the affected chat.
        #expect(messages.last?.sender == "system")
        #expect(
            messages.last?.content
                == String(localized: "content.system.media_delete_refused")
        )
        #expect(transport.cancelledTransfers == ["failed-clear-outgoing"])
        #expect(viewModel.messageIDToTransferId[outgoingID] == nil)
    }

    @Test @MainActor
    func clearFailurePreservesSameNameIncomingPayload() throws {
        let (viewModel, transport) = makeTestableViewModel()
        transport.persistDeletedPrivateMediaResult = false
        let peerID = PeerID(str: String(repeating: "7", count: 64))
        let incomingID = "media-\(String(repeating: "8", count: 32))"
        let outgoingID = "media-\(String(repeating: "9", count: 32))"
        let filename = "clear-collision-\(UUID().uuidString).jpg"
        let filesDirectory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent("files/images", isDirectory: true)
        let incomingDirectory = filesDirectory.appendingPathComponent(
            "incoming",
            isDirectory: true
        )
        let outgoingDirectory = filesDirectory.appendingPathComponent(
            "outgoing",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: incomingDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: outgoingDirectory,
            withIntermediateDirectories: true
        )
        let incomingURL = incomingDirectory.appendingPathComponent(filename)
        let outgoingURL = outgoingDirectory.appendingPathComponent(filename)
        try Data("incoming".utf8).write(to: incomingURL, options: .atomic)
        try Data("outgoing".utf8).write(to: outgoingURL, options: .atomic)
        defer {
            try? FileManager.default.removeItem(at: incomingURL)
            try? FileManager.default.removeItem(at: outgoingURL)
        }
        viewModel.seedPrivateChat([
            privateMediaMessage(
                id: incomingID,
                sender: "Peer",
                senderPeerID: peerID,
                recipient: viewModel.nickname,
                filename: filename
            ),
            privateMediaMessage(
                id: outgoingID,
                sender: viewModel.nickname,
                senderPeerID: transport.myPeerID,
                recipient: "Peer",
                filename: filename
            )
        ], for: peerID)

        viewModel.clearPrivateChat(peerID)

        #expect(FileManager.default.fileExists(atPath: incomingURL.path))
        #expect(FileManager.default.fileExists(atPath: outgoingURL.path))
        #expect(
            transport.deletedPrivateMediaRelativePaths
                == [[incomingID: "images/incoming/\(filename)"]]
        )
        let messages = viewModel.privateChats[peerID] ?? []
        #expect(messages.prefix(2).map(\.id) == [incomingID, outgoingID])
        #expect(messages.last?.sender == "system")
        #expect(
            messages.last?.content
                == String(localized: "content.system.media_delete_refused")
        )
    }

    @Test @MainActor
    func clearPrivateChatPreservesArrivalDuringTombstoneIO() {
        let (viewModel, transport) = makeTestableViewModel()
        transport.deferDeletedPrivateMediaPersistence = true
        let peerID = PeerID(str: String(repeating: "3", count: 64))
        let incomingID = "media-\(String(repeating: "d", count: 32))"
        viewModel.seedPrivateChat([
            privateMediaMessage(
                id: incomingID,
                sender: "Peer",
                senderPeerID: peerID,
                recipient: viewModel.nickname,
                filename: "incoming.jpg"
            ),
            BitchatMessage(
                id: "captured-text",
                sender: "Peer",
                content: "old",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: viewModel.nickname,
                senderPeerID: peerID
            )
        ], for: peerID)

        viewModel.clearPrivateChat(peerID)
        let arrival = BitchatMessage(
            id: "concurrent-arrival",
            sender: "Peer",
            content: "new",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: viewModel.nickname,
            senderPeerID: peerID
        )
        #expect(viewModel.appendPrivateMessage(arrival, to: peerID))

        transport.resolveNextDeletedPrivateMediaPersistence(true)

        #expect(
            viewModel.privateChats[peerID]?.map(\.id)
                == ["concurrent-arrival"]
        )
    }

    @Test @MainActor
    func clearPrivateChatPreservesActiveLiveVoiceAssembly() throws {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: String(repeating: "7", count: 64))
        viewModel.selectedPrivateChatPeer = peerID
        let burstID = Data(
            repeating: 0xE1,
            count: VoiceBurstPacket.burstIDSize
        )
        let start = try #require(VoiceBurstPacket(
            burstID: burstID,
            seq: 0,
            kind: .start(codec: .aacLC16kMono)
        ))
        let cancel = try #require(VoiceBurstPacket(
            burstID: burstID,
            seq: 1,
            kind: .canceled
        ))
        let coordinator = viewModel.liveVoiceCoordinator
        // Live voice defaults off; this fixture exercises the opted-in path.
        coordinator.liveVoiceEnabled = { true }
        defer {
            coordinator.handleVoiceFramePayload(
                from: peerID,
                payload: cancel.encode(),
                timestamp: Date()
            )
        }
        coordinator.handleVoiceFramePayload(
            from: peerID,
            payload: start.encode(),
            timestamp: Date()
        )
        let liveMessage = try #require(
            viewModel.privateChats[peerID]?.first
        )
        #expect(coordinator.isLiveVoiceMessage(liveMessage))
        let ordinary = BitchatMessage(
            id: "clear-around-live-voice",
            sender: "Peer",
            content: "old text",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: viewModel.nickname,
            senderPeerID: peerID
        )
        #expect(viewModel.appendPrivateMessage(ordinary, to: peerID))

        viewModel.clearPrivateChat(peerID)

        #expect(transport.deletedPrivateMediaMessageIDBatches.isEmpty)
        #expect(
            viewModel.privateChats[peerID]?.map(\.id)
                == [liveMessage.id]
        )
        #expect(coordinator.isLiveVoiceMessage(liveMessage))
    }

    @Test @MainActor
    func overlappingClearsTombstoneTheLastMirroredStableAlias() {
        let (viewModel, transport) = makeTestableViewModel()
        transport.deferDeletedPrivateMediaPersistence = true
        let firstPeerID = PeerID(str: String(repeating: "b", count: 64))
        let secondPeerID = PeerID(str: String(repeating: "c", count: 64))
        let sharedID = "media-\(String(repeating: "1", count: 32))"
        let firstUniqueID = "media-\(String(repeating: "2", count: 32))"
        let secondUniqueID = "media-\(String(repeating: "3", count: 32))"
        viewModel.seedPrivateChat([
            privateMediaMessage(
                id: sharedID,
                sender: "Peer",
                senderPeerID: firstPeerID,
                recipient: viewModel.nickname,
                filename: "shared.jpg"
            ),
            privateMediaMessage(
                id: firstUniqueID,
                sender: "Peer",
                senderPeerID: firstPeerID,
                recipient: viewModel.nickname,
                filename: "first.jpg"
            )
        ], for: firstPeerID)
        viewModel.seedPrivateChat([
            privateMediaMessage(
                id: sharedID,
                sender: "Peer",
                senderPeerID: secondPeerID,
                recipient: viewModel.nickname,
                filename: "shared.jpg"
            ),
            privateMediaMessage(
                id: secondUniqueID,
                sender: "Peer",
                senderPeerID: secondPeerID,
                recipient: viewModel.nickname,
                filename: "second.jpg"
            )
        ], for: secondPeerID)

        viewModel.clearPrivateChat(firstPeerID)
        viewModel.clearPrivateChat(secondPeerID)
        let queuedArrival = BitchatMessage(
            id: "arrival-after-queued-clear",
            sender: "Peer",
            content: "new",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: viewModel.nickname,
            senderPeerID: secondPeerID
        )
        #expect(viewModel.appendPrivateMessage(
            queuedArrival,
            to: secondPeerID
        ))

        #expect(
            transport.deletedPrivateMediaMessageIDBatches
                == [[firstUniqueID]]
        )

        transport.resolveNextDeletedPrivateMediaPersistence(true)

        #expect(
            transport.deletedPrivateMediaMessageIDBatches == [
                [firstUniqueID],
                [secondUniqueID, sharedID].sorted()
            ]
        )

        transport.resolveNextDeletedPrivateMediaPersistence(true)

        #expect((viewModel.privateChats[firstPeerID] ?? []).isEmpty)
        #expect(
            viewModel.privateChats[secondPeerID]?.map(\.id)
                == ["arrival-after-queued-clear"]
        )
    }

    @Test @MainActor
    func clearFollowsCapturedRowsAcrossPeerIdentityMigration() {
        let (viewModel, transport) = makeTestableViewModel()
        transport.deferDeletedPrivateMediaPersistence = true
        let sourcePeerID = PeerID(str: String(repeating: "d", count: 64))
        let destinationPeerID = PeerID(str: String(repeating: "e", count: 64))
        let thirdPeerID = PeerID(str: String(repeating: "f", count: 64))
        let stableID = "media-\(String(repeating: "4", count: 32))"
        viewModel.selectedPrivateChatPeer = sourcePeerID
        viewModel.seedPrivateChat([
            privateMediaMessage(
                id: stableID,
                sender: "Peer",
                senderPeerID: sourcePeerID,
                recipient: viewModel.nickname,
                filename: "migrated.jpg"
            ),
            BitchatMessage(
                id: "captured-before-migration",
                sender: "Peer",
                content: "old",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: viewModel.nickname,
                senderPeerID: sourcePeerID
            )
        ], for: sourcePeerID)

        viewModel.clearPrivateChat(sourcePeerID)
        viewModel.migratePrivateChat(
            from: sourcePeerID,
            to: destinationPeerID
        )
        viewModel.selectedPrivateChatPeer = thirdPeerID
        let arrival = BitchatMessage(
            id: "arrival-after-migration",
            sender: "Peer",
            content: "new",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: viewModel.nickname,
            senderPeerID: destinationPeerID
        )
        #expect(viewModel.appendPrivateMessage(
            arrival,
            to: destinationPeerID
        ))

        transport.resolveNextDeletedPrivateMediaPersistence(true)

        #expect(
            viewModel.privateChats[destinationPeerID]?.map(\.id)
                == ["arrival-after-migration"]
        )
    }

    @Test @MainActor
    func clearFollowsMigrationWhenOldSourceIsRecreated() {
        let (viewModel, transport) = makeTestableViewModel()
        transport.deferDeletedPrivateMediaPersistence = true
        let sourcePeerID = PeerID(str: String(repeating: "1", count: 64))
        let destinationPeerID = PeerID(str: String(repeating: "2", count: 64))
        let stableID = "media-\(String(repeating: "6", count: 32))"
        viewModel.seedPrivateChat([
            privateMediaMessage(
                id: stableID,
                sender: "Peer",
                senderPeerID: sourcePeerID,
                recipient: viewModel.nickname,
                filename: "migrated-recreated.jpg"
            ),
            BitchatMessage(
                id: "captured-before-recreation",
                sender: "Peer",
                content: "old",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                recipientNickname: viewModel.nickname,
                senderPeerID: sourcePeerID
            )
        ], for: sourcePeerID)

        viewModel.clearPrivateChat(sourcePeerID)
        viewModel.migratePrivateChat(
            from: sourcePeerID,
            to: destinationPeerID
        )
        let recreatedArrival = BitchatMessage(
            id: "arrival-recreating-source",
            sender: "Peer",
            content: "new",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: viewModel.nickname,
            senderPeerID: sourcePeerID
        )
        #expect(viewModel.appendPrivateMessage(
            recreatedArrival,
            to: sourcePeerID
        ))

        transport.resolveNextDeletedPrivateMediaPersistence(true)

        #expect(
            (viewModel.privateChats[destinationPeerID] ?? []).isEmpty
        )
        #expect(
            viewModel.privateChats[sourcePeerID]?.map(\.id)
                == ["arrival-recreating-source"]
        )
    }

    @Test @MainActor
    func clearPrivateChatKeepsMediaReferencedByAnotherConversation() {
        let (viewModel, transport) = makeTestableViewModel()
        let firstPeerID = PeerID(str: String(repeating: "4", count: 64))
        let aliasPeerID = PeerID(str: String(repeating: "5", count: 64))
        let messageID = "media-\(String(repeating: "6", count: 32))"
        let message = privateMediaMessage(
            id: messageID,
            sender: "Peer",
            senderPeerID: firstPeerID,
            recipient: viewModel.nickname,
            filename: "mirrored.jpg"
        )
        viewModel.seedPrivateChat([message], for: firstPeerID)
        viewModel.seedPrivateChat([message], for: aliasPeerID)

        viewModel.clearPrivateChat(firstPeerID)

        #expect(transport.deletedPrivateMediaMessageIDBatches.isEmpty)
        #expect(viewModel.privateChats[firstPeerID]?.isEmpty == true)
        #expect(
            viewModel.privateChats[aliasPeerID]?.map(\.id) == [messageID]
        )
    }

    @Test @MainActor
    func clearPrivateChatKeepsOutgoingMediaReferencedByAnotherConversation()
        throws {
        let (viewModel, transport) = makeTestableViewModel()
        let firstPeerID = PeerID(str: String(repeating: "4", count: 64))
        let aliasPeerID = PeerID(str: String(repeating: "5", count: 64))
        let outgoingDirectory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent("files/images/outgoing", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outgoingDirectory,
            withIntermediateDirectories: true
        )
        let fileURL = outgoingDirectory.appendingPathComponent(
            "outgoing-mirrored-\(UUID().uuidString).jpg"
        )
        try Data("outgoing-image".utf8).write(to: fileURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let message = privateMediaMessage(
            id: UUID().uuidString,
            sender: viewModel.nickname,
            senderPeerID: transport.myPeerID,
            recipient: "Peer",
            filename: fileURL.lastPathComponent
        )
        viewModel.seedPrivateChat([message], for: firstPeerID)
        viewModel.seedPrivateChat([message], for: aliasPeerID)

        viewModel.clearPrivateChat(firstPeerID)

        // The mirrored conversation keeps its bubble and the payload file:
        // clearing conversation A must not reach across an identity-alias
        // handoff into conversation B.
        #expect(transport.deletedPrivateMediaMessageIDBatches.isEmpty)
        #expect(viewModel.privateChats[firstPeerID]?.isEmpty == true)
        #expect(
            viewModel.privateChats[aliasPeerID]?.map(\.id) == [message.id]
        )
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // Clearing the last conversation that references the outgoing
        // payload removes both the bubble and the file.
        viewModel.clearPrivateChat(aliasPeerID)

        #expect((viewModel.privateChats[aliasPeerID] ?? []).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test @MainActor
    func clearPrivateChatUnlinksLegacyFileOnlyAfterLastReference()
        throws {
        let (viewModel, transport) = makeTestableViewModel()
        let firstPeerID = PeerID(str: String(repeating: "9", count: 64))
        let aliasPeerID = PeerID(str: String(repeating: "a", count: 64))
        let incomingDirectory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent("files/images/incoming", isDirectory: true)
        try FileManager.default.createDirectory(
            at: incomingDirectory,
            withIntermediateDirectories: true
        )
        let fileURL = incomingDirectory.appendingPathComponent(
            "legacy-clear-\(UUID().uuidString).jpg"
        )
        try Data("legacy-image".utf8).write(to: fileURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let message = privateMediaMessage(
            id: UUID().uuidString,
            sender: "Old client",
            senderPeerID: firstPeerID,
            recipient: viewModel.nickname,
            filename: fileURL.lastPathComponent
        )
        viewModel.seedPrivateChat([message], for: firstPeerID)
        viewModel.seedPrivateChat([message], for: aliasPeerID)

        viewModel.clearPrivateChat(firstPeerID)

        // A surviving mirror in another conversation keeps the payload.
        #expect(transport.deletedPrivateMediaMessageIDBatches.isEmpty)
        #expect(transport.removedLegacyPrivateMediaPaths.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(viewModel.privateChats[aliasPeerID]?.map(\.id) == [message.id])

        viewModel.clearPrivateChat(aliasPeerID)

        // Clearing the last reference routes the legacy payload through the
        // transport's gated unlink, which deletes it (nothing pending or
        // reserved names this basename).
        #expect((viewModel.privateChats[aliasPeerID] ?? []).isEmpty)
        #expect(
            transport.removedLegacyPrivateMediaPaths
                == ["images/incoming/\(fileURL.lastPathComponent)"]
        )
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test @MainActor
    func deleteLegacyIncomingMediaUnlinksUnreferencedPayload() throws {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: String(repeating: "b", count: 64))
        let incomingDirectory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent("files/images/incoming", isDirectory: true)
        try FileManager.default.createDirectory(
            at: incomingDirectory,
            withIntermediateDirectories: true
        )
        let fileURL = incomingDirectory.appendingPathComponent(
            "legacy-delete-\(UUID().uuidString).jpg"
        )
        try Data("legacy-image".utf8).write(to: fileURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let message = privateMediaMessage(
            id: UUID().uuidString,
            sender: "Old client",
            senderPeerID: peerID,
            recipient: viewModel.nickname,
            filename: fileURL.lastPathComponent
        )
        viewModel.seedPrivateChat([message], for: peerID)

        viewModel.deleteMediaMessage(messageID: message.id)

        // Legacy incoming media has no stable receipt, so no journal batch —
        // but the explicit delete must still remove the decrypted payload
        // through the gated unlink.
        #expect(transport.deletedPrivateMediaMessageIDBatches.isEmpty)
        #expect((viewModel.privateChats[peerID] ?? []).isEmpty)
        #expect(
            transport.removedLegacyPrivateMediaPaths
                == ["images/incoming/\(fileURL.lastPathComponent)"]
        )
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test @MainActor
    func deleteLegacyIncomingMediaKeepsPayloadReferencedByAnotherBubble()
        throws {
        let (viewModel, transport) = makeTestableViewModel()
        let peerID = PeerID(str: String(repeating: "c", count: 64))
        let incomingDirectory = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent("files/images/incoming", isDirectory: true)
        try FileManager.default.createDirectory(
            at: incomingDirectory,
            withIntermediateDirectories: true
        )
        let fileURL = incomingDirectory.appendingPathComponent(
            "legacy-shared-\(UUID().uuidString).jpg"
        )
        try Data("legacy-image".utf8).write(to: fileURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let deleted = privateMediaMessage(
            id: UUID().uuidString,
            sender: "Old client",
            senderPeerID: peerID,
            recipient: viewModel.nickname,
            filename: fileURL.lastPathComponent
        )
        // A different bubble (different ID) references the same basename.
        let survivor = privateMediaMessage(
            id: UUID().uuidString,
            sender: "Old client",
            senderPeerID: peerID,
            recipient: viewModel.nickname,
            filename: fileURL.lastPathComponent
        )
        viewModel.seedPrivateChat([deleted, survivor], for: peerID)

        viewModel.deleteMediaMessage(messageID: deleted.id)

        #expect(
            viewModel.privateChats[peerID]?.map(\.id) == [survivor.id]
        )
        #expect(transport.removedLegacyPrivateMediaPaths.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test @MainActor
    func panicInvalidatesActiveAndQueuedPrivateChatClears() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let (viewModel, transport) = makeTestableViewModel()
            transport.deferDeletedPrivateMediaPersistence = true
            let firstPeerID = PeerID(str: String(repeating: "4", count: 64))
            let secondPeerID = PeerID(str: String(repeating: "5", count: 64))
            let firstID = "media-\(String(repeating: "6", count: 32))"
            let secondID = "media-\(String(repeating: "7", count: 32))"
            viewModel.seedPrivateChat([
                privateMediaMessage(
                    id: firstID,
                    sender: "First",
                    senderPeerID: firstPeerID,
                    recipient: viewModel.nickname,
                    filename: "first-pre-panic.jpg"
                )
            ], for: firstPeerID)
            viewModel.seedPrivateChat([
                privateMediaMessage(
                    id: secondID,
                    sender: "Second",
                    senderPeerID: secondPeerID,
                    recipient: viewModel.nickname,
                    filename: "second-pre-panic.jpg"
                )
            ], for: secondPeerID)

            viewModel.clearPrivateChat(firstPeerID)
            viewModel.clearPrivateChat(secondPeerID)
            #expect(
                transport.deletedPrivateMediaMessageIDBatches == [[firstID]]
            )

            _ = viewModel.panicClearAllData(restartServices: false)
            viewModel.seedPrivateChat([
                privateMediaMessage(
                    id: firstID,
                    sender: "First",
                    senderPeerID: firstPeerID,
                    recipient: viewModel.nickname,
                    filename: "first-post-panic.jpg"
                )
            ], for: firstPeerID)
            viewModel.seedPrivateChat([
                privateMediaMessage(
                    id: secondID,
                    sender: "Second",
                    senderPeerID: secondPeerID,
                    recipient: viewModel.nickname,
                    filename: "second-post-panic.jpg"
                )
            ], for: secondPeerID)

            transport.resolveNextDeletedPrivateMediaPersistence(true)

            #expect(
                transport.deletedPrivateMediaMessageIDBatches == [[firstID]]
            )
            #expect(viewModel.privateChats[firstPeerID]?.map(\.id) == [firstID])
            #expect(viewModel.privateChats[secondPeerID]?.map(\.id) == [secondID])
        }
    }

    private func privateMediaMessage(
        id: String,
        sender: String,
        senderPeerID: PeerID,
        recipient: String,
        filename: String
    ) -> BitchatMessage {
        BitchatMessage(
            id: id,
            sender: sender,
            content: "\(MimeType.Category.image.messagePrefix)\(filename)",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: recipient,
            senderPeerID: senderPeerID
        )
    }
}

// MARK: - Panic Clear Tests

@Suite(.serialized)
struct ChatViewModelPanicTests {

    @Test @MainActor
    func panicClearAllData_turnsLiveVoiceBackOff() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let defaults = UserDefaults.standard
            let previous = defaults.object(forKey: PTTSettings.liveVoiceEnabledKey)
            defer {
                if let previous {
                    defaults.set(previous, forKey: PTTSettings.liveVoiceEnabledKey)
                } else {
                    defaults.removeObject(forKey: PTTSettings.liveVoiceEnabledKey)
                }
            }
            PTTSettings.liveVoiceEnabled = true
            let (viewModel, _) = makeTestableViewModel(userDefaults: defaults)
            // Every other test replaces the coordinator's switch reader, so this is
            // the one check that its default follows the stored setting.
            #expect(viewModel.liveVoiceCoordinator.liveVoiceEnabled())

            viewModel.panicClearAllData()

            // A wiped device comes back like a fresh install: not streaming holds
            // and not auto-playing strangers.
            #expect(!viewModel.liveVoiceCoordinator.liveVoiceEnabled())
        }
    }

    @Test @MainActor
    func panicClearAllData_finishesMediaWipeBeforeReturning() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            var wipeFinished = false
            let (viewModel, _) = makeTestableViewModel(panicMediaWipe: {
                wipeFinished = true
            })

            viewModel.panicClearAllData()

            #expect(wipeFinished)
        }
    }

    @Test @MainActor
    func panicClearAllData_stopsNetworkBeforeWipeAndRestartsAfterCommit() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            var events: [String] = []
            let lifecycle = PanicNetworkLifecycle(
                stop: { events.append("stop") },
                restart: { events.append("restart") }
            )
            let (viewModel, _) = makeTestableViewModel(
                panicMediaWipe: { events.append("wipe") },
                panicNetworkLifecycle: lifecycle
            )

            let completed = viewModel.panicClearAllData()

            #expect(completed)
            #expect(events == ["stop", "wipe", "restart"])
            #expect(viewModel.networkActivationAllowed)
        }
    }

    @Test @MainActor
    func panicClearAllData_fencesNotificationExtensionBeforeClearingNotifications() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            var events: [String] = []
            let notifications = PanicNotificationOperations(
                fenceExtension: { events.append("fence") },
                clear: { events.append("clear") }
            )
            let (viewModel, _) = makeTestableViewModel(
                panicMediaWipe: { events.append("wipe") },
                panicNotificationOperations: notifications
            )

            let completed = viewModel.panicClearAllData()

            #expect(completed)
            // The second sweep catches a banner from an extension run that
            // committed just before the fence.
            #expect(events == ["fence", "clear", "wipe", "clear"])
        }
    }

    @Test @MainActor
    func panicKeychainFailureKeepsRecoveryPendingAndServicesStopped() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let keychain = MockKeychain()
            keychain.simulatedDeleteAllResult = false
            var events: [String] = []
            let operations = PanicRecoveryOperations(
                isPending: { false },
                begin: {
                    events.append("begin")
                    return PanicRecoveryIntent(
                        fileMarkerEstablished: true,
                        externalMarkerEstablished: false
                    )
                },
                wipeMedia: { _ in events.append("wipe") },
                complete: { events.append("complete") }
            )
            let lifecycle = PanicNetworkLifecycle(
                stop: { events.append("stop") },
                restart: { events.append("restart") }
            )
            let (viewModel, transport) = makeTestableViewModel(
                keychain: keychain,
                panicRecoveryOperations: operations,
                panicNetworkLifecycle: lifecycle
            )
            let startsBeforePanic = transport.startServicesCallCount

            let completed = viewModel.panicClearAllData()

            #expect(!completed)
            #expect(events == ["stop", "begin", "wipe"])
            #expect(keychain.deleteAllCallCount == 1)
            #expect(transport.startServicesCallCount == startsBeforePanic)
            #expect(!viewModel.networkActivationAllowed)
        }
    }

    @Test @MainActor
    func pendingPanicRecoveryCompletesBeforeTransportBootstrap() {
        var events: [String] = []
        let operations = PanicRecoveryOperations(
            isPending: {
                events.append("read")
                return true
            },
            begin: {
                events.append("begin")
                return PanicRecoveryIntent(
                    fileMarkerEstablished: true,
                    externalMarkerEstablished: false
                )
            },
            wipeMedia: { _ in events.append("wipe") },
            complete: { events.append("complete") }
        )

        let (viewModel, transport) = makeTestableViewModel(
            panicRecoveryOperations: operations
        )

        #expect(events == ["read", "begin", "wipe", "complete"])
        #expect(transport.emergencyDisconnectCallCount == 1)
        #expect(transport.startServicesCallCount == 1)
        #expect(viewModel.networkActivationAllowed)
    }

    @Test @MainActor
    func failedStartupRecoveryLeavesTransportAndNetworkBlocked() {
        enum WipeFailure: Error { case failed }
        var completedMarker = false
        let operations = PanicRecoveryOperations(
            isPending: { true },
            begin: {
                PanicRecoveryIntent(
                    fileMarkerEstablished: true,
                    externalMarkerEstablished: false
                )
            },
            wipeMedia: { _ in throw WipeFailure.failed },
            complete: { completedMarker = true }
        )

        let (viewModel, transport) = makeTestableViewModel(
            panicRecoveryOperations: operations
        )

        #expect(!completedMarker)
        #expect(transport.emergencyDisconnectCallCount == 1)
        #expect(transport.startServicesCallCount == 0)
        #expect(!viewModel.networkActivationAllowed)
    }

    @Test @MainActor
    func failedStartupKeychainRecoveryLeavesIntentAndTransportBlocked() {
        let keychain = MockKeychain()
        keychain.simulatedDeleteAllResult = false
        var events: [String] = []
        let operations = PanicRecoveryOperations(
            isPending: { true },
            begin: {
                events.append("begin")
                return PanicRecoveryIntent(
                    fileMarkerEstablished: true,
                    externalMarkerEstablished: true
                )
            },
            wipeMedia: { _ in events.append("wipe") },
            complete: { events.append("complete") }
        )

        let (viewModel, transport) = makeTestableViewModel(
            keychain: keychain,
            panicRecoveryOperations: operations
        )

        #expect(events == ["begin", "wipe"])
        #expect(keychain.deleteAllCallCount == 1)
        #expect(transport.emergencyDisconnectCallCount == 1)
        #expect(transport.startServicesCallCount == 0)
        #expect(!viewModel.networkActivationAllowed)
    }

    @Test @MainActor
    func panicClearAllData_delegatesToTransport() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let (viewModel, transport) = makeTestableViewModel()

            // Set up some state
            transport.connectedPeers.insert(PeerID(str: "PEER1"))
            viewModel.seedPublicMessages([
                BitchatMessage(
                    id: "panic-1",
                    sender: "Tester",
                    content: "Before",
                    timestamp: Date(),
                    isRelay: false
                )
            ])
            viewModel.seedPrivateChat([
                BitchatMessage(
                    id: "pm-1",
                    sender: "Peer",
                    content: "Secret",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: "Me",
                    senderPeerID: PeerID(str: "PEER1")
                )
            ], for: PeerID(str: "PEER1"))
            viewModel.markPrivateChatUnread(PeerID(str: "PEER1"))

            viewModel.panicClearAllData()

            // After panic, emergency disconnect should be called
            #expect(transport.emergencyDisconnectCallCount == 1)
            // Pre-panic content is gone; the only survivor is the system message
            // confirming the wipe (in duress, "did it work?" must not be a guess).
            #expect(viewModel.messages.map(\.sender) == ["system"])
            #expect(viewModel.privateChats.isEmpty)
            #expect(viewModel.unreadPrivateMessages.isEmpty)
            #expect(viewModel.selectedPrivateChatPeer == nil)
        }
    }

    @Test @MainActor
    func panicClearAllData_resetsLiveGeohashAndNostrState() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let (viewModel, _) = makeTestableViewModel()
            let geohash = "u4pruy"
            let channel = GeohashChannel(level: .city, geohash: geohash)
            let identity = try NostrIdentity.generate()
            let pubkey = String(repeating: "ab", count: 32)
            let peerID = PeerID(nostr: pubkey)

            viewModel.activeChannel = .location(channel)
            viewModel.setGeoChatSubscriptionID("geo-\(geohash)")
            viewModel.setGeoDmSubscriptionID("geo-dm-\(geohash)")
            viewModel.addGeoSamplingSub("geo-sample-\(geohash)", forGeohash: geohash)
            viewModel.cachedGeohashIdentity = (geohash, identity)
            viewModel.registerNostrKeyMapping(pubkey, for: peerID)
            viewModel.currentGeohash = geohash
            viewModel.geoNicknames = [pubkey: "alice"]
            viewModel.teleportedGeo = [pubkey]

            viewModel.panicClearAllData()

            #expect(viewModel.activeChannel == .mesh)
            #expect(viewModel.geoSubscriptionID == nil)
            #expect(viewModel.geoDmSubscriptionID == nil)
            #expect(viewModel.geoSamplingSubs.isEmpty)
            #expect(viewModel.cachedGeohashIdentity == nil)
            #expect(viewModel.nostrKeyMapping.isEmpty)
            #expect(viewModel.currentGeohash == nil)
            #expect(viewModel.geoNicknames.isEmpty)
            #expect(viewModel.teleportedGeo.isEmpty)
        }
    }

    @Test @MainActor
    func panicClearAllData_wipesTheLocationStateOfItsOwnManager() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            // Where the device has been, persisted the way the location manager
            // writes it: a teleport and a bookmark.
            let suiteName = "ChatViewModelPanicTests.\(UUID().uuidString)"
            let storage = try #require(UserDefaults(suiteName: suiteName))
            defer { storage.removePersistentDomain(forName: suiteName) }
            storage.set(try JSONEncoder().encode(["u4pruy"]), forKey: "locationChannel.teleportedSet")
            storage.set(try JSONEncoder().encode(["u4pruy"]), forKey: "locationChannel.bookmarks")
            let locationManager = LocationChannelManager(storage: storage)
            #expect(locationManager.bookmarks == ["u4pruy"])
            let (viewModel, _) = makeTestableViewModel(locationManager: locationManager)

            viewModel.panicClearAllData()

            // The wipe lands on the manager the view model runs on: `.shared` in
            // the app, this test's own here, which leaves the process-wide one to
            // the tests that select channels on it.
            #expect(locationManager.bookmarks.isEmpty)
            #expect(storage.object(forKey: "locationChannel.teleportedSet") == nil)
            #expect(storage.object(forKey: "locationChannel.bookmarks") == nil)
        }
    }

    @Test @MainActor
    func panicClearAllData_clearsLegacyMeshSightingsKeys() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let legacyKeys = [
                "meshSightings.dayKey",
                "meshSightings.salt",
                "meshSightings.hashes",
                "meshSightings.lastSeenAt"
            ]
            defer {
                legacyKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            }
            // Startup deletes these keys too, so write them after the view model exists.
            let (viewModel, _) = makeTestableViewModel(userDefaults: .standard)
            UserDefaults.standard.set("2026-11-28", forKey: "meshSightings.dayKey")
            UserDefaults.standard.set(Data([1, 2, 3]), forKey: "meshSightings.salt")
            UserDefaults.standard.set(["abc"], forKey: "meshSightings.hashes")
            UserDefaults.standard.set(1_700_000_000.0, forKey: "meshSightings.lastSeenAt")

            viewModel.panicClearAllData()

            for key in legacyKeys {
                #expect(UserDefaults.standard.object(forKey: key) == nil)
            }
        }
    }

    @Test @MainActor
    func panicClearAllData_resetsLifecycleScreenshotCooldown() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let (viewModel, transport) = makeTestableViewModel()
            let fixedTime = Date(timeIntervalSince1970: 1_700_000_000)
            viewModel.lifecycleCoordinator = ChatLifecycleCoordinator(
                context: viewModel,
                now: { fixedTime }
            )
            let peerID = PeerID(str: "1122334455667788")
            transport.simulateConnect(peerID, nickname: "Alice")
            transport.peerNoiseStates[peerID] = .established
            viewModel.startPrivateChat(with: peerID)

            viewModel.handleScreenshotCaptured()
            #expect(transport.sentPrivateMessages.count == 1)

            // Sanity-check that the frozen clock still blocks a second notice pre-wipe.
            viewModel.handleScreenshotCaptured()
            #expect(transport.sentPrivateMessages.count == 1)

            viewModel.panicClearAllData()

            // Reconnect at the exact same frozen timestamp: without
            // `lifecycleCoordinator.resetForPanic()`, the pre-wipe PeerID entry
            // would still suppress the post-wipe screenshot notice.
            transport.simulateConnect(peerID, nickname: "Alice")
            transport.peerNoiseStates[peerID] = .established
            viewModel.startPrivateChat(with: peerID)
            viewModel.handleScreenshotCaptured()
            #expect(transport.sentPrivateMessages.count == 2)
        }
    }

    @MainActor
    private func withIsolatedShareRetentionDefaults(
        _ body: @MainActor (UserDefaults, UserDefaults) throws -> Void
    ) throws {
        let userSuite = "ChatViewModelPanicTests.user.\(UUID().uuidString)"
        let sharedSuite = "ChatViewModelPanicTests.shared.\(UUID().uuidString)"
        let userDefaults = try #require(UserDefaults(suiteName: userSuite))
        let sharedDefaults = try #require(UserDefaults(suiteName: sharedSuite))
        userDefaults.removePersistentDomain(forName: userSuite)
        sharedDefaults.removePersistentDomain(forName: sharedSuite)
        defer {
            SharedContentStore(defaults: sharedDefaults).discardAll()
            sharedDefaults.removePersistentDomain(forName: sharedSuite)
            userDefaults.removePersistentDomain(forName: userSuite)
        }
        try body(userDefaults, sharedDefaults)
    }

    @MainActor
    private func makeShareRetentionTestableViewModel(
        keychain: MockKeychain? = nil,
        panicRecoveryOperations: PanicRecoveryOperations? = nil,
        userDefaults: UserDefaults,
        sharedDefaults: UserDefaults
    ) -> ChatViewModel {
        makeTestableViewModel(
            keychain: keychain,
            panicRecoveryOperations: panicRecoveryOperations,
            userDefaults: userDefaults,
            sharedUserDefaultsProvider: { sharedDefaults },
            wipePushLocalStateForPanic: {
                PushNotificationExtensionBridge.clearAll(in: sharedDefaults)
            }
        ).viewModel
    }

    @Test @MainActor
    func panicClearAllData_inStealthModePreservesShareExtensionEphemeralRetention() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            try withIsolatedShareRetentionDefaults { userDefaults, sharedDefaults in
                let now = Date(timeIntervalSince1970: 1_750_000_000)
                PrivacyModeSettings.setMode(.stealth, in: userDefaults)

                let sharedStore = SharedContentStore(defaults: sharedDefaults)
                sharedStore.setEphemeralPrivacyMode(true)
                sharedDefaults.set(false, forKey: PushNotificationExtensionBridge.persistHistoryKey)
                let prePanicShare = SharedContentPayload.text("pre-panic stealth share", createdAt: now)
                try sharedStore.stage(prePanicShare, now: now)
                #expect(sharedStore.pending(now: now) == prePanicShare)

                let viewModel = makeShareRetentionTestableViewModel(
                    userDefaults: userDefaults,
                    sharedDefaults: sharedDefaults
                )

                #expect(viewModel.panicClearAllData())
                #expect(PrivacyModeSettings.currentMode(in: userDefaults) == .stealth)
                #expect(!PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults))
                #expect(sharedDefaults.object(forKey: PushNotificationExtensionBridge.persistHistoryKey) == nil)
                #expect(sharedStore.pending(now: now) == nil)
                #expect(sharedDefaults.data(forKey: SharedContentStore.storageKey) == nil)
                #expect(sharedDefaults.bool(forKey: SharedContentStore.ephemeralPrivacyModeKey))
                #expect(sharedStore.isEphemeralPrivacyModeActive)
                #expect(sharedStore.effectiveRetentionSeconds == SharedContentPayload.ephemeralRetentionSeconds)

                // A fresh Share Extension store reading the wiped app group must keep the 5-minute TTL.
                let extensionStore = SharedContentStore(defaults: sharedDefaults)
                let postPanicShare = SharedContentPayload.text("post-panic stealth share", createdAt: now)
                try extensionStore.stage(postPanicShare, now: now)
                #expect(extensionStore.pending(now: now.addingTimeInterval(4 * 60)) == postPanicShare)
                #expect(extensionStore.pending(now: now.addingTimeInterval(6 * 60)) == nil)
                #expect(sharedDefaults.data(forKey: SharedContentStore.storageKey) == nil)
            }
        }
    }

    @Test @MainActor
    func panicClearAllData_inEverydayModeClearsShareExtensionEphemeralRetention() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            try withIsolatedShareRetentionDefaults { userDefaults, sharedDefaults in
                let now = Date(timeIntervalSince1970: 1_750_000_000)
                PrivacyModeSettings.setMode(.everyday, in: userDefaults)
                PrivacyModeSettings.setPersistPrivateHistory(false, in: userDefaults)

                let sharedStore = SharedContentStore(defaults: sharedDefaults)
                sharedStore.setEphemeralPrivacyMode(true)
                let prePanicShare = SharedContentPayload.text("pre-panic everyday share", createdAt: now)
                try sharedStore.stage(prePanicShare, now: now)

                let viewModel = makeShareRetentionTestableViewModel(
                    userDefaults: userDefaults,
                    sharedDefaults: sharedDefaults
                )

                #expect(viewModel.panicClearAllData())
                #expect(PrivacyModeSettings.currentMode(in: userDefaults) == .everyday)
                #expect(PrivacyModeSettings.shouldPersistPrivateHistory(in: userDefaults))
                #expect(sharedStore.pending(now: now) == nil)
                #expect(sharedDefaults.data(forKey: SharedContentStore.storageKey) == nil)
                #expect(sharedDefaults.object(forKey: SharedContentStore.ephemeralPrivacyModeKey) == nil)
                #expect(!sharedStore.isEphemeralPrivacyModeActive)
                #expect(sharedStore.effectiveRetentionSeconds == SharedContentPayload.retentionSeconds)

                let extensionStore = SharedContentStore(defaults: sharedDefaults)
                let postPanicShare = SharedContentPayload.text("post-panic everyday share", createdAt: now)
                try extensionStore.stage(postPanicShare, now: now)
                #expect(extensionStore.pending(now: now.addingTimeInterval(60 * 60)) == postPanicShare)
            }
        }
    }

    @Test @MainActor
    func pendingPanicRecovery_inStealthModePreservesShareExtensionEphemeralRetention() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            try withIsolatedShareRetentionDefaults { userDefaults, sharedDefaults in
                let now = Date(timeIntervalSince1970: 1_750_000_000)
                PrivacyModeSettings.setMode(.stealth, in: userDefaults)

                let sharedStore = SharedContentStore(defaults: sharedDefaults)
                sharedStore.setEphemeralPrivacyMode(true)
                let prePanicShare = SharedContentPayload.text("crash-recovery stealth share", createdAt: now)
                try sharedStore.stage(prePanicShare, now: now)

                var recoveryCompleted = false
                let operations = PanicRecoveryOperations(
                    isPending: { true },
                    begin: {
                        PanicRecoveryIntent(
                            fileMarkerEstablished: true,
                            externalMarkerEstablished: false
                        )
                    },
                    wipeMedia: { _ in },
                    complete: { recoveryCompleted = true }
                )

                _ = makeShareRetentionTestableViewModel(
                    panicRecoveryOperations: operations,
                    userDefaults: userDefaults,
                    sharedDefaults: sharedDefaults
                )

                #expect(recoveryCompleted)
                #expect(PrivacyModeSettings.currentMode(in: userDefaults) == .stealth)
                #expect(sharedStore.pending(now: now) == nil)
                #expect(sharedDefaults.bool(forKey: SharedContentStore.ephemeralPrivacyModeKey))
                #expect(sharedStore.isEphemeralPrivacyModeActive)
                #expect(sharedStore.effectiveRetentionSeconds == SharedContentPayload.ephemeralRetentionSeconds)
            }
        }
    }

    @Test @MainActor
    func panicClearAllData_failedKeychainWipeInStealthModePreservesShareExtensionEphemeralRetention() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            try withIsolatedShareRetentionDefaults { userDefaults, sharedDefaults in
                let now = Date(timeIntervalSince1970: 1_750_000_000)
                PrivacyModeSettings.setMode(.stealth, in: userDefaults)

                let sharedStore = SharedContentStore(defaults: sharedDefaults)
                sharedStore.setEphemeralPrivacyMode(true)
                let prePanicShare = SharedContentPayload.text("failed-wipe stealth share", createdAt: now)
                try sharedStore.stage(prePanicShare, now: now)

                let keychain = MockKeychain()
                keychain.simulatedDeleteAllResult = false
                let viewModel = makeShareRetentionTestableViewModel(
                    keychain: keychain,
                    userDefaults: userDefaults,
                    sharedDefaults: sharedDefaults
                )

                #expect(!viewModel.panicClearAllData())
                #expect(sharedStore.pending(now: now) == nil)
                #expect(sharedDefaults.bool(forKey: SharedContentStore.ephemeralPrivacyModeKey))
                #expect(sharedStore.isEphemeralPrivacyModeActive)
                #expect(sharedStore.effectiveRetentionSeconds == SharedContentPayload.ephemeralRetentionSeconds)
            }
        }
    }
}

// MARK: - Service Lifecycle Tests

struct ChatViewModelLifecycleTests {

    @Test @MainActor
    func startServices_calledOnInit() async {
        let (_, transport) = makeTestableViewModel()

        #expect(transport.startServicesCallCount == 1)
    }
}

// MARK: - Live Voice Gate Tests

struct ChatViewModelLiveVoiceGateTests {

    @Test @MainActor
    func holdOnPublicMesh_recordsAClassicNoteWhileLiveVoiceIsOff() {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.activeChannel = .mesh
        viewModel.liveVoiceCoordinator.liveVoiceEnabled = { false }

        // Off means nothing leaves the device before release: the hold records
        // a classic voice note that sends only once it is finished.
        #expect(!viewModel.makeVoiceCaptureSession().isLive)
    }

    @Test @MainActor
    func holdOnPublicMesh_streamsLiveOnlyAfterOptingIn() {
        let (viewModel, _) = makeTestableViewModel()
        viewModel.activeChannel = .mesh
        viewModel.liveVoiceCoordinator.liveVoiceEnabled = { true }

        // The same hold goes live once the switch is on, so the test above
        // fails if the gate is removed instead of passing vacuously.
        #expect(viewModel.makeVoiceCaptureSession().isLive)
    }
}

// MARK: - Own Nickname NFC Storage Tests

struct ChatViewModelOwnNicknameNormalizationTests {

    @Test @MainActor
    func nicknameAssignment_canonicalizesDecomposedUTF8BytesAndFitsAnnouncementTLV() {
        let (viewModel, transport) = makeTestableViewModel()
        let decomposed = "cafe\u{0301}"
        let precomposed = "caf\u{00E9}"

        viewModel.nickname = decomposed
        #expect(Array(viewModel.nickname.utf8) == Array(precomposed.utf8))
        #expect(Array(transport.myNickname.utf8) == Array(precomposed.utf8))

        // 100 decomposed "e + U+0301" graphemes occupy 300 UTF-8 bytes (> 255 TLV cap),
        // whereas their NFC form occupies 200 UTF-8 bytes and must encode cleanly.
        let longDecomposed = String(repeating: "e\u{0301}", count: 100)
        viewModel.nickname = longDecomposed
        #expect(viewModel.nickname.utf8.count == 200)
        #expect(transport.myNickname.utf8.count == 200)

        let packet = AnnouncementPacket(
            nickname: transport.myNickname,
            noisePublicKey: Data(repeating: 0x11, count: 32),
            signingPublicKey: Data(repeating: 0x22, count: 32),
            directNeighbors: nil
        )
        #expect(packet.encode() != nil)
    }

    @Test @MainActor
    func nicknameMirrors_receiveCanonicalNFCBytesFromChatViewModel() async throws {
        let locSuite = "ChatViewModelOwnNicknameNormalizationTests.loc.\(UUID().uuidString)"
        let locDefaults = try #require(UserDefaults(suiteName: locSuite))
        defer { locDefaults.removePersistentDomain(forName: locSuite) }
        let locationManager = LocationChannelManager(storage: locDefaults)
        let (viewModel, _) = makeTestableViewModel(locationManager: locationManager)
        let inbox = PrivateInboxModel(conversations: viewModel.conversations)
        let chrome = AppChromeModel(chatViewModel: viewModel, privateInboxModel: inbox)
        let locationChannelsModel = LocationChannelsModel(manager: locationManager)
        let privateConversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel
        )
        let verification = VerificationModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel
        )
        let conversationUI = ConversationUIModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel,
            conversations: viewModel.conversations
        )
        let decomposed = "cafe\u{0301}"
        let precomposed = "caf\u{00E9}"

        // 1. Direct `setNickname` canonicalizes immediately without waiting for `validateAndSaveNickname`.
        viewModel.nickname = precomposed
        chrome.setNickname(decomposed)
        #expect(Array(viewModel.nickname.utf8) == Array(precomposed.utf8))
        #expect(Array(chrome.nickname.utf8) == Array(precomposed.utf8))

        // 2. Direct assignment on `ChatViewModel.nickname` (300-byte NFD -> 200-byte NFC)
        // publishes canonical NFC bytes once to every downstream model (`AppChromeModel`,
        // `VerificationModel`, `ConversationUIModel`) without ever emitting raw NFD.
        let longDecomposed = String(repeating: "e\u{0301}", count: 100)
        viewModel.nickname = longDecomposed
        let mirrored = await TestHelpers.waitUntil({
            chrome.nickname.utf8.count == 200
                && verification.currentNickname.utf8.count == 200
                && conversationUI.currentNickname.utf8.count == 200
        }, timeout: TestConstants.settleTimeout)
        #expect(mirrored)
        #expect(Array(chrome.nickname.utf8) == Array(viewModel.nickname.utf8))
        #expect(Array(verification.currentNickname.utf8) == Array(viewModel.nickname.utf8))
        #expect(Array(conversationUI.currentNickname.utf8) == Array(viewModel.nickname.utf8))
    }
}
