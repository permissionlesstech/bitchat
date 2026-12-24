//
// UnifiedPeerServiceTests.swift
// bitchatTests
//
// Tests for UnifiedPeerService fingerprint and block resolution.
//

import Testing
import Combine
import Foundation
import os
import BitFoundation
@testable import bitchat

struct UnifiedPeerServiceTests {

    @Test @MainActor
    func getFingerprint_prefersMeshService() async {
        let transport = MockTransport()
        let identity = TestIdentityManager()
        let service = UnifiedPeerService(meshService: transport, identityManager: identity)

        let peerID = PeerID(str: "00000000000000CC")
        transport.peerFingerprints[peerID] = "fp-1"

        let fingerprint = service.getFingerprint(for: peerID)

        #expect(fingerprint == "fp-1")
    }

    @Test @MainActor
    func getPeerID_acceptsAUniqueNickname() async {
        let transport = MockTransport()
        let identity = TestIdentityManager()
        let service = UnifiedPeerService(meshService: transport, identityManager: identity)

        let alice = PeerID(str: "1111111111111111")
        transport.simulateConnect(alice, nickname: "alice")
        service.didUpdatePeerSnapshots(transport.currentPeerSnapshots())

        #expect(service.getPeerID(for: "alice") == alice)
    }

    @Test @MainActor
    func getPeerID_refusesAmbiguousNicknameUnlessSuffixed() async {
        let transport = MockTransport()
        let identity = TestIdentityManager()
        let service = UnifiedPeerService(meshService: transport, identityManager: identity)

        let aliceA = PeerID(str: "1111111111111111")
        let aliceB = PeerID(str: "2222222222222222")
        transport.simulateConnect(aliceA, nickname: "alice")
        transport.simulateConnect(aliceB, nickname: "alice")
        service.didUpdatePeerSnapshots(transport.currentPeerSnapshots())

        #expect(service.getPeerID(for: "alice") == nil)
        #expect(service.getPeerID(for: "alice#1111") == aliceA)
        #expect(service.getPeerID(for: "alice#2222") == aliceB)
    }

    @Test @MainActor
    func isBlocked_usesSocialIdentity() async {
        let transport = MockTransport()
        let identity = TestIdentityManager()
        let service = UnifiedPeerService(meshService: transport, identityManager: identity)

        let peerID = PeerID(str: "00000000000000DD")
        let fingerprint = "fp-blocked"
        transport.peerFingerprints[peerID] = fingerprint
        identity.setBlocked(fingerprint, isBlocked: true)

        #expect(service.isBlocked(peerID))
    }

    @Test @MainActor
    func setBlocked_persistsByFingerprintAndToggles() async {
        let transport = MockTransport()
        let identity = TestIdentityManager()
        let service = UnifiedPeerService(meshService: transport, identityManager: identity)

        let peerID = PeerID(str: "00000000000000EE")
        let fingerprint = "fp-target"
        transport.peerFingerprints[peerID] = fingerprint

        // Blocking resolves and persists by the peer's fingerprint, and
        // scrubs the peer's carried public messages from the gossip archive
        // while the fingerprint↔peerID mapping is still known (the
        // archived-echo seed filter can't resolve offline strangers).
        let resolved = service.setBlocked(peerID, blocked: true)
        #expect(resolved == fingerprint)
        #expect(identity.isBlocked(fingerprint: fingerprint))
        #expect(service.isBlocked(peerID))
        #expect(transport.purgedArchivePeers == [peerID])

        // Unblocking clears it against the same identity, without purging.
        let unresolved = service.setBlocked(peerID, blocked: false)
        #expect(unresolved == fingerprint)
        #expect(!identity.isBlocked(fingerprint: fingerprint))
        #expect(!service.isBlocked(peerID))
        #expect(transport.purgedArchivePeers == [peerID])
    }

    // MARK: - Offline-favorite dedup (updatePeers phase 2)

    /// A mutual favorite that is also on the mesh must collapse to a single
    /// row keyed by the short mesh ID — even when the announced nickname no
    /// longer matches the one stored with the favorite.
    @Test @MainActor
    func updatePeers_mutualFavoriteOnMeshYieldsSingleRow() async {
        await SharedStateTestGate.shared.withSharedAccess {
            let favoritesService = FavoritesPersistenceService.shared

            let transport = MockTransport()
            let service = UnifiedPeerService(meshService: transport, identityManager: TestIdentityManager())

            let noiseKey = TestHelpers.generateRandomData(length: 32)
            favoritesService.addFavorite(peerNoisePublicKey: noiseKey, peerNickname: "alice")
            favoritesService.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey, favorited: true)
            defer {
                favoritesService.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey, favorited: false)
                favoritesService.removeFavorite(peerNoisePublicKey: noiseKey)
            }

            let meshID = PeerID(publicKey: noiseKey)
            let snapshots = [TransportPeerSnapshot(
                peerID: meshID,
                nickname: "alice-renamed",
                isConnected: true,
                noisePublicKey: noiseKey,
                lastSeen: Date()
            )]
            transport.updatePeerSnapshots(snapshots)
            service.didUpdatePeerSnapshots(snapshots)

