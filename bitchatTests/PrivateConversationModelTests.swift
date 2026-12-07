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

    @Test("reloadIdentityAfterRestore clears pre-restore outboxes and session caches on identity replacement")
    func reloadIdentityAfterRestoreClearsOutboxesAndCachesOnIdentityReplacement() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)

            let conversations = ConversationStore()
            let transport = MockTransport()
            let suite = "priv-conv-restore-replace-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            // Seed Persona A outboxes, Crew Radar state, key mappings, interop mode, receipts, and dedup state.
            let offlinePeer = PeerID(str: "1122334455667788")
            vm.messageRouter.sendPrivate("queued-for-persona-a", to: offlinePeer, recipientNickname: "Bob", messageID: "dm-a-1")

            let groupID = Data(repeating: 0x42, count: 16)
            _ = vm.groupOutboxStore?.enqueue(GroupOutboxStore.Entry(
                groupID: groupID,
                messageID: "grp-a-1",
                payload: Data([0x01, 0x02]),
                pendingMemberFingerprints: [String(repeating: "a", count: 64)],
                hadMeshDeliveryAtSend: false,
                createdAt: Date()
            ))
            #expect(vm.groupOutboxStore?.entries.isEmpty == false)

            CrewRadarStore.shared.recordTelemetry(
                groupID: groupID,
                memberFingerprint: String(repeating: "b", count: 64),
                nickname: "Scout",
                location: CrewLocationBeacon(latitude: 37.7749, longitude: -122.4194, accuracyMeters: 10, ttlSeconds: 600),
                checkIn: nil,
                timestamp: Date()
            )
            CrewRadarStore.shared.setLocationSharing(true, for: groupID)
            #expect(!CrewRadarStore.shared.pinsByGroupID.isEmpty)
            #expect(CrewRadarStore.shared.isSharingLocation(for: groupID))

            let peerHex = String(repeating: "c", count: 64)
            let geoPeer = PeerID(nostr_: peerHex)
            vm.registerNostrKeyMapping(peerHex, for: geoPeer)
            vm.registerGeoDMGeohash("9q8yyk", for: geoPeer)
            NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: peerHex)
            vm.markReadReceiptSent("rr-sent-1")
            vm.markReadReceiptWithheld("rr-withheld-1")
            vm.markGeoDeliveryAckSent("geo-ack-1", fromIdentity: identityA.publicKeyHex)
            vm.deduplicationService.recordNostrEvent("ev-persona-a", persist: true)

            let inboundGenBefore = vm.nostrCoordinator.inbound.wipeGeneration
            let ackPacerGenBefore = NostrTransport.sharedAckPacer.currentGeneration()
            let sharedKeyGenBefore = NostrProtocol.currentSharedKeyCacheGeneration()

            // Replace with Persona B and reload.
            _ = try idBridge.importNostrIdentity(identityB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            #expect(vm.groupOutboxStore?.entries.isEmpty == true)
            transport.connectedPeers.insert(offlinePeer)
            vm.messageRouter.flushOutbox(for: offlinePeer)
            #expect(transport.sentPrivateMessages.isEmpty)
            #expect(CrewRadarStore.shared.pinsByGroupID.isEmpty)
            #expect(!CrewRadarStore.shared.isSharingLocation(for: groupID))
            #expect(vm.nostrKeyMapping.isEmpty)
            #expect(vm.geohashForGeoDM(geoPeer) == nil)
            #expect(NostrPeerInteropStore.shared.mode(forPubkeyHex: peerHex) == nil)
            #expect(vm.nostrCoordinator.inbound.wipeGeneration > inboundGenBefore)
            #expect(NostrTransport.sharedAckPacer.currentGeneration() > ackPacerGenBefore)
            #expect(NostrProtocol.currentSharedKeyCacheGeneration() > sharedKeyGenBefore)
            #expect(!vm.hasSentReadReceipt("rr-sent-1"))
            #expect(!vm.hasWithheldReadReceipt("rr-withheld-1"))
            #expect(vm.sentGeoDeliveryAcks.isEmpty)
            #expect(!vm.deduplicationService.hasProcessedNostrEvent("ev-persona-a"))
        }
    }

    @Test("reloadIdentityAfterRestore preserves outboxes and session caches on same-identity re-import")
    func reloadIdentityAfterRestorePreservesStateOnSameIdentityReimport() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)

            let conversations = ConversationStore()
            let transport = MockTransport()
            let suite = "priv-conv-restore-same-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            let peer = PeerID(str: "8877665544332211")
            _ = conversations.append(
                BitchatMessage(id: "keep-msg", sender: "Alice", content: "hello", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: peer),
                to: .directPeer(peer)
            )
            let groupID = Data(repeating: 0x24, count: 16)
            _ = vm.groupOutboxStore?.enqueue(GroupOutboxStore.Entry(
                groupID: groupID,
                messageID: "grp-keep-1",
                payload: Data([0x03, 0x04]),
                pendingMemberFingerprints: [String(repeating: "d", count: 64)],
                hadMeshDeliveryAtSend: false,
                createdAt: Date()
            ))
            let peerHex = String(repeating: "e", count: 64)
            let geoPeer = PeerID(nostr_: peerHex)
            vm.registerNostrKeyMapping(peerHex, for: geoPeer)
            NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: peerHex)
            vm.markReadReceiptSent("rr-keep-1")
            vm.markGeoDeliveryAckSent("geo-keep-1", fromIdentity: identityA.publicKeyHex)
            vm.deduplicationService.recordNostrEvent("ev-keep-1", persist: true)

            // Same-identity reload must preserve existing outboxes, chats, and caches.
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            #expect(conversations.conversationsByID[.directPeer(peer)]?.messages.count == 1)
            #expect(vm.groupOutboxStore?.entries.count == 1)
            #expect(vm.nostrKeyMapping[geoPeer] == peerHex)
            #expect(NostrPeerInteropStore.shared.mode(forPubkeyHex: peerHex) == .standardNIP17Plaintext)
            #expect(vm.hasSentReadReceipt("rr-keep-1"))
            #expect(vm.hasSentGeoDeliveryAck("geo-keep-1", fromIdentity: identityA.publicKeyHex))
            #expect(vm.deduplicationService.hasProcessedNostrEvent("ev-keep-1"))
        }
    }
}
