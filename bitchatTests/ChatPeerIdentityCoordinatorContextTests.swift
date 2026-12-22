//
// ChatPeerIdentityCoordinatorContextTests.swift
// bitchatTests
//
// Exercises `ChatPeerIdentityCoordinator` against a mock
// `ChatPeerIdentityContext` — proving the coordinator works without a
// `ChatViewModel`, following the `ChatDeliveryCoordinatorContextTests` /
// `ChatPrivateConversationCoordinatorContextTests` exemplars.
//

import Testing
import Foundation
import BitFoundation
@testable import bitchat

// MARK: - Mock Context

/// Lightweight stand-in for `ChatPeerIdentityContext` proving that
/// `ChatPeerIdentityCoordinator` is testable without a `ChatViewModel`.
@MainActor
private final class MockChatPeerIdentityContext: ChatPeerIdentityContext {
    // Conversation state
    var privateChats: [PeerID: [BitchatMessage]] = [:]
    var unreadPrivateMessages: Set<PeerID> = []
    var selectedPrivateChatPeer: PeerID?
    var selectedPrivateChatFingerprint: String?
    var myPeerID = PeerID(str: "0011223344556677")
    var activeChannel: ChannelID = .mesh
    private(set) var systemMessages: [String] = []

    func addSystemMessage(_ content: String) { systemMessages.append(content) }

    // Conversation store intents (mirror `ConversationStore` migrate
    // semantics: dedup by ID, timestamp order, unread carried, old chat
    // removed) while recording calls for assertions.
    private(set) var migratedChats: [(from: PeerID, to: PeerID)] = []

    func markPrivateChatRead(_ peerID: PeerID) {
        unreadPrivateMessages.remove(peerID)
    }

    func markPrivateChatUnread(_ peerID: PeerID) {
        unreadPrivateMessages.insert(peerID)
    }

    @discardableResult
    func appendPrivateMessage(_ message: BitchatMessage, to peerID: PeerID) -> Bool {
        var chat = privateChats[peerID] ?? []
        guard !chat.contains(where: { $0.id == message.id }) else { return false }
        let index = chat.firstIndex(where: { $0.timestamp > message.timestamp }) ?? chat.count
        chat.insert(message, at: index)
        privateChats[peerID] = chat
        return true
    }

    func migratePrivateChat(from oldPeerID: PeerID, to newPeerID: PeerID) {
        migratedChats.append((oldPeerID, newPeerID))
        guard oldPeerID != newPeerID, let source = privateChats[oldPeerID] else { return }
        var destination = privateChats[newPeerID] ?? []
        for message in source where !destination.contains(where: { $0.id == message.id }) {
            let index = destination.firstIndex(where: { $0.timestamp > message.timestamp }) ?? destination.count
            destination.insert(message, at: index)
        }
        privateChats[newPeerID] = destination
        privateChats.removeValue(forKey: oldPeerID)
        if unreadPrivateMessages.remove(oldPeerID) != nil {
            unreadPrivateMessages.insert(newPeerID)
        }
    }

    // Private chat session lifecycle
    private(set) var consolidatedPeers: [PeerID] = []
    private(set) var begunChatSessions: [PeerID] = []
    private(set) var markedReadPeers: [PeerID] = []

    @discardableResult
    func consolidatePrivateMessages(for peerID: PeerID) -> Bool {
        consolidatedPeers.append(peerID)
        return false
    }

    func beginPrivateChatSession(with peerID: PeerID) {
        begunChatSessions.append(peerID)
    }

    func markPrivateMessagesAsRead(from peerID: PeerID) { markedReadPeers.append(peerID) }

    // Unified peer service
    var connectedPeers: Set<PeerID> = []
    var peersByID: [PeerID: BitchatPeer] = [:]
    var blockedPeers: Set<PeerID> = []
    var fingerprintsByPeerID: [PeerID: String] = [:]
    var peerIDsByNickname: [String: PeerID] = [:]

    func unifiedPeer(for peerID: PeerID) -> BitchatPeer? { peersByID[peerID] }
    func unifiedIsBlocked(_ peerID: PeerID) -> Bool { blockedPeers.contains(peerID) }
    func unifiedFingerprint(for peerID: PeerID) -> String? { fingerprintsByPeerID[peerID] }
    func unifiedPeerID(forNickname nickname: String) -> PeerID? { peerIDsByNickname[nickname] }

    // Mesh & Noise sessions
    var reachablePeers: Set<PeerID> = []
    var nicknamesByPeerID: [PeerID: String] = [:]
    var noiseSessionStates: [PeerID: LazyHandshakeState] = [:]
    var establishedNoiseSessions: Set<PeerID> = []
    var activeNoiseSessions: Set<PeerID> = []
    var myNoiseFingerprint = "my-fingerprint"
    private(set) var triggeredHandshakes: [PeerID] = []

    func isPeerConnected(_ peerID: PeerID) -> Bool { connectedPeers.contains(peerID) }
    func isPeerReachable(_ peerID: PeerID) -> Bool {
        reachablePeers.contains(peerID) || connectedPeers.contains(peerID)
    }
    func peerNickname(for peerID: PeerID) -> String? { nicknamesByPeerID[peerID] }
    func meshPeerNicknames() -> [PeerID: String] { nicknamesByPeerID }
    func noiseSessionState(for peerID: PeerID) -> LazyHandshakeState {
        noiseSessionStates[peerID] ?? .none
    }
    func triggerHandshake(with peerID: PeerID) { triggeredHandshakes.append(peerID) }
    func hasEstablishedNoiseSession(with peerID: PeerID) -> Bool {
        establishedNoiseSessions.contains(peerID)
    }
    func hasNoiseSession(with peerID: PeerID) -> Bool { activeNoiseSessions.contains(peerID) }
    func noiseIdentityFingerprint() -> String { myNoiseFingerprint }