            let rows = service.peers.filter { $0.noisePublicKey == noiseKey }
            #expect(rows.count == 1)
            #expect(rows.first?.peerID == meshID)
            #expect(rows.first?.isMutualFavorite == true)
            #expect(service.favorites.filter { $0.noisePublicKey == noiseKey }.count == 1)
        }
    }

    /// Same collapse must hold for a reachable-but-not-connected favorite
    /// (relayed peers linger as "reachable" after their link drops).
    @Test @MainActor
    func updatePeers_reachableMutualFavoriteYieldsSingleRow() async {
        await SharedStateTestGate.shared.withSharedAccess {
            let favoritesService = FavoritesPersistenceService.shared

            let transport = MockTransport()
            let service = UnifiedPeerService(meshService: transport, identityManager: TestIdentityManager())

            let noiseKey = TestHelpers.generateRandomData(length: 32)
            favoritesService.addFavorite(peerNoisePublicKey: noiseKey, peerNickname: "bob")
            favoritesService.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey, favorited: true)
            defer {
                favoritesService.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey, favorited: false)
                favoritesService.removeFavorite(peerNoisePublicKey: noiseKey)
            }

            let otherKey = TestHelpers.generateRandomData(length: 32)
            let snapshots = [
                // A live link is required for anyone to count as reachable.
                TransportPeerSnapshot(
                    peerID: PeerID(publicKey: otherKey),
                    nickname: "carol",
                    isConnected: true,
                    noisePublicKey: otherKey,
                    lastSeen: Date()
                ),
                TransportPeerSnapshot(
                    peerID: PeerID(publicKey: noiseKey),
                    nickname: "bob",
                    isConnected: false,
                    noisePublicKey: noiseKey,
                    lastSeen: Date()
                )
            ]
            transport.updatePeerSnapshots(snapshots)
            service.didUpdatePeerSnapshots(snapshots)

            let bobRows = service.peers.filter { $0.noisePublicKey == noiseKey }
            #expect(bobRows.count == 1)
            #expect(bobRows.first?.peerID == PeerID(publicKey: noiseKey))
            #expect(bobRows.first?.isReachable == true)
        }
    }

    /// A mutual favorite with no mesh presence still gets its offline row,
    /// keyed by the full noise-key PeerID.
    @Test @MainActor
    func updatePeers_offlineMutualFavoriteGetsOfflineRow() async {
        await SharedStateTestGate.shared.withSharedAccess {
            let favoritesService = FavoritesPersistenceService.shared

            let transport = MockTransport()
            let service = UnifiedPeerService(meshService: transport, identityManager: TestIdentityManager())

            let noiseKey = TestHelpers.generateRandomData(length: 32)
            favoritesService.addFavorite(peerNoisePublicKey: noiseKey, peerNickname: "dave")
            favoritesService.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey, favorited: true)
            defer {
                favoritesService.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey, favorited: false)
                favoritesService.removeFavorite(peerNoisePublicKey: noiseKey)
            }

            transport.updatePeerSnapshots([])
            service.didUpdatePeerSnapshots([])

            let rows = service.peers.filter { $0.noisePublicKey == noiseKey }
            #expect(rows.count == 1)
            #expect(rows.first?.peerID == PeerID(hexData: noiseKey))
            #expect(rows.first?.isMutualFavorite == true)
        }
    }

    @Test @MainActor
    func contactsUnification_learnedNostrRoutePowersOfflinePeerFollowsAndWoTWithoutFavorite() async throws {
        let transport = MockTransport()
        let identity = TestIdentityManager()
        let service = UnifiedPeerService(meshService: transport, identityManager: identity)
        let routeStore = NostrPeerRouteStore(keychain: MockKeychain(), persistsToDisk: false)
        service.configureNostrPeerRouteStore(routeStore)

        let noiseKey = Data(repeating: 0x5A, count: 32)
        let fingerprint = noiseKey.sha256Fingerprint()
        let nostrID = try NostrIdentity.generate()
        let nostrHex = nostrID.publicKeyHex.lowercased()

        // Learn route via mutual DM without any favorite relationship.
        #expect(routeStore.upsert(noisePublicKey: noiseKey, nostrPubkey: nostrID.npub, nickname: "erin"))
        transport.updatePeerSnapshots([])
        service.didUpdatePeerSnapshots([])

        let offlineRows = service.peers.filter { $0.noisePublicKey == noiseKey }
        #expect(offlineRows.count == 1)
        #expect(offlineRows.first?.peerID == PeerID(hexData: noiseKey))
        #expect(offlineRows.first?.connectionState == .nostrAvailable)
        #expect(offlineRows.first?.isFavorite == false)

        // When Erin returns on BLE mesh, the offline contact collapses into one live mesh row.
        let meshID = PeerID(publicKey: noiseKey)
        let snapshots = [TransportPeerSnapshot(
            peerID: meshID,
            nickname: "erin",
            isConnected: true,
            noisePublicKey: noiseKey,
            lastSeen: Date()
        )]
        transport.updatePeerSnapshots(snapshots)
        service.didUpdatePeerSnapshots(snapshots)
        let liveRows = service.peers.filter { $0.noisePublicKey == noiseKey }
        #expect(liveRows.count == 1)
        #expect(liveRows.first?.peerID == meshID)
        #expect(liveRows.first?.connectionState == .bluetoothConnected)
        #expect(liveRows.first?.hasDirectNostrRoute == true)

        // Feed follows automatically include learned contact routes without a favorite.
        let followsStore = NostrFollowsStore(keychain: MockKeychain(), favoritesProvider: { [] })
        followsStore.configureContactRoutesStore(routeStore)
        #expect(followsStore.isFollowing(nostrHex))
        #expect(followsStore.localAlias(for: nostrHex) == "erin")

        // Local Web of Trust resolves verified status via learned contact routes without a favorite.
        identity.setVerified(fingerprint: fingerprint, verified: true)
        let wot = LocalWebOfTrustService(identityManager: identity, nostrPeerRouteStore: routeStore)
        #expect(wot.trust(forNostrPubkey: nostrHex) == .verified)
    }

    @Test @MainActor
    func setBlocked_unknownIdentityReturnsNil() async {
        let transport = MockTransport()
        let identity = TestIdentityManager()
        let service = UnifiedPeerService(meshService: transport, identityManager: identity)

        // No fingerprint resolvable for this peer (offline & unknown).
        let peerID = PeerID(str: "00000000000000FF")

        #expect(service.setBlocked(peerID, blocked: true) == nil)
        #expect(!service.isBlocked(peerID))
    }

    @Test @MainActor
    func toggleFavorite_rejectsPeerWithMissingNoiseKey() async {
        let transport = MockTransport()
        let service = UnifiedPeerService(meshService: transport, identityManager: TestIdentityManager())
        let peerID = PeerID(str: "0011223344556699")
        let snapshots = [TransportPeerSnapshot(
            peerID: peerID,
            nickname: "no-key-peer",
            isConnected: true,
            noisePublicKey: nil,
            lastSeen: Date()
        )]
        transport.updatePeerSnapshots(snapshots)
        service.didUpdatePeerSnapshots(snapshots)

        #expect(service.toggleFavorite(peerID) == false)
        #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: Data()) == nil)
    }

    @Test @MainActor
    func setBlocked_removesFavoriteAndBlocksAssociatedNostrKey() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let favoritesService = FavoritesPersistenceService.shared
            let transport = MockTransport()
            let identity = TestIdentityManager()
            let service = UnifiedPeerService(meshService: transport, identityManager: identity)

            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let peerID = PeerID(hexData: noiseKey)
            let nostrIdentity = try NostrIdentity.generate()
            favoritesService.establishMutualFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: nostrIdentity.npub,
                peerNickname: "blocked-fav"
            )
            defer {
                favoritesService.updatePeerFavoritedUs(peerNoisePublicKey: noiseKey, favorited: false)
                favoritesService.removeFavorite(peerNoisePublicKey: noiseKey)
            }
            service.didUpdatePeerSnapshots([])

            let fp = service.setBlocked(peerID, blocked: true)
            #expect(fp == noiseKey.sha256Fingerprint())
            #expect(!favoritesService.isFavorite(noiseKey))
            #expect(!favoritesService.isMutualFavorite(noiseKey))
            #expect(identity.isNostrBlocked(pubkeyHexLowercased: nostrIdentity.publicKeyHex.lowercased()))

            _ = service.setBlocked(peerID, blocked: false)
            #expect(!identity.isNostrBlocked(pubkeyHexLowercased: nostrIdentity.publicKeyHex.lowercased()))
        }
    }

    /// Blocking a one-sided favorite deletes the favorites record completely;
    /// unblocking must still clear the linked Nostr block even though the
    /// favorites entry is gone.
    @Test @MainActor
    func setBlocked_unblockingOneSidedFavoriteStillClearsNostrBlock() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let favoritesService = FavoritesPersistenceService.shared
            let transport = MockTransport()
            let identity = TestIdentityManager()
            let service = UnifiedPeerService(meshService: transport, identityManager: identity)

            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let shortPeerID = PeerID(publicKey: noiseKey)
            let nostrIdentity = try NostrIdentity.generate()
            let nostrHex = nostrIdentity.publicKeyHex.lowercased()
            favoritesService.addFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: nostrIdentity.npub,
                peerNickname: "one-sided-fav"
            )
            defer {
                favoritesService.removeFavorite(peerNoisePublicKey: noiseKey)
            }
            let snapshots = [TransportPeerSnapshot(
                peerID: shortPeerID,
                nickname: "one-sided-fav",
                isConnected: true,
                noisePublicKey: noiseKey,
                lastSeen: Date()
            )]
            transport.updatePeerSnapshots(snapshots)
            service.didUpdatePeerSnapshots(snapshots)

            let fp = service.setBlocked(shortPeerID, blocked: true)
            #expect(fp == noiseKey.sha256Fingerprint())
            // One-sided favorite record was deleted completely.
            #expect(favoritesService.getFavoriteStatus(for: noiseKey) == nil)
            #expect(identity.isNostrBlocked(pubkeyHexLowercased: nostrHex))

            // Unblocking clears BOTH Noise and Nostr blocks even with no favorites record.
            _ = service.setBlocked(shortPeerID, blocked: false)
            #expect(!identity.isBlocked(fingerprint: noiseKey.sha256Fingerprint()))
            #expect(!identity.isNostrBlocked(pubkeyHexLowercased: nostrHex))
        }
    }

    @Test(arguments: [true, false])
    @MainActor
    func setBlocked_clearsMutualAndIncomingFavoriteRelationshipWithoutResurrection(
        mutual: Bool
    ) async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let favoritesService = FavoritesPersistenceService.shared
            let transport = MockTransport()
            let identity = TestIdentityManager()
            let service = UnifiedPeerService(meshService: transport, identityManager: identity)

            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let shortPeerID = PeerID(publicKey: noiseKey)
            let nostrIdentity = try NostrIdentity.generate()
            let nostrHex = nostrIdentity.publicKeyHex.lowercased()
            let nickname = mutual ? "ui-mutual-fav" : "ui-incoming-fav"

            if mutual {
                favoritesService.establishMutualFavorite(
                    peerNoisePublicKey: noiseKey,
                    peerNostrPublicKey: nostrIdentity.npub,
                    peerNickname: nickname
                )
            } else {
                favoritesService.updatePeerFavoritedUs(
                    peerNoisePublicKey: noiseKey,
                    favorited: true,
                    peerNickname: nickname,
                    peerNostrPublicKey: nostrIdentity.npub
                )
            }
            defer {
                favoritesService.clearFavoriteRelationship(peerNoisePublicKey: noiseKey)
            }

            let snapshots = [TransportPeerSnapshot(
                peerID: shortPeerID,
                nickname: nickname,
                isConnected: true,
                noisePublicKey: noiseKey,
                lastSeen: Date()
            )]
            transport.updatePeerSnapshots(snapshots)
            service.didUpdatePeerSnapshots(snapshots)

            let fp = service.setBlocked(shortPeerID, blocked: true)
            #expect(fp == noiseKey.sha256Fingerprint())
            #expect(favoritesService.getFavoriteStatus(for: noiseKey) == nil)
            #expect(!favoritesService.isFavorite(noiseKey))
            #expect(!favoritesService.isMutualFavorite(noiseKey))
            #expect(!favoritesService.mutualFavorites.contains(noiseKey))
            #expect(favoritesService.noisePublicKey(forNostrPubkey: nostrIdentity.npub) == nil)
            #expect(identity.isBlocked(fingerprint: noiseKey.sha256Fingerprint()))
            #expect(identity.isNostrBlocked(pubkeyHexLowercased: nostrHex))

            let blockedPeer = service.getPeer(by: shortPeerID)
            #expect(blockedPeer?.favoriteStatus == nil)
            #expect(blockedPeer?.theyFavoritedUs != true)
            #expect(blockedPeer?.isMutualFavorite != true)

            let unblockNotifications = OSAllocatedUnfairLock(initialState: 0)
            let token = NotificationCenter.default.addObserver(
                forName: SecureIdentityStateManager.blockedUsersDidChangeNotification,
                object: nil,
                queue: nil
            ) { _ in
                unblockNotifications.withLock { $0 += 1 }
            }
            defer { NotificationCenter.default.removeObserver(token) }

            _ = service.setBlocked(shortPeerID, blocked: false)
            #expect(!identity.isBlocked(fingerprint: noiseKey.sha256Fingerprint()))
            #expect(!identity.isNostrBlocked(pubkeyHexLowercased: nostrHex))
            #expect(unblockNotifications.withLock { $0 } == 1)

            // Re-favoriting after unblock must not resurrect stale theyFavoritedUs / mutual state.
            #expect(favoritesService.addFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: nostrIdentity.npub,
                peerNickname: nickname
            ))
            let refav = favoritesService.getFavoriteStatus(for: noiseKey)
            #expect(refav?.isFavorite == true)
            #expect(refav?.theyFavoritedUs == false)
            #expect(!favoritesService.isMutualFavorite(noiseKey))
        }
    }

    @Test(arguments: [true, false])
    @MainActor
    func setBlocked_duringLockedBootQueuesClearFavoriteRelationshipWithoutResurrection(
        mutual: Bool
    ) throws {
        let keychain = MockKeychain()
        let noiseKey = TestHelpers.generateRandomData(length: 32)
        let shortPeerID = PeerID(publicKey: noiseKey)
        let fingerprint = noiseKey.sha256Fingerprint()
        let nostrIdentity = try NostrIdentity.generate()
        let nostrHex = nostrIdentity.publicKeyHex.lowercased()
        let relationship = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: nostrIdentity.npub,
            peerNickname: mutual ? "ui-locked-mutual" : "ui-locked-incoming",
            isFavorite: mutual,
            theyFavoritedUs: true,
            favoritedAt: Date(timeIntervalSince1970: 100),
            lastUpdated: Date(timeIntervalSince1970: 100)
        )
        let encoded = try JSONEncoder().encode([relationship])
        keychain.save(
            key: "chat.bitchat.favorites",
            data: encoded,
            service: "chat.bitchat.favorites",
            accessible: nil
        )

        keychain.simulatedGenericReadError = .deviceLocked
        let lockedFavorites = FavoritesPersistenceService(keychain: keychain)
        #expect(lockedFavorites.favorites.isEmpty)

        let transport = MockTransport()
        let identity = TestIdentityManager()
        let service = UnifiedPeerService(
            meshService: transport,
            identityManager: identity,
            favoritesService: lockedFavorites
        )
        let snapshots = [TransportPeerSnapshot(
            peerID: shortPeerID,
            nickname: relationship.peerNickname,
            isConnected: true,
            noisePublicKey: noiseKey,
            lastSeen: Date()
        )]
        transport.updatePeerSnapshots(snapshots)
        service.didUpdatePeerSnapshots(snapshots)

        let fp = service.setBlocked(shortPeerID, blocked: true)
        #expect(fp == fingerprint)
        #expect(identity.isBlocked(fingerprint: fingerprint))
        #expect(!identity.isNostrBlocked(pubkeyHexLowercased: nostrHex))

        let blockNotifications = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(
            forName: SecureIdentityStateManager.blockedUsersDidChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            blockNotifications.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        keychain.simulatedGenericReadError = nil
        lockedFavorites.retryDeferredLoad()

        #expect(lockedFavorites.getFavoriteStatus(for: noiseKey) == nil)
        #expect(!lockedFavorites.isMutualFavorite(noiseKey))
        #expect(identity.isNostrBlocked(pubkeyHexLowercased: nostrHex))
        #expect(blockNotifications.withLock { $0 } == 1)
        #expect(identity.getSocialIdentity(for: fingerprint)?.claimedNickname == relationship.peerNickname)
        #expect(identity.getCryptoIdentitiesByPeerIDPrefix(shortPeerID).contains(where: { $0.fingerprint == fingerprint }))
        let reloaded = FavoritesPersistenceService(keychain: keychain)
        #expect(reloaded.getFavoriteStatus(for: noiseKey) == nil)

        // Unblocking after unlock clears both the Noise block and the recovered Nostr block.
        _ = service.setBlocked(shortPeerID, blocked: false)
        #expect(!identity.isBlocked(fingerprint: fingerprint))
        #expect(!identity.isNostrBlocked(pubkeyHexLowercased: nostrHex))
    }

    @Test("Unblocking before locked-boot recovery does not re-block recovered Nostr key")
    @MainActor
    func setBlockedThenUnblocked_duringLockedBootDoesNotBlockNostrOnUnlock() throws {
        let keychain = MockKeychain()
        let noiseKey = TestHelpers.generateRandomData(length: 32)
        let shortPeerID = PeerID(publicKey: noiseKey)
        let fingerprint = noiseKey.sha256Fingerprint()
        let nostrIdentity = try NostrIdentity.generate()
        let nostrHex = nostrIdentity.publicKeyHex.lowercased()
        let relationship = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: nostrIdentity.npub,
            peerNickname: "ui-locked-unblocked",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(timeIntervalSince1970: 100),
            lastUpdated: Date(timeIntervalSince1970: 100)
        )
        let encoded = try JSONEncoder().encode([relationship])
        keychain.save(
            key: "chat.bitchat.favorites",
            data: encoded,
            service: "chat.bitchat.favorites",
            accessible: nil
        )

        keychain.simulatedGenericReadError = .deviceLocked
        let lockedFavorites = FavoritesPersistenceService(keychain: keychain)
        let transport = MockTransport()
        let identity = TestIdentityManager()
        let service = UnifiedPeerService(
            meshService: transport,
            identityManager: identity,
            favoritesService: lockedFavorites
        )
        let snapshots = [TransportPeerSnapshot(
            peerID: shortPeerID,
            nickname: relationship.peerNickname,
            isConnected: true,
            noisePublicKey: noiseKey,
            lastSeen: Date()
        )]
        transport.updatePeerSnapshots(snapshots)
        service.didUpdatePeerSnapshots(snapshots)

        #expect(service.setBlocked(shortPeerID, blocked: true) == fingerprint)
        #expect(service.setBlocked(shortPeerID, blocked: false) == fingerprint)
        #expect(!identity.isBlocked(fingerprint: fingerprint))

        keychain.simulatedGenericReadError = nil
        lockedFavorites.retryDeferredLoad()

        #expect(lockedFavorites.getFavoriteStatus(for: noiseKey) == nil)
        #expect(!identity.isBlocked(fingerprint: fingerprint))
        #expect(!identity.isNostrBlocked(pubkeyHexLowercased: nostrHex))
    }

    @Test("isBlocked remains true across cold relaunch for both 64-hex and 16-hex peer IDs after favorite and route deletion")
    @MainActor
    func isBlocked_persistsAcrossColdRelaunchFor64HexAnd16HexPeerIDs() throws {
        let keychain = MockKeychain()
        let noiseKey = TestHelpers.generateRandomData(length: 32)
        let shortPeerID = PeerID(publicKey: noiseKey)
        let fullPeerID = PeerID(hexData: noiseKey)
        let fingerprint = noiseKey.sha256Fingerprint()
        let npub = try NostrIdentity.generate().npub
        let nostrHex = try #require(FavoritesPersistenceService.nostrPubkeyHex(from: npub))

        let favorites = FavoritesPersistenceService(keychain: keychain)
        #expect(favorites.establishMutualFavorite(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: npub,
            peerNickname: "OfflineRelaunchPeer"
        ))

        let identity1 = SecureIdentityStateManager(keychain)
        let service1 = UnifiedPeerService(
            meshService: MockTransport(),
            identityManager: identity1,
            favoritesService: favorites
        )
        #expect(service1.setBlocked(fullPeerID, blocked: true) == fingerprint)
        #expect(favorites.getFavoriteStatus(for: noiseKey) == nil)
        #expect(identity1.isNostrBlocked(pubkeyHexLowercased: nostrHex))

        // Simulate cold relaunch with fresh services over the same Keychain and no mesh snapshots.
        let reloadedFavorites = FavoritesPersistenceService(keychain: keychain)
        let reloadedIdentity = SecureIdentityStateManager(keychain)
        let service2 = UnifiedPeerService(
            meshService: MockTransport(),
            identityManager: reloadedIdentity,
            favoritesService: reloadedFavorites
        )

        #expect(service2.isBlocked(fullPeerID))
        #expect(service2.isBlocked(shortPeerID))
        #expect(service2.setBlocked(fullPeerID, blocked: false) == fingerprint)
        #expect(!service2.isBlocked(fullPeerID))
        #expect(!service2.isBlocked(shortPeerID))
        #expect(!reloadedIdentity.isNostrBlocked(pubkeyHexLowercased: nostrHex))
    }

    @Test("Blocking a one-sided favorite cancels queued offline favorite notifications")
    @MainActor
    func setBlocked_cancelsQueuedOfflineFavoriteNotification() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let sender = try NostrIdentity.generate()
            let recipient = try NostrIdentity.generate()
            let noiseKey = Data(repeating: 0x3D, count: 32)
            let shortPeerID = PeerID(publicKey: noiseKey)
            let fullPeerID = PeerID(hexData: noiseKey)
            let transport = MockTransport()
            let identity = TestIdentityManager()
            let favoritesService = FavoritesPersistenceService.shared
            let relaySubject = CurrentValueSubject<Bool, Never>(false)

            #expect(favoritesService.addFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: recipient.npub,
                peerNickname: "blocked-offline-fav"
            ))
            defer {
                favoritesService.removeFavorite(peerNoisePublicKey: noiseKey)
            }

            var sentEvents: [NostrEvent] = []
            let nostr = NostrTransport(
                keychain: MockKeychain(),
                idBridge: NostrIdentityBridge(keychain: MockKeychain()),
                dependencies: NostrTransport.Dependencies(
                    notificationCenter: .default,
                    loadFavorites: { favoritesService.favorites },
                    favoriteStatusForNoiseKey: { favoritesService.getFavoriteStatus(for: $0) },
                    favoriteStatusForPeerID: { favoritesService.getFavoriteStatus(forPeerID: $0) },
                    currentIdentity: { sender },
                    registerPendingGiftWrap: { _ in },
                    sendEvent: { sentEvents.append($0) },
                    scheduleAfter: { _, _ in },
                    relayConnectivity: { relaySubject.eraseToAnyPublisher() }
                )
            )
            let router = MessageRouter(transports: [transport, nostr])
            nostr.onRelayConnectivityChanged = { [weak router] connected in
                if connected {
                    router?.retryUnconfirmedNostrMessages(onRelayReconnect: true)
                }
            }
            defer { nostr.onRelayConnectivityChanged = nil }

            let service = UnifiedPeerService(
                meshService: transport,
                identityManager: identity
            )
            service.messageRouter = router
            let snapshots = [TransportPeerSnapshot(
                peerID: shortPeerID,
                nickname: "blocked-offline-fav",
                isConnected: false,
                noisePublicKey: noiseKey,
                lastSeen: Date()
            )]
            transport.updatePeerSnapshots(snapshots)
            service.didUpdatePeerSnapshots(snapshots)

            // Queue [FAVORITED] while offline, then block the peer before relays reconnect.
            router.sendFavoriteNotification(to: fullPeerID, isFavorite: true)
            let fp = service.setBlocked(shortPeerID, blocked: true)
            #expect(fp == noiseKey.sha256Fingerprint())
            #expect(favoritesService.getFavoriteStatus(for: noiseKey) == nil)

            // Reconnecting relays must not flush the canceled favorite control.
            relaySubject.send(true)
            try await Task.sleep(nanoseconds: 50_000_000)
            #expect(sentEvents.isEmpty)
            withExtendedLifetime((service, router, nostr)) {}
        }
    }

    @Test @MainActor
    func isBlocked_resolvesUncachedNoiseKeyAndShortPeerID() async {
        let transport = MockTransport()
        let identity = TestIdentityManager()
        let service = UnifiedPeerService(meshService: transport, identityManager: identity)

        // Full 64-hex Noise key (both unprefixed and noise:-prefixed) resolves
        // even when absent from fingerprintCache, meshService, and peerIndex.
        let noiseKey = Data(repeating: 0x6A, count: 32)
        let fullPeerID = PeerID(hexData: noiseKey)
        let prefixedPeerID = PeerID(str: "noise:" + noiseKey.hexEncodedString())
        let fingerprint = noiseKey.sha256Fingerprint()

        #expect(!service.isBlocked(fullPeerID))
        identity.setBlocked(fingerprint, isBlocked: true)
        #expect(service.getFingerprint(for: fullPeerID) == nil)
        #expect(service.isBlocked(fullPeerID))
        #expect(service.isBlocked(prefixedPeerID))

        identity.setBlocked(fingerprint, isBlocked: false)
        #expect(!service.isBlocked(fullPeerID))

        // 16-hex short peer ID resolves through persisted cryptographic identities
        // when not in fingerprintCache or live mesh snapshots.
        let shortKey = Data(repeating: 0x6B, count: 32)
        let shortPeerID = PeerID(publicKey: shortKey)
        let shortFP = shortKey.sha256Fingerprint()
        identity.upsertCryptographicIdentity(
            fingerprint: shortFP,
            noisePublicKey: shortKey,
            signingPublicKey: nil,
            claimedNickname: "blocked-short"
        )
        #expect(!service.isBlocked(shortPeerID))
        identity.setBlocked(shortFP, isBlocked: true)
        #expect(service.getFingerprint(for: shortPeerID) == nil)
        #expect(service.isBlocked(shortPeerID))
    }

    @Test @MainActor
    func updatePeers_filtersNostrBlockedAndFingerprintBlockedFavoritesAndRoutes() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let favoritesService = FavoritesPersistenceService.shared
            let transport = MockTransport()
            let identity = TestIdentityManager()
            let service = UnifiedPeerService(meshService: transport, identityManager: identity)
            let routeStore = NostrPeerRouteStore(keychain: MockKeychain(), persistsToDisk: false)
            service.configureNostrPeerRouteStore(routeStore)

            // 1. Mutual favorite whose favorite Nostr pubkey (Bech32 npub) is Nostr-blocked.
            let favBlockedKey = TestHelpers.generateRandomData(length: 32)
            let favBlockedNostr = try NostrIdentity.generate()
            favoritesService.establishMutualFavorite(
                peerNoisePublicKey: favBlockedKey,
                peerNostrPublicKey: favBlockedNostr.npub,
                peerNickname: "nostr-blocked-fav"
            )
            defer {
                favoritesService.updatePeerFavoritedUs(peerNoisePublicKey: favBlockedKey, favorited: false)
                favoritesService.removeFavorite(peerNoisePublicKey: favBlockedKey)
            }
            identity.setNostrBlocked(favBlockedNostr.publicKeyHex, isBlocked: true)

            // 2. Mutual favorite whose own npub is unblocked, but whose learned route pubkey is Nostr-blocked.
            let crossKey = TestHelpers.generateRandomData(length: 32)
            let crossFavNostr = try NostrIdentity.generate()
            let crossRouteNostr = try NostrIdentity.generate()
            favoritesService.establishMutualFavorite(
                peerNoisePublicKey: crossKey,
                peerNostrPublicKey: crossFavNostr.npub,
                peerNickname: "cross-blocked"
            )
            defer {
                favoritesService.updatePeerFavoritedUs(peerNoisePublicKey: crossKey, favorited: false)
                favoritesService.removeFavorite(peerNoisePublicKey: crossKey)
            }
            #expect(routeStore.upsert(
                noisePublicKey: crossKey,
                nostrPubkey: crossRouteNostr.publicKeyHex,
                nickname: "cross-blocked"
            ))
            identity.setNostrBlocked(crossRouteNostr.publicKeyHex, isBlocked: true)

            // 2b. Learned route whose route pubkey is unblocked, while a non-starred
            // favorites record for the same Noise key holds a Nostr-blocked pubkey.
            let routeCrossKey = TestHelpers.generateRandomData(length: 32)
            let routeCrossFavNostr = try NostrIdentity.generate()
            let routeCrossRouteNostr = try NostrIdentity.generate()
            favoritesService.updatePeerFavoritedUs(
                peerNoisePublicKey: routeCrossKey,
                favorited: true,
                peerNickname: "route-cross-blocked",
                peerNostrPublicKey: routeCrossFavNostr.npub
            )
            defer {
                favoritesService.updatePeerFavoritedUs(peerNoisePublicKey: routeCrossKey, favorited: false)
                favoritesService.removeFavorite(peerNoisePublicKey: routeCrossKey)
            }
            #expect(routeStore.upsert(
                noisePublicKey: routeCrossKey,
                nostrPubkey: routeCrossRouteNostr.publicKeyHex,
                nickname: "route-cross-blocked"
            ))
            identity.setNostrBlocked(routeCrossFavNostr.publicKeyHex, isBlocked: true)

            // 3. Fingerprint-blocked mutual favorite (set directly on identityManager without removing favorite).
            let fpBlockedKey = TestHelpers.generateRandomData(length: 32)
            let fpBlockedNostr = try NostrIdentity.generate()
            favoritesService.establishMutualFavorite(
                peerNoisePublicKey: fpBlockedKey,
                peerNostrPublicKey: fpBlockedNostr.npub,
                peerNickname: "fp-blocked-fav"
            )
            defer {
                favoritesService.updatePeerFavoritedUs(peerNoisePublicKey: fpBlockedKey, favorited: false)
                favoritesService.removeFavorite(peerNoisePublicKey: fpBlockedKey)
            }
            identity.setBlocked(fpBlockedKey.sha256Fingerprint(), isBlocked: true)

            // 4. Stale unreachable mesh entry for a Nostr-blocked route must not survive filtering.
            let staleRouteKey = TestHelpers.generateRandomData(length: 32)
            let staleRouteNostr = try NostrIdentity.generate()
            #expect(routeStore.upsert(
                noisePublicKey: staleRouteKey,
                nostrPubkey: staleRouteNostr.publicKeyHex,
                nickname: "stale-blocked-route"
            ))
            identity.setNostrBlocked(staleRouteNostr.publicKeyHex, isBlocked: true)

            // 5. Unblocked control route remains visible.
            let allowedKey = TestHelpers.generateRandomData(length: 32)
            let allowedNostr = try NostrIdentity.generate()
            #expect(routeStore.upsert(
                noisePublicKey: allowedKey,
                nostrPubkey: allowedNostr.publicKeyHex,
                nickname: "allowed-route"
            ))

            transport.updatePeerSnapshots([
                TransportPeerSnapshot(
                    peerID: PeerID(publicKey: staleRouteKey),
                    nickname: "stale-blocked-route",
                    isConnected: false,
                    noisePublicKey: staleRouteKey,
                    lastSeen: .distantPast
                )
            ])
            service.refreshPeers()

            #expect(!service.peers.contains(where: { $0.noisePublicKey == favBlockedKey }))
            #expect(!service.favorites.contains(where: { $0.noisePublicKey == favBlockedKey }))
            #expect(!service.peers.contains(where: { $0.noisePublicKey == crossKey }))
            #expect(!service.favorites.contains(where: { $0.noisePublicKey == crossKey }))
            #expect(!service.peers.contains(where: { $0.noisePublicKey == routeCrossKey }))
            #expect(!service.peers.contains(where: { $0.noisePublicKey == fpBlockedKey }))
            #expect(!service.favorites.contains(where: { $0.noisePublicKey == fpBlockedKey }))
            #expect(!service.peers.contains(where: { $0.noisePublicKey == staleRouteKey }))
            #expect(service.peers.contains(where: { $0.noisePublicKey == allowedKey }))

            // Unblocking restores the favorite cleanly.
            identity.setNostrBlocked(favBlockedNostr.publicKeyHex, isBlocked: false)
            service.refreshPeers()
            #expect(service.peers.contains(where: { $0.noisePublicKey == favBlockedKey }))
            #expect(service.favorites.contains(where: { $0.noisePublicKey == favBlockedKey }))
        }
    }

    @Test @MainActor
    func updatePeers_staleUnreachableMeshEntryDoesNotSuppressOfflineFavorite() async {
        await SharedStateTestGate.shared.withSharedAccess {
            let favoritesService = FavoritesPersistenceService.shared
            let transport = MockTransport()
            let identity = TestIdentityManager()
            let service = UnifiedPeerService(meshService: transport, identityManager: identity)

            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let shortID = PeerID(publicKey: noiseKey)
            let fullID = PeerID(hexData: noiseKey)
            favoritesService.addFavorite(peerNoisePublicKey: noiseKey, peerNickname: "one-sided-fav")
            defer {
                favoritesService.removeFavorite(peerNoisePublicKey: noiseKey)
            }

            // Stale unreachable mesh snapshot drops at the roster filter (no connected peer,
            // one-sided favorite without Nostr route), so it must not insert into
            // addedNoiseKeys and suppress the offline favorite record.
            let snapshots = [TransportPeerSnapshot(
                peerID: shortID,
                nickname: "one-sided-fav",
                isConnected: false,
                noisePublicKey: noiseKey,
                lastSeen: .distantPast
            )]
            transport.updatePeerSnapshots(snapshots)
            service.didUpdatePeerSnapshots(snapshots)

            #expect(!service.peers.contains(where: { $0.noisePublicKey == noiseKey }))
            let favRows = service.favorites.filter { $0.noisePublicKey == noiseKey }
            #expect(favRows.count == 1)
            #expect(favRows.first?.peerID == fullID)
            #expect(service.getPeer(by: fullID) != nil)
        }
    }

    @Test @MainActor
    func verifiedGroupNostrBinding_enforcesNostrBlockInUnifiedPeerServiceAndAssociatesOnMeshBlock() throws {
        let keychain = MockKeychain()
        let storageSuite = "unified-group-binding-\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: storageSuite) ?? .standard
        storage.removePersistentDomain(forName: storageSuite)
        defer { storage.removePersistentDomain(forName: storageSuite) }

        let transport = MockTransport()
        let identityManager = SecureIdentityStateManager(keychain)
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            transport: transport,
            locationManager: LocationChannelManager(storage: storage),
            userDefaults: storage,
            panicMediaWipe: {}
        )
        let myFP = vm.myNoiseFingerprint()

        // Peer favorited on BLE (no favorite npub) whose Nostr pubkey is proven via a shared group's SignedNostrBinding.
        let peerNoiseKey = TestHelpers.generateRandomData(length: 32)
        let peerSigningKey = TestHelpers.generateRandomData(length: 32)
        let peerFP = peerNoiseKey.sha256Fingerprint()
        let peerShort = PeerID(publicKey: peerNoiseKey)
        let peerFull = PeerID(hexData: peerNoiseKey)
        let peerNostr = try NostrIdentity.generate()
        identityManager.upsertCryptographicIdentity(
            fingerprint: peerFP,
            noisePublicKey: peerNoiseKey,
            signingPublicKey: peerSigningKey,
            claimedNickname: "GroupBoundFav"
        )
        #expect(FavoritesPersistenceService.shared.addFavorite(
            peerNoisePublicKey: peerNoiseKey,
            peerNickname: "GroupBoundFav"
        ))
        defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: peerNoiseKey) }

        let groupID = Data(repeating: 0x6C, count: 16)
        let group = BitchatGroup(
            groupID: groupID,
            name: "GroupBlockTest",
            epoch: 1,
            members: [
                GroupMember(fingerprint: myFP, signingKey: TestHelpers.generateRandomData(length: 32), nickname: "Me"),
                GroupMember(fingerprint: peerFP, signingKey: peerSigningKey, nickname: "GroupBoundFav")
            ],
            creatorFingerprint: myFP
        )
        #expect(vm.groupStore.upsert(group, key: Data(repeating: 0xCC, count: BitchatGroup.keyLength)))
        #expect(vm.groupStore.recordVerifiedMemberNostrPubkey(
            groupID: groupID,
            memberFingerprint: peerFP,
            signingKey: peerSigningKey,
            nostrPubkeyHex: peerNostr.publicKeyHex
        ))

        // 1. Nostr-blocking the group-proven pubkey hides the offline BLE favorite from UnifiedPeerService.favorites
        // and strips contact retention (50s > 45s unverified retention) on nearby BLE snapshots.
        identityManager.setNostrBlocked(peerNostr.publicKeyHex, isBlocked: true)
        vm.unifiedPeerService.refreshPeers()
        #expect(!vm.unifiedPeerService.favorites.contains(where: { $0.noisePublicKey == peerNoiseKey }))

        let anchorConnectedKey = TestHelpers.generateRandomData(length: 32)
        let now = Date()
        let snapshots = [
            TransportPeerSnapshot(
                peerID: PeerID(publicKey: anchorConnectedKey),
                nickname: "ConnectedAnchor",
                isConnected: true,
                noisePublicKey: anchorConnectedKey,
                lastSeen: now
            ),
            TransportPeerSnapshot(
                peerID: peerShort,
                nickname: "GroupBoundFav",
                isConnected: false,
                noisePublicKey: peerNoiseKey,
                lastSeen: now.addingTimeInterval(-50)
            )
        ]
        transport.updatePeerSnapshots(snapshots)
        vm.unifiedPeerService.didUpdatePeerSnapshots(snapshots)
        #expect(!vm.unifiedPeerService.peers.contains(where: { $0.peerID == peerShort }))

        // 2. Mesh-blocking via UnifiedPeerService.setBlocked also associates/clears the verified group Nostr key.
        identityManager.setNostrBlocked(peerNostr.publicKeyHex, isBlocked: false)
        #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: peerNostr.publicKeyHex))
        #expect(vm.unifiedPeerService.setBlocked(peerFull, blocked: true) == peerFP)
        #expect(identityManager.isNostrBlocked(pubkeyHexLowercased: peerNostr.publicKeyHex))
        #expect(vm.unifiedPeerService.setBlocked(peerFull, blocked: false) == peerFP)
        #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: peerNostr.publicKeyHex))

        // 3. ChatGroupContext favorite branches exclude Nostr-blocked and fingerprint-blocked favorites.
        let favNoiseKey = TestHelpers.generateRandomData(length: 32)
        let favFP = favNoiseKey.sha256Fingerprint()
        let favNostr = try NostrIdentity.generate()
        #expect(FavoritesPersistenceService.shared.establishMutualFavorite(
            peerNoisePublicKey: favNoiseKey,
            peerNostrPublicKey: favNostr.npub,
            peerNickname: "BlockedInviteFav"
        ))
        defer {
            FavoritesPersistenceService.shared.updatePeerFavoritedUs(peerNoisePublicKey: favNoiseKey, favorited: false)
            FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: favNoiseKey)
        }
        #expect(vm.nostrReachablePeerID(forFingerprint: favFP) == PeerID(hexData: favNoiseKey))
        #expect(vm.nostrPubkeyHex(forFingerprint: favFP) == favNostr.publicKeyHex.lowercased())

        identityManager.setNostrBlocked(favNostr.publicKeyHex, isBlocked: true)
        #expect(vm.nostrReachablePeerID(forFingerprint: favFP) == nil)
        #expect(vm.nostrPubkeyHex(forFingerprint: favFP) == nil)

        identityManager.setNostrBlocked(favNostr.publicKeyHex, isBlocked: false)
        identityManager.setBlocked(favFP, isBlocked: true)
        #expect(vm.nostrReachablePeerID(forFingerprint: favFP) == nil)
        #expect(vm.nostrPubkeyHex(forFingerprint: favFP) == nil)
    }

    @Test @MainActor
    func verifiedGroupNostrBinding_prefiltersUnrelatedContactsAndBuildsSingleSnapshotPerRefresh() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let keychain = MockKeychain()
            let storageSuite = "unified-group-binding-perf-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: storageSuite) ?? .standard
            storage.removePersistentDomain(forName: storageSuite)
            defer { storage.removePersistentDomain(forName: storageSuite) }

            let transport = MockTransport()
            let identityManager = TestIdentityManager()
            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: identityManager,
                transport: transport,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let myFP = vm.myNoiseFingerprint()

            // Build a group with 16 verified SignedNostrBinding members.
            var members: [GroupMember] = [
                GroupMember(fingerprint: myFP, signingKey: TestHelpers.generateRandomData(length: 32), nickname: "Me")
            ]
            var groupMemberRecords: [(noiseKey: Data, signingKey: Data, fp: String, nostrHex: String)] = []
            for idx in 0..<16 {
                let noiseKey = TestHelpers.generateRandomData(length: 32)
                let signingKey = TestHelpers.generateRandomData(length: 32)
                let fp = noiseKey.sha256Fingerprint()
                let nostr = try NostrIdentity.generate()
                identityManager.upsertCryptographicIdentity(
                    fingerprint: fp,
                    noisePublicKey: noiseKey,
                    signingPublicKey: signingKey,
                    claimedNickname: "Member\(idx)"
                )
                members.append(GroupMember(fingerprint: fp, signingKey: signingKey, nickname: "Member\(idx)"))
                groupMemberRecords.append((noiseKey, signingKey, fp, nostr.publicKeyHex))
            }

            let groupID = Data(repeating: 0x6D, count: 16)
            let group = BitchatGroup(
                groupID: groupID,
                name: "LargeBindingGroup",
                epoch: 1,
                members: members,
                creatorFingerprint: myFP
            )
            #expect(vm.groupStore.upsert(group, key: Data(repeating: 0xCD, count: BitchatGroup.keyLength)))
            for record in groupMemberRecords {
                #expect(vm.groupStore.recordVerifiedMemberNostrPubkey(
                    groupID: groupID,
                    memberFingerprint: record.fp,
                    signingKey: record.signingKey,
                    nostrPubkeyHex: record.nostrHex
                ))
            }

            // Populate 25 unrelated offline contacts with full 64-hex Noise-key PeerIDs via NostrPeerRouteStore,
            // plus 1 route for group member 0 (with a distinct route pubkey so blocking member 0's group pubkey
            // must come from the verified group binding).
            var unrelatedNoiseKeys: [Data] = []
            for idx in 0..<25 {
                let noiseKey = TestHelpers.generateRandomData(length: 32)
                let nostr = try NostrIdentity.generate()
                #expect(vm.nostrPeerRouteStore.upsert(
                    noisePublicKey: noiseKey,
                    nostrPubkey: nostr.publicKeyHex,
                    nickname: "Unrelated\(idx)"
                ))
                unrelatedNoiseKeys.append(noiseKey)
            }
            let member0RouteNostr = try NostrIdentity.generate()
            #expect(vm.nostrPeerRouteStore.upsert(
                noisePublicKey: groupMemberRecords[0].noiseKey,
                nostrPubkey: member0RouteNostr.publicKeyHex,
                nickname: "Member0Route"
            ))

            // 1. Direct point lookup for an unrelated full Noise-key PeerID prefilters before verification
            // (both with and without resolvedFingerprint), performing zero identity prefix lookups.
            let sampleUnrelatedKey = unrelatedNoiseKeys[0]
            let sampleUnrelatedFullID = PeerID(hexData: sampleUnrelatedKey)
            let sampleUnrelatedFP = sampleUnrelatedKey.sha256Fingerprint()
            identityManager.resetLookupCounts()
            #expect(vm.verifiedGroupMemberNostrPubkeys(for: sampleUnrelatedFullID, resolvedFingerprint: sampleUnrelatedFP).isEmpty)
            #expect(vm.verifiedGroupMemberNostrPubkeys(for: sampleUnrelatedFullID).isEmpty)
            #expect(identityManager.cryptoPrefixLookupCount == 0)

            // Matching member still resolves its verified group Nostr pubkey with a single lookup.
            let member0FullID = PeerID(hexData: groupMemberRecords[0].noiseKey)
            #expect(
                vm.verifiedGroupMemberNostrPubkeys(for: member0FullID, resolvedFingerprint: groupMemberRecords[0].fp)
                    == [groupMemberRecords[0].nostrHex.lowercased()]
            )
            #expect(identityManager.cryptoPrefixLookupCount == 1)

            // 2. Empty Nostr blocklist: refreshPeers() skips group binding verification entirely.
            identityManager.resetLookupCounts()
            vm.unifiedPeerService.refreshPeers()
            #expect(identityManager.cryptoPrefixLookupCount == 0)
            #expect(vm.unifiedPeerService.peers.contains(where: { $0.peerID == member0FullID }))

            // 3. Non-empty Nostr blocklist: refreshPeers() builds one snapshot (16 verified member lookups total,
            // not 26 * 16 = 416) and hides the contact whose group-proven Nostr pubkey is blocked.
            identityManager.setNostrBlocked(groupMemberRecords[0].nostrHex, isBlocked: true)
            identityManager.resetLookupCounts()
            vm.unifiedPeerService.refreshPeers()
            #expect(identityManager.cryptoPrefixLookupCount == groupMemberRecords.count)
            #expect(!vm.unifiedPeerService.peers.contains(where: { $0.peerID == member0FullID }))
            #expect(vm.unifiedPeerService.peers.contains(where: { $0.peerID == sampleUnrelatedFullID }))
        }
    }
}

