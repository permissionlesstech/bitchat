import Foundation
import Observation
import os
import Testing
import BitFoundation
@testable import bitchat

@Suite(.serialized)
struct CommandProcessorTests {

    @MainActor
    @Test func slapNotFoundGrammar() {
        let identityManager = MockIdentityManager(MockKeychain())
        let processor = CommandProcessor(contextProvider: nil, meshService: nil, identityManager: identityManager)
        let result = processor.process("/slap @system")
        switch result {
        case .error(let message):
            #expect(message == "cannot slap system: not found")
        default:
            Issue.record("Expected error result")
        }
    }

    @MainActor
    @Test func hugNotFoundGrammar() {
        let identityManager = MockIdentityManager(MockKeychain())
        let processor = CommandProcessor(contextProvider: nil, meshService: nil, identityManager: identityManager)
        let result = processor.process("/hug @system")
        switch result {
        case .error(let message):
            #expect(message == "cannot hug system: not found")
        default:
            Issue.record("Expected error result")
        }
    }
    
    @MainActor
    @Test func slapUsageMessage() {
        let identityManager = MockIdentityManager(MockKeychain())
        let processor = CommandProcessor(contextProvider: nil, meshService: nil, identityManager: identityManager)
        let result = processor.process("/slap")
        switch result {
        case .error(let message):
            #expect(message == "usage: /slap <nickname>")
        default:
            Issue.record("Expected error result for usage message")
        }
    }

    @MainActor
    @Test(arguments: ["/msg", "/m", "/msg ", "/msg @", "/msg  alice"])
    func msgWithoutNicknameShowsUsage(command: String) {
        let identityManager = MockIdentityManager(MockKeychain())
        let processor = CommandProcessor(contextProvider: nil, meshService: nil, identityManager: identityManager)
        let result = processor.process(command)
        switch result {
        case .error(let message):
            #expect(message == "usage: /msg @nickname [message]")
        default:
            Issue.record("Expected usage message for \(command)")
        }
    }

    @MainActor
    @Test func msgStartsPrivateChatAndSendsMessage() async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        let peerID = PeerID(str: "abcd1234abcd1234")
        context.nicknameToPeerID["alice"] = peerID
        let processor = CommandProcessor(contextProvider: context, meshService: nil, identityManager: identityManager)

        let result = await withSelectedChannel(.mesh, context: context) {
            processor.process("/msg @alice hello there")
        }

