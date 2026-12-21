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
        ackPacer: NostrTransport.AckPacer? = nil,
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
                ackPacer: ackPacer
            )
        )
    }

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
    func contactProfileSummaryCoversAllPeerTypes() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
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
    }

    @Test("A geochat sender's contact summary points at the location thread of the selected channel")
    func geochatSenderSummaryUsesTheLocationThreadKey() async throws {
        // Gate access to shared singletons configured by `makeModel()` and
        // touched when switching location channels (`NostrRelayManager.shared`,
        // `LocalWebOfTrustService.shared`, `NostrFollowsStore.shared`) so parallel
        // exclusive-access tests cannot race or starve main-queue delivery.
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let (model, vm, conversations, _, _) = makeModel()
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
            #expect(await TestHelpers.waitUntil {
                model.contactProfileSummary(for: publicPeer, fallbackDisplayName: "x").conversationPeerID == locationThread
            })
            // The account thread with the same key is not this person's location thread.
            #expect(!model.contactProfileSummary(for: publicPeer, fallbackDisplayName: "x").hasDirectConversation)
            _ = conversations.append(
                BitchatMessage(id: "geo-1", sender: "x", content: "hi", timestamp: Date(), isRelay: false, isPrivate: true, senderPeerID: locationThread),
                to: .directPeer(locationThread)
            )
            #expect(model.contactProfileSummary(for: publicPeer, fallbackDisplayName: "x").hasDirectConversation)
        }
    }

    @Test("selectedHeaderState updates for mesh DM, GeoDM, and group conversations, and toggleBlock toggles geo block state")
    func headerStateAndBlockToggle() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let (model, vm, _, _, _) = makeModel()

            // Mesh DM header state.
            let meshPeer = PeerID(str: "fedcba9876543210")
            defer { InboxMutedChats.unmute(meshPeer.id) }
            vm.selectedPrivateChatPeer = meshPeer
            let meshUpdated = await TestHelpers.waitUntil {
                model.selectedHeaderState?.conversationPeerID == meshPeer
            }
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
            let groupUpdated = await TestHelpers.waitUntil {
                model.selectedHeaderState?.conversationPeerID == group.peerID
            }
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

    @Test("reloadIdentityAfterRestore clears pre-restore outboxes and session caches on identity replacement")
    func reloadIdentityAfterRestoreClearsOutboxesAndCachesOnIdentityReplacement() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let defaults = UserDefaults.standard
            let previousMode = defaults.object(forKey: PrivacyModeSettings.modeKey)
            defaults.set(PrivacyMode.everyday.rawValue, forKey: PrivacyModeSettings.modeKey)
            defer { defaults.set(previousMode, forKey: PrivacyModeSettings.modeKey) }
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
                ackPacer: NostrTransport.sharedAckPacer,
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

    @Test("Cold-launch offline contacts keep ContactDetailSheet canBlock and sharedGroups, and blocking hides unread tab badges until unblocked")
    func offlineColdLaunchContactsKeepCanBlockAndBlockingHidesUnreadBadgesUntilUnblocked() async throws {
        let suiteName = "priv-conv-block-unread-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        defer { storage.removePersistentDomain(forName: suiteName) }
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

        let keychain = MockKeychain()
        let runtime = AppRuntime(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            dependencies: deps,
            transport: MockTransport(),
            userDefaults: storage
        )

        // 1. Cold-launch offline 64-hex and 16-hex contacts (absent from fingerprintCache and peerIndex,
        // including an already-blocked offline contact) keep `canBlock == true` and resolve `sharedGroups`.
        let offlineNoiseKey = TestHelpers.generateRandomData(length: 32)
        let offlineFullID = PeerID(hexData: offlineNoiseKey)
        let offlineShortID = PeerID(publicKey: offlineNoiseKey)
        let offlineFP = offlineNoiseKey.sha256Fingerprint()
        let offlineNostr = try NostrIdentity.generate()

        runtime.chatViewModel.identityManager.upsertCryptographicIdentity(
            fingerprint: offlineFP,
            noisePublicKey: offlineNoiseKey,
            signingPublicKey: TestHelpers.generateRandomData(length: 32),
            claimedNickname: "ColdOfflinePeer"
        )
        _ = runtime.chatViewModel.nostrPeerRouteStore.upsert(
            noisePublicKey: offlineNoiseKey,
            nostrPubkey: offlineNostr.publicKeyHex,
            nickname: "ColdOfflinePeer"
        )

        // Create a shared group containing this offline peer's fingerprint.
        let myFP = runtime.chatViewModel.myNoiseFingerprint()
        let sharedGroup = BitchatGroup(
            groupID: Data(repeating: 0x71, count: 16),
            name: "ColdGroup",
            epoch: 1,
            members: [
                GroupMember(fingerprint: myFP, signingKey: Data(repeating: 0x01, count: 32), nickname: "Me"),
                GroupMember(fingerprint: offlineFP, signingKey: Data(repeating: 0x02, count: 32), nickname: "ColdOfflinePeer")
            ],
            creatorFingerprint: myFP
        )
        _ = runtime.chatViewModel.groupStore.upsert(
            sharedGroup,
            key: Data(repeating: 0x99, count: BitchatGroup.keyLength)
        )

        // Block the peer and clear UnifiedPeerService caches by simulating cold-blocked state
        // (updatePeers skips blocked routes before populating fingerprintCache / peerIndex).
        runtime.chatViewModel.identityManager.setBlocked(offlineFP, isBlocked: true)
        runtime.chatViewModel.unifiedPeerService.refreshPeers()
        #expect(runtime.chatViewModel.getFingerprint(for: offlineFullID) == nil)
        #expect(runtime.chatViewModel.getFingerprint(for: offlineShortID) == nil)

        #expect(runtime.privateConversationModel.contactProfileSummary(for: offlineFullID, fallbackDisplayName: "ColdOfflinePeer").canBlock)
        #expect(runtime.privateConversationModel.contactProfileSummary(for: offlineShortID, fallbackDisplayName: "ColdOfflinePeer").canBlock)
        #expect(runtime.privateConversationModel.sharedGroups(for: offlineFullID).map(\.groupID) == [sharedGroup.groupID])
        #expect(runtime.privateConversationModel.sharedGroups(for: offlineShortID).map(\.groupID) == [sharedGroup.groupID])

        // Non-Noise GeoDM still has `canBlock == true` via geohash Nostr block path, while unknown short ID without identity cannot block.
        let unknownShort = PeerID(str: "deadbeefcafebabe")
        #expect(!runtime.privateConversationModel.contactProfileSummary(for: unknownShort, fallbackDisplayName: "Unknown").canBlock)

        // 2. Unblocking restores unread badge; blocking (either by Nostr pubkey or Noise fingerprint) hides it from chrome.
        runtime.chatViewModel.identityManager.setBlocked(offlineFP, isBlocked: false)
        _ = runtime.conversations.append(
            BitchatMessage(
                id: "unread-block-dm-1",
                sender: "ColdOfflinePeer",
                content: "unread dm",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: offlineFullID
            ),
            to: .directPeer(offlineFullID)
        )
        runtime.conversations.markUnread(.directPeer(offlineFullID))

        let initiallyUnread = await TestHelpers.waitUntil({
            runtime.privateInboxModel.unreadPeerIDs.contains(offlineFullID)
                && runtime.appChromeModel.hasUnreadPrivateMessages
        }, timeout: TestConstants.settleTimeout)
        #expect(initiallyUnread)

        // Blocking the sender's Nostr pubkey from a feed hides the DM row and must clear the global unread badge.
        runtime.chatViewModel.identityManager.setNostrBlocked(offlineNostr.publicKeyHex, isBlocked: true)
        let clearedOnNostrBlock = await TestHelpers.waitUntil({
            runtime.privateInboxModel.unreadPeerIDs.isEmpty
                && !runtime.appChromeModel.hasUnreadPrivateMessages
        }, timeout: TestConstants.settleTimeout)
        #expect(clearedOnNostrBlock)
        // Underlying ConversationStore unread state is preserved so unblocking restores it.
        #expect(runtime.conversations.unreadConversations.contains(.directPeer(offlineFullID)))

        runtime.chatViewModel.identityManager.setNostrBlocked(offlineNostr.publicKeyHex, isBlocked: false)
        let restoredOnNostrUnblock = await TestHelpers.waitUntil({
            runtime.privateInboxModel.unreadPeerIDs.contains(offlineFullID)
                && runtime.appChromeModel.hasUnreadPrivateMessages
        }, timeout: TestConstants.settleTimeout)
        #expect(restoredOnNostrUnblock)

        // Fingerprint-only block also clears the unread badge and restores on unblock.
        runtime.chatViewModel.identityManager.setBlocked(offlineFP, isBlocked: true)
        let clearedOnFingerprintBlock = await TestHelpers.waitUntil({
            runtime.privateInboxModel.unreadPeerIDs.isEmpty
                && !runtime.appChromeModel.hasUnreadPrivateMessages
        }, timeout: TestConstants.settleTimeout)
        #expect(clearedOnFingerprintBlock)

        runtime.chatViewModel.identityManager.setBlocked(offlineFP, isBlocked: false)
        let restoredOnFingerprintUnblock = await TestHelpers.waitUntil({
            runtime.privateInboxModel.unreadPeerIDs.contains(offlineFullID)
                && runtime.appChromeModel.hasUnreadPrivateMessages
        }, timeout: TestConstants.settleTimeout)
        #expect(restoredOnFingerprintUnblock)

        // 3. Saved unread Noise DM whose only Nostr association is a verified shared-group
        // binding (no favorite or saved direct route) keeps unread badge and inbox/recent
        // row visibility strictly aligned across Nostr block and unblock.
        runtime.conversations.markRead(.directPeer(offlineFullID))
        let groupBoundNoiseKey = TestHelpers.generateRandomData(length: 32)
        let groupBoundSigningKey = TestHelpers.generateRandomData(length: 32)
        let groupBoundFullID = PeerID(hexData: groupBoundNoiseKey)
        let groupBoundFP = groupBoundNoiseKey.sha256Fingerprint()
        let groupBoundNostr = try NostrIdentity.generate()

        runtime.chatViewModel.identityManager.upsertCryptographicIdentity(
            fingerprint: groupBoundFP,
            noisePublicKey: groupBoundNoiseKey,
            signingPublicKey: groupBoundSigningKey,
            claimedNickname: "GroupOnlyPeer"
        )
        let bindingGroupID = Data(repeating: 0x72, count: 16)
        let bindingGroup = BitchatGroup(
            groupID: bindingGroupID,
            name: "BindingGroup",
            epoch: 1,
            members: [
                GroupMember(fingerprint: myFP, signingKey: Data(repeating: 0x01, count: 32), nickname: "Me"),
                GroupMember(fingerprint: groupBoundFP, signingKey: groupBoundSigningKey, nickname: "GroupOnlyPeer")
            ],
            creatorFingerprint: myFP
        )
        #expect(runtime.chatViewModel.groupStore.upsert(
            bindingGroup,
            key: Data(repeating: 0x9A, count: BitchatGroup.keyLength)
        ))
        #expect(runtime.chatViewModel.groupStore.recordVerifiedMemberNostrPubkey(
            groupID: bindingGroupID,
            memberFingerprint: groupBoundFP,
            signingKey: groupBoundSigningKey,
            nostrPubkeyHex: groupBoundNostr.publicKeyHex
        ))

        _ = runtime.conversations.append(
            BitchatMessage(
                id: "group-bound-unread-dm-1",
                sender: "GroupOnlyPeer",
                content: "group-linked unread dm",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: groupBoundFullID
            ),
            to: .directPeer(groupBoundFullID)
        )
        runtime.conversations.markUnread(.directPeer(groupBoundFullID))

        let groupBoundVisibleBeforeBlock = await TestHelpers.waitUntil({
            runtime.privateInboxModel.unreadPeerIDs == [groupBoundFullID]
                && runtime.appChromeModel.hasUnreadPrivateMessages
                && runtime.peerListModel.inboxRows.first(where: { $0.peerID == groupBoundFullID })?.hasUnread == true
                && runtime.peerListModel.recentChatRows.first(where: { $0.peerID == groupBoundFullID })?.hasUnread == true
        }, timeout: TestConstants.settleTimeout)
        #expect(groupBoundVisibleBeforeBlock)

        runtime.chatViewModel.identityManager.setNostrBlocked(groupBoundNostr.publicKeyHex, isBlocked: true)
        let groupBoundHiddenOnBlock = await TestHelpers.waitUntil({
            runtime.privateInboxModel.unreadPeerIDs.isEmpty
                && !runtime.appChromeModel.hasUnreadPrivateMessages
                && !runtime.peerListModel.inboxRows.contains(where: { $0.peerID == groupBoundFullID || $0.pinKey == groupBoundFP })
                && !runtime.peerListModel.recentChatRows.contains(where: { $0.peerID == groupBoundFullID })
        }, timeout: TestConstants.settleTimeout)
        #expect(groupBoundHiddenOnBlock)

        runtime.chatViewModel.identityManager.setNostrBlocked(groupBoundNostr.publicKeyHex, isBlocked: false)
        let groupBoundRestoredOnUnblock = await TestHelpers.waitUntil({
            runtime.privateInboxModel.unreadPeerIDs == [groupBoundFullID]
                && runtime.appChromeModel.hasUnreadPrivateMessages
                && runtime.peerListModel.inboxRows.first(where: { $0.peerID == groupBoundFullID })?.hasUnread == true
                && runtime.peerListModel.recentChatRows.first(where: { $0.peerID == groupBoundFullID })?.hasUnread == true
        }, timeout: TestConstants.settleTimeout)
        #expect(groupBoundRestoredOnUnblock)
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

    @Test("reloadIdentityAfterRestore clears NostrFollowsStore, NostrProfileStore, PrekeyBundleStore, and DMRelayListPublisher.digestKey on identity replacement while preserving them on same-identity restore")
    func reloadIdentityAfterRestoreClearsNostrFollowsProfilePrekeysAndRelayDigestOnIdentityReplacement() async throws {
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }

        try await SharedStateTestGate.shared.withExclusiveAccess {
            let previousStandardDigest = UserDefaults.standard.string(forKey: DMRelayListPublisher.digestKey)
            defer {
                if let previousStandardDigest {
                    UserDefaults.standard.set(previousStandardDigest, forKey: DMRelayListPublisher.digestKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: DMRelayListPublisher.digestKey)
                }
                BridgeCourierService.shared.wipe()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = PreviewKeychainManager()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = MockIdentityManager(keychain)
            let favorites = FavoritesPersistenceService(keychain: keychain)

            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            let followedAuthor = try NostrIdentity.generate()
            let remoteAuthor = try NostrIdentity.generate()
            let favNostrA = try NostrIdentity.generate()
            let favNostrB = try NostrIdentity.generate()
            let favNoiseA = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let favNoiseB = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let peerNoiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let peerSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation

            let ble = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            ble.courierStore = CourierStore(persistsToDisk: false)

            let prekeyDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("priv-conv-prekeys-\(UUID().uuidString)", isDirectory: true)
            let prekeyFileURL = prekeyDir.appendingPathComponent("bundles.json")
            defer { try? FileManager.default.removeItem(at: prekeyDir) }
            let prekeyStore = PrekeyBundleStore(fileURL: prekeyFileURL)
            ble.prekeyBundleStore = prekeyStore

            let suite = "priv-conv-restore-nostr-profile-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            _ = try idBridge.importNostrIdentity(identityA)
            let initialNoiseKey = try #require(keychain.getIdentityKey(forKey: "noiseStaticKey"))
            let initialSigningKey = try #require(keychain.getIdentityKey(forKey: "ed25519SigningKey"))

            favorites.establishMutualFavorite(
                peerNoisePublicKey: favNoiseA,
                peerNostrPublicKey: favNostrA.npub,
                peerNickname: "FavA"
            )
            let followsStore = NostrFollowsStore(keychain: keychain, favoritesService: favorites)
            #expect(followsStore.follow(followedAuthor.publicKeyHex, alias: "Alice", sourceGeohash: "9q8yy"))
            #expect(followsStore.isFollowing(favNostrA.publicKeyHex))

            let profileDeps = NostrProfileStoreDependencies(
                subscribe: { _, _, _, _ in },
                unsubscribe: { _ in },
                sendEvent: { _ in },
                currentIdentity: { try idBridge.getCurrentNostrIdentity() },
                now: Date.init
            )
            let profileStore = NostrProfileStore(keychain: keychain, dependencies: profileDeps)
            #expect(profileStore.saveAndPublishOwnProfile(.init(
                isEnabled: true,
                displayName: "PersonaA",
                about: "persona a bio",
                nip05: "alice@example.com"
            )))
            let remoteMeta = try NostrProtocol.createMetadataEvent(
                profile: NostrProtocol.ProfileMetadata(name: "RemoteBob", displayName: "RemoteBob", about: nil, nip05: nil),
                senderIdentity: remoteAuthor,
                createdAt: Date()
            )
            profileStore.ingestMetadataEvent(remoteMeta)

            let peerBundle = PrekeyBundle(
                noiseStaticPublicKey: peerNoiseKey,
                prekeys: [
                    PrekeyBundle.Prekey(id: 0, publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
                    PrekeyBundle.Prekey(id: 1, publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)
                ],
                generatedAt: UInt64(Date().timeIntervalSince1970 * 1000),
                signature: Data(count: PrekeyBundle.signatureLength)
            )
            #expect(prekeyStore.ingest(peerBundle, signingPublicKey: peerSigningKey))
            #expect(prekeyStore.assignPrekey(messageID: "msg-a", recipientNoiseKey: peerNoiseKey)?.id == 0)
            AppSupportFileStore.drainPendingWrites()
            #expect(FileManager.default.fileExists(atPath: prekeyFileURL.path))

            let digestA = "digest-persona-a"
            storage.set(digestA, forKey: DMRelayListPublisher.digestKey)
            UserDefaults.standard.set(digestA, forKey: DMRelayListPublisher.digestKey)

            let conversations = ConversationStore()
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
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                favoritesService: favorites,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false },
                nostrFollowsStore: followsStore,
                nostrProfileStore: profileStore,
                prekeyBundleStore: prekeyStore
            )

            // 1. Same-identity restore preserves all four stores and DM relay list digest.
            let previousSame = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-a",
                    noiseStaticPrivateKey: initialNoiseKey,
                    ed25519SigningPrivateKey: initialSigningKey,
                    nostrPrivateKey: identityA.privateKey,
                    favorites: [
                        FavoritesPersistenceService.FavoriteRelationship(
                            peerNoisePublicKey: favNoiseA,
                            peerNostrPublicKey: favNostrA.npub,
                            peerNickname: "FavA",
                            isFavorite: true,
                            theyFavoritedUs: true,
                            favoritedAt: Date(),
                            lastUpdated: Date()
                        )
                    ]
                ),
                keychain: keychain,
                idBridge: idBridge,
                favorites: favorites,
                groupStore: vm.groupStore
            )
            model.reloadIdentityAfterRestore(previousNostrIdentity: previousSame)

            #expect(followsStore.isExplicitlyFollowing(followedAuthor.publicKeyHex))
            #expect(followsStore.followedPubkeysByGeohash["9q8yy"] == [followedAuthor.publicKeyHex.lowercased()])
            #expect(followsStore.localAlias(for: followedAuthor.publicKeyHex) == "Alice")
            #expect(profileStore.isPublicHandleEnabled)
            #expect(profileStore.ownProfile.displayName == "PersonaA")
            #expect(profileStore.profile(for: remoteAuthor.publicKeyHex)?.preferredName == "RemoteBob")
            #expect(prekeyStore.hasUsableBundle(for: peerNoiseKey))
            #expect(prekeyStore.assignPrekey(messageID: "msg-a", recipientNoiseKey: peerNoiseKey)?.id == 0)
            #expect(storage.string(forKey: DMRelayListPublisher.digestKey) == digestA)
            #expect(UserDefaults.standard.string(forKey: DMRelayListPublisher.digestKey) == digestA)

            // 2. Replacing with Persona B clears Persona A's follows, profile, prekey bundles, and relay list digest,
            // while keeping Persona B's restored favorites synchronized in NostrFollowsStore.
            let followsNoticeCount = CounterBox()
            let profileNoticeCount = CounterBox()
            let followsObs = NotificationCenter.default.addObserver(
                forName: NostrFollowsStore.didChangeNotification,
                object: followsStore,
                queue: nil
            ) { _ in followsNoticeCount.increment() }
            let profileObs = NotificationCenter.default.addObserver(
                forName: NostrProfileStore.didChangeNotification,
                object: profileStore,
                queue: nil
            ) { _ in profileNoticeCount.increment() }
            defer {
                NotificationCenter.default.removeObserver(followsObs)
                NotificationCenter.default.removeObserver(profileObs)
            }

            let noiseB = Curve25519.KeyAgreement.PrivateKey()
            let signingB = Curve25519.Signing.PrivateKey()
            let previousForB = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-b",
                    noiseStaticPrivateKey: noiseB.rawRepresentation,
                    ed25519SigningPrivateKey: signingB.rawRepresentation,
                    nostrPrivateKey: identityB.privateKey,
                    favorites: [
                        FavoritesPersistenceService.FavoriteRelationship(
                            peerNoisePublicKey: favNoiseB,
                            peerNostrPublicKey: favNostrB.npub,
                            peerNickname: "FavB",
                            isFavorite: true,
                            theyFavoritedUs: true,
                            favoritedAt: Date(),
                            lastUpdated: Date()
                        )
                    ]
                ),
                keychain: keychain,
                idBridge: idBridge,
                favorites: favorites,
                groupStore: vm.groupStore
            )
            model.reloadIdentityAfterRestore(previousNostrIdentity: previousForB)

            #expect(followsNoticeCount.count >= 1)
            #expect(profileNoticeCount.count == 1)
            #expect(followsStore.explicitFollows.isEmpty)
            #expect(!followsStore.isExplicitlyFollowing(followedAuthor.publicKeyHex))
            #expect(!followsStore.isFollowing(followedAuthor.publicKeyHex))
            #expect(!followsStore.isFollowing(favNostrA.publicKeyHex))
            #expect(followsStore.followedPubkeysByGeohash.isEmpty)
            #expect(followsStore.favoriteFollowPubkeys == [favNostrB.publicKeyHex.lowercased()])
            #expect(followsStore.allFollowedPubkeys == [favNostrB.publicKeyHex.lowercased()])
            #expect(followsStore.localAlias(for: favNostrB.publicKeyHex) == "FavB")

            let reloadedFollows = NostrFollowsStore(keychain: keychain, favoritesProvider: { [] })
            #expect(reloadedFollows.explicitFollows.isEmpty)

            #expect(!profileStore.isPublicHandleEnabled)
            #expect(profileStore.ownProfile == NostrProfileStore.OwnPublicProfile())
            #expect(profileStore.profiles.isEmpty)
            let reloadedProfile = NostrProfileStore(keychain: keychain, dependencies: profileDeps)
            #expect(reloadedProfile.ownProfile == NostrProfileStore.OwnPublicProfile())

            #expect(!prekeyStore.hasUsableBundle(for: peerNoiseKey))
            #expect(prekeyStore.assignPrekey(messageID: "msg-b", recipientNoiseKey: peerNoiseKey) == nil)
            #expect(!FileManager.default.fileExists(atPath: prekeyFileURL.path))
            let reloadedPrekeys = PrekeyBundleStore(fileURL: prekeyFileURL)
            #expect(!reloadedPrekeys.hasUsableBundle(for: peerNoiseKey))

            #expect(storage.string(forKey: DMRelayListPublisher.digestKey) == nil)
            #expect(UserDefaults.standard.string(forKey: DMRelayListPublisher.digestKey) == nil)

            // 3. Rotating only the Noise static key (Nostr identity unchanged) also clears disabled profile drafts,
            // explicit follows, distinct BLEService prekeyBundleStore instances, and relay list digests.
            #expect(followsStore.follow(followedAuthor.publicKeyHex, alias: "DraftFollow"))
            #expect(profileStore.saveAndPublishOwnProfile(.init(
                isEnabled: false,
                displayName: "DisabledDraftB",
                about: "draft",
                nip05: "b@example.com"
            )))
            let distinctBlePrekeys = PrekeyBundleStore(persistsToDisk: false)
            #expect(distinctBlePrekeys.ingest(peerBundle, signingPublicKey: peerSigningKey))
            ble.prekeyBundleStore = distinctBlePrekeys
            storage.set("digest-b", forKey: DMRelayListPublisher.digestKey)
            UserDefaults.standard.set("digest-b", forKey: DMRelayListPublisher.digestKey)

            let noiseC = Curve25519.KeyAgreement.PrivateKey()
            let previousNoiseSwap = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-b-rotated-noise",
                    noiseStaticPrivateKey: noiseC.rawRepresentation,
                    ed25519SigningPrivateKey: signingB.rawRepresentation,
                    nostrPrivateKey: identityB.privateKey
                ),
                keychain: keychain,
                idBridge: idBridge,
                favorites: favorites,
                groupStore: vm.groupStore
            )
            model.reloadIdentityAfterRestore(previousNostrIdentity: previousNoiseSwap)

            #expect(followsStore.explicitFollows.isEmpty)
            #expect(profileStore.ownProfile == NostrProfileStore.OwnPublicProfile())
            let reloadedProfileAfterNoise = NostrProfileStore(keychain: keychain, dependencies: profileDeps)
            #expect(reloadedProfileAfterNoise.ownProfile == NostrProfileStore.OwnPublicProfile())
            #expect(!distinctBlePrekeys.hasUsableBundle(for: peerNoiseKey))
            #expect(storage.string(forKey: DMRelayListPublisher.digestKey) == nil)
            #expect(UserDefaults.standard.string(forKey: DMRelayListPublisher.digestKey) == nil)
        }
    }

    @Test("reloadIdentityAfterRestore clears SecureIdentityStateManager, PeerIdentityStore, and LocalWebOfTrustService on identity replacement")
    func reloadIdentityAfterRestoreClearsIdentityStateAndWebOfTrustOnIdentityReplacement() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let aliceNoiseKey = TestHelpers.generateRandomData(length: 32)
            let bobNoiseKey = TestHelpers.generateRandomData(length: 32)
            let daveNoiseKey = TestHelpers.generateRandomData(length: 32)
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: aliceNoiseKey)
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: bobNoiseKey)
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: daveNoiseKey)
                LocalWebOfTrustService.shared.resetForPanic()
                BridgeCourierService.shared.wipe()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = SecureIdentityStateManager(keychain)
            let ble = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            ble.courierStore = CourierStore(persistsToDisk: false)
            ble.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)

            let personaA = try NostrIdentity.generate()
            let personaB = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(personaA)

            let conversations = ConversationStore()
            let peerIdentityStore = PeerIdentityStore()
            let suite = "priv-conv-restore-identity-wot-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }
            let locationManager = LocationChannelManager(storage: storage)
            let locationModel = LocationChannelsModel(manager: locationManager)

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                transport: ble,
                conversations: conversations,
                peerIdentityStore: peerIdentityStore,
                locationManager: locationManager,
                userDefaults: storage,
                panicNetworkLifecycle: .noop
            )
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                locationChannelsModel: locationModel,
                peerIdentityStore: peerIdentityStore,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )
            let verificationModel = VerificationModel(
                chatViewModel: vm,
                privateConversationModel: model,
                peerIdentityStore: peerIdentityStore
            )
            let peerListModel = PeerListModel(
                chatViewModel: vm,
                conversations: conversations,
                locationChannelsModel: locationModel,
                peerIdentityStore: peerIdentityStore
            )

            let aliceNostr = try NostrIdentity.generate()
            let bobNostr = try NostrIdentity.generate()
            let carolNostr = try NostrIdentity.generate()
            let daveNostr = try NostrIdentity.generate()
            let aliceFP = aliceNoiseKey.sha256Fingerprint()
            let bobFP = bobNoiseKey.sha256Fingerprint()
            let daveFP = daveNoiseKey.sha256Fingerprint()
            let alicePeerID = PeerID(hexData: aliceNoiseKey)
            let bobPeerID = PeerID(hexData: bobNoiseKey)
            let bobSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation

            @MainActor
            func seedPersonaIdentityAndWoT() {
                LocalWebOfTrustService.shared.configure(
                    identityManager: identityManager,
                    nostrPeerRouteStore: vm.nostrPeerRouteStore
                )
                FavoritesPersistenceService.shared.establishMutualFavorite(
                    peerNoisePublicKey: aliceNoiseKey,
                    peerNostrPublicKey: aliceNostr.npub,
                    peerNickname: "Alice"
                )
                FavoritesPersistenceService.shared.establishMutualFavorite(
                    peerNoisePublicKey: bobNoiseKey,
                    peerNostrPublicKey: bobNostr.npub,
                    peerNickname: "Bob"
                )
                vm.unifiedPeerService.refreshPeers()

                vm.verifyFingerprint(for: alicePeerID)
                peerIdentityStore.setEncryptionStatus(.noiseVerified, for: alicePeerID)
                identityManager.updateSocialIdentity(
                    SocialIdentity(
                        fingerprint: aliceFP,
                        localPetname: "PersonaA-Alice",
                        claimedNickname: "Alice",
                        trustLevel: .verified,
                        isFavorite: true,
                        isBlocked: false,
                        notes: "Persona A private note"
                    )
                )
                identityManager.applyAuthenticatedPeerState(
                    fingerprint: bobFP,
                    noisePublicKey: bobNoiseKey,
                    signingPublicKey: bobSigningKey,
                    markPrivateMediaCapable: true
                )
                #expect(identityManager.recordVouch(
                    voucheeFingerprint: bobFP,
                    voucherFingerprint: aliceFP,
                    timestamp: Date()
                ))
                identityManager.setBlocked(daveFP, isBlocked: true)
                identityManager.setAssociatedNostrBlock(
                    forFingerprint: daveFP,
                    nostrPubkeyHex: daveNostr.publicKeyHex
                )
                LocalWebOfTrustService.shared.blockNostrAuthor(carolNostr.publicKeyHex)
                vm.unifiedPeerService.refreshPeers()
            }

            seedPersonaIdentityAndWoT()

            #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: aliceNostr.publicKeyHex) == .verified)
            #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: bobNostr.publicKeyHex) == .vouched(voucherCount: 1))
            #expect(LocalWebOfTrustService.shared.isTrustedAuthor(aliceNostr.publicKeyHex))
            #expect(LocalWebOfTrustService.shared.isTrustedAuthor(bobNostr.publicKeyHex))
            #expect(LocalWebOfTrustService.shared.blockedNostrPubkeys() == Set([
                carolNostr.publicKeyHex,
                daveNostr.publicKeyHex
            ]))
            #expect(verificationModel.fingerprintPresentation(for: alicePeerID).isVerified)
            #expect(verificationModel.fingerprintPresentation(for: alicePeerID).localPetname == "PersonaA-Alice")
            #expect(verificationModel.fingerprintPresentation(for: bobPeerID).isVouched)

            let preRestoreRowsPopulated = await TestHelpers.waitUntil(
                {
                    let aliceRow = peerListModel.meshRows.first(where: { $0.peerID == alicePeerID })
                    let bobRow = peerListModel.meshRows.first(where: { $0.peerID == bobPeerID })
                    return aliceRow?.showsVerifiedBadgeWhenOffline == true
                        && aliceRow?.displayName == "PersonaA-Alice"
                        && bobRow?.showsVouchedBadge == true
                },
                timeout: TestConstants.longTimeout
            )
            #expect(preRestoreRowsPopulated)

            // Re-bind the shared WoT singleton after suspending across `waitUntil` in case
            // a parallel test constructed a `ChatViewModel` while this task was yielded.
            LocalWebOfTrustService.shared.configure(
                identityManager: identityManager,
                nostrPeerRouteStore: vm.nostrPeerRouteStore
            )

            // 1. Replace with Persona B (backup retains Alice and Bob as ordinary favorites, so
            //    LocalWebOfTrustService still resolves their keys and must treat both as untrusted).
            //    Also seed Persona B's own short peer ID in `ble.peerRegistry` (simulating a nearby
            //    peer during device linking) and confirm `reloadIdentityAfterRestore` refreshes
            //    rosters AFTER switching `ble.myPeerID` so self is never included in peer rosters.
            let noiseB = Curve25519.KeyAgreement.PrivateKey()
            let signingB = Curve25519.Signing.PrivateKey()
            let adoptedSelfPeerID = PeerID(publicKey: noiseB.publicKey.rawRepresentation)
            _ = ble.peerRegistry.mutate {
                $0.upsertVerifiedAnnounce(
                    peerID: adoptedSelfPeerID,
                    nickname: "PersonaBSource",
                    noisePublicKey: noiseB.publicKey.rawRepresentation,
                    signingPublicKey: signingB.publicKey.rawRepresentation,
                    isConnected: true,
                    now: Date()
                )
            }
            vm.unifiedPeerService.refreshPeers()
            #expect(vm.unifiedPeerService.peers.contains(where: { $0.peerID == adoptedSelfPeerID }))

            let previous = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-b",
                    noiseStaticPrivateKey: noiseB.rawRepresentation,
                    ed25519SigningPrivateKey: signingB.rawRepresentation,
                    nostrPrivateKey: personaB.privateKey
                ),
                keychain: keychain,
                idBridge: idBridge,
                favorites: FavoritesPersistenceService(keychain: keychain),
                groupStore: vm.groupStore
            )
            model.reloadIdentityAfterRestore(previousNostrIdentity: previous)

            #expect(ble.myPeerID == adoptedSelfPeerID)
            #expect(!vm.unifiedPeerService.peers.contains(where: { $0.peerID == adoptedSelfPeerID }))
            #expect(!vm.unifiedPeerService.connectedPeerIDs.contains(adoptedSelfPeerID))
            #expect(!vm.allPeers.contains(where: { $0.peerID == adoptedSelfPeerID }))
            #expect(vm.peerIndex[adoptedSelfPeerID] == nil)

            #expect(!identityManager.isBlocked(fingerprint: daveFP))
            #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: daveNostr.publicKeyHex))
            #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: carolNostr.publicKeyHex))
            #expect(identityManager.getBlockedNostrPubkeys().isEmpty)
            #expect(!identityManager.isVerified(fingerprint: aliceFP))
            #expect(identityManager.getVerifiedFingerprints().isEmpty)
            #expect(!peerIdentityStore.isVerified(aliceFP))
            #expect(peerIdentityStore.verifiedFingerprints.isEmpty)
            #expect(peerIdentityStore.encryptionStatuses.isEmpty)
            #expect(!vm.isVerifiedFingerprint(aliceFP))
            #expect(!identityManager.isVouched(fingerprint: bobFP))
            #expect(identityManager.validVouchers(for: bobFP).isEmpty)
            #expect(!vm.isVouchedFingerprint(bobFP))
            #expect(identityManager.getSocialIdentity(for: aliceFP) == nil)
            #expect(identityManager.authenticatedSigningPublicKey(forFingerprint: bobFP) == nil)
            #expect(!identityManager.hasObservedPrivateMediaCapability(fingerprint: bobFP))
            #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: aliceNostr.publicKeyHex) == .none)
            #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: bobNostr.publicKeyHex) == .none)
            #expect(!LocalWebOfTrustService.shared.isTrustedAuthor(aliceNostr.publicKeyHex))
            #expect(!LocalWebOfTrustService.shared.isTrustedAuthor(bobNostr.publicKeyHex))
            #expect(LocalWebOfTrustService.shared.blockedNostrPubkeys().isEmpty)
            #expect(vm.unifiedPeerService.peers.allSatisfy { $0.localPetname == nil })
            #expect(vm.allPeers.allSatisfy { $0.localPetname == nil })

            let postRestorePresentationAlice = verificationModel.fingerprintPresentation(for: alicePeerID)
            #expect(!postRestorePresentationAlice.isVerified)
            #expect(postRestorePresentationAlice.localPetname == nil)
            let postRestorePresentationBob = verificationModel.fingerprintPresentation(for: bobPeerID)
            #expect(!postRestorePresentationBob.isVouched)
            #expect(postRestorePresentationBob.voucherCount == 0)

            let postRestoreRowsCleared = await TestHelpers.waitUntil(
                {
                    let aliceRow = peerListModel.meshRows.first(where: { $0.peerID == alicePeerID })
                    let bobRow = peerListModel.meshRows.first(where: { $0.peerID == bobPeerID })
                    return aliceRow?.showsVerifiedBadgeWhenOffline == false
                        && aliceRow?.displayName == "Alice"
                        && bobRow?.showsVouchedBadge == false
                },
                timeout: TestConstants.longTimeout
            )
            #expect(postRestoreRowsCleared)

            // Cold relaunch against the same keychain must not resurrect Persona A's identity cache.
            let relaunchedIdentityManager = SecureIdentityStateManager(keychain)
            #expect(!relaunchedIdentityManager.isBlocked(fingerprint: daveFP))
            #expect(!relaunchedIdentityManager.isNostrBlocked(pubkeyHexLowercased: carolNostr.publicKeyHex))
            #expect(!relaunchedIdentityManager.isVerified(fingerprint: aliceFP))
            #expect(!relaunchedIdentityManager.isVouched(fingerprint: bobFP))
            #expect(relaunchedIdentityManager.getSocialIdentity(for: aliceFP) == nil)

            // 2. Noise-static-key-only change (same Nostr key) also wipes identity state and WoT.
            seedPersonaIdentityAndWoT()
            #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: aliceNostr.publicKeyHex) == .verified)
            #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: bobNostr.publicKeyHex) == .vouched(voucherCount: 1))
            #expect(identityManager.isBlocked(fingerprint: daveFP))

            let noiseC = Curve25519.KeyAgreement.PrivateKey()
            let previousBeforeNoiseSwap = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-c",
                    noiseStaticPrivateKey: noiseC.rawRepresentation,
                    ed25519SigningPrivateKey: signingB.rawRepresentation,
                    nostrPrivateKey: personaB.privateKey
                ),
                keychain: keychain,
                idBridge: idBridge,
                favorites: FavoritesPersistenceService(keychain: keychain),
                groupStore: vm.groupStore
            )
            model.reloadIdentityAfterRestore(previousNostrIdentity: previousBeforeNoiseSwap)

            #expect(!identityManager.isBlocked(fingerprint: daveFP))
            #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: carolNostr.publicKeyHex))
            #expect(!identityManager.isVerified(fingerprint: aliceFP))
            #expect(!peerIdentityStore.isVerified(aliceFP))
            #expect(!identityManager.isVouched(fingerprint: bobFP))
            #expect(identityManager.getSocialIdentity(for: aliceFP) == nil)
            #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: aliceNostr.publicKeyHex) == .none)
            #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: bobNostr.publicKeyHex) == .none)
            #expect(LocalWebOfTrustService.shared.blockedNostrPubkeys().isEmpty)
        }
    }

    @Test("reloadIdentityAfterRestore preserves SecureIdentityStateManager, PeerIdentityStore, and LocalWebOfTrustService on same-identity restore or locked keychain")
    func reloadIdentityAfterRestorePreservesIdentityStateAndWebOfTrustOnSameIdentityOrLockedKeychain() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let aliceNoiseKey = TestHelpers.generateRandomData(length: 32)
            let bobNoiseKey = TestHelpers.generateRandomData(length: 32)
            let daveNoiseKey = TestHelpers.generateRandomData(length: 32)
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: aliceNoiseKey)
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: bobNoiseKey)
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: daveNoiseKey)
                LocalWebOfTrustService.shared.resetForPanic()
                BridgeCourierService.shared.wipe()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = SecureIdentityStateManager(keychain)
            let ble = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            ble.courierStore = CourierStore(persistsToDisk: false)
            ble.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)

            let personaA = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(personaA)
            let initialNoiseKey = try #require(keychain.getIdentityKey(forKey: "noiseStaticKey"))
            let initialSigningKey = try #require(keychain.getIdentityKey(forKey: "ed25519SigningKey"))

            let conversations = ConversationStore()
            let peerIdentityStore = PeerIdentityStore()
            let suite = "priv-conv-restore-same-wot-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                transport: ble,
                conversations: conversations,
                peerIdentityStore: peerIdentityStore,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicNetworkLifecycle: .noop
            )
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                peerIdentityStore: peerIdentityStore,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            let aliceNostr = try NostrIdentity.generate()
            let bobNostr = try NostrIdentity.generate()
            let carolNostr = try NostrIdentity.generate()
            let daveNostr = try NostrIdentity.generate()
            let aliceFP = aliceNoiseKey.sha256Fingerprint()
            let bobFP = bobNoiseKey.sha256Fingerprint()
            let daveFP = daveNoiseKey.sha256Fingerprint()
            let alicePeerID = PeerID(hexData: aliceNoiseKey)

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: aliceNoiseKey,
                peerNostrPublicKey: aliceNostr.npub,
                peerNickname: "Alice"
            )
            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: bobNoiseKey,
                peerNostrPublicKey: bobNostr.npub,
                peerNickname: "Bob"
            )
            vm.unifiedPeerService.refreshPeers()

            vm.verifyFingerprint(for: alicePeerID)
            identityManager.updateSocialIdentity(
                SocialIdentity(
                    fingerprint: aliceFP,
                    localPetname: "PersonaA-Alice",
                    claimedNickname: "Alice",
                    trustLevel: .verified,
                    isFavorite: true,
                    isBlocked: false,
                    notes: "Keep me"
                )
            )
            #expect(identityManager.recordVouch(
                voucheeFingerprint: bobFP,
                voucherFingerprint: aliceFP,
                timestamp: Date()
            ))
            identityManager.setBlocked(daveFP, isBlocked: true)
            identityManager.setAssociatedNostrBlock(
                forFingerprint: daveFP,
                nostrPubkeyHex: daveNostr.publicKeyHex
            )
            LocalWebOfTrustService.shared.blockNostrAuthor(carolNostr.publicKeyHex)

            @MainActor
            func expectPersonaStatePreserved() {
                #expect(identityManager.isBlocked(fingerprint: daveFP))
                #expect(identityManager.isNostrBlocked(pubkeyHexLowercased: daveNostr.publicKeyHex))
                #expect(identityManager.isNostrBlocked(pubkeyHexLowercased: carolNostr.publicKeyHex))
                #expect(identityManager.isVerified(fingerprint: aliceFP))
                #expect(peerIdentityStore.isVerified(aliceFP))
                #expect(identityManager.isVouched(fingerprint: bobFP))
                let social = identityManager.getSocialIdentity(for: aliceFP)
                #expect(social?.localPetname == "PersonaA-Alice")
                #expect(social?.notes == "Keep me")
                #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: aliceNostr.publicKeyHex) == .verified)
                #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: bobNostr.publicKeyHex) == .vouched(voucherCount: 1))
                #expect(LocalWebOfTrustService.shared.blockedNostrPubkeys() == Set([
                    carolNostr.publicKeyHex,
                    daveNostr.publicKeyHex
                ]))
            }

            // 1. Same-identity restore with previous Nostr identity preserves all identity state and WoT.
            let previousSame = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-a",
                    noiseStaticPrivateKey: initialNoiseKey,
                    ed25519SigningPrivateKey: initialSigningKey,
                    nostrPrivateKey: personaA.privateKey
                ),
                keychain: keychain,
                idBridge: idBridge,
                favorites: FavoritesPersistenceService(keychain: keychain),
                groupStore: vm.groupStore
            )
            model.reloadIdentityAfterRestore(previousNostrIdentity: previousSame)
            expectPersonaStatePreserved()

            // 2. Reload with `previousNostrIdentity == nil` and unchanged keys also preserves it.
            model.reloadIdentityAfterRestore(previousNostrIdentity: nil)
            expectPersonaStatePreserved()

            // 3. Transient Keychain lock errors during reload must not wipe identity state or WoT.
            let uncachedBridge = NostrIdentityBridge(keychain: keychain)
            let lockedModel = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                peerIdentityStore: peerIdentityStore,
                nostrIdentityBridge: uncachedBridge,
                hasLinkedDevicesProvider: { false }
            )
            keychain.simulatedGenericReadError = .deviceLocked
            keychain.simulatedReadError = .deviceLocked
            defer {
                keychain.simulatedGenericReadError = nil
                keychain.simulatedReadError = nil
            }
            lockedModel.reloadIdentityAfterRestore(previousNostrIdentity: personaA)
            expectPersonaStatePreserved()

            keychain.simulatedGenericReadError = nil
            keychain.simulatedReadError = nil

            #expect(!ble.hasEphemeralStaticIdentityKey)
            #expect(!ble.hasEphemeralSigningKey)
            #expect(ble.noiseStaticPublicKeyData() == (try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: initialNoiseKey).publicKey.rawRepresentation))

            // Cold relaunch confirms persisted state remained intact in Keychain.
            let relaunchedIdentityManager = SecureIdentityStateManager(keychain)
            #expect(relaunchedIdentityManager.isBlocked(fingerprint: daveFP))
            #expect(relaunchedIdentityManager.isNostrBlocked(pubkeyHexLowercased: carolNostr.publicKeyHex))
            #expect(relaunchedIdentityManager.isVerified(fingerprint: aliceFP))
            #expect(relaunchedIdentityManager.isVouched(fingerprint: bobFP))
            #expect(relaunchedIdentityManager.getSocialIdentity(for: aliceFP)?.localPetname == "PersonaA-Alice")

            // 4. Locked-boot ephemeral BLE identity followed by unlock and same-identity restore
            //    must reload real keys without wiping Persona A's persisted identity cache.
            let lockedBootSuite = "priv-conv-restore-locked-boot-\(UUID().uuidString)"
            let lockedBootStorage = UserDefaults(suiteName: lockedBootSuite) ?? .standard
            lockedBootStorage.removePersistentDomain(forName: lockedBootSuite)
            defer { lockedBootStorage.removePersistentDomain(forName: lockedBootSuite) }

            keychain.simulatedReadError = .deviceLocked
            keychain.simulatedGenericReadError = .deviceLocked
            let lockedBootBridge = NostrIdentityBridge(keychain: keychain)
            let lockedBootIdentityManager = SecureIdentityStateManager(keychain)
            let lockedBootBLE = BLEService(
                keychain: keychain,
                idBridge: lockedBootBridge,
                identityManager: lockedBootIdentityManager,
                initializeBluetoothManagers: false
            )
            lockedBootBLE.courierStore = CourierStore(persistsToDisk: false)
            lockedBootBLE.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)
            #expect(lockedBootBLE.hasEphemeralStaticIdentityKey)
            #expect(lockedBootBLE.hasEphemeralSigningKey)

            let lockedBootVM = ChatViewModel(
                keychain: keychain,
                idBridge: lockedBootBridge,
                identityManager: lockedBootIdentityManager,
                transport: lockedBootBLE,
                conversations: ConversationStore(),
                peerIdentityStore: PeerIdentityStore(),
                locationManager: LocationChannelManager(storage: lockedBootStorage),
                userDefaults: lockedBootStorage,
                panicNetworkLifecycle: .noop
            )
            let lockedBootModel = PrivateConversationModel(
                chatViewModel: lockedBootVM,
                conversations: lockedBootVM.conversations,
                peerIdentityStore: lockedBootVM.peerIdentityStore,
                nostrIdentityBridge: lockedBootBridge,
                hasLinkedDevicesProvider: { false }
            )

            keychain.simulatedReadError = nil
            keychain.simulatedGenericReadError = nil

            var lockedBootDidReplace = true
            let lockedBootPrevious = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-a",
                    noiseStaticPrivateKey: initialNoiseKey,
                    ed25519SigningPrivateKey: initialSigningKey,
                    nostrPrivateKey: personaA.privateKey
                ),
                keychain: keychain,
                idBridge: lockedBootBridge,
                favorites: FavoritesPersistenceService(keychain: keychain),
                groupStore: lockedBootVM.groupStore,
                onDidReplaceIdentity: { lockedBootDidReplace = $0 }
            )
            #expect(!lockedBootDidReplace)
            lockedBootModel.reloadIdentityAfterRestore(
                previousNostrIdentity: lockedBootPrevious,
                didReplaceIdentity: lockedBootDidReplace
            )

            #expect(!lockedBootBLE.hasEphemeralStaticIdentityKey)
            #expect(!lockedBootBLE.hasEphemeralSigningKey)
            #expect(lockedBootBLE.noiseStaticPublicKeyData() == (try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: initialNoiseKey).publicKey.rawRepresentation))

            let postLockedBootManager = SecureIdentityStateManager(keychain)
            #expect(postLockedBootManager.isBlocked(fingerprint: daveFP))
            #expect(postLockedBootManager.isNostrBlocked(pubkeyHexLowercased: carolNostr.publicKeyHex))
            #expect(postLockedBootManager.isVerified(fingerprint: aliceFP))
            #expect(postLockedBootManager.isVouched(fingerprint: bobFP))
            #expect(postLockedBootManager.getSocialIdentity(for: aliceFP)?.localPetname == "PersonaA-Alice")
        }
    }

    @Test("reloadIdentityAfterRestore wipes identity state and WoT on Noise-only replacement even when BLE booted with an ephemeral key")
    func reloadIdentityAfterRestoreWipesStateOnNoiseOnlyReplacementFromEphemeralLockedBootKey() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let aliceNoiseKey = TestHelpers.generateRandomData(length: 32)
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: aliceNoiseKey)
                LocalWebOfTrustService.shared.resetForPanic()
                BridgeCourierService.shared.wipe()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let seedBridge = NostrIdentityBridge(keychain: keychain)
            let seedIdentityManager = SecureIdentityStateManager(keychain)
            let personaA = try NostrIdentity.generate()
            _ = try seedBridge.importNostrIdentity(personaA)
            let initialNoiseKey = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            let initialSigningKey = Curve25519.Signing.PrivateKey().rawRepresentation
            #expect(keychain.saveIdentityKey(initialNoiseKey, forKey: "noiseStaticKey"))
            #expect(keychain.saveIdentityKey(initialSigningKey, forKey: "ed25519SigningKey"))

            let aliceNostr = try NostrIdentity.generate()
            let carolNostr = try NostrIdentity.generate()
            let aliceFP = aliceNoiseKey.sha256Fingerprint()
            seedIdentityManager.setVerified(fingerprint: aliceFP, verified: true)
            seedIdentityManager.updateSocialIdentity(
                SocialIdentity(
                    fingerprint: aliceFP,
                    localPetname: "PersonaA-Alice",
                    claimedNickname: "Alice",
                    trustLevel: .verified,
                    isFavorite: true,
                    isBlocked: false,
                    notes: "Sensitive note"
                )
            )
            LocalWebOfTrustService.shared.configure(identityManager: seedIdentityManager)
            seedIdentityManager.setNostrBlocked(carolNostr.publicKeyHex, isBlocked: true)
            LocalWebOfTrustService.shared.blockNostrAuthor(carolNostr.publicKeyHex)
            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: aliceNoiseKey,
                peerNostrPublicKey: aliceNostr.npub,
                peerNickname: "Alice"
            )
            #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: aliceNostr.publicKeyHex) == .verified)
            #expect(LocalWebOfTrustService.shared.blockedNostrPubkeys().contains(carolNostr.publicKeyHex))

            // Boot BLE while Keychain is locked so it starts on ephemeral Noise and Ed25519 keys.
            keychain.simulatedReadError = .deviceLocked
            keychain.simulatedGenericReadError = .deviceLocked
            defer {
                keychain.simulatedReadError = nil
                keychain.simulatedGenericReadError = nil
            }
            let lockedBootBridge = NostrIdentityBridge(keychain: keychain)
            let lockedBootIdentityManager = SecureIdentityStateManager(keychain)
            let lockedBootBLE = BLEService(
                keychain: keychain,
                idBridge: lockedBootBridge,
                identityManager: lockedBootIdentityManager,
                initializeBluetoothManagers: false
            )
            lockedBootBLE.courierStore = CourierStore(persistsToDisk: false)
            lockedBootBLE.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)
            #expect(lockedBootBLE.hasEphemeralStaticIdentityKey)
            #expect(lockedBootBLE.hasEphemeralSigningKey)

            let suite = "priv-conv-restore-ephemeral-noise-swap-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let lockedBootVM = ChatViewModel(
                keychain: keychain,
                idBridge: lockedBootBridge,
                identityManager: lockedBootIdentityManager,
                transport: lockedBootBLE,
                conversations: ConversationStore(),
                peerIdentityStore: PeerIdentityStore(),
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicNetworkLifecycle: .noop
            )
            let lockedBootModel = PrivateConversationModel(
                chatViewModel: lockedBootVM,
                conversations: lockedBootVM.conversations,
                peerIdentityStore: lockedBootVM.peerIdentityStore,
                nostrIdentityBridge: lockedBootBridge,
                hasLinkedDevicesProvider: { false }
            )

            // Unlock Keychain and restore a backup that replaces ONLY the Noise static key
            // while retaining Persona A's Nostr and Ed25519 signing keys.
            keychain.simulatedReadError = nil
            keychain.simulatedGenericReadError = nil
            let replacementNoiseKey = Curve25519.KeyAgreement.PrivateKey()
            var didReplaceIdentity = false
            let previousNostr = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-b",
                    noiseStaticPrivateKey: replacementNoiseKey.rawRepresentation,
                    ed25519SigningPrivateKey: initialSigningKey,
                    nostrPrivateKey: personaA.privateKey
                ),
                keychain: keychain,
                idBridge: lockedBootBridge,
                favorites: FavoritesPersistenceService(keychain: keychain),
                groupStore: lockedBootVM.groupStore,
                onDidReplaceIdentity: { didReplaceIdentity = $0 }
            )
            #expect(didReplaceIdentity)

            lockedBootModel.reloadIdentityAfterRestore(
                previousNostrIdentity: previousNostr,
                didReplaceIdentity: didReplaceIdentity
            )

            #expect(!lockedBootBLE.hasEphemeralStaticIdentityKey)
            #expect(!lockedBootBLE.hasEphemeralSigningKey)
            #expect(lockedBootBLE.noiseStaticPublicKeyData() == replacementNoiseKey.publicKey.rawRepresentation)
            #expect(!lockedBootIdentityManager.isVerified(fingerprint: aliceFP))
            #expect(lockedBootIdentityManager.getSocialIdentity(for: aliceFP) == nil)
            #expect(!lockedBootIdentityManager.isNostrBlocked(pubkeyHexLowercased: carolNostr.publicKeyHex))
            #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: aliceNostr.publicKeyHex) == .none)
            #expect(LocalWebOfTrustService.shared.blockedNostrPubkeys().isEmpty)

            let relaunchedIdentityManager = SecureIdentityStateManager(keychain)
            #expect(!relaunchedIdentityManager.isVerified(fingerprint: aliceFP))
            #expect(relaunchedIdentityManager.getSocialIdentity(for: aliceFP) == nil)
            #expect(!relaunchedIdentityManager.isNostrBlocked(pubkeyHexLowercased: carolNostr.publicKeyHex))
        }
    }

    @Test("reloadIdentityAfterRestore wipes identity state and WoT via runtime BLE key check when restore reports didReplaceIdentity == false")
    func reloadIdentityAfterRestoreWipesStateWhenPreRestoreSnapshotUnavailable() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let aliceNoiseKey = TestHelpers.generateRandomData(length: 32)
            let daveNoiseKey = TestHelpers.generateRandomData(length: 32)
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: aliceNoiseKey)
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: daveNoiseKey)
                LocalWebOfTrustService.shared.resetForPanic()
                BridgeCourierService.shared.wipe()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = SecureIdentityStateManager(keychain)
            let personaA = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(personaA)

            let ble = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            ble.courierStore = CourierStore(persistsToDisk: false)
            ble.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)
            #expect(!ble.hasEphemeralStaticIdentityKey)
            #expect(!ble.hasEphemeralSigningKey)
            let initialNoisePub = ble.noiseStaticPublicKeyData()
            let initialSigningKey = try #require(keychain.getIdentityKey(forKey: "ed25519SigningKey"))

            let conversations = ConversationStore()
            let peerIdentityStore = PeerIdentityStore()
            let suite = "priv-conv-restore-snapshot-unavailable-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                transport: ble,
                conversations: conversations,
                peerIdentityStore: peerIdentityStore,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicNetworkLifecycle: .noop
            )
            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                peerIdentityStore: peerIdentityStore,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )

            let aliceNostr = try NostrIdentity.generate()
            let carolNostr = try NostrIdentity.generate()
            let daveNostr = try NostrIdentity.generate()
            let aliceFP = aliceNoiseKey.sha256Fingerprint()
            let daveFP = daveNoiseKey.sha256Fingerprint()
            let alicePeerID = PeerID(hexData: aliceNoiseKey)

            LocalWebOfTrustService.shared.configure(
                identityManager: identityManager,
                nostrPeerRouteStore: vm.nostrPeerRouteStore
            )
            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: aliceNoiseKey,
                peerNostrPublicKey: aliceNostr.npub,
                peerNickname: "Alice"
            )
            vm.unifiedPeerService.refreshPeers()
            vm.verifyFingerprint(for: alicePeerID)
            peerIdentityStore.setEncryptionStatus(.noiseVerified, for: alicePeerID)
            identityManager.updateSocialIdentity(
                SocialIdentity(
                    fingerprint: aliceFP,
                    localPetname: "PersonaA-Alice",
                    claimedNickname: "Alice",
                    trustLevel: .verified,
                    isFavorite: true,
                    isBlocked: false,
                    notes: "Sensitive note"
                )
            )
            identityManager.setBlocked(daveFP, isBlocked: true)
            identityManager.setAssociatedNostrBlock(
                forFingerprint: daveFP,
                nostrPubkeyHex: daveNostr.publicKeyHex
            )
            LocalWebOfTrustService.shared.blockNostrAuthor(carolNostr.publicKeyHex)

            #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: aliceNostr.publicKeyHex) == .verified)
            #expect(LocalWebOfTrustService.shared.blockedNostrPubkeys() == Set([
                carolNostr.publicKeyHex,
                daveNostr.publicKeyHex
            ]))

            // Simulate a transient pre-restore Keychain read failure so `IdentityRecoveryKit.restore`
            // cannot snapshot the outgoing keys and reports `didReplaceIdentity == false`, while
            // retaining the same Nostr and Ed25519 keys and replacing only the Noise static key.
            keychain.simulatedReadError = .deviceLocked
            keychain.simulatedReadErrorKeys = ["noiseStaticKey", "ed25519SigningKey"]
            defer {
                keychain.simulatedReadError = nil
                keychain.simulatedReadErrorKeys = nil
            }

            let replacementNoiseKey = Curve25519.KeyAgreement.PrivateKey()
            var didReplaceIdentity = true
            let previousNostr = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "persona-b",
                    noiseStaticPrivateKey: replacementNoiseKey.rawRepresentation,
                    ed25519SigningPrivateKey: initialSigningKey,
                    nostrPrivateKey: personaA.privateKey
                ),
                keychain: keychain,
                idBridge: idBridge,
                favorites: FavoritesPersistenceService(keychain: keychain),
                groupStore: vm.groupStore,
                onDidReplaceIdentity: { didReplaceIdentity = $0 }
            )
            #expect(!didReplaceIdentity)

            keychain.simulatedReadError = nil
            keychain.simulatedReadErrorKeys = nil

            model.reloadIdentityAfterRestore(
                previousNostrIdentity: previousNostr,
                didReplaceIdentity: didReplaceIdentity
            )

            #expect(ble.noiseStaticPublicKeyData() != initialNoisePub)
            #expect(ble.noiseStaticPublicKeyData() == replacementNoiseKey.publicKey.rawRepresentation)
            #expect(!identityManager.isBlocked(fingerprint: daveFP))
            #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: daveNostr.publicKeyHex))
            #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: carolNostr.publicKeyHex))
            #expect(identityManager.getBlockedNostrPubkeys().isEmpty)
            #expect(!identityManager.isVerified(fingerprint: aliceFP))
            #expect(!peerIdentityStore.isVerified(aliceFP))
            #expect(peerIdentityStore.encryptionStatuses.isEmpty)
            #expect(identityManager.getSocialIdentity(for: aliceFP) == nil)
            #expect(LocalWebOfTrustService.shared.trust(forNostrPubkey: aliceNostr.publicKeyHex) == .none)
            #expect(LocalWebOfTrustService.shared.blockedNostrPubkeys().isEmpty)

            let relaunchedIdentityManager = SecureIdentityStateManager(keychain)
            #expect(!relaunchedIdentityManager.isBlocked(fingerprint: daveFP))
            #expect(!relaunchedIdentityManager.isNostrBlocked(pubkeyHexLowercased: carolNostr.publicKeyHex))
            #expect(!relaunchedIdentityManager.isVerified(fingerprint: aliceFP))
            #expect(relaunchedIdentityManager.getSocialIdentity(for: aliceFP) == nil)
        }
    }

    @Test("BLEService retries deferred identity reload on Keychain unlock and app activation and clears it on panic wipe")
    func bleServiceRetriesDeferredIdentityReloadOnKeychainUnlockAndActivationAndClearsOnPanic() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = SecureIdentityStateManager(keychain)
            let ble = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            ble.courierStore = CourierStore(persistsToDisk: false)
            ble.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)
            defer {
                keychain.simulatedReadError = nil
                keychain.simulatedGenericReadError = nil
                BridgeCourierService.shared.wipe()
            }

            let initialPeerID = ble.myPeerID
            let initialNoisePub = ble.noiseStaticPublicKeyData()

            // 1. Write Persona B keys, lock Keychain, and attempt reload: BLE must defer without dropping Persona A.
            let noiseB = Curve25519.KeyAgreement.PrivateKey()
            let signingB = Curve25519.Signing.PrivateKey()
            #expect(keychain.saveIdentityKey(noiseB.rawRepresentation, forKey: "noiseStaticKey"))
            #expect(keychain.saveIdentityKey(signingB.rawRepresentation, forKey: "ed25519SigningKey"))

            keychain.simulatedReadError = .deviceLocked
            ble.reloadIdentityFromKeychain()
            #expect(ble.myPeerID == initialPeerID)
            #expect(ble.noiseStaticPublicKeyData() == initialNoisePub)

            // Unlocking Keychain and receiving protected-data-available automatically completes the deferred reload.
            keychain.simulatedReadError = nil
            NotificationCenter.default.post(
                name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification,
                object: nil
            )
            #expect(!ble.hasEphemeralStaticIdentityKey)
            #expect(!ble.hasEphemeralSigningKey)
            #expect(ble.noiseStaticPublicKeyData() == noiseB.publicKey.rawRepresentation)
            #expect(ble.noiseSigningPublicKeyData() == signingB.publicKey.rawRepresentation)
            #expect(ble.myPeerID != initialPeerID)

            // 2. A second deferred reload recovers when the app becomes active.
            let peerIDB = ble.myPeerID
            let noiseC = Curve25519.KeyAgreement.PrivateKey()
            let signingC = Curve25519.Signing.PrivateKey()
            #expect(keychain.saveIdentityKey(noiseC.rawRepresentation, forKey: "noiseStaticKey"))
            #expect(keychain.saveIdentityKey(signingC.rawRepresentation, forKey: "ed25519SigningKey"))

            keychain.simulatedReadError = .deviceLocked
            ble.reloadIdentityFromKeychain()
            #expect(ble.myPeerID == peerIDB)
            #expect(ble.noiseStaticPublicKeyData() == noiseB.publicKey.rawRepresentation)

            keychain.simulatedReadError = nil
            ble.appDidBecomeActive()
            #expect(ble.noiseStaticPublicKeyData() == noiseC.publicKey.rawRepresentation)
            #expect(ble.noiseSigningPublicKeyData() == signingC.publicKey.rawRepresentation)
            #expect(ble.myPeerID != peerIDB)

            // 3. Panic wipe clears any pending deferred reload so a later unlock cannot overwrite the fresh panic identity.
            let noiseD = Curve25519.KeyAgreement.PrivateKey()
            let signingD = Curve25519.Signing.PrivateKey()
            #expect(keychain.saveIdentityKey(noiseD.rawRepresentation, forKey: "noiseStaticKey"))
            #expect(keychain.saveIdentityKey(signingD.rawRepresentation, forKey: "ed25519SigningKey"))

            keychain.simulatedReadError = .deviceLocked
            ble.reloadIdentityFromKeychain()
            keychain.simulatedReadError = nil

            ble.resetIdentityForPanic(currentNickname: "anon", restartServices: false)
            let postPanicPeerID = ble.myPeerID
            let postPanicNoisePub = ble.noiseStaticPublicKeyData()
            #expect(postPanicNoisePub != noiseD.publicKey.rawRepresentation)

            NotificationCenter.default.post(
                name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification,
                object: nil
            )
            ble.appDidBecomeActive()
            #expect(ble.myPeerID == postPanicPeerID)
            #expect(ble.noiseStaticPublicKeyData() == postPanicNoisePub)
        }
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

            // Valid 64-hex Noise peer ID resolves directly from its 32-byte key without
            // delegating through `getFingerprint(for:)` / `toShort()`.
            let (directModel, directVM, _, _, directTransport) = makeModel()
            directTransport.peerFingerprints[stablePeerID] = String(repeating: "ff", count: 32)
            #expect(directModel.autoListenPolicyKey(for: stablePeerID) == fingerprint)
            #expect(directVM.autoListenPolicyKey(for: stablePeerID) == fingerprint)

            // 4. Groups, non-Noise prefixed peer IDs, and malformed 64-byte strings stay on their own IDs
            // even when live transport fingerprint maps would match via toShort().
            let groupPeerID = PeerID(groupID: Data(repeating: 0xAB, count: BitchatGroup.groupIDLength))
            #expect(vm.autoListenPolicyKey(for: groupPeerID) == groupPeerID.id)
            #expect(vm.autoListenPolicyFallbackKeys(for: groupPeerID).isEmpty)

            let nonNoisePrefixed = PeerID(str: "mesh:\(stablePeerID.id)")
            transport.peerFingerprints[nonNoisePrefixed] = fingerprint
            #expect(vm.autoListenPolicyKey(for: nonNoisePrefixed) == nonNoisePrefixed.id)
            #expect(vm.autoListenPolicyFallbackKeys(for: nonNoisePrefixed).isEmpty)

            let malformed64 = PeerID(str: "0x" + String(repeating: "aa", count: 31))
            transport.peerFingerprints[malformed64] = fingerprint
            #expect(vm.autoListenPolicyKey(for: malformed64) == malformed64.id)
            #expect(vm.autoListenPolicyFallbackKeys(for: malformed64).isEmpty)

            // Verify against real BLEService whose peerRegistry resolves via `peerID.toShort()`.
            let bleKeychain = MockKeychain()
            let bleIDBridge = NostrIdentityBridge(keychain: bleKeychain)
            let bleIdentityManager = MockIdentityManager(bleKeychain)
            let ble = BLEService(
                keychain: bleKeychain,
                idBridge: bleIDBridge,
                identityManager: bleIdentityManager,
                initializeBluetoothManagers: false
            )
            _ = ble.peerRegistry.mutate {
                $0.upsertVerifiedAnnounce(
                    peerID: shortPeerID,
                    nickname: "Alice",
                    noisePublicKey: noiseKey,
                    signingPublicKey: nil,
                    isConnected: true,
                    now: Date()
                )
            }
            #expect(ble.getFingerprint(for: nonNoisePrefixed) == fingerprint)
            let bleSuite = "priv-conv-ble-\(UUID().uuidString)"
            let bleStorage = UserDefaults(suiteName: bleSuite) ?? .standard
            bleStorage.removePersistentDomain(forName: bleSuite)
            defer { bleStorage.removePersistentDomain(forName: bleSuite) }
            let bleVM = ChatViewModel(
                keychain: bleKeychain,
                idBridge: bleIDBridge,
                identityManager: bleIdentityManager,
                transport: ble,
                conversations: ConversationStore(),
                locationManager: LocationChannelManager(storage: bleStorage),
                userDefaults: bleStorage,
                panicMediaWipe: {}
            )
            #expect(bleVM.autoListenPolicyKey(for: nonNoisePrefixed) == nonNoisePrefixed.id)
            #expect(bleVM.autoListenPolicyFallbackKeys(for: nonNoisePrefixed).isEmpty)
            #expect(bleVM.autoListenPolicyKey(for: malformed64) == malformed64.id)
            #expect(bleVM.autoListenPolicyFallbackKeys(for: malformed64).isEmpty)
        }
    }

    @Test("auto-listen policy resolves offline favorites/routes and clears on chat delete, group leave, and identity replacement")
    func autoListenPolicyOfflineStoresAndLifecycleCleanup() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let previousPolicies = UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey)
            UserDefaults.standard.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
            let favoriteKey = TestHelpers.generateRandomData(length: 32)
            let routeKey = TestHelpers.generateRandomData(length: 32)
            defer {
                FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: favoriteKey)
                FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: routeKey)
                if let previousPolicies {
                    UserDefaults.standard.set(previousPolicies, forKey: PTTSettings.chatAutoListenPoliciesKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
                }
            }

            // 1. Offline 16-hex short IDs resolve via FavoritesPersistenceService and NostrPeerRouteStore.
            let favoriteShort = PeerID(publicKey: favoriteKey)
            let favoriteFP = favoriteKey.sha256Fingerprint()
            let routeShort = PeerID(publicKey: routeKey)
            let routeFP = routeKey.sha256Fingerprint()

            let (model, vm, _, _, _) = makeModel()
            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: favoriteKey,
                peerNickname: "FavAlice"
            )
            #expect(vm.autoListenPolicyKey(for: favoriteShort) == favoriteFP)
            model.setAutoListenPolicy(.never, for: favoriteShort)
            #expect(model.autoListenPolicy(for: PeerID(hexData: favoriteKey)) == .never)

            let remoteNostr = try NostrIdentity.generate()
            vm.nostrPeerRouteStore.upsert(
                noisePublicKey: routeKey,
                nostrPubkey: remoteNostr.publicKeyHex,
                nickname: "RouteBob"
            )
            #expect(vm.autoListenPolicyKey(for: routeShort) == routeFP)
            model.setAutoListenPolicy(.always, for: routeShort)
            #expect(model.autoListenPolicy(for: PeerID(hexData: routeKey)) == .always)

            // 2. Deleting a DM, leaving a group, or creator group removal clears its stored auto-listen policy
            // and bumps `PTTPreferences.shared.policyRevision` for open SwiftUI views.
            let revisionBeforeDelete = PTTPreferences.shared.policyRevision
            vm.deleteInboxConversation(peerID: favoriteShort, pinKey: favoriteFP, isGroup: false)
            #expect(model.autoListenPolicy(for: PeerID(hexData: favoriteKey)) == .automatic)
            #expect(model.autoListenPolicy(for: PeerID(hexData: routeKey)) == .always)
            let revisionAdvanced = await TestHelpers.waitUntil(
                { PTTPreferences.shared.policyRevision > revisionBeforeDelete },
                timeout: TestConstants.settleTimeout
            )
            #expect(revisionAdvanced)

            let creator = GroupMember(
                fingerprint: Data(repeating: 0xAA, count: 32).hexEncodedString(),
                signingKey: Data(repeating: 0xBB, count: 32),
                nickname: "me"
            )
            let group = try #require(vm.groupStore.createGroup(named: "VoiceOps", creator: creator))
            model.setAutoListenPolicy(.never, for: group.peerID)
            #expect(model.autoListenPolicy(for: group.peerID) == .never)
            _ = model.leaveGroup(peerID: group.peerID)
            #expect(model.autoListenPolicy(for: group.peerID) == .automatic)

            let (_, kickVM, _, _, kickTransport) = makeModel()
            let remoteSigningKey = Curve25519.Signing.PrivateKey()
            let remoteCreatorKey = TestHelpers.generateRandomData(length: 32)
            let remoteCreatorFP = remoteCreatorKey.sha256Fingerprint()
            let remoteCreatorShort = PeerID(publicKey: remoteCreatorKey)
            let remoteMember = GroupMember(
                fingerprint: remoteCreatorFP,
                signingKey: remoteSigningKey.publicKey.rawRepresentation,
                nickname: "Creator"
            )
            let myMember = GroupMember(
                fingerprint: kickVM.getMyFingerprint(),
                signingKey: kickVM.meshService.noiseStaticPublicKeyData(),
                nickname: "Me"
            )
            let joinedGroup = BitchatGroup(
                groupID: Data(repeating: 0xCD, count: BitchatGroup.groupIDLength),
                name: "FieldTeam",
                epoch: 1,
                members: [remoteMember, myMember],
                creatorFingerprint: remoteCreatorFP
            )
            let joinedKey = Data(repeating: 0x55, count: BitchatGroup.keyLength)
            #expect(kickVM.groupStore.upsert(joinedGroup, key: joinedKey))
            model.setAutoListenPolicy(.always, for: joinedGroup.peerID)
            #expect(model.autoListenPolicy(for: joinedGroup.peerID) == .always)

            kickTransport.peerFingerprints[remoteCreatorShort] = remoteCreatorFP
            let kickedGroup = BitchatGroup(
                groupID: joinedGroup.groupID,
                name: joinedGroup.name,
                epoch: 2,
                members: [remoteMember],
                creatorFingerprint: remoteCreatorFP
            )
            let kickPayload = try #require(GroupStatePayload.makeSigned(
                group: kickedGroup,
                key: Data(repeating: 0x66, count: BitchatGroup.keyLength),
                sign: { data in try? remoteSigningKey.signature(for: data) }
            ))
            let encodedKick = try #require(kickPayload.encode())
            kickVM.groupCoordinator.handleGroupKeyUpdatePayload(from: remoteCreatorShort, payload: encodedKick)
            #expect(kickVM.groupStore.group(withID: joinedGroup.groupID) == nil)
            #expect(model.autoListenPolicy(for: joinedGroup.peerID) == .automatic)

            // 3. Identity replacement clears per-chat policies while same-identity re-import keeps them.
            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)
            let restoreSuite = "priv-conv-autolisten-restore-\(UUID().uuidString)"
            let restoreStorage = UserDefaults(suiteName: restoreSuite) ?? .standard
            restoreStorage.removePersistentDomain(forName: restoreSuite)
            defer { restoreStorage.removePersistentDomain(forName: restoreSuite) }
            let restoreVM = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: MockTransport(),
                conversations: ConversationStore(),
                locationManager: LocationChannelManager(storage: restoreStorage),
                userDefaults: restoreStorage,
                panicMediaWipe: {}
            )
            let restoreModel = PrivateConversationModel(
                chatViewModel: restoreVM,
                conversations: restoreVM.conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )
            restoreModel.setAutoListenPolicy(.always, for: PeerID(hexData: routeKey))
            restoreModel.reloadIdentityAfterRestore(previousNostrIdentity: identityA)
            #expect(restoreModel.autoListenPolicy(for: PeerID(hexData: routeKey)) == .always)

            _ = try idBridge.importNostrIdentity(identityB)
            restoreModel.reloadIdentityAfterRestore(previousNostrIdentity: identityA)
            #expect(restoreModel.autoListenPolicy(for: PeerID(hexData: routeKey)) == .automatic)
            #expect(UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey) == nil)
        }
    }

    private func withIsolatedRestoreStandardPrefs(
        _ body: () async throws -> Void
    ) async throws {
        let previousPins = InboxPinnedChats.pinnedKeys()
        let previousMutes = InboxMutedChats.mutedKeys()
        let previousPrivacyMode = UserDefaults.standard.object(forKey: PrivacyModeSettings.modeKey)
        let previousPushEnabled = UserDefaults.standard.object(forKey: PushWakeupSettings.enabledKey)
        UserDefaults.standard.set(PrivacyMode.everyday.rawValue, forKey: PrivacyModeSettings.modeKey)
        UserDefaults.standard.set(true, forKey: PushWakeupSettings.enabledKey)
        defer {
            InboxPinnedChats.clear()
            for key in previousPins {
                _ = InboxPinnedChats.toggle(key)
            }
            InboxMutedChats.clear()
            for key in previousMutes {
                _ = InboxMutedChats.toggle(key)
            }
            if let previousPrivacyMode {
                UserDefaults.standard.set(previousPrivacyMode, forKey: PrivacyModeSettings.modeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: PrivacyModeSettings.modeKey)
            }
            if let previousPushEnabled {
                UserDefaults.standard.set(previousPushEnabled, forKey: PushWakeupSettings.enabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: PushWakeupSettings.enabledKey)
            }
        }
        try await body()
    }

    private func makeRestoreCrossPersonaHarness(
        keychain: KeychainManagerProtocol = MockKeychain(),
        transport: Transport? = nil,
        failBlossomOnCancel: Bool = true
    ) throws -> RestoreCrossPersonaHarness {
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let identityA = try NostrIdentity.generate()
        _ = try idBridge.importNostrIdentity(identityA)

        let conversations = ConversationStore()
        let resolvedTransport = transport ?? MockTransport()
        let suite = "priv-conv-cross-persona-\(UUID().uuidString)"
        let storage = try #require(UserDefaults(suiteName: suite))
        storage.removePersistentDomain(forName: suite)

        let sentNostrEvents = RestoreValueBox<[NostrEvent]>([])
        let nostrTransport = makeGeohashAckCaptureTransport(
            keychain: keychain,
            idBridge: idBridge,
            onSend: { event in
                sentNostrEvents.mutate { $0.append(event) }
            }
        )

        let pendingClearCount = RestoreCounterBox()
        let deliveredClearCount = RestoreCounterBox()
        let postGen = NotificationPostGeneration()
        let nearbyGen = NotificationPostGeneration()
        var notifDeps = NotificationService.Dependencies.noop
        notifDeps.removeAllPending = { pendingClearCount.increment() }
        notifDeps.removeAllDelivered = { deliveredClearCount.increment() }
        let notificationService = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: notifDeps,
            postGeneration: postGen,
            nearbyGeneration: nearbyGen
        )

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("priv-conv-cross-persona-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let blossomCacheDir = tempRoot.appendingPathComponent("blossom-cache", isDirectory: true)
        let liveVoiceDir = tempRoot.appendingPathComponent("live-voice", isDirectory: true)
        let blossomSourceURL = tempRoot.appendingPathComponent("voice_blossom.m4a")
        let bleSourceURL = tempRoot.appendingPathComponent("voice_0011223344556677.m4a")
        try Data("remote-blossom-voice".utf8).write(to: blossomSourceURL, options: .atomic)
        try Data("ble-reconnect-voice".utf8).write(to: bleSourceURL, options: .atomic)

        let blossomHarness = RestoreBlossomUploadHarness(failOnCancel: failBlossomOnCancel)
        let blossomService = blossomHarness.makeService(defaults: storage)

        let remoteNoiseKey = TestHelpers.generateRandomData(length: 32)
        let remoteDMNoisePeer = PeerID(hexData: remoteNoiseKey)
        let remotePeerNostr = try NostrIdentity.generate()

        let syncedPayloads = RestoreValueBox<[PushWakeupService.ExtensionBridgeSyncPayload]>([])
        let pushService = PushWakeupService(
            keychain: keychain,
            defaults: .standard,
            dependencies: .init(
                isNetworkActivationAllowed: { false },
                isTorEnabled: { false },
                awaitTorReady: { false },
                isStealthMode: { false },
                performRequest: { req in
                    (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                },
                currentNostrIdentity: { try? idBridge.getCurrentNostrIdentity() },
                requestSystemPushRegistration: {},
                unregisterSystemPushRegistration: {},
                favorites: { [:] },
                blockedNostrPubkeys: { [] },
                syncExtensionBridge: { payload in
                    syncedPayloads.mutate { $0.append(payload) }
                },
                now: { Date() }
            )
        )
        pushService.configureExtensionSyncProviders(
            blockedNostrPubkeys: { [] },
            isFingerprintBlocked: { _ in false },
            nostrKeyMapping: { [remoteDMNoisePeer: remotePeerNostr.publicKeyHex] }
        )

        let identityManager = (resolvedTransport as? BLEService)?.identityManager ?? MockIdentityManager(keychain)
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            transport: resolvedTransport,
            conversations: conversations,
            locationManager: LocationChannelManager(storage: storage),
            userDefaults: storage,
            nostrTransport: nostrTransport,
            nostrActivationAllowed: { true },
            notificationService: notificationService,
            panicMediaWipe: {},
            panicNetworkLifecycle: .noop
        )
        vm.mediaTransferCoordinator = ChatMediaTransferCoordinator(
            context: vm,
            prepareVoiceNotePacket: { url in
                let data = try Data(contentsOf: url)
                return BitchatFilePacket(
                    fileName: url.lastPathComponent,
                    fileSize: UInt64(data.count),
                    mimeType: "audio/mp4",
                    content: data
                )
            },
            blossomMediaService: blossomService,
            transferIDFactory: { "\($0)-restore-xfer" }
        )
        let voiceStore = BLEIncomingFileStore(baseDirectory: liveVoiceDir)
        vm.liveVoiceCoordinator = ChatLiveVoiceCoordinator(
            context: vm,
            fileStore: voiceStore,
            blossomMediaService: blossomService,
            sweepsOnInit: false
        )
        vm.liveVoiceCoordinator.liveVoiceEnabled = { true }
        vm.liveVoiceCoordinator.makeBurstPlayer = { nil }

        let model = PrivateConversationModel(
            chatViewModel: vm,
            conversations: conversations,
            pushWakeupService: pushService,
            nostrIdentityBridge: idBridge,
            hasLinkedDevicesProvider: { false }
        )

        let harness = RestoreCrossPersonaHarness(
            keychain: keychain,
            idBridge: idBridge,
            identityA: identityA,
            conversations: conversations,
            storage: storage,
            suiteName: suite,
            pushService: pushService,
            vm: vm,
            model: model,
            blossomHarness: blossomHarness,
            blossomCacheDir: blossomCacheDir,
            tempRoot: tempRoot,
            blossomSourceURL: blossomSourceURL,
            bleSourceURL: bleSourceURL,
            voiceStore: voiceStore,
            remoteNoiseKey: remoteNoiseKey,
            remoteDMNoisePeer: remoteDMNoisePeer,
            remotePeerNostr: remotePeerNostr,
            sentNostrEvents: sentNostrEvents,
            pendingClearCount: pendingClearCount,
            deliveredClearCount: deliveredClearCount,
            postGen: postGen,
            nearbyGen: nearbyGen,
            syncedPayloads: syncedPayloads
        )
        #if os(iOS)
        let ptt = harness.pttManager
        harness.vm.liveVoiceCoordinator = ChatLiveVoiceCoordinator(
            context: harness.vm,
            fileStore: voiceStore,
            blossomMediaService: blossomService,
            sweepsOnInit: false,
            pinnedSystemPTTTarget: { ptt.activeChannel?.target },
            reportSystemPTTRemoteSpeaker: { ptt.reportRemoteSpeaker($0) },
            systemPTTTargetChanges: ChatLiveVoiceCoordinator.systemPTTTargetChanges(for: ptt),
            leaveSystemPTTChannel: { ptt.leaveCurrentChannel(abortActiveCapture: true) }
        )
        harness.vm.liveVoiceCoordinator.liveVoiceEnabled = { true }
        harness.vm.liveVoiceCoordinator.makeBurstPlayer = { nil }
        #endif
        return harness
    }

    private func seedCrossPersonaMediaVoiceAndPrefs(
        in harness: RestoreCrossPersonaHarness,
        blePeer: PeerID,
        consentDecisions: RestoreValueBox<[Bool]>,
        seedBLEReconnectRetry: Bool = true
    ) async throws -> (
        blossomTransferID: String,
        bleTransferID: String?,
        liveBubble: BitchatMessage,
        liveCaptureURL: URL,
        remoteFingerprint: String
    ) {
        let vm = harness.vm
        let remoteFP = harness.remoteNoiseKey.sha256Fingerprint()

        // 1. Seed in-flight Blossom upload for an offline Nostr-routed DM peer.
        FavoritesPersistenceService.shared.establishMutualFavorite(
            peerNoisePublicKey: harness.remoteNoiseKey,
            peerNostrPublicKey: harness.remotePeerNostr.npub,
            peerNickname: "RemoteBob"
        )
        vm.nostrPeerRouteStore.upsert(
            noisePublicKey: harness.remoteNoiseKey,
            nostrPubkey: harness.remotePeerNostr.publicKeyHex,
            nickname: "RemoteBob"
        )
        vm.syncDirectNostrRoutes()
        vm.selectedPrivateChatPeer = harness.remoteDMNoisePeer
        vm.sendVoiceNote(at: harness.blossomSourceURL)
        #expect(await TestHelpers.waitUntil(
            { harness.blossomHarness.startedCount == 1 && vm.mediaTransferCoordinator.activeRemoteUploadCount == 1 },
            timeout: TestConstants.longTimeout
        ))
        let blossomPlaceholderID = try #require(
            vm.privateMessages(for: harness.remoteDMNoisePeer).last?.id
        )
        let blossomTransferID = try #require(
            vm.mediaTransferCoordinator.messageIDToTransferId[blossomPlaceholderID]
        )

        // 2. Seed retained BLE reconnect retry record when using MockTransport.
        var bleTransferID: String?
        if seedBLEReconnectRetry {
            let mockTransport = try #require(vm.meshService as? MockTransport)
            mockTransport.privateMediaPolicies[blePeer] = .encrypted
            mockTransport.privateMediaReceiptSessionGenerations[blePeer] = UUID()
            mockTransport.connectedPeers.insert(blePeer)
            vm.selectedPrivateChatPeer = blePeer
            vm.sendVoiceNote(at: harness.bleSourceURL)
            #expect(await TestHelpers.waitUntil(
                {
                    mockTransport.sentPrivateFiles.count == 1
                        && vm.mediaTransferCoordinator.retainedReconnectRetryCount == 1
                },
                timeout: TestConstants.longTimeout
            ))
            let bleMessageID = try #require(vm.privateMessages(for: blePeer).last?.id)
            let resolvedBLETransferID = try #require(
                vm.mediaTransferCoordinator.messageIDToTransferId[bleMessageID]
            )
            bleTransferID = resolvedBLETransferID
        }

        // 3. Seed active live voice burst (and iOS System PTT channel when available).
        let burstID = Data(repeating: 0xA7, count: VoiceBurstPacket.burstIDSize)
        let startPacket = try #require(
            VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))
        )
        vm.handleVoiceFramePayload(from: blePeer, payload: startPacket.encode(), timestamp: Date())
        #expect(vm.activeDirectVoiceTalker != nil)
        let liveBubble = try #require(
            vm.privateMessages(for: blePeer).first(where: { vm.liveVoiceCoordinator.isLiveVoiceMessage($0) })
        )
        let liveCaptureURL = try harness.voiceStore
            .incomingDirectory(subdirectory: "voicenotes/incoming")
            .appendingPathComponent("voice_live_\(burstID.hexEncodedString())_\(blePeer.id)_dm.aac")
        #expect(FileManager.default.fileExists(atPath: liveCaptureURL.path))
        #if os(iOS)
        harness.pttManager.joinChannel(
            SystemPTTChannelInfo(channelKey: "dm-\(blePeer.id)", displayName: "Alice", target: .privateChat(blePeer))
        )
        #expect(harness.pttManager.activeChannel != nil)
        #endif

        // 4. Seed pending legacy private media consents.
        vm.enqueueLegacyPrivateMediaConsent(
            for: blePeer,
            transferId: "legacy-xfer-1",
            messageID: "legacy-msg-1"
        ) { approved in
            consentDecisions.mutate { $0.append(approved) }
        }
        vm.enqueueLegacyPrivateMediaConsent(
            for: blePeer,
            transferId: "legacy-xfer-2",
            messageID: "legacy-msg-2"
        ) { approved in
            consentDecisions.mutate { $0.append(approved) }
        }
        #expect(vm.legacyPrivateMediaConsentRequest != nil)
        #expect(vm.pendingLegacyPrivateMediaConsents.count == 2)

        // 5. Seed inbox pins and mutes.
        _ = InboxPinnedChats.toggle(remoteFP)
        _ = InboxMutedChats.toggle(remoteFP)
        #expect(InboxPinnedChats.isPinned(remoteFP))
        #expect(InboxMutedChats.isMuted(remoteFP))
        #expect(harness.model.isMuted(for: harness.remoteDMNoisePeer))

        return (blossomTransferID, bleTransferID, liveBubble, liveCaptureURL, remoteFP)
    }

    private func seedLockedRestoreVoiceCapture(
        uiModel: ConversationUIModel,
        target: VoiceNoteTarget
    ) async -> (vm: VoiceRecordingViewModel, session: RestoreVoiceCaptureSession, handlerID: UUID) {
        let session = RestoreVoiceCaptureSession()
        let voiceVM = VoiceRecordingViewModel()
        voiceVM.sessionProvider = { session }
        let handlerID = UUID()
        uiModel.setVoiceCapturePanicHandler({ [weak voiceVM] in voiceVM?.panicWipe() }, id: handlerID)

        voiceVM.start(shouldShow: true, target: target, owner: "locked-mic")
        #expect(await TestHelpers.waitUntil(
            { if case .recording = voiceVM.state { return true }; return false },
            timeout: TestConstants.longTimeout
        ))
        voiceVM.lockRecording(owner: "locked-mic")
        #expect(voiceVM.isLockedRecording)
        return (voiceVM, session, handlerID)
    }

    #if os(iOS) && canImport(PushToTalk)
    private func seedSystemPTTRestoreCapture(
        on pttManager: SystemPTTChannelManager,
        uiModel: ConversationUIModel,
        channel: SystemPTTChannelInfo,
        endedCounter: RestoreCounterBox? = nil
    ) async -> (vm: VoiceRecordingViewModel, session: RestoreVoiceCaptureSession) {
        let session = RestoreVoiceCaptureSession()
        let voiceVM = VoiceRecordingViewModel()
        voiceVM.sessionProvider = { session }
        ContentView.bindSystemPTTCallbacks(on: pttManager, voiceRecordingVM: voiceVM, uiModel: uiModel)
        if let endedCounter {
            let wiredEnded = pttManager.onSystemTransmitEnded
            pttManager.onSystemTransmitEnded = {
                endedCounter.increment()
                wiredEnded?()
            }
        }
        pttManager.handleTransmitBegan(channelUUID: channel.channelUUID)
        pttManager.handleAudioSessionActivated()
        #expect(await TestHelpers.waitUntil(
            { if case .recording = voiceVM.state { return true }; return false },
            timeout: TestConstants.longTimeout
        ))
        #expect(voiceVM.holdOwner == AnyHashable(ContentView.SystemPTTOwner.channel))
        return (voiceVM, session)
    }

    private func resetSystemPTTRestoreCallbacks(on pttManager: SystemPTTChannelManager) {
        pttManager.onSystemTransmitBegan = nil
        pttManager.onSystemTransmitEnded = nil
        pttManager.onSystemTransmitCanceled = nil
        pttManager.leaveCurrentChannel(abortActiveCapture: true)
    }
    #endif

    @Test("reloadIdentityAfterRestore resets media transfers, live voice, legacy consents, notifications, and inbox pins/mutes on identity replacement")
    func reloadIdentityAfterRestoreClearsMediaVoiceConsentsNotificationsAndInboxPrefsOnIdentityChange() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            try await withIsolatedRestoreStandardPrefs {
                let harness = try makeRestoreCrossPersonaHarness(failBlossomOnCancel: false)
                let mutedNotificationCount = RestoreCounterBox()
                let mutedObserver = NotificationCenter.default.addObserver(
                    forName: InboxMutedChats.didChangeNotification,
                    object: nil,
                    queue: nil
                ) { _ in
                    mutedNotificationCount.increment()
                }
                defer {
                    NotificationCenter.default.removeObserver(mutedObserver)
                    harness.cleanup()
                }

                try await BlossomMediaCacheTestScope.$directoryOverride.withValue(harness.blossomCacheDir) {
                    defer { BlossomMediaService.clearEncryptedRemoteMediaCache() }
                    let blePeer = PeerID(str: "0102030405060708")
                    let consentDecisions = RestoreValueBox<[Bool]>([])
                    let seeded = try await seedCrossPersonaMediaVoiceAndPrefs(
                        in: harness,
                        blePeer: blePeer,
                        consentDecisions: consentDecisions
                    )

                    let uiModel = ConversationUIModel(
                        chatViewModel: harness.vm,
                        privateConversationModel: harness.model,
                        conversations: harness.conversations
                    )
                    let lockedCapture = await seedLockedRestoreVoiceCapture(
                        uiModel: uiModel,
                        target: .privateChat(harness.remoteDMNoisePeer)
                    )
                    defer { uiModel.setVoiceCapturePanicHandler(nil, id: lockedCapture.handlerID) }

                    let finalizingURL = harness.tempRoot.appendingPathComponent("finalizing-persona-a.m4a")
                    try Data("persona-a-voice-note".utf8).write(to: finalizingURL)
                    let finalizingSession = RestoreVoiceCaptureSession(
                        gateFinish: true,
                        finishResultURL: finalizingURL
                    )
                    defer { finalizingSession.completeFinish() }
                    let finalizingVM = VoiceRecordingViewModel()
                    var captureNow = Date()
                    finalizingVM.now = { captureNow }
                    finalizingVM.sessionProvider = { finalizingSession }
                    let finalizingHandlerID = UUID()
                    uiModel.setVoiceCapturePanicHandler(
                        { [weak finalizingVM] in finalizingVM?.panicWipe() },
                        id: finalizingHandlerID
                    )
                    defer { uiModel.setVoiceCapturePanicHandler(nil, id: finalizingHandlerID) }

                    finalizingVM.start(
                        shouldShow: true,
                        target: .privateChat(harness.remoteDMNoisePeer),
                        owner: "finalizing-mic"
                    )
                    #expect(await TestHelpers.waitUntil(
                        { if case .recording = finalizingVM.state { return true }; return false },
                        timeout: TestConstants.longTimeout
                    ))
                    captureNow = captureNow.addingTimeInterval(2)
                    finalizingVM.finish(owner: "finalizing-mic") { url, target in
                        uiModel.sendVoiceNote(at: url, target: target)
                    }
                    #expect(await TestHelpers.waitUntil(
                        { finalizingSession.finishStarted },
                        timeout: TestConstants.longTimeout
                    ))

                    #if os(iOS) && canImport(PushToTalk)
                    let pttChannel = try #require(harness.pttManager.activeChannel)
                    let systemTransmitEndedCount = RestoreCounterBox()
                    let pttCapture = await seedSystemPTTRestoreCapture(
                        on: harness.pttManager,
                        uiModel: uiModel,
                        channel: pttChannel,
                        endedCounter: systemTransmitEndedCount
                    )
                    defer { resetSystemPTTRestoreCallbacks(on: harness.pttManager) }
                    #endif

                    let postGenBefore = harness.postGen.current
                    let nearbyGenBefore = harness.nearbyGen.current
                    let settingsRevisionBefore = harness.model.settingsRevision
                    let mutedCountBefore = mutedNotificationCount.value

                    let identityB = try NostrIdentity.generate()
                    _ = try harness.idBridge.importNostrIdentity(identityB)
                    harness.model.reloadIdentityAfterRestore(previousNostrIdentity: harness.identityA)

                    let mockTransport = try #require(harness.vm.meshService as? MockTransport)
                    let bleTransferID = try #require(seeded.bleTransferID)
                    #expect(lockedCapture.session.panicCancelCount == 1)
                    #expect(lockedCapture.vm.state == .idle)
                    #expect(!lockedCapture.vm.isLockedRecording)
                    #expect(finalizingSession.panicCancelCount == 1)
                    #expect(finalizingVM.state == .idle)
                    #if os(iOS) && canImport(PushToTalk)
                    #expect(systemTransmitEndedCount.value == 0)
                    #expect(pttCapture.session.panicCancelCount == 1)
                    #expect(!pttCapture.session.finishStarted)
                    #expect(pttCapture.vm.state == .idle)
                    #expect(pttCapture.vm.holdOwner == nil)
                    #expect(!harness.pttManager.isSystemTransmitting)
                    #endif

                    finalizingSession.completeFinish()
                    #expect(await TestHelpers.waitUntil(
                        { finalizingSession.finishCompleted && !FileManager.default.fileExists(atPath: finalizingURL.path) },
                        timeout: TestConstants.longTimeout
                    ))
                    await Task.yield()

                    #expect(harness.vm.mediaTransferCoordinator.activeRemoteUploadCount == 0)
                    #expect(harness.blossomHarness.cancelledCount == 1)
                    #expect(harness.vm.mediaTransferCoordinator.retainedReconnectRetryCount == 0)
                    #expect(harness.vm.mediaTransferCoordinator.transferIdToMessageIDs.isEmpty)
                    #expect(harness.vm.mediaTransferCoordinator.messageIDToTransferId.isEmpty)
                    #expect(mockTransport.cancelledTransfers.contains(seeded.blossomTransferID))
                    #expect(mockTransport.cancelledTransfers.contains(bleTransferID))

                    // Resuming the suspended Blossom upload or authenticating the BLE peer must not transmit under Persona B.
                    harness.blossomHarness.resumeNext(urlString: "https://nostr.download/persona-a-secret.bin")
                    await Task.yield()
                    await Task.yield()
                    #expect(harness.conversations.conversationsByID.isEmpty)
                    #expect(mockTransport.sentPrivateMessages.isEmpty)
                    #expect(harness.sentNostrEvents.get().isEmpty)

                    harness.vm.mediaTransferCoordinator.peerDidAuthenticate(blePeer)
                    await Task.yield()
                    #expect(mockTransport.sentFileReceiptRetries.isEmpty)

                    #expect(harness.vm.activeDirectVoiceTalker == nil)
                    #expect(harness.vm.activePublicVoiceTalker == nil)
                    #expect(!harness.vm.liveVoiceCoordinator.isLiveVoiceMessage(seeded.liveBubble))
                    #expect(!FileManager.default.fileExists(atPath: seeded.liveCaptureURL.path))
                    #if os(iOS)
                    #expect(harness.pttManager.activeChannel == nil)
                    #endif

                    #expect(harness.vm.legacyPrivateMediaConsentRequest == nil)
                    #expect(harness.vm.pendingLegacyPrivateMediaConsents.isEmpty)
                    #expect(consentDecisions.get() == [false, false])

                    #expect(harness.pendingClearCount.value == 1)
                    #expect(harness.deliveredClearCount.value == 1)
                    #expect(!harness.postGen.isCurrent(postGenBefore))
                    #expect(!harness.nearbyGen.isCurrent(nearbyGenBefore))

                    #expect(InboxPinnedChats.pinnedKeys().isEmpty)
                    #expect(InboxMutedChats.mutedKeys().isEmpty)
                    #expect(!harness.model.isMuted(for: harness.remoteDMNoisePeer))
                    #expect(mutedNotificationCount.value > mutedCountBefore)
                    #expect(harness.model.settingsRevision > settingsRevisionBefore)
                    let synced = try #require(harness.syncedPayloads.get().last)
                    #expect(synced.mutedPubkeys.isEmpty)
                }
            }
        }
    }

    @Test("reloadIdentityAfterRestore preserves media transfers, live voice, legacy consents, notifications, and inbox pins/mutes on same-identity restore")
    func reloadIdentityAfterRestorePreservesMediaVoiceConsentsNotificationsAndInboxPrefsOnSameIdentity() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            try await withIsolatedRestoreStandardPrefs {
                let harness = try makeRestoreCrossPersonaHarness(failBlossomOnCancel: true)
                defer { harness.cleanup() }

                try await BlossomMediaCacheTestScope.$directoryOverride.withValue(harness.blossomCacheDir) {
                    defer { BlossomMediaService.clearEncryptedRemoteMediaCache() }
                    let blePeer = PeerID(str: "0102030405060708")
                    let consentDecisions = RestoreValueBox<[Bool]>([])
                    let seeded = try await seedCrossPersonaMediaVoiceAndPrefs(
                        in: harness,
                        blePeer: blePeer,
                        consentDecisions: consentDecisions
                    )

                    let uiModel = ConversationUIModel(
                        chatViewModel: harness.vm,
                        privateConversationModel: harness.model,
                        conversations: harness.conversations
                    )
                    let lockedCapture = await seedLockedRestoreVoiceCapture(
                        uiModel: uiModel,
                        target: .privateChat(harness.remoteDMNoisePeer)
                    )
                    defer { uiModel.setVoiceCapturePanicHandler(nil, id: lockedCapture.handlerID) }

                    #if os(iOS) && canImport(PushToTalk)
                    let pttChannel = try #require(harness.pttManager.activeChannel)
                    let pttCapture = await seedSystemPTTRestoreCapture(
                        on: harness.pttManager,
                        uiModel: uiModel,
                        channel: pttChannel
                    )
                    defer { resetSystemPTTRestoreCallbacks(on: harness.pttManager) }
                    #endif

                    let postGenBefore = harness.postGen.current
                    let nearbyGenBefore = harness.nearbyGen.current

                    // Same-identity re-import preserves all active capture and store states.
                    _ = try harness.idBridge.importNostrIdentity(
                        harness.identityA,
                        deviceSeed: Data(repeating: 0x44, count: 32)
                    )
                    harness.model.reloadIdentityAfterRestore(previousNostrIdentity: harness.identityA)

                    let mockTransport = try #require(harness.vm.meshService as? MockTransport)
                    #expect(harness.vm.mediaTransferCoordinator.activeRemoteUploadCount == 1)
                    #expect(harness.blossomHarness.cancelledCount == 0)
                    #expect(harness.vm.mediaTransferCoordinator.retainedReconnectRetryCount == 1)
                    #expect(mockTransport.cancelledTransfers.isEmpty)

                    #expect(harness.vm.activeDirectVoiceTalker != nil)
                    #expect(harness.vm.liveVoiceCoordinator.isLiveVoiceMessage(seeded.liveBubble))
                    #expect(FileManager.default.fileExists(atPath: seeded.liveCaptureURL.path))
                    #expect(lockedCapture.session.panicCancelCount == 0)
                    #expect(lockedCapture.vm.isLockedRecording)
                    #if os(iOS)
                    #expect(harness.pttManager.activeChannel != nil)
                    #endif
                    #if os(iOS) && canImport(PushToTalk)
                    #expect(pttCapture.session.panicCancelCount == 0)
                    #expect(harness.pttManager.isSystemTransmitting)
                    #expect(pttCapture.vm.holdOwner == AnyHashable(ContentView.SystemPTTOwner.channel))
                    #endif

                    #expect(harness.vm.legacyPrivateMediaConsentRequest != nil)
                    #expect(harness.vm.pendingLegacyPrivateMediaConsents.count == 2)
                    #expect(consentDecisions.get().isEmpty)

                    #expect(harness.pendingClearCount.value == 0)
                    #expect(harness.deliveredClearCount.value == 0)
                    #expect(harness.postGen.isCurrent(postGenBefore))
                    #expect(harness.nearbyGen.isCurrent(nearbyGenBefore))

                    #expect(InboxPinnedChats.isPinned(seeded.remoteFingerprint))
                    #expect(InboxMutedChats.isMuted(seeded.remoteFingerprint))
                    #expect(harness.model.isMuted(for: harness.remoteDMNoisePeer))
                    let synced = try #require(harness.syncedPayloads.get().last)
                    #expect(synced.mutedPubkeys == [harness.remotePeerNostr.publicKeyHex.lowercased()])

                    // Transient Keychain lock error when reading the restored identity must also preserve them.
                    if let mockKeychain = harness.keychain as? MockKeychain {
                        let uncachedBridge = NostrIdentityBridge(keychain: mockKeychain)
                        let lockedModel = PrivateConversationModel(
                            chatViewModel: harness.vm,
                            conversations: harness.conversations,
                            pushWakeupService: harness.pushService,
                            nostrIdentityBridge: uncachedBridge,
                            hasLinkedDevicesProvider: { false }
                        )
                        mockKeychain.simulatedGenericReadError = .deviceLocked
                        defer { mockKeychain.simulatedGenericReadError = nil }
                        lockedModel.reloadIdentityAfterRestore(previousNostrIdentity: harness.identityA)

                        #expect(harness.vm.mediaTransferCoordinator.activeRemoteUploadCount == 1)
                        #expect(harness.vm.mediaTransferCoordinator.retainedReconnectRetryCount == 1)
                        #expect(harness.vm.liveVoiceCoordinator.isLiveVoiceMessage(seeded.liveBubble))
                        #expect(harness.vm.legacyPrivateMediaConsentRequest != nil)
                        #expect(harness.pendingClearCount.value == 0)
                        #expect(InboxPinnedChats.isPinned(seeded.remoteFingerprint))
                        #expect(InboxMutedChats.isMuted(seeded.remoteFingerprint))
                        #expect(lockedCapture.session.panicCancelCount == 0)
                        #expect(lockedCapture.vm.isLockedRecording)
                        #if os(iOS) && canImport(PushToTalk)
                        #expect(pttCapture.session.panicCancelCount == 0)
                        #expect(harness.pttManager.isSystemTransmitting)
                        #endif
                    }

                    // Resuming the suspended Blossom upload after same-identity reload completes normally.
                    harness.blossomHarness.resumeNext(urlString: "https://nostr.download/same-identity-ok.bin")
                    let uploaded = await TestHelpers.waitUntil(
                        {
                            harness.vm.mediaTransferCoordinator.activeRemoteUploadCount == 0
                                && !harness.sentNostrEvents.get().isEmpty
                        },
                        timeout: TestConstants.longTimeout
                    )
                    #expect(uploaded)
                    let messages = harness.vm.privateMessages(for: harness.remoteDMNoisePeer)
                    #expect(messages.contains(where: { EncryptedRemoteMedia.parseMarker(from: $0.content) != nil }))
                }
            }
        }
    }

    @Test("reloadIdentityAfterRestore clears media transfers, live voice, legacy consents, notifications, and inbox pins/mutes on Noise static key change")
    func reloadIdentityAfterRestoreClearsMediaVoiceConsentsNotificationsAndInboxPrefsOnNoiseKeyChange() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            try await withIsolatedRestoreStandardPrefs {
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

                let harness = try makeRestoreCrossPersonaHarness(
                    keychain: keychain,
                    transport: ble,
                    failBlossomOnCancel: false
                )
                defer { harness.cleanup() }

                try await BlossomMediaCacheTestScope.$directoryOverride.withValue(harness.blossomCacheDir) {
                    defer { BlossomMediaService.clearEncryptedRemoteMediaCache() }
                    let blePeer = PeerID(str: "0102030405060708")
                    let consentDecisions = RestoreValueBox<[Bool]>([])
                    let seeded = try await seedCrossPersonaMediaVoiceAndPrefs(
                        in: harness,
                        blePeer: blePeer,
                        consentDecisions: consentDecisions,
                        seedBLEReconnectRetry: false
                    )

                    let postGenBefore = harness.postGen.current
                    let nearbyGenBefore = harness.nearbyGen.current
                    let initialSigningKey = try #require(keychain.getIdentityKey(forKey: "ed25519SigningKey"))
                    let noiseB = Curve25519.KeyAgreement.PrivateKey()

                    let previous = try IdentityRecoveryKit.restore(
                        payload: IdentityBackupPayload(
                            nickname: "persona-b",
                            noiseStaticPrivateKey: noiseB.rawRepresentation,
                            ed25519SigningPrivateKey: initialSigningKey,
                            nostrPrivateKey: harness.identityA.privateKey
                        ),
                        keychain: keychain,
                        idBridge: idBridge,
                        favorites: FavoritesPersistenceService(keychain: keychain),
                        groupStore: harness.vm.groupStore
                    )
                    harness.model.reloadIdentityAfterRestore(previousNostrIdentity: previous)

                    harness.blossomHarness.resumeNext(urlString: "https://nostr.download/noise-swap-cancelled.bin")
                    await Task.yield()
                    await Task.yield()

                    #expect(harness.vm.mediaTransferCoordinator.activeRemoteUploadCount == 0)
                    #expect(harness.blossomHarness.cancelledCount == 1)
                    #expect(harness.vm.mediaTransferCoordinator.transferIdToMessageIDs.isEmpty)
                    #expect(harness.vm.mediaTransferCoordinator.messageIDToTransferId.isEmpty)
                    #expect(harness.sentNostrEvents.get().isEmpty)
                    #expect(harness.vm.activeDirectVoiceTalker == nil)
                    #expect(!harness.vm.liveVoiceCoordinator.isLiveVoiceMessage(seeded.liveBubble))
                    #expect(!FileManager.default.fileExists(atPath: seeded.liveCaptureURL.path))
                    #if os(iOS)
                    #expect(harness.pttManager.activeChannel == nil)
                    #endif
                    #expect(harness.vm.legacyPrivateMediaConsentRequest == nil)
                    #expect(consentDecisions.get() == [false, false])
                    #expect(harness.pendingClearCount.value == 1)
                    #expect(harness.deliveredClearCount.value == 1)
                    #expect(!harness.postGen.isCurrent(postGenBefore))
                    #expect(!harness.nearbyGen.isCurrent(nearbyGenBefore))
                    #expect(InboxPinnedChats.pinnedKeys().isEmpty)
                    #expect(InboxMutedChats.mutedKeys().isEmpty)
                }
            }
        }
    }
}

