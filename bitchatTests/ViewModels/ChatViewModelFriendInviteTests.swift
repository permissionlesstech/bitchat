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
        keychain: MockKeychain = MockKeychain(),
        nostrTransport: NostrTransport? = nil,
        nostrActivationAllowed: @escaping @MainActor () -> Bool = { true }
    ) -> (ChatViewModel, SecureIdentityStateManager) {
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

    @Test("In Stealth Mode a favorite becomes mutual when its notice came before the star")
    func stealthNoticeBeforeTheStarMakesAMutualFavorite() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let noiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let nostr = try NostrIdentity.generate()
            let invite = try #require(FriendInvite.makeSigned(
                nickname: "StealthDave",
                noisePublicKey: noiseKey,
                signingPublicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                nostrIdentity: nostr
            ))
            let favorites = FavoritesPersistenceService.shared
            defer { favorites.clearFavoriteRelationship(peerNoisePublicKey: noiseKey) }
            let (vm, _) = makeViewModel(transport: MockTransport())
            PrivacyModeSettings.setMode(.stealth, in: vm.userDefaults, notificationCenter: NotificationCenter())

            vm.privateConversationCoordinator.handleFavoriteNotification(
                invite.favoriteAcceptancePayload(),
                from: PeerID(hexData: noiseKey),
                senderNickname: "StealthDave"
            )
            #expect(favorites.getFavoriteStatus(for: noiseKey) == nil)

            #expect(favorites.addFavorite(peerNoisePublicKey: noiseKey, peerNickname: "Dave"))
            let status = try #require(favorites.getFavoriteStatus(for: noiseKey))
            #expect(status.isMutual)
            #expect(status.peerNostrPublicKey == nostr.npub)
            #expect(status.peerNickname == "Dave")
        }
    }

    // MARK: - Invites accepted by both users

    /// What one device keeps across a restart: its keys, its identity cache
    /// and its privacy mode. Every view model in the test process writes to
    /// the one shared favorites store, so a device's record of its contact is
    /// the record under the contact's Noise key.
    @MainActor
    private struct Device {
        let transport = MockTransport()
        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let keychain = MockKeychain()
        let nickname: String
        let mode: PrivacyMode

        var noiseKey: Data { transport.noiseStaticPublicKeyData() }
        var signingKey: Data { transport.noiseSigningPublicKeyData() }
    }

    /// Starts the app on `device`. Starting it again is a restart.
    private func launch(_ device: Device) -> (ChatViewModel, SecureIdentityStateManager) {
        let (vm, identityManager) = makeViewModel(
            transport: device.transport,
            idBridge: device.idBridge,
            keychain: device.keychain
        )
        vm.nickname = device.nickname
        PrivacyModeSettings.setMode(device.mode, in: vm.userDefaults, notificationCenter: NotificationCenter())
        return (vm, identityManager)
    }

    /// Puts `peer` in mesh range of `device`: connected, and with the signing
    /// key that its Noise session authenticated.
    private func connect(_ peer: Device, to device: Device, identities: SecureIdentityStateManager) {
        device.transport.connectedPeers.insert(PeerID(hexData: peer.noiseKey))
        identities.bindAuthenticatedSigningPublicKey(
            peer.signingKey,
            fingerprint: peer.noiseKey.sha256Fingerprint()
        )
    }

    /// Delivers the sender's signed favorite notice as the mesh does: as a
    /// private message from the sender's Noise key, without the co-signature.
    private func deliverOverMesh(_ notice: FriendInvite, to receiver: ChatViewModel) {
        let now = Date()
        receiver.privateConversationCoordinator.handlePrivateMessage(BitchatMessage(
            id: UUID().uuidString,
            sender: notice.nickname,
            content: notice.favoriteAcceptancePayload(includeEd25519Binding: false),
            timestamp: now,
            isRelay: false,
            isPrivate: true,
            recipientNickname: receiver.nickname,
            senderPeerID: notice.stablePeerID,
            deliveryStatus: .delivered(to: receiver.nickname, at: now)
        ))
    }

    /// Delivers the notice as a NIP-17 account DM through the inbound pipeline.
    private func deliverOverNostr(
        _ notice: FriendInvite,
        from sender: NostrIdentity,
        to receiver: ChatViewModel
    ) async throws {
        let me = try #require(receiver.currentNostrIdentity())
        let content = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(
            content: notice.favoriteAcceptancePayload(),
            messageID: UUID().uuidString
        ))
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: content,
            recipientPubkey: me.publicKeyHex,
            senderIdentity: sender
        )
        await receiver.nostrCoordinator.inbound.processNostrMessage(giftWrap)
    }

    /// The first user accepts the second user's invite, then the second user
    /// accepts the first user's. After each step the acceptor's notice
    /// reaches the other device.
    private func acceptInvitesInTurn(
        firstMode: PrivacyMode,
        secondMode: PrivacyMode,
        overMesh: Bool,
        secondRestarts: Bool
    ) async throws {
        let first = Device(nickname: "First", mode: firstMode)
        let second = Device(nickname: "Second", mode: secondMode)
        let favorites = FavoritesPersistenceService.shared
        defer {
            favorites.clearFavoriteRelationship(peerNoisePublicKey: first.noiseKey)
            favorites.clearFavoriteRelationship(peerNoisePublicKey: second.noiseKey)
        }
        let (firstVM, firstIdentities) = launch(first)
        var (secondVM, secondIdentities) = launch(second)
        if overMesh {
            connect(second, to: first, identities: firstIdentities)
            connect(first, to: second, identities: secondIdentities)
        }
        let firstInvite = try #require(firstVM.buildMyFriendInvite())
        let secondInvite = try #require(secondVM.buildMyFriendInvite())
        let firstNostr = try #require(try first.idBridge.getCurrentNostrIdentity())
        let secondNostr = try #require(try second.idBridge.getCurrentNostrIdentity())
        func deliver(_ notice: FriendInvite, from sender: NostrIdentity, to receiver: ChatViewModel) async throws {
            if overMesh {
                deliverOverMesh(notice, to: receiver)
            } else {
                try await deliverOverNostr(notice, from: sender, to: receiver)
            }
        }

        guard case .success = firstVM.acceptFriendInvite(secondInvite) else {
            Issue.record("The first user could not accept the second user's invite")
            return
        }
        if overMesh {
            #expect(first.transport.sentFavoriteNotifications.contains {
                $0.peerID == secondInvite.stablePeerID && $0.isFavorite
            })
        }
        try await deliver(firstInvite, from: firstNostr, to: secondVM)

        // The second user has not added the first user yet.
        let beforeAccepting = favorites.getFavoriteStatus(for: first.noiseKey)
        if secondMode == .stealth {
            #expect(beforeAccepting == nil)
            #expect(secondVM.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: first.noiseKey) == nil)
        } else {
            #expect(beforeAccepting?.isFavorite == false)
            #expect(beforeAccepting?.theyFavoritedUs == true)
        }

        if secondRestarts {
            // A restart loses what the app held in memory. The old view model
            // can outlive this line, so empty what it holds as well.
            secondVM.privateConversationCoordinator.heldFavoriteNotices.removeAll()
            (secondVM, secondIdentities) = launch(second)
            if overMesh {
                connect(first, to: second, identities: secondIdentities)
            }
        }

        guard case .success = secondVM.acceptFriendInvite(firstInvite) else {
            Issue.record("The second user could not accept the first user's invite")
            return
        }
        try await deliver(secondInvite, from: secondNostr, to: firstVM)

        let exchange: Comment = "over \(overMesh ? "the mesh" : "Nostr"), \(secondRestarts ? "with" : "without") a restart"
        for (contactNoiseKey, contactNostr) in [(second.noiseKey, secondNostr), (first.noiseKey, firstNostr)] {
            let contact = try #require(favorites.getFavoriteStatus(for: contactNoiseKey), exchange)
            #expect(contact.isMutual, exchange)
            #expect(contact.peerNostrPublicKey == contactNostr.npub, exchange)
        }
        if overMesh {
            // Each device announced itself once: when its user accepted.
            #expect(first.transport.sentFavoriteNotifications.count == 1, exchange)
            #expect(second.transport.sentFavoriteNotifications.count == 1, exchange)
        }
    }

    @Test(
        "Two users who accept each other's invites are mutual contacts with each other's Nostr key",
        arguments: [PrivacyMode.stealth, .everyday], [PrivacyMode.stealth, .everyday]
    )
    func invitesAcceptedInTurnMakeBothUsersMutual(firstMode: PrivacyMode, secondMode: PrivacyMode) async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            for overMesh in [false, true] {
                for secondRestarts in [false, true] {
                    try await acceptInvitesInTurn(
                        firstMode: firstMode,
                        secondMode: secondMode,
                        overMesh: overMesh,
                        secondRestarts: secondRestarts
                    )
                }
            }
        }
    }

    @Test(
        "A favorite notice from someone the user never added gets no answer, and in Stealth Mode leaves no record",
        arguments: [PrivacyMode.stealth, .everyday]
    )
    func noticeFromAStrangerGetsNoAnswer(mode: PrivacyMode) async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let device = Device(nickname: "Local", mode: mode)
            let stranger = Device(nickname: "Stranger", mode: .everyday)
            let (vm, identities) = launch(device)
            let (strangerVM, _) = launch(stranger)
            let favorites = FavoritesPersistenceService.shared
            defer { favorites.clearFavoriteRelationship(peerNoisePublicKey: stranger.noiseKey) }
            // The stranger is in mesh range, so an answer would go out at once.
            connect(stranger, to: device, identities: identities)
            device.transport.connectedPeers.insert(PeerID(publicKey: stranger.noiseKey))
            let notice = try #require(strangerVM.buildMyFriendInvite())
            let strangerNostr = try #require(try stranger.idBridge.getCurrentNostrIdentity())

            deliverOverMesh(notice, to: vm)
            try await deliverOverNostr(notice, from: strangerNostr, to: vm)

            #expect(device.transport.sentFavoriteNotifications.isEmpty)
            let record = favorites.getFavoriteStatus(for: stranger.noiseKey)
            if mode == .stealth {
                #expect(record == nil)
                #expect(vm.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: stranger.noiseKey) == nil)
            } else {
                #expect(record?.isFavorite == false)
                #expect(record?.theyFavoritedUs == true)
            }
        }
    }

    @Test("In Stealth Mode a Nostr invite counts for a favorite in mesh range only when its own signing key signed it")
    func stealthNostrInviteForAMeshFavoriteNeedsItsOwnSignature() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let device = Device(nickname: "Local", mode: .stealth)
            let (vm, identities) = launch(device)
            let friendNoiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
            let friendSigning = Curve25519.Signing.PrivateKey()
            let friendNostr = try NostrIdentity.generate()
            let favorites = FavoritesPersistenceService.shared
            defer { favorites.clearFavoriteRelationship(peerNoisePublicKey: friendNoiseKey) }
            // A favorite met over the mesh only: it has no Nostr key here, and
            // its Noise session authenticated its signing key.
            #expect(favorites.addFavorite(peerNoisePublicKey: friendNoiseKey, peerNickname: "Friend"))
            identities.bindAuthenticatedSigningPublicKey(
                friendSigning.publicKey.rawRepresentation,
                fingerprint: friendNoiseKey.sha256Fingerprint()
            )

            // Anyone can sign an invite that names the favorite's Noise key:
            // with the favorite's signing key and no co-signature, or with
            // a signing key of their own.
            let impostorNostr = try NostrIdentity.generate()
            let impostorSigning = Curve25519.Signing.PrivateKey()
            let forgedInvites = [
                try #require(FriendInvite.makeSigned(
                    nickname: "Friend",
                    noisePublicKey: friendNoiseKey,
                    signingPublicKey: friendSigning.publicKey.rawRepresentation,
                    nostrIdentity: impostorNostr
                )),
                try #require(FriendInvite.makeSigned(
                    nickname: "Friend",
                    noisePublicKey: friendNoiseKey,
                    signingPublicKey: impostorSigning.publicKey.rawRepresentation,
                    nostrIdentity: impostorNostr,
                    signWithEd25519: { try? impostorSigning.signature(for: $0) }
                ))
            ]
            for forged in forgedInvites {
                try await deliverOverNostr(forged, from: impostorNostr, to: vm)

                let record = try #require(favorites.getFavoriteStatus(for: friendNoiseKey))
                #expect(!record.theyFavoritedUs)
                #expect(record.peerNostrPublicKey == nil)
                #expect(vm.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: friendNoiseKey) == nil)
                #expect(vm.privateConversationCoordinator.heldFavoriteNotices.isEmpty)
            }

            let genuine = try #require(FriendInvite.makeSigned(
                nickname: "Friend",
                noisePublicKey: friendNoiseKey,
                signingPublicKey: friendSigning.publicKey.rawRepresentation,
                nostrIdentity: friendNostr,
                signWithEd25519: { try? friendSigning.signature(for: $0) }
            ))
            try await deliverOverNostr(genuine, from: friendNostr, to: vm)

            let record = try #require(favorites.getFavoriteStatus(for: friendNoiseKey))
            #expect(record.isMutual)
            #expect(record.peerNostrPublicKey == friendNostr.npub)
        }
    }

    // MARK: - Held notices and a restored identity

    /// Puts identity keys in the device's keychain, where a restore looks for
    /// the identity it replaces. The mock transport keeps its own keys, so
    /// these stand for the identity that the device runs with.
    private func storeIdentityKeys(on device: Device) -> (noise: Data, signing: Data) {
        let noise = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let signing = Curve25519.Signing.PrivateKey().rawRepresentation
        #expect(device.keychain.saveIdentityKey(noise, forKey: "noiseStaticKey"))
        #expect(device.keychain.saveIdentityKey(signing, forKey: "ed25519SigningKey"))
        return (noise, signing)
    }

    /// The model whose reload the app runs right after a restore.
    private func makeConversationModel(for vm: ChatViewModel, on device: Device) -> PrivateConversationModel {
        PrivateConversationModel(
            chatViewModel: vm,
            conversations: vm.conversations,
            nostrIdentityBridge: device.idBridge,
            hasLinkedDevicesProvider: { false }
        )
    }

    /// Starts the app on `peer` and delivers its signed favorite notice to
    /// `device`. Returns the peer's Nostr identity.
    private func receiveFavoriteNotice(
        from peer: Device,
        on device: Device,
        vm: ChatViewModel,
        identities: SecureIdentityStateManager,
        overMesh: Bool
    ) async throws -> NostrIdentity {
        let (peerVM, _) = launch(peer)
        let notice = try #require(peerVM.buildMyFriendInvite())
        let peerNostr = try #require(try peer.idBridge.getCurrentNostrIdentity())
        if overMesh {
            connect(peer, to: device, identities: identities)
            deliverOverMesh(notice, to: vm)
        } else {
            try await deliverOverNostr(notice, from: peerNostr, to: vm)
        }
        return peerNostr
    }

    /// A contact as a backup lists it when the user added the person, for
    /// example through a crew invite, and the person has not favorited the
    /// user.
    private func oneSidedContact(
        _ peer: Device,
        nostr: NostrIdentity
    ) -> FavoritesPersistenceService.FavoriteRelationship {
        .init(
            peerNoisePublicKey: peer.noiseKey,
            peerNostrPublicKey: nostr.npub,
            peerNickname: peer.nickname,
            isFavorite: true,
            theyFavoritedUs: false,
            favoritedAt: Date(),
            lastUpdated: Date()
        )
    }

    @Test(
        "A favorite notice held in Stealth Mode is never applied to a contact of an identity restored later",
        arguments: [true, false], [true, false]
    )
    func heldNoticeIsNotAppliedToAContactOfARestoredIdentity(
        overMesh: Bool,
        userAddsBeforeReload: Bool
    ) async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let device = Device(nickname: "Local", mode: .stealth)
            let listed = Device(nickname: "Listed", mode: .everyday)
            let unlisted = Device(nickname: "Unlisted", mode: .everyday)
            let favorites = FavoritesPersistenceService.shared
            let previousDrafts = ComposerDraftStore.replaceAllForTesting()
            defer {
                favorites.clearFavoriteRelationship(peerNoisePublicKey: listed.noiseKey)
                favorites.clearFavoriteRelationship(peerNoisePublicKey: unlisted.noiseKey)
                // The reload of a replaced identity resets these for the whole process.
                _ = ComposerDraftStore.replaceAllForTesting(previousDrafts)
                InboxPinnedChats.clear()
                InboxMutedChats.clear()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }
            _ = storeIdentityKeys(on: device)
            let (vm, identities) = launch(device)
            let model = makeConversationModel(for: vm, on: device)
            // A notice from Nostr is handled in the same turn once these have loaded.
            #expect(await vm.waitForNostrBindingStores())

            // Two people favorite the identity that the device has now.
            let listedNostr = try await receiveFavoriteNotice(
                from: listed, on: device, vm: vm, identities: identities, overMesh: overMesh
            )
            let unlistedNostr = try await receiveFavoriteNotice(
                from: unlisted, on: device, vm: vm, identities: identities, overMesh: overMesh
            )
            #expect(favorites.getFavoriteStatus(for: listed.noiseKey) == nil)
            #expect(favorites.getFavoriteStatus(for: unlisted.noiseKey) == nil)
            #expect(
                vm.privateConversationCoordinator.heldFavoriteNotices.map(\.noiseKey)
                    == [listed.noiseKey, unlisted.noiseKey]
            )

            /// Neither person favorited the restored identity.
            @MainActor func expectNoConsentFromBefore(_ step: Comment) throws {
                let contact = try #require(favorites.getFavoriteStatus(for: listed.noiseKey), step)
                #expect(contact.isFavorite, step)
                #expect(!contact.theyFavoritedUs, step)
                #expect(favorites.getFavoriteStatus(for: unlisted.noiseKey)?.theyFavoritedUs != true, step)
                #expect(vm.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: listed.noiseKey) == nil, step)
                #expect(vm.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: unlisted.noiseKey) == nil, step)
                #expect(vm.privateConversationCoordinator.heldFavoriteNotices.isEmpty, step)
            }
            /// The user adds the second person too, as a crew link does.
            @MainActor func userAddsTheUnlistedPerson() throws {
                #expect(favorites.addFavorite(
                    peerNoisePublicKey: unlisted.noiseKey,
                    peerNostrPublicKey: unlistedNostr.npub,
                    peerNickname: unlisted.nickname
                ))
                #expect(favorites.getFavoriteStatus(for: unlisted.noiseKey)?.isFavorite == true)
            }

            // The user restores another identity. Its backup lists the first
            // person as a contact that the user added.
            var didReplaceIdentity = false
            let previousNostrIdentity = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: "Restored",
                    noiseStaticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                    ed25519SigningPrivateKey: Curve25519.Signing.PrivateKey().rawRepresentation,
                    nostrPrivateKey: try NostrIdentity.generate().privateKey,
                    favorites: [oneSidedContact(listed, nostr: listedNostr)]
                ),
                keychain: device.keychain,
                idBridge: device.idBridge,
                favorites: favorites,
                groupStore: vm.groupStore,
                onDidReplaceIdentity: { didReplaceIdentity = $0 }
            )
            #expect(didReplaceIdentity)
            try expectNoConsentFromBefore("after the restore")

            // A favorites notification that reaches the app late.
            NotificationCenter.default.post(name: .favoriteStatusChanged, object: nil)
            try expectNoConsentFromBefore("after a late favorites notification")

            if userAddsBeforeReload {
                try userAddsTheUnlistedPerson()
                try expectNoConsentFromBefore("after the user added a contact before the reload")
            }
            model.reloadIdentityAfterRestore(
                previousNostrIdentity: previousNostrIdentity,
                didReplaceIdentity: didReplaceIdentity
            )
            try expectNoConsentFromBefore("after the app reloaded the identity")

            if !userAddsBeforeReload {
                try userAddsTheUnlistedPerson()
                try expectNoConsentFromBefore("after the user added a contact")
            }
        }
    }

    @Test("A favorite notice held in Stealth Mode still counts after a backup of the same identity is restored")
    func heldNoticeStillCountsAfterTheSameIdentityIsRestored() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let device = Device(nickname: "Local", mode: .stealth)
            let listed = Device(nickname: "Listed", mode: .everyday)
            let unlisted = Device(nickname: "Unlisted", mode: .everyday)
            let favorites = FavoritesPersistenceService.shared
            defer {
                favorites.clearFavoriteRelationship(peerNoisePublicKey: listed.noiseKey)
                favorites.clearFavoriteRelationship(peerNoisePublicKey: unlisted.noiseKey)
            }
            let keys = storeIdentityKeys(on: device)
            let (vm, identities) = launch(device)
            let model = makeConversationModel(for: vm, on: device)
            let ownNostr = try #require(try device.idBridge.getCurrentNostrIdentity())
            // A notice from Nostr is handled in the same turn once these have loaded.
            #expect(await vm.waitForNostrBindingStores())

            // One notice comes over Nostr and one over the mesh.
            let listedNostr = try await receiveFavoriteNotice(
                from: listed, on: device, vm: vm, identities: identities, overMesh: false
            )
            _ = try await receiveFavoriteNotice(
                from: unlisted, on: device, vm: vm, identities: identities, overMesh: true
            )
            #expect(
                vm.privateConversationCoordinator.heldFavoriteNotices.map(\.noiseKey)
                    == [listed.noiseKey, unlisted.noiseKey]
            )

            // The user restores a backup of the identity that the device has.
            var didReplaceIdentity = true
            let previousNostrIdentity = try IdentityRecoveryKit.restore(
                payload: IdentityBackupPayload(
                    nickname: device.nickname,
                    noiseStaticPrivateKey: keys.noise,
                    ed25519SigningPrivateKey: keys.signing,
                    nostrPrivateKey: ownNostr.privateKey,
                    nostrDeviceSeed: device.idBridge.exportDeviceSeedIfPresent(),
                    favorites: [oneSidedContact(listed, nostr: listedNostr)]
                ),
                keychain: device.keychain,
                idBridge: device.idBridge,
                favorites: favorites,
                groupStore: vm.groupStore,
                onDidReplaceIdentity: { didReplaceIdentity = $0 }
            )
            #expect(!didReplaceIdentity)
            model.reloadIdentityAfterRestore(
                previousNostrIdentity: previousNostrIdentity,
                didReplaceIdentity: didReplaceIdentity
            )

            // The backup lists the first person as the user's contact, and
            // that person favorited this identity.
            let listedContact = try #require(favorites.getFavoriteStatus(for: listed.noiseKey))
            #expect(listedContact.isMutual)
            #expect(listedContact.peerNostrPublicKey == listedNostr.npub)

            // The other notice waits until the user adds its sender.
            #expect(vm.privateConversationCoordinator.heldFavoriteNotices.map(\.noiseKey) == [unlisted.noiseKey])
            #expect(favorites.addFavorite(peerNoisePublicKey: unlisted.noiseKey, peerNickname: unlisted.nickname))
            #expect(favorites.getFavoriteStatus(for: unlisted.noiseKey)?.isMutual == true)
            #expect(vm.privateConversationCoordinator.heldFavoriteNotices.isEmpty)
        }
    }

    // MARK: - Held notices that are taken back, or whose sender is blocked

    /// Delivers `[UNFAVORITED]` as the app sends it over Nostr: an account
    /// DM that names the sender's npub and carries no signature of its own.
    private func deliverUnfavoriteOverNostr(from sender: NostrIdentity, to receiver: ChatViewModel) async throws {
        let me = try #require(receiver.currentNostrIdentity())
        let content = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(
            content: "[UNFAVORITED]:\(sender.npub)",
            messageID: UUID().uuidString
        ))
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: content,
            recipientPubkey: me.publicKeyHex,
            senderIdentity: sender
        )
        await receiver.nostrCoordinator.inbound.processNostrMessage(giftWrap)
    }

    /// The Noise keys of the notices that `vm` holds, oldest first.
    private func heldNoticeKeys(_ vm: ChatViewModel) -> [Data] {
        vm.privateConversationCoordinator.heldFavoriteNotices.map(\.noiseKey)
    }

    /// The user adds `peer` without the peer's consent, as a crew link does.
    private func addAsACrewLinkDoes(_ peer: Device, nostr: NostrIdentity) {
        #expect(FavoritesPersistenceService.shared.addFavorite(
            peerNoisePublicKey: peer.noiseKey,
            peerNostrPublicKey: nostr.npub,
            peerNickname: peer.nickname
        ))
    }

    @Test("In Stealth Mode a favorite notice from the mesh does not count after its sender took it back over Nostr")
    func heldMeshNoticeIsTakenBackOverNostrByItsSender() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let device = Device(nickname: "Local", mode: .stealth)
            let sender = Device(nickname: "Sender", mode: .everyday)
            let favorites = FavoritesPersistenceService.shared
            defer { favorites.clearFavoriteRelationship(peerNoisePublicKey: sender.noiseKey) }
            let (vm, identities) = launch(device)
            // A notice from Nostr is handled in the same turn once these have loaded.
            #expect(await vm.waitForNostrBindingStores())

            let senderNostr = try await receiveFavoriteNotice(
                from: sender, on: device, vm: vm, identities: identities, overMesh: true
            )
            #expect(heldNoticeKeys(vm) == [sender.noiseKey])
            // Nothing on the device ties the sender's Nostr key to its Noise key.
            #expect(favorites.getFavoriteStatus(for: sender.noiseKey) == nil)
            #expect(vm.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: sender.noiseKey) == nil)

            try await deliverUnfavoriteOverNostr(from: senderNostr, to: vm)
            #expect(heldNoticeKeys(vm).isEmpty)

            addAsACrewLinkDoes(sender, nostr: senderNostr)
            let contact = try #require(favorites.getFavoriteStatus(for: sender.noiseKey))
            #expect(contact.isFavorite)
            #expect(!contact.theyFavoritedUs)
            #expect(vm.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: sender.noiseKey) == nil)
        }
    }

    @Test("A favorite notice held from the mesh is not taken back by a Nostr key that its sender did not sign with")
    func heldMeshNoticeIsNotTakenBackByAnotherNostrKey() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let device = Device(nickname: "Local", mode: .stealth)
            let sender = Device(nickname: "Sender", mode: .everyday)
            let impostor = Device(nickname: "Impostor", mode: .everyday)
            let favorites = FavoritesPersistenceService.shared
            defer {
                favorites.clearFavoriteRelationship(peerNoisePublicKey: sender.noiseKey)
                favorites.clearFavoriteRelationship(peerNoisePublicKey: impostor.noiseKey)
            }
            let (vm, identities) = launch(device)
            #expect(await vm.waitForNostrBindingStores())
            let senderNostr = try await receiveFavoriteNotice(
                from: sender, on: device, vm: vm, identities: identities, overMesh: true
            )
            #expect(heldNoticeKeys(vm) == [sender.noiseKey])

            // A stranger who knows the user's npub.
            try await deliverUnfavoriteOverNostr(from: try NostrIdentity.generate(), to: vm)
            #expect(heldNoticeKeys(vm) == [sender.noiseKey])

            // Someone in mesh range signs the sender's Noise key with a Nostr
            // key of their own. Anyone can do that. They send it in their own
            // notice, and then take a favorite back with that Nostr key.
            let impostorNostr = try NostrIdentity.generate()
            let forged = try #require(FriendInvite.makeSigned(
                nickname: impostor.nickname,
                noisePublicKey: sender.noiseKey,
                signingPublicKey: sender.signingKey,
                nostrIdentity: impostorNostr
            ))
            connect(impostor, to: device, identities: identities)
            let now = Date()
            vm.privateConversationCoordinator.handlePrivateMessage(BitchatMessage(
                id: UUID().uuidString,
                sender: impostor.nickname,
                content: forged.favoriteAcceptancePayload(includeEd25519Binding: false),
                timestamp: now,
                isRelay: false,
                isPrivate: true,
                recipientNickname: vm.nickname,
                senderPeerID: PeerID(hexData: impostor.noiseKey),
                deliveryStatus: .delivered(to: vm.nickname, at: now)
            ))
            #expect(heldNoticeKeys(vm) == [sender.noiseKey, impostor.noiseKey])
            try await deliverUnfavoriteOverNostr(from: impostorNostr, to: vm)
            #expect(heldNoticeKeys(vm) == [sender.noiseKey, impostor.noiseKey])

            // The sender's own notice still counts.
            addAsACrewLinkDoes(sender, nostr: senderNostr)
            let contact = try #require(favorites.getFavoriteStatus(for: sender.noiseKey))
            #expect(contact.isMutual)
            #expect(contact.peerNostrPublicKey == senderNostr.npub)
        }
    }

    /// How a person in mesh range tells the user their new Nostr key.
    enum NewerNostrKey: CaseIterable, Sendable {
        case favoriteNotice, routeExchange
    }

    @Test(
        "A favorite notice held in Stealth Mode does not put its Nostr key in place of a newer one",
        arguments: NewerNostrKey.allCases
    )
    func heldNoticeDoesNotReplaceANewerNostrKey(newerKeyCameIn: NewerNostrKey) async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let device = Device(nickname: "Local", mode: .stealth)
            let sender = Device(nickname: "Sender", mode: .everyday)
            let favorites = FavoritesPersistenceService.shared
            defer { favorites.clearFavoriteRelationship(peerNoisePublicKey: sender.noiseKey) }
            let (vm, identities) = launch(device)
            #expect(await vm.waitForNostrBindingStores())
            let earlierNostr = try await receiveFavoriteNotice(
                from: sender, on: device, vm: vm, identities: identities, overMesh: true
            )
            #expect(heldNoticeKeys(vm) == [sender.noiseKey])

            // The user leaves Stealth Mode, and the sender has a new Nostr key.
            PrivacyModeSettings.setMode(.everyday, in: vm.userDefaults, notificationCenter: NotificationCenter())
            let newerNostr = try NostrIdentity.generate()
            let newer = try #require(FriendInvite.makeSigned(
                nickname: sender.nickname,
                noisePublicKey: sender.noiseKey,
                signingPublicKey: sender.signingKey,
                nostrIdentity: newerNostr
            ))
            switch newerKeyCameIn {
            case .favoriteNotice:
                deliverOverMesh(newer, to: vm)
            case .routeExchange:
                // The app takes a route from a person it already has one for.
                vm.storeNostrPeerRoute(
                    noiseKey: sender.noiseKey,
                    nostrPubkey: earlierNostr.npub,
                    nickname: sender.nickname,
                    authenticatedOverNoise: true
                )
                vm.privateConversationCoordinator.handleNostrRouteExchangePayload(
                    from: newer.stablePeerID,
                    payload: Data(newer.favoriteAcceptancePayload(includeEd25519Binding: false).utf8)
                )
            }
            #expect(vm.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: sender.noiseKey) == newerNostr.publicKeyHex)

            addAsACrewLinkDoes(sender, nostr: newerNostr)
            #expect(heldNoticeKeys(vm).isEmpty)
            let contact = try #require(favorites.getFavoriteStatus(for: sender.noiseKey))
            #expect(contact.isMutual)
            #expect(contact.peerNostrPublicKey == newerNostr.npub)
            #expect(vm.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: sender.noiseKey) == newerNostr.publicKeyHex)
        }
    }

    @Test("A favorite notice held from the mesh is taken back over Nostr with the newer key its sender sent since")
    func heldNoticeIsTakenBackWithTheNewerNostrKey() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let device = Device(nickname: "Local", mode: .stealth)
            let sender = Device(nickname: "Sender", mode: .everyday)
            let favorites = FavoritesPersistenceService.shared
            defer { favorites.clearFavoriteRelationship(peerNoisePublicKey: sender.noiseKey) }
            let (vm, identities) = launch(device)
            #expect(await vm.waitForNostrBindingStores())
            let earlierNostr = try await receiveFavoriteNotice(
                from: sender, on: device, vm: vm, identities: identities, overMesh: true
            )
            PrivacyModeSettings.setMode(.everyday, in: vm.userDefaults, notificationCenter: NotificationCenter())
            vm.storeNostrPeerRoute(
                noiseKey: sender.noiseKey,
                nostrPubkey: earlierNostr.npub,
                nickname: sender.nickname,
                authenticatedOverNoise: true
            )
            let newerNostr = try NostrIdentity.generate()
            let newer = try #require(FriendInvite.makeSigned(
                nickname: sender.nickname,
                noisePublicKey: sender.noiseKey,
                signingPublicKey: sender.signingKey,
                nostrIdentity: newerNostr
            ))
            vm.privateConversationCoordinator.handleNostrRouteExchangePayload(
                from: newer.stablePeerID,
                payload: Data(newer.favoriteAcceptancePayload(includeEd25519Binding: false).utf8)
            )
            #expect(heldNoticeKeys(vm) == [sender.noiseKey])

            try await deliverUnfavoriteOverNostr(from: newerNostr, to: vm)
            #expect(heldNoticeKeys(vm).isEmpty)
        }
    }

    /// The ways in which the user blocks someone, and unblocks them again.
    enum BlockAction: CaseIterable, CustomTestStringConvertible {
        /// The people list or a message row: by the peer's Noise identity.
        case meshPeer
        /// What `/block <name>` does once it found the peer.
        case blockCommand
        /// A `nostr_` thread or a location-channel participant: by Nostr key.
        case nostrSender
        /// What `/block <name>` does for a participant known by Nostr key.
        case blockCommandForNostrKey
        /// Home Feed, Place Feed, a thread or an author's profile.
        case feedAuthor

        var testDescription: String {
            switch self {
            case .meshPeer: "from the people list"
            case .blockCommand: "with /block"
            case .nostrSender: "from a Nostr thread"
            case .blockCommandForNostrKey: "with /block, by Nostr key"
            case .feedAuthor: "from a feed"
            }
        }
    }

    @Test(
        "A favorite notice held in Stealth Mode does not count after the user blocked its sender, also once unblocked",
        arguments: BlockAction.allCases, [true, false]
    )
    func heldNoticeIsDroppedWhenItsSenderIsBlocked(action: BlockAction, overMesh: Bool) async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let device = Device(nickname: "Local", mode: .stealth)
            let blocked = Device(nickname: "Blocked", mode: .everyday)
            let bystander = Device(nickname: "Bystander", mode: .everyday)
            let favorites = FavoritesPersistenceService.shared
            defer {
                favorites.clearFavoriteRelationship(peerNoisePublicKey: blocked.noiseKey)
                favorites.clearFavoriteRelationship(peerNoisePublicKey: bystander.noiseKey)
            }
            let (vm, identities) = launch(device)
            let feeds = LocalWebOfTrustService(identityManager: identities)
            #expect(await vm.waitForNostrBindingStores())
            let blockedNostr = try await receiveFavoriteNotice(
                from: blocked, on: device, vm: vm, identities: identities, overMesh: overMesh
            )
            let bystanderNostr = try await receiveFavoriteNotice(
                from: bystander, on: device, vm: vm, identities: identities, overMesh: overMesh
            )
            #expect(heldNoticeKeys(vm) == [blocked.noiseKey, bystander.noiseKey])

            let peerID = PeerID(hexData: blocked.noiseKey)
            let nostrKey = blockedNostr.publicKeyHex
            switch action {
            case .meshPeer:
                vm.blockMeshPeer(peerID: peerID, displayName: blocked.nickname)
            case .blockCommand:
                #expect(vm.blockUser(peerID, nickname: blocked.nickname) != nil)
            case .nostrSender:
                vm.blockGeohashUser(pubkeyHexLowercased: nostrKey, displayName: blocked.nickname)
            case .blockCommandForNostrKey:
                identities.setNostrBlocked(nostrKey, isBlocked: true)
                vm.geohashBlockListDidChange()
            case .feedAuthor:
                feeds.blockNostrAuthor(nostrKey)
            }
            if action == .feedAuthor {
                // A block from a feed reaches the app through a notification.
                #expect(await TestHelpers.waitUntil { heldNoticeKeys(vm) == [bystander.noiseKey] })
            } else {
                #expect(heldNoticeKeys(vm) == [bystander.noiseKey])
            }
            // The notice was all that tied the two keys of this person
            // together. Direct messages from the Nostr key are refused too.
            #expect(identities.isNostrBlocked(pubkeyHexLowercased: nostrKey))
            #expect(!identities.isNostrBlocked(pubkeyHexLowercased: bystanderNostr.publicKeyHex))

            switch action {
            case .meshPeer:
                vm.unblockMeshPeer(peerID: peerID, displayName: blocked.nickname)
            case .blockCommand:
                #expect(vm.unblockUser(peerID, fingerprint: blocked.noiseKey.sha256Fingerprint()))
            case .nostrSender:
                vm.unblockGeohashUser(pubkeyHexLowercased: nostrKey, displayName: blocked.nickname)
            case .blockCommandForNostrKey:
                identities.setNostrBlocked(nostrKey, isBlocked: false)
                vm.geohashBlockListDidChange()
            case .feedAuthor:
                feeds.unblockNostrAuthor(nostrKey)
            }
            #expect(!vm.isPeerBlocked(peerID))
            #expect(!identities.isNostrBlocked(pubkeyHexLowercased: nostrKey))

            // The user adds both people. What the blocked person said before
            // the block no longer counts, and the other notice still does.
            addAsACrewLinkDoes(blocked, nostr: blockedNostr)
            addAsACrewLinkDoes(bystander, nostr: bystanderNostr)
            let blockedContact = try #require(favorites.getFavoriteStatus(for: blocked.noiseKey))
            #expect(blockedContact.isFavorite)
            #expect(!blockedContact.theyFavoritedUs)
            #expect(vm.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: blocked.noiseKey) == nil)
            let bystanderContact = try #require(favorites.getFavoriteStatus(for: bystander.noiseKey))
            #expect(bystanderContact.isMutual)
            #expect(bystanderContact.peerNostrPublicKey == bystanderNostr.npub)
            #expect(heldNoticeKeys(vm).isEmpty)
        }
    }

    @Test("A block does not take along the Nostr key in a held notice when another contact uses that key")
    func blockLeavesTheNostrKeyOfAnotherContactAlone() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let device = Device(nickname: "Local", mode: .stealth)
            let sender = Device(nickname: "Sender", mode: .everyday)
            let contact = Device(nickname: "Contact", mode: .everyday)
            let favorites = FavoritesPersistenceService.shared
            defer {
                favorites.clearFavoriteRelationship(peerNoisePublicKey: sender.noiseKey)
                favorites.clearFavoriteRelationship(peerNoisePublicKey: contact.noiseKey)
            }
            let (vm, identities) = launch(device)
            #expect(await vm.waitForNostrBindingStores())
            let sharedNostr = try await receiveFavoriteNotice(
                from: sender, on: device, vm: vm, identities: identities, overMesh: true
            )
            #expect(heldNoticeKeys(vm) == [sender.noiseKey])
            // The same person's other device, which the user keeps.
            addAsACrewLinkDoes(contact, nostr: sharedNostr)

            vm.blockMeshPeer(peerID: PeerID(hexData: sender.noiseKey), displayName: sender.nickname)
            #expect(vm.isPeerBlocked(PeerID(hexData: sender.noiseKey)))
            #expect(heldNoticeKeys(vm).isEmpty)
            #expect(!identities.isNostrBlocked(pubkeyHexLowercased: sharedNostr.publicKeyHex))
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
