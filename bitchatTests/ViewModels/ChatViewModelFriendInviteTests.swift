//
// ChatViewModelFriendInviteTests.swift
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

@Suite("ChatViewModel FriendInvite Tests")
@MainActor
struct ChatViewModelFriendInviteTests {

    private func makeViewModel(transport: MockTransport) -> (ChatViewModel, SecureIdentityStateManager) {
        let keychain = MockKeychain()
        let identityManager = SecureIdentityStateManager(keychain)
        let suiteName = "friend-invite-tests-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        let ud = UserDefaults(suiteName: "friend-invite-ud-\(UUID().uuidString)")!
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            transport: transport,
            locationManager: LocationChannelManager(storage: storage),
            userDefaults: ud,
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
                FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: remoteNoiseKey)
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
}
