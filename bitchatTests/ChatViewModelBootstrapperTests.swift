//
// ChatViewModelBootstrapperTests.swift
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
struct ChatViewModelBootstrapperTests {

    /// Nicknames name the authors of messages on screen, including replayed
    /// history from people no longer present. Roster publishes prune presence
    /// state (teleport markers) but must keep those names resolvable for
    /// /msg, /block, autocomplete and DM headers.
    @Test func rosterPublishesKeepNicknamesOfAuthorsWhoAreNotPresent() async {
        let viewModel = makeViewModel()
        // The initial (mesh) channel arrives asynchronously and resets the
        // tracker; let startup settle first.
        await drainMainQueue()

        let geohash = "u4pruyd"
        viewModel.currentGeohash = geohash
        viewModel.participantTracker.setActiveGeohash(geohash)
        let author = String(repeating: "a", count: 64)
        // A replayed message from ten minutes ago: named, but not present.
        viewModel.setGeoNickname("troll", forPubkey: author)
        viewModel.participantTracker.recordParticipant(pubkeyHex: author, seenAt: Date().addingTimeInterval(-600))

        // Someone else arrives, so the roster publishes and the prune runs.
        let newcomer = String(repeating: "b", count: 64)
        viewModel.participantTracker.recordParticipant(pubkeyHex: newcomer)
        await viewModel.participantTracker.pendingRefreshTask?.value
        #expect(viewModel.participantTracker.visiblePeople.map(\.id) == [newcomer])

        #expect(viewModel.geoNicknames[author] == "troll")
    }

    /// Teleport markers follow the roster, which prunes them only as it
    /// changes. A teleport tag replayed from before the activity window must
    /// not mark its absent author: the marker would wait for them, and when
    /// they came back, no longer teleported, they'd still be badged.
    @Test func expiredReplayedTeleportTagDoesNotFollowItsAuthorBackIn() async throws {
        let viewModel = makeViewModel()
        await drainMainQueue()

        let geohash = "u4pruyd"
        viewModel.currentGeohash = geohash
        viewModel.participantTracker.setActiveGeohash(geohash)
        let sender = try NostrIdentity.generate()
        // Replayed on join: a message they sent teleported, ten minutes ago.
        let replayed = try NostrEvent(
            pubkey: sender.publicKeyHex,
            createdAt: Date().addingTimeInterval(-600),
            kind: .ephemeralEvent,
            tags: [["g", geohash], ["t", "teleport"]],
            content: "from earlier"
        ).sign(with: sender.schnorrSigningKey())
        viewModel.nostrCoordinator.inbound.handleNostrEvent(replayed, isHistoryReplay: true)
        await drainMainQueue()

        // They come back, live and local.
        let live = try NostrProtocol.createEphemeralGeohashEvent(
            content: "back",
            geohash: geohash,
            senderIdentity: sender
        )
        viewModel.nostrCoordinator.inbound.handleNostrEvent(live)
        await viewModel.participantTracker.pendingRefreshTask?.value

        let key = sender.publicKeyHex.lowercased()
        #expect(viewModel.participantTracker.visiblePeople.map(\.id) == [key])
        #expect(!viewModel.teleportedGeo.contains(key))
    }

    @Test func teleportedChannelKeepsSelfTeleportBadgeWhenAvailableChannelsAreEmpty() async throws {
        let viewModel = makeViewModel()
        await drainMainQueue()

        let geohash = "u4pru"
        let channel = GeohashChannel(level: .city, geohash: geohash)
        let selfKey = try viewModel.idBridge.deriveIdentity(forGeohash: geohash).publicKeyHex.lowercased()

        #expect(viewModel.locationManager.availableChannels.isEmpty)
        viewModel.locationManager.markTeleported(for: geohash, true)
        viewModel.locationManager.select(.location(channel))
        await drainMainQueue()

        await viewModel.participantTracker.pendingRefreshTask?.value
        #expect(viewModel.locationManager.teleported)
        #expect(viewModel.teleportedGeo.contains(selfKey))
    }

    @Test func switchingChannelsPrunesOnlyDepartedTeleportBadges() async {
        let viewModel = makeViewModel()
        await TestHelpers.waitForMainQueueTurn()
        let tracker = viewModel.participantTracker
        let departing = String(repeating: "a", count: 64)
        let arriving = String(repeating: "b", count: 64)
        tracker.setActiveGeohash("u4pru")
        tracker.recordParticipant(pubkeyHex: departing)
        viewModel.nostrCoordinator.presence.markPeerTeleported(departing)
        await tracker.pendingRefreshTask?.value
        #expect(viewModel.teleportedGeo == [departing])

        tracker.setActiveGeohash(nil)
        #expect(viewModel.teleportedGeo.isEmpty)
        tracker.setActiveGeohash("9q8yy")
        tracker.recordParticipant(pubkeyHex: arriving)
        viewModel.nostrCoordinator.presence.markPeerTeleported(arriving)
        await tracker.pendingRefreshTask?.value
        #expect(viewModel.teleportedGeo == [arriving])

        tracker.removeParticipant(pubkeyHex: arriving)
        #expect(viewModel.teleportedGeo.isEmpty)
    }

