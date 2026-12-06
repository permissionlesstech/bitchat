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

    private func makeModel() -> (PrivateConversationModel, ChatViewModel, ConversationStore, PeerIdentityStore, MockTransport) {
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
        return (model, vm, conversations, peerIdentityStore, transport)
    }

    @Test("contactProfileSummary resolves bridged, geo, and mesh peer summaries accurately")
    func contactProfileSummaryCoversAllPeerTypes() throws {
        let (model, vm, conversations, _, _) = makeModel()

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

    @Test("selectedHeaderState updates for mesh DM, GeoDM, and group conversations, and toggleBlock toggles geo block state")
    func headerStateAndBlockToggle() async throws {
        let (model, vm, _, _, _) = makeModel()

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

    @Test("auto-listen policy uses canonical Noise fingerprint across offline 64-hex and online 16-hex DM transitions")
    func autoListenPolicyCanonicalKeyOfflineOnlineAndLegacyMigration() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let previousPolicies = UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey)
            UserDefaults.standard.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
            defer {
                if let previousPolicies {
                    UserDefaults.standard.set(previousPolicies, forKey: PTTSettings.chatAutoListenPoliciesKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
                }
            }

            let noiseKey = Data((1...32).map(UInt8.init))
            let fingerprint = noiseKey.sha256Fingerprint()
            let stablePeerID = PeerID(hexData: noiseKey)
            let shortPeerID = PeerID(publicKey: noiseKey)

            // 1. Offline -> online: setting .never on an offline 64-hex Noise-key DM
            // stores under the SHA-256 fingerprint and blocks autoplay when the peer
            // reconnects over BLE under their 16-hex short ID.
            let (model, vm, _, _, transport) = makeModel()
            #expect(vm.getFingerprint(for: stablePeerID) == nil)
            #expect(model.autoListenPolicyKey(for: stablePeerID) == fingerprint)
            #expect(vm.autoListenPolicyKey(for: stablePeerID) == fingerprint)

            model.setAutoListenPolicy(.never, for: stablePeerID)
            let storedAfterOfflineSet = UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey) as? [String: String]
            #expect(storedAfterOfflineSet?[fingerprint] == PTTAutoListenPolicy.never.rawValue)
            #expect(storedAfterOfflineSet?[stablePeerID.id] == nil)

            let liveSnapshot = TransportPeerSnapshot(
                peerID: shortPeerID,
                nickname: "Alice",
                isConnected: true,
                noisePublicKey: noiseKey,
                lastSeen: Date()
            )
            transport.peerFingerprints[shortPeerID] = fingerprint
            transport.connectedPeers.insert(shortPeerID)
            transport.updatePeerSnapshots([liveSnapshot])
            vm.unifiedPeerService.didUpdatePeerSnapshots([liveSnapshot])
            #expect(model.autoListenPolicyKey(for: shortPeerID) == fingerprint)
            #expect(model.autoListenPolicy(for: shortPeerID) == .never)
            #expect(
                !PTTSettings.shouldAutoPlayInbound(
                    isPublicMesh: false,
                    chatKey: vm.autoListenPolicyKey(for: shortPeerID),
                    fallbackChatKeys: vm.autoListenPolicyFallbackKeys(for: shortPeerID),
                    isChatMuted: false,
                    liveEnabled: true,
                    isSpeakerMuted: false
                )
            )

            // 2. Online -> offline: setting .always while connected over BLE persists
            // under the fingerprint and remains visible after disconnect / cold relaunch
            // when the thread is keyed by the 64-hex Noise key.
            model.setAutoListenPolicy(.always, for: shortPeerID)
            let (offlineModel, offlineVM, _, _, _) = makeModel()
            #expect(offlineVM.getFingerprint(for: stablePeerID) == nil)
            #expect(offlineModel.autoListenPolicy(for: stablePeerID) == .always)

            // Offline 16-hex short ID with a cached stable Noise key also resolves
            // to the canonical fingerprint key instead of falling back to the short ID.
            offlineVM.cacheStablePeerID(stablePeerID, for: shortPeerID)
            #expect(offlineVM.getFingerprint(for: shortPeerID) == nil)
            #expect(offlineModel.autoListenPolicyKey(for: shortPeerID) == fingerprint)
            #expect(offlineModel.autoListenPolicy(for: shortPeerID) == .always)

            // 3. Legacy raw 64-hex entry: readable both offline and online, and cleaned
            // up when overwritten or reset to .automatic.
            UserDefaults.standard.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
            PTTSettings.setChatAutoListenPolicy(.never, for: stablePeerID.id)
            #expect(offlineModel.autoListenPolicy(for: stablePeerID) == .never)
            #expect(model.autoListenPolicy(for: shortPeerID) == .never)
            #expect(
                !PTTSettings.shouldAutoPlayInbound(
                    isPublicMesh: false,
                    chatKey: vm.autoListenPolicyKey(for: shortPeerID),
                    fallbackChatKeys: vm.autoListenPolicyFallbackKeys(for: shortPeerID),
                    isChatMuted: false,
                    liveEnabled: true,
                    isSpeakerMuted: false
                )
            )

            model.setAutoListenPolicy(.always, for: shortPeerID)
            let migrated = UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey) as? [String: String]
            #expect(migrated?[fingerprint] == PTTAutoListenPolicy.always.rawValue)
            #expect(migrated?[stablePeerID.id] == nil)
            #expect(migrated?[shortPeerID.id] == nil)

            PTTSettings.setChatAutoListenPolicy(.never, for: stablePeerID.id)
            offlineModel.setAutoListenPolicy(.automatic, for: stablePeerID)
            #expect(offlineModel.autoListenPolicy(for: stablePeerID) == .automatic)
            #expect(UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey) == nil)

            // 4. Groups and non-Noise prefixed peer IDs stay on their own IDs.
            let groupPeerID = PeerID(groupID: Data(repeating: 0xAB, count: BitchatGroup.groupIDLength))
            #expect(vm.autoListenPolicyKey(for: groupPeerID) == groupPeerID.id)
            #expect(vm.autoListenPolicyFallbackKeys(for: groupPeerID).isEmpty)

            let nonNoisePrefixed = PeerID(str: "mesh:\(stablePeerID.id)")
            #expect(vm.autoListenPolicyKey(for: nonNoisePrefixed) == nonNoisePrefixed.id)
        }
    }
}