    // Identity store (fingerprints & encryption status)
    var verifiedFingerprintSet: Set<String> = []
    var socialIdentitiesByFingerprint: [String: SocialIdentity] = [:]
    private(set) var storedFingerprints: [(fingerprint: String, peerID: PeerID)] = []
    private(set) var encryptionStatuses: [PeerID: EncryptionStatus?] = [:]
    private(set) var cachedEncryptionStatuses: [PeerID: EncryptionStatus] = [:]
    private(set) var invalidatedEncryptionCachePeers: [PeerID?] = []

    func setStoredFingerprint(_ fingerprint: String, for peerID: PeerID) {
        storedFingerprints.append((fingerprint, peerID))
        fingerprintsByPeerID[peerID] = fingerprint
    }

    func isVerifiedFingerprint(_ fingerprint: String) -> Bool {
        verifiedFingerprintSet.contains(fingerprint)
    }

    func setEncryptionStatus(_ status: EncryptionStatus?, for peerID: PeerID) {
        encryptionStatuses[peerID] = status
    }

    func cachedEncryptionStatus(for peerID: PeerID) -> EncryptionStatus? {
        cachedEncryptionStatuses[peerID]
    }

    func setCachedEncryptionStatus(_ status: EncryptionStatus, for peerID: PeerID) {
        cachedEncryptionStatuses[peerID] = status
    }

    func invalidateStoredEncryptionCache(for peerID: PeerID?) {
        invalidatedEncryptionCachePeers.append(peerID)
        if let peerID {
            cachedEncryptionStatuses.removeValue(forKey: peerID)
        } else {
            cachedEncryptionStatuses.removeAll()
        }
    }

    func socialIdentity(forFingerprint fingerprint: String) -> SocialIdentity? {
        socialIdentitiesByFingerprint[fingerprint]
    }

    // Geohash & Nostr
    var geoNicknames: [String: String] = [:]
    var nostrKeyMapping: [PeerID: String] = [:]
    var geoDMGeohashes: [PeerID: String] = [:]
    var geohashPeople: [GeoPerson] = []
    private(set) var registeredNostrKeyMappings: [(pubkey: String, peerID: PeerID)] = []
    private(set) var registeredGeoDMGeohashes: [PeerID: String] = [:]

    func geohashForGeoDM(_ peerID: PeerID) -> String? { geoDMGeohashes[peerID] }

    func visibleGeohashPeople() -> [GeoPerson] { geohashPeople }

    func registerNostrKeyMapping(_ pubkey: String, for peerID: PeerID) {
        nostrKeyMapping[peerID] = pubkey
        registeredNostrKeyMappings.append((pubkey, peerID))
    }

    func registerGeoDMGeohash(_ geohash: String, for peerID: PeerID) {
        registeredGeoDMGeohashes[peerID] = geohash
    }

    // Favorites
    var favoriteRelationshipsByNoiseKey: [Data: FavoritesPersistenceService.FavoriteRelationship] = [:]
    var favoriteRelationshipsByPeerID: [PeerID: FavoritesPersistenceService.FavoriteRelationship] = [:]
    var nostrRoutesByPeerID: [PeerID: NostrPeerRouteStore.Route] = [:]
    var knownOfflineNoiseKeysByShortPeerID: [PeerID: Data] = [:]
    var accountDMNoiseKeysByPeerID: [PeerID: Data] = [:]
    var verifiedGroupMemberNostrPubkeysByNoiseKey: [Data: String] = [:]

    func favoriteRelationship(forNoiseKey noiseKey: Data) -> FavoritesPersistenceService.FavoriteRelationship? {
        favoriteRelationshipsByNoiseKey[noiseKey]
    }

    func favoriteRelationship(forPeerID peerID: PeerID) -> FavoritesPersistenceService.FavoriteRelationship? {
        favoriteRelationshipsByPeerID[peerID]
    }

    func nostrRoute(forPeerID peerID: PeerID) -> NostrPeerRouteStore.Route? {
        nostrRoutesByPeerID[peerID]
    }

    func knownOfflineNoiseKey(forShortPeerID peerID: PeerID) -> Data? {
        knownOfflineNoiseKeysByShortPeerID[peerID]
    }

    func accountDMNoiseKey(for peerID: PeerID) -> Data? {
        accountDMNoiseKeysByPeerID[peerID]
    }

    func verifiedGroupMemberNostrPubkeyHex(forNoiseKey noiseKey: Data) -> String? {
        verifiedGroupMemberNostrPubkeysByNoiseKey[noiseKey]
    }
}

// MARK: - Helpers

@MainActor
private func makePrivateMessage(
    id: String,
    sender: String = "alice",
    timestamp: Date = Date(),
    senderPeerID: PeerID? = nil
) -> BitchatMessage {
    BitchatMessage(
        id: id,
        sender: sender,
        content: "hello",
        timestamp: timestamp,
        isRelay: false,
        isPrivate: true,
        recipientNickname: "me",
        senderPeerID: senderPeerID
    )
}

// MARK: - Coordinator Tests Against Mock Context

/// Exercises `ChatPeerIdentityCoordinator` against
/// `MockChatPeerIdentityContext` with no `ChatViewModel`.
struct ChatPeerIdentityCoordinatorContextTests {

    @Test @MainActor
    func startPrivateChat_runsFullSessionSetupSequence() async {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        context.connectedPeers = [peerID]
        context.nicknamesByPeerID[peerID] = "alice"
        context.fingerprintsByPeerID[peerID] = "fp-alice"

        // Chatting with ourselves is a no-op.
        coordinator.startPrivateChat(with: context.myPeerID)
        #expect(context.begunChatSessions.isEmpty)

        coordinator.startPrivateChat(with: peerID)

        #expect(context.consolidatedPeers == [peerID])
        // Connected BLE peer with no Noise session yet -> handshake triggered.
        #expect(context.triggeredHandshakes == [peerID])
        #expect(context.storedFingerprints.map(\.fingerprint) == ["fp-alice"])
        #expect(context.selectedPrivateChatFingerprint == "fp-alice")
        #expect(context.begunChatSessions == [peerID])
        #expect(context.markedReadPeers == [peerID])

        // Established session: no second handshake.
        context.noiseSessionStates[peerID] = .established
        coordinator.startPrivateChat(with: peerID)
        #expect(context.triggeredHandshakes == [peerID])
    }

