//
// PrivateConversationModelTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import CryptoKit
import Foundation
import Testing
@testable import bitchat

@Suite("PrivateConversationModel Tests")
@MainActor
struct PrivateConversationModelTests {

    private func makeGeohashAckCaptureTransport(
        keychain: KeychainManagerProtocol,
        idBridge: NostrIdentityBridge,
        onSend: @escaping @MainActor @Sendable (NostrEvent) -> Void
    ) -> NostrTransport {
        NostrTransport(
            keychain: keychain,
            idBridge: idBridge,
            dependencies: NostrTransport.Dependencies(
                notificationCenter: NotificationCenter(),
                loadFavorites: { [:] },
                favoriteStatusForNoiseKey: { _ in nil },
                favoriteStatusForPeerID: { _ in nil },
                currentIdentity: { try idBridge.getCurrentNostrIdentity() },
                registerPendingGiftWrap: { _ in },
                sendEvent: onSend,
                scheduleAfter: { delay, action in
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
                },
                relayConnectivity: { Just(true).eraseToAnyPublisher() },
                ackPacer: NostrTransport.sharedAckPacer
            )
        )
    }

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
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            let remotePeer = try NostrIdentity.generate()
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
            var sentAckEvents: [NostrEvent] = []
            vm.geohashNostrTransportStorage = makeGeohashAckCaptureTransport(
                keychain: keychain,
                idBridge: idBridge,
                onSend: { sentAckEvents.append($0) }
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

            let peerHex = remotePeer.publicKeyHex
            let geoPeer = PeerID(nostr_: peerHex)
            vm.registerNostrKeyMapping(peerHex, for: geoPeer)
            vm.registerGeoDMGeohash("9q8yyk", for: geoPeer)
            NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: peerHex)
            vm.markReadReceiptSent("rr-sent-1")
            vm.markReadReceiptWithheld("rr-withheld-1")
            vm.markGeoDeliveryAckSent("geo-ack-1", fromIdentity: identityA.publicKeyHex)
            vm.deduplicationService.recordNostrEvent("ev-persona-a", persist: true)
            vm.privateConversationCoordinator.sendDeliveryAckIfNeeded(
                to: "deliv-replace-1",
                senderPubKey: peerHex,
                from: identityA
            )
            vm.privateConversationCoordinator.sendReadReceiptIfNeeded(
                to: "read-replace-1",
                senderPubKey: peerHex,
                from: identityA,
                in: geoPeer
            )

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
            #expect(!vm.hasHandledRead("read-replace-1", in: geoPeer))
            #expect(vm.sentGeoDeliveryAcks.isEmpty)
            #expect(!vm.deduplicationService.hasProcessedNostrEvent("ev-persona-a"))