    @Test func switchingBeforeFirstRosterPublicationRetiresIncomingBadge() async throws {
        let viewModel = makeViewModel()
        await TestHelpers.waitForMainQueueTurn()
        let tracker = viewModel.participantTracker
        let geohash = "u4pru"
        viewModel.currentGeohash = geohash
        tracker.setActiveGeohash(geohash)
        let sender = try NostrIdentity.generate()
        let arrival = try NostrProtocol.createEphemeralGeohashEvent(
            content: "",
            geohash: geohash,
            senderIdentity: sender,
            teleported: true
        )
        viewModel.nostrCoordinator.inbound.handleNostrEvent(arrival)
        let batch = try #require(tracker.pendingRefreshTask)
        #expect(viewModel.teleportedGeo == [sender.publicKeyHex.lowercased()])
        tracker.setActiveGeohash(nil)
        await batch.value
        #expect(batch.isCancelled)
        #expect(viewModel.teleportedGeo.isEmpty)
        #expect(tracker.visiblePeople.isEmpty)
    }

    @Test func nostrBlockedContactSuppressesBLEFavoriteControlsAndPrunesQueuedTogglesImmediately() async throws {
        let keychain = MockKeychain()
        let identityManager = SecureIdentityStateManager(keychain)
        let ble = MockTransport()
        let locationSuite = "ChatViewModelBootstrapperTests.block.\(UUID().uuidString)"
        let storage = try #require(UserDefaults(suiteName: locationSuite))
        storage.removePersistentDomain(forName: locationSuite)
        defer { storage.removePersistentDomain(forName: locationSuite) }

        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            transport: ble,
            locationManager: LocationChannelManager(storage: storage),
            userDefaults: storage,
            panicMediaWipe: {}
        )
        await drainMainQueue()

        let peerNostr = try NostrIdentity.generate()
        let noiseKey = Data(repeating: 0x7E, count: 32)
        let shortPeerID = PeerID(publicKey: noiseKey)
        let fullPeerID = PeerID(hexData: noiseKey)

        viewModel.nostrPeerRouteStore.upsert(
            noisePublicKey: noiseKey,
            nostrPubkey: peerNostr.publicKeyHex,
            nickname: "RoutePeer"
        )
        viewModel.syncDirectNostrRoutes()

        // 1. Queue [FAVORITED] while offline under shortPeerID, then Nostr-block and
        //    immediately unblock synchronously: the block observer must eagerly prune
        //    the pre-block queued notification so it cannot resurrect on BLE connect.
        viewModel.messageRouter.sendFavoriteNotification(to: shortPeerID, isFavorite: true)
        identityManager.setNostrBlocked(peerNostr.publicKeyHex, isBlocked: true)
        identityManager.setNostrBlocked(peerNostr.publicKeyHex, isBlocked: false)

        ble.connectedPeers.insert(shortPeerID)
        viewModel.messageRouter.flushOutbox(for: shortPeerID)
        #expect(ble.sentFavoriteNotifications.isEmpty)

        // 2. Re-block the Nostr pubkey (which strips the supplemental route from
        //    NostrTransport so liveNpub resolves to nil) while BLE is connected:
        //    direct BLE favorite notifications must still be suppressed for both
        //    shortPeerID and fullPeerID.
        identityManager.setNostrBlocked(peerNostr.publicKeyHex, isBlocked: true)
        viewModel.syncDirectNostrRoutes()
        #expect(viewModel.messageRouter.nostrTransport?.favoriteNotificationNpub(for: shortPeerID) == nil)

        viewModel.messageRouter.sendFavoriteNotification(to: shortPeerID, isFavorite: true)
        viewModel.messageRouter.sendFavoriteNotification(to: fullPeerID, isFavorite: false)
        viewModel.messageRouter.flushOutbox(for: shortPeerID)
        #expect(ble.sentFavoriteNotifications.isEmpty)

        // 3. A BLE peer whose Nostr key is known ONLY through a cryptographically
        //    verified group SignedNostrBinding (no nostrPeerRouteStore or favorite
        //    npub) must still be suppressed on BLE after syncDirectNostrRoutes()
        //    strips the live supplemental route, while an unverified group member
        //    routing hint must NOT be able to falsely block an honest peer.
        let groupPeerNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let groupPeerSign = Curve25519.Signing.PrivateKey()
        let groupPeerFP = groupPeerNoise.sha256Fingerprint()
        let groupPeerShortID = PeerID(publicKey: groupPeerNoise)
        let groupPeerFullID = PeerID(hexData: groupPeerNoise)
        let groupPeerNostr = try NostrIdentity.generate()

        let honestNoise = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let honestSign = Curve25519.Signing.PrivateKey()
        let honestFP = honestNoise.sha256Fingerprint()
        let honestShortID = PeerID(publicKey: honestNoise)
        let framedBlockedNostr = try NostrIdentity.generate()