        switch result {
        case .success(let message):
            #expect(message == "started private chat with alice")
        default:
            Issue.record("Expected success result")
        }
        #expect(context.startedPrivateChats == [peerID])
        #expect(context.sentPrivateMessages.count == 1)
        #expect(context.sentPrivateMessages.first?.content == "hello there")
        #expect(context.sentPrivateMessages.first?.peerID == peerID)
    }

    @MainActor
    @Test func whoInMeshListsSortedPeerNicknames() async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        let transport = MockTransport()
        transport.peerNicknames = [
            PeerID(str: "b"): "bob",
            PeerID(str: "a"): "alice"
        ]
        let processor = CommandProcessor(contextProvider: context, meshService: transport, identityManager: identityManager)

        let result = await withSelectedChannel(.mesh, context: context) {
            processor.process("/who")
        }

        switch result {
        case .success(let message):
            #expect(message == "online: alice, bob")
        default:
            Issue.record("Expected success result")
        }
    }

    @MainActor
    @Test func whoInGeohashListsVisibleParticipantsExcludingSelf() async throws {
        let bridge = NostrIdentityBridge(keychain: MockKeychain())
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider(idBridge: bridge)
        let geohash = "u4pruy"
        let selfPubkey = try bridge.deriveIdentity(forGeohash: geohash).publicKeyHex.lowercased()
        context.visibleGeoParticipants = [
            CommandGeoParticipant(id: selfPubkey, displayName: "me"),
            CommandGeoParticipant(id: String(repeating: "b", count: 64), displayName: "bob")
        ]
        let processor = CommandProcessor(contextProvider: context, meshService: MockTransport(), identityManager: identityManager)
        let channel = ChannelID.location(GeohashChannel(level: .city, geohash: geohash))

        let result = await withSelectedChannel(channel, context: context) {
            processor.process("/who")
        }

        switch result {
        case .success(let message):
            #expect(message == "online: bob")
        default:
            Issue.record("Expected success result")
        }
    }

    @MainActor
    @Test func clearInPrivateChatRemovesOnlySelectedConversation() async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        let activePeer = PeerID(str: "active")
        let otherPeer = PeerID(str: "other")
        context.selectedPrivateChatPeer = activePeer
        context.privateChats = [
            activePeer: [makeMessage(sender: "alice", content: "secret")],
            otherPeer: [makeMessage(sender: "bob", content: "keep")]
        ]
        let processor = CommandProcessor(contextProvider: context, meshService: nil, identityManager: identityManager)

        let result = await withSelectedChannel(.mesh, context: context) {
            processor.process("/clear")
        }

        switch result {
        case .handled:
            break
        default:
            Issue.record("Expected handled result")
        }
        #expect(context.privateChats[activePeer] == [])
        #expect(context.privateChats[otherPeer]?.count == 1)
    }

    @MainActor
    @Test func clearInPublicChatClearsTimeline() async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        let processor = CommandProcessor(contextProvider: context, meshService: nil, identityManager: identityManager)

        let result = await withSelectedChannel(.mesh, context: context) {
            processor.process("/clear")
        }

        switch result {
        case .handled:
            break
        default:
            Issue.record("Expected handled result")
        }
        #expect(context.clearCurrentPublicTimelineCallCount == 1)
    }

    @MainActor
    @Test func hugInPrivateChatSendsPersonalizedMessageAndLocalEcho() async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider(nickname: "me")
        let transport = MockTransport()
        let peerID = PeerID(str: "abcd1234abcd1234")
        context.selectedPrivateChatPeer = peerID
        context.nicknameToPeerID["bob"] = peerID
        transport.peerNicknames[peerID] = "Bob"
        let processor = CommandProcessor(contextProvider: context, meshService: transport, identityManager: identityManager)

        let result = await withSelectedChannel(.mesh, context: context) {
            processor.process("/hug @bob")
        }

        switch result {
        case .handled:
            break
        default:
            Issue.record("Expected handled result")
        }
        #expect(transport.sentPrivateMessages.count == 1)
        #expect(transport.sentPrivateMessages.first?.content == "* 🫂 me hugs you *")
        #expect(context.localPrivateSystemMessages.first?.content == "🫂 you hugged bob")
        #expect(context.localPrivateSystemMessages.first?.peerID == peerID)
    }

    @MainActor
    @Test func slapInPublicChatSendsPublicRawAndEcho() async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider(nickname: "me")
        let peerID = PeerID(str: "abcd1234abcd1234")
        context.nicknameToPeerID["bob"] = peerID
        let processor = CommandProcessor(contextProvider: context, meshService: MockTransport(), identityManager: identityManager)

        let result = await withSelectedChannel(.mesh, context: context) {
            processor.process("/slap @bob")
        }

        switch result {
        case .handled:
            break
        default:
            Issue.record("Expected handled result")
        }
        #expect(context.sentPublicRawMessages == ["* 🐟 me slaps bob around a bit with a large trout *"])
        #expect(context.publicSystemMessages == ["🐟 me slaps bob around a bit with a large trout"])
    }

    @MainActor
    @Test func blockWithoutArgsListsMeshAndGeohashBlocks() async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        let transport = MockTransport()
        let peerID = PeerID(str: "abcd1234abcd1234")
        transport.peerNicknames[peerID] = "bob"
        transport.peerFingerprints[peerID] = "fp-bob"
        context.blockedUsers = ["fp-bob"]
        context.visibleGeoParticipants = [
            CommandGeoParticipant(id: String(repeating: "c", count: 64), displayName: "carol")
        ]
        identityManager.setNostrBlocked(String(repeating: "c", count: 64), isBlocked: true)
        let processor = CommandProcessor(contextProvider: context, meshService: transport, identityManager: identityManager)

        let result = await withSelectedChannel(.mesh, context: context) {
            processor.process("/block")
        }

        switch result {
        case .success(let message):
            #expect(message == "blocked peers: bob | geohash blocks: carol")
        default:
            Issue.record("Expected success result")
        }
    }

    @MainActor
    @Test func blockAndUnblockMeshPeerUpdateIdentityState() async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        let transport = MockTransport()
        let peerID = PeerID(str: "abcd1234abcd1234")
        transport.peerFingerprints[peerID] = "fp-bob"
        context.nicknameToPeerID["bob"] = peerID
        let processor = CommandProcessor(contextProvider: context, meshService: transport, identityManager: identityManager)

        let blockResult = await withSelectedChannel(.mesh, context: context) {
            processor.process("/block @bob")
        }
        switch blockResult {
        case .success(let message):
            // "no longer see" — blocking filters at display time; packets still
            // arrive and relay, so "receive" overpromised (UX audit fix).
            #expect(message == "blocked bob. you will no longer see their messages")
        default:
            Issue.record("Expected success result")
        }
        #expect(identityManager.isBlocked(fingerprint: "fp-bob"))

        let unblockResult = await withSelectedChannel(.mesh, context: context) {
            processor.process("/unblock bob")
        }
        switch unblockResult {
        case .success(let message):
            #expect(message == "unblocked bob")
        default:
            Issue.record("Expected success result")
        }
        #expect(!identityManager.isBlocked(fingerprint: "fp-bob"))
    }

    @MainActor
    @Test func blockAndUnblockGeohashPeerUseNostrBlockList() async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        context.displayNameToNostrPubkey["carol"] = String(repeating: "d", count: 64)
        let processor = CommandProcessor(contextProvider: context, meshService: MockTransport(), identityManager: identityManager)

        let blockResult = await withSelectedChannel(.mesh, context: context) {
            processor.process("/block carol")
        }
        switch blockResult {
        case .success(let message):
            #expect(message == "blocked carol in geohash chats")
        default:
            Issue.record("Expected success result")
        }
        #expect(identityManager.isNostrBlocked(pubkeyHexLowercased: String(repeating: "d", count: 64)))
        // The roster re-filters now rather than on its next timer tick.
        #expect(context.geohashBlockListChangeCount == 1)

        let unblockResult = await withSelectedChannel(.mesh, context: context) {
            processor.process("/unblock @carol")
        }
        switch unblockResult {
        case .success(let message):
            #expect(message == "unblocked carol in geohash chats")
        default:
            Issue.record("Expected success result")
        }
        #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: String(repeating: "d", count: 64)))
        #expect(context.geohashBlockListChangeCount == 2)
    }

    /// Place Feed, Home Feed and threads block a key that has no geohash
    /// presence. `/block` lists it as `anon#` plus its last 4 hex digits, and
    /// `/unblock` must accept that name.
    @MainActor
    @Test(arguments: ["anon#ab12", "@anon#ab12", "ANON#AB12"])
    func unblockAcceptsTheAnonNameThatBlockListsForAFeedBlockedKey(target: String) async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        let feedAuthor = String(repeating: "e", count: 60) + "ab12"
        identityManager.setNostrBlocked(feedAuthor, isBlocked: true)
        let processor = CommandProcessor(contextProvider: context, meshService: MockTransport(), identityManager: identityManager)

        let listResult = await withSelectedChannel(.mesh, context: context) {
            processor.process("/block")
        }
        switch listResult {
        case .success(let message):
            #expect(message == "blocked peers: none | geohash blocks: anon#ab12")
        default:
            Issue.record("Expected success result")
        }

        let unblockResult = await withSelectedChannel(.mesh, context: context) {
            processor.process("/unblock \(target)")
        }
        let shownName = target.hasPrefix("@") ? String(target.dropFirst()) : target
        switch unblockResult {
        case .success(let message):
            #expect(message == "unblocked \(shownName)")
        default:
            Issue.record("Expected success result")
        }
        #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: feedAuthor))
        #expect(context.geohashBlockListChangeCount == 1)
    }

    /// Two blocked keys can share the last 4 hex digits. The name is then
    /// ambiguous, so `/unblock` changes nothing.
    @MainActor
    @Test func unblockRefusesAnAnonNameThatTwoBlockedKeysShareAndOneThatMatchesNone() async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        let first = String(repeating: "e", count: 60) + "ab12"
        let second = String(repeating: "f", count: 60) + "ab12"
        identityManager.setNostrBlocked(first, isBlocked: true)
        identityManager.setNostrBlocked(second, isBlocked: true)
        let processor = CommandProcessor(contextProvider: context, meshService: MockTransport(), identityManager: identityManager)

        for name in ["anon#ab12", "anon#ffff"] {
            let result = await withSelectedChannel(.mesh, context: context) {
                processor.process("/unblock \(name)")
            }
            switch result {
            case .error(let message):
                #expect(message == "cannot unblock \(name): not found")
            default:
                Issue.record("Expected error result for \(name)")
            }
        }
        #expect(identityManager.isNostrBlocked(pubkeyHexLowercased: first))
        #expect(identityManager.isNostrBlocked(pubkeyHexLowercased: second))
        #expect(context.geohashBlockListChangeCount == 0)
    }

    /// A mesh peer or a visible geohash participant can show the same
    /// `anon#…` name as a feed-blocked key. `/unblock` must still reach the
    /// key that `/block` listed, and leave the other peer as it was.
    @MainActor
    @Test(arguments: [true, false])
    func unblockReachesTheListedKeyWhenAnUnblockedPeerSharesItsName(collidesOnMesh: Bool) async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        let transport = MockTransport()
        let feedAuthor = String(repeating: "e", count: 60) + "ab12"
        identityManager.setNostrBlocked(feedAuthor, isBlocked: true)
        let isOtherPeerBlocked = addPeerNamedAnonAB12(
            onMesh: collidesOnMesh,
            blocked: false,
            context: context,
            transport: transport,
            identityManager: identityManager
        )
        let processor = CommandProcessor(contextProvider: context, meshService: transport, identityManager: identityManager)

        let result = await withSelectedChannel(.mesh, context: context) {
            processor.process("/unblock anon#ab12")
        }
        switch result {
        case .success(let message):
            #expect(message == "unblocked anon#ab12")
        default:
            Issue.record("Expected success result")
        }
        #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: feedAuthor))
        #expect(!isOtherPeerBlocked())
        #expect(context.geohashBlockListChangeCount == 1)
    }

    /// When the peer with the same name is blocked too, `/block` lists the
    /// name twice. Each `/unblock` unblocks one of them, so two runs
    /// unblock both.
    @MainActor
    @Test(arguments: [true, false])
    func twoUnblocksReachBothBlockedPeersThatShareAnAnonName(collidesOnMesh: Bool) async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        let transport = MockTransport()
        let feedAuthor = String(repeating: "e", count: 60) + "ab12"
        identityManager.setNostrBlocked(feedAuthor, isBlocked: true)
        let isOtherPeerBlocked = addPeerNamedAnonAB12(
            onMesh: collidesOnMesh,
            blocked: true,
            context: context,
            transport: transport,
            identityManager: identityManager
        )
        let processor = CommandProcessor(contextProvider: context, meshService: transport, identityManager: identityManager)

        for run in 1...2 {
            let result = await withSelectedChannel(.mesh, context: context) {
                processor.process("/unblock anon#ab12")
            }
            switch result {
            case .success(let message):
                #expect(message?.hasPrefix("unblocked anon#ab12") == true, "run \(run): \(message ?? "nil")")
            default:
                Issue.record("Expected success result on run \(run)")
            }
        }
        #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: feedAuthor))
        #expect(!isOtherPeerBlocked())
    }

    @MainActor
    @Test func removedFavoriteCommandsAreUnknownAndOmittedFromHelp() async {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        let processor = CommandProcessor(
            contextProvider: context,
            meshService: MockTransport(),
            identityManager: identityManager
        )

        let favResult = await withSelectedChannel(.mesh, context: context) {
            processor.process("/fav alice")
        }
        switch favResult {
        case .error(let message):
            #expect(message.contains("unknown command"))
        default:
            Issue.record("Expected unknown command error for removed /fav")
        }

        let unfavResult = await withSelectedChannel(.mesh, context: context) {
            processor.process("/unfav alice")
        }
        switch unfavResult {
        case .error(let message):
            #expect(message.contains("unknown command"))
        default:
            Issue.record("Expected unknown command error for removed /unfav")
        }

        #expect(!CommandProcessor.helpText.contains("/fav"))
        #expect(!CommandProcessor.helpText.contains("/unfav"))
    }

    @MainActor
    @Test func blockAndUnblockCommandClearsAssociatedNostrBlockForOneSidedFavorite() async throws {
        let identityManager = MockIdentityManager(MockKeychain())
        let transport = MockTransport()
        let context = MockCommandContextProvider()
        let processor = CommandProcessor(
            contextProvider: context,
            meshService: transport,
            identityManager: identityManager
        )

        let noiseKey = Data(repeating: 0x6D, count: 32)
        let peerID = PeerID(publicKey: noiseKey)
        let fingerprint = noiseKey.sha256Fingerprint()
        let nostrIdentity = try NostrIdentity.generate()
        let nostrHex = nostrIdentity.publicKeyHex.lowercased()

        context.nicknameToPeerID["oneSided"] = peerID
        transport.peerFingerprints[peerID] = fingerprint

        // withSelectedChannel acquires SharedStateTestGate.shared.withExclusiveAccess,
        // keeping the favorite mutation and /block atomic with respect to parallel suites.
        _ = await withSelectedChannel(.mesh, context: context) {
            defer {
                FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey)
            }
            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: nostrIdentity.npub,
                peerNickname: "oneSided"
            )
            let result = processor.process("/block oneSided")
            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey) == nil)
            return result
        }
        #expect(identityManager.isBlocked(fingerprint: fingerprint))
        #expect(identityManager.isNostrBlocked(pubkeyHexLowercased: nostrHex))

        _ = await withSelectedChannel(.mesh, context: context) {
            processor.process("/unblock oneSided")
        }
        #expect(!identityManager.isBlocked(fingerprint: fingerprint))
        #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: nostrHex))
    }

    @MainActor
    @Test(arguments: [true, false])
    func blockClearsMutualAndIncomingFavoriteRelationshipInFallbackContext(mutual: Bool) async throws {
        let identityManager = MockIdentityManager(MockKeychain())
        let transport = MockTransport()
        let context = MockCommandContextProvider()
        let processor = CommandProcessor(
            contextProvider: context,
            meshService: transport,
            identityManager: identityManager
        )

        let noiseKey = Data(repeating: mutual ? 0x6E : 0x6F, count: 32)
        let peerID = PeerID(publicKey: noiseKey)
        let fingerprint = noiseKey.sha256Fingerprint()
        let nostrIdentity = try NostrIdentity.generate()
        let nostrHex = nostrIdentity.publicKeyHex.lowercased()
        let name = mutual ? "mutualPeer" : "incomingFavPeer"

        context.nicknameToPeerID[name] = peerID
        transport.peerFingerprints[peerID] = fingerprint

        await withSelectedChannel(.mesh, context: context) {
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: noiseKey)
            }
            if mutual {
                FavoritesPersistenceService.shared.establishMutualFavorite(
                    peerNoisePublicKey: noiseKey,
                    peerNostrPublicKey: nostrIdentity.npub,
                    peerNickname: name
                )
            } else {
                FavoritesPersistenceService.shared.updatePeerFavoritedUs(
                    peerNoisePublicKey: noiseKey,
                    favorited: true,
                    peerNickname: name,
                    peerNostrPublicKey: nostrIdentity.npub
                )
            }

            let blockResult = processor.process("/block @\(name)")
            if case .success(let msg) = blockResult {
                #expect(msg?.contains("blocked \(name)") == true)
            } else {
                Issue.record("Expected /block success for \(name)")
            }

            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey) == nil)
            #expect(!FavoritesPersistenceService.shared.isFavorite(noiseKey))
            #expect(!FavoritesPersistenceService.shared.isMutualFavorite(noiseKey))
            #expect(!FavoritesPersistenceService.shared.mutualFavorites.contains(noiseKey))
            #expect(FavoritesPersistenceService.shared.noisePublicKey(forNostrPubkey: nostrIdentity.npub) == nil)
            #expect(identityManager.isBlocked(fingerprint: fingerprint))
            #expect(identityManager.isNostrBlocked(pubkeyHexLowercased: nostrHex))

            let unblockNotifications = OSAllocatedUnfairLock(initialState: 0)
            let token = NotificationCenter.default.addObserver(
                forName: SecureIdentityStateManager.blockedUsersDidChangeNotification,
                object: nil,
                queue: nil
            ) { _ in
                unblockNotifications.withLock { $0 += 1 }
            }
            defer { NotificationCenter.default.removeObserver(token) }

            _ = processor.process("/unblock \(name)")
            #expect(!identityManager.isBlocked(fingerprint: fingerprint))
            #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: nostrHex))
            #expect(unblockNotifications.withLock { $0 } == 1)

            // Re-favoriting after unblock must not resurrect stale theyFavoritedUs / mutual state.
            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: nostrIdentity.npub,
                peerNickname: name
            )
            let refav = FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey)
            #expect(refav?.isFavorite == true)
            #expect(refav?.theyFavoritedUs == false)
            #expect(!FavoritesPersistenceService.shared.isMutualFavorite(noiseKey))
        }
    }

    @MainActor
    @Test func blockCleansStaleFavoriteRelationshipWhenPeerIsAlreadyBlocked() async throws {
        try await withSelectedChannel(.mesh) {
            let env = try makeIsolatedViewModel()
            defer { env.cleanup() }

            let noiseKey = Data(repeating: 0x70, count: 32)
            let fingerprint = noiseKey.sha256Fingerprint()
            let nostrIdentity = try NostrIdentity.generate()
            let nostrHex = nostrIdentity.publicKeyHex.lowercased()

            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: noiseKey)
            }
            FavoritesPersistenceService.shared.updatePeerFavoritedUs(
                peerNoisePublicKey: noiseKey,
                favorited: true,
                peerNickname: "alreadyBlocked",
                peerNostrPublicKey: nostrIdentity.npub
            )
            env.identityManager.setBlocked(fingerprint, isBlocked: true)

            let result = env.viewModel.commandProcessor.process("/block @alreadyBlocked")
            if case .success(let message) = result {
                #expect(message == "alreadyBlocked is already blocked")
            } else {
                Issue.record("Expected already-blocked reply, got \(result)")
            }
            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey) == nil)
            #expect(env.identityManager.isNostrBlocked(pubkeyHexLowercased: nostrHex))

            let unblockResult = env.viewModel.commandProcessor.process("/unblock @alreadyBlocked")
            if case .success(let message) = unblockResult {
                #expect(message == "unblocked alreadyBlocked")
            } else {
                Issue.record("Expected /unblock to succeed in same session, got \(unblockResult)")
            }
            #expect(!env.identityManager.isBlocked(fingerprint: fingerprint))
            #expect(!env.identityManager.isNostrBlocked(pubkeyHexLowercased: nostrHex))
        }
    }

    @MainActor
    @Test(arguments: [
        (isOnline: true, isMutual: true),
        (isOnline: false, isMutual: true),
        (isOnline: false, isMutual: false)
    ])
    func blockClearsMutualAndIncomingFavoriteRelationshipViaChatViewModel(
        isOnline: Bool,
        isMutual: Bool
    ) async throws {
        try await withSelectedChannel(.mesh) {
            let env = try makeIsolatedViewModel()
            defer { env.cleanup() }
            let viewModel = env.viewModel
            let transport = env.transport
            let identityManager = env.identityManager

            let noiseKey = Data((0..<32).map { UInt8(($0 + (isOnline ? 10 : 40) + (isMutual ? 1 : 2)) & 0xFF) })
            let shortID = PeerID(publicKey: noiseKey)
            let fingerprint = noiseKey.sha256Fingerprint()
            let nostrIdentity = try NostrIdentity.generate()
            let nostrHex = nostrIdentity.publicKeyHex.lowercased()
            let nickname = "vmPeer_\(isOnline ? "mesh" : "off")_\(isMutual ? "mut" : "inc")"

            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: noiseKey)
            }

            if isMutual {
                FavoritesPersistenceService.shared.establishMutualFavorite(
                    peerNoisePublicKey: noiseKey,
                    peerNostrPublicKey: nostrIdentity.npub,
                    peerNickname: nickname
                )
            } else {
                FavoritesPersistenceService.shared.updatePeerFavoritedUs(
                    peerNoisePublicKey: noiseKey,
                    favorited: true,
                    peerNickname: nickname,
                    peerNostrPublicKey: nostrIdentity.npub
                )
            }

            if isOnline {
                transport.peerNicknames[shortID] = nickname
                transport.peerFingerprints[shortID] = fingerprint
                transport.connectedPeers.insert(shortID)
                let snapshots = [TransportPeerSnapshot(
                    peerID: shortID,
                    nickname: nickname,
                    isConnected: true,
                    noisePublicKey: noiseKey,
                    lastSeen: Date()
                )]
                transport.updatePeerSnapshots(snapshots)
                viewModel.unifiedPeerService.didUpdatePeerSnapshots(snapshots)
            } else if isMutual {
                viewModel.nostrPeerRouteStore.upsert(
                    noisePublicKey: noiseKey,
                    nostrPubkey: nostrIdentity.npub,
                    nickname: nickname
                )
                viewModel.syncDirectNostrRoutes()
                viewModel.unifiedPeerService.refreshPeers()
            } else {
                viewModel.unifiedPeerService.refreshPeers()
            }

            let result = viewModel.commandProcessor.process("/block @\(nickname)")
            if case .success(let msg) = result {
                #expect(msg?.contains("blocked \(nickname)") == true)
            } else {
                Issue.record("Expected /block success via ChatViewModel for \(nickname), got \(result)")
            }

            #expect(identityManager.isBlocked(fingerprint: fingerprint))
            #expect(identityManager.isNostrBlocked(pubkeyHexLowercased: nostrHex))
            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey) == nil)
            #expect(!FavoritesPersistenceService.shared.isMutualFavorite(noiseKey))
            #expect(!FavoritesPersistenceService.shared.mutualFavorites.contains(noiseKey))
            #expect(viewModel.nostrPeerRouteStore.route(forFingerprint: fingerprint) == nil)
            #expect(!viewModel.unifiedPeerService.favorites.contains(where: { $0.noisePublicKey == noiseKey }))
            if isOnline {
                let meshPeer = viewModel.unifiedPeerService.getPeer(by: shortID)
                #expect(meshPeer?.theyFavoritedUs != true)
                #expect(meshPeer?.isMutualFavorite != true)
                #expect(meshPeer?.favoriteStatus == nil)
            }

            let unblockNotifications = OSAllocatedUnfairLock(initialState: 0)
            let token = NotificationCenter.default.addObserver(
                forName: SecureIdentityStateManager.blockedUsersDidChangeNotification,
                object: nil,
                queue: nil
            ) { _ in
                unblockNotifications.withLock { $0 += 1 }
            }
            defer { NotificationCenter.default.removeObserver(token) }

            let unblockResult = viewModel.commandProcessor.process("/unblock @\(nickname)")
            if case .success(let msg) = unblockResult {
                #expect(msg == "unblocked \(nickname)")
            } else {
                Issue.record("Expected /unblock success via ChatViewModel for \(nickname), got \(unblockResult)")
            }
            #expect(!identityManager.isBlocked(fingerprint: fingerprint))
            #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: nostrHex))
            #expect(unblockNotifications.withLock { $0 } == 1)

            FavoritesPersistenceService.shared.addFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: nostrIdentity.npub,
                peerNickname: nickname
            )
            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey)?.theyFavoritedUs == false)
            #expect(!FavoritesPersistenceService.shared.isMutualFavorite(noiseKey))
        }
    }

    @MainActor
    @Test func geohashBlockDoesNotMutateUnblockedNoiseFavorites() async throws {
        let identityManager = MockIdentityManager(MockKeychain())
        let context = MockCommandContextProvider()
        let processor = CommandProcessor(
            contextProvider: context,
            meshService: MockTransport(),
            identityManager: identityManager
        )

        let noiseKey = Data(repeating: 0x7A, count: 32)
        let nostrIdentity = try NostrIdentity.generate()
        let geoPubHex = String(repeating: "c", count: 64)
        context.displayNameToNostrPubkey["geoOnly"] = geoPubHex

        await withSelectedChannel(.mesh, context: context) {
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: noiseKey)
            }
            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: nostrIdentity.npub,
                peerNickname: "meshFriend"
            )

            let result = processor.process("/block geoOnly")
            if case .success(let message) = result {
                #expect(message == "blocked geoOnly in geohash chats")
            } else {
                Issue.record("Expected geohash block success, got \(result)")
            }
            #expect(identityManager.isNostrBlocked(pubkeyHexLowercased: geoPubHex))
            #expect(context.geohashBlockListChangeCount == 1)
            #expect(FavoritesPersistenceService.shared.isMutualFavorite(noiseKey))
        }
    }

    @MainActor
    @Test func clearFavoriteRelationshipReplaysCleanlyAfterLockedBoot() throws {
        let keychain = MockKeychain()
        let noiseKey = Data(repeating: 0x8B, count: 32)
        let npub = try NostrIdentity.generate().npub
        let seeded = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: noiseKey,
            peerNostrPublicKey: npub,
            peerNickname: "LockedMutual",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: Date(timeIntervalSince1970: 100),
            lastUpdated: Date(timeIntervalSince1970: 100)
        )
        let encoded = try JSONEncoder().encode([seeded])
        keychain.save(key: "chat.bitchat.favorites", data: encoded, service: "chat.bitchat.favorites", accessible: nil)

        keychain.simulatedGenericReadError = .deviceLocked
        let service = FavoritesPersistenceService(keychain: keychain)
        #expect(service.favorites.isEmpty)

        service.clearFavoriteRelationship(peerNoisePublicKey: noiseKey)

        keychain.simulatedGenericReadError = nil
        service.retryDeferredLoad()

        #expect(service.getFavoriteStatus(for: noiseKey) == nil)
        #expect(!service.isMutualFavorite(noiseKey))
        let reloaded = FavoritesPersistenceService(keychain: keychain)
        #expect(reloaded.getFavoriteStatus(for: noiseKey) == nil)

        var emissions = 0
        withObservationTracking {
            _ = reloaded.favorites
        } onChange: {
            MainActor.assumeIsolated {
                emissions += 1
            }
        }
        reloaded.clearFavoriteRelationship(peerNoisePublicKey: Data(repeating: 0x8C, count: 32))
        #expect(emissions == 0)
    }

    @MainActor
    @Test(arguments: [true, false])
    func offlineFavoriteWithNoDMThreadSupportsUnblockByNicknameImmediatelyAndAfterRelaunch(
        viaUIBlock: Bool
    ) async throws {
        try await withSelectedChannel(.mesh) {
            let keychain = MockKeychain()
            let noiseKey = Data((0..<32).map { UInt8(($0 + (viaUIBlock ? 70 : 90)) & 0xFF) })
            let fullPeerID = PeerID(hexData: noiseKey)
            let fingerprint = noiseKey.sha256Fingerprint()
            let favNostr = try NostrIdentity.generate()
            let routeNostr = try NostrIdentity.generate()
            let favHex = favNostr.publicKeyHex.lowercased()
            let routeHex = routeNostr.publicKeyHex.lowercased()
            let nickname = viaUIBlock ? "OfflineUIFav" : "OfflineCmdFav"

            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: noiseKey)
            }

            let env1 = try makePersistentIdentityViewModel(keychain: keychain)
            defer { env1.cleanup() }
            let vm1 = env1.viewModel

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: favNostr.npub,
                peerNickname: nickname
            )
            vm1.nostrPeerRouteStore.upsert(
                noisePublicKey: noiseKey,
                nostrPubkey: routeNostr.npub,
                nickname: nickname
            )
            vm1.syncDirectNostrRoutes()
            vm1.unifiedPeerService.refreshPeers()

            if viaUIBlock {
                vm1.blockMeshPeer(peerID: fullPeerID, displayName: nickname)
            } else {
                let blockResult = vm1.commandProcessor.process("/block @\(nickname)")
                if case .success(let msg) = blockResult {
                    #expect(msg?.contains("blocked \(nickname)") == true)
                } else {
                    Issue.record("Expected /block success for \(nickname), got \(blockResult)")
                }
            }

            #expect(env1.identityManager.isBlocked(fingerprint: fingerprint))
            #expect(env1.identityManager.isNostrBlocked(pubkeyHexLowercased: favHex))
            #expect(env1.identityManager.isNostrBlocked(pubkeyHexLowercased: routeHex))
            #expect(FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey) == nil)
            #expect(vm1.nostrPeerRouteStore.route(forFingerprint: fingerprint) == nil)

            // Same-session `/block` listing and `/unblock <nickname>` work even when blocked via UI with no DM thread.
            if viaUIBlock {
                if case .success(let listMsg) = vm1.commandProcessor.process("/block") {
                    #expect(listMsg?.contains(nickname) == true)
                } else {
                    Issue.record("Expected /block list success")
                }
            }

            // Simulate cold relaunch with a fresh ChatViewModel + SecureIdentityStateManager reading the same Keychain.
            let env2 = try makePersistentIdentityViewModel(keychain: keychain)
            defer { env2.cleanup() }
            let vm2 = env2.viewModel

            #expect(env2.identityManager.isBlocked(fingerprint: fingerprint))
            #expect(env2.identityManager.isNostrBlocked(pubkeyHexLowercased: favHex))
            #expect(env2.identityManager.isNostrBlocked(pubkeyHexLowercased: routeHex))

            if case .success(let listMsg) = vm2.commandProcessor.process("/block") {
                #expect(listMsg?.contains(nickname) == true)
            } else {
                Issue.record("Expected /block list success after relaunch")
            }

            let unblockResult = vm2.commandProcessor.process("/unblock @\(nickname)")
            if case .success(let msg) = unblockResult {
                #expect(msg == "unblocked \(nickname)")
            } else {
                Issue.record("Expected /unblock success after relaunch for \(nickname), got \(unblockResult)")
            }

            #expect(!env2.identityManager.isBlocked(fingerprint: fingerprint))
            #expect(!env2.identityManager.isNostrBlocked(pubkeyHexLowercased: favHex))
            #expect(!env2.identityManager.isNostrBlocked(pubkeyHexLowercased: routeHex))
        }
    }

    @MainActor
    @Test func blockingAndUnblockingPeerWithDifferingFavoriteAndRouteNostrKeysClearsBothKeys() async throws {
        try await withSelectedChannel(.mesh) {
            let env = try makeIsolatedViewModel()
            defer { env.cleanup() }
            let vm = env.viewModel
            let identityManager = env.identityManager

            let noiseKey = Data(repeating: 0x9E, count: 32)
            let fingerprint = noiseKey.sha256Fingerprint()
            let favNostr = try NostrIdentity.generate()
            let routeNostr = try NostrIdentity.generate()
            let favHex = favNostr.publicKeyHex.lowercased()
            let routeHex = routeNostr.publicKeyHex.lowercased()
            let nickname = "DualNostrPeer"

            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: noiseKey)
            }

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: favNostr.npub,
                peerNickname: nickname
            )
            vm.nostrPeerRouteStore.upsert(
                noisePublicKey: noiseKey,
                nostrPubkey: routeNostr.npub,
                nickname: nickname
            )
            vm.syncDirectNostrRoutes()
            vm.unifiedPeerService.refreshPeers()

            let blockResult = vm.commandProcessor.process("/block @\(nickname)")
            if case .success(let msg) = blockResult {
                #expect(msg?.contains("blocked \(nickname)") == true)
            } else {
                Issue.record("Expected /block success, got \(blockResult)")
            }
            #expect(identityManager.isBlocked(fingerprint: fingerprint))
            #expect(identityManager.isNostrBlocked(pubkeyHexLowercased: favHex))
            #expect(identityManager.isNostrBlocked(pubkeyHexLowercased: routeHex))

            let unblockResult = vm.commandProcessor.process("/unblock @\(nickname)")
            if case .success(let msg) = unblockResult {
                #expect(msg == "unblocked \(nickname)")
            } else {
                Issue.record("Expected /unblock success, got \(unblockResult)")
            }
            #expect(!identityManager.isBlocked(fingerprint: fingerprint))
            #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: favHex))
            #expect(!identityManager.isNostrBlocked(pubkeyHexLowercased: routeHex))
        }
    }

    @MainActor
    @Test func unblockResolvesDisambiguatedBlockedOfflinePeerAndIgnoresUnknownPlaceholder() async throws {
        try await withSelectedChannel(.mesh) {
            let keychain = MockKeychain()
            let env = try makePersistentIdentityViewModel(keychain: keychain)
            defer { env.cleanup() }
            let vm = env.viewModel
            let identityManager = env.identityManager

            // 1. Unnamed blocked identity ("Unknown", no petname) must not match /unblock Unknown.
            let unknownKey = Data(repeating: 0xAA, count: 32)
            let unknownFP = unknownKey.sha256Fingerprint()
            identityManager.setBlocked(unknownFP, isBlocked: true)
            if case .error = vm.commandProcessor.process("/unblock Unknown") {
                // Expected: placeholder "Unknown" is not matched.
            } else {
                Issue.record("Expected /unblock Unknown to fail for unnamed blocked peer")
            }
            #expect(identityManager.isBlocked(fingerprint: unknownFP))

            // 2. Blocked offline peer sharing a nickname with a live unblocked peer still resolves via #xxxx.
            let offlineKey = Data(repeating: 0xAB, count: 32)
            let offlinePeerID = PeerID(hexData: offlineKey)
            let offlineFP = offlineKey.sha256Fingerprint()
            let liveKey = Data(repeating: 0xAC, count: 32)
            let livePeerID = PeerID(publicKey: liveKey)
            let liveFP = liveKey.sha256Fingerprint()

            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: offlineKey)
            }
            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: offlineKey,
                peerNostrPublicKey: nil,
                peerNickname: "alice"
            )
            vm.blockMeshPeer(peerID: offlinePeerID, displayName: "alice")
            #expect(identityManager.isBlocked(fingerprint: offlineFP))

            let snapshots = [TransportPeerSnapshot(
                peerID: livePeerID,
                nickname: "alice",
                isConnected: true,
                noisePublicKey: liveKey,
                lastSeen: Date()
            )]
            let vmTransport = vm.meshService as? MockTransport
            vmTransport?.peerFingerprints[livePeerID] = liveFP
            vmTransport?.peerNicknames[livePeerID] = "alice"
            vmTransport?.connectedPeers.insert(livePeerID)
            vmTransport?.updatePeerSnapshots(snapshots)
            vm.unifiedPeerService.didUpdatePeerSnapshots(snapshots)

            // Ambiguous /unblock alice must not falsely claim "alice is not blocked".
            if case .error = vm.commandProcessor.process("/unblock alice") {
                // Expected: ambiguous between offline blocked alice and live unblocked alice.
            } else {
                Issue.record("Expected ambiguous /unblock alice not to misresolve to live unblocked peer")
            }
            #expect(identityManager.isBlocked(fingerprint: offlineFP))

            let disambiguated = "/unblock alice#\(String(offlinePeerID.id.prefix(4)))"
            if case .success(let msg) = vm.commandProcessor.process(disambiguated) {
                #expect(msg?.contains("unblocked") == true)
            } else {
                Issue.record("Expected disambiguated unblock to succeed for \(disambiguated)")
            }
            #expect(!identityManager.isBlocked(fingerprint: offlineFP))
            #expect(!identityManager.isBlocked(fingerprint: liveFP))
        }
    }

    @MainActor
    @Test func blockPrefersUnblockedPeerOverOfflineBlockedSameNameAndUnblockWorksAfterOutgoingOnlyDM() async throws {
        try await withSelectedChannel(.mesh) {
            let keychain = MockKeychain()
            let env = try makePersistentIdentityViewModel(keychain: keychain)
            defer { env.cleanup() }
            let vm = env.viewModel
            let identityManager = env.identityManager

            // 1. Offline blocked peer A ("alice") + live unblocked peer B ("alice"):
            //    `/block alice` must resolve and block unblocked peer B instead of failing.
            let blockedKey = Data(repeating: 0xB1, count: 32)
            let blockedPeerID = PeerID(hexData: blockedKey)
            let blockedFP = blockedKey.sha256Fingerprint()
            let liveKey = Data(repeating: 0xB2, count: 32)
            let livePeerID = PeerID(publicKey: liveKey)
            let liveFP = liveKey.sha256Fingerprint()

            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: blockedKey)
            }
            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: blockedKey,
                peerNostrPublicKey: nil,
                peerNickname: "alice"
            )
            vm.blockMeshPeer(peerID: blockedPeerID, displayName: "alice")
            #expect(identityManager.isBlocked(fingerprint: blockedFP))

            let vmTransport = vm.meshService as? MockTransport
            vmTransport?.peerFingerprints[livePeerID] = liveFP
            vmTransport?.peerNicknames[livePeerID] = "alice"
            vmTransport?.connectedPeers.insert(livePeerID)
            let snapshots = [TransportPeerSnapshot(
                peerID: livePeerID,
                nickname: "alice",
                isConnected: true,
                noisePublicKey: liveKey,
                lastSeen: Date()
            )]
            vmTransport?.updatePeerSnapshots(snapshots)
            vm.unifiedPeerService.didUpdatePeerSnapshots(snapshots)

            if case .success(let msg) = vm.commandProcessor.process("/block alice") {
                #expect(msg?.contains("blocked alice") == true)
            } else {
                Issue.record("Expected /block alice to target unblocked live peer")
            }
            #expect(identityManager.isBlocked(fingerprint: liveFP))

            // 2. Outgoing-only DM thread with an offline blocked favorite ("OutboundOnly")
            //    must not be shadowed by "anon" during `/unblock OutboundOnly`.
            let dmKey = Data(repeating: 0xB3, count: 32)
            let dmPeerID = PeerID(hexData: dmKey)
            let dmFP = dmKey.sha256Fingerprint()
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: dmKey)
            }
            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: dmKey,
                peerNostrPublicKey: nil,
                peerNickname: "OutboundOnly"
            )
            vm.conversations.append(
                BitchatMessage(
                    id: "outgoing-only-1",
                    sender: vm.nickname,
                    content: "hello",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: vm.myPeerID
                ),
                to: .directPeer(dmPeerID)
            )
            vm.blockMeshPeer(peerID: dmPeerID, displayName: "OutboundOnly")
            #expect(identityManager.isBlocked(fingerprint: dmFP))

            if case .success(let msg) = vm.commandProcessor.process("/unblock OutboundOnly") {
                #expect(msg == "unblocked OutboundOnly")
            } else {
                Issue.record("Expected /unblock OutboundOnly to succeed despite outgoing-only DM thread")
            }
            #expect(!identityManager.isBlocked(fingerprint: dmFP))
        }
    }

    /// `/block` must list a name that `/unblock` accepts, also when a second
    /// person has the same nickname. That person can be blocked or not, and
    /// the first person can be in range or gone.
    @MainActor
    @Test(arguments: [true, false], [true, false])
    func blockListsNamesThatUnblockAcceptsWhenTwoPeopleShareANickname(
        secondIsBlocked: Bool,
        firstIsGone: Bool
    ) async throws {
        try await withSelectedChannel(.mesh) {
            let env = try makePersistentIdentityViewModel(keychain: MockKeychain())
            defer { env.cleanup() }
            let vm = env.viewModel
            let nickname = "twin-\(UUID().uuidString.prefix(8))"
            let first = makeLivePeer(nickname: nickname, keyByte: 0xC1)
            let second = makeLivePeer(nickname: nickname, keyByte: 0xC2)

            setLivePeers([first, second], in: vm)
            vm.blockMeshPeer(peerID: first.peerID, displayName: nickname)
            if secondIsBlocked {
                vm.blockMeshPeer(peerID: second.peerID, displayName: nickname)
            }
            if firstIsGone {
                setLivePeers([second], in: vm)
            }

            let listed = try listedMeshBlocks(in: vm)
            #expect(listed.count == (secondIsBlocked ? 2 : 1), "listed: \(listed)")
            #expect(listed.allSatisfy { $0.hasPrefix("\(nickname)#") }, "listed: \(listed)")

            for name in listed {
                if case .error(let message) = vm.commandProcessor.process("/unblock \(name)") {
                    Issue.record("/unblock refused a listed name: \(message)")
                }
            }
            #expect(env.identityManager.getBlockedSocialIdentities().isEmpty)
        }
    }

    /// A nickname that only one person has stays as it is in the list.
    @MainActor
    @Test func blockListsAUniqueNicknameWithoutASuffix() async throws {
        try await withSelectedChannel(.mesh) {
            let env = try makePersistentIdentityViewModel(keychain: MockKeychain())
            defer { env.cleanup() }
            let vm = env.viewModel
            let nickname = "single-\(UUID().uuidString.prefix(8))"
            let peer = makeLivePeer(nickname: nickname, keyByte: 0xC3)
            let other = makeLivePeer(nickname: "other-\(UUID().uuidString.prefix(8))", keyByte: 0xC4)

            setLivePeers([peer, other], in: vm)
            vm.blockMeshPeer(peerID: peer.peerID, displayName: nickname)
            #expect(try listedMeshBlocks(in: vm) == [nickname])

            setLivePeers([], in: vm)
            #expect(try listedMeshBlocks(in: vm) == [nickname])
        }
    }

    /// Another client can announce an empty nickname. The people list then
    /// shows the start of the peer ID, and so do `/block` and `/unblock`.
    @MainActor
    @Test(arguments: [true, false])
    func blockListsAPersonWithoutANicknameByPeerID(isGone: Bool) async throws {
        try await withSelectedChannel(.mesh) {
            let env = try makePersistentIdentityViewModel(keychain: MockKeychain())
            defer { env.cleanup() }
            let vm = env.viewModel
            let peer = makeLivePeer(nickname: "", keyByte: 0xC5)
            let shownName = String(peer.peerID.id.prefix(8))

            setLivePeers([peer], in: vm)
            vm.blockMeshPeer(peerID: peer.peerID, displayName: shownName)
            if isGone {
                setLivePeers([], in: vm)
            }

            #expect(try listedMeshBlocks(in: vm) == [shownName])
            if case .error(let message) = vm.commandProcessor.process("/unblock \(shownName)") {
                Issue.record("/unblock refused a listed name: \(message)")
            }
            #expect(env.identityManager.getBlockedSocialIdentities().isEmpty)
        }
    }

    private func makeLivePeer(nickname: String, keyByte: UInt8) -> TransportPeerSnapshot {
        let noiseKey = Data(repeating: keyByte, count: 32)
        return TransportPeerSnapshot(
            peerID: PeerID(publicKey: noiseKey),
            nickname: nickname,
            isConnected: true,
            noisePublicKey: noiseKey,
            lastSeen: Date()
        )
    }

    /// Replaces the peers in range, as the mesh does when people come and go.
    @MainActor
    private func setLivePeers(_ snapshots: [TransportPeerSnapshot], in viewModel: ChatViewModel) {
        guard let transport = viewModel.meshService as? MockTransport else {
            Issue.record("Expected a MockTransport")
            return
        }
        transport.peerNicknames = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.peerID, $0.nickname) })
        transport.peerFingerprints = Dictionary(uniqueKeysWithValues: snapshots.compactMap { snapshot in
            snapshot.noisePublicKey.map { (snapshot.peerID, $0.sha256Fingerprint()) }
        })
        transport.connectedPeers = Set(snapshots.map(\.peerID))
        transport.updatePeerSnapshots(snapshots)
        viewModel.unifiedPeerService.didUpdatePeerSnapshots(snapshots)
    }

    /// The names in the mesh part of the `/block` reply.
    @MainActor
    private func listedMeshBlocks(in viewModel: ChatViewModel) throws -> [String] {
        guard case .success(let message) = viewModel.commandProcessor.process("/block") else {
            Issue.record("Expected /block to list the blocked people")
            return []
        }
        let meshPart = try #require(message?.components(separatedBy: " | ").first)
        let names = meshPart.replacingOccurrences(of: "blocked peers: ", with: "")
        return names == "none" ? [] : names.components(separatedBy: ", ")
    }

    // MARK: - /pay

    @MainActor
    @Test func payWithoutArgumentsPrintsUsage() {
        let processor = makePayProcessor(context: MockCommandContextProvider())
        switch processor.process("/pay") {
        case .success(let message):
            #expect(message?.contains("usage: /pay") == true)
        default:
            Issue.record("Expected success (usage) result")
        }
    }

    @MainActor
    @Test func payRejectsInvalidToken() {
        let context = MockCommandContextProvider()
        let processor = makePayProcessor(context: context)
        for bad in ["/pay nonsense", "/pay cashuAshort", "/pay cashuA!!!!!!!!!!!!!!!!"] {
            switch processor.process(bad) {
            case .error:
                break
            default:
                Issue.record("Expected error for \(bad)")
            }
        }
        #expect(context.sentPrivateMessages.isEmpty)
        #expect(context.sentPublicMessages.isEmpty)
    }

    @MainActor
    @Test func paySendsBareTokenInPrivateChat() {
        let context = MockCommandContextProvider()
        let peerID = PeerID(str: "abcd1234abcd1234")
        context.selectedPrivateChatPeer = peerID
        let processor = makePayProcessor(context: context)
        let token = Self.cashuV3Token(mint: "https://mint.example.com", amounts: [16])
        #expect(token.utf8.count <= PrivateMessagePacket.maxContentUTF8Bytes)

        // cashu: URI form must be normalized to the bare token before sending
        switch processor.process("/pay cashu:\(token)") {
        case .success(let message):
            #expect(message?.contains("16 sat") == true)
        default:
            Issue.record("Expected success result")
        }
        #expect(context.sentPrivateMessages.count == 1)
        #expect(context.sentPrivateMessages.first?.content == token)
        #expect(context.sentPrivateMessages.first?.peerID == peerID)
        #expect(context.sentPublicMessages.isEmpty)
    }

    @MainActor
    @Test func payInPublicChannelRequiresExplicitConfirm() {
        let context = MockCommandContextProvider()
        let processor = makePayProcessor(context: context)

        switch processor.process("/pay \(Self.validV3Token)") {
        case .error(let message):
            #expect(message.contains("public") == true)
        default:
            Issue.record("Expected error without confirm")
        }
        #expect(context.sentPublicMessages.isEmpty)

        switch processor.process("/pay \(Self.validV3Token) public") {
        case .success:
            break
        default:
            Issue.record("Expected success with confirm")
        }
        #expect(context.sentPublicMessages == [Self.validV3Token])
        #expect(context.sentPrivateMessages.isEmpty)
    }

    @MainActor
    @Test func payRejectsTruncatedOrJunkV4Token() {
        let context = MockCommandContextProvider()
        context.selectedPrivateChatPeer = PeerID(str: "abcd1234abcd1234")
        let processor = makePayProcessor(context: context)

        // Truncated V4 (definite-length CBOR can no longer be walked) and
        // pure base64 junk under the cashuB prefix must both be refused.
        let truncatedV4 = String(Self.validV4Token.prefix(Self.validV4Token.count - 12))
        let junkV4 = "cashuB" + String(repeating: "Q", count: 40)
        for bad in ["/pay \(truncatedV4)", "/pay \(junkV4)"] {
            switch processor.process(bad) {
            case .error(let message):
                #expect(message.contains("invalid cashu token") == true)
            default:
                Issue.record("Expected error for \(bad)")
            }
        }
        #expect(context.sentPrivateMessages.isEmpty)
        #expect(context.sentPublicMessages.isEmpty)
    }

    @MainActor
    @Test func paySendsValidDefiniteLengthV4Token() {
        let context = MockCommandContextProvider()
        let peerID = PeerID(str: "abcd1234abcd1234")
        context.selectedPrivateChatPeer = peerID
        let processor = makePayProcessor(context: context)

        switch processor.process("/pay \(Self.validV4Token)") {
        case .success(let message):
            #expect(message?.contains("21 sat") == true)
        default:
            Issue.record("Expected success result for valid V4 token")
        }
        #expect(context.sentPrivateMessages.count == 1)
        #expect(context.sentPrivateMessages.first?.content == Self.validV4Token)
    }

    @MainActor
    @Test(arguments: [false, true]) func payRefusesAPrivateTokenThatDoesNotFitTheWire(isGeohash: Bool) {
        let context = MockCommandContextProvider()
        context.selectedPrivateChatPeer = isGeohash
            ? PeerID(nostr_: String(repeating: "a", count: 64))
            : PeerID(str: "abcd1234abcd1234")
        let processor = makePayProcessor(context: context)
        let token = Self.cashuV3Token(mint: "https://mint.example.com/" + String(repeating: "a", count: 240))
        #expect(token.utf8.count > PrivateMessagePacket.maxContentUTF8Bytes)

        switch processor.process("/pay \(token)") {
        case .error(let message):
            #expect(message == String(localized: "content.delivery.reason.too_long", defaultValue: "message too long"))
        default:
            Issue.record("Expected the oversized token to be refused")
        }
        #expect(context.sentPrivateMessages.isEmpty)
    }

    @MainActor
    @Test func groupCommandDispatchesAllSubcommandsAndReturnsUsageOnInvalidArgs() {
        let context = MockCommandContextProvider()
        let processor = makePayProcessor(context: context)

        for bad in ["/group", "/group bogus"] {
            if case .error = processor.process(bad) {
                // Expected usage error
            } else {
                Issue.record("Expected usage error for \(bad)")
            }
        }

        _ = processor.process("/group create alpha")
        _ = processor.process("/group invite @bob")
        _ = processor.process("/group remove @bob")
        _ = processor.process("/group leave")
        _ = processor.process("/group list")

        // Verify /help also returns help text without crashing.
        if case .success(let help) = processor.process("/help") {
            #expect(help?.contains("/group") == true)
            #expect(help?.contains("/pay") == true)
        } else {
            Issue.record("Expected /help to succeed")
        }
    }

    @MainActor
    @Test func payNumericAmountEnforcesPublicConfirmationAndBalanceCheck() {
        let context = MockCommandContextProvider()
        let processor = makePayProcessor(context: context)

        // Numeric /pay in public channel without `public` suffix is blocked by confirmation gate.
        context.selectedPrivateChatPeer = nil
        switch processor.process("/pay 100 coffee") {
        case .error(let message):
            #expect(message.lowercased().contains("public"))
        default:
            Issue.record("Expected public confirmation error for numeric /pay")
        }

        // In DM (or with `public` confirm) with an amount larger than wallet balance -> insufficient balance.
        context.selectedPrivateChatPeer = PeerID(str: "abcd1234abcd1234")
        switch processor.process("/pay 999999999") {
        case .error(let message):
            #expect(!message.isEmpty)
        default:
            Issue.record("Expected insufficient balance error")
        }
    }

    @MainActor
    @Test func dropCommandIsRemovedAndOmittedFromHelp() {
        let context = MockCommandContextProvider()
        let processor = makePayProcessor(context: context)

        if case .error(let message) = processor.process("/drop hello") {
            #expect(message.contains("/drop"))
        } else {
            Issue.record("Expected unknown command error for removed /drop command")
        }

        #expect(!CommandProcessor.helpText.contains("/drop"))
        #expect(!CommandInfo.all(isGeoPublic: false, isGeoDM: false).map(\.alias).contains("/drop"))
        #expect(!CommandInfo.all(isGeoPublic: true, isGeoDM: false).map(\.alias).contains("/drop"))
    }

    /// 21-sat single-mint V3 token (proofs of 1+4+16).
    private static let validV3Token = cashuV3Token(mint: "https://mint.example.com")

    private static func cashuV3Token(mint: String, amounts: [Int] = [1, 4, 16]) -> String {
        let json: [String: Any] = [
            "token": [[
                "mint": mint,
                "proofs": amounts.enumerated().map { index, amount in
                    ["amount": amount, "id": "009a1f293253e41e", "secret": "s-\(index)", "C": "02c"]
                }
            ]],
            "unit": "sat"
        ]
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: json)
        } catch {
            fatalError("Failed to encode test V3 Cashu token: \(error)")
        }
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "cashuA" + b64
    }

    /// 21-sat single-mint definite-length V4 (CBOR) token (proofs of 1+4+16).
    private static let validV4Token: String = {
        func head(_ major: UInt8, _ value: UInt64) -> [UInt8] {
            switch value {
            case 0...23: return [(major << 5) | UInt8(value)]
            case 24...0xFF: return [(major << 5) | 24, UInt8(value)]
            default: return [(major << 5) | 25, UInt8(value >> 8), UInt8(value & 0xFF)]
            }
        }
        func text(_ s: String) -> [UInt8] { head(3, UInt64(s.utf8.count)) + Array(s.utf8) }
        func bytes(_ b: [UInt8]) -> [UInt8] { head(2, UInt64(b.count)) + b }
        func uint(_ v: UInt64) -> [UInt8] { head(0, v) }
        func array(_ items: [[UInt8]]) -> [UInt8] { head(4, UInt64(items.count)) + items.flatMap { $0 } }
        func map(_ pairs: [(String, [UInt8])]) -> [UInt8] { head(5, UInt64(pairs.count)) + pairs.flatMap { text($0.0) + $0.1 } }

        let proofs = [UInt64(1), 4, 16].enumerated().map { index, amount in
            map([("a", uint(amount)), ("s", text("secret-\(index)")), ("c", bytes([0x02, 0xAB, 0xCD]))])
        }
        let cbor = map([
            ("m", text("https://mint.example.com")),
            ("u", text("sat")),
            ("t", array([map([("i", bytes([0x00, 0xAD, 0x26, 0x8C])), ("p", array(proofs))])]))
        ])
        let b64 = Data(cbor).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "cashuB" + b64
    }()

    @MainActor
    private func makePayProcessor(context: MockCommandContextProvider) -> CommandProcessor {
        CommandProcessor(
            contextProvider: context,
            meshService: MockTransport(),
            identityManager: MockIdentityManager(MockKeychain())
        )
    }

    @MainActor
    private func makeIsolatedViewModel() throws -> (
        viewModel: ChatViewModel,
        transport: MockTransport,
        identityManager: MockIdentityManager,
        cleanup: () -> Void
    ) {
        let suiteName = "CommandProcessorTests.vm.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let locSuiteName = "CommandProcessorTests.loc.\(UUID().uuidString)"
        let locDefaults = try #require(UserDefaults(suiteName: locSuiteName))
        let keychain = MockKeychain()
        let identityManager = MockIdentityManager(keychain)
        let transport = MockTransport()
        let historyStore = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: false,
            persistenceEnabledProvider: { false },
            notificationCenter: NotificationCenter()
        )
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            transport: transport,
            locationManager: LocationChannelManager(storage: locDefaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: historyStore,
            panicMediaWipe: {}
        )
        return (
            viewModel: viewModel,
            transport: transport,
            identityManager: identityManager,
            cleanup: {
                defaults.removePersistentDomain(forName: suiteName)
                locDefaults.removePersistentDomain(forName: locSuiteName)
            }
        )
    }

    @MainActor
    private func makePersistentIdentityViewModel(keychain: MockKeychain) throws -> (
        viewModel: ChatViewModel,
        identityManager: SecureIdentityStateManager,
        cleanup: () -> Void
    ) {
        let suiteName = "CommandProcessorTests.persist.vm.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let locSuiteName = "CommandProcessorTests.persist.loc.\(UUID().uuidString)"
        let locDefaults = try #require(UserDefaults(suiteName: locSuiteName))
        let identityManager = SecureIdentityStateManager(keychain)
        let historyStore = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: false,
            persistenceEnabledProvider: { false },
            notificationCenter: NotificationCenter()
        )
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: identityManager,
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: locDefaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: historyStore,
            panicMediaWipe: {}
        )
        return (
            viewModel: viewModel,
            identityManager: identityManager,
            cleanup: {
                defaults.removePersistentDomain(forName: suiteName)
                locDefaults.removePersistentDomain(forName: locSuiteName)
            }
        )
    }

    @MainActor
    private func withSelectedChannel<T>(
        _ channel: ChannelID,
        context: MockCommandContextProvider? = nil,
        perform work: @MainActor () throws -> T
    ) async rethrows -> T {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let originalChannel = LocationChannelManager.shared.selectedChannel
            let originalContextChannel = context?.activeChannel
            await setSelectedChannel(channel, context: context)
            do {
                let result = try work()
                await setSelectedChannel(originalChannel, context: context, explicitChannel: originalContextChannel)
                return result
            } catch {
                await setSelectedChannel(originalChannel, context: context, explicitChannel: originalContextChannel)
                throw error
            }
        }
    }

    @MainActor
    private func setSelectedChannel(
        _ channel: ChannelID,
        context: MockCommandContextProvider? = nil,
        explicitChannel: ChannelID? = nil
    ) async {
        context?.activeChannel = explicitChannel ?? channel
        LocationChannelManager.shared.select(channel)
        _ = await TestHelpers.waitUntil({ LocationChannelManager.shared.selectedChannel == channel })
    }

    private func makeMessage(sender: String, content: String) -> BitchatMessage {
        BitchatMessage(
            sender: sender,
            content: content,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            isRelay: false
        )
    }

    /// Gives a mesh peer, or an anonymous geohash participant whose key also
    /// ends in `ab12`, the name `anon#ab12`. `/block` lists a feed-blocked
    /// key that ends in `ab12` under the same name. Returns a check for
    /// whether that peer is blocked.
    @MainActor
    private func addPeerNamedAnonAB12(
        onMesh: Bool,
        blocked: Bool,
        context: MockCommandContextProvider,
        transport: MockTransport,
        identityManager: MockIdentityManager
    ) -> () -> Bool {
        if onMesh {
            let peerID = PeerID(str: "abcd1234abcd1234")
            context.nicknameToPeerID["anon#ab12"] = peerID
            transport.peerFingerprints[peerID] = "fp-anon"
            identityManager.setBlocked("fp-anon", isBlocked: blocked)
            return { identityManager.isBlocked(fingerprint: "fp-anon") }
        }
        let participant = String(repeating: "d", count: 60) + "ab12"
        context.displayNameToNostrPubkey["anon#ab12"] = participant
        identityManager.setNostrBlocked(participant, isBlocked: blocked)
        return { identityManager.isNostrBlocked(pubkeyHexLowercased: participant) }
    }
}

