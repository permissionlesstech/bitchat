import BitFoundation
import Combine
import CryptoKit
import Foundation
import Observation
#if os(iOS)
import SwiftUI
#endif
import Testing
import UserNotifications
@testable import bitchat

@MainActor
private func makeArchitectureViewModel(
    locationManager: LocationChannelManager? = nil
) -> ChatViewModel {
    let keychain = MockKeychain()
    let keychainHelper = MockKeychainHelper()
    let idBridge = NostrIdentityBridge(keychain: keychainHelper)
    let identityManager = MockIdentityManager(keychain)
    let locationManager = locationManager ?? makeArchitectureLocationManager()
    let defaults = UserDefaults(suiteName: "AppArchitectureTests.ud.\(UUID().uuidString)")!

    return ChatViewModel(
        keychain: keychain,
        idBridge: idBridge,
        identityManager: identityManager,
        transport: MockTransport(),
        locationManager: locationManager,
        userDefaults: defaults,
        panicMediaWipe: {}
    )
}

@MainActor
private func makeArchitectureLocationManager() -> LocationChannelManager {
    let suiteName = "AppArchitectureTests.\(UUID().uuidString)"
    let storage = UserDefaults(suiteName: suiteName) ?? .standard
    storage.removePersistentDomain(forName: suiteName)
    return LocationChannelManager(storage: storage)
}

private func makeArchitectureSnapshot(
    peerID: PeerID,
    nickname: String,
    connected: Bool,
    noisePublicKey: Data
) -> TransportPeerSnapshot {
    TransportPeerSnapshot(
        peerID: peerID,
        nickname: nickname,
        isConnected: connected,
        noisePublicKey: noisePublicKey,
        lastSeen: Date()
    )
}

@MainActor
private func makeArchitectureMessage(
    id: String,
    timestamp: TimeInterval = 0,
    content: String? = nil,
    isPrivate: Bool = false,
    senderPeerID: PeerID = PeerID(str: "peer-a")
) -> BitchatMessage {
    BitchatMessage(
        id: id,
        sender: "alice",
        content: content ?? "message \(id)",
        timestamp: Date(timeIntervalSince1970: timestamp),
        isRelay: false,
        originalSender: nil,
        isPrivate: isPrivate,
        recipientNickname: isPrivate ? "builder" : nil,
        senderPeerID: senderPeerID
    )
}

@MainActor
private func waitUntil(
    // Settle deadline, not a latency budget (see TestConstants.settleTimeout):
    // the old 3s default flaked on CI the moment a Combine hop through
    // receive(on: .main) was starved. Every caller waits for a condition to
    // become true, so passing runs return immediately.
    timeoutNanoseconds: UInt64 = UInt64(TestConstants.settleTimeout * 1_000_000_000),
    pollNanoseconds: UInt64 = 20_000_000,
    _ condition: @escaping @MainActor () -> Bool
) async {
    let timeout = Double(timeoutNanoseconds) / 1_000_000_000
    let deadline = Date().addingTimeInterval(timeout)

    while !condition(), Date() < deadline {
        try? await Task.sleep(nanoseconds: pollNanoseconds)
    }
}

@Suite("App Architecture Tests", .serialized)
struct AppArchitectureTests {

    @Test("PeerIdentityStore owns fingerprint, mapping, and verification state")
    @MainActor
    func peerIdentityStoreOwnsIdentityState() {
        let store = PeerIdentityStore()
        let shortPeerID = PeerID(str: "peer-short")
        let stablePeerID = PeerID(str: "peer-stable")

        store.setStablePeerID(stablePeerID, forShortID: shortPeerID)
        store.setFingerprint("fp-1", for: shortPeerID)
        store.setSelectedPrivateChatFingerprint("fp-1")
        store.setCachedEncryptionStatus(.noiseHandshaking, for: shortPeerID)
        store.setEncryptionStatus(.noiseSecured, for: shortPeerID)
        store.setVerified("fp-1", verified: true)

        #expect(store.stablePeerID(forShortID: shortPeerID) == stablePeerID)
        #expect(store.shortPeerID(forStablePeerID: stablePeerID) == shortPeerID)
        #expect(store.fingerprint(for: shortPeerID) == "fp-1")
        #expect(store.selectedPrivateChatFingerprint == "fp-1")
        #expect(store.encryptionStatuses[shortPeerID] == .noiseSecured)
        #expect(store.cachedEncryptionStatus(for: shortPeerID) == nil)
        #expect(store.isVerified("fp-1"))

        store.clearAll()

        #expect(store.encryptionStatuses.isEmpty)
        #expect(store.verifiedFingerprints.isEmpty)
        #expect(store.peerFingerprintsByPeerID.isEmpty)
        #expect(store.selectedPrivateChatFingerprint == nil)
        #expect(store.stablePeerID(forShortID: shortPeerID) == nil)
    }

    @Test("LocationPresenceStore normalizes and resets geohash presence state")
    @MainActor
    func locationPresenceStoreNormalizesPresenceState() {
        let store = LocationPresenceStore()

        store.setCurrentGeohash("U4PRUY")
        store.replaceGeoNicknames([
            "ABCDEF": "alice",
            "123456": "bob"
        ])
        store.markTeleported("ABCDEF")
        store.replaceTeleportedGeo(Set(["FEDCBA", "123456"]))

        #expect(store.currentGeohash == "u4pruy")
        #expect(store.geoNicknames["abcdef"] == "alice")
        #expect(store.geoNicknames["123456"] == "bob")
        #expect(store.teleportedGeo == Set(["fedcba", "123456"]))

        store.reset()

        #expect(store.currentGeohash == nil)
        #expect(store.geoNicknames.isEmpty)
        #expect(store.teleportedGeo.isEmpty)
    }

    @Test("LocationPresenceStore bounds and prunes teleported geohash participants")
    @MainActor
    func locationPresenceStoreBoundsTeleportedParticipants() {
        let store = LocationPresenceStore(teleportedGeoCapacity: 2)

        store.setCurrentGeohash("u4pruy")
        store.markTeleported("AAAAAA")
        store.markTeleported("BBBBBB")
        store.markTeleported("CCCCCC")

        #expect(store.teleportedGeo == Set(["bbbbbb", "cccccc"]))

        store.retainTeleportedGeo(keeping: Set(["CCCCCC"]))
        #expect(store.teleportedGeo == Set(["cccccc"]))

        store.setCurrentGeohash("u4pruz")
        #expect(store.teleportedGeo.isEmpty)
    }

    @Test("LocationPresenceStore bounds geohash nicknames and clears on channel switch")
    @MainActor
    func locationPresenceStoreBoundsGeoNicknames() {
        let store = LocationPresenceStore(geoNicknameCapacity: 2)

        store.setCurrentGeohash("u4pruy")
        store.setNickname("alice", for: "AAAAAA")
        store.setNickname("bob", for: "BBBBBB")
        store.setNickname("carol", for: "CCCCCC")

        #expect(store.geoNicknames == ["bbbbbb": "bob", "cccccc": "carol"])

        store.setCurrentGeohash("u4pruz")
        #expect(store.geoNicknames.isEmpty)
    }

    @Test("PeerHandle equality and hashing use the canonical identity only")
    func peerHandleEqualityUsesCanonicalIdentity() {
        let first = PeerHandle(id: "noise:abc123", routingPeerID: PeerID(str: "peer-a"))
        let second = PeerHandle(id: "noise:abc123", routingPeerID: PeerID(str: "peer-b"))

        #expect(first == second)
        #expect(Set([first, second]).count == 1)
    }

    @Test("ConversationStore orders timelines and replaces duplicates by message ID")
    @MainActor
    func conversationStoreOrdersAndDedupsMessages() {
        let store = ConversationStore()
        let older = makeArchitectureMessage(id: "m1", timestamp: 1, content: "first")
        let newer = makeArchitectureMessage(id: "m2", timestamp: 2, content: "second")
        let replacement = makeArchitectureMessage(id: "m2", timestamp: 2, content: "second-updated")

        store.append(newer, to: .mesh)
        store.append(older, to: .mesh)
        store.upsertByID(replacement, in: .mesh)

        let messages = store.conversation(for: .mesh).messages
        #expect(messages.map(\.id) == ["m1", "m2"])
        #expect(messages.last?.content == "second-updated")
    }

    @Test("ConversationStore tracks unread direct conversations by routing peer ID")
    @MainActor
    func conversationStoreTracksUnreadDirectConversations() {
        let store = ConversationStore()
        let peerID = PeerID(str: "peer-1")
        let message = makeArchitectureMessage(id: "dm-1", isPrivate: true, senderPeerID: peerID)

        store.append(message, to: .directPeer(peerID))
        store.markUnread(.directPeer(peerID))

        #expect(store.conversation(for: .directPeer(peerID)).messages.map(\.id) == ["dm-1"])
        #expect(store.unreadDirectRoutingPeerIDs() == Set([peerID]))
        #expect(store.conversation(for: .directPeer(peerID)).isUnread)

        store.markRead(.directPeer(peerID))
        #expect(store.unreadDirectRoutingPeerIDs().isEmpty)
        #expect(!store.conversation(for: .directPeer(peerID)).isUnread)
    }

    @Test("ConversationStore derives the selected conversation from channel and private peer")
    @MainActor
    func conversationStoreTracksSelectedConversationContext() {
        let store = ConversationStore()
        let peerID = PeerID(str: "0011223344556677")
        let geohashChannel = ChannelID.location(GeohashChannel(level: .city, geohash: "9q8yy"))

        store.setActiveChannel(geohashChannel)
        store.setSelectedPrivatePeer(peerID)

        #expect(store.activeChannel == geohashChannel)
        #expect(store.selectedPrivatePeerID == peerID)
        // The open private chat wins the derived selection.
        #expect(store.selectedConversationID == ConversationID.directPeer(peerID))

        store.setSelectedPrivatePeer(nil)
        // Selection falls back to the active public channel.
        #expect(store.selectedConversationID == ConversationID(channelID: geohashChannel))

        store.setActiveChannel(.mesh)
        #expect(store.activeChannel == ChannelID.mesh)
        #expect(store.selectedPrivatePeerID == nil)
        #expect(store.selectedConversationID == ConversationID.mesh)
    }

    @Test("ConversationStore re-keys a direct conversation via the migrate intent")
    @MainActor
    func conversationStoreMigratesDirectConversationsBetweenPeerIDs() {
        let store = ConversationStore()
        let noiseKey = Data((0..<32).map(UInt8.init))
        let shortPeerID = PeerID(str: "0011223344556677")
        let fullPeerID = PeerID(hexData: noiseKey)

        store.append(
            makeArchitectureMessage(id: "dm-1", timestamp: 1, isPrivate: true, senderPeerID: shortPeerID),
            to: .directPeer(shortPeerID)
        )
        store.markUnread(.directPeer(shortPeerID))
        store.setSelectedPrivatePeer(shortPeerID)

        store.migrateConversation(from: .directPeer(shortPeerID), to: .directPeer(fullPeerID))

        // Raw keying: the old peer's conversation is gone, the new peer's
        // conversation holds the timeline, unread and selection carried over.
        #expect(store.conversationsByID[.directPeer(shortPeerID)] == nil)
        #expect(Set(store.directMessagesByRoutingPeerID().keys) == Set([fullPeerID]))
        #expect(store.directMessagesByRoutingPeerID()[fullPeerID]?.map(\.id) == ["dm-1"])
        #expect(store.unreadDirectRoutingPeerIDs() == Set([fullPeerID]))
        #expect(store.selectedPrivatePeerID == fullPeerID)
        #expect(store.selectedConversationID == ConversationID.directPeer(fullPeerID))
    }

    @Test("PrivateInboxModel reads direct message state from the ConversationStore")
    @MainActor
    func privateInboxModelReadsDirectMessageStateFromConversationStore() {
        let store = ConversationStore()
        let inboxModel = PrivateInboxModel(conversations: store)
        let messagePeerID = PeerID(str: "peer-1")
        let unreadOnlyPeerID = PeerID(str: "peer-2")
        let selectedOnlyPeerID = PeerID(str: "peer-3")

        store.append(
            makeArchitectureMessage(id: "dm-1", isPrivate: true, senderPeerID: messagePeerID),
            to: .directPeer(messagePeerID)
        )
        store.markUnread(.directPeer(messagePeerID))
        store.markUnread(.directPeer(unreadOnlyPeerID))
        store.setSelectedPrivatePeer(selectedOnlyPeerID)

        // Reads are synchronous against the single-writer store.
        #expect(inboxModel.selectedPeerID == selectedOnlyPeerID)
        #expect(inboxModel.unreadPeerIDs == Set([messagePeerID, unreadOnlyPeerID]))
        #expect(inboxModel.messages(for: messagePeerID).map(\.id) == ["dm-1"])
        #expect(inboxModel.messages(for: unreadOnlyPeerID).isEmpty)
        #expect(inboxModel.messages(for: selectedOnlyPeerID).isEmpty)
    }

    @Test("PrivateInboxModel republishes only for the selected conversation")
    @MainActor
    func privateInboxModelIsolatesBackgroundConversations() {
        let store = ConversationStore()
        let inboxModel = PrivateInboxModel(conversations: store)
        let selectedPeerID = PeerID(str: "peer-selected")
        let backgroundPeerID = PeerID(str: "peer-background")
        store.setSelectedPrivatePeer(selectedPeerID)

        let emissions = ObservationCounter()
        withObservationTracking {
            _ = inboxModel.messages(for: selectedPeerID)
        } onChange: {
            emissions.increment()
        }

        store.append(
            makeArchitectureMessage(id: "dm-bg-1", isPrivate: true, senderPeerID: backgroundPeerID),
            to: .directPeer(backgroundPeerID)
        )
        // An append to a background chat does not invalidate the selected DM timeline.
        #expect(emissions.value == 0)

        store.append(
            makeArchitectureMessage(id: "dm-sel-1", isPrivate: true, senderPeerID: selectedPeerID),
            to: .directPeer(selectedPeerID)
        )
        #expect(emissions.value == 1)
        #expect(inboxModel.messages(for: selectedPeerID).map(\.id) == ["dm-sel-1"])
    }