    @Test @MainActor
    func startPrivateChat_remoteOrOfflinePeerDoesNotTriggerBLEHandshake() async {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let noiseKey = Data((1...32).map(UInt8.init))
        let peerID = PeerID(hexData: noiseKey)
        context.nicknamesByPeerID[peerID] = "lulu"
        context.fingerprintsByPeerID[peerID] = noiseKey.sha256Fingerprint()

        // Peer is not connected or reachable on BLE (e.g. Nostr-only remote DM):
        // opening the chat must not launch a doomed BLE Noise handshake.
        coordinator.startPrivateChat(with: peerID)

        #expect(context.triggeredHandshakes.isEmpty)
        #expect(context.begunChatSessions == [peerID])
        #expect(context.markedReadPeers == [peerID])
    }

    @Test @MainActor
    func startPrivateChat_blockedPeerOnlyGetsSystemMessage() async {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")
        context.blockedPeers = [peerID]

        coordinator.startPrivateChat(with: peerID)

        #expect(context.systemMessages.count == 1)
        #expect(context.begunChatSessions.isEmpty)
        #expect(context.consolidatedPeers.isEmpty)
        #expect(context.markedReadPeers.isEmpty)
    }

    @Test @MainActor
    func updatePrivateChatPeerIfNeeded_migratesChatStateByFingerprint() async {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let oldPeerID = PeerID(str: "1111111111111111")
        let newPeerID = PeerID(str: "2222222222222222")

        context.selectedPrivateChatFingerprint = "fp"
        context.selectedPrivateChatPeer = oldPeerID
        context.connectedPeers = [newPeerID]
        context.fingerprintsByPeerID[newPeerID] = "fp"
        let earlier = makePrivateMessage(id: "m1", timestamp: Date(timeIntervalSince1970: 1))
        let later = makePrivateMessage(id: "m2", timestamp: Date(timeIntervalSince1970: 2))
        context.privateChats[oldPeerID] = [later]
        context.privateChats[newPeerID] = [earlier, later] // duplicate id "m2"
        context.unreadPrivateMessages = [oldPeerID]

        coordinator.updatePrivateChatPeerIfNeeded()

        // Old chat is merged into the new peer's chat, deduplicated by id and
        // sorted by timestamp; old keys are dropped.
        #expect(context.privateChats[oldPeerID] == nil)
        #expect(context.privateChats[newPeerID]?.map(\.id) == ["m1", "m2"])
        #expect(context.selectedPrivateChatPeer == newPeerID)
        // Unread moved to the new peer, then cleared for the now-open chat.
        #expect(context.unreadPrivateMessages.isEmpty)
        #expect(context.markedReadPeers == [newPeerID])
    }

    @Test @MainActor
    func startPrivateChat_offlineNoiseKeyPeerRetainsFingerprintAndMigratesOnBLEConnect() async {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let noiseKey = Data((1...32).map(UInt8.init))
        let stablePeerID = PeerID(hexData: noiseKey)
        let bleShortPeerID = stablePeerID.toShort()
        let expectedFingerprint = noiseKey.sha256Fingerprint()

        context.privateChats[stablePeerID] = [
            makePrivateMessage(id: "offline-1", timestamp: Date(timeIntervalSince1970: 10))
        ]

        // Opening an offline 64-hex non-favorite chat retains its fingerprint
        // even though no live BLE/favorite mapping exists yet.
        coordinator.startPrivateChat(with: stablePeerID)
        #expect(context.selectedPrivateChatFingerprint == expectedFingerprint)
        context.selectedPrivateChatPeer = stablePeerID

        // Peer reconnects on BLE with the matching fingerprint.
        context.connectedPeers = [bleShortPeerID]
        context.fingerprintsByPeerID[bleShortPeerID] = expectedFingerprint
        coordinator.updatePrivateChatPeerIfNeeded()

        #expect(context.selectedPrivateChatPeer == bleShortPeerID)
        #expect(context.privateChats[stablePeerID] == nil)
        #expect(context.privateChats[bleShortPeerID]?.map(\.id) == ["offline-1"])
        #expect(context.markedReadPeers.last == bleShortPeerID)
    }

    @Test @MainActor
    func getEncryptionStatus_computesVerifiedStatusAndCachesIt() async {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let peerID = PeerID(str: "1122334455667788")

        // Unknown peer with no fingerprint or session: no handshake yet.
        #expect(coordinator.getEncryptionStatus(for: peerID) == .noHandshake)
        #expect(context.cachedEncryptionStatuses[peerID] == .noHandshake)

        // Cache hit short-circuits recomputation.
        context.noiseSessionStates[peerID] = .established
        #expect(coordinator.getEncryptionStatus(for: peerID) == .noHandshake)

        // After invalidation, an established session with a verified
        // fingerprint resolves (and re-caches) as verified.
        coordinator.invalidateEncryptionCache(for: peerID)
        context.fingerprintsByPeerID[peerID] = "fp"
        context.verifiedFingerprintSet = ["fp"]
        #expect(coordinator.getEncryptionStatus(for: peerID) == .noiseVerified)
        #expect(context.cachedEncryptionStatuses[peerID] == .noiseVerified)

        // updateEncryptionStatus publishes to the store and invalidates the cache.
        context.establishedNoiseSessions = [peerID]
        coordinator.updateEncryptionStatus(for: peerID)
        #expect(context.encryptionStatuses[peerID] == .noiseVerified)
        #expect(context.cachedEncryptionStatuses[peerID] == nil)
    }

