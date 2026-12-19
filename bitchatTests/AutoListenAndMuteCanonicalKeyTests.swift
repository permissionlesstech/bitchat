//
// AutoListenAndMuteCanonicalKeyTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

@Suite("Auto-Listen & Mute Canonical Key Tests", .serialized)
@MainActor
struct AutoListenAndMuteCanonicalKeyTests {

    private struct Harness {
        let model: PrivateConversationModel
        let vm: ChatViewModel
        let conversations: ConversationStore
        let transport: MockTransport
        let identityManager: SecureIdentityStateManagerProtocol
        let storageSuiteName: String
        let storage: UserDefaults

        func cleanup() {
            storage.removePersistentDomain(forName: storageSuiteName)
        }
    }

    private func makeHarness(useRealIdentityManager: Bool = false) -> Harness {
        let keychain = MockKeychain()
        let conversations = ConversationStore()
        let peerIdentityStore = PeerIdentityStore()
        let suiteName = "autolisten-mute-canonical-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        let locationManager = LocationChannelManager(storage: storage)
        let locationModel = LocationChannelsModel(manager: locationManager)
        let transport = MockTransport()
        let identityManager: SecureIdentityStateManagerProtocol = useRealIdentityManager
            ? SecureIdentityStateManager(keychain)
            : MockIdentityManager(keychain)
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: identityManager,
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
        return Harness(
            model: model,
            vm: vm,
            conversations: conversations,
            transport: transport,
            identityManager: identityManager,
            storageSuiteName: suiteName,
            storage: storage
        )
    }