private final class TestIdentityManager: SecureIdentityStateManagerProtocol {
    private var socialIdentities: [String: SocialIdentity] = [:]
    private var cryptoIdentities: [String: CryptographicIdentity] = [:]
    private var favorites: Set<String> = []
    private var blockedNostr: Set<String> = []
    private var blockedNostrByFingerprint: [String: Set<String>] = [:]
    private var verified: Set<String> = []
    private(set) var cryptoPrefixLookupCount = 0

    func resetLookupCounts() {
        cryptoPrefixLookupCount = 0
    }

    func forceSave() {}

    func getSocialIdentity(for fingerprint: String) -> SocialIdentity? {
        socialIdentities[fingerprint]
    }

    func getBlockedSocialIdentities() -> [SocialIdentity] {
        socialIdentities.values.filter(\.isBlocked)
    }

    func upsertCryptographicIdentity(fingerprint: String, noisePublicKey: Data, signingPublicKey: Data?, claimedNickname: String?) {
        let existing = cryptoIdentities[fingerprint]
        cryptoIdentities[fingerprint] = CryptographicIdentity(
            fingerprint: fingerprint,
            publicKey: noisePublicKey,
            signingPublicKey: signingPublicKey ?? existing?.signingPublicKey,
            firstSeen: existing?.firstSeen ?? Date()
        )
    }

