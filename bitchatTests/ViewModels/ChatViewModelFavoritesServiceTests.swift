//
// ChatViewModelFavoritesServiceTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// A `ChatViewModel` with its own favorites service must use that instance for
/// every read and write, never `FavoritesPersistenceService.shared`.
@Suite("ChatViewModel favorites service")
@MainActor
struct ChatViewModelFavoritesServiceTests {

    private func makeViewModel(favorites: FavoritesPersistenceService) throws -> ChatViewModel {
        let keychain = MockKeychain()
        let defaults = try #require(UserDefaults(suiteName: "favorites-service.\(UUID().uuidString)"))
        return ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: defaults),
            favoritesService: favorites,
            userDefaults: defaults,
            panicMediaWipe: {}
        )
    }

    @Test("An incoming favorite marker updates the injected service and the roster")
    func incomingFavoriteUpdatesInjectedService() async throws {
        let favorites = FavoritesPersistenceService(keychain: MockKeychain())
        let viewModel = try makeViewModel(favorites: favorites)
        let identity = try NostrIdentity.generate()
        let noiseKey = TestHelpers.generateRandomData(length: 32)
        let peerID = PeerID(hexData: noiseKey)
        #expect(favorites.addFavorite(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: identity.npub,
            peerNickname: "alice"
        ))

        let marker = try #require(
            PrivateMessagePacket(messageID: "favorite-marker", content: "[FAVORITED]:\(identity.npub)").encode()
        )
        viewModel.handlePrivateMessage(
            NoisePayload(type: .privateMessage, data: marker),
            senderPubkey: identity.publicKeyHex,
            convKey: peerID,
            id: identity,
            messageTimestamp: Date()
        )

        #expect(favorites.getFavoriteStatus(for: noiseKey)?.isMutual == true)
        #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey) == nil)
        let listedAsMutual = await TestHelpers.waitUntil({
            viewModel.allPeers.contains { $0.peerID == peerID && $0.isMutualFavorite }
        }, timeout: TestConstants.settleTimeout)
        #expect(listedAsMutual)
    }

    @Test("/block finds a contact in the injected service and clears it there")
    func blockCommandClearsInjectedService() throws {
        let favorites = FavoritesPersistenceService(keychain: MockKeychain())
        let viewModel = try makeViewModel(favorites: favorites)
        let identity = try NostrIdentity.generate()
        let noiseKey = TestHelpers.generateRandomData(length: 32)
        favorites.establishMutualFavorite(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: identity.npub,
            peerNickname: "mallory"
        )

        viewModel.handleCommand("/block @mallory")

        #expect(viewModel.identityManager.isBlocked(fingerprint: noiseKey.sha256Fingerprint()))
        #expect(favorites.getFavoriteStatus(for: noiseKey) == nil)
    }
}