    @Test @MainActor
    func getEncryptionStatus_reflectsLiveSessionNotHistory() async {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let peerID = PeerID(str: "8877665544332211")

        // A remembered (even verified) fingerprint must not conjure a lock on
        // its own: the DM header and "end-to-end encrypted" caption follow
        // this status, and claiming secured with no live session is the false
        // security signal this mapping used to produce.
        context.fingerprintsByPeerID[peerID] = "fp"
        context.verifiedFingerprintSet = ["fp"]

        #expect(coordinator.getEncryptionStatus(for: peerID) == .noHandshake)

        coordinator.invalidateEncryptionCache(for: peerID)
        context.noiseSessionStates[peerID] = .handshaking
        #expect(coordinator.getEncryptionStatus(for: peerID) == .noiseHandshaking)

        // A FAILED handshake is a red lock.slash, not yesterday's seal.
        struct HandshakeError: Error {}
        coordinator.invalidateEncryptionCache(for: peerID)
        context.noiseSessionStates[peerID] = .failed(HandshakeError())
        #expect(coordinator.getEncryptionStatus(for: peerID) == .none)

        // Only a live established session upgrades to the verified seal.
        coordinator.invalidateEncryptionCache(for: peerID)
        context.noiseSessionStates[peerID] = .established
        #expect(coordinator.getEncryptionStatus(for: peerID) == .noiseVerified)
    }

    @Test @MainActor
    func resolveNickname_walksMeshIdentityAndAnonFallbacks() async {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let meshPeer = PeerID(str: "aabbccddeeff0011")
        let identityPeer = PeerID(str: "1234567890abcdef")
        let unknownPeer = PeerID(str: "feedfacefeedface")

        context.nicknamesByPeerID[meshPeer] = "alice"
        #expect(coordinator.resolveNickname(for: meshPeer) == "alice")

        context.fingerprintsByPeerID[identityPeer] = "fp"
        context.socialIdentitiesByFingerprint["fp"] = SocialIdentity(
            fingerprint: "fp",
            localPetname: "bob!",
            claimedNickname: "bob",
            trustLevel: .casual,
            isFavorite: false,
            isBlocked: false,
            notes: nil
        )
        #expect(coordinator.resolveNickname(for: identityPeer) == "bob!")

        // Local alias outranks a live mesh announce for the same peer.
        context.nicknamesByPeerID[identityPeer] = "bob"
        #expect(coordinator.resolveNickname(for: identityPeer) == "bob!")

        #expect(coordinator.resolveNickname(for: unknownPeer) == "anonfeed")
        #expect(coordinator.getMyFingerprint() == "my-fingerprint")
    }

    @Test @MainActor
    func getPeerIDForNickname_inGeohashChannel_registersNostrMapping() async {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let pubkey = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789".lowercased()
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        context.geohashPeople = [GeoPerson(id: pubkey, displayName: "alice#6789", lastSeen: Date())]
        context.geoNicknames[pubkey] = "alice"

        // The location thread is keyed and bound to this channel's geohash,
        // never the bare `nostr_` key that an account DM thread uses.
        let locationThread = PeerID(nostr_: pubkey, geohash: "u4pruy")
        #expect(locationThread != PeerID(nostr_: pubkey))
        // Suffixed display-name match.
        let bySuffix = coordinator.getPeerIDForNickname("alice#6789")
        #expect(bySuffix == locationThread)
        // Base-nickname match via geoNicknames.
        let byBase = coordinator.getPeerIDForNickname("ALICE")
        #expect(byBase == locationThread)
        #expect(context.registeredNostrKeyMappings.count == 2)
        #expect(context.registeredNostrKeyMappings.allSatisfy { $0.pubkey == pubkey && $0.peerID == locationThread })
        #expect(context.registeredGeoDMGeohashes == [locationThread: "u4pruy"])

        // Mesh channel falls through to the unified peer service.
        context.activeChannel = .mesh
        let meshPeer = PeerID(str: "1122334455667788")
        context.peerIDsByNickname["carol"] = meshPeer
        #expect(coordinator.getPeerIDForNickname("carol") == meshPeer)
    }

    @Test @MainActor
    func getPeerIDForNickname_inGeohashChannel_refusesAmbiguousBaseName() async {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let aliceA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let aliceB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        context.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        context.geohashPeople = [
            GeoPerson(id: aliceA, displayName: "alice#aaaa", lastSeen: Date()),
            GeoPerson(id: aliceB, displayName: "alice#bbbb", lastSeen: Date())
        ]
        context.geoNicknames[aliceA] = "alice"
        context.geoNicknames[aliceB] = "alice"
        context.peerIDsByNickname["alice"] = PeerID(str: "1122334455667788")

        #expect(coordinator.getPeerIDForNickname("alice") == nil)
        #expect(coordinator.getPeerIDForNickname("alice#aaaa") == PeerID(nostr_: aliceA, geohash: "u4pruy"))
        #expect(coordinator.getPeerIDForNickname("alice#bbbb") == PeerID(nostr_: aliceB, geohash: "u4pruy"))
    }

    @Test @MainActor
    func hasUnreadMessages_offlineNoiseKeyPeerMatchesShortPeerIDUnread() {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let noiseKey = Data((0..<32).map(UInt8.init))
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()

        context.peersByID[stablePeerID] = BitchatPeer(
            peerID: stablePeerID,
            noisePublicKey: noiseKey,
            nickname: "alice"
        )
        context.unreadPrivateMessages = [shortPeerID]

        #expect(coordinator.hasUnreadMessages(for: stablePeerID))

        // Unrelated peer stays false.
        let otherPeerID = PeerID(hexData: Data((32..<64).map(UInt8.init)))
        #expect(!coordinator.hasUnreadMessages(for: otherPeerID))

        // Also matches when unifiedPeer is absent (e.g. non-favorite offline 64-hex peer).
        context.peersByID.removeValue(forKey: stablePeerID)
        #expect(coordinator.hasUnreadMessages(for: stablePeerID))
    }