    @Test("PrivateInboxModel republishes read receipts for the selected DM (ephemeral- and stable-keyed)")
    @MainActor
    func privateInboxModelRepublishesReadReceiptsForSelectedConversation() {
        // A DM's messages can live under BOTH .directPeer(ephemeral) and
        // .directPeer(stableKey) (a copy shares one BitchatMessage
        // instance); the view's read-receipt update must fire no matter
        // which of the two keys the selection holds.
        let ephemeralPeerID = PeerID(str: "abcdef1234567890")
        let stablePeerID = PeerID(str: String(repeating: "ab", count: 32))

        for selectedPeerID in [ephemeralPeerID, stablePeerID] {
            let store = ConversationStore()
            let inboxModel = PrivateInboxModel(conversations: store)
            store.setSelectedPrivatePeer(selectedPeerID)

            // One shared instance in both direct conversations.
            let message = makeArchitectureMessage(
                id: "dm-read-1",
                isPrivate: true,
                senderPeerID: ephemeralPeerID
            )
            store.append(message, to: .directPeer(ephemeralPeerID))
            store.upsertByID(message, in: .directPeer(stablePeerID))

            let emissions = ObservationCounter()
            withObservationTracking {
                _ = inboxModel.messages(for: selectedPeerID)
            } onChange: {
                emissions.increment()
            }

            // ID-only intent — the exact call `ChatDeliveryCoordinator`
            // makes when a READ ack arrives.
            let read = DeliveryStatus.read(by: "builder", at: Date(timeIntervalSince1970: 100))
            #expect(store.setDeliveryStatus(read, forMessageID: "dm-read-1"))

            // The fan-out emits .statusChanged for both containing
            // conversations; exactly the selected one invalidates the timeline.
            #expect(emissions.value == 1)
            #expect(inboxModel.messages(for: selectedPeerID).first?.deliveryStatus == read)
        }
    }

    @Test("PublicChatModel ignores appends to background conversations")
    @MainActor
    func publicChatModelIsolatesBackgroundConversations() {
        let store = ConversationStore()
        store.setActiveChannel(.mesh)
        let model = PublicChatModel(conversations: store)

        let activeEmissions = ObservationCounter()
        withObservationTracking {
            _ = model.messages
        } onChange: {
            activeEmissions.increment()
        }

        store.append(makeArchitectureMessage(id: "mesh-1"), to: .mesh)
        #expect(activeEmissions.value == 1)
        #expect(model.messages.map(\.id) == ["mesh-1"])

        // Re-arm observation and verify appends to a background geohash
        // channel and to a private chat do not invalidate the active timeline.
        let backgroundEmissions = ObservationCounter()
        withObservationTracking {
            _ = model.messages
        } onChange: {
            backgroundEmissions.increment()
        }
        store.append(makeArchitectureMessage(id: "geo-1"), to: .geohash("u4pruyd"))
        store.append(
            makeArchitectureMessage(id: "dm-1", isPrivate: true),
            to: .directPeer(PeerID(str: "peer-1"))
        )
        #expect(backgroundEmissions.value == 0)
        #expect(model.messages.map(\.id) == ["mesh-1"])

        // Switching the channel retargets the observation.
        store.setActiveChannel(.location(GeohashChannel(level: .neighborhood, geohash: "u4pruyd")))
        #expect(model.messages.map(\.id) == ["geo-1"])
        store.append(makeArchitectureMessage(id: "geo-2", timestamp: 1), to: .geohash("u4pruyd"))
        #expect(model.messages.map(\.id) == ["geo-1", "geo-2"])
    }

    @Test("AppChromeModel mirrors nickname and unread state through focused models")
    @MainActor
    func appChromeModelMirrorsNicknameAndUnreadState() async {
        let viewModel = makeArchitectureViewModel()
        let conversations = ConversationStore()
        let privateInboxModel = PrivateInboxModel(conversations: conversations)
        let chromeModel = AppChromeModel(chatViewModel: viewModel, privateInboxModel: privateInboxModel)

        chromeModel.setNickname("builder")
        await waitUntil {
            viewModel.nickname == "builder" && chromeModel.nickname == "builder"
        }

        #expect(viewModel.nickname == "builder")
        #expect(chromeModel.nickname == "builder")
        #expect(!chromeModel.hasUnreadPrivateMessages)

        let peerID = PeerID(str: "peer-1")
        conversations.markUnread(.directPeer(peerID))
        await waitUntil {
            chromeModel.hasUnreadPrivateMessages
        }

        #expect(chromeModel.hasUnreadPrivateMessages)
    }

    @Test("AppChromeModel owns fingerprint and screenshot presentation state")
    @MainActor
    func appChromeModelOwnsPresentationState() {
        let viewModel = makeArchitectureViewModel()
        let privateInboxModel = PrivateInboxModel(conversations: ConversationStore())
        let chromeModel = AppChromeModel(chatViewModel: viewModel, privateInboxModel: privateInboxModel)
        let peerID = PeerID(str: "peer-2")

        chromeModel.showFingerprint(for: peerID)
        chromeModel.presentAppInfo()
        chromeModel.triggerScreenshotPrivacyWarning()

        #expect(chromeModel.showingFingerprintFor == peerID)
        #expect(chromeModel.isAppInfoPresented)
        #expect(chromeModel.showScreenshotPrivacyWarning)

        chromeModel.clearFingerprint()
        #expect(chromeModel.showingFingerprintFor == nil)
    }

    @Test("App Info pane routing: a promised pane overrides the sticky memory, a plain present never touches it")
    @MainActor
    func presentAppInfoPaneRouting() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let viewModel = makeArchitectureViewModel()
            let privateInboxModel = PrivateInboxModel(conversations: ConversationStore())
            let chromeModel = AppChromeModel(chatViewModel: viewModel, privateInboxModel: privateInboxModel)

            // The sticky pane lives in standard defaults (@AppStorage's store);
            // restore whatever was there so this test can't leak state.
            let key = "appInfo.selectedPane"
            let defaults = UserDefaults.standard
            let original = defaults.string(forKey: key)
            defer {
                if let original {
                    defaults.set(original, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }

            // First-ever open: the logo tap passes no pane, and the absent key is
            // what lands new users on the gentler Info default — a plain present
            // must not create it.
            defaults.removeObject(forKey: key)
            chromeModel.presentAppInfo()
            #expect(defaults.string(forKey: key) == nil)
            #expect(chromeModel.isAppInfoPresented)

            // Later opens: the logo tap keeps whatever pane the sheet was left on.
            chromeModel.isAppInfoPresented = false
            defaults.set(AppInfoView.Pane.info.rawValue, forKey: key)
            chromeModel.presentAppInfo()
            #expect(defaults.string(forKey: key) == AppInfoView.Pane.info.rawValue)
            #expect(chromeModel.isAppInfoPresented)

            // Controls that promise a pane (such as the Chats nickname button
            // opening settings) must land there even against sticky memory.
            chromeModel.isAppInfoPresented = false
            chromeModel.presentAppInfo(pane: .settings)
            #expect(defaults.string(forKey: key) == AppInfoView.Pane.settings.rawValue)
            #expect(chromeModel.isAppInfoPresented)
        }
    }

    @Test("Triple-tap panic entry point only raises the confirmation dialog")
    @MainActor
    func requestPanicWipeAsksBeforeDestroying() {
        let viewModel = makeArchitectureViewModel()
        let privateInboxModel = PrivateInboxModel(conversations: ConversationStore())
        let chromeModel = AppChromeModel(chatViewModel: viewModel, privateInboxModel: privateInboxModel)
        viewModel.seedPublicMessages([
            BitchatMessage(
                id: "keep-1",
                sender: "Tester",
                content: "still here",
                timestamp: Date(),
                isRelay: false
            )
        ])

        chromeModel.requestPanicWipe()

        // The gesture must never wipe directly — a fumbled tap on the logo
        // (single-tap opens App Info) cannot be allowed to destroy identity.
        #expect(chromeModel.showPanicConfirmation)
        #expect(viewModel.messages.map(\.id) == ["keep-1"])
    }

    @Test("Panic wipe dismisses chrome sheets so its outcome is visible")
    @MainActor
    func panicWipeDismissesChromePresentation() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let viewModel = makeArchitectureViewModel()
            let privateInboxModel = PrivateInboxModel(conversations: ConversationStore())
            let chromeModel = AppChromeModel(chatViewModel: viewModel, privateInboxModel: privateInboxModel)

            // The App Info danger-zone path wipes while its own sheet is up; the
            // success message and the failed-wipe banner both render on the root
            // timeline, so any sheet left presented would hide the one signal
            // that says whether the wipe worked.
            chromeModel.presentAppInfo()
            chromeModel.presentNotices()
            chromeModel.showFingerprint(for: PeerID(str: "peer-3"))
            let tokenBeforePanic = chromeModel.panicResetToken
            var didClearRootImagePreview = false
            var didClearRootModals = false
            // Confirmations in two windows are independent. Ending the first
            // must not unblock the Bluetooth alert in the second.
            chromeModel.requestFriendInviteConfirmation("bitchat://invite?first")
            let first = chromeModel.beginPendingFriendInviteConfirmation()
            chromeModel.requestFriendInviteConfirmation("bitchat://invite?second")
            let second = chromeModel.beginPendingFriendInviteConfirmation()
            #expect(chromeModel.activeFriendInviteConfirmations.count == 2)
            if let first { chromeModel.endFriendInviteConfirmation(first.id) }
            #expect(chromeModel.isFriendInviteHoldingAlerts)
            #expect(second.map { chromeModel.activeFriendInviteConfirmations.contains($0.id) } == true)
            // An invite link can wait behind a modal; a wipe must drop it too.
            chromeModel.requestFriendInviteConfirmation("bitchat://invite?pending")

            ContentView.prepareForPanic(
                voiceRecordingVM: nil,
                draftModel: nil,
                leaveSystemPTTChannel: {},
                clearImagePreview: { didClearRootImagePreview = true },
                clearRootModals: { didClearRootModals = true }
            )
            chromeModel.panicClearAllData()

