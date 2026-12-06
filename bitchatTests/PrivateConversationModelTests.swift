//
// PrivateConversationModelTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("PrivateConversationModel Tests")
@MainActor
struct PrivateConversationModelTests {

    private func makeModel() -> (PrivateConversationModel, ChatViewModel, ConversationStore, PeerIdentityStore) {
        let keychain = MockKeychain()
        let conversations = ConversationStore()
        let peerIdentityStore = PeerIdentityStore()
        let locationSuite = "priv-conv-model-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: locationSuite) ?? .standard
        storage.removePersistentDomain(forName: locationSuite)
        let locationManager = LocationChannelManager(storage: storage)
        let locationModel = LocationChannelsModel(manager: locationManager)
        let transport = MockTransport()
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: MockIdentityManager(keychain),
            transport: transport,
            conversations: conversations,
            peerIdentityStore: peerIdentityStore,
            locationManager: locationManager,
            userDefaults: storage,
            panicMediaWipe: {}
        )
        let model = PrivateConversationModel(
            chatViewModel: vm,
            conversations: conversations,
            locationChannelsModel: locationModel,
            peerIdentityStore: peerIdentityStore
        )
        return (model, vm, conversations, peerIdentityStore)
    }

    @Test("contactProfileSummary resolves bridged, geo, and mesh peer summaries accurately")
    func contactProfileSummaryCoversAllPeerTypes() throws {
        let (model, vm, conversations, _) = makeModel()

        // 1. Bridged peer -> cannot DM, cannot block, availability == .bridged.
        let bridgedPeer = PeerID(str: "bridge:bridged-node")
        let bridgedSummary = model.contactProfileSummary(for: bridgedPeer, fallbackDisplayName: "BridgeAlice")
        #expect(bridgedSummary.isBridgedPeer)
        #expect(!bridgedSummary.canDirectMessage)
        #expect(!bridgedSummary.canBlock)
        #expect(bridgedSummary.availability == .bridged)
        #expect(bridgedSummary.displayName == "BridgeAlice")

        // 2. GeoDM peer -> resolves full Nostr hex, displayName, and direct conversation status.
        let geoIdentity = try NostrIdentity.generate()
        let geoPeer = PeerID(nostr_: geoIdentity.publicKeyHex)
        vm.registerNostrKeyMapping(geoIdentity.publicKeyHex, for: geoPeer)
        vm.locationPresenceStore.setNickname("GeoBob", for: geoIdentity.publicKeyHex)
        _ = conversations.append(
            BitchatMessage(id: "geo-dm-1", sender: "GeoBob", content: "hi", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: geoPeer),
            to: .directPeer(geoPeer)
        )
        let geoSummary = model.contactProfileSummary(for: geoPeer, fallbackDisplayName: "GeoBob")
        #expect(geoSummary.isGeoPeer)
        #expect(geoSummary.canDirectMessage)
        #expect(geoSummary.canBlock)
        #expect(geoSummary.hasDirectConversation)
        #expect(geoSummary.nostrPubkeyHex == geoIdentity.publicKeyHex)
        #expect(geoSummary.displayName.hasPrefix("GeoBob"))
        #expect(geoSummary.npub?.hasPrefix("npub1") == true)

        // 3. Mesh peer -> resolves displayName, mentionName, and direct conversation state.
        let meshPeer = PeerID(str: "0123456789abcdef")
        _ = conversations.append(
            BitchatMessage(id: "mesh-dm-1", sender: "MeshCarol", content: "yo", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: meshPeer),
            to: .directPeer(meshPeer)
        )
        let meshSummary = model.contactProfileSummary(for: meshPeer, fallbackDisplayName: "MeshCarol")
        #expect(!meshSummary.isGeoPeer)
        #expect(!meshSummary.isBridgedPeer)
        #expect(meshSummary.hasDirectConversation)
        #expect(meshSummary.displayName == "MeshCarol")
        #expect(meshSummary.mentionName == "MeshCarol")
    }

    @Test("A geochat sender's contact summary points at the location thread of the selected channel")
    func geochatSenderSummaryUsesTheLocationThreadKey() async throws {
        let (model, vm, conversations, _) = makeModel()
        let sender = try NostrIdentity.generate()
        let publicPeer = PeerID(nostr: sender.publicKeyHex)
        let accountThread = PeerID(nostr_: sender.publicKeyHex)
        let locationThread = PeerID(nostr_: sender.publicKeyHex, geohash: "u4pruy")
        vm.registerNostrKeyMapping(sender.publicKeyHex, for: publicPeer)
        _ = conversations.append(
            BitchatMessage(id: "account-1", sender: "x", content: "hi", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: accountThread),
            to: .directPeer(accountThread)
        )

        // Without a location channel there is no location thread to point at.
        let meshSummary = model.contactProfileSummary(for: publicPeer, fallbackDisplayName: "x")
        #expect(meshSummary.conversationPeerID == nil)
        #expect(!meshSummary.hasDirectConversation)

        vm.locationManager.select(.location(GeohashChannel(level: .city, geohash: "u4pruy")))
        #expect(await TestHelpers.waitUntil(
            { model.contactProfileSummary(for: publicPeer, fallbackDisplayName: "x").conversationPeerID == locationThread },
            timeout: TestConstants.longTimeout
        ))
        // The account thread with the same key is not this person's location thread.
        #expect(!model.contactProfileSummary(for: publicPeer, fallbackDisplayName: "x").hasDirectConversation)
        _ = conversations.append(
            BitchatMessage(id: "geo-1", sender: "x", content: "hi", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: locationThread),
            to: .directPeer(locationThread)
        )
        #expect(model.contactProfileSummary(for: publicPeer, fallbackDisplayName: "x").hasDirectConversation)
    }

    @Test("selectedHeaderState updates for mesh DM, GeoDM, and group conversations, and toggleBlock toggles geo block state")
    func headerStateAndBlockToggle() async throws {
        let (model, vm, _, _) = makeModel()

        // Mesh DM header state.
        let meshPeer = PeerID(str: "fedcba9876543210")
        vm.selectedPrivateChatPeer = meshPeer
        let meshUpdated = await TestHelpers.waitUntil(
            { model.selectedHeaderState?.conversationPeerID == meshPeer },
            timeout: TestConstants.longTimeout
        )
        #expect(meshUpdated)
        let meshHeader = try #require(model.selectedHeaderState)
        #expect(!meshHeader.isGroupConversation)

        // Group header state + leaveGroup cleanup.
        let creator = GroupMember(
            fingerprint: Data(repeating: 0xAA, count: 32).hexEncodedString(),
            signingKey: Data(repeating: 0xBB, count: 32),
            nickname: "me"
        )
        let group = try #require(vm.groupStore.createGroup(named: "Ops", creator: creator))
        #expect(model.group(for: group.peerID) == group)
        vm.selectedPrivateChatPeer = group.peerID
        let groupUpdated = await TestHelpers.waitUntil(
            { model.selectedHeaderState?.conversationPeerID == group.peerID },
            timeout: TestConstants.longTimeout
        )
        #expect(groupUpdated)
        let groupHeader = try #require(model.selectedHeaderState)
        #expect(groupHeader.isGroupConversation)
        #expect(groupHeader.displayName.contains("Ops"))
        _ = model.leaveGroup(peerID: group.peerID)
        #expect(vm.groupStore.group(withID: group.groupID) == nil)

        // GeoDM block toggle blocks & removes active mapping; when mapping is present, toggling again unblocks.
        let geoIdentity = try NostrIdentity.generate()
        let geoPeer = PeerID(nostr_: geoIdentity.publicKeyHex)
        vm.registerNostrKeyMapping(geoIdentity.publicKeyHex, for: geoPeer)
        #expect(!vm.isBlocked(geoIdentity.publicKeyHex))
        model.toggleBlock(for: geoPeer, displayName: "Spammer")
        #expect(vm.isBlocked(geoIdentity.publicKeyHex))
        vm.registerNostrKeyMapping(geoIdentity.publicKeyHex, for: geoPeer)
        model.toggleBlock(for: geoPeer, displayName: "Spammer")
        #expect(!vm.isBlocked(geoIdentity.publicKeyHex))

        // Mute toggle and disappearing timer update settingsRevision.
        let revBefore = model.settingsRevision
        model.toggleMute(for: meshPeer)
        #expect(model.settingsRevision > revBefore)
        model.setDisappearingTimer(.hours24, for: meshPeer)
        #expect(model.disappearingTimer(for: meshPeer) == .hours24)
        model.clearHistory(for: meshPeer)
        model.endConversation()
        #expect(model.selectedPeerID == nil)
    }
}