    @Test @MainActor
    func hasUnreadMessages_bech32NpubDecodesToMatchNostrDMKey() throws {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let nostrIdentity = try NostrIdentity.generate()
        let noiseKey = Data((10..<42).map(UInt8.init))
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        let nostrDMKey = PeerID(nostr_: nostrIdentity.publicKeyHex)

        var offlineFavorite = BitchatPeer(
            peerID: stablePeerID,
            noisePublicKey: noiseKey,
            nickname: "bob"
        )
        offlineFavorite.nostrPublicKey = nostrIdentity.npub
        context.peersByID[stablePeerID] = offlineFavorite
        context.unreadPrivateMessages = [nostrDMKey]

        #expect(coordinator.hasUnreadMessages(for: stablePeerID))

        // Case/whitespace-padded Bech32 npub and 64-hex Nostr route key both resolve.
        offlineFavorite.nostrPublicKey = "  \(nostrIdentity.npub.uppercased())  "
        context.peersByID[stablePeerID] = offlineFavorite
        #expect(coordinator.hasUnreadMessages(for: stablePeerID))

        var connectedRoutePeer = BitchatPeer(
            peerID: shortPeerID,
            noisePublicKey: noiseKey,
            nickname: "bob",
            isConnected: true
        )
        connectedRoutePeer.nostrPublicKey = nostrIdentity.publicKeyHex
        context.peersByID[shortPeerID] = connectedRoutePeer
        #expect(coordinator.hasUnreadMessages(for: shortPeerID))

        // Fallback via favoriteStatus when peer.nostrPublicKey is nil or empty.
        var favoriteStatusOnlyPeer = BitchatPeer(
            peerID: stablePeerID,
            noisePublicKey: noiseKey,
            nickname: "bob"
        )
        favoriteStatusOnlyPeer.nostrPublicKey = ""
        favoriteStatusOnlyPeer.favoriteStatus = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: nostrIdentity.npub,
            peerNickname: "bob",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(),
            lastUpdated: Date()
        )
        context.peersByID[stablePeerID] = favoriteStatusOnlyPeer
        #expect(coordinator.hasUnreadMessages(for: stablePeerID))

        // Fallback via favoriteRelationship when unifiedPeer is absent for an offline short ID.
        context.peersByID.removeAll()
        context.favoriteRelationshipsByPeerID[shortPeerID] = favoriteStatusOnlyPeer.favoriteStatus
        #expect(coordinator.hasUnreadMessages(for: shortPeerID))