            #expect(!chromeModel.isAppInfoPresented)
            #expect(!chromeModel.isNoticesSheetPresented)
            #expect(chromeModel.showingFingerprintFor == nil)
            #expect(chromeModel.panicResetToken == tokenBeforePanic &+ 1)
            #expect(didClearRootImagePreview)
            #expect(didClearRootModals)
            #expect(chromeModel.pendingFriendInvite == nil)
            #expect(chromeModel.activeFriendInviteConfirmations.isEmpty)
            #expect(!chromeModel.isFriendInviteHoldingAlerts)
        }
    }

    @Test("Recent chats list direct conversations with people absent from the rosters")
    @MainActor
    func peerListModelSurfacesRecentChatsForAbsentPeers() async {
        let viewModel = makeArchitectureViewModel()
        let offlinePeerID = PeerID(str: "00000000000000aa")
        let groupPeerID = PeerID(groupID: Data(repeating: 0xAB, count: 16))

        // A DM thread from a passerby who has since gone offline: not in
        // allPeers, not a favorite — previously unreachable once read.
        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "dm-1",
                sender: "passerby",
                content: "hello from the train",
                timestamp: Date(timeIntervalSince1970: 100),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "me",
                senderPeerID: offlinePeerID
            )
        ], for: offlinePeerID)
        // Group threads have their own section and must not duplicate here.
        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "gm-1",
                sender: "member",
                content: "group hello",
                timestamp: Date(timeIntervalSince1970: 200),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "me",
                senderPeerID: groupPeerID
            )
        ], for: groupPeerID)

        let peerListModel = PeerListModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: LocationChannelsModel(manager: viewModel.locationManager)
        )

        await waitUntil {
            peerListModel.recentChatRows.contains { $0.peerID == offlinePeerID }
        }

        #expect(peerListModel.recentChatRows.map(\.peerID) == [offlinePeerID])
        #expect(peerListModel.recentChatRows.first?.lastActivity == Date(timeIntervalSince1970: 100))
        // The roster doesn't list this peer — that's exactly why the row exists.
        #expect(!peerListModel.meshRows.contains { $0.peerID == offlinePeerID })

        // A geoDM thread resolves through the Nostr mapping (bare-key
        // fallback here), never resolveNickname's mesh-only anon fallback.
        // Its key comes from the geohash and the sender's pubkey.
        let pubkeyHex = String(repeating: "ab", count: 32)
        let geoDMPeer = PeerID(nostr_: pubkeyHex, geohash: "u4pruy")
        viewModel.seedPrivateChat([
            BitchatMessage(
                id: "geo-1",
                sender: "stranger",
                content: "hello from another cell",
                timestamp: Date(timeIntervalSince1970: 300),
                isRelay: false,
                isPrivate: true,
                recipientNickname: "me",
                senderPeerID: geoDMPeer
            )
        ], for: geoDMPeer)

        await waitUntil {
            peerListModel.recentChatRows.contains { $0.peerID == geoDMPeer }
        }
        let geoRow = peerListModel.recentChatRows.first { $0.peerID == geoDMPeer }
        #expect(geoRow?.displayName == geoDMPeer.bare)

        // While that person is visible in the roster of the selected
        // channel, the chat row collapses — same absent-from-rosters
        // contract as mesh.
        viewModel.locationManager.select(.location(GeohashChannel(level: .city, geohash: "u4pruy")))

        // Re-assert the tracker state on every poll: the view model's own
        // channel binding delivers its initial .mesh selection asynchronously
        // and resets the active participant geohash when it lands
        // (GeohashSubscriptionManager.setActiveParticipantGeohash(nil)) — on
        // a loaded parallel runner that reset arrives AFTER this setup and
        // the dedup can never happen. Both calls are idempotent, so the
        // interference heals on the next poll while a genuine dedup failure
        // still times out.
        await waitUntil {
            viewModel.participantTracker.setActiveGeohash("u4pruy")
            viewModel.participantTracker.recordParticipant(pubkeyHex: pubkeyHex, geohash: "u4pruy")
            return !peerListModel.recentChatRows.contains { $0.peerID == geoDMPeer }
        }
        #expect(!peerListModel.recentChatRows.contains { $0.peerID == geoDMPeer })
        #expect(peerListModel.recentChatRows.map(\.peerID) == [offlinePeerID])
    }

    @Test("PrivateConversationModel resolves canonical header state for the selected DM")
    @MainActor
    func privateConversationModelResolvesSelectedHeaderState() async {
        let viewModel = makeArchitectureViewModel()
        guard let transport = viewModel.meshService as? MockTransport else {
            Issue.record("Expected ChatViewModel meshService to be a MockTransport in architecture tests")
            return
        }
        let locationChannelsModel = LocationChannelsModel(manager: makeArchitectureLocationManager())
        let conversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel
        )

        let noiseKey = Data((0..<32).map(UInt8.init))
        let shortPeerID = PeerID(str: "0011223344556677")
        let fullPeerID = PeerID(hexData: noiseKey)
        transport.peerNicknames[shortPeerID] = "alice"
        transport.reachablePeers.insert(shortPeerID)
        viewModel.allPeers = [
            BitchatPeer(
                peerID: shortPeerID,
                noisePublicKey: noiseKey,
                nickname: "alice",
                isConnected: false,
                isReachable: true
            )
        ]

        conversationModel.openConversation(for: fullPeerID)
        await waitUntil {
            conversationModel.selectedPeerID == fullPeerID
        }

        #expect(conversationModel.selectedPeerID == fullPeerID)
        #expect(conversationModel.selectedHeaderState?.headerPeerID == shortPeerID)
        #expect(conversationModel.selectedHeaderState?.displayName == "alice")
        #expect(conversationModel.selectedHeaderState?.availability == .meshReachable)
        #expect(conversationModel.selectedHeaderState?.encryptionStatus == .noHandshake)

        conversationModel.endConversation()
        await waitUntil {
            conversationModel.selectedPeerID == nil
        }
        #expect(conversationModel.selectedPeerID == nil)
        #expect(conversationModel.selectedHeaderState == nil)
    }

    @Test("ConversationUIModel and ComposerAutocompleteModel mirror composer state and forward sends")
    @MainActor
    func conversationUIModelMirrorsComposerStateAndForwardsSends() async {
        let locationManager = makeArchitectureLocationManager()
        let viewModel = makeArchitectureViewModel(locationManager: locationManager)
        guard let transport = viewModel.meshService as? MockTransport else {
            Issue.record("Expected ChatViewModel meshService to be a MockTransport in architecture tests")
            return
        }

        locationManager.select(.mesh)
        let locationChannelsModel = LocationChannelsModel(manager: locationManager)
        let privateConversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel
        )
        let uiModel = ConversationUIModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel,
            conversations: viewModel.conversations
        )
        let autocompleteModel = ComposerAutocompleteModel(chatViewModel: viewModel)
        let geohashChannel = ChannelID.location(GeohashChannel(level: .city, geohash: "9q8yy"))
        defer {
            locationManager.select(.mesh)
        }
        viewModel.nickname = "builder"
        viewModel.autocompleteSuggestions = ["alice"]
        viewModel.showAutocomplete = true
        locationChannelsModel.select(geohashChannel)

        await waitUntil {
            viewModel.activeChannel == geohashChannel &&
            uiModel.currentNickname == "builder" &&
            autocompleteModel.showAutocomplete &&
            autocompleteModel.autocompleteSuggestions == ["alice"] &&
            !uiModel.canSendMediaInCurrentContext
        }

        #expect(viewModel.activeChannel == geohashChannel)
        #expect(uiModel.currentNickname == "builder")
        #expect(autocompleteModel.showAutocomplete)
        #expect(autocompleteModel.autocompleteSuggestions == ["alice"])
        #expect(!uiModel.canSendMediaInCurrentContext)

        locationChannelsModel.select(ChannelID.mesh)
        await waitUntil {
            viewModel.activeChannel == ChannelID.mesh &&
            uiModel.canSendMediaInCurrentContext
        }

        #expect(viewModel.activeChannel == ChannelID.mesh)
        #expect(uiModel.canSendMediaInCurrentContext)

        uiModel.sendMessage("hello mesh")

        await waitUntil {
            transport.sentMessages.last?.content == "hello mesh"
        }

        #expect(transport.sentMessages.last?.content == "hello mesh")
    }

    @Test("Autocomplete changes do not invalidate ConversationUIModel and ComposerAutocompleteModel skips duplicates")
    @MainActor
    func conversationUIModelSkipsUnchangedComposerState() async {
        let viewModel = makeArchitectureViewModel()
        let locationChannelsModel = LocationChannelsModel(manager: makeArchitectureLocationManager())
        let privateConversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel
        )
        let uiModel = ConversationUIModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel,
            conversations: viewModel.conversations
        )
        let autocompleteModel = ComposerAutocompleteModel(chatViewModel: viewModel)

        // Bindings deliver on the main queue in FIFO order: once this change
        // lands, every initial value delivered before it has landed too.
        viewModel.selectedAutocompleteIndex = 1
        await waitUntil { autocompleteModel.selectedAutocompleteIndex == 1 }

        let uiInvalidations = ObservationCounter()
        let autocompleteSuggestionsInvalidations = ObservationCounter()
        let autocompleteShowInvalidations = ObservationCounter()
        let autocompleteIndexInvalidations = ObservationCounter()

        withObservationTracking {
            _ = uiModel.currentNickname
            _ = uiModel.canSendMediaInCurrentContext
            _ = uiModel.canSendVoiceInCurrentContext
            _ = uiModel.activeLiveVoiceTalker
            _ = uiModel.activeDirectLiveVoiceTalker
            _ = uiModel.verifiedRenderRevision
        } onChange: {
            uiInvalidations.increment()
        }
        withObservationTracking {
            _ = autocompleteModel.autocompleteSuggestions
        } onChange: {
            autocompleteSuggestionsInvalidations.increment()
        }
        withObservationTracking {
            _ = autocompleteModel.showAutocomplete
        } onChange: {
            autocompleteShowInvalidations.increment()
        }
        withObservationTracking {
            _ = autocompleteModel.selectedAutocompleteIndex
        } onChange: {
            autocompleteIndexInvalidations.increment()
        }

        // Re-sent equal values (what every typing pause used to produce) ...
        viewModel.showAutocomplete = viewModel.showAutocomplete
        viewModel.autocompleteSuggestions = viewModel.autocompleteSuggestions
        viewModel.selectedAutocompleteIndex = 1
        viewModel.activePublicVoiceTalker = viewModel.activePublicVoiceTalker
        // ... are dropped, and real autocomplete updates only invalidate
        // ComposerAutocompleteModel — never ConversationUIModel.
        viewModel.autocompleteSuggestions = ["alice", "bob"]
        viewModel.showAutocomplete = true
        viewModel.selectedAutocompleteIndex = 2
        await waitUntil { autocompleteModel.selectedAutocompleteIndex == 2 }

        #expect(autocompleteModel.selectedAutocompleteIndex == 2)
        #expect(autocompleteSuggestionsInvalidations.value == 1)
        #expect(autocompleteShowInvalidations.value == 1)
        #expect(autocompleteIndexInvalidations.value == 1)
        #expect(uiInvalidations.value == 0)

        // Per-property @Observable isolation on ConversationUIModel: live voice
        // floor changes must not invalidate message rows reading nickname or
        // verifiedRenderRevision.
        let rowRenderInvalidations = ObservationCounter()
        let talkerInvalidations = ObservationCounter()
        withObservationTracking {
            _ = uiModel.currentNickname
            _ = uiModel.verifiedRenderRevision
        } onChange: {
            rowRenderInvalidations.increment()
        }
        withObservationTracking {
            _ = uiModel.activeLiveVoiceTalker
        } onChange: {
            talkerInvalidations.increment()
        }
        viewModel.activePublicVoiceTalker = "alice"
        await waitUntil { uiModel.activeLiveVoiceTalker == "alice" }
        #expect(talkerInvalidations.value == 1)
        #expect(rowRenderInvalidations.value == 0)
    }

    @Test("Formatted message rows invalidate when my nickname changes")
    @MainActor
    func formattedRowsInvalidateWhenMyNicknameChanges() async {
        let viewModel = makeArchitectureViewModel()
        let locationChannelsModel = LocationChannelsModel(manager: makeArchitectureLocationManager())
        let privateConversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel
        )
        let uiModel = ConversationUIModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel,
            conversations: viewModel.conversations
        )
        let message = makeArchitectureMessage(id: "mention-1", content: "hi @bob")

        // The formatter highlights mentions of my own nickname.
        let invalidations = ObservationCounter()
        withObservationTracking {
            _ = uiModel.formatMessage(message, colorScheme: .light)
        } onChange: {
            invalidations.increment()
        }

        viewModel.nickname = "bob"
        await waitUntil { uiModel.currentNickname == "bob" }

        #expect(uiModel.currentNickname == "bob")
        #expect(invalidations.value == 1)
    }

    @Test("LocationChannelsModel.isBookmarked invalidates when the bookmark is toggled")
    @MainActor
    func isBookmarkedInvalidatesOnToggle() async {
        let model = LocationChannelsModel(manager: makeArchitectureLocationManager())
        let invalidations = ObservationCounter()
        withObservationTracking {
            _ = model.isBookmarked("u4pruy")
        } onChange: {
            invalidations.increment()
        }

        model.toggleBookmark("u4pruy")
        await waitUntil { model.bookmarks.contains("u4pruy") }

        #expect(model.isBookmarked("u4pruy"))
        #expect(invalidations.value == 1)
    }

    @Test("LocationChannelsModel teleports to and opens 1-character geohashes without staying on prior channel")
    @MainActor
    func locationChannelsModelSupportsSingleCharacterGeohashes() async {
        let manager = makeArchitectureLocationManager()
        let model = LocationChannelsModel(manager: manager)

        let priorChannel = model.teleport(to: "dr")
        #expect(priorChannel == GeohashChannel(level: .region, geohash: "dr"))
        let selectedPrior = await TestHelpers.waitUntil(
            { model.selectedChannel == .location(GeohashChannel(level: .region, geohash: "dr")) },
            timeout: TestConstants.longTimeout
        )
        #expect(selectedPrior)

        // Picking a precision-1 cell on the globe (e.g. #u) must switch selectedChannel away from #dr.
        let singleCharChannel = model.teleport(to: " U ")
        let expectedSingle = GeohashChannel(level: .region, geohash: "u")
        #expect(singleCharChannel == expectedSingle)
        let selectedSingle = await TestHelpers.waitUntil(
            { model.selectedChannel == .location(expectedSingle) && model.teleported },
            timeout: TestConstants.longTimeout
        )
        #expect(selectedSingle)

        // Opening another 1-character geohash via link/channel helper also updates selectedChannel.
        let openedChannel = model.openLocationChannel(for: "s")
        let expectedOpened = GeohashChannel(level: .region, geohash: "s")
        #expect(openedChannel == expectedOpened)
        let selectedOpened = await TestHelpers.waitUntil(
            { model.selectedChannel == .location(expectedOpened) },
            timeout: TestConstants.longTimeout
        )
        #expect(selectedOpened)

        // Invalid inputs (empty, excluded base32 char 'a', >12 chars) return nil and leave selection intact.
        #expect(model.teleport(to: "") == nil)
        #expect(model.teleport(to: "a") == nil)
        #expect(model.teleport(to: "u4pruydqqvj99") == nil)
        #expect(model.openLocationChannel(for: "a") == nil)
        #expect(model.selectedChannel == .location(expectedOpened))
    }

    @Test("PrivateConversationModel skips redundant publishes when selection and header are unchanged")
    @MainActor
    func privateConversationModelSkipsUnchangedRefreshes() async {
        let viewModel = makeArchitectureViewModel()
        let locationChannelsModel = LocationChannelsModel(manager: makeArchitectureLocationManager())
        let privateConversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel
        )

        // Drain initial main-queue Combine deliveries before counting.
        try? await Task.sleep(nanoseconds: 50_000_000)

        let publishCount = ObservationCounter()
        withObservationTracking {
            _ = privateConversationModel.selectedPeerID
            _ = privateConversationModel.selectedHeaderState
        } onChange: {
            publishCount.increment()
        }

        let peerID = PeerID(str: "0011223344556677")
        viewModel.allPeers = [
            BitchatPeer(
                peerID: peerID,
                noisePublicKey: Data(repeating: 0x11, count: 32),
                nickname: "alice",
                isConnected: true,
                isReachable: true
            )
        ]
        viewModel.peerIdentityStore.setEncryptionStatus(.noiseSecured, for: peerID)
        NotificationCenter.default.post(name: .peerStatusUpdated, object: nil)
        try? await Task.sleep(nanoseconds: 50_000_000)

        // No DM is open, so unrelated peer/status refreshes must not invalidate.
        #expect(publishCount.value == 0)
    }

    @Test("PeerIdentityStore skips redundant observation notifications for unchanged encryption and verification state")
    @MainActor
    func peerIdentityStoreSkipsNoOpPublishes() {
        let store = PeerIdentityStore()
        let peerID = PeerID(str: "0011223344556677")

        store.setEncryptionStatus(.noiseSecured, for: peerID)
        store.setVerified("fp-1", verified: true)

        let invalidations = ObservationCounter()
        withObservationTracking {
            _ = store.encryptionStatuses
            _ = store.verifiedFingerprints
            _ = store.verifiedFingerprintsRevision
        } onChange: {
            invalidations.increment()
        }

        store.setEncryptionStatus(.noiseSecured, for: peerID)
        store.setVerified("fp-1", verified: true)
        store.setVerifiedFingerprints(["fp-1"])

        #expect(invalidations.value == 0)

        store.setEncryptionStatus(.noiseVerified, for: peerID)
        #expect(invalidations.value == 1)
    }

    @Test("ComposerDraftModel manages mentions, sends, and panic reset")
    @MainActor
    func composerDraftModelBehavior() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            ComposerDraftStore.replaceAllForTesting([:])
            defer { ComposerDraftStore.replaceAllForTesting([:]) }

            let draftModel = ComposerDraftModel()
            draftModel.insertMention("alice")
            #expect(draftModel.messageText == "@alice ")

            draftModel.insertMention("bob")
            #expect(draftModel.messageText == "@alice @bob ")

            draftModel.replaceText("hello")
            draftModel.insertMention("carol")
            #expect(draftModel.messageText == "hello @carol ")

            let sent = draftModel.takeMessageToSend()
            #expect(sent == "hello @carol")
            #expect(draftModel.messageText.isEmpty)

            draftModel.replaceText("secret")
            draftModel.resetForPanic()
            #expect(draftModel.messageText.isEmpty)
            #expect(draftModel.activeDraftKey == .mesh)
        }
    }

    @Test("AppChromeModel runs all per-window panic preparations and survives sibling window close")
    @MainActor
    func panicWipeRunsAllWindowPreparationsAndSurvivesSiblingClose() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let viewModel = makeArchitectureViewModel()
            let privateInboxModel = PrivateInboxModel(conversations: ConversationStore())
            let chromeModel = AppChromeModel(chatViewModel: viewModel, privateInboxModel: privateInboxModel)

            let draftA = ComposerDraftModel()
            let draftB = ComposerDraftModel()
            draftA.replaceText("window A sensitive draft")
            draftB.replaceText("window B sensitive draft")

            chromeModel.setPanicPreparation({ [weak draft = draftA] in
                draft?.resetForPanic()
            }, id: draftA.id)
            chromeModel.setPanicPreparation({ [weak draft = draftB] in
                draft?.resetForPanic()
            }, id: draftB.id)

            // Closing window B clears only window B's hook; window A must still wipe.
            chromeModel.setPanicPreparation(nil, id: draftB.id)
            chromeModel.panicClearAllData()

            #expect(draftA.messageText.isEmpty)
            #expect(draftA.activeDraftKey == .mesh)
            #expect(draftB.messageText == "window B sensitive draft")

            // When both windows remain open, one panic wipe clears both drafts.
            draftA.replaceText("draft A2")
            draftB.replaceText("draft B2")
            chromeModel.setPanicPreparation({ [weak draft = draftB] in
                draft?.resetForPanic()
            }, id: draftB.id)

            chromeModel.panicClearAllData()

            #expect(draftA.messageText.isEmpty)
            #expect(draftB.messageText.isEmpty)
        }
    }

    @Test("ComposerDraftModel isolates live drafts per window")
    @MainActor
    func composerDraftModelIsolatesPerWindowDrafts() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            ComposerDraftStore.replaceAllForTesting([:])
            defer { ComposerDraftStore.replaceAllForTesting([:]) }

            let draftA = ComposerDraftModel()
            let draftB = ComposerDraftModel()

            draftA.messageText = "unsaved in window A"
            draftB.loadInitialDraft(for: .mesh)

            #expect(draftA.messageText == "unsaved in window A")
            #expect(draftB.messageText.isEmpty)

            // Switching channels in both windows saves each window's draft under its
            // own scope instead of overwriting the shared `.mesh` key.
            draftB.messageText = "unsaved in window B"
            draftA.switchDraft(to: .location(geohash: "9q8yy"))
            draftB.switchDraft(to: .location(geohash: "9q8yy"))

            draftA.replaceText("window A geo")
            draftA.switchDraft(to: .mesh)
            draftB.switchDraft(to: .mesh)

            #expect(draftA.messageText == "unsaved in window A")
            #expect(draftB.messageText == "unsaved in window B")

            ComposerDraftStore.reset()
            draftA.loadInitialDraft(for: .mesh)
            #expect(draftA.messageText.isEmpty)

            // Deallocating a scoped draft model purges its window-scoped entries.
            let orphanedKey = ComposerDraftStore.Key.location(geohash: "u4pruy")
            var scopedModel: ComposerDraftModel? = ComposerDraftModel()
            let orphanedID = scopedModel!.id
            scopedModel?.replaceText("temp window draft")
            scopedModel?.switchDraft(to: orphanedKey)
            #expect(ComposerDraftStore.load(.mesh, scope: orphanedID) == "temp window draft")
            scopedModel = nil
            #expect(ComposerDraftStore.load(.mesh, scope: orphanedID).isEmpty)
        }
    }

    @Test("ComposerAutocompleteModel isolates open mention suggestions and completion to the owning window")
    @MainActor
    func composerAutocompleteModelIsolatesSuggestionsPerWindow() async {
        let viewModel = makeArchitectureViewModel()
        guard let transport = viewModel.meshService as? MockTransport else {
            Issue.record("Expected ChatViewModel meshService to be a MockTransport in architecture tests")
            return
        }
        let peerID = PeerID(str: "0011223344556689")
        transport.peerNicknames[peerID] = "alice"
        transport.updatePeerSnapshots([
            makeArchitectureSnapshot(
                peerID: peerID,
                nickname: "alice",
                connected: true,
                noisePublicKey: Data(repeating: 0x23, count: 32)
            )
        ])

        let autocompleteModel = ComposerAutocompleteModel(chatViewModel: viewModel)
        let draftA = ComposerDraftModel()
        let draftB = ComposerDraftModel()

        draftA.replaceText("👋 hi @a and bob")
        draftB.replaceText("unrelated message")

        autocompleteModel.updateAutocomplete(for: draftA.messageText, cursorPosition: "👋 hi @a".count, ownerID: draftA.id)
        await waitUntil { autocompleteModel.isShowingAutocomplete(for: draftA.id) }

        #expect(autocompleteModel.isShowingAutocomplete(for: draftA.id))
        #expect(!autocompleteModel.isShowingAutocomplete(for: draftB.id))

        // Unrelated typing or dismissal from window B must not clobber window A.
        autocompleteModel.updateAutocomplete(for: draftB.messageText, cursorPosition: draftB.messageText.count, ownerID: draftB.id)
        autocompleteModel.dismissAutocomplete(ownerID: draftB.id)
        #expect(autocompleteModel.isShowingAutocomplete(for: draftA.id))

        // Return in window B must not complete window A's range into window B's draft.
        let completedInB = autocompleteModel.completeSelectedSuggestion(in: draftB)
        #expect(!completedInB)
        #expect(draftB.messageText == "unrelated message")

        // Accepting in the owning window completes into A and clears ownership.
        let completedInA = autocompleteModel.completeSelectedSuggestion(in: draftA)
        #expect(completedInA)
        #expect(draftA.messageText == "👋 hi @alice and bob")
        let insertionPoint = draftA.messageText.index(draftA.messageText.startIndex, offsetBy: "👋 hi @alice".count)
        #expect(draftA.textSelection == .init(insertionPoint: insertionPoint))
        #expect(autocompleteModel.activeOwnerID == nil)
    }

    @Test("AppChromeModel re-presents Bluetooth alert across consecutive alertable states after local dismissal")
    @MainActor
    func bluetoothAlertRePresentsAfterLocalDismissal() async {
        let viewModel = makeArchitectureViewModel()
        let privateInboxModel = PrivateInboxModel(conversations: ConversationStore())
        let chromeModel = AppChromeModel(chatViewModel: viewModel, privateInboxModel: privateInboxModel)

        viewModel.updateBluetoothState(.poweredOff)
        await waitUntil { chromeModel.showBluetoothAlert }
        #expect(chromeModel.showBluetoothAlert)

        chromeModel.dismissBluetoothAlert()
        #expect(!chromeModel.showBluetoothAlert)
        #expect(!viewModel.showBluetoothAlert)

        viewModel.updateBluetoothState(.unauthorized)
        await waitUntil { chromeModel.showBluetoothAlert }
        #expect(chromeModel.showBluetoothAlert)

        // Even if the chrome property was cleared locally without touching
        // ChatViewModel, consecutive alertable transitions must re-present.
        chromeModel.showBluetoothAlert = false
        viewModel.updateBluetoothState(.unsupported)
        await waitUntil { chromeModel.showBluetoothAlert }
        #expect(chromeModel.showBluetoothAlert)
    }

    @Test("ComposerDraftModel cancels pending autocomplete debounce across draft lifecycle transitions")
    @MainActor
    func composerDraftModelCancelsPendingAutocompleteDebounceOnLifecycleTransitions() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            ComposerDraftStore.replaceAllForTesting([:])
            defer { ComposerDraftStore.replaceAllForTesting([:]) }

            let viewModel = makeArchitectureViewModel()
            guard let transport = viewModel.meshService as? MockTransport else {
                Issue.record("Expected ChatViewModel meshService to be a MockTransport in architecture tests")
                return
            }
            let peerID = PeerID(str: "0011223344556688")
            transport.peerNicknames[peerID] = "alice"
            transport.updatePeerSnapshots([
                makeArchitectureSnapshot(
                    peerID: peerID,
                    nickname: "alice",
                    connected: true,
                    noisePublicKey: Data(repeating: 0x22, count: 32)
                )
            ])
            let autocompleteModel = ComposerAutocompleteModel(chatViewModel: viewModel)
            let draftModel = ComposerDraftModel(autocompleteDebounceDuration: .milliseconds(30))

            // Baseline sanity check: without cancellation, the 30ms debounce fires.
            draftModel.replaceText("@a")
            draftModel.scheduleAutocompleteUpdate(for: "@a", in: autocompleteModel)
            await waitUntil { autocompleteModel.showAutocomplete }
            #expect(autocompleteModel.autocompleteSuggestions == ["@alice"])
            autocompleteModel.dismissAutocomplete()
            await waitUntil { !autocompleteModel.showAutocomplete }

            @MainActor
            func assertDebounceCancelled(after transition: () -> Void) async {
                draftModel.scheduleAutocompleteUpdate(for: "@a", in: autocompleteModel)
                transition()
                try? await Task.sleep(nanoseconds: 80_000_000)
                #expect(!autocompleteModel.showAutocomplete)
            }

            draftModel.replaceText("@a")
            await assertDebounceCancelled {
                _ = draftModel.takeMessageToSend()
            }

            draftModel.replaceText("@a")
            await assertDebounceCancelled {
                draftModel.switchDraft(to: .location(geohash: "9q8yy"))
            }

            draftModel.replaceText("@a")
            await assertDebounceCancelled {
                draftModel.loadInitialDraft(for: .mesh)
            }

            draftModel.replaceText("@a")
            await assertDebounceCancelled {
                draftModel.replaceText("replaced")
            }
        }
    }

    @Test("AppRuntime stores a single identity-equatable AppEnvironmentModels instance")
    @MainActor
    func appRuntimeEnvironmentModelsIsStoredAndIdentityEquatable() {
        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            sharedContentStore: nil
        )
        let first = runtime.environmentModels
        let second = runtime.environmentModels
        #expect(first == second)
    }

    @Test("AppRuntime shows an opened friend invite link in Add Friend instead of accepting it")
    @MainActor
    func appRuntimeOpenedFriendInviteWaitsForAddTap() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                sharedContentStore: nil
            )
            let noiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let invite = try #require(FriendInvite.makeSigned(
                nickname: "alice",
                noisePublicKey: noiseKey,
                signingPublicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                nostrIdentity: try NostrIdentity.generate()
            ))
            defer { FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: noiseKey) }
            let deepLink = try #require(invite.deepLinkURL)

            for url in [deepLink, try #require(invite.universalURL)] {
                let receivingScene = UUID()
                runtime.handleOpenURL(url, inviteSceneID: receivingScene)
                #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey) == nil)
                #expect(runtime.chatViewModel.selectedPrivateChatPeer == nil)
                #expect(runtime.appChromeModel.beginPendingFriendInviteConfirmation(sceneID: UUID(), isKeyWindow: true) == nil)
                let confirmation = try #require(runtime.appChromeModel.beginPendingFriendInviteConfirmation(sceneID: receivingScene, isKeyWindow: false))
                #expect(confirmation.link == url.absoluteString)
                runtime.appChromeModel.endFriendInviteConfirmation(confirmation.id)
            }

            // The Add button in the sheet is the step that accepts.
            #expect(runtime.appChromeModel.acceptFriendInvite(from: deepLink.absoluteString) == .success(invite.stablePeerID))
            #expect(FavoritesPersistenceService.shared.isMutualFavorite(noiseKey))
        }
    }

    @Test("VerificationModel bridges selected conversation and fingerprint actions")
    @MainActor
    func verificationModelBridgesSelectedConversationAndFingerprintActions() async {
        let viewModel = makeArchitectureViewModel()
        guard let transport = viewModel.meshService as? MockTransport else {
            Issue.record("Expected ChatViewModel meshService to be a MockTransport in architecture tests")
            return
        }

        let peerID = PeerID(str: "0011223344556677")
        let fingerprint = "verified-fingerprint"
        let locationChannelsModel = LocationChannelsModel(manager: makeArchitectureLocationManager())
        let privateConversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel
        )
        let verificationModel = VerificationModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel
        )

        transport.peerFingerprints[peerID] = fingerprint
        transport.peerNicknames[peerID] = "alice"
        viewModel.allPeers = [
            BitchatPeer(
                peerID: peerID,
                noisePublicKey: Data((0..<32).map(UInt8.init)),
                nickname: "alice",
                isConnected: true,
                isReachable: true
            )
        ]

        privateConversationModel.openConversation(for: peerID)
        await waitUntil {
            verificationModel.selectedPeerID == peerID
        }

        let presentation = verificationModel.fingerprintPresentation(for: peerID)
        #expect(verificationModel.selectedPeerID == peerID)
        #expect(presentation.peerNickname == "alice")
        #expect(presentation.theirFingerprint == fingerprint)
        #expect(!presentation.myFingerprint.isEmpty)
        #expect(!verificationModel.isVerified(peerID: peerID))

        verificationModel.verifyFingerprint(for: peerID)
        await waitUntil {
            verificationModel.isVerified(peerID: peerID)
        }
        #expect(verificationModel.isVerified(peerID: peerID))

        verificationModel.unverifyFingerprint(for: peerID)
        await waitUntil {
            !verificationModel.isVerified(peerID: peerID)
        }
        #expect(!verificationModel.isVerified(peerID: peerID))
    }

    @Test("VerificationModel refreshes when peer trust changes (vouch accepted)")
    @MainActor
    func verificationModelRefreshesOnPeerTrustChange() async {
        let viewModel = makeArchitectureViewModel()
        var privateConversationModel: PrivateConversationModel? = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: LocationChannelsModel(manager: makeArchitectureLocationManager())
        )
        let verificationModel = VerificationModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel!
        )

        // PrivateConversationModel happens to observe the same notification
        // and re-assign its published selection, which would ripple into
        // VerificationModel; release it so this test pins VerificationModel's
        // own subscription rather than that incidental chain.
        privateConversationModel = nil

        // The bound @Published sources replay their current values on
        // subscription; let those initial main-queue emissions settle so the
        // sink below observes only the trust-change signal.
        try? await Task.sleep(nanoseconds: 100_000_000)

        // ChatVouchCoordinator.notifyPeerTrustChanged() signals accepted
        // vouches via "peerStatusUpdated"; an open fingerprint sheet must
        // re-render its vouched badge from that signal alone.
        let refreshes = ObservationCounter()
        withObservationTracking {
            _ = verificationModel.fingerprintPresentation(for: PeerID(str: "0011223344556677"))
        } onChange: {
            refreshes.increment()
        }

        NotificationCenter.default.post(name: .peerStatusUpdated, object: nil)
        await waitUntil { refreshes.value > 0 }
        #expect(refreshes.value == 1)
    }

    @Test("PeerListModel publishes mesh and geohash directory state")
    @MainActor
    func peerListModelPublishesDirectoryState() async {
        let viewModel = makeArchitectureViewModel()
        guard let transport = viewModel.meshService as? MockTransport else {
            Issue.record("Expected ChatViewModel meshService to be a MockTransport in architecture tests")
            return
        }

        let myPeerID = PeerID(str: "me-peer")
        let otherPeerID = PeerID(str: "0011223344556677")
        let geohash = "9q8yy"
        let remoteGeoID = String(repeating: "b", count: 64)
        let locationManager = makeArchitectureLocationManager()
        let locationChannelsModel = LocationChannelsModel(manager: locationManager)
        let otherNoiseKey = Data((0..<32).map(UInt8.init))
        let verifiedFingerprint = otherNoiseKey.sha256Fingerprint()

        transport.myPeerID = myPeerID
        transport.peerFingerprints[otherPeerID] = verifiedFingerprint
        transport.peerNicknames[otherPeerID] = "alice"
        transport.reachablePeers.insert(otherPeerID)
        viewModel.nickname = "builder"
        viewModel.verifiedFingerprints.insert(verifiedFingerprint)
        viewModel.markPrivateChatUnread(otherPeerID)
        transport.updatePeerSnapshots([
            makeArchitectureSnapshot(
                peerID: myPeerID,
                nickname: "builder",
                connected: true,
                noisePublicKey: Data(repeating: 0, count: 32)
            ),
            makeArchitectureSnapshot(
                peerID: otherPeerID,
                nickname: "alice",
                connected: false,
                noisePublicKey: otherNoiseKey
            )
        ])

        locationManager.select(.location(GeohashChannel(level: .city, geohash: geohash)))
        await waitUntil {
            if case .location(let channel) = locationManager.selectedChannel {
                return channel.geohash == geohash && !viewModel.allPeers.isEmpty
            }
            return false
        }

        viewModel.participantTracker.setActiveGeohash(geohash)
        viewModel.teleportedGeo = Set([remoteGeoID])
        viewModel.participantTracker.recordParticipant(pubkeyHex: remoteGeoID, geohash: geohash)
        if let myGeoID = try? viewModel.idBridge.deriveIdentity(forGeohash: geohash).publicKeyHex.lowercased() {
            viewModel.participantTracker.recordParticipant(pubkeyHex: myGeoID, geohash: geohash)
        }

        let peerListModel = PeerListModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel
        )

        await waitUntil {
            peerListModel.reachableMeshPeerCount == 1 &&
            peerListModel.connectedMeshPeerCount == 0 &&
            peerListModel.meshRows.contains(where: { $0.peerID == otherPeerID && $0.hasUnread }) &&
            peerListModel.geohashPeople.contains(where: { $0.id == remoteGeoID && $0.isTeleported })
        }

        let meshRow = peerListModel.meshRows.first(where: { $0.peerID == otherPeerID })
        #expect(peerListModel.reachableMeshPeerCount == 1)
        #expect(peerListModel.connectedMeshPeerCount == 0)
        #expect(meshRow?.displayName == "alice")
        #expect(meshRow?.showsVerifiedBadgeWhenOffline == true)
        #expect(meshRow?.hasUnread == true)
        #expect(peerListModel.visibleGeohashPeerCount >= 1)
        #expect(peerListModel.participantCount(for: geohash) >= 1)
        #expect(peerListModel.geohashPeople.contains(where: { $0.id == remoteGeoID && $0.isTeleported }))

        viewModel.participantTracker.clear()
        viewModel.teleportedGeo = []
        locationManager.markTeleported(for: geohash, false)
        locationManager.select(ChannelID.mesh)
        await waitUntil {
            if case ChannelID.mesh = locationManager.selectedChannel {
                return true
            }
            return false
        }
    }

    @Test("ConversationStore.appendBatch commits crowded-room bursts in one publish and preserves invariants")
    @MainActor
    func conversationStoreAppendBatchEmitsOnceAndPreservesInvariants() {
        let store = ConversationStore()
        store.setActiveChannel(.mesh)
        let publicChat = PublicChatModel(conversations: store)

        let emissions = ObservationCounter()
        withObservationTracking {
            _ = publicChat.messages
        } onChange: {
            emissions.increment()
        }

        let cap = TransportConfig.meshTimelineCap
        let total = cap + 25
        let batch: [BitchatMessage] = (0..<total).map { idx in
            // Mix out-of-order timestamps and a duplicate ID to exercise every branch.
            let ts = idx % 10 == 9 ? Double(idx) - 3.5 : Double(idx)
            return makeArchitectureMessage(id: "burst-\(idx)", timestamp: ts)
        }
        let duplicate = makeArchitectureMessage(id: "burst-10", timestamp: 9999)

        let inserted = store.appendBatch(batch + [duplicate], to: .mesh)

        #expect(emissions.value == 1)
        #expect(inserted.count == total)
        #expect(publicChat.messages.count == cap)
        #expect(store.auditInvariants().isEmpty)
        // Verify non-decreasing timestamp ordering.
        for idx in 1..<publicChat.messages.count {
            #expect(publicChat.messages[idx - 1].timestamp <= publicChat.messages[idx].timestamp)
        }
    }

    @Test("Message contentScan and hasNonWhitespaceContent fast paths match full parsing")
    @MainActor
    func contentScanAndWhitespaceFastPathsPreserveSemantics() {
        #expect(!"".hasNonWhitespaceContent)
        #expect(!"   \t\n  ".hasNonWhitespaceContent)
        #expect("hi".hasNonWhitespaceContent)
        #expect("  hi  ".hasNonWhitespaceContent)

        let plain = BitchatMessage(
            id: "scan-plain",
            sender: "alice",
            content: "hello crowded room",
            timestamp: Date(),
            isRelay: false
        )
        #expect(plain.contentScan == BitchatMessage.ContentScan(cashuLinks: [], lightningLinks: [], isLongForDisplay: false))

        let cashuToken = "cashuA" + String(repeating: "a", count: 48)
        let payment = BitchatMessage(
            id: "scan-pay",
            sender: "alice",
            content: "pay \(cashuToken) or lightning:lnbc1test",
            timestamp: Date(),
            isRelay: false
        )
        #expect(payment.contentScan.cashuLinks == [cashuToken])
        #expect(payment.contentScan.lightningLinks == ["lightning:lnbc1test"])
        #expect(!payment.contentScan.isLongForDisplay)
    }

    @Test("AppRuntime foreground reconnect covers both Everyday direct mode and Tor mode")
    func foregroundNostrReconnectActionCoversEverydayAndTorModes() {
        // Everyday Mode (Tor off): returning from background MUST reconnect directly.
        #expect(
            AppRuntime.resolveForegroundNostrReconnectAction(
                didEnterBackground: true,
                activationAllowed: true,
                userTorEnabled: false,
                torAutoStartAllowed: false
            ) == .reconnectDirect
        )
        // Tor Mode (Tor on): returning from background awaits Tor readiness.
        #expect(
            AppRuntime.resolveForegroundNostrReconnectAction(
                didEnterBackground: true,
                activationAllowed: true,
                userTorEnabled: true,
                torAutoStartAllowed: true
            ) == .awaitTorAndReconnect
        )
        // Offline / activation disallowed: never reconnect on foreground.
        #expect(
            AppRuntime.resolveForegroundNostrReconnectAction(
                didEnterBackground: true,
                activationAllowed: false,
                userTorEnabled: false,
                torAutoStartAllowed: false
            ) == .none
        )
        // Fresh foreground (never backgrounded): no redundant reset.
        #expect(
            AppRuntime.resolveForegroundNostrReconnectAction(
                didEnterBackground: false,
                activationAllowed: true,
                userTorEnabled: false,
                torAutoStartAllowed: false
            ) == .none
        )
    }

    @Test("AppRuntime wires startup and observers through injected AppRuntimeDependencies")
    @MainActor
    func appRuntimeUsesInjectedDependenciesWithoutTouchingSingletons() {
        let locationManager = makeArchitectureLocationManager()
        let activationSubject = PassthroughSubject<Bool, Never>()
        let nostrConnectedSubject = PassthroughSubject<Bool, Never>()
        var prefetchCount = 0
        var attachCount = 0
        var configureVerificationCount = 0
        var startNetworkCount = 0
        var startPresenceCount = 0
        var mediaMaintenanceCount = 0

        let deps = AppRuntimeDependencies(
            locationManager: { locationManager },
            boardArrivals: { Empty().eraseToAnyPublisher() },
            boardWipes: { Empty().eraseToAnyPublisher() },
            prefetchGeoRelays: { prefetchCount += 1 },
            attachNotificationDelegate: { _ in attachCount += 1 },
            configureVerification: { _ in configureVerificationCount += 1 },
            buildMyQRString: { _, _ in nil },
            startNetworkActivation: { startNetworkCount += 1 },
            startGeohashPresence: { startPresenceCount += 1 },
            activationAllowedPublisher: { activationSubject.eraseToAnyPublisher() },
            nostrIsConnectedPublisher: { nostrConnectedSubject.eraseToAnyPublisher() },
            torEnforced: { false },
            torIsAutoStartAllowed: { false },
            performMediaMaintenance: { mediaMaintenanceCount += 1 },
            // The simulator may background the test host. This fixture models
            // a foreground launch, which prefetches relays immediately.
            isApplicationBackgrounded: { false }
        )

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )

        #expect(prefetchCount == 1)
        #expect(attachCount == 1)
        #expect(startNetworkCount == 0)

        runtime.start()
        // Second call is idempotent: services start once.
        runtime.start()

        #expect(attachCount == 2)
        #expect(configureVerificationCount == 1)
        #expect(startNetworkCount == 1)
        #expect(startPresenceCount == 1)
        #expect(mediaMaintenanceCount == 1)
    }

    @Test("PeerListModel invalidates groupInviteCandidates observation when peer state changes")
    @MainActor
    func peerListModelGroupInviteCandidatesInvalidatesObservation() async {
        let viewModel = makeArchitectureViewModel()
        let peerListModel = PeerListModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations
        )

        let invalidations = ObservationCounter()
        withObservationTracking {
            _ = peerListModel.groupInviteCandidates()
        } onChange: {
            invalidations.increment()
        }

        NotificationCenter.default.post(name: .peerStatusUpdated, object: nil)
        await waitUntil { invalidations.value > 0 }

        #expect(invalidations.value == 1)
    }

    @Test("PrivateConversationModel invalidates group detail and shared group observation on groupStore updates")
    @MainActor
    func privateConversationModelGroupDetailHelpersInvalidateObservation() async {
        let viewModel = makeArchitectureViewModel()
        let model = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations
        )

        let peerID = PeerID(str: "peer-group-member")
        let groupPeerID = PeerID(str: "group-0123456789abcdef")

        let groupInvalidations = ObservationCounter()
        withObservationTracking {
            _ = model.group(for: groupPeerID)
        } onChange: {
            groupInvalidations.increment()
        }

        let sharedInvalidations = ObservationCounter()
        withObservationTracking {
            _ = model.sharedGroups(for: peerID)
        } onChange: {
            sharedInvalidations.increment()
        }

        let creator = GroupMember(
            fingerprint: String(repeating: "a", count: 64),
            signingKey: Data(repeating: 0x01, count: 32),
            nickname: "alice",
            nostrPubkeyHex: nil
        )
        let created = viewModel.groupStore.createGroup(named: "test-group", creator: creator)
        #expect(created != nil)

        await waitUntil { groupInvalidations.value > 0 && sharedInvalidations.value > 0 }

        #expect(groupInvalidations.value == 1)
        #expect(sharedInvalidations.value == 1)
    }

    #if os(iOS)
    @Test("AppRuntime cancels stale foreground Tor reconnect task across background/lock cycles")
    @MainActor
    func appRuntimeCancelsStaleForegroundTorReconnectTask() async {
        let locationManager = makeArchitectureLocationManager()
        var rebuildCount = 0
        var resetCount = 0
        var pendingContinuations: [CheckedContinuation<Bool, Never>] = []

        let deps = AppRuntimeDependencies(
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
            torIsAutoStartAllowed: { true },
            performMediaMaintenance: {},
            activationAllowed: { true },
            userTorEnabled: { true },
            disconnectNostrRelays: {},
            resetAllNostrConnections: { resetCount += 1 },
            rebuildTorURLSession: { rebuildCount += 1 },
            torIsReady: { false },
            setTorAppForeground: { _ in },
            torGoDormantOnBackground: {},
            torEnsureRunningOnForeground: {},
            torAwaitReady: { _ in
                await withCheckedContinuation { continuation in
                    pendingContinuations.append(continuation)
                }
            },
            endLocationLiveRefresh: {},
            isApplicationBackgrounded: { false }
        )

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )
        #expect(runtime.chatViewModel.networkActivationAllowed)

        // Simulate background -> brief unlock -> lock again -> unlock again
        // before Tor finishes bootstrapping. Stale sessions must be rebuilt on
        // foreground entry *before* Tor becomes ready so post-ready requests are
        // never cancelled by a late invalidateAndCancel().
        runtime.handleScenePhaseChange(.background)
        runtime.handleScenePhaseChange(.active)
        await waitUntil { pendingContinuations.count == 1 }
        #expect(rebuildCount == 1)

        runtime.handleScenePhaseChange(.background)
        runtime.handleScenePhaseChange(.active)
        await waitUntil { pendingContinuations.count == 2 }
        #expect(rebuildCount == 2)

        // Even if both Tor readiness waiters resolve `true`, the first task was
        // cancelled on backgrounding so only the active foreground task reconnects,
        // and neither task rebuilds TorURLSession after Tor becomes ready.
        let continuations = pendingContinuations
        pendingContinuations.removeAll()
        for continuation in continuations {
            continuation.resume(returning: true)
        }

        await waitUntil { resetCount == 1 }
        try? await Task.sleep(nanoseconds: 50_000_000)

        #expect(rebuildCount == 2)
        #expect(resetCount == 1)
    }

    @Test("AppRuntime restores Tor foreground flag on active even when network activation is blocked")
    @MainActor
    func appRuntimeRestoresTorForegroundEvenWhenNetworkActivationDisabled() {
        let locationManager = makeArchitectureLocationManager()
        var foregroundEvents: [Bool] = []

        let deps = AppRuntimeDependencies(
            locationManager: { locationManager },
            boardArrivals: { Empty().eraseToAnyPublisher() },
            boardWipes: { Empty().eraseToAnyPublisher() },
            prefetchGeoRelays: {},
            attachNotificationDelegate: { _ in },
            configureVerification: { _ in },
            buildMyQRString: { _, _ in nil },
            startNetworkActivation: {},
            startGeohashPresence: {},
            activationAllowedPublisher: { Just(false).eraseToAnyPublisher() },
            nostrIsConnectedPublisher: { Empty().eraseToAnyPublisher() },
            torEnforced: { true },
            torIsAutoStartAllowed: { false },
            performMediaMaintenance: {},
            activationAllowed: { false },
            userTorEnabled: { true },
            disconnectNostrRelays: {},
            resetAllNostrConnections: {},
            rebuildTorURLSession: {},
            torIsReady: { false },
            setTorAppForeground: { foregroundEvents.append($0) },
            torGoDormantOnBackground: {},
            torEnsureRunningOnForeground: {},
            torAwaitReady: { _ in false },
            endLocationLiveRefresh: {},
            isApplicationBackgrounded: { false }
        )

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )
        runtime.chatViewModel.setPanicRecoveryBlocked(true)
        #expect(!runtime.chatViewModel.networkActivationAllowed)

        runtime.handleScenePhaseChange(.background)
        runtime.handleScenePhaseChange(.active)

        #expect(foregroundEvents == [false, true])
    }

    @Test("AppRuntime active transition wakes dormant Tor even when didEnterBackground was never set")
    @MainActor
    func appRuntimeActiveWakesDormantTorWithoutBackgroundFlag() async {
        let locationManager = makeArchitectureLocationManager()
        var rebuildCount = 0
        var ensureForegroundCount = 0
        var resetCount = 0
        var pendingContinuations: [CheckedContinuation<Bool, Never>] = []

        let deps = AppRuntimeDependencies(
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
            torIsAutoStartAllowed: { true },
            performMediaMaintenance: {},
            activationAllowed: { true },
            userTorEnabled: { true },
            disconnectNostrRelays: {},
            resetAllNostrConnections: { resetCount += 1 },
            rebuildTorURLSession: { rebuildCount += 1 },
            torIsReady: { false },
            torIsReadyOrStarting: { false },
            setTorAppForeground: { _ in },
            torGoDormantOnBackground: {},
            torEnsureRunningOnForeground: { ensureForegroundCount += 1 },
            torAwaitReady: { _ in
                await withCheckedContinuation { continuation in
                    pendingContinuations.append(continuation)
                }
            },
            endLocationLiveRefresh: {},
            isApplicationBackgrounded: { false }
        )

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )

        // Transition directly `.inactive -> .active` (e.g. cold wakeup or Control Center
        // dismissal without a `.background` scene phase) while Tor is dormant/stopped.
        runtime.handleScenePhaseChange(.inactive)
        runtime.handleScenePhaseChange(.active)

        await waitUntil { pendingContinuations.count == 1 }
        #expect(rebuildCount == 1)
        #expect(ensureForegroundCount == 1)

        // If Tor times out (`false`), `foregroundTorReconnectTask` must clear so a later
        // `.active` transition can retry dormant Tor recovery instead of staying wedged.
        pendingContinuations.removeFirst().resume(returning: false)
        await waitUntil {
            if pendingContinuations.isEmpty {
                runtime.handleScenePhaseChange(.inactive)
                runtime.handleScenePhaseChange(.active)
            }
            return pendingContinuations.count == 1
        }
        #expect(resetCount == 0)
        #expect(rebuildCount == 2)
        #expect(ensureForegroundCount == 2)

        pendingContinuations.removeFirst().resume(returning: true)
        await waitUntil { resetCount == 1 }
        #expect(resetCount == 1)
    }

    @Test("AppRuntime active transition recovers failed DM relays when Tor is ready and no relays are connected")
    @MainActor
    func appRuntimeActiveRecoversDisconnectedRelaysWhenTorIsReady() {
        let locationManager = makeArchitectureLocationManager()
        var recoverCount = 0
        var connectCount = 0

        let deps = AppRuntimeDependencies(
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
            torIsAutoStartAllowed: { true },
            performMediaMaintenance: {},
            activationAllowed: { true },
            userTorEnabled: { true },
            disconnectNostrRelays: {},
            connectNostrRelays: { connectCount += 1 },
            recoverFailedNostrRelays: { recoverCount += 1 },
            isNostrDMRelayConnected: { false },
            resetAllNostrConnections: {},
            rebuildTorURLSession: {},
            torIsReady: { true },
            torIsReadyOrStarting: { true },
            setTorAppForeground: { _ in },
            torGoDormantOnBackground: {},
            torEnsureRunningOnForeground: {},
            torAwaitReady: { _ in true },
            endLocationLiveRefresh: {},
            isApplicationBackgrounded: { false }
        )

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )

        runtime.handleScenePhaseChange(.active)

        #expect(recoverCount == 1)
        #expect(connectCount == 1)
    }

    @Test("AppRuntime scenePhase background -> silent push wake -> active reconnects Tor and Nostr cleanly")
    @MainActor
    func appRuntimeScenePhaseBackgroundSilentWakeAndActiveReconnect() async {
        let locationManager = makeArchitectureLocationManager()
        var foregroundEvents: [Bool] = []
        var dormantCount = 0
        var ensureForegroundCount = 0
        var rebuildCount = 0
        var connectCount = 0
        var disconnectCount = 0
        var resetCount = 0
        var torReady = false
        var isForeground = true

        let deps = AppRuntimeDependencies(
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
            torIsAutoStartAllowed: { true },
            performMediaMaintenance: {},
            activationAllowed: { true },
            userTorEnabled: { true },
            disconnectNostrRelays: { disconnectCount += 1 },
            connectNostrRelays: { connectCount += 1 },
            resetAllNostrConnections: { resetCount += 1 },
            rebuildTorURLSession: { rebuildCount += 1 },
            performPushBackgroundWakeFetch: { _, work in
                let count = await work()
                guard let count else { return .failed }
                return count > 0 ? .newData : .noData
            },
            torIsReady: { torReady },
            setTorAppForeground: {
                isForeground = $0
                foregroundEvents.append($0)
            },
            torGoDormantOnBackground: {
                dormantCount += 1
                torReady = false
            },
            torEnsureRunningOnForeground: { ensureForegroundCount += 1 },
            torAwaitReady: { _ in
                guard isForeground else { return false }
                torReady = true
                return true
            },
            endLocationLiveRefresh: {},
            isApplicationBackgrounded: { false },
            isPushWakeupEnabled: { true },
            pushWakeupSyncDurationSeconds: 0,
            sleepForPushWakeup: { _ in }
        )

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )
        #expect(runtime.chatViewModel.networkActivationAllowed)

        // 1. User backgrounds app -> Tor goes dormant and relays disconnect.
        runtime.handleScenePhaseChange(.background)
        #expect(foregroundEvents == [false])
        #expect(dormantCount == 1)
        #expect(disconnectCount == 1)

        // 2. Silent push arrives while backgrounded -> Tor wakes on demand, rebuilds session,
        //    connects relays, then restores dormancy on exit.
        let outcome = await runtime.handleSilentPushWakeup(userInfo: [:])
        #expect(outcome == .noData)
        #expect(foregroundEvents == [false, true, false])
        #expect(ensureForegroundCount == 1)
        #expect(rebuildCount == 1)
        #expect(connectCount == 0)
        #expect(resetCount == 1)
        #expect(disconnectCount == 2)
        #expect(dormantCount == 2)

        // 3. User returns to foreground -> Tor wakes again, rebuilds session, and resets Nostr.
        runtime.handleScenePhaseChange(.active)
        await waitUntil { resetCount == 2 }
        #expect(resetCount == 2)
        #expect(foregroundEvents == [false, true, false, true])
        #expect(ensureForegroundCount == 2)
        #expect(rebuildCount == 2)
    }

    @Test("AppRuntime inactive wakes keep live sessions and background-to-active transition avoids double session rebuild and flushes deferred geo prefetch")
    @MainActor
    func appRuntimeInactiveAndBackgroundToActiveWakeInvariants() async {
        let locationManager = makeArchitectureLocationManager()
        let activationSubject = PassthroughSubject<Bool, Never>()
        var activationAllowed = false
        var isAppBackgrounded = true
        var torReady = false
        var prefetchCount = 0
        var rebuildCount = 0
        var connectCount = 0
        var resetCount = 0
        var disconnectCount = 0
        var dormantCount = 0
        var acceptContinuations = true
        var pendingContinuations: [CheckedContinuation<Bool, Never>] = []

        let deps = AppRuntimeDependencies(
            locationManager: { locationManager },
            boardArrivals: { Empty().eraseToAnyPublisher() },
            boardWipes: { Empty().eraseToAnyPublisher() },
            prefetchGeoRelays: { prefetchCount += 1 },
            attachNotificationDelegate: { _ in },
            configureVerification: { _ in },
            buildMyQRString: { _, _ in nil },
            startNetworkActivation: {
                activationAllowed = true
                activationSubject.send(true)
            },
            startGeohashPresence: {},
            activationAllowedPublisher: { activationSubject.eraseToAnyPublisher() },
            nostrIsConnectedPublisher: { Empty().eraseToAnyPublisher() },
            torEnforced: { true },
            torIsAutoStartAllowed: { true },
            performMediaMaintenance: {},
            activationAllowed: { activationAllowed },
            userTorEnabled: { true },
            disconnectNostrRelays: { disconnectCount += 1 },
            connectNostrRelays: { connectCount += 1 },
            resetAllNostrConnections: { resetCount += 1 },
            rebuildTorURLSession: { rebuildCount += 1 },
            performPushBackgroundWakeFetch: { _, work in
                let count = await work()
                guard let count else { return .failed }
                return count > 0 ? .newData : .noData
            },
            torIsReady: { torReady },
            setTorAppForeground: { _ in },
            torGoDormantOnBackground: { dormantCount += 1 },
            torEnsureRunningOnForeground: {},
            torAwaitReady: { _ in
                guard acceptContinuations else { return torReady }
                return await withCheckedContinuation { continuation in
                    pendingContinuations.append(continuation)
                }
            },
            endLocationLiveRefresh: {},
            isApplicationBackgrounded: { isAppBackgrounded },
            isPushWakeupEnabled: { true },
            pushWakeupSyncDurationSeconds: 0,
            sleepForPushWakeup: { _ in }
        )

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )
        #expect(prefetchCount == 0)

        // Start a cold background wake and pause it inside `torAwaitReady`.
        let wakeTask = Task { @MainActor in
            await runtime.handleSilentPushWakeup(userInfo: [:])
        }
        await waitUntil { pendingContinuations.count == 1 }
        #expect(pendingContinuations.count == 1)
        // Even though `activationAllowedPublisher` fired in background, geo prefetch stayed deferred.
        #expect(prefetchCount == 0)

        // User brings app to `.active` while the background wake is still parked in `torAwaitReady`.
        // Calling `handleDidBecomeActiveNotification()` before `handleScenePhaseChange(.active)` must
        // keep the in-flight `foregroundTorReconnectTask` alive rather than cancelling it on `case .none`.
        isAppBackgrounded = false
        runtime.handleDidBecomeActiveNotification()
        await waitUntil { pendingContinuations.count == 2 }
        runtime.handleScenePhaseChange(.active)
        #expect(pendingContinuations.count == 2)
        // Geo prefetch flushes on foreground activation.
        #expect(prefetchCount == 1)

        // Resume both continuations with `true`: only `foregroundTorReconnectTask` may rebuild & reset.
        torReady = true
        acceptContinuations = false
        let waiters = pendingContinuations
        pendingContinuations.removeAll()
        for waiter in waiters {
            waiter.resume(returning: true)
        }

        let wakeOutcome = await wakeTask.value
        #expect(wakeOutcome == .noData)
        await waitUntil { resetCount == 1 }
        #expect(rebuildCount == 1)
        #expect(connectCount == 0)
        #expect(resetCount == 1)
        #expect(disconnectCount == 0)
        #expect(dormantCount == 0)

        // App becomes `.inactive` (app switcher/FaceID) -> silent push must leave live session alone.
        runtime.handleScenePhaseChange(.inactive)
        let inactiveOutcome = await runtime.handleSilentPushWakeup(userInfo: [:])
        #expect(inactiveOutcome == .noData)
        #expect(rebuildCount == 1)
        #expect(disconnectCount == 0)
        #expect(dormantCount == 0)
    }
    #endif

    #if os(macOS)
    @Test("AppRuntime macOS wake rebuilds TorURLSession before awaiting Tor readiness")
    @MainActor
    func appRuntimeMacSystemWakeRebuildsSessionBeforeTorReady() async {
        let locationManager = makeArchitectureLocationManager()
        var disconnectCount = 0
        var rebuildCount = 0
        var dormantCount = 0
        var ensureForegroundCount = 0
        var resetCount = 0
        var pendingContinuations: [CheckedContinuation<Bool, Never>] = []

        let deps = AppRuntimeDependencies(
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
            torIsAutoStartAllowed: { true },
            performMediaMaintenance: {},
            activationAllowed: { true },
            userTorEnabled: { true },
            disconnectNostrRelays: { disconnectCount += 1 },
            resetAllNostrConnections: { resetCount += 1 },
            rebuildTorURLSession: { rebuildCount += 1 },
            torGoDormantOnBackground: { dormantCount += 1 },
            torEnsureRunningOnForeground: { ensureForegroundCount += 1 },
            torAwaitReady: { _ in
                await withCheckedContinuation { continuation in
                    pendingContinuations.append(continuation)
                }
            }
        )

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps,
            transport: MockTransport()
        )
        #expect(runtime.chatViewModel.networkActivationAllowed)

        runtime.handleMacSystemWake()
        await waitUntil { pendingContinuations.count == 1 }

        #expect(disconnectCount == 1)
        #expect(rebuildCount == 1)
        #expect(dormantCount == 1)
        #expect(ensureForegroundCount == 1)
        #expect(resetCount == 0)

        let continuation = pendingContinuations.removeFirst()
        continuation.resume(returning: true)
        await waitUntil { resetCount == 1 }

        // Must not rebuild again after Tor becomes ready (would cancel freshly-started requests).
        #expect(rebuildCount == 1)
        #expect(resetCount == 1)
    }

    @Test("AppRuntime macOS wake direct mode rebuilds TorURLSession before reconnecting relays")
    @MainActor
    func appRuntimeMacSystemWakeDirectModeRebuildsSessionAndReconnects() async {
        let locationManager = makeArchitectureLocationManager()
        var events: [String] = []
        var dormantCount = 0
        var ensureForegroundCount = 0
        var awaitReadyCount = 0

        let deps = AppRuntimeDependencies(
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
            torEnforced: { false },
            torIsAutoStartAllowed: { true },
            performMediaMaintenance: {},
            activationAllowed: { true },
            userTorEnabled: { false },
            disconnectNostrRelays: { events.append("disconnect") },
            resetAllNostrConnections: { events.append("reset") },
            rebuildTorURLSession: { events.append("rebuild") },
            torGoDormantOnBackground: { dormantCount += 1 },
            torEnsureRunningOnForeground: { ensureForegroundCount += 1 },
            torAwaitReady: { _ in
                awaitReadyCount += 1
                return true
            }
        )

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps,
            transport: MockTransport()
        )
        #expect(runtime.chatViewModel.networkActivationAllowed)

        runtime.handleMacSystemWake()

        #expect(events == ["disconnect", "rebuild", "reset"])
        #expect(dormantCount == 0)
        #expect(ensureForegroundCount == 0)
        #expect(awaitReadyCount == 0)
    }
    #endif

    @Test("AppRuntime routes notification taps, suppresses active foreground views, defers auth during onboarding, and clears threads on read")
    @MainActor
    func appRuntimeNotificationRoutingSuppressionAndClearing() async {
        let locationManager = makeArchitectureLocationManager()
        var registerCategoriesCount = 0
        var requestAuthCount = 0
        var shouldRequestAtStart = false
        var clearedThreadBatches: [Set<String>] = []

        let deps = AppRuntimeDependencies(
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
            torEnforced: { false },
            torIsAutoStartAllowed: { false },
            performMediaMaintenance: {},
            registerNotificationCategories: { registerCategoriesCount += 1 },
            requestNotificationAuthorization: { requestAuthCount += 1 },
            shouldRequestNotificationsAtStart: { shouldRequestAtStart },
            clearDeliveredNotifications: { clearedThreadBatches.append($0) }
        )

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )

        // Categories register early at init; authorization is deferred while onboarding is pending.
        #expect(registerCategoriesCount == 1)
        runtime.start()
        #expect(requestAuthCount == 0)

        // Tap a DM notification -> opens DM, dismisses walkie-talkie token, clears DM thread.
        let noiseKey = Data(repeating: 0x42, count: 32)
        let stablePeer = PeerID(hexData: noiseKey)
        let initialDismissToken = runtime.appChromeModel.dismissWalkieTalkieToken
        runtime.handleNotificationResponse(
            identifier: "private-1",
            userInfo: ["peerID": stablePeer.id]
        )
        #expect(runtime.conversations.selectedPrivatePeerID == stablePeer)
        #expect(runtime.appChromeModel.dismissWalkieTalkieToken == initialDismissToken + 1)
        #expect(clearedThreadBatches.contains { $0.contains(NotificationService.directThreadID(for: stablePeer.id)) })

        // Foreground DM suppression suppresses when actively viewing that peer.
        let dmOptsWhileViewing = await runtime.presentationOptions(
            forNotificationIdentifier: "private-2",
            userInfo: ["peerID": stablePeer.id]
        )
        #expect(dmOptsWhileViewing.isEmpty)

        // Offline 64-hex Noise-key mute key resolves to the SHA-256 fingerprint even when absent from UnifiedPeerService,
        // and toggling mute clears legacy raw-ID mute entries so existing users can always unmute.
        let fingerprint = noiseKey.sha256Fingerprint()
        #expect(runtime.chatViewModel.canonicalMuteKey(for: stablePeer) == fingerprint)
        let isolatedMuteDefaults = UserDefaults(suiteName: "bitchat.tests.mute.\(UUID().uuidString)")!
        InboxMutedChats.toggle(stablePeer.id, in: isolatedMuteDefaults)
        #expect(runtime.chatViewModel.isConversationMuted(for: stablePeer, in: isolatedMuteDefaults))
        let nowMutedAfterToggle = runtime.chatViewModel.toggleConversationMute(for: stablePeer, in: isolatedMuteDefaults)
        #expect(!nowMutedAfterToggle)
        #expect(!runtime.chatViewModel.isConversationMuted(for: stablePeer, in: isolatedMuteDefaults))
        #expect(!InboxMutedChats.isMuted(stablePeer.id, in: isolatedMuteDefaults))
        #expect(!InboxMutedChats.isMuted(fingerprint, in: isolatedMuteDefaults))
        // Toggling back on stores under the canonical fingerprint key.
        let remuted = runtime.chatViewModel.toggleConversationMute(for: stablePeer, in: isolatedMuteDefaults)
        #expect(remuted)
        #expect(InboxMutedChats.isMuted(fingerprint, in: isolatedMuteDefaults))

        // A remote push with a deep link is ignored on tap: only local notifications
        // set one, so the open DM stays open and nothing is teleported or accepted.
        runtime.handleNotificationResponse(
            identifier: "remote-geo-1",
            userInfo: ["deeplink": "bitchat://geohash/u4pru"],
            isRemote: true
        )
        #expect(runtime.conversations.selectedPrivatePeerID == stablePeer)

        // Tapping a geohash notification handles the internal deeplink in-process,
        // dismisses the open DM, teleports to the geohash, and clears its delivered alerts.
        runtime.handleNotificationResponse(
            identifier: "geo-activity-u4pru-1",
            userInfo: ["deeplink": "bitchat://geohash/u4pru"]
        )
        #expect(runtime.conversations.selectedPrivatePeerID == nil)
        await waitUntil {
            if case .location(let channel) = runtime.locationChannelsModel.selectedChannel {
                return channel.geohash == "u4pru"
            }
            return false
        }
        if case .location(let channel) = runtime.locationChannelsModel.selectedChannel {
            #expect(channel.geohash == "u4pru")
        } else {
            Issue.record("Expected geohash notification tap to select location channel u4pru")
        }
        #expect(clearedThreadBatches.contains { $0.contains(NotificationService.geohashThreadID(for: "u4pru")) })

        // Foreground geohash suppression: NOT suppressed when selectedChannel is u4pru
        // but Places Chat isn't visible (e.g. switched to Chats, Settings, or Place Feed).
        runtime.appChromeModel.visibleGeohashChat = nil
        let geoHiddenTabMentionOpts = await runtime.presentationOptions(
            forNotificationIdentifier: "mention-geo-hidden",
            userInfo: ["deeplink": "bitchat://geohash/u4pru"]
        )
        #expect(geoHiddenTabMentionOpts == [.banner, .sound])
        let geoHiddenTabActivityOpts = await runtime.presentationOptions(
            forNotificationIdentifier: "geo-activity-u4pru-hidden",
            userInfo: ["deeplink": "bitchat://geohash/u4pru"]
        )
        #expect(geoHiddenTabActivityOpts == [.banner, .sound])

        // Suppressed when Places Chat for u4pru is visibly on screen.
        runtime.appChromeModel.visibleGeohashChat = "u4pru"
        let geoChatOpts = await runtime.presentationOptions(
            forNotificationIdentifier: "geo-activity-u4pru-2",
            userInfo: ["deeplink": "bitchat://geohash/u4pru"]
        )
        #expect(geoChatOpts.isEmpty)

        let geoMentionOpts = await runtime.presentationOptions(
            forNotificationIdentifier: "mention-geo-1",
            userInfo: ["deeplink": "bitchat://geohash/u4pru"]
        )
        #expect(geoMentionOpts.isEmpty)
        runtime.appChromeModel.visibleGeohashChat = nil

        // Tapping Nearby or a mesh mention routes to the Nearby tab and clears nearby/mention threads.
        runtime.handleNotificationResponse(
            identifier: "network-available",
            userInfo: ["target": NotificationService.nearbyTargetValue]
        )
        #expect(runtime.appChromeModel.requestedRootTab == .nearby)
        await waitUntil { runtime.locationChannelsModel.selectedChannel == .mesh }
        #expect(runtime.locationChannelsModel.selectedChannel == .mesh)
        #expect(clearedThreadBatches.contains {
            $0.contains(NotificationService.nearbyThreadID) && $0.contains(NotificationService.meshMentionsThreadID)
        })

        // Foreground Nearby & Mesh Mention suppression while viewing Nearby.
        runtime.publicChatModel.setViewingNearbyMesh(true)
        let nearbyOpts = await runtime.presentationOptions(
            forNotificationIdentifier: "network-available",
            userInfo: ["target": NotificationService.nearbyTargetValue]
        )
        #expect(nearbyOpts.isEmpty)
        let meshMentionOpts = await runtime.presentationOptions(
            forNotificationIdentifier: "mention-mesh-1",
            userInfo: ["target": NotificationService.nearbyTargetValue]
        )
        #expect(meshMentionOpts.isEmpty)

        runtime.publicChatModel.setViewingNearbyMesh(false)
        let nearbyOptsAway = await runtime.presentationOptions(
            forNotificationIdentifier: "network-available",
            userInfo: ["target": NotificationService.nearbyTargetValue]
        )
        #expect(nearbyOptsAway == [.banner, .sound])

        // Tapping a verification notification opens the peer's chat.
        runtime.handleNotificationResponse(
            identifier: "verify-success-1",
            userInfo: ["peerID": stablePeer.id]
        )
        #expect(runtime.conversations.selectedPrivatePeerID == stablePeer)

        // Returning users (onboarding already done) request authorization on start().
        shouldRequestAtStart = true
        let returningRuntime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps
        )
        returningRuntime.start()
        #expect(requestAuthCount == 1)
    }

    @Test("NotificationDelegate completes didReceive and willPresent handlers on the main thread and awaits cold-launch handoff stores")
    @MainActor
    func notificationDelegateCompletesHandlersOnMainThread() async throws {
        let suiteName = "AppArchitectureTests.notifDelegate.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let locationManager = LocationChannelManager(storage: defaults)
        let senderIdentity = try NostrIdentity.generate()
        let senderNoisePeer = PeerID(hexData: Data(repeating: 0x44, count: 32))
        var consumedHandoffCount = 0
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
            torEnforced: { false },
            torIsAutoStartAllowed: { false },
            performMediaMaintenance: {},
            registerNotificationCategories: {},
            requestNotificationAuthorization: {},
            shouldRequestNotificationsAtStart: { false },
            clearDeliveredNotifications: { _ in }
        )
        var handoffWaitTimeout: TimeInterval = 0
        deps.pushHandoffStoreWaitTimeout = { handoffWaitTimeout }
        deps.drainPushAuthenticatedHandoffs = { _, _ in [] }
        deps.consumePushAuthenticatedHandoff = { id, expectedRecipient, _ in
            guard id == "cold-handoff-1" else { return nil }
            consumedHandoffCount += 1
            let nowSec = Int(Date().timeIntervalSince1970)
            return PushAuthenticatedHandoff(
                id: id,
                recipientPubkeyHex: expectedRecipient,
                senderPubkeyHex: senderIdentity.publicKeyHex,
                peerID: PeerID(nostr_: senderIdentity.publicKeyHex).id,
                rumorID: "cold-rumor-1",
                rumorTimestamp: nowSec,
                decryptedContent: "cold-launch NIP-17",
                storedAt: nowSec
            )
        }

        let keychain = MockKeychain()
        let keychainHelper = MockKeychainHelper()
        let idBridge = NostrIdentityBridge(keychain: keychainHelper)
        _ = try idBridge.getCurrentNostrIdentity()
        let runtime = AppRuntime(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: deps,
            transport: MockTransport(),
            userDefaults: defaults
        )
        runtime.start()
        let delegate = NotificationDelegate(waveFlushDelay: .milliseconds(1))
        delegate.runtime = runtime

        #expect(delegate.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))))
        #expect(delegate.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))))
        #expect(NotificationDelegate.shared.waveFlushDelay == .milliseconds(350))

        let dmPeer = PeerID(hexData: Data(repeating: 0x33, count: 32))
        let dmPayload = NotificationPayload(userInfo: ["peerID": dmPeer.id])
        #expect(dmPayload == NotificationPayload(peerID: dmPeer.id))

        // Invoke from a detached background task to mimic an arbitrary-thread
        // caller and prove completionHandler still executes on the main thread.
        let didReceiveOnMain = await withCheckedContinuation { continuation in
            Task.detached {
                delegate.handleReceivedNotification(
                    identifier: "private-main-thread-check",
                    actionIdentifier: UNNotificationDefaultActionIdentifier,
                    payload: dmPayload
                ) {
                    continuation.resume(returning: Thread.isMainThread)
                }
            }
        }
        #expect(didReceiveOnMain)
        #expect(runtime.conversations.selectedPrivatePeerID == dmPeer)

        // Wave action awaits waveFlushDelay before finishing and still completes on main.
        let waveCompletedOnMain = await withCheckedContinuation { continuation in
            Task.detached {
                delegate.handleReceivedNotification(
                    identifier: "wave-main-thread-check",
                    actionIdentifier: NotificationService.waveActionID,
                    payload: dmPayload
                ) {
                    continuation.resume(returning: Thread.isMainThread)
                }
            }
        }
        #expect(waveCompletedOnMain)

        // Cold-launch push handoff waits for unsettled history/route stores so a
        // learned Noise binding opens the canonical 64-hex DM thread instead of `nostr_`.
        runtime.chatViewModel.isInitialPrivateHistoryRestorePending = true
        let coldHandoffPayload = NotificationPayload(userInfo: [
            "bitchat_wakeup": true,
            "bitchat_handoff_id": "cold-handoff-1"
        ])
        await runtime.handleNotificationResponse(
            identifier: "timed-out-handoff",
            payload: coldHandoffPayload,
            isRemote: true
        )
        #expect(consumedHandoffCount == 0)
        #expect(runtime.conversations.selectedPrivatePeerID == dmPeer)
        handoffWaitTimeout = 1.5

        var handoffFinishedOnMain: Bool?
        delegate.handleReceivedNotification(
            identifier: "cold-handoff-check",
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            payload: coldHandoffPayload,
            isRemote: true
        ) {
            handoffFinishedOnMain = Thread.isMainThread
        }
        await Task { @MainActor in }.value
        #expect(consumedHandoffCount == 0)
        #expect(handoffFinishedOnMain == nil)

        _ = runtime.chatViewModel.nostrPeerRouteStore.upsert(
            noisePublicKey: Data(repeating: 0x44, count: 32),
            nostrPubkey: senderIdentity.publicKeyHex,
            nickname: "alice"
        )
        runtime.chatViewModel.isInitialPrivateHistoryRestorePending = false
        await waitUntil { handoffFinishedOnMain != nil }
        #expect(handoffFinishedOnMain == true)
        #expect(consumedHandoffCount == 1)
        #expect(runtime.conversations.selectedPrivatePeerID == senderNoisePeer)
        let landedMessages = runtime.conversations.conversationsByID[.directPeer(senderNoisePeer)]?.messages ?? []
        #expect(landedMessages.contains { $0.id == "cold-rumor-1" && $0.content == "cold-launch NIP-17" })
        #expect(runtime.conversations.conversationsByID[.directPeer(PeerID(nostr_: senderIdentity.publicKeyHex))] == nil)

        // willPresent awaits presentationOptions and must still deliver options on main.
        let willPresentResult: (Bool, UNNotificationPresentationOptions) = await withCheckedContinuation { continuation in
            Task.detached {
                delegate.handleWillPresentNotification(
                    identifier: "network-available-main-thread-check",
                    payload: NotificationPayload(userInfo: ["target": NotificationService.nearbyTargetValue])
                ) { options in
                    continuation.resume(returning: (Thread.isMainThread, options))
                }
            }
        }
        #expect(willPresentResult.0)
        #expect(willPresentResult.1 == [.banner, .sound])
    }

    @Test("Public #mesh live voice visibility tracks Nearby tab state through PublicChatModel")
    @MainActor
    func publicMeshLiveVoiceVisibilityTracksNearbyTabState() async throws {
        let suiteName = "AppArchitectureTests.publicMeshLiveVoice.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let locationManager = makeArchitectureLocationManager()
        let deps = AppRuntimeDependencies(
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
            torEnforced: { false },
            torIsAutoStartAllowed: { false },
            performMediaMaintenance: {},
            registerNotificationCategories: {},
            requestNotificationAuthorization: {},
            shouldRequestNotificationsAtStart: { false },
            clearDeliveredNotifications: { _ in }
        )

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            sharedContentStore: nil,
            dependencies: deps,
            transport: MockTransport(),
            userDefaults: defaults
        )

        var playerCalls = 0
        let liveVoice = runtime.chatViewModel.liveVoiceCoordinator
        liveVoice.liveVoiceEnabled = { true }
        liveVoice.publicAutoPlayEnabled = { true }
        liveVoice.isAppActiveForAutoPlay = { true }
        liveVoice.makeBurstPlayer = {
            playerCalls += 1
            return nil
        }

        let speaker = PeerID(str: "bbbbccccdddd0002")
        func sendPublicBurst(_ tag: UInt8) throws {
            let burstID = Data(repeating: tag, count: VoiceBurstPacket.burstIDSize)
            let start = try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono)))
            let cancel = try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .canceled))
            liveVoice.handlePublicVoiceFramePayload(from: speaker, nickname: "bob", payload: start.encode(), timestamp: Date())
            liveVoice.handlePublicVoiceFramePayload(from: speaker, nickname: "bob", payload: cancel.encode(), timestamp: Date())
        }

        // Fail closed on startup before ContentView confirms Nearby is on screen,
        // even though activeChannel defaults to .mesh and no private chat is open.
        #expect(runtime.chatViewModel.activeChannel == .mesh)
        #expect(runtime.chatViewModel.selectedPrivateChatPeer == nil)
        #expect(!runtime.chatViewModel.isViewingPublicMeshTimeline)
        try sendPublicBurst(0x01)
        #expect(playerCalls == 0)

        // Showing Nearby with no DM open enables public #mesh live voice auto-play.
        runtime.publicChatModel.setViewingNearbyMesh(true)
        #expect(runtime.chatViewModel.isViewingPublicMeshTimeline)
        try sendPublicBurst(0x02)
        #expect(playerCalls == 1)

        // Switching to Chats, Settings, or the Places list with no place open leaves
        // activeChannel == .mesh and selectedPrivateChatPeer == nil, but sets
        // isViewingNearbyMesh = false — public #mesh live voice must not auto-play.
        runtime.publicChatModel.setViewingNearbyMesh(false)
        #expect(runtime.chatViewModel.activeChannel == .mesh)
        #expect(runtime.chatViewModel.selectedPrivateChatPeer == nil)
        #expect(!runtime.chatViewModel.isViewingPublicMeshTimeline)
        try sendPublicBurst(0x03)
        #expect(playerCalls == 1)

        // Returning to Nearby re-enables the gate.
        runtime.publicChatModel.setViewingNearbyMesh(true)
        #expect(runtime.chatViewModel.isViewingPublicMeshTimeline)
        try sendPublicBurst(0x04)
        #expect(playerCalls == 2)

        // Opening a DM or switching to a location channel still closes the gate
        // even before setViewingNearbyMesh(false) runs.
        let dmPeer = PeerID(str: "aaaabbbbccccdddd")
        runtime.chatViewModel.selectedPrivateChatPeer = dmPeer
        #expect(!runtime.chatViewModel.isViewingPublicMeshTimeline)
        try sendPublicBurst(0x05)
        #expect(playerCalls == 2)
        runtime.chatViewModel.selectedPrivateChatPeer = nil
        #expect(runtime.chatViewModel.isViewingPublicMeshTimeline)

        let place = GeohashChannel(level: .city, geohash: "u4pru")
        runtime.locationChannelsModel.select(.location(place))
        await waitUntil { runtime.chatViewModel.activeChannel == .location(place) }
        #expect(runtime.chatViewModel.activeChannel == .location(place))
        #expect(!runtime.chatViewModel.isViewingPublicMeshTimeline)
        try sendPublicBurst(0x06)
        #expect(playerCalls == 2)

        runtime.locationChannelsModel.select(.mesh)
        await waitUntil { runtime.chatViewModel.activeChannel == .mesh }
        #expect(runtime.chatViewModel.activeChannel == .mesh)
        #expect(runtime.chatViewModel.isViewingPublicMeshTimeline)
        try sendPublicBurst(0x07)
        #expect(playerCalls == 3)
    }

    @Test("Walkie-Talkie Nearby (#mesh) menu selection switches off Chats/DM to Nearby so public #mesh live voice plays")
    @MainActor
    func walkieTalkieSelectNearbyChannelSwitchesRootTabToNearbyAndReopensPublicMeshGate() async throws {
        let suiteName = "AppArchitectureTests.walkieTalkieNearbySwitch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let locationManager = makeArchitectureLocationManager()
        let deps = AppRuntimeDependencies(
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
            torEnforced: { false },
            torIsAutoStartAllowed: { false },
            performMediaMaintenance: {},
            registerNotificationCategories: {},
            requestNotificationAuthorization: {},
            shouldRequestNotificationsAtStart: { false },
            clearDeliveredNotifications: { _ in }
        )

        let runtime = AppRuntime(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            sharedContentStore: nil,
            dependencies: deps,
            transport: MockTransport(),
            userDefaults: defaults
        )

        var playerCalls = 0
        let liveVoice = runtime.chatViewModel.liveVoiceCoordinator
        liveVoice.liveVoiceEnabled = { true }
        liveVoice.publicAutoPlayEnabled = { true }
        liveVoice.isAppActiveForAutoPlay = { true }
        liveVoice.makeBurstPlayer = {
            playerCalls += 1
            return nil
        }

        let speaker = PeerID(str: "bbbbccccdddd0002")
        func sendPublicBurst(_ tag: UInt8) throws {
            let burstID = Data(repeating: tag, count: VoiceBurstPacket.burstIDSize)
            let start = try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono)))
            let cancel = try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .canceled))
            liveVoice.handlePublicVoiceFramePayload(from: speaker, nickname: "bob", payload: start.encode(), timestamp: Date())
            liveVoice.handlePublicVoiceFramePayload(from: speaker, nickname: "bob", payload: cancel.encode(), timestamp: Date())
        }

        // Simulate two-column layout on Chats (or Places) tab with an inline DM open:
        // a Place channel was previously selected, the user switched to Chats, opened a DM,
        // and opened the modal Walkie-Talkie deck.
        let place = GeohashChannel(level: .city, geohash: "u4pru")
        runtime.locationChannelsModel.select(.location(place))
        await waitUntil {
            runtime.chatViewModel.activeChannel == .location(place)
                && runtime.locationChannelsModel.selectedChannel == .location(place)
        }
        #expect(runtime.chatViewModel.activeChannel == .location(place))
        #expect(runtime.locationChannelsModel.selectedChannel == .location(place))
        var selectedTab: AppRootTab = .chats
        let dmPeer = PeerID(str: "aaaabbbbccccdddd")
        runtime.privateConversationModel.openConversation(for: dmPeer)
        runtime.publicChatModel.setViewingNearbyMesh(selectedTab == .nearby && runtime.privateConversationModel.selectedPeerID == nil)

        #expect(runtime.privateConversationModel.selectedPeerID == dmPeer)
        #expect(!runtime.chatViewModel.isViewingPublicMeshTimeline)
        try sendPublicBurst(0x21)
        #expect(playerCalls == 0)

        // User chooses "Nearby (#mesh)" in the Walkie-Talkie deck menu.
        WalkieTalkieSheetView.selectNearbyChannel(
            privateConversationModel: runtime.privateConversationModel,
            locationChannelsModel: runtime.locationChannelsModel,
            appChromeModel: runtime.appChromeModel
        )

        #expect(runtime.privateConversationModel.selectedPeerID == nil)
        #expect(runtime.appChromeModel.requestedRootTab == .nearby)
        if let targetTab = runtime.appChromeModel.consumeRequestedRootTab() {
            selectedTab = targetTab
        }
        #expect(selectedTab == .nearby)
        await waitUntil {
            runtime.chatViewModel.activeChannel == .mesh
                && runtime.locationChannelsModel.selectedChannel == .mesh
        }
        #expect(runtime.chatViewModel.activeChannel == .mesh)
        #expect(runtime.locationChannelsModel.selectedChannel == .mesh)

        // ContentView's onChange(of: selectedTab) / onChange(of: selectedPrivatePeerID)
        // resyncs Nearby viewing state, reopening public #mesh live voice auto-play.
        runtime.publicChatModel.setViewingNearbyMesh(selectedTab == .nearby && runtime.privateConversationModel.selectedPeerID == nil)
        #expect(runtime.chatViewModel.isViewingPublicMeshTimeline)
        try sendPublicBurst(0x22)
        #expect(playerCalls == 1)
    }
}