    private func withIsolatedSharedDefaults<T>(
        _ body: () async throws -> T
    ) async rethrows -> T {
        let previousPolicies = UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey)
        let previousMuted = InboxMutedChats.mutedKeys()
        let previousPinned = InboxPinnedChats.pinnedKeys()
        let previousModes = NostrPeerInteropStore.shared.allModes()
        UserDefaults.standard.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
        InboxMutedChats.clear()
        InboxPinnedChats.clear()
        defer {
            InboxMutedChats.clear()
            for key in previousMuted {
                InboxMutedChats.toggle(key)
            }
            InboxPinnedChats.clear()
            for key in previousPinned {
                InboxPinnedChats.toggle(key)
            }
            NostrPeerInteropStore.shared.resetForPanic()
            for (pubkey, mode) in previousModes {
                NostrPeerInteropStore.shared.recordMode(mode, forPubkeyHex: pubkey)
            }
            if let previousPolicies {
                UserDefaults.standard.set(previousPolicies, forKey: PTTSettings.chatAutoListenPoliciesKey)
            } else {
                UserDefaults.standard.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
            }
        }
        return try await body()
    }

    private func establishNoiseHandshake(
        initiator: NoiseEncryptionService,
        responder: NoiseEncryptionService
    ) throws {
        let initiatorShort = PeerID(publicKey: initiator.getStaticPublicKeyData())
        let responderShort = PeerID(publicKey: responder.getStaticPublicKeyData())
        let msg1 = try initiator.initiateHandshake(with: responderShort)
        let msg2 = try #require(try responder.processHandshakeMessage(from: initiatorShort, message: msg1))
        let msg3 = try #require(try initiator.processHandshakeMessage(from: responderShort, message: msg2))
        _ = try responder.processHandshakeMessage(from: initiatorShort, message: msg3)
        #expect(initiator.hasEstablishedSession(with: responderShort))
        #expect(responder.hasEstablishedSession(with: initiatorShort))
    }

    @Test("Mute state canonicalizes across Noise-session-only BLE frames, offline 16-hex DMs, legacy aliases, and non-Noise prefixes")
    func muteCanonicalizesAcrossNoiseSessionOfflineStoresAndRejectsNonNoisePrefixes() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            try await withIsolatedSharedDefaults {
                let harness = makeHarness()
                defer { harness.cleanup() }

                // 1. Established Noise session without a BLEPeerRegistry announce entry (`getFingerprint == nil`,
                // `noisePublicKey != nil`): `.automatic` live-voice playback must still honor a mute stored under
                // the canonical fingerprint.
                let remoteNoise = NoiseEncryptionService(keychain: MockKeychain())
                try establishNoiseHandshake(initiator: remoteNoise, responder: harness.transport.mockNoiseService)
                let remoteNoiseKey = remoteNoise.getStaticPublicKeyData()
                let shortPeerID = PeerID(publicKey: remoteNoiseKey)
                let stablePeerID = PeerID(hexData: remoteNoiseKey)
                let fingerprint = remoteNoiseKey.sha256Fingerprint()

                #expect(harness.vm.getFingerprint(for: shortPeerID) == nil)
                #expect(harness.vm.noisePublicKey(for: shortPeerID) == remoteNoiseKey)

                harness.model.toggleMute(for: stablePeerID)
                #expect(InboxMutedChats.isMuted(fingerprint))
                #expect(harness.vm.isConversationMuted(for: shortPeerID))
                #expect(harness.vm.isConversationMutedForLiveVoice(shortPeerID))
                #expect(
                    !PTTSettings.shouldAutoPlayInbound(
                        isPublicMesh: false,
                        chatKey: harness.vm.autoListenPolicyKey(for: shortPeerID),
                        fallbackChatKeys: harness.vm.autoListenPolicyFallbackKeys(for: shortPeerID),
                        isChatMuted: harness.vm.isConversationMutedForLiveVoice(shortPeerID),
                        liveEnabled: true,
                        isSpeakerMuted: false
                    )
                )

                // 2. Offline 16-hex DM known via FavoritesPersistenceService (no live transport fingerprint):
                // muting on 16-hex stores canonical fingerprint, matches 64-hex, and unmuting clears legacy
                // 16-hex, 64-hex, and "noise:<64-hex>" mute aliases.
                let favKey = TestHelpers.generateRandomData(length: 32)
                defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: favKey) }
                let favShort = PeerID(publicKey: favKey)
                let favStable = PeerID(hexData: favKey)
                let favFP = favKey.sha256Fingerprint()
                FavoritesPersistenceService.shared.addFavorite(
                    peerNoisePublicKey: favKey,
                    peerNickname: "OfflineFav"
                )
                #expect(harness.vm.getFingerprint(for: favShort) == nil)

                harness.model.toggleMute(for: favShort)
                #expect(InboxMutedChats.isMuted(favFP))
                #expect(!InboxMutedChats.isMuted(favShort.id))
                #expect(harness.model.isMuted(for: favStable))

                // Seed legacy mute aliases and verify unmuting via 16-hex clears all of them.
                InboxMutedChats.toggle(favShort.id)
                InboxMutedChats.toggle(favStable.id)
                InboxMutedChats.toggle("noise:\(favStable.id)")
                harness.model.toggleMute(for: favShort)
                #expect(!harness.model.isMuted(for: favShort))
                #expect(!harness.model.isMuted(for: favStable))
                #expect(!InboxMutedChats.isMuted(favFP))
                #expect(!InboxMutedChats.isMuted(favShort.id))
                #expect(!InboxMutedChats.isMuted(favStable.id))
                #expect(!InboxMutedChats.isMuted("noise:\(favStable.id)"))

                // 3. Non-Noise prefixed 64-char PeerID (`mesh:<64-hex>`) on real BLEService must never inherit
                // a contact's mute via `PeerID.noiseKey` or `peerRegistry.fingerprint(for:)` (`toShort()`).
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
                        noisePublicKey: remoteNoiseKey,
                        signingPublicKey: nil,
                        isConnected: true,
                        now: Date()
                    )
                }
                let bleSuite = "autolisten-mute-ble-\(UUID().uuidString)"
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
                let nonNoisePrefixed = PeerID(str: "mesh:\(stablePeerID.id)")
                #expect(ble.getFingerprint(for: nonNoisePrefixed) == fingerprint)
                #expect(InboxMutedChats.isMuted(fingerprint))
                #expect(bleVM.canonicalMuteKey(for: nonNoisePrefixed) == nonNoisePrefixed.id)
                #expect(!bleVM.isConversationMuted(for: nonNoisePrefixed))
            }
        }
    }

    @Test("BLEPeerRegistry announce-only peers and legacy noise-prefixed 64-hex policies resolve and migrate to canonical fingerprint")
    func bleRegistryAnnounceOnlyAndLegacyNoisePrefixPoliciesResolveAndMigrate() async throws {
        await SharedStateTestGate.shared.withExclusiveAccess {
            await withIsolatedSharedDefaults {
                let noiseKey = TestHelpers.generateRandomData(length: 32)
                let shortPeerID = PeerID(publicKey: noiseKey)
                let stablePeerID = PeerID(hexData: noiseKey)
                let fingerprint = noiseKey.sha256Fingerprint()

                let bleKeychain = MockKeychain()
                let bleIDBridge = NostrIdentityBridge(keychain: bleKeychain)
                let bleIdentityManager = MockIdentityManager(bleKeychain)
                let ble = BLEService(
                    keychain: bleKeychain,
                    idBridge: bleIDBridge,
                    identityManager: bleIdentityManager,
                    initializeBluetoothManagers: false
                )
                // Verified announce in BLEPeerRegistry without an active Noise session, UnifiedPeerService
                // peerIndex row, favorite, route, or persisted cryptographic identity.
                _ = ble.peerRegistry.mutate {
                    $0.upsertVerifiedAnnounce(
                        peerID: shortPeerID,
                        nickname: "RegistryOnlyPeer",
                        noisePublicKey: noiseKey,
                        signingPublicKey: nil,
                        isConnected: false,
                        now: Date()
                    )
                }

                let bleSuite = "autolisten-registry-ble-\(UUID().uuidString)"
                let bleStorage = UserDefaults(suiteName: bleSuite) ?? .standard
                bleStorage.removePersistentDomain(forName: bleSuite)
                defer { bleStorage.removePersistentDomain(forName: bleSuite) }
                let bleConversations = ConversationStore()
                let bleVM = ChatViewModel(
                    keychain: bleKeychain,
                    idBridge: bleIDBridge,
                    identityManager: bleIdentityManager,
                    transport: ble,
                    conversations: bleConversations,
                    locationManager: LocationChannelManager(storage: bleStorage),
                    userDefaults: bleStorage,
                    panicMediaWipe: {}
                )
                let bleModel = PrivateConversationModel(
                    chatViewModel: bleVM,
                    conversations: bleConversations
                )

                // 1. Legacy 64-hex entry resolves on 16-hex lookup via BLEPeerRegistry Noise key and
                // migrates cleanly to the SHA-256 fingerprint on write.
                PTTSettings.setChatAutoListenPolicy(.never, for: stablePeerID.id)
                #expect(bleVM.noisePublicKey(for: shortPeerID) == noiseKey)
                #expect(bleVM.autoListenPolicyKey(for: shortPeerID) == fingerprint)
                #expect(bleVM.autoListenPolicyFallbackKeys(for: shortPeerID).contains(stablePeerID.id))
                #expect(bleModel.autoListenPolicy(for: shortPeerID) == .never)

                bleModel.setAutoListenPolicy(.always, for: shortPeerID)
                let migrated64 = UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey) as? [String: String]
                #expect(migrated64?[fingerprint] == PTTAutoListenPolicy.always.rawValue)
                #expect(migrated64?[stablePeerID.id] == nil)

                // 2. Legacy "noise:<64-hex>" entry resolves on both 16-hex and 64-hex lookups and is
                // removed when reset to .automatic.
                UserDefaults.standard.removeObject(forKey: PTTSettings.chatAutoListenPoliciesKey)
                let legacyPrefixedKey = "noise:\(stablePeerID.id)"
                PTTSettings.setChatAutoListenPolicy(.never, for: legacyPrefixedKey)
                #expect(bleVM.autoListenPolicyFallbackKeys(for: shortPeerID).contains(legacyPrefixedKey))
                #expect(bleVM.autoListenPolicyFallbackKeys(for: stablePeerID).contains(legacyPrefixedKey))
                #expect(bleModel.autoListenPolicy(for: shortPeerID) == .never)
                #expect(bleModel.autoListenPolicy(for: stablePeerID) == .never)

                bleModel.setAutoListenPolicy(.automatic, for: shortPeerID)
                #expect(UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey) == nil)
            }
        }
    }

    @Test("Invalid prefixed peer shapes stay isolated and colliding 16-hex short IDs do not cross-contaminate or erase each other")
    func strictEligibilityAndShortIDCollisionIsolation() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            await withIsolatedSharedDefaults {
                let harness = makeHarness(useRealIdentityManager: true)
                defer { harness.cleanup() }

                let noiseKeyA = TestHelpers.generateRandomData(length: 32)
                let fingerprintA = noiseKeyA.sha256Fingerprint()
                let shortPeerIDA = PeerID(publicKey: noiseKeyA)
                let stablePeerIDA = PeerID(hexData: noiseKeyA)

                // 1. Invalid shapes ("noise:<16-hex>", "0x<14-hex>", "0x<64-hex>") must never resolve
                // through transport fingerprints or produce fallback aliases.
                let invalidShapes = [
                    PeerID(str: "noise:\(shortPeerIDA.id)"),
                    PeerID(str: "0x" + String(shortPeerIDA.id.dropFirst(2))),
                    PeerID(str: "0x" + stablePeerIDA.id)
                ]
                for invalid in invalidShapes {
                    harness.transport.peerFingerprints[invalid] = fingerprintA
                    #expect(harness.vm.autoListenPolicyKey(for: invalid) == invalid.id)
                    #expect(harness.vm.autoListenPolicyFallbackKeys(for: invalid).isEmpty)
                    #expect(harness.vm.canonicalMuteKey(for: invalid) == invalid.id)
                }

                // 2. Colliding 16-hex short IDs: upsert two distinct Noise public keys sharing the same
                // 16-hex fingerprint prefix in SecureIdentityStateManager.
                var noiseKeyB = TestHelpers.generateRandomData(length: 32)
                while noiseKeyB == noiseKeyA {
                    noiseKeyB = TestHelpers.generateRandomData(length: 32)
                }
                let rawFPB = noiseKeyB.sha256Fingerprint()
                let collidingFPB = String(fingerprintA.prefix(16)) + String(rawFPB.dropFirst(16))
                harness.identityManager.upsertCryptographicIdentity(
                    fingerprint: fingerprintA,
                    noisePublicKey: noiseKeyA,
                    signingPublicKey: nil,
                    claimedNickname: "PeerA"
                )
                harness.identityManager.upsertCryptographicIdentity(
                    fingerprint: collidingFPB,
                    noisePublicKey: noiseKeyB,
                    signingPublicKey: nil,
                    claimedNickname: "PeerB"
                )
                #expect(harness.identityManager.getCryptoIdentitiesByPeerIDPrefix(shortPeerIDA).count == 2)

                // An unresolved policy stored under the ambiguous 16-hex short ID must remain isolated:
                // Peer A's 64-hex thread must not inherit it via fallback, and writing Peer A's policy
                // must not erase the short-ID entry.
                PTTSettings.setChatAutoListenPolicy(.always, for: shortPeerIDA.id)
                #expect(harness.vm.autoListenPolicyKey(for: shortPeerIDA) == shortPeerIDA.id)
                #expect(!harness.vm.autoListenPolicyFallbackKeys(for: stablePeerIDA).contains(shortPeerIDA.id))
                #expect(harness.model.autoListenPolicy(for: stablePeerIDA) == .automatic)

                harness.model.setAutoListenPolicy(.never, for: stablePeerIDA)
                let stored = UserDefaults.standard.dictionary(forKey: PTTSettings.chatAutoListenPoliciesKey) as? [String: String]
                #expect(stored?[fingerprintA] == PTTAutoListenPolicy.never.rawValue)
                #expect(stored?[shortPeerIDA.id] == PTTAutoListenPolicy.always.rawValue)
            }
        }
    }

    @Test("Deleting a linked account DM row keeps the contact's Noise chats, pin, favorite, and route")
    func deleteAccountDMRowKeepsBoundContact() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            try await withIsolatedSharedDefaults {
                let harness = makeHarness(useRealIdentityManager: true)
                defer { harness.cleanup() }

                let nostr = try NostrIdentity.generate()
                let account = PeerID(nostr_: nostr.publicKeyHex)
                let noiseKey = TestHelpers.generateRandomData(length: 32)
                let stable = PeerID(hexData: noiseKey)
                let short = PeerID(publicKey: noiseKey)
                let fingerprint = noiseKey.sha256Fingerprint()
                defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey) }

                FavoritesPersistenceService.shared.establishMutualFavorite(
                    peerNoisePublicKey: noiseKey,
                    peerNostrPublicKey: nostr.npub,
                    peerNickname: "Carol"
                )
                harness.vm.nostrPeerRouteStore.upsert(
                    noisePublicKey: noiseKey,
                    nostrPubkey: nostr.publicKeyHex,
                    nickname: "Carol"
                )
                harness.vm.registerNostrKeyMapping(nostr.publicKeyHex, for: account)
                NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: nostr.publicKeyHex)
                for peerID in [account, stable, short] {
                    _ = harness.conversations.append(
                        BitchatMessage(
                            id: "message-\(peerID.id)",
                            sender: "Carol",
                            content: "hello",
                            timestamp: Date(),
                            isRelay: false,
                            isPrivate: true,
                            senderPeerID: peerID
                        ),
                        to: .directPeer(peerID)
                    )
                }
                InboxPinnedChats.toggle(fingerprint)
                InboxMutedChats.toggle(fingerprint)

                harness.vm.deleteInboxConversation(peerID: account, pinKey: account.id, isGroup: false)

                #expect(harness.conversations.conversationsByID[.directPeer(account)] == nil)
                #expect(harness.conversations.conversationsByID[.directPeer(stable)]?.messages.count == 1)
                #expect(harness.conversations.conversationsByID[.directPeer(short)]?.messages.count == 1)
                #expect(InboxPinnedChats.isPinned(fingerprint))
                #expect(!InboxMutedChats.isMuted(fingerprint))
                #expect(FavoritesPersistenceService.shared.isFavorite(noiseKey))
                #expect(harness.vm.nostrPeerRouteStore.route(forFingerprint: fingerprint) != nil)

                // Deleting the contact row still removes the whole contact.
                harness.vm.deleteInboxConversation(peerID: stable, pinKey: fingerprint, isGroup: false)

                #expect(harness.conversations.conversationsByID[.directPeer(stable)] == nil)
                #expect(harness.conversations.conversationsByID[.directPeer(short)] == nil)
                #expect(!InboxPinnedChats.isPinned(fingerprint))
                #expect(!FavoritesPersistenceService.shared.isFavorite(noiseKey))
                #expect(harness.vm.nostrPeerRouteStore.route(forFingerprint: fingerprint) == nil)
            }
        }
    }

    @Test("deleteInboxConversation cleans up bound Noise policies and mutes for account DMs while preserving contacts on non-Noise prefixed IDs")
    func deleteInboxConversationCleansAccountDMBoundNoiseKeysAndProtectsNonNoisePrefixes() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            try await withIsolatedSharedDefaults {
                let harness = makeHarness(useRealIdentityManager: true)
                defer { harness.cleanup() }

                // 1. Unconsolidated account DM (`nostr_<16hex>`) bound via NostrPeerRouteStore:
                // deleting the account-DM row clears canonical fingerprint + legacy Noise policies and mute.
                let routeNostr = try NostrIdentity.generate()
                let routeAccountPeer = PeerID(nostr_: routeNostr.publicKeyHex)
                let routeNoiseKey = TestHelpers.generateRandomData(length: 32)
                let routeStable = PeerID(hexData: routeNoiseKey)
                let routeShort = PeerID(publicKey: routeNoiseKey)
                let routeFP = routeNoiseKey.sha256Fingerprint()

                harness.vm.registerNostrKeyMapping(routeNostr.publicKeyHex, for: routeAccountPeer)
                NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: routeNostr.publicKeyHex)
                harness.vm.nostrPeerRouteStore.upsert(
                    noisePublicKey: routeNoiseKey,
                    nostrPubkey: routeNostr.publicKeyHex,
                    nickname: "RouteCarol"
                )
                PTTSettings.setChatAutoListenPolicy(.never, for: routeFP)
                PTTSettings.setChatAutoListenPolicy(.never, for: routeStable.id)
                PTTSettings.setChatAutoListenPolicy(.never, for: "noise:\(routeStable.id)")
                PTTSettings.setChatAutoListenPolicy(.never, for: routeShort.id)
                InboxMutedChats.toggle(routeFP)
                InboxMutedChats.toggle("noise:\(routeStable.id)")

                harness.vm.deleteInboxConversation(peerID: routeAccountPeer, pinKey: routeAccountPeer.id, isGroup: false)
                #expect(PTTSettings.chatAutoListenPolicy(for: routeFP) == .automatic)
                #expect(PTTSettings.chatAutoListenPolicy(for: routeStable.id) == .automatic)
                #expect(PTTSettings.chatAutoListenPolicy(for: "noise:\(routeStable.id)") == .automatic)
                #expect(PTTSettings.chatAutoListenPolicy(for: routeShort.id) == .automatic)
                #expect(!InboxMutedChats.isMuted(routeFP))
                #expect(!InboxMutedChats.isMuted("noise:\(routeStable.id)"))

                // 2. Unconsolidated account DM (`nostr_<16hex>`) bound ONLY via a shared group member's
                // verified SignedNostrBinding (`accountDMNoiseKey(for:)`, with no favorite or route entry).
                let creatorNoise = Curve25519.KeyAgreement.PrivateKey()
                let creatorSigning = Curve25519.Signing.PrivateKey()
                let creatorFP = creatorNoise.publicKey.rawRepresentation.sha256Fingerprint()
                let creatorFull = PeerID(hexData: creatorNoise.publicKey.rawRepresentation)

                let aliceNoise = Curve25519.KeyAgreement.PrivateKey()
                let aliceSigning = Curve25519.Signing.PrivateKey()
                let aliceNoiseKey = aliceNoise.publicKey.rawRepresentation
                let aliceFP = aliceNoiseKey.sha256Fingerprint()
                let aliceStable = PeerID(hexData: aliceNoiseKey)
                let aliceShort = PeerID(publicKey: aliceNoiseKey)
                let aliceNostr = try NostrIdentity.generate()
                let aliceAccount = PeerID(nostr_: aliceNostr.publicKeyHex)

                harness.identityManager.upsertCryptographicIdentity(
                    fingerprint: creatorFP,
                    noisePublicKey: creatorNoise.publicKey.rawRepresentation,
                    signingPublicKey: creatorSigning.publicKey.rawRepresentation,
                    claimedNickname: "Creator"
                )
                harness.identityManager.upsertCryptographicIdentity(
                    fingerprint: aliceFP,
                    noisePublicKey: aliceNoiseKey,
                    signingPublicKey: aliceSigning.publicKey.rawRepresentation,
                    claimedNickname: "Alice"
                )

                let groupID = TestHelpers.generateRandomData(length: 16)
                let groupKey = TestHelpers.generateRandomData(length: 32)
                let group = BitchatGroup(
                    groupID: groupID,
                    name: "Ops",
                    epoch: 1,
                    members: [
                        GroupMember(fingerprint: creatorFP, signingKey: creatorSigning.publicKey.rawRepresentation, nickname: "Creator"),
                        GroupMember(fingerprint: aliceFP, signingKey: aliceSigning.publicKey.rawRepresentation, nickname: "Alice"),
                        GroupMember(fingerprint: harness.vm.myNoiseFingerprint(), signingKey: harness.vm.mySigningPublicKey(), nickname: "Me")
                    ],
                    creatorFingerprint: creatorFP
                )
                let inviteBytes = try #require(GroupStatePayload.makeSigned(
                    group: group,
                    key: groupKey,
                    sign: { try? creatorSigning.signature(for: $0) }
                )?.encode())
                harness.vm.groupCoordinator.handleGroupInvitePayload(from: creatorFull, payload: inviteBytes)

                let aliceBinding = try #require(GroupCrypto.makeSignedNostrBinding(
                    senderSigningKey: aliceSigning.publicKey.rawRepresentation,
                    nostrIdentity: aliceNostr,
                    signWithEd25519: { try? aliceSigning.signature(for: $0) }
                ))
                let aliceGroupMsg = try GroupCrypto.sealMessage(
                    content: "binding msg",
                    messageID: "alice-bind-delete-1",
                    senderNickname: "Alice",
                    senderSigningKey: aliceSigning.publicKey.rawRepresentation,
                    senderNostrBinding: aliceBinding,
                    timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
                    groupID: groupID,
                    epoch: 1,
                    key: groupKey,
                    sign: { try? aliceSigning.signature(for: $0) }
                )
                harness.vm.groupCoordinator.handleGroupMessagePayload(aliceGroupMsg, timestamp: Date())
                harness.vm.registerNostrKeyMapping(aliceNostr.publicKeyHex, for: aliceAccount)
                NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: aliceNostr.publicKeyHex)

                #expect(FavoritesPersistenceService.shared.noisePublicKey(forNostrPubkey: aliceNostr.publicKeyHex) == nil)
                #expect(harness.vm.nostrPeerRouteStore.route(forFingerprint: aliceFP) == nil)
                #expect(harness.vm.accountDMNoiseKey(for: aliceAccount) == aliceNoiseKey)

                PTTSettings.setChatAutoListenPolicy(.never, for: aliceFP)
                PTTSettings.setChatAutoListenPolicy(.never, for: "noise:\(aliceStable.id)")
                PTTSettings.setChatAutoListenPolicy(.never, for: aliceShort.id)
                InboxMutedChats.toggle(aliceFP)

                harness.vm.deleteInboxConversation(peerID: aliceAccount, pinKey: aliceAccount.id, isGroup: false)
                #expect(PTTSettings.chatAutoListenPolicy(for: aliceFP) == .automatic)
                #expect(PTTSettings.chatAutoListenPolicy(for: "noise:\(aliceStable.id)") == .automatic)
                #expect(PTTSettings.chatAutoListenPolicy(for: aliceShort.id) == .automatic)
                #expect(!InboxMutedChats.isMuted(aliceFP))

                // 3. Deleting a non-Noise prefixed 64-char PeerID (`mesh:<64-hex>`) on real BLEService
                // must NOT delete a real contact's favorite, mute, or auto-listen policy.
                let favNoiseKey = TestHelpers.generateRandomData(length: 32)
                defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: favNoiseKey) }
                let favShort = PeerID(publicKey: favNoiseKey)
                let favStable = PeerID(hexData: favNoiseKey)
                let favFP = favNoiseKey.sha256Fingerprint()
                FavoritesPersistenceService.shared.addFavorite(
                    peerNoisePublicKey: favNoiseKey,
                    peerNickname: "ProtectedFav"
                )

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
                        peerID: favShort,
                        nickname: "ProtectedFav",
                        noisePublicKey: favNoiseKey,
                        signingPublicKey: nil,
                        isConnected: true,
                        now: Date()
                    )
                }
                let bleSuite = "autolisten-delete-ble-\(UUID().uuidString)"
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
                PTTSettings.setChatAutoListenPolicy(.never, for: favFP)
                InboxMutedChats.toggle(favFP)

                let nonNoisePrefixed = PeerID(str: "mesh:\(favStable.id)")
                bleVM.deleteInboxConversation(peerID: nonNoisePrefixed, pinKey: nonNoisePrefixed.id, isGroup: false)

                #expect(FavoritesPersistenceService.shared.isFavorite(favNoiseKey))
                #expect(PTTSettings.chatAutoListenPolicy(for: favFP) == .never)
                #expect(InboxMutedChats.isMuted(favFP))
            }
        }
    }
}