    func getCryptoIdentitiesByPeerIDPrefix(_ peerID: PeerID) -> [CryptographicIdentity] {
        cryptoPrefixLookupCount += 1
        guard peerID.isShort else { return [] }
        return cryptoIdentities.values.filter { String($0.fingerprint.prefix(16)) == peerID.id }
    }

    func updateSocialIdentity(_ identity: SocialIdentity) {
        socialIdentities[identity.fingerprint] = identity
    }

    func isBlocked(fingerprint: String) -> Bool {
        socialIdentities[fingerprint]?.isBlocked ?? false
    }

    func setBlocked(_ fingerprint: String, isBlocked: Bool) {
        var identity = socialIdentities[fingerprint] ?? SocialIdentity(
            fingerprint: fingerprint,
            localPetname: nil,
            claimedNickname: "",
            trustLevel: .unknown,
            isFavorite: false,
            isBlocked: false,
            notes: nil
        )
        identity.isBlocked = isBlocked
        socialIdentities[fingerprint] = identity
        if !isBlocked, let associated = blockedNostrByFingerprint.removeValue(forKey: fingerprint) {
            for hex in associated where !blockedNostrByFingerprint.values.contains(where: { $0.contains(hex) }) {
                blockedNostr.remove(hex)
            }
        }
    }

    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool {
        blockedNostr.contains(pubkeyHexLowercased.lowercased())
    }