        // Malformed npub strings fail closed instead of slicing "npub1..." into a fake PeerID.
        var malformedPeer = BitchatPeer(
            peerID: stablePeerID,
            noisePublicKey: noiseKey,
            nickname: "malformed"
        )
        malformedPeer.nostrPublicKey = "npub1invalidnotbech32"
        context.peersByID[stablePeerID] = malformedPeer
        context.unreadPrivateMessages = [PeerID(nostr_: "npub1invalidnotbech32")]
        #expect(!coordinator.hasUnreadMessages(for: stablePeerID))
    }

    @Test @MainActor
    func hasUnreadMessages_resolvesNostrRouteStoreAndKnownOfflineAndAccountDMAliases() throws {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let nostrIdentity = try NostrIdentity.generate()
        let noiseKey = Data((20..<52).map(UInt8.init))
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        let nostrDMKey = PeerID(nostr_: nostrIdentity.publicKeyHex)

        // 1. NostrPeerRouteStore contact queried by offline shortID matches 64-hex and nostr_ unread.
        let route = NostrPeerRouteStore.Route(
            peerNoisePublicKey: noiseKey,
            nostrPubkeyHex: nostrIdentity.publicKeyHex,
            peerNickname: "route-peer",
            updatedAt: Date()
        )
        context.nostrRoutesByPeerID[shortPeerID] = route
        context.nostrRoutesByPeerID[stablePeerID] = route

        context.unreadPrivateMessages = [stablePeerID]
        #expect(coordinator.hasUnreadMessages(for: shortPeerID))

        context.unreadPrivateMessages = [nostrDMKey]
        #expect(coordinator.hasUnreadMessages(for: shortPeerID))
        // Connected peer queried by 64-hex while unifiedPeer is indexed only under shortID.
        #expect(coordinator.hasUnreadMessages(for: stablePeerID))

        // 2. Non-favorite offline shortID resolves 64-hex unread via persisted/cached Noise key.
        context.nostrRoutesByPeerID.removeAll()
        context.knownOfflineNoiseKeysByShortPeerID[shortPeerID] = noiseKey
        context.unreadPrivateMessages = [stablePeerID]
        #expect(coordinator.hasUnreadMessages(for: shortPeerID))

        // 3. Bound account-DM nostr_<16hex> matches 64-hex and 16-hex unread; genuine GeoDM stays isolated.
        context.knownOfflineNoiseKeysByShortPeerID.removeAll()
        context.accountDMNoiseKeysByPeerID[nostrDMKey] = noiseKey
        context.unreadPrivateMessages = [shortPeerID]
        #expect(coordinator.hasUnreadMessages(for: nostrDMKey))
        context.unreadPrivateMessages = [stablePeerID]
        #expect(coordinator.hasUnreadMessages(for: nostrDMKey))

        let genuineGeoDM = PeerID(nostr_: String(repeating: "cd", count: 32))
        #expect(!coordinator.hasUnreadMessages(for: genuineGeoDM))
    }

    @Test @MainActor
    func hasUnreadMessages_ignoresEmptyNoiseKeyDataAndBlocksUnauthenticatedSpoof() throws {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let nostrIdentity = try NostrIdentity.generate()
        let noiseKey = Data((40..<72).map(UInt8.init))
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        let nostrDMKey = PeerID(nostr_: nostrIdentity.publicKeyHex)

        context.peersByID[shortPeerID] = BitchatPeer(
            peerID: shortPeerID,
            noisePublicKey: Data(),
            nickname: "unauthenticated"
        )
        context.favoriteRelationshipsByPeerID[shortPeerID] = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: nostrIdentity.npub,
            peerNickname: "victim",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(),
            lastUpdated: Date()
        )
        context.nostrRoutesByPeerID[shortPeerID] = NostrPeerRouteStore.Route(
            peerNoisePublicKey: noiseKey,
            nostrPubkeyHex: nostrIdentity.publicKeyHex,
            peerNickname: "victim",
            updatedAt: Date()
        )

        context.unreadPrivateMessages = [PeerID(str: ""), stablePeerID, nostrDMKey]
        #expect(!coordinator.hasUnreadMessages(for: shortPeerID))

        // Non-empty-prefix / non-hex 64-char IDs fail closed instead of calling PeerID.noiseKey.
        let prefixedFakeID = PeerID(str: "nostr_\(stablePeerID.id)")
        let zeroXFakeID = PeerID(str: "0x" + String(stablePeerID.id.dropFirst(2)))
        context.unreadPrivateMessages = [shortPeerID]
        #expect(!coordinator.hasUnreadMessages(for: prefixedFakeID))
        #expect(!coordinator.hasUnreadMessages(for: zeroXFakeID))
    }

    @Test @MainActor
    func accountNostrPeerID_resolvesAuthenticatedAliasAndIsolatesGeoDMAndCollisions() throws {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let nostrIdentity = try NostrIdentity.generate()
        let noiseKey = Data((72..<104).map(UInt8.init))
        let stablePeerID = PeerID(hexData: noiseKey)
        let shortPeerID = stablePeerID.toShort()
        let nostrDMKey = PeerID(nostr_: nostrIdentity.publicKeyHex)

        context.favoriteRelationshipsByNoiseKey[noiseKey] = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: nostrIdentity.npub,
            peerNickname: "alice",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(),
            lastUpdated: Date()
        )
        context.favoriteRelationshipsByPeerID[shortPeerID] = context.favoriteRelationshipsByNoiseKey[noiseKey]
        context.nostrKeyMapping[nostrDMKey] = nostrIdentity.publicKeyHex

        // Bound account DM resolves for 64-hex stable, 16-hex short, and `noise:`-prefixed peer IDs.
        let noisePrefixedPeerID = PeerID(str: "noise:\(stablePeerID.id)")
        #expect(coordinator.accountNostrPeerID(for: stablePeerID) == nostrDMKey)
        #expect(coordinator.accountNostrPeerID(for: shortPeerID) == nostrDMKey)
        #expect(coordinator.accountNostrPeerID(for: noisePrefixedPeerID) == nostrDMKey)
        // Groups and GeoDMs themselves never return an account-DM alias.
        #expect(coordinator.accountNostrPeerID(for: nostrDMKey) == nil)
        #expect(coordinator.accountNostrPeerID(for: PeerID(groupID: Data((0..<16).map(UInt8.init)))) == nil)

        // Opening a bound account-DM `nostr_<16hex>` redirects to the canonical Noise-key conversation,
        // while a location GeoDM (`accountDMNoiseKey == nil`) stays on its GeoDM peer ID.
        context.accountDMNoiseKeysByPeerID[nostrDMKey] = noiseKey
        coordinator.startPrivateChat(with: nostrDMKey)
        #expect(context.begunChatSessions.last == stablePeerID)
        #expect(context.consolidatedPeers.last == stablePeerID)
        #expect(context.markedReadPeers.last == stablePeerID)

        let genuineGeoDM = PeerID(nostr_: String(repeating: "ef", count: 32))
        coordinator.startPrivateChat(with: genuineGeoDM)
        #expect(context.begunChatSessions.last == genuineGeoDM)

        // If a bound account-DM `nostr_<16hex>` points to a Noise key whose resolved primary
        // Nostr alias is a different pubkey (e.g., rotated route vs favorite), do not redirect
        // away from the tapped conversation.
        let rotatedNostr = try NostrIdentity.generate()
        let rotatedNostrDM = PeerID(nostr_: rotatedNostr.publicKeyHex)
        context.accountDMNoiseKeysByPeerID[rotatedNostrDM] = noiseKey
        coordinator.startPrivateChat(with: rotatedNostrDM)
        #expect(context.begunChatSessions.last == rotatedNostrDM)
        #expect(context.markedReadPeers.last == rotatedNostrDM)

        // Marking the nostr_<16hex> thread as a location GeoDM excludes it from both alias resolution and unread checks.
        context.geoDMGeohashes[nostrDMKey] = "u4pruy"
        context.unreadPrivateMessages = [nostrDMKey]
        #expect(coordinator.accountNostrPeerID(for: stablePeerID) == nil)
        #expect(!coordinator.hasUnreadMessages(for: stablePeerID))

        // Clearing the geohash but mapping nostr_<16hex> to a different full 64-hex pubkey (16-hex collision) fails closed.
        context.geoDMGeohashes.removeAll()
        let collidingHex = String(nostrIdentity.publicKeyHex.prefix(16)) + String(repeating: "f", count: 48)
        context.nostrKeyMapping[nostrDMKey] = collidingHex
        #expect(coordinator.accountNostrPeerID(for: stablePeerID) == nil)
        #expect(!coordinator.hasUnreadMessages(for: stablePeerID))

        // Verified group member binding (without favorite or route) resolves symmetrically in both directions.
        let groupNoiseKey = Data((104..<136).map(UInt8.init))
        let groupStableID = PeerID(hexData: groupNoiseKey)
        let groupShortID = groupStableID.toShort()
        let groupNostr = try NostrIdentity.generate()
        let groupNostrDM = PeerID(nostr_: groupNostr.publicKeyHex)
        context.accountDMNoiseKeysByPeerID[groupNostrDM] = groupNoiseKey
        context.verifiedGroupMemberNostrPubkeysByNoiseKey[groupNoiseKey] = groupNostr.publicKeyHex
        context.nostrKeyMapping[groupNostrDM] = groupNostr.publicKeyHex
        context.unreadPrivateMessages = [groupNostrDM]

        #expect(coordinator.accountNostrPeerID(for: groupStableID) == groupNostrDM)
        #expect(coordinator.hasUnreadMessages(for: groupStableID))
        coordinator.startPrivateChat(with: groupNostrDM)
        #expect(context.begunChatSessions.last == groupStableID)
        #expect(context.consolidatedPeers.last == groupStableID)
        #expect(context.markedReadPeers.last == groupStableID)
        context.unreadPrivateMessages = [groupShortID]
        #expect(coordinator.hasUnreadMessages(for: groupNostrDM))
    }
}