private struct RestoreCrossPersonaHarness {
    let keychain: KeychainManagerProtocol
    let idBridge: NostrIdentityBridge
    let identityA: NostrIdentity
    let conversations: ConversationStore
    let storage: UserDefaults
    let suiteName: String
    let pushService: PushWakeupService
    let vm: ChatViewModel
    let model: PrivateConversationModel
    let blossomHarness: RestoreBlossomUploadHarness
    let blossomCacheDir: URL
    let tempRoot: URL
    let blossomSourceURL: URL
    let bleSourceURL: URL
    let voiceStore: BLEIncomingFileStore
    let remoteNoiseKey: Data
    let remoteDMNoisePeer: PeerID
    let remotePeerNostr: NostrIdentity
    let sentNostrEvents: RestoreValueBox<[NostrEvent]>
    let pendingClearCount: RestoreCounterBox
    let deliveredClearCount: RestoreCounterBox
    let postGen: NotificationPostGeneration
    let nearbyGen: NotificationPostGeneration
    let syncedPayloads: RestoreValueBox<[PushWakeupService.ExtensionBridgeSyncPayload]>
    #if os(iOS)
    let pttManager = SystemPTTChannelManager(isRuntimeAvailable: { true })
    #endif

    @MainActor
    func cleanup() {
        FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: remoteNoiseKey)
        vm.liveVoiceCoordinator.resetForPanic()
        vm.mediaTransferCoordinator.resetForPanic()
        storage.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempRoot)
    }
}