    func setNostrBlocked(_ pubkeyHexLowercased: String, isBlocked: Bool) {
        let key = pubkeyHexLowercased.lowercased()
        if isBlocked {
            blockedNostr.insert(key)
        } else {
            blockedNostr.remove(key)
            for (fp, var keys) in blockedNostrByFingerprint where keys.remove(key) != nil {
                if keys.isEmpty {
                    blockedNostrByFingerprint.removeValue(forKey: fp)
                } else {
                    blockedNostrByFingerprint[fp] = keys
                }
            }
        }
    }

    func setAssociatedNostrBlock(forFingerprint fingerprint: String, nostrPubkeyHex: String) {
        let key = nostrPubkeyHex.lowercased()
        blockedNostr.insert(key)
        blockedNostrByFingerprint[fingerprint, default: []].insert(key)
    }

    func getBlockedNostrPubkeys() -> Set<String> {
        blockedNostr
    }

    func clearAllIdentityData() {
        socialIdentities.removeAll()
        cryptoIdentities.removeAll()
        favorites.removeAll()
        blockedNostr.removeAll()
        blockedNostrByFingerprint.removeAll()
        verified.removeAll()
    }

    func markPrivateMediaCapable(fingerprint: String) {}
    func hasObservedPrivateMediaCapability(fingerprint: String) -> Bool { false }
    func bindAuthenticatedSigningPublicKey(_ signingPublicKey: Data, fingerprint: String) {}
    func bindVouchedSigningPublicKey(_ signingPublicKey: Data, fingerprint: String) {}
    func authenticatedSigningPublicKey(forFingerprint fingerprint: String) -> Data? { nil }

    func setVerified(fingerprint: String, verified: Bool) {
        if verified {
            self.verified.insert(fingerprint)
        } else {
            self.verified.remove(fingerprint)
        }
    }

    func isVerified(fingerprint: String) -> Bool {
        verified.contains(fingerprint)
    }

    func getVerifiedFingerprints() -> Set<String> {
        verified
    }

    // MARK: Vouching (unused by these tests)

    @discardableResult
    func recordVouch(voucheeFingerprint: String, voucherFingerprint: String, timestamp: Date) -> Bool {
        false
    }

    func validVouchers(for fingerprint: String) -> [VouchRecord] {
        []
    }

    func isVouched(fingerprint: String) -> Bool {
        false
    }

    func lastVouchBatchSent(to fingerprint: String) -> Date? {
        nil
    }

    func markVouchBatchSent(to fingerprint: String, at date: Date) {}

    func signingPublicKey(forFingerprint fingerprint: String) -> Data? {
        nil
    }

    func mostRecentlyVerifiedFingerprints(limit: Int, excluding fingerprint: String) -> [String] {
        []
    }
}