@MainActor
private final class MockCommandContextProvider: CommandContextProvider {
    var nickname: String
    var activeChannel: ChannelID = .mesh
    var selectedPrivateChatPeer: PeerID?
    var blockedUsers: Set<String> = []
    var privateChats: [PeerID: [BitchatMessage]] = [:]
    let idBridge: NostrIdentityBridge

    var nicknameToPeerID: [String: PeerID] = [:]
    var visibleGeoParticipants: [CommandGeoParticipant] = []
    var displayNameToNostrPubkey: [String: String] = [:]

    private(set) var startedPrivateChats: [PeerID] = []
    private(set) var sentPrivateMessages: [(content: String, peerID: PeerID)] = []
    private(set) var clearCurrentPublicTimelineCallCount = 0
    private(set) var sentPublicRawMessages: [String] = []
    private(set) var localPrivateSystemMessages: [(content: String, peerID: PeerID)] = []
    private(set) var publicSystemMessages: [String] = []
    private(set) var commandOutputs: [String] = []
    private(set) var commandOutputDestinations: [CommandOutputDestination] = []
    private(set) var geohashBlockListChangeCount = 0

    init(nickname: String = "tester", idBridge: NostrIdentityBridge = NostrIdentityBridge(keychain: MockKeychain())) {
        self.nickname = nickname
        self.idBridge = idBridge
    }