// MARK: - Refused Signing Keys

/// The notice for an announce that claimed a contact's identity with a
/// different signing key and was refused.
struct ChatPeerIdentityCoordinatorRefusedSigningKeyTests {
    private let noiseKey = Data(repeating: 0x9B, count: 32)
    private var peerID: PeerID { PeerID(publicKey: noiseKey) }

    @MainActor
    private func refuse(
        _ coordinator: ChatPeerIdentityCoordinator,
        key: UInt8,
        reason: SigningKeyRefusalReason = .pinnedKey
    ) {
        coordinator.warnOfRefusedSigningKey(
            for: peerID,
            noisePublicKey: noiseKey,
            signingPublicKey: Data(repeating: key, count: 32),
            reason: reason
        )
    }

    @MainActor
    private func notices(in chat: [BitchatMessage]) -> [BitchatMessage] {
        chat.filter { $0.id.hasPrefix(ChatPeerIdentityCoordinator.refusedSigningKeyNoticeIDPrefix) }
    }

    @Test @MainActor
    func warnsInTheExistingChatUnderTheNameAlreadyKnown() throws {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        context.nicknamesByPeerID[peerID] = "alice"
        context.privateChats[peerID] = [makePrivateMessage(id: "m1", timestamp: Date(timeIntervalSince1970: 1))]

        refuse(coordinator, key: 0x99)

        let chat = context.privateChats[peerID] ?? []
        #expect(chat.count == 2)
        let notice = try #require(chat.last)
        #expect(notice.sender == "system")
        #expect(notice.isPrivate)
        #expect(notice.content.contains("alice"))
        #expect(context.unreadPrivateMessages.contains(peerID))
    }

    @Test @MainActor
    func theSameRefusedKeyWarnsOnce() {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        context.privateChats[peerID] = [makePrivateMessage(id: "m1", timestamp: Date(timeIntervalSince1970: 1))]

        refuse(coordinator, key: 0x99)
        // A real message in between, so only the per-key de-dup can hold it.
        _ = context.appendPrivateMessage(makePrivateMessage(id: "m2"), to: peerID)
        refuse(coordinator, key: 0x99)

        #expect(notices(in: context.privateChats[peerID] ?? []).count == 1)
    }

    /// Signing keys cost nothing to generate, so de-duplicating per key alone
    /// would let a stream of fresh keys fill the chat with notices. A real
    /// message in between doesn't reopen the window.
    @Test @MainActor
    func freshKeysCannotFloodTheChat() {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        context.privateChats[peerID] = [makePrivateMessage(id: "m1", timestamp: Date(timeIntervalSince1970: 1))]

        refuse(coordinator, key: 0xA1)
        refuse(coordinator, key: 0xA2)
        refuse(coordinator, key: 0xA3, reason: .authenticatedKey)
        #expect(notices(in: context.privateChats[peerID] ?? []).count == 1)

        _ = context.appendPrivateMessage(makePrivateMessage(id: "m2"), to: peerID)
        refuse(coordinator, key: 0xA4)
        #expect(notices(in: context.privateChats[peerID] ?? []).count == 1)
    }

    /// Review finding on #2434: a message dated ahead of the local clock
    /// (BLE accepts 120 s of skew, Nostr DMs 900 s) sorts after every
    /// `Date()`-stamped notice, so a check on the newest row never saw them.
    @Test @MainActor
    func aFutureDatedMessageDoesNotReopenTheFloodGate() {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let future = makePrivateMessage(id: "future", timestamp: Date().addingTimeInterval(900))
        context.privateChats[peerID] = [future]

        for key in UInt8(0x10)..<UInt8(0x24) {
            refuse(coordinator, key: key)
        }

        let chat = context.privateChats[peerID] ?? []
        #expect(notices(in: chat).count == 1)
        #expect(chat.contains { $0.id == "future" })
    }

    /// Once the last notice is older than the window, a new refusal warns
    /// again, even though that old notice is the newest row.
    @Test @MainActor
    func anotherRefusalWarnsAgainAfterTheWindow() {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let window = ChatPeerIdentityCoordinator.refusedSigningKeyNoticeWindow
        context.privateChats[peerID] = [
            makePrivateMessage(id: "m1", timestamp: Date().addingTimeInterval(-2 * window)),
            makePrivateMessage(
                id: ChatPeerIdentityCoordinator.refusedSigningKeyNoticeIDPrefix + "old",
                sender: "system",
                timestamp: Date().addingTimeInterval(-window - 60)
            )
        ]

        refuse(coordinator, key: 0x99)

        #expect(notices(in: context.privateChats[peerID] ?? []).count == 2)
    }

    /// The window alone would allow a notice every 10 minutes. The cap
    /// bounds a day's notices, each older than the window here.
    @Test @MainActor
    func noticesAreCappedPerDay() {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let window = ChatPeerIdentityCoordinator.refusedSigningKeyNoticeWindow
        let limit = ChatPeerIdentityCoordinator.refusedSigningKeyNoticeLimit
        context.privateChats[peerID] = (0..<limit).map { index in
            makePrivateMessage(
                id: ChatPeerIdentityCoordinator.refusedSigningKeyNoticeIDPrefix + "old\(index)",
                sender: "system",
                timestamp: Date().addingTimeInterval(-Double(index + 2) * window)
            )
        }

        refuse(coordinator, key: 0x99)

        #expect(notices(in: context.privateChats[peerID] ?? []).count == limit)
    }