            try? await Task.sleep(nanoseconds: 450_000_000)
            await Task.yield()
            #expect(sentAckEvents.isEmpty)
        }
    }

    @Test("reloadIdentityAfterRestore preserves outboxes, pending ACKs, and session caches on same-identity re-import")
    func reloadIdentityAfterRestorePreservesStateOnSameIdentityReimport() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let remotePeer = try NostrIdentity.generate()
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
            var sentAckEvents: [NostrEvent] = []
            vm.geohashNostrTransportStorage = makeGeohashAckCaptureTransport(
                keychain: keychain,
                idBridge: idBridge,
                onSend: { sentAckEvents.append($0) }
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
            let creator = GroupMember(
                fingerprint: vm.myNoiseFingerprint(),
                signingKey: vm.mySigningPublicKey(),
                nickname: "me"
            )
            let remoteMember = GroupMember(
                fingerprint: String(repeating: "d", count: 64),
                signingKey: Data(repeating: 0xEE, count: 32),
                nickname: "Bob"
            )
            let group = try #require(vm.groupStore.createGroup(named: "Keep", creator: creator))
            _ = try #require(vm.groupStore.updateRoster(groupID: group.groupID, members: [creator, remoteMember]))
            let envelopePayload = try GroupMessageEnvelope(
                groupID: group.groupID,
                epoch: group.epoch,
                nonce: Data(repeating: 0x01, count: 12),
                ciphertext: Data(repeating: 0x02, count: 20)
            ).encode()
            _ = vm.groupOutboxStore?.enqueue(GroupOutboxStore.Entry(
                groupID: group.groupID,
                messageID: "grp-keep-1",
                payload: envelopePayload,
                pendingMemberFingerprints: [remoteMember.fingerprint],
                hadMeshDeliveryAtSend: false,
                createdAt: Date()
            ))
            let peerHex = remotePeer.publicKeyHex
            let geoPeer = PeerID(nostr_: peerHex)
            vm.registerNostrKeyMapping(peerHex, for: geoPeer)
            NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: peerHex)
            vm.markReadReceiptSent("rr-keep-1")
            vm.markGeoDeliveryAckSent("geo-keep-1", fromIdentity: identityA.publicKeyHex)
            vm.deduplicationService.recordNostrEvent("ev-keep-1", persist: true)

            // Warm the NIP-44 shared key cache and keep a detached gift-wrap decrypt in flight.
            let warmupWrap = try NostrProtocol.createPrivateMessage(
                content: "warmup",
                recipientPubkey: identityA.publicKeyHex,
                senderIdentity: remotePeer,
                peerWireMode: .bitchatNIP44v2
            )
            _ = try NostrProtocol.decryptPrivateMessageDetailed(
                giftWrap: warmupWrap,
                recipientIdentity: identityA
            )
            let embedded = try #require(
                NostrEmbeddedBitChat.encodePMForNostrNoRecipient(
                    content: "in-flight-same-identity",
                    messageID: "gm-same-inflight-1"
                )
            )
            let inFlightWrap = try NostrProtocol.createPrivateMessage(
                content: embedded,
                recipientPubkey: identityA.publicKeyHex,
                senderIdentity: remotePeer
            )

            let inboundGenBefore = vm.nostrCoordinator.inbound.wipeGeneration
            let ackPacerGenBefore = NostrTransport.sharedAckPacer.currentGeneration()
            let sharedKeyGenBefore = NostrProtocol.currentSharedKeyCacheGeneration()

            vm.privateConversationCoordinator.sendDeliveryAckIfNeeded(
                to: "deliv-same-1",
                senderPubKey: peerHex,
                from: identityA
            )
            vm.privateConversationCoordinator.sendReadReceiptIfNeeded(
                to: "read-same-1",
                senderPubKey: peerHex,
                from: identityA,
                in: geoPeer
            )
            vm.nostrCoordinator.inbound.handleGiftWrap(inFlightWrap, id: identityA, geohash: "9q8yyk")

            // Same-identity reload must invalidate in-flight decrypts and cached shared keys,
            // while preserving existing outboxes, chats, receipt/dedup markers, and queued ACKs.
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            #expect(vm.nostrCoordinator.inbound.wipeGeneration > inboundGenBefore)
            #expect(NostrProtocol.currentSharedKeyCacheGeneration() > sharedKeyGenBefore)
            #expect(NostrTransport.sharedAckPacer.currentGeneration() == ackPacerGenBefore)
            #expect(conversations.conversationsByID[.directPeer(peer)]?.messages.count == 1)
            #expect(vm.groupOutboxStore?.entries.count == 1)
            #expect(vm.nostrKeyMapping[geoPeer] == peerHex)
            #expect(NostrPeerInteropStore.shared.mode(forPubkeyHex: peerHex) == .standardNIP17Plaintext)
            #expect(vm.hasSentReadReceipt("rr-keep-1"))
            #expect(vm.hasSentGeoDeliveryAck("geo-keep-1", fromIdentity: identityA.publicKeyHex))
            #expect(vm.hasSentGeoDeliveryAck("deliv-same-1", fromIdentity: identityA.publicKeyHex))
            #expect(vm.hasHandledRead("read-same-1", in: geoPeer))
            #expect(vm.deduplicationService.hasProcessedNostrEvent("ev-keep-1"))

            let acksPublished = await TestHelpers.waitUntil(
                { sentAckEvents.count == 2 },
                timeout: TestConstants.longTimeout
            )
            #expect(acksPublished)
            #expect(conversations.conversationsByID[.directPeer(geoPeer)] == nil)
            #expect(!vm.deduplicationService.hasProcessedNostrEvent(inFlightWrap.id))

            // Transient Keychain lock errors when reading the current Nostr identity must not trigger a destructive wipe.
            let uncachedBridge = NostrIdentityBridge(keychain: keychain)
            let lockedModel = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: uncachedBridge,
                hasLinkedDevicesProvider: { false }
            )
            keychain.simulatedGenericReadError = .deviceLocked
            defer { keychain.simulatedGenericReadError = nil }
            lockedModel.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            #expect(conversations.conversationsByID[.directPeer(peer)]?.messages.count == 1)
            #expect(vm.groupOutboxStore?.entries.count == 1)
            #expect(vm.nostrKeyMapping[geoPeer] == peerHex)
        }
    }

    @Test("reloadIdentityAfterRestore invalidates shared keys and in-flight decrypts while preserving ack pacer when keys are unchanged")
    func reloadIdentityAfterRestoreClearsTransientNostrStateWithoutPreviousIdentity() async throws {
        final class AckFlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var first = false
            private var second = false

            func markFirst() {
                lock.withLock { first = true }
            }

            func markSecond() {
                lock.withLock { second = true }
            }

            var hasFirst: Bool { lock.withLock { first } }
            var hasSecond: Bool { lock.withLock { second } }
        }

        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                BridgeCourierService.shared.wipe()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let peer = try NostrIdentity.generate()
            let seedA = Data(repeating: 0x11, count: 32)
            let seedB = Data(repeating: 0x22, count: 32)
            _ = try idBridge.importNostrIdentity(identityA, deviceSeed: seedA)

            let conversations = ConversationStore()
            let suite = "priv-conv-restore-transient-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: MockTransport(),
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

            // Warm shared key cache + keep a detached gift-wrap decrypt in flight.
            let warmupWrap = try NostrProtocol.createPrivateMessage(
                content: "warmup",
                recipientPubkey: identityA.publicKeyHex,
                senderIdentity: peer,
                peerWireMode: .bitchatNIP44v2
            )
            _ = try NostrProtocol.decryptPrivateMessageDetailed(
                giftWrap: warmupWrap,
                recipientIdentity: identityA
            )
            let inboundGenBefore = vm.nostrCoordinator.inbound.wipeGeneration
            let ackPacerGenBefore = NostrTransport.sharedAckPacer.currentGeneration()
            let sharedKeyGenBefore = NostrProtocol.currentSharedKeyCacheGeneration()

            // Prepare encrypted gift wrap and rotated seed outside sharedAckPacer's 350ms pacing window.
            let embedded = try #require(
                NostrEmbeddedBitChat.encodePMForNostrNoRecipient(
                    content: "pre-restore-secret",
                    messageID: "gm-pre-restore-1"
                )
            )
            let inFlightWrap = try NostrProtocol.createPrivateMessage(
                content: embedded,
                recipientPubkey: identityA.publicKeyHex,
                senderIdentity: peer
            )
            _ = try idBridge.importNostrIdentity(identityA, deviceSeed: seedB)

            // Queue two ACK closures, spawn the detached decrypt, and reload in one synchronous
            // @MainActor turn: shared keys and in-flight decrypts clear unconditionally, while
            // sharedAckPacer stays intact because identity keys and receipt markers were preserved.
            let ackFlags = AckFlagBox()
            let lane = "restore-test-\(UUID().uuidString)"
            NostrTransport.sharedAckPacer.enqueue(lane: lane) {
                ackFlags.markFirst()
            }
            NostrTransport.sharedAckPacer.enqueue(lane: lane) {
                ackFlags.markSecond()
            }
            vm.nostrCoordinator.inbound.handleGiftWrap(inFlightWrap, id: identityA, geohash: "9q8yyk")
            model.reloadIdentityAfterRestore(previousNostrIdentity: nil)

            #expect(NostrProtocol.currentSharedKeyCacheGeneration() > sharedKeyGenBefore)
            #expect(NostrTransport.sharedAckPacer.currentGeneration() == ackPacerGenBefore)
            #expect(vm.nostrCoordinator.inbound.wipeGeneration > inboundGenBefore)

            let firstAckRan = await TestHelpers.waitUntil(
                { ackFlags.hasFirst },
                timeout: TestConstants.longTimeout
            )
            #expect(firstAckRan)

            let secondAckRan = await TestHelpers.waitUntil(
                { ackFlags.hasSecond },
                timeout: TestConstants.longTimeout
            )
            #expect(secondAckRan)
            #expect(conversations.conversationsByID[.directPeer(PeerID(nostr_: peer.publicKeyHex))] == nil)
            #expect(!vm.deduplicationService.hasProcessedNostrEvent(inFlightWrap.id))

            // Also verify same-pubkey device-seed rotation with non-nil previousNostrIdentity
            // clears cached shared keys and in-flight decrypts while keeping conversation history and ack pacer intact.
            let existingPeer = PeerID(str: "1234567890abcdef")
            _ = conversations.append(
                BitchatMessage(id: "seed-keep-msg", sender: "Alice", content: "keep", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: existingPeer),
                to: .directPeer(existingPeer)
            )
            let inboundGen2 = vm.nostrCoordinator.inbound.wipeGeneration
            let ackGen2 = NostrTransport.sharedAckPacer.currentGeneration()
            let sharedGen2 = NostrProtocol.currentSharedKeyCacheGeneration()

            _ = try idBridge.importNostrIdentity(identityA, deviceSeed: Data(repeating: 0x33, count: 32))
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            #expect(NostrProtocol.currentSharedKeyCacheGeneration() > sharedGen2)
            #expect(NostrTransport.sharedAckPacer.currentGeneration() == ackGen2)
            #expect(vm.nostrCoordinator.inbound.wipeGeneration > inboundGen2)
            #expect(conversations.conversationsByID[.directPeer(existingPeer)]?.messages.count == 1)
        }
    }

    @Test("reloadIdentityAfterRestore detects Noise static and Ed25519 signing key changes even when Nostr identity is unchanged")
    func reloadIdentityAfterRestoreDetectsNoiseAndSigningKeyChanges() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                BridgeCourierService.shared.wipe()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = PreviewKeychainManager()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = MockIdentityManager(keychain)
            let ble = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            ble.courierStore = CourierStore(persistsToDisk: false)
            ble.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)

            let identityA = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)
            _ = try #require(keychain.getIdentityKey(forKey: "noiseStaticKey"))
            let initialSigningKey = try #require(keychain.getIdentityKey(forKey: "ed25519SigningKey"))

            let conversations = ConversationStore()
            let suite = "priv-conv-restore-noise-sign-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                transport: ble,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicNetworkLifecycle: .noop
            )
            let verificationService = VerificationService()
            verificationService.configure(with: ble)
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                verificationService: verificationService,
                hasLinkedDevicesProvider: { false }
            )

            @MainActor
            func seedPersonaState(messageID: String, eventID: String) {
                let peer = PeerID(str: "1122334455667788")
                _ = conversations.append(
                    BitchatMessage(id: messageID, sender: "Peer", content: "secret", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: peer),
                    to: .directPeer(peer)
                )
                let groupID = Data(repeating: 0x51, count: 16)
                _ = vm.groupOutboxStore?.enqueue(GroupOutboxStore.Entry(
                    groupID: groupID,
                    messageID: "grp-\(messageID)",
                    payload: Data([0x01]),
                    pendingMemberFingerprints: [String(repeating: "a", count: 64)],
                    hadMeshDeliveryAtSend: false,
                    createdAt: Date()
                ))
                let peerHex = String(repeating: "b", count: 64)
                let geoPeer = PeerID(nostr_: peerHex)
                vm.registerNostrKeyMapping(peerHex, for: geoPeer)
                NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: peerHex)
                vm.markReadReceiptSent("rr-\(messageID)")
                vm.markGeoDeliveryAckSent("geo-\(messageID)", fromIdentity: identityA.publicKeyHex)
                vm.deduplicationService.recordNostrEvent(eventID, persist: true)
            }

            // 1. Replace ONLY the Noise static key while keeping the same Nostr and Ed25519 keys.
            let bridgeCourier = BridgeCourierService.shared
            let savedBridgeEnabled = bridgeCourier.bridgeEnabled
            let savedRelaysConnected = bridgeCourier.relaysConnected
            let savedPublishEvent = bridgeCourier.publishEvent
            let savedOpenSubscription = bridgeCourier.openSubscription
            let savedCloseSubscription = bridgeCourier.closeSubscription
            let savedMyNoiseKey = bridgeCourier.myNoiseKey
            let savedSealEnvelope = bridgeCourier.sealEnvelope
            let savedScheduleTimer = bridgeCourier.scheduleTimer
            defer {
                bridgeCourier.bridgeEnabled = savedBridgeEnabled
                bridgeCourier.relaysConnected = savedRelaysConnected
                bridgeCourier.publishEvent = savedPublishEvent
                bridgeCourier.openSubscription = savedOpenSubscription
                bridgeCourier.closeSubscription = savedCloseSubscription
                bridgeCourier.myNoiseKey = savedMyNoiseKey
                bridgeCourier.sealEnvelope = savedSealEnvelope
                bridgeCourier.scheduleTimer = savedScheduleTimer
                bridgeCourier.wipe()
            }

            var relaysAreConnected = false
            var publishedDropEventIDs: [String] = []
            bridgeCourier.bridgeEnabled = { true }
            bridgeCourier.relaysConnected = { relaysAreConnected }
            bridgeCourier.publishEvent = { event, completion in
                publishedDropEventIDs.append(event.id)
                completion(true)
            }
            bridgeCourier.openSubscription = { _ in }
            bridgeCourier.closeSubscription = {}
            bridgeCourier.myNoiseKey = { ble.noiseStaticPublicKeyData() }
            bridgeCourier.sealEnvelope = { _, _, recipientKey in
                CourierEnvelope(
                    recipientTag: CourierEnvelope.recipientTag(
                        noiseStaticKey: recipientKey,
                        epochDay: CourierEnvelope.epochDay(for: Date())
                    ),
                    expiry: UInt64((Date().timeIntervalSince1970 + 3600) * 1000),
                    ciphertext: Data(repeating: 0xAB, count: 48),
                    copies: 1
                )
            }
            bridgeCourier.scheduleTimer = { _, _ in }

            seedPersonaState(messageID: "noise-swap", eventID: "ev-noise-swap")
            let openBLEPeerNoiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let openBLEPeerID = PeerID(hexData: openBLEPeerNoiseKey)
            let openBLEPeerShort = openBLEPeerID.toShort()
            vm.startPrivateChat(with: openBLEPeerID)
            #expect(vm.selectedPrivateChatFingerprint == openBLEPeerNoiseKey.sha256Fingerprint())
            vm.peerIdentityStore.setEncryptionStatus(.noiseSecured, for: openBLEPeerShort)
            vm.peerIdentityStore.setCachedEncryptionStatus(.noiseSecured, for: openBLEPeerShort)
            #expect(vm.getEncryptionStatus(for: openBLEPeerShort) == .noiseSecured)

            var noiseSwapDropCompletions: [Bool] = []
            bridgeCourier.depositDrop(
                content: "pre-restore-drop",
                messageID: "drop-noise-swap",
                recipientNoiseKey: openBLEPeerNoiseKey
            ) { noiseSwapDropCompletions.append($0) }
            #expect(bridgeCourier.pendingDrops.count == 1)
            relaysAreConnected = true

            let preSwapQR = try #require(verificationService.buildMyQRString(nickname: "alice", npub: identityA.npub))
            let ackGenNoiseSwap = NostrTransport.sharedAckPacer.currentGeneration()
            let noiseB = Curve25519.KeyAgreement.PrivateKey()
            let previousAfterNoiseSwap = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-b",
                    noiseStaticPrivateKey: noiseB.rawRepresentation,
                    ed25519SigningPrivateKey: initialSigningKey,
                    nostrPrivateKey: identityA.privateKey
                ),
                keychain: keychain,
                idBridge: idBridge,
                favorites: FavoritesPersistenceService(keychain: keychain),
                groupStore: vm.groupStore
            )
            model.reloadIdentityAfterRestore(previousNostrIdentity: previousAfterNoiseSwap)

            let postNoiseSwapQRString = try #require(verificationService.buildMyQRString(nickname: "alice", npub: identityA.npub))
            let postNoiseSwapQR = try #require(verificationService.verifyScannedQR(postNoiseSwapQRString))
            #expect(postNoiseSwapQRString != preSwapQR)
            #expect(postNoiseSwapQR.noiseKeyHex.lowercased() == noiseB.publicKey.rawRepresentation.hexEncodedString().lowercased())
            #expect(ble.noiseStaticPublicKeyData() == noiseB.publicKey.rawRepresentation)
            #expect(bridgeCourier.pendingDrops.isEmpty)
            #expect(publishedDropEventIDs.isEmpty)
            #expect(noiseSwapDropCompletions == [false])
            #expect(vm.selectedPrivateChatPeer == nil)
            #expect(vm.selectedPrivateChatFingerprint == nil)
            vm.updatePrivateChatPeerIfNeeded()
            #expect(vm.selectedPrivateChatPeer == nil)
            #expect(vm.peerIdentityStore.encryptionStatuses[openBLEPeerShort] == nil)
            #expect(vm.peerIdentityStore.cachedEncryptionStatus(for: openBLEPeerShort) == nil)
            #expect(vm.getEncryptionStatus(for: openBLEPeerShort) == .noHandshake)
            #expect(conversations.conversationsByID.isEmpty)
            #expect(vm.groupOutboxStore?.entries.isEmpty == true)
            #expect(vm.nostrKeyMapping.isEmpty)
            #expect(NostrPeerInteropStore.shared.mode(forPubkeyHex: String(repeating: "b", count: 64)) == nil)
            #expect(NostrTransport.sharedAckPacer.currentGeneration() > ackGenNoiseSwap)
            #expect(!vm.hasSentReadReceipt("rr-noise-swap"))
            #expect(vm.sentGeoDeliveryAcks.isEmpty)
            #expect(!vm.deduplicationService.hasProcessedNostrEvent("ev-noise-swap"))

            // 2. Replace ONLY the Ed25519 signing key while keeping the same Noise and Nostr keys.
            seedPersonaState(messageID: "sign-swap", eventID: "ev-sign-swap")
            let ackGenSignSwap = NostrTransport.sharedAckPacer.currentGeneration()
            let signingC = Curve25519.Signing.PrivateKey()
            let previousAfterSignSwap = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-c",
                    noiseStaticPrivateKey: noiseB.rawRepresentation,
                    ed25519SigningPrivateKey: signingC.rawRepresentation,
                    nostrPrivateKey: identityA.privateKey
                ),
                keychain: keychain,
                idBridge: idBridge,
                favorites: FavoritesPersistenceService(keychain: keychain),
                groupStore: vm.groupStore
            )
            model.reloadIdentityAfterRestore(previousNostrIdentity: previousAfterSignSwap)

            let postSignSwapQRString = try #require(verificationService.buildMyQRString(nickname: "alice", npub: identityA.npub))
            let postSignSwapQR = try #require(verificationService.verifyScannedQR(postSignSwapQRString))
            #expect(postSignSwapQRString != postNoiseSwapQRString)
            #expect(postSignSwapQR.signKeyHex.lowercased() == signingC.publicKey.rawRepresentation.hexEncodedString().lowercased())
            #expect(ble.noiseSigningPublicKeyData() == signingC.publicKey.rawRepresentation)
            #expect(conversations.conversationsByID.isEmpty)
            #expect(vm.groupOutboxStore?.entries.isEmpty == true)
            #expect(vm.nostrKeyMapping.isEmpty)
            #expect(NostrTransport.sharedAckPacer.currentGeneration() > ackGenSignSwap)
            #expect(!vm.hasSentReadReceipt("rr-sign-swap"))
            #expect(!vm.deduplicationService.hasProcessedNostrEvent("ev-sign-swap"))

            // 3. Replace Noise static key when previousNostrIdentity is nil: must still wipe persona state.
            seedPersonaState(messageID: "nil-prev-noise", eventID: "ev-nil-prev-noise")
            let ackGenNilPrev = NostrTransport.sharedAckPacer.currentGeneration()
            let noiseD = Curve25519.KeyAgreement.PrivateKey()
            _ = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-d",
                    noiseStaticPrivateKey: noiseD.rawRepresentation,
                    ed25519SigningPrivateKey: signingC.rawRepresentation,
                    nostrPrivateKey: identityA.privateKey
                ),
                keychain: keychain,
                idBridge: idBridge,
                favorites: FavoritesPersistenceService(keychain: keychain),
                groupStore: vm.groupStore
            )
            model.reloadIdentityAfterRestore(previousNostrIdentity: nil)

            #expect(ble.noiseStaticPublicKeyData() == noiseD.publicKey.rawRepresentation)
            #expect(conversations.conversationsByID.isEmpty)
            #expect(vm.groupOutboxStore?.entries.isEmpty == true)
            #expect(vm.nostrKeyMapping.isEmpty)
            #expect(NostrTransport.sharedAckPacer.currentGeneration() > ackGenNilPrev)
            #expect(!vm.hasSentReadReceipt("rr-nil-prev-noise"))
            #expect(!vm.deduplicationService.hasProcessedNostrEvent("ev-nil-prev-noise"))

            // 4. Re-import the exact same Noise, Ed25519, and Nostr keys with BLEService: must preserve persona state and flush queued drops.
            seedPersonaState(messageID: "same-ble", eventID: "ev-same-ble")
            let ackGenSameBLE = NostrTransport.sharedAckPacer.currentGeneration()
            relaysAreConnected = false
            var sameIdentityDropCompletions: [Bool] = []
            bridgeCourier.depositDrop(
                content: "same-identity-drop",
                messageID: "drop-same-ble",
                recipientNoiseKey: openBLEPeerNoiseKey
            ) { sameIdentityDropCompletions.append($0) }
            #expect(bridgeCourier.pendingDrops.count == 1)
            relaysAreConnected = true

            let previousAfterSame = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-d",
                    noiseStaticPrivateKey: noiseD.rawRepresentation,
                    ed25519SigningPrivateKey: signingC.rawRepresentation,
                    nostrPrivateKey: identityA.privateKey
                ),
                keychain: keychain,
                idBridge: idBridge,
                favorites: FavoritesPersistenceService(keychain: keychain),
                groupStore: vm.groupStore
            )
            model.reloadIdentityAfterRestore(previousNostrIdentity: previousAfterSame)

            #expect(bridgeCourier.pendingDrops.isEmpty)
            #expect(publishedDropEventIDs.count == 1)
            #expect(sameIdentityDropCompletions == [true])
            #expect(NostrTransport.sharedAckPacer.currentGeneration() == ackGenSameBLE)
            #expect(conversations.conversationsByID[.directPeer(PeerID(str: "1122334455667788"))]?.messages.count == 1)
            #expect(vm.groupOutboxStore?.entries.count == 1)
            #expect(!vm.nostrKeyMapping.isEmpty)
            #expect(vm.hasSentReadReceipt("rr-same-ble"))
            #expect(vm.deduplicationService.hasProcessedNostrEvent("ev-same-ble"))
        }
    }
}