        for (fp, nk, sk, name) in [
            (groupPeerFP, groupPeerNoise, groupPeerSign.publicKey.rawRepresentation, "GroupPeer"),
            (honestFP, honestNoise, honestSign.publicKey.rawRepresentation, "HonestPeer")
        ] {
            identityManager.upsertCryptographicIdentity(
                fingerprint: fp,
                noisePublicKey: nk,
                signingPublicKey: sk,
                claimedNickname: name
            )
        }

        let groupID = Data((0..<16).map(UInt8.init))
        let groupKey = Data(repeating: 0x5A, count: 32)
        let group = BitchatGroup(
            groupID: groupID,
            name: "shared-group",
            epoch: 1,
            members: [
                GroupMember(
                    fingerprint: ble.noiseIdentityFingerprint(),
                    signingKey: ble.noiseSigningPublicKeyData(),
                    nickname: "Me"
                ),
                GroupMember(
                    fingerprint: groupPeerFP,
                    signingKey: groupPeerSign.publicKey.rawRepresentation,
                    nickname: "GroupPeer"
                ),
                GroupMember(
                    fingerprint: honestFP,
                    signingKey: honestSign.publicKey.rawRepresentation,
                    nickname: "HonestPeer",
                    nostrPubkeyHex: framedBlockedNostr.publicKeyHex
                )
            ],
            creatorFingerprint: ble.noiseIdentityFingerprint()
        )
        #expect(viewModel.groupStore.upsert(group, key: groupKey))

        let binding = try #require(GroupCrypto.makeSignedNostrBinding(
            senderSigningKey: groupPeerSign.publicKey.rawRepresentation,
            nostrIdentity: groupPeerNostr,
            signWithEd25519: { try? groupPeerSign.signature(for: $0) }
        ))
        let sealedGroupMsg = try GroupCrypto.sealMessage(
            content: "prove binding",
            messageID: "group-bind-1",
            senderNickname: "GroupPeer",
            senderSigningKey: groupPeerSign.publicKey.rawRepresentation,
            senderNostrBinding: binding,
            timestampMs: UInt64(Date().timeIntervalSince1970 * 1000),
            groupID: groupID,
            epoch: 1,
            key: groupKey,
            sign: { try? groupPeerSign.signature(for: $0) }
        )
        viewModel.groupCoordinator.handleGroupMessagePayload(sealedGroupMsg, timestamp: Date())
        #expect(viewModel.computedDirectNostrRoutes()[groupPeerShortID] == groupPeerNostr.publicKeyHex.lowercased())

        ble.connectedPeers.formUnion([groupPeerShortID, honestShortID])
        let snapshots = [
            TransportPeerSnapshot(
                peerID: groupPeerShortID,
                nickname: "GroupPeer",
                isConnected: true,
                noisePublicKey: groupPeerNoise,
                lastSeen: Date()
            ),
            TransportPeerSnapshot(
                peerID: honestShortID,
                nickname: "HonestPeer",
                isConnected: true,
                noisePublicKey: honestNoise,
                lastSeen: Date()
            )
        ]
        ble.updatePeerSnapshots(snapshots)
        viewModel.unifiedPeerService.didUpdatePeerSnapshots(snapshots)

        identityManager.setNostrBlocked(groupPeerNostr.publicKeyHex, isBlocked: true)
        identityManager.setNostrBlocked(framedBlockedNostr.publicKeyHex, isBlocked: true)
        #expect(viewModel.messageRouter.nostrTransport?.favoriteNotificationNpub(for: groupPeerShortID) == nil)

        #expect(!viewModel.unifiedPeerService.toggleFavorite(groupPeerShortID))
        viewModel.messageRouter.sendFavoriteNotification(to: groupPeerShortID, isFavorite: true)
        viewModel.messageRouter.sendFavoriteNotification(to: groupPeerFullID, isFavorite: false)
        #expect(ble.sentFavoriteNotifications.isEmpty)

        // Unverified group memberRouting hint cannot frame HonestPeer as blocked.
        viewModel.messageRouter.sendFavoriteNotification(to: honestShortID, isFavorite: true)
        #expect(ble.sentFavoriteNotifications.map(\.peerID) == [honestShortID])
    }

    /// A private location manager: the shared one is switched by other
    /// suites running in parallel, and a switch clears nicknames and
    /// teleport markers.
    private func makeViewModel() -> ChatViewModel {
        let keychain = MockKeychain()
        let locationSuite = "ChatViewModelBootstrapperTests.\(UUID().uuidString)"
        let locationStorage = UserDefaults(suiteName: locationSuite) ?? .standard
        locationStorage.removePersistentDomain(forName: locationSuite)
        return ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: locationStorage),
            userDefaults: locationStorage,
            panicMediaWipe: {}
        )
    }

    private func drainMainQueue() async {
        for _ in 0..<4 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
}