    /// Review finding on #2434: private history persists, so a cap counting
    /// every notice ever held would silence the chat for good after three.
    /// Notices older than the cap's period no longer count.
    @Test @MainActor
    func theCapRollsOverSoAChatIsNeverSilencedForGood() {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let period = ChatPeerIdentityCoordinator.refusedSigningKeyNoticeLimitPeriod
        let limit = ChatPeerIdentityCoordinator.refusedSigningKeyNoticeLimit
        context.privateChats[peerID] = (0..<limit).map { index in
            makePrivateMessage(
                id: ChatPeerIdentityCoordinator.refusedSigningKeyNoticeIDPrefix + "old\(index)",
                sender: "system",
                timestamp: Date().addingTimeInterval(-period - Double(index + 1) * 60)
            )
        }

        refuse(coordinator, key: 0x99)

        #expect(notices(in: context.privateChats[peerID] ?? []).count == limit + 1)
    }

    /// Review finding on #2434: a pinned key is only the first one seen, so
    /// it can be the impostor's. Only a key bound inside an authenticated
    /// session to a fingerprint the person verified is reassured about; every
    /// other refusal points to verification.
    @Test(arguments: [
        (SigningKeyRefusalReason.pinnedKey, false, false),
        (SigningKeyRefusalReason.pinnedKey, true, false),
        (SigningKeyRefusalReason.authenticatedKey, false, false),
        (SigningKeyRefusalReason.authenticatedKey, true, true)
    ])
    @MainActor
    func theNoticeReassuresOnlyAboutAVerifiedAuthenticatedKey(
        reason: SigningKeyRefusalReason,
        fingerprintVerified: Bool,
        expectsReassurance: Bool
    ) throws {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        context.nicknamesByPeerID[peerID] = "alice"
        context.privateChats[peerID] = [makePrivateMessage(id: "m1", timestamp: Date(timeIntervalSince1970: 1))]
        if fingerprintVerified {
            context.verifiedFingerprintSet = [noiseKey.sha256Fingerprint()]
        }

        refuse(coordinator, key: 0x99, reason: reason)

        let notice = try #require(notices(in: context.privateChats[peerID] ?? []).first)
        let expected = ChatPeerIdentityCoordinator.refusedSigningKeyNoticeText(
            name: "alice",
            keptKeyIsVerified: expectsReassurance
        )
        #expect(notice.content == expected)
        #expect(
            ChatPeerIdentityCoordinator.refusedSigningKeyNoticeText(name: "alice", keptKeyIsVerified: true)
                != ChatPeerIdentityCoordinator.refusedSigningKeyNoticeText(name: "alice", keptKeyIsVerified: false)
        )
    }

    @Test @MainActor
    func withNoChatNothingIsCreated() {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)

        refuse(coordinator, key: 0x99)

        #expect(context.privateChats.isEmpty)
        #expect(context.unreadPrivateMessages.isEmpty)
    }

    @Test @MainActor
    func theOpenChatIsWarnedWithoutMarkingItUnread() {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        context.selectedPrivateChatPeer = peerID

        refuse(coordinator, key: 0x99)

        #expect(notices(in: context.privateChats[peerID] ?? []).count == 1)
        #expect(!context.unreadPrivateMessages.contains(peerID))
    }

    @Test @MainActor
    func warnsInTheChatHeldUnderTheFullNoiseKey() {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let stableID = PeerID(hexData: noiseKey)
        context.privateChats[stableID] = [makePrivateMessage(id: "m1", timestamp: Date(timeIntervalSince1970: 1))]

        refuse(coordinator, key: 0x99)

        #expect(notices(in: context.privateChats[stableID] ?? []).count == 1)
        #expect(context.privateChats[peerID] == nil)
    }

    @Test @MainActor
    func warnsInTheChatHeldUnderTheBridgedNostrKey() {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let nostrPublicKey = String(repeating: "ab", count: 32)
        context.nostrRoutesByPeerID[PeerID(hexData: noiseKey)] = NostrPeerRouteStore.Route(
            peerNoisePublicKey: noiseKey,
            nostrPubkeyHex: nostrPublicKey,
            peerNickname: "alice",
            updatedAt: Date(timeIntervalSince1970: 1)
        )
        let nostrID = PeerID(nostr_: nostrPublicKey)
        context.privateChats[nostrID] = [makePrivateMessage(id: "m1", timestamp: Date(timeIntervalSince1970: 1))]

        refuse(coordinator, key: 0x99)

        #expect(notices(in: context.privateChats[nostrID] ?? []).count == 1)
        #expect(context.privateChats[peerID] == nil)
    }

    /// Review finding on #2434: history restored under the account alias,
    /// with the contact known through a persisted favorite but no route
    /// entry, was missed because the lookup required a route.
    @Test @MainActor
    func warnsInTheChatHeldUnderAFavoriteBackedNostrAlias() {
        let context = MockChatPeerIdentityContext()
        let coordinator = ChatPeerIdentityCoordinator(context: context)
        let nostrPublicKey = String(repeating: "cd", count: 32)
        context.favoriteRelationshipsByNoiseKey[noiseKey] = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: nostrPublicKey,
            peerNickname: "alice",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(timeIntervalSince1970: 1),
            lastUpdated: Date(timeIntervalSince1970: 1)
        )
        let nostrID = PeerID(nostr_: nostrPublicKey)
        context.privateChats[nostrID] = [makePrivateMessage(id: "m1", timestamp: Date(timeIntervalSince1970: 1))]

        refuse(coordinator, key: 0x99)

        #expect(notices(in: context.privateChats[nostrID] ?? []).count == 1)
        #expect(context.privateChats[peerID] == nil)
    }
}
