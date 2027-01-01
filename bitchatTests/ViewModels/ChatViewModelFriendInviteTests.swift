//
// ChatViewModelFriendInviteTests.swift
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

@Suite("ChatViewModel FriendInvite Tests")
@MainActor
struct ChatViewModelFriendInviteTests {

    private func makeViewModel(
        transport: MockTransport,
        idBridge: NostrIdentityBridge = NostrIdentityBridge(keychain: MockKeychainHelper()),
        nostrTransport: NostrTransport? = nil,
        nostrActivationAllowed: @escaping @MainActor () -> Bool = { true }
    ) -> (ChatViewModel, SecureIdentityStateManager) {
        let keychain = MockKeychain()
        let identityManager = SecureIdentityStateManager(keychain)
        let suiteName = "friend-invite-tests-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        let ud = UserDefaults(suiteName: "friend-invite-ud-\(UUID().uuidString)")!
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            transport: transport,
            locationManager: LocationChannelManager(storage: storage),
            userDefaults: ud,
            nostrTransport: nostrTransport,
            nostrActivationAllowed: nostrActivationAllowed,
            panicMediaWipe: {}
        )
        return (vm, identityManager)
    }

    /// A person who scanned the code and a stranger send the same message, so
    /// only the time since the code was on screen tells them apart.
    @Test("A favorite over the mesh from an unknown person starts Nostr only as an answer to a shown invite", arguments: [
        (secondsSinceInviteShown: TimeInterval?.none, startsNostr: false),
        (secondsSinceInviteShown: 60, startsNostr: true),
        (secondsSinceInviteShown: TransportConfig.ownInviteAnswerWindowSeconds + 1, startsNostr: false)
    ])
    func meshFavoriteFromUnknownPerson(secondsSinceInviteShown: TimeInterval?, startsNostr: Bool) async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let transport = MockTransport()
            let (vm, _) = makeViewModel(transport: transport)
            let bobNoise = NoiseEncryptionService(keychain: MockKeychain())
            let bobNostr = try NostrIdentity.generate()
            let bobNoiseKey = bobNoise.getStaticPublicKeyData()
            let bobID = PeerID(publicKey: bobNoiseKey)
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: bobNoiseKey)
            }

            if let secondsSinceInviteShown {
                vm.noteOwnInviteShown(at: Date().addingTimeInterval(-secondsSinceInviteShown))
            }

            // Bob starts the Noise session. The user does nothing.
            let myNoise = transport.mockNoiseService
            let myID = PeerID(publicKey: myNoise.getStaticPublicKeyData())
            let first = try bobNoise.initiateHandshake(with: myID)
            let second = try #require(try myNoise.processHandshakeMessage(from: bobID, message: first))
            let third = try #require(try bobNoise.processHandshakeMessage(from: myID, message: second))
            _ = try myNoise.processHandshakeMessage(from: bobID, message: third)

            let favorite = try #require(FriendInvite.makeSigned(
                nickname: "Bob",
                noisePublicKey: bobNoiseKey,
                signingPublicKey: bobNoise.getSigningPublicKeyData(),
                nostrIdentity: bobNostr
            )).favoriteAcceptancePayload(includeEd25519Binding: false)
            let message = try #require(PrivateMessagePacket(messageID: UUID().uuidString, content: favorite).encode())
            vm.didReceiveTransportEvent(.noisePayloadReceived(
                peerID: bobID, type: .privateMessage, payload: message, timestamp: Date()
            ))

            let record = FavoritesPersistenceService.shared.getFavoriteStatus(for: bobNoiseKey)
            #expect(record?.theyFavoritedUs == true)
            #expect(record?.peerNostrPublicKey == bobNostr.npub)
            #expect((vm.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: bobNoiseKey) != nil) == startsNostr)
            #expect(vm.shouldActivateHybridNostr(forRoutes: vm.computedDirectNostrRoutes()) == startsNostr)
        }
    }

    @Test("buildMyFriendInvite, acceptFriendInvite, and registerVerifiedFriendInviteIdentity enforce identity guards and pin keys")
    func friendInviteBuildAcceptAndRegister() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let remoteNoiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let remoteSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            let remoteNostr = try NostrIdentity.generate()
            let remoteInvite = try #require(FriendInvite.makeSigned(
                nickname: "RemoteAlice",
                noisePublicKey: remoteNoiseKey,
                signingPublicKey: remoteSigningKey,
                nostrIdentity: remoteNostr
            ))

            // 1. Valid own 32-byte keys -> buildMyFriendInvite succeeds and self-invite returns .cannotInviteSelf.
            let transport = MockTransport()
            let (vm, identityManager) = makeViewModel(transport: transport)
            vm.nickname = "LocalBob"

            let myInvite = try #require(vm.buildMyFriendInvite())
            #expect(myInvite.nickname == "LocalBob")
            #expect(myInvite.noisePublicKey == transport.noiseStaticPublicKeyData())
            #expect(myInvite.signingPublicKey == transport.noiseSigningPublicKeyData())

            let selfResult = vm.acceptFriendInvite(myInvite)
            if case .failure(.cannotInviteSelf) = selfResult {} else {
                Issue.record("Expected .failure(.cannotInviteSelf), got \(selfResult)")
            }

            // 2. Accepting a valid remote invite pins identity, records Nostr route & mapping, and opens DM.
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: remoteNoiseKey)
            }
            let acceptResult = vm.acceptFriendInvite(remoteInvite)
            guard case .success(let peerID) = acceptResult else {
                Issue.record("Expected .success, got \(acceptResult)")
                return
            }
            #expect(peerID == remoteInvite.stablePeerID)
            #expect(vm.selectedPrivateChatPeer == remoteInvite.stablePeerID)
            #expect(vm.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: remoteNoiseKey) == remoteNostr.publicKeyHex)
            #expect(vm.nostrKeyMapping[remoteInvite.stablePeerID] == remoteNostr.publicKeyHex)
            let pinned = identityManager.getCryptoIdentitiesByPeerIDPrefix(PeerID(str: String(remoteInvite.noiseFingerprint.prefix(16))))
            #expect(pinned.contains(where: { $0.fingerprint == remoteInvite.noiseFingerprint && $0.signingPublicKey == remoteSigningKey }))

            // 4. registerVerifiedFriendInviteIdentity registers a second verified invite without changing selection.
            let secondNoiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let secondSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            let secondNostr = try NostrIdentity.generate()
            let secondInvite = try #require(FriendInvite.makeSigned(
                nickname: "SecondCarol",
                noisePublicKey: secondNoiseKey,
                signingPublicKey: secondSigningKey,
                nostrIdentity: secondNostr
            ))
            vm.registerVerifiedFriendInviteIdentity(secondInvite)
            #expect(vm.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: secondNoiseKey) == secondNostr.publicKeyHex)
            #expect(vm.nostrKeyMapping[secondInvite.stablePeerID] == secondNostr.publicKeyHex)
        }
    }

    @Test("Direct Nostr media, group, and friend-invite egress helpers honor injected nostrActivationAllowed and queue offline invite acceptance")
    func directNostrEgressAndFriendInviteRespectActivationGates() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
            let localNostr = try #require(try idBridge.getCurrentNostrIdentity())
            let remoteNoiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let remoteSigningKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            let remoteNostr = try NostrIdentity.generate()
            let remoteInvite = try #require(FriendInvite.makeSigned(
                nickname: "GatedAlice",
                noisePublicKey: remoteNoiseKey,
                signingPublicKey: remoteSigningKey,
                nostrIdentity: remoteNostr
            ))
            let transport = MockTransport()
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: remoteNoiseKey)
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: transport.noiseStaticPublicKeyData())
            }

            var sentEvents = 0
            var capturedEvents: [NostrEvent] = []
            var confirmedSends = 0
            let nostrTransport = NostrTransport(
                keychain: MockKeychain(),
                idBridge: idBridge,
                dependencies: NostrTransport.Dependencies(
                    notificationCenter: NotificationCenter(),
                    loadFavorites: { FavoritesPersistenceService.shared.favorites },
                    favoriteStatusForNoiseKey: { FavoritesPersistenceService.shared.getFavoriteStatus(for: $0) },
                    favoriteStatusForPeerID: { FavoritesPersistenceService.shared.getFavoriteStatus(forPeerID: $0) },
                    currentIdentity: { localNostr },
                    registerPendingGiftWrap: { _ in },
                    sendEvent: { event in
                        capturedEvents.append(event)
                        sentEvents += 1
                    },
                    sendEventImmediately: { _, completion in
                        confirmedSends += 1
                        completion(true)
                    },
                    scheduleAfter: { _, _ in },
                    relayConnectivity: { Just(true).eraseToAnyPublisher() },
                    peerInteropStore: NostrPeerInteropStore()
                )
            )

            var allowNostr = false
            let (vm, _) = makeViewModel(
                transport: transport,
                idBridge: idBridge,
                nostrTransport: nostrTransport,
                nostrActivationAllowed: { allowNostr }
            )
            vm.nickname = "LocalBob"
            #expect(await TestHelpers.waitUntil({ nostrTransport.hasConnectedDMRelay }, timeout: TestConstants.settleTimeout))

            let groupPeerID = PeerID(groupID: Data(repeating: 0x55, count: 16))
            let member = GroupMember(
                fingerprint: remoteInvite.noiseFingerprint,
                signingKey: remoteSigningKey,
                nickname: "GatedAlice",
                nostrPubkeyHex: remoteNostr.publicKeyHex
            )

            // 1. Media Nostr identity helper checks injected `networkActivationAllowed && isNostrActivationAllowed()`.
            #expect(vm.currentNostrIdentityForMedia(to: groupPeerID) == nil)

            // 2. Group Nostr wrappers perform zero sends and report false while `allowNostr == false`.
            vm.sendGroupKeyUpdateViaNostr(Data([0x01, 0x02]), toPubkeyHex: remoteNostr.publicKeyHex)
            vm.sendGroupMessageViaNostr(Data([0x03, 0x04]), toPubkeyHex: remoteNostr.publicKeyHex)
            var confirmedMsgOutcome: Bool?
            vm.sendGroupMessageViaNostrConfirmed(Data([0x05]), toPubkeyHex: remoteNostr.publicKeyHex) {
                confirmedMsgOutcome = $0
            }
            var confirmedStateOutcome: Bool?
            vm.sendGroupStateViaNostrConfirmed(Data([0x06]), kind: .keyUpdate, to: member) {
                confirmedStateOutcome = $0
            }
            try? await Task.sleep(for: .milliseconds(30))
            #expect(sentEvents == 0)
            #expect(confirmedSends == 0)
            #expect(confirmedMsgOutcome == false)
            #expect(confirmedStateOutcome == false)

            // 3. Accepting a friend invite while Nostr is disallowed must NOT publish over Nostr,
            // and instead queues `[FAVORITED]` in FavoriteNotificationQueue until Nostr reopens.
            let acceptResult = vm.acceptFriendInvite(remoteInvite)
            if case .failure(let err) = acceptResult {
                Issue.record("Unexpected invite failure: \(err)")
            }
            try? await Task.sleep(for: .milliseconds(30))
            #expect(sentEvents == 0)
            #expect(confirmedSends == 0)

            // 4. Reopen Nostr activation: media helper succeeds, queued invite favorite flushes, and group Nostr sends work.
            allowNostr = true
            #expect(vm.currentNostrIdentityForMedia(to: groupPeerID) != nil)
            vm.setPanicRecoveryBlocked(true)
            #expect(vm.currentNostrIdentityForMedia(to: groupPeerID) == nil)
            vm.setPanicRecoveryBlocked(false)

            vm.messageRouter.retryUnconfirmedNostrMessages(onRelayReconnect: true)
            #expect(await TestHelpers.waitUntil({ sentEvents == 1 }, timeout: TestConstants.settleTimeout))

            // Verify the flushed Nostr event preserved the signed identity bundle so an inviter
            // who never met the acceptor over BLE can verify and register the acceptor's Noise key.
            let giftWrap = try #require(capturedEvents.first)
            let (content, senderPubkey, _) = try NostrProtocol.decryptPrivateMessage(
                giftWrap: giftWrap,
                recipientIdentity: remoteNostr
            )
            #expect(content.hasPrefix("bitchat1:"))
            let packetBytes = try #require(Base64URLCoding.decode(String(content.dropFirst("bitchat1:".count))))
            let packet = try #require(BitchatPacket.from(packetBytes))
            let noisePayload = try #require(NoisePayload.decode(packet.payload))
            let pm = try #require(PrivateMessagePacket.decode(from: noisePayload.data))
            let parsedBundle = FriendInvite.parseFavoriteAcceptancePayload(
                pm.content,
                expectedSenderPubkeyHex: senderPubkey,
                nickname: "LocalBob"
            )
            #expect(parsedBundle?.noisePublicKey == transport.noiseStaticPublicKeyData())
            #expect(parsedBundle?.signingPublicKey == transport.noiseSigningPublicKeyData())

            let inviterTransport = MockTransport()
            let (inviterVM, _) = makeViewModel(transport: inviterTransport)
            inviterVM.privateConversationCoordinator.handleFavoriteNotification(
                pm.content,
                from: PeerID(nostr_: localNostr.publicKeyHex),
                senderNickname: "LocalBob",
                senderNostrPubkeyHex: localNostr.publicKeyHex,
                isGeohashDM: false
            )
            #expect(inviterVM.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: transport.noiseStaticPublicKeyData()) == localNostr.publicKeyHex)

            var unlockedMsgOutcome: Bool?
            vm.sendGroupMessageViaNostrConfirmed(Data([0x07]), toPubkeyHex: remoteNostr.publicKeyHex) {
                unlockedMsgOutcome = $0
            }
            #expect(await TestHelpers.waitUntil({ confirmedSends == 1 && unlockedMsgOutcome == true }, timeout: TestConstants.settleTimeout))
        }
    }
}
