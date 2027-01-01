//
// StoredNostrBindingTests.swift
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

@MainActor
private final class InviteResults {
    var values: [String: Result<PeerID, FriendInviteError>] = [:]
}

/// A Noise key that already has an npub on this device keeps that npub. Only a
/// signed binding that arrives over a Noise session for that key can change it.
/// Crew-link cases are in `AppRuntimeLifecycleAndDeepLinkTests`.
@Suite("Stored npub replacement", .serialized)
@MainActor
struct StoredNostrBindingTests {

    private func makeViewModel(
        nostrPeerRouteStore: NostrPeerRouteStore? = nil
    ) throws -> (ChatViewModel, SecureIdentityStateManager) {
        let keychain = MockKeychain()
        let identityManager = SecureIdentityStateManager(keychain)
        let suiteName = "stored-npub-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        let defaults = try #require(UserDefaults(suiteName: "stored-npub-ud-\(UUID().uuidString)"))
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: storage),
            userDefaults: defaults,
            nostrPeerRouteStore: nostrPeerRouteStore,
            panicMediaWipe: {}
        )
        return (viewModel, identityManager)
    }

    /// A route store on disk whose first load ends only when the test calls `finishLoad`.
    private struct LoadingRouteStore {
        let store: NostrPeerRouteStore
        let finishLoad: () -> Void
        let directory: URL
    }

    private func makeLoadingRouteStore(seeds: [(noiseKey: Data, nostrPubkey: String)]) throws -> LoadingRouteStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stored-npub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("peer_routes.sealed")
        let keychain = MockKeychain()
        let seeder = NostrPeerRouteStore(keychain: keychain, persistsToDisk: true, fileURL: fileURL, loadSynchronously: true)
        for seed in seeds {
            #expect(seeder.upsert(noisePublicKey: seed.noiseKey, nostrPubkey: seed.nostrPubkey, nickname: "seed"))
        }
        AppSupportFileStore.drainPendingWrites()
        let sealed = try? Data(contentsOf: fileURL)
        var pendingRead: NostrPeerRouteStore.RouteReadCompletion?
        let store = NostrPeerRouteStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            loadSynchronously: false,
            readRoutesAsync: { pendingRead = $0 }
        )
        return LoadingRouteStore(
            store: store,
            finishLoad: { pendingRead?(.success(sealed)) },
            directory: directory
        )
    }

    private func makeNoiseKey() -> Data {
        Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
    }

    private func makeSigningKey() -> Data {
        Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
    }

    /// A mutual favorite with a Nostr route, as after a real invite exchange.
    private func addMutualContact(_ noiseKey: Data, nostr: NostrIdentity, nickname: String, in viewModel: ChatViewModel) {
        let store = FavoritesPersistenceService.shared
        store.addFavorite(peerNoisePublicKey: noiseKey, peerNostrPublicKey: nostr.npub, peerNickname: nickname)
        store.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey, favorited: true)
        viewModel.nostrPeerRouteStore.upsert(noisePublicKey: noiseKey, nostrPubkey: nostr.npub, nickname: nickname)
    }

    private func removeContact(_ noiseKey: Data) {
        let store = FavoritesPersistenceService.shared
        store.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey, favorited: false)
        store.removeFavorite(peerNoisePublicKey: noiseKey)
    }

    private func signedBundle(noiseKey: Data, nostr: NostrIdentity, nickname: String) throws -> FriendInvite {
        try #require(FriendInvite.makeSigned(
            nickname: nickname,
            noisePublicKey: noiseKey,
            signingPublicKey: makeSigningKey(),
            nostrIdentity: nostr
        ))
    }

    /// Sends `text` as a NIP-17 account DM through the real inbound pipeline.
    private func deliverAccountDM(_ text: String, from sender: NostrIdentity, to viewModel: ChatViewModel) async throws {
        let me = try #require(viewModel.currentNostrIdentity())
        let content = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(
            content: text,
            messageID: UUID().uuidString
        ))
        let giftWrap = try NostrProtocol.createPrivateMessage(
            content: content,
            recipientPubkey: me.publicKeyHex,
            senderIdentity: sender
        )
        await viewModel.nostrCoordinator.inbound.processNostrMessage(giftWrap)
    }

    // MARK: - [FAVORITED] over Nostr

    @Test("A Nostr invite acceptance signed by another npub keeps a favorite's npub and route")
    func nostrBundleFromAnotherNpubKeepsFavoriteNpub() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = try makeViewModel()
            let bob = try NostrIdentity.generate()
            let dave = try NostrIdentity.generate()
            let bobNoise = makeNoiseKey()
            addMutualContact(bobNoise, nostr: bob, nickname: "Bob", in: viewModel)
            defer { removeContact(bobNoise) }

            let bundle = try signedBundle(noiseKey: bobNoise, nostr: dave, nickname: "Bob")
            try await deliverAccountDM(bundle.favoriteAcceptancePayload(), from: dave, to: viewModel)

            let after = try #require(FavoritesPersistenceService.shared.getFavoriteStatus(for: bobNoise))
            #expect(after.peerNostrPublicKey == bob.npub)
            #expect(after.peerNickname == "Bob")
            #expect(after.isMutual)
            #expect(viewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: bobNoise) == bob.publicKeyHex)
            #expect(viewModel.findNoiseKey(for: bob.publicKeyHex) == bobNoise)
            #expect(viewModel.findNoiseKey(for: dave.publicKeyHex) == nil)
            #expect(viewModel.nostrKeyMapping[PeerID(hexData: bobNoise)] != dave.publicKeyHex)
        }
    }

    @Test("A Nostr invite acceptance signed by another npub keeps a route-only contact's npub")
    func nostrBundleFromAnotherNpubKeepsRouteOnlyContact() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = try makeViewModel()
            let bob = try NostrIdentity.generate()
            let dave = try NostrIdentity.generate()
            let bobNoise = makeNoiseKey()
            // Known only through a route learned over Noise; no favorite.
            #expect(viewModel.nostrPeerRouteStore.upsert(noisePublicKey: bobNoise, nostrPubkey: bob.npub, nickname: "Bob"))
            defer { removeContact(bobNoise) }

            let bundle = try signedBundle(noiseKey: bobNoise, nostr: dave, nickname: "Bob")
            try await deliverAccountDM(bundle.favoriteAcceptancePayload(), from: dave, to: viewModel)

            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: bobNoise) == nil)
            #expect(viewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: bobNoise) == bob.publicKeyHex)
            #expect(viewModel.findNoiseKey(for: bob.publicKeyHex) == bobNoise)
            #expect(viewModel.findNoiseKey(for: dave.publicKeyHex) == nil)
        }
    }

    @Test("A bare Nostr [FAVORITED] keeps a favorite's npub when its route holds the sender's npub")
    func nostrFavoriteFromRouteNpubKeepsFavoriteNpub() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = try makeViewModel()
            let alice = try NostrIdentity.generate()
            let other = try NostrIdentity.generate()
            let contactNoise = makeNoiseKey()
            // The two stores disagree: Favorites hold Alice, the route holds another npub.
            let store = FavoritesPersistenceService.shared
            store.addFavorite(peerNoisePublicKey: contactNoise, peerNostrPublicKey: alice.npub, peerNickname: "Alice")
            store.updatePeerFavoritedUs(peerNoisePublicKey: contactNoise, favorited: true)
            #expect(viewModel.nostrPeerRouteStore.upsert(noisePublicKey: contactNoise, nostrPubkey: other.npub, nickname: "Alice"))
            defer { removeContact(contactNoise) }

            try await deliverAccountDM("[FAVORITED]:\(other.npub)", from: other, to: viewModel)

            let after = try #require(store.getFavoriteStatus(for: contactNoise))
            #expect(after.peerNostrPublicKey == alice.npub)
            #expect(viewModel.findNoiseKey(for: alice.publicKeyHex) == contactNoise)
        }
    }

    @Test("Remote one-way favorite controls preserve accepted DM routes while mutual favorites take ownership")
    func favoriteOwnershipAndOneWayControlsForAcceptedAccountDMRoutes() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = try makeViewModel()
            let bob = try NostrIdentity.generate()
            let bobNoise = makeNoiseKey()
            let bobPeer = PeerID(hexData: bobNoise)
            defer { removeContact(bobNoise) }

            viewModel.recordAcceptedDirectNostrNoisePeer(bobPeer, pubkey: bob.publicKeyHex)
            #expect(viewModel.acceptedDirectNostrNoisePeerIDs.contains(bobPeer))

            // Remote-only [FAVORITED] and [UNFAVORITED] must not kill an independent accepted DM route.
            try await deliverAccountDM("[FAVORITED]", from: bob, to: viewModel)
            viewModel.handleFavoriteStatusChanged()
            #expect(viewModel.acceptedDirectNostrNoisePeerIDs.contains(bobPeer))
            #expect(viewModel.computedDirectNostrRoutes()[bobPeer] == bob.publicKeyHex.lowercased())

            try await deliverAccountDM("[UNFAVORITED]", from: bob, to: viewModel)
            viewModel.handleFavoriteStatusChanged()
            #expect(viewModel.acceptedDirectNostrNoisePeerIDs.contains(bobPeer))

            // A conflicting pubkey must not overwrite a one-way or mutual favorite's mapping or grant acceptance.
            let stranger = try NostrIdentity.generate()
            let oneWayNostr = try NostrIdentity.generate()
            let oneWayNoise = makeNoiseKey()
            let oneWayPeer = PeerID(hexData: oneWayNoise)
            defer { removeContact(oneWayNoise) }
            let store = FavoritesPersistenceService.shared
            store.addFavorite(peerNoisePublicKey: oneWayNoise, peerNostrPublicKey: oneWayNostr.npub, peerNickname: "OneWay")
            viewModel.recordAcceptedDirectNostrNoisePeer(oneWayPeer, pubkey: stranger.publicKeyHex)
            #expect(viewModel.nostrKeyMapping[oneWayPeer] == nil)
            #expect(!viewModel.acceptedDirectNostrNoisePeerIDs.contains(oneWayPeer))

            // Becoming a mutual favorite hands off ownership so a subsequent unfavorite revokes cleanly.
            store.addFavorite(peerNoisePublicKey: bobNoise, peerNostrPublicKey: bob.npub, peerNickname: "Bob")
            store.updatePeerFavoritedUs(peerNoisePublicKey: bobNoise, favorited: true, peerNickname: "Bob", peerNostrPublicKey: bob.npub)
            viewModel.handleFavoriteStatusChanged()
            #expect(!viewModel.acceptedDirectNostrNoisePeerIDs.contains(bobPeer))
            try await deliverAccountDM("mutual dm", from: bob, to: viewModel)
            #expect(!viewModel.acceptedDirectNostrNoisePeerIDs.contains(bobPeer))
            #expect(viewModel.nostrKeyMapping[bobPeer] == bob.publicKeyHex.lowercased())

            viewModel.recordAcceptedDirectNostrNoisePeer(bobPeer, pubkey: stranger.publicKeyHex)
            #expect(viewModel.nostrKeyMapping[bobPeer] == bob.publicKeyHex.lowercased())
            #expect(!viewModel.acceptedDirectNostrNoisePeerIDs.contains(bobPeer))

            store.removeFavorite(peerNoisePublicKey: bobNoise)
            viewModel.handleFavoriteStatusChanged()
            #expect(viewModel.computedDirectNostrRoutes()[bobPeer] == nil)
        }
    }

    @Test("Control: a Nostr invite acceptance binds a Noise key that has no stored npub")
    func nostrBundleBindsNoiseKeyWithNoStoredNpub() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = try makeViewModel()
            let carol = try NostrIdentity.generate()
            let carolNoise = makeNoiseKey()
            defer { removeContact(carolNoise) }

            let bundle = try signedBundle(noiseKey: carolNoise, nostr: carol, nickname: "Carol")
            try await deliverAccountDM(bundle.favoriteAcceptancePayload(), from: carol, to: viewModel)

            let after = try #require(FavoritesPersistenceService.shared.getFavoriteStatus(for: carolNoise))
            #expect(after.peerNostrPublicKey == carol.npub)
            #expect(after.theyFavoritedUs)
            #expect(viewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: carolNoise) == carol.publicKeyHex)
            #expect(viewModel.findNoiseKey(for: carol.publicKeyHex) == carolNoise)
        }
    }

    // MARK: - Noise-authenticated updates

    @Test("Control: a signed [FAVORITED] from the Noise key's own session replaces the stored npub")
    func meshSignedFavoriteReplacesContactNpub() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = try makeViewModel()
            let bobOld = try NostrIdentity.generate()
            let bobNew = try NostrIdentity.generate()
            let bobNoise = makeNoiseKey()
            addMutualContact(bobNoise, nostr: bobOld, nickname: "Bob", in: viewModel)
            defer { removeContact(bobNoise) }

            // The full Noise-key ID is the sender ID of Noise-sealed courier mail.
            let bundle = try signedBundle(noiseKey: bobNoise, nostr: bobNew, nickname: "Bob")
            let now = Date()
            viewModel.privateConversationCoordinator.handlePrivateMessage(BitchatMessage(
                id: UUID().uuidString,
                sender: "Bob",
                content: bundle.favoriteAcceptancePayload(),
                timestamp: now,
                isRelay: false,
                isPrivate: true,
                recipientNickname: "me",
                senderPeerID: PeerID(hexData: bobNoise),
                deliveryStatus: .delivered(to: "me", at: now)
            ))

            let after = try #require(FavoritesPersistenceService.shared.getFavoriteStatus(for: bobNoise))
            #expect(after.peerNostrPublicKey == bobNew.npub)
            #expect(after.isMutual)
            #expect(viewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: bobNoise) == bobNew.publicKeyHex)
            #expect(viewModel.findNoiseKey(for: bobNew.publicKeyHex) == bobNoise)
        }
    }

    @Test("Control: a Nostr route exchange over the Noise key's own session replaces the stored route")
    func noiseRouteExchangeReplacesRouteNpub() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = try makeViewModel()
            let bobOld = try NostrIdentity.generate()
            let bobNew = try NostrIdentity.generate()
            let bobNoise = makeNoiseKey()
            #expect(viewModel.nostrPeerRouteStore.upsert(noisePublicKey: bobNoise, nostrPubkey: bobOld.npub, nickname: "Bob"))

            let bundle = try signedBundle(noiseKey: bobNoise, nostr: bobNew, nickname: "Bob")
            viewModel.privateConversationCoordinator.handleNostrRouteExchangePayload(
                from: PeerID(hexData: bobNoise),
                payload: Data(bundle.favoriteAcceptancePayload().utf8)
            )

            #expect(viewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: bobNoise) == bobNew.publicKeyHex)
            #expect(viewModel.nostrPeerRouteStore.noisePublicKey(forNostrPubkey: bobOld.npub) == nil)
        }
    }

    // MARK: - Invite link

    @Test("An invite link that pairs a contact's Noise key with another npub is rejected before any write")
    func inviteLinkFromAnotherNpubIsRejected() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, identityManager) = try makeViewModel()
            let bob = try NostrIdentity.generate()
            let dave = try NostrIdentity.generate()
            let bobNoise = makeNoiseKey()
            addMutualContact(bobNoise, nostr: bob, nickname: "Bob", in: viewModel)
            defer { removeContact(bobNoise) }

            let daveSigning = makeSigningKey()
            let link = try #require(FriendInvite.makeSigned(
                nickname: "Bob",
                noisePublicKey: bobNoise,
                signingPublicKey: daveSigning,
                nostrIdentity: dave
            ))
            let result = viewModel.acceptFriendInvite(link)

            #expect(result == .failure(.invalidLink))
            let after = try #require(FavoritesPersistenceService.shared.getFavoriteStatus(for: bobNoise))
            #expect(after.peerNostrPublicKey == bob.npub)
            #expect(viewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: bobNoise) == bob.publicKeyHex)
            #expect(viewModel.findNoiseKey(for: dave.publicKeyHex) == nil)
            #expect(viewModel.nostrKeyMapping[link.stablePeerID] != dave.publicKeyHex)
            #expect(viewModel.selectedPrivateChatPeer == nil)
            let pinned = identityManager.getCryptoIdentitiesByPeerIDPrefix(
                PeerID(str: String(link.noiseFingerprint.prefix(16)))
            )
            #expect(!pinned.contains { $0.signingPublicKey == daveSigning })
        }
    }

    @Test("Control: a contact's own invite link with the stored npub is accepted again")
    func inviteLinkWithStoredNpubIsAccepted() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = try makeViewModel()
            let bob = try NostrIdentity.generate()
            let bobNoise = makeNoiseKey()
            addMutualContact(bobNoise, nostr: bob, nickname: "Bob", in: viewModel)
            defer { removeContact(bobNoise) }

            let link = try signedBundle(noiseKey: bobNoise, nostr: bob, nickname: "Bob")
            let result = viewModel.acceptFriendInvite(link)

            #expect(result == .success(link.stablePeerID))
            let after = try #require(FavoritesPersistenceService.shared.getFavoriteStatus(for: bobNoise))
            #expect(after.peerNostrPublicKey == bob.npub)
            #expect(after.isMutual)
        }
    }

    // MARK: - Stored npub lookup

    @Test("storedNostrPubkeyDiffers reads Favorites, the route store and verified group bindings")
    func storedNpubLookupCoversEveryStore() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = try makeViewModel()
            let bob = try NostrIdentity.generate()
            let dave = try NostrIdentity.generate()

            // No stored npub: a first binding is allowed.
            let unknownNoise = makeNoiseKey()
            #expect(!viewModel.storedNostrPubkeyDiffers(forNoiseKey: unknownNoise, from: dave.npub))

            let favoriteNoise = makeNoiseKey()
            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: favoriteNoise,
                peerNostrPublicKey: bob.npub,
                peerNickname: "Bob"
            )
            defer { removeContact(favoriteNoise) }
            #expect(viewModel.storedNostrPubkeyDiffers(forNoiseKey: favoriteNoise, from: dave.npub))
            #expect(!viewModel.storedNostrPubkeyDiffers(forNoiseKey: favoriteNoise, from: bob.npub))
            #expect(!viewModel.storedNostrPubkeyDiffers(forNoiseKey: favoriteNoise, from: bob.publicKeyHex))

            let routeNoise = makeNoiseKey()
            #expect(viewModel.nostrPeerRouteStore.upsert(noisePublicKey: routeNoise, nostrPubkey: bob.npub, nickname: "Bob"))
            #expect(viewModel.storedNostrPubkeyDiffers(forNoiseKey: routeNoise, from: dave.npub))
            #expect(!viewModel.storedNostrPubkeyDiffers(forNoiseKey: routeNoise, from: bob.npub))

            // A group member whose npub is known only from a verified binding.
            let memberNoise = makeNoiseKey()
            let memberSigning = makeSigningKey()
            let me = GroupMember(fingerprint: makeNoiseKey().sha256Fingerprint(), signingKey: makeSigningKey(), nickname: "me")
            let member = GroupMember(fingerprint: memberNoise.sha256Fingerprint(), signingKey: memberSigning, nickname: "Bob")
            let group = BitchatGroup(
                groupID: Data((0..<BitchatGroup.groupIDLength).map { _ in UInt8.random(in: 0...255) }),
                name: "team",
                epoch: 1,
                members: [me, member],
                creatorFingerprint: me.fingerprint
            )
            #expect(viewModel.groupStore.upsert(group, key: Data(repeating: 0x42, count: 32)))
            defer { viewModel.groupStore.removeGroup(withID: group.groupID) }
            viewModel.groupStore.markLocallyParticipated(groupID: group.groupID)
            viewModel.identityManager.upsertCryptographicIdentity(
                fingerprint: member.fingerprint,
                noisePublicKey: memberNoise,
                signingPublicKey: memberSigning,
                claimedNickname: "Bob"
            )
            #expect(!viewModel.storedNostrPubkeyDiffers(forNoiseKey: memberNoise, from: dave.npub))
            #expect(viewModel.groupStore.recordVerifiedMemberNostrPubkey(
                groupID: group.groupID,
                memberFingerprint: member.fingerprint,
                signingKey: memberSigning,
                nostrPubkeyHex: bob.publicKeyHex
            ))
            #expect(viewModel.storedNostrPubkeyDiffers(forNoiseKey: memberNoise, from: dave.npub))
            #expect(!viewModel.storedNostrPubkeyDiffers(forNoiseKey: memberNoise, from: bob.npub))
        }
    }

    // MARK: - Cold launch

    @Test("A loading NostrPeerRouteStore reports incomplete state until its first load ends")
    func loadingRouteStoreReportsIncompleteState() async throws {
        let bobNoise = makeNoiseKey()
        let bobHex = String(repeating: "ab", count: 32)
        let loading = try makeLoadingRouteStore(seeds: [(bobNoise, bobHex)])
        defer { try? FileManager.default.removeItem(at: loading.directory) }
        let store = loading.store

        #expect(!store.hasCompleteRouteState)
        #expect(store.nostrPubkeyHex(forNoiseKey: bobNoise) == nil)

        loading.finishLoad()
        #expect(await store.waitForCompleteRouteState())
        #expect(store.hasCompleteRouteState)
        #expect(store.nostrPubkeyHex(forNoiseKey: bobNoise) == bobHex)
    }

    @Test("storedNostrPubkeyDiffers answers true while the route store is still loading")
    func storedNpubLookupFailsClosedWhileLoading() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let loading = try makeLoadingRouteStore(seeds: [])
            defer { try? FileManager.default.removeItem(at: loading.directory) }
            let (viewModel, _) = try makeViewModel(nostrPeerRouteStore: loading.store)
            let dave = try NostrIdentity.generate()
            let unknownNoise = makeNoiseKey()

            #expect(!viewModel.nostrBindingStoresLoaded)
            #expect(viewModel.storedNostrPubkeyDiffers(forNoiseKey: unknownNoise, from: dave.npub))

            loading.finishLoad()
            #expect(await viewModel.waitForNostrBindingStores())
            #expect(!viewModel.storedNostrPubkeyDiffers(forNoiseKey: unknownNoise, from: dave.npub))
        }
    }

    @Test("At cold launch, a Nostr invite acceptance is checked only after the route store loaded")
    func coldLaunchNostrBundleWaitsForRouteStore() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let bob = try NostrIdentity.generate()
            let dave = try NostrIdentity.generate()
            let carol = try NostrIdentity.generate()
            let bobNoise = makeNoiseKey()
            let carolNoise = makeNoiseKey()
            let loading = try makeLoadingRouteStore(seeds: [(bobNoise, bob.publicKeyHex)])
            defer { try? FileManager.default.removeItem(at: loading.directory) }
            let (viewModel, _) = try makeViewModel(nostrPeerRouteStore: loading.store)
            defer {
                removeContact(bobNoise)
                removeContact(carolNoise)
            }
            #expect(!viewModel.nostrBindingStoresLoaded)

            let daveBundle = try signedBundle(noiseKey: bobNoise, nostr: dave, nickname: "Bob")
            try await deliverAccountDM(daveBundle.favoriteAcceptancePayload(), from: dave, to: viewModel)
            // Control: a first binding that arrives during the load is applied after it.
            let carolBundle = try signedBundle(noiseKey: carolNoise, nostr: carol, nickname: "Carol")
            try await deliverAccountDM(carolBundle.favoriteAcceptancePayload(), from: carol, to: viewModel)

            loading.finishLoad()
            let carolApplied = await TestHelpers.waitUntil({
                FavoritesPersistenceService.shared.getFavoriteStatus(for: carolNoise)?.peerNostrPublicKey == carol.npub
            }, timeout: TestConstants.longTimeout)
            #expect(carolApplied)
            #expect(viewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: bobNoise) == bob.publicKeyHex)
            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: bobNoise) == nil)
            #expect(viewModel.findNoiseKey(for: dave.publicKeyHex) == nil)
        }
    }

    @Test("A staged learned route preserves accepted DM routing until the route store finishes loading")
    func pendingLearnedRoutePreservesAcceptedDMRouteUntilPublished() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let bob = try NostrIdentity.generate()
            let bobNoise = makeNoiseKey()
            let bobPeer = PeerID(hexData: bobNoise)
            let loading = try makeLoadingRouteStore(seeds: [])
            defer { try? FileManager.default.removeItem(at: loading.directory) }
            let (viewModel, _) = try makeViewModel(nostrPeerRouteStore: loading.store)

            viewModel.recordAcceptedDirectNostrNoisePeer(bobPeer, pubkey: bob.publicKeyHex)
            viewModel.storeNostrPeerRoute(
                noiseKey: bobNoise, nostrPubkey: bob.npub, nickname: "Bob", authenticatedOverNoise: true
            )
            #expect(viewModel.acceptedDirectNostrNoisePeerIDs.contains(bobPeer))
            #expect(viewModel.computedDirectNostrRoutes()[bobPeer] == bob.publicKeyHex.lowercased())

            loading.finishLoad()
            let reconciled = await TestHelpers.waitUntil({
                viewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: bobNoise) == bob.publicKeyHex
                    && !viewModel.acceptedDirectNostrNoisePeerIDs.contains(bobPeer)
            }, timeout: TestConstants.longTimeout)
            #expect(reconciled)
            #expect(viewModel.computedDirectNostrRoutes()[bobPeer] == bob.publicKeyHex.lowercased())
        }
    }

    @Test("At cold launch, an invite link is checked only after the route store loaded")
    func coldLaunchInviteLinkWaitsForRouteStore() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let bob = try NostrIdentity.generate()
            let dave = try NostrIdentity.generate()
            let carol = try NostrIdentity.generate()
            let bobNoise = makeNoiseKey()
            let carolNoise = makeNoiseKey()
            let loading = try makeLoadingRouteStore(seeds: [(bobNoise, bob.publicKeyHex)])
            defer { try? FileManager.default.removeItem(at: loading.directory) }
            let (viewModel, _) = try makeViewModel(nostrPeerRouteStore: loading.store)
            defer {
                removeContact(bobNoise)
                removeContact(carolNoise)
            }

            let results = InviteResults()
            let daveLink = try signedBundle(noiseKey: bobNoise, nostr: dave, nickname: "Bob")
            let carolLink = try signedBundle(noiseKey: carolNoise, nostr: carol, nickname: "Carol")
            viewModel.runAfterNostrBindingStoresLoad { results.values["dave"] = viewModel.acceptFriendInvite(daveLink) }
            // Control: a new contact's link opened during the load is accepted after it.
            viewModel.runAfterNostrBindingStoresLoad { results.values["carol"] = viewModel.acceptFriendInvite(carolLink) }
            #expect(results.values.isEmpty)

            loading.finishLoad()
            let done = await TestHelpers.waitUntil({ results.values.count == 2 }, timeout: TestConstants.longTimeout)
            #expect(done)
            #expect(results.values["dave"] == Result<PeerID, FriendInviteError>.failure(.invalidLink))
            #expect(results.values["carol"] == Result<PeerID, FriendInviteError>.success(carolLink.stablePeerID))
            #expect(viewModel.nostrPeerRouteStore.nostrPubkeyHex(forNoiseKey: bobNoise) == bob.publicKeyHex)
        }
    }

    // MARK: - Route store

    @Test("NostrPeerRouteStore keeps a stored npub unless the update is authenticated over Noise")
    func routeStoreKeepsStoredNpubWithoutNoiseAuthentication() {
        let store = NostrPeerRouteStore(keychain: MockKeychain(), persistsToDisk: false)
        let noiseKey = makeNoiseKey()
        let first = String(repeating: "aa", count: 32)
        let second = String(repeating: "bb", count: 32)

        #expect(store.upsert(noisePublicKey: noiseKey, nostrPubkey: first, nickname: "bob"))
        #expect(!store.upsert(noisePublicKey: noiseKey, nostrPubkey: second, nickname: "bob"))
        #expect(store.nostrPubkeyHex(forNoiseKey: noiseKey) == first)
        #expect(store.noisePublicKey(forNostrPubkey: second) == nil)

        // The same npub can still change the nickname.
        #expect(store.upsert(noisePublicKey: noiseKey, nostrPubkey: first, nickname: "bobby"))
        #expect(store.nickname(forNoiseKey: noiseKey) == "bobby")

        #expect(store.upsert(noisePublicKey: noiseKey, nostrPubkey: second, nickname: "bob", authenticatedOverNoise: true))
        #expect(store.nostrPubkeyHex(forNoiseKey: noiseKey) == second)
        #expect(store.noisePublicKey(forNostrPubkey: first) == nil)
    }

    @Test("A full NostrPeerRouteStore evicts an older route only for a Noise-authenticated route")
    func fullRouteStoreEvictsOnlyForNoiseAuthenticatedRoute() {
        let store = NostrPeerRouteStore(keychain: MockKeychain(), persistsToDisk: false)
        let start = Date(timeIntervalSince1970: 1_000_000)
        let oldestNoise = makeNoiseKey()
        let oldestNostr = String(repeating: "ab", count: 32)
        #expect(store.upsert(noisePublicKey: oldestNoise, nostrPubkey: oldestNostr, nickname: "old", now: start))
        for index in 1..<256 {
            let hex = String(format: "%064lx", index)
            #expect(store.upsert(
                noisePublicKey: makeNoiseKey(),
                nostrPubkey: hex,
                nickname: "peer",
                now: start.addingTimeInterval(TimeInterval(index))
            ))
        }
        #expect(store.routes.count == 256)

        // A route learned without Noise cannot push out the oldest route.
        let newcomer = makeNoiseKey()
        #expect(!store.upsert(noisePublicKey: newcomer, nostrPubkey: String(repeating: "cd", count: 32), nickname: "new"))
        #expect(store.nostrPubkeyHex(forNoiseKey: oldestNoise) == oldestNostr)
        #expect(store.nostrPubkeyHex(forNoiseKey: newcomer) == nil)

        // Control: a Noise-authenticated route still evicts the oldest one.
        #expect(store.upsert(
            noisePublicKey: newcomer,
            nostrPubkey: String(repeating: "cd", count: 32),
            nickname: "new",
            authenticatedOverNoise: true
        ))
        #expect(store.routes.count == 256)
        #expect(store.nostrPubkeyHex(forNoiseKey: oldestNoise) == nil)
    }

    @Test("Unsolicited groups and mismatched signing keys cannot poison storedNostrPubkeyDiffers or isNoiseKeyLocallyKnown")
    @MainActor
    func unsolicitedGroupsAndMismatchedKeysDoNotPoisonBindings() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let (viewModel, _) = try makeViewModel()
            let bob = try NostrIdentity.generate()
            let attackerNostr = try NostrIdentity.generate()
            let bobNoise = makeNoiseKey()
            let bobRealSigning = makeSigningKey()
            let attackerForgedSigning = makeSigningKey()

            // 1. Unsolicited group naming Bob's Noise fingerprint with a bogus verified binding
            //    must NOT block Bob's real FriendInvite or poison storedNostrPubkeyDiffers / isNoiseKeyLocallyKnown.
            let stranger = GroupMember(fingerprint: makeNoiseKey().sha256Fingerprint(), signingKey: makeSigningKey(), nickname: "stranger")
            let forgedBob = GroupMember(fingerprint: bobNoise.sha256Fingerprint(), signingKey: attackerForgedSigning, nickname: "Bob")
            let unsolicitedGroup = BitchatGroup(
                groupID: Data((0..<BitchatGroup.groupIDLength).map { _ in UInt8.random(in: 0...255) }),
                name: "spam",
                epoch: 1,
                members: [stranger, forgedBob],
                creatorFingerprint: stranger.fingerprint
            )
            #expect(viewModel.groupStore.upsert(unsolicitedGroup, key: Data(repeating: 0x33, count: 32), isUnsolicitedInvite: true))
            defer { viewModel.groupStore.removeGroup(withID: unsolicitedGroup.groupID) }
            #expect(viewModel.groupStore.recordVerifiedMemberNostrPubkey(
                groupID: unsolicitedGroup.groupID,
                memberFingerprint: forgedBob.fingerprint,
                signingKey: attackerForgedSigning,
                nostrPubkeyHex: attackerNostr.publicKeyHex
            ))

            #expect(!viewModel.storedNostrPubkeyDiffers(forNoiseKey: bobNoise, from: bob.npub))
            #expect(!viewModel.isNoiseKeyLocallyKnown(bobNoise))

            // 2. Even in a participated group, a member whose roster signing key does not match
            //    our locally authenticated signing key for Bob cannot poison storedNostrPubkeyDiffers.
            viewModel.groupStore.markLocallyParticipated(groupID: unsolicitedGroup.groupID)
            viewModel.identityManager.upsertCryptographicIdentity(
                fingerprint: bobNoise.sha256Fingerprint(),
                noisePublicKey: bobNoise,
                signingPublicKey: bobRealSigning,
                claimedNickname: "Bob"
            )
            #expect(!viewModel.storedNostrPubkeyDiffers(forNoiseKey: bobNoise, from: bob.npub))

            // 3. A vouched-only signing key (not session-bound via Noise) cannot satisfy
            //    canBindNostrIdentityFromUnauthenticatedChannel for a locally known BLE peer.
            let carolNoise = makeNoiseKey()
            let carolFP = carolNoise.sha256Fingerprint()
            let voucherFP = makeNoiseKey().sha256Fingerprint()
            let vouchedSigningKey = makeSigningKey()
            viewModel.identityManager.setVerified(fingerprint: voucherFP, verified: true)
            _ = viewModel.identityManager.recordVouchesAndBindSigningKeys(
                [(voucheeFingerprint: carolFP, signingKey: vouchedSigningKey, timestamp: Date())],
                voucherFingerprint: voucherFP,
                now: Date()
            )
            #expect(viewModel.identityManager.sessionBoundSigningPublicKey(forFingerprint: carolFP) == nil)
            #expect(!viewModel.canBindNostrIdentityFromUnauthenticatedChannel(
                noiseKey: carolNoise,
                signingKey: vouchedSigningKey,
                nostrNpub: attackerNostr.npub,
                hasVerifiedEd25519Binding: true
            ))
        }
    }
}