private final class RestoreCounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() {
        lock.withLock { count += 1 }
    }
}

private final class RestoreValueBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        self.storage = initial
    }

    func get() -> Value {
        lock.withLock { storage }
    }

    func mutate(_ transform: (inout Value) -> Void) {
        lock.withLock { transform(&storage) }
    }
}

private final class RestoreBlossomUploadHarness: @unchecked Sendable {
    typealias Continuation = CheckedContinuation<(Data, Int), Error>
    private let lock = NSLock()
    private let failOnCancel: Bool
    private var entries: [(id: UUID, continuation: Continuation)] = []
    private var started = 0
    private var cancelled = 0

    init(failOnCancel: Bool = true) {
        self.failOnCancel = failOnCancel
    }

    var startedCount: Int {
        lock.withLock { started }
    }

    var cancelledCount: Int {
        lock.withLock { cancelled }
    }

    func performRequest() async throws -> (Data, Int) {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                started += 1
                entries.append((id: id, continuation: continuation))
                lock.unlock()
            }
        } onCancel: {
            self.lock.lock()
            self.cancelled += 1
            if self.failOnCancel,
               let index = self.entries.firstIndex(where: { $0.id == id }) {
                let entry = self.entries.remove(at: index)
                self.lock.unlock()
                entry.continuation.resume(throwing: CancellationError())
            } else {
                self.lock.unlock()
            }
        }
    }

    func resumeNext(urlString: String) {
        lock.lock()
        guard !entries.isEmpty else {
            lock.unlock()
            return
        }
        let entry = entries.removeFirst()
        lock.unlock()
        let json = "{\"url\":\"\(urlString)\"}"
        entry.continuation.resume(returning: (Data(json.utf8), 200))
    }

    @MainActor
    func makeService(defaults: UserDefaults) -> BlossomMediaService {
        BlossomMediaService(
            defaults: defaults,
            dependencies: BlossomMediaDependencies(
                awaitTorReady: { true },
                isNetworkActivationAllowed: { true },
                performRequest: { _, _ in try await self.performRequest() },
                now: { Date() }
            )
        )
    }
}

@MainActor
private final class RestoreVoiceCaptureSession: VoiceCaptureSession {
    let isLive = false
    private let gateFinish: Bool
    private let finishResultURL: URL?
    private var finishContinuation: CheckedContinuation<Void, Never>?
    private var finishGateReleased = false
    private(set) var finishStarted = false
    private(set) var finishCompleted = false
    private(set) var panicCancelCount = 0

    init(gateFinish: Bool = false, finishResultURL: URL? = nil) {
        self.gateFinish = gateFinish
        self.finishResultURL = finishResultURL
    }

    func requestPermission() async -> Bool { true }

    func start() async throws {}

    func finish() async -> URL? {
        finishStarted = true
        if gateFinish, !finishGateReleased {
            await withCheckedContinuation { continuation in
                finishContinuation = continuation
            }
        }
        finishCompleted = true
        return finishResultURL
    }

    func cancel() async {}

    func panicCancelSynchronously() {
        panicCancelCount += 1
    }

    func completeFinish() {
        finishGateReleased = true
        let continuation = finishContinuation
        finishContinuation = nil
        continuation?.resume()
    }
}