    func getPeerIDForNickname(_ nickname: String) -> PeerID? {
        nicknameToPeerID[nickname]
    }

    func getVisibleGeoParticipants() -> [CommandGeoParticipant] {
        visibleGeoParticipants
    }

    func nostrPubkeyForDisplayName(_ displayName: String) -> String? {
        displayNameToNostrPubkey[displayName]
    }

    func geohashBlockListDidChange() {
        geohashBlockListChangeCount += 1
    }

    func startPrivateChat(with peerID: PeerID) {
        startedPrivateChats.append(peerID)
    }

    func sendPrivateMessage(_ content: String, to peerID: PeerID) {
        sentPrivateMessages.append((content, peerID))
    }

    func clearCurrentPublicTimeline() {
        clearCurrentPublicTimelineCallCount += 1
    }

    private(set) var clearedPrivateChats: [PeerID] = []
    func clearPrivateChat(_ peerID: PeerID) {
        clearedPrivateChats.append(peerID)
        privateChats[peerID] = []
    }

    func sendPublicRaw(_ content: String) {
        sentPublicRawMessages.append(content)
    }

    private(set) var sentPublicMessages: [String] = []
    func sendPublicMessage(_ content: String) {
        sentPublicMessages.append(content)
    }

    func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID) {
        localPrivateSystemMessages.append((content, peerID))
    }

    func addPublicSystemMessage(_ content: String) {
        publicSystemMessages.append(content)
    }

    func currentCommandDestination() -> CommandOutputDestination {
        if let peerID = selectedPrivateChatPeer {
            return .privateChat(peerID)
        }
        return .meshTimeline
    }

    func addCommandOutput(_ content: String, to destination: CommandOutputDestination) {
        commandOutputs.append(content)
        commandOutputDestinations.append(destination)
    }

    // Groups: record the parsed subcommand + argument the processor forwarded.
    private(set) var groupCommands: [(subcommand: String, argument: String)] = []

    func groupCreate(named name: String) -> CommandResult {
        groupCommands.append(("create", name))
        return .handled
    }

    func groupInvite(nickname: String) -> CommandResult {
        groupCommands.append(("invite", nickname))
        return .handled
    }

    func groupRemove(nickname: String) -> CommandResult {
        groupCommands.append(("remove", nickname))
        return .handled
    }

    func groupLeave() -> CommandResult {
        groupCommands.append(("leave", ""))
        return .handled
    }

    func groupList() -> CommandResult {
        groupCommands.append(("list", ""))
        return .handled
    }

    func isPeerBlocked(_ peerID: PeerID) -> Bool { false }
    func isGeoDMBlocked(_ peerID: PeerID) -> Bool { false }
    func hasGeoDMRecipientKey(_ peerID: PeerID) -> Bool { true }
    func isGroupMember(_ groupPeerID: PeerID) -> Bool { true }
}
