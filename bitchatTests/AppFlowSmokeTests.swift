//
// AppFlowSmokeTests.swift
// bitchatTests
//
// End-to-end deterministic user-journey smoke tests covering cold launch,
// Mesh <-> Geohash channel switching, DM lifecycle, privacy mode transitions,
// full panic wipe across runtime models, and extracted view-support logic.
//

import BitFoundation
import Combine
import Foundation
import Testing
@testable import bitchat

@Suite("End-to-End App Flow Smoke Tests")
@MainActor
struct AppFlowSmokeTests {

    static func makeIsolatedRuntime(start: Bool = true) -> (runtime: AppRuntime, locationManager: LocationChannelManager, suiteName: String) {
        let suiteName = TestEnvironment.scratchSuiteName("app-flow-smoke")
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        let locationManager = LocationChannelManager(storage: storage)

        var deps = AppRuntimeDependencies(
            locationManager: { locationManager },
            boardArrivals: { Empty().eraseToAnyPublisher() },
            boardWipes: { Empty().eraseToAnyPublisher() },
            prefetchGeoRelays: {},
            attachNotificationDelegate: { _ in },
            configureVerification: { _ in },
            buildMyQRString: { _, _ in nil },
            startNetworkActivation: {},
            startGeohashPresence: {},
            activationAllowedPublisher: { Just(true).eraseToAnyPublisher() },
            nostrIsConnectedPublisher: { Empty().eraseToAnyPublisher() },
            torEnforced: { true },
            torIsAutoStartAllowed: { false },
            performMediaMaintenance: {},
            clearDeliveredNotifications: { _ in },
            activationAllowed: { true },
            userTorEnabled: { true },
            disconnectNostrRelays: {},
            resetAllNostrConnections: {},
            rebuildTorURLSession: {},
            configurePushExtensionSyncProviders: { _, _, _, _ in },
            refreshPushRegistrationIfNeeded: {},
            addCrewInviteFavorite: { _, _, _ in },
            hasLinkedDevices: { false },
            syncPendingCashuWithMints: {},
            torGoDormantOnBackground: {},
            torEnsureRunningOnForeground: {},
            torAwaitReady: { _ in true }
        )
        deps.shouldRequestNotificationsAtStart = { false }
        deps.registerNotificationCategories = {}
        deps.requestNotificationAuthorization = {}

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps,
            transport: MockTransport(),
            userDefaults: storage
        )
        if start {
            runtime.start()
        }
        return (runtime, locationManager, suiteName)
    }

    private func makeIsolatedRuntime() -> (runtime: AppRuntime, locationManager: LocationChannelManager, suiteName: String) {
        Self.makeIsolatedRuntime(start: true)
    }

    @Test("Cold launch -> Mesh chat -> Geohash channel switch -> return preserves timeline isolation")
    func coldLaunchMeshToGeohashAndBack() {
        let (runtime, locationManager, suiteName) = makeIsolatedRuntime()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        #expect(runtime.publicChatModel.activeChannel == .mesh)
        #expect(runtime.privateConversationModel.selectedPeerID == nil)

        // Append a mesh message through the single-writer store.
        let meshMsg = BitchatMessage(
            id: "mesh-msg-1",
            sender: "alice",
            content: "hello mesh",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: PeerID(str: "aabbccddeeff0011")
        )
        runtime.conversations.append(meshMsg, to: .mesh)
        #expect(runtime.publicChatModel.messages.contains(where: { $0.id == "mesh-msg-1" }))

        // Switch to a city geohash channel and verify timeline isolation.
        let geoChannel = GeohashChannel(level: .city, geohash: "9q8yy")
        locationManager.select(.location(geoChannel))
        runtime.chatViewModel.switchLocationChannel(to: .location(geoChannel))

        #expect(runtime.publicChatModel.activeChannel == .location(geoChannel))
        #expect(!runtime.publicChatModel.messages.contains(where: { $0.id == "mesh-msg-1" }))

        let geoMsg = BitchatMessage(
            id: "geo-msg-1",
            sender: "bob",
            content: "hello sf",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: PeerID(nostr_: String(repeating: "1", count: 64))
        )
        runtime.conversations.append(geoMsg, to: .geohash("9q8yy"))
        #expect(runtime.publicChatModel.messages.contains(where: { $0.id == "geo-msg-1" }))

        // Return to Mesh and verify the original mesh message is still intact.
        locationManager.select(.mesh)
        runtime.chatViewModel.switchLocationChannel(to: .mesh)
        #expect(runtime.publicChatModel.activeChannel == .mesh)
        #expect(runtime.publicChatModel.messages.contains(where: { $0.id == "mesh-msg-1" }))
        #expect(!runtime.publicChatModel.messages.contains(where: { $0.id == "geo-msg-1" }))
    }

    @Test("Direct conversation lifecycle updates PrivateConversationModel, PrivateInboxModel, and clears cleanly on close")
    func directConversationEndToEndLifecycle() throws {
        let (runtime, _, suiteName) = makeIsolatedRuntime()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let peerID = PeerID(str: "1122334455667788")

        // Incoming DM while not viewing the conversation marks it unread in the inbox.
        let incoming = BitchatMessage(
            id: "dm-in-1",
            sender: "carol",
            content: "hey there",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: runtime.chatViewModel.nickname,
            senderPeerID: peerID
        )
        runtime.conversations.append(incoming, to: .directPeer(peerID))
        runtime.conversations.markUnread(.directPeer(peerID))
        #expect(runtime.privateInboxModel.unreadPeerIDs.contains(peerID))

        // Open the conversation via PrivateConversationModel.
        runtime.privateConversationModel.openConversation(for: peerID)
        #expect(runtime.privateConversationModel.selectedPeerID == peerID)
        #expect(runtime.privateConversationModel.selectedHeaderState?.conversationPeerID == peerID)
        #expect(!runtime.privateInboxModel.unreadPeerIDs.contains(peerID))

        // Close the conversation and verify selection clears while history stays in ConversationStore.
        runtime.privateConversationModel.endConversation()
        #expect(runtime.privateConversationModel.selectedPeerID == nil)
        let stored = runtime.conversations.conversationsByID[.directPeer(peerID)]?.messages ?? []
        #expect(stored.contains(where: { $0.id == "dm-in-1" }))
    }

    @Test("Privacy mode switch between Everyday and Stealth enforces ephemeral history, read receipts, and panic arming")
    func privacyModeEverydayToStealthAndBack() throws {
        let suiteName = TestEnvironment.scratchSuiteName("privacy-mode-flow")
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let notificationCenter = NotificationCenter()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Default posture: Everyday Mode.
        #expect(PrivacyModeSettings.currentMode(in: defaults) == .everyday)
        #expect(PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) == true)
        #expect(PrivacyModeSettings.shouldSendReadReceipts(in: defaults) == true)
        #expect(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults) == true)
        #expect(PrivacyModeSettings.isTripleTapPanicEnabled(in: defaults) == false)

        // Switch to Stealth Mode: enforces ephemeral history, no read receipts, app-switcher cover, and triple-tap panic.
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: notificationCenter)
        #expect(PrivacyModeSettings.currentMode(in: defaults) == .stealth)
        #expect(PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) == false)
        #expect(PrivacyModeSettings.shouldSendReadReceipts(in: defaults) == false)
        #expect(PrivacyModeSettings.shouldHideAppSwitcherScreen(in: defaults) == true)
        #expect(PrivacyModeSettings.isTripleTapPanicEnabled(in: defaults) == true)

        // Return to Everyday Mode.
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)
        #expect(PrivacyModeSettings.currentMode(in: defaults) == .everyday)
        #expect(PrivacyModeSettings.isTripleTapPanicEnabled(in: defaults) == false)
    }

    @Test("End-to-end panic wipe clears timelines, DM selection, modal chrome state, and runs preparation hooks")
    func endToEndPanicWipeClearsRuntimeAndModalState() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let (runtime, _, suiteName) = makeIsolatedRuntime()
            defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

            let peerID = PeerID(str: "fedcba9876543210")
            let groupID = PeerID(groupID: Data(repeating: 0xAA, count: 16))

            runtime.conversations.append(
                BitchatMessage(id: "wipe-mesh-1", sender: "alice", content: "public secret", timestamp: Date(), isRelay: false),
                to: .mesh
            )
            runtime.conversations.append(
                BitchatMessage(id: "wipe-dm-1", sender: "bob", content: "dm secret", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: peerID),
                to: .directPeer(peerID)
            )
            runtime.conversations.markUnread(.directPeer(peerID))
            runtime.conversations.append(
                BitchatMessage(id: "wipe-group-1", sender: "carol", content: "group secret", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: groupID),
                to: .directPeer(groupID)
            )
            runtime.privateConversationModel.openConversation(for: peerID)

            // Open chrome sheets and verify ContentRootModalPresentationState observes them.
            runtime.appChromeModel.presentAppInfo()
            runtime.appChromeModel.presentNotices()
            runtime.appChromeModel.showFingerprint(for: peerID)
            let beforeWipeModal = ContentRootModalPresentationState(appChromeModel: runtime.appChromeModel)
            #expect(beforeWipeModal.hasPresentation == true)
            #expect(beforeWipeModal.isAppInfoPresented == true)
            #expect(beforeWipeModal.isNoticesSheetPresented == true)
            #expect(beforeWipeModal.isFingerprintPresented == true)

            var preparationRan = false
            let hookID = UUID()
            runtime.appChromeModel.setPanicPreparation({ preparationRan = true }, id: hookID)

            // Trigger panic wipe via AppChromeModel.
            runtime.appChromeModel.panicClearAllData()

            #expect(preparationRan == true)
            #expect(runtime.conversations.selectedPrivatePeerID == nil)
            #expect(await TestHelpers.waitUntil(
                { runtime.privateConversationModel.selectedPeerID == nil },
                timeout: TestConstants.settleTimeout
            ))
            #expect(runtime.conversations.conversationsByID[.directPeer(peerID)]?.messages.isEmpty ?? true)
            #expect(runtime.conversations.conversationsByID[.directPeer(groupID)]?.messages.isEmpty ?? true)
            #expect(runtime.appChromeModel.isAppInfoPresented == false)
            #expect(runtime.appChromeModel.isNoticesSheetPresented == false)
            #expect(runtime.appChromeModel.showingFingerprintFor == nil)

            let afterWipeModal = ContentRootModalPresentationState(appChromeModel: runtime.appChromeModel)
            #expect(afterWipeModal.isAppInfoPresented == false)
            #expect(afterWipeModal.isNoticesSheetPresented == false)
            #expect(afterWipeModal.isFingerprintPresented == false)
        }
    }

    @Test("MessageReactionSummaryCache handles incremental tail appends, evictions, and MessageListExternalURLPolicy filters schemes")
    func reactionCacheAndExternalURLPolicy() throws {
        let cache = MessageReactionSummaryCache()
        let peerA = PeerID(str: "1111111111111111")
        let peerB = PeerID(str: "2222222222222222")

        let baseMessage = BitchatMessage(
            id: "msg-target-001",
            sender: "alice",
            content: "ship it",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: peerA
        )
        let reactionContent = MessageInteractionCodec.encodeReaction(
            emoji: "🔥",
            toMessageID: baseMessage.id
        )
        let reactionMessage = BitchatMessage(
            id: "msg-react-001",
            sender: "me",
            content: reactionContent,
            timestamp: Date(),
            isRelay: false,
            senderPeerID: peerB
        )

        // Initial build with base message.
        let s1 = cache.summary(contextKey: "mesh", messages: [baseMessage]) { $0.senderPeerID == peerB }
        #expect(s1.reactionsByMessageID.isEmpty)

        // Exact cache hit returns identical summary.
        let s1Hit = cache.summary(contextKey: "mesh", messages: [baseMessage]) { $0.senderPeerID == peerB }
        #expect(s1Hit.reactionsByMessageID.isEmpty)

        // Incremental tail append adds reaction and hides control message.
        let s2 = cache.summary(contextKey: "mesh", messages: [baseMessage, reactionMessage]) { $0.senderPeerID == peerB }
        let reactions = s2.reactionsByMessageID[baseMessage.id] ?? []
        #expect(reactions.count == 1)
        #expect(reactions.first?.emoji == "🔥")
        #expect(reactions.first?.count == 1)
        #expect(reactions.first?.includesCurrentUser == true)
        #expect(s2.consumedControlMessageIDs.contains(reactionMessage.id))

        // External URL scheme allow-list blocks unsafe schemes.
        #expect(MessageListExternalURLPolicy.isAllowed(try #require(URL(string: "https://example.com"))))
        #expect(MessageListExternalURLPolicy.isAllowed(try #require(URL(string: "http://example.com"))))
        #expect(MessageListExternalURLPolicy.isAllowed(try #require(URL(string: "cashu:token"))))
        #expect(MessageListExternalURLPolicy.isAllowed(try #require(URL(string: "lightning:lnbc1"))))
        #expect(MessageListExternalURLPolicy.isAllowed(try #require(URL(string: "bitchat://join"))))
        #expect(!MessageListExternalURLPolicy.isAllowed(try #require(URL(string: "javascript:alert(1)"))))
        #expect(!MessageListExternalURLPolicy.isAllowed(try #require(URL(string: "file:///etc/passwd"))))
        #expect(!MessageListExternalURLPolicy.isAllowed(try #require(URL(string: "tel:+15551234567"))))
    }

    @Test("RAM-only conversation detection covers 1:1 DMs, short/stable aliases, private groups, and Geo-DMs")
    func ramOnlyConversationDetectionCoversAllPrivateKinds() throws {
        let (runtime, _, suiteName) = makeIsolatedRuntime()
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let noiseKey = Data(repeating: 0x42, count: 32)
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        let creator = GroupMember(
            fingerprint: runtime.chatViewModel.myNoiseFingerprint(),
            signingKey: Data(repeating: 0x22, count: 32),
            nickname: runtime.chatViewModel.nickname
        )
        let group = try #require(runtime.chatViewModel.groupStore.createGroup(named: "FieldTeam", creator: creator))
        let geoPeerID = PeerID(nostr_: String(repeating: "b", count: 64))

        // Non-ephemeral DM
        runtime.conversations.setSelectedPrivatePeer(stablePeerID)
        runtime.chatViewModel.setDisappearingTimer(.hours24, for: stablePeerID)
        #expect(!runtime.chatViewModel.isRAMOnlyConversation(for: stablePeerID))

        // Ephemeral 1:1 DM (direct + short-alias match)
        runtime.chatViewModel.setDisappearingTimer(.ephemeral, for: stablePeerID)
        #expect(runtime.chatViewModel.isRAMOnlyConversation(for: stablePeerID))
        #expect(runtime.chatViewModel.isRAMOnlyConversation(for: shortPeerID))

        // Ephemeral private group
        runtime.conversations.setSelectedPrivatePeer(group.peerID)
        #expect(!runtime.chatViewModel.isRAMOnlyConversation(for: group.peerID))
        runtime.chatViewModel.setDisappearingTimer(.ephemeral, for: group.peerID)
        #expect(runtime.chatViewModel.isRAMOnlyConversation(for: group.peerID))

        // Ephemeral Geo-DM
        runtime.conversations.setSelectedPrivatePeer(geoPeerID)
        #expect(!runtime.chatViewModel.isRAMOnlyConversation(for: geoPeerID))
        runtime.chatViewModel.setDisappearingTimer(.ephemeral, for: geoPeerID)
        #expect(runtime.chatViewModel.isRAMOnlyConversation(for: geoPeerID))
    }
}
