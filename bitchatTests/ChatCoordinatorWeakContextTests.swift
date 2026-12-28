import BitFoundation
import Foundation
import SwiftUI
import Testing
@testable import bitchat

@Suite("Coordinator weak-context teardown safety")
@MainActor
struct ChatCoordinatorWeakContextTests {
    @Test func allCoordinatorsFormatterAndBootstrapperNoOpAfterOwnerDeallocates() async throws {
        let suiteName = "ChatCoordinatorWeakContextTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let transport = MockTransport()
        weak var weakOwner: ChatViewModel?

        let composer: ChatComposerCoordinator
        let delivery: ChatDeliveryCoordinator
        let group: ChatGroupCoordinator
        let lifecycle: ChatLifecycleCoordinator
        let liveVoice: ChatLiveVoiceCoordinator
        let outgoing: ChatOutgoingCoordinator
        let peerIdentity: ChatPeerIdentityCoordinator
        let peerList: ChatPeerListCoordinator
        let privateConversation: ChatPrivateConversationCoordinator
        let publicConversation: ChatPublicConversationCoordinator
        let transportEvent: ChatTransportEventCoordinator
        let verification: ChatVerificationCoordinator
        let vouch: ChatVouchCoordinator
        let formatter: ChatMessageFormatter
        let bootstrapper: ChatViewModelBootstrapper

        do {
            let keychain = MockKeychain()
            let owner = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                locationManager: LocationChannelManager(storage: defaults),
                userDefaults: defaults,
                panicMediaWipe: {}
            )
            weakOwner = owner

            composer = ChatComposerCoordinator(context: owner)
            delivery = ChatDeliveryCoordinator(context: owner)
            group = ChatGroupCoordinator(context: owner)
            lifecycle = ChatLifecycleCoordinator(context: owner)
            liveVoice = ChatLiveVoiceCoordinator(context: owner, sweepsOnInit: false)
            outgoing = ChatOutgoingCoordinator(context: owner)
            peerIdentity = ChatPeerIdentityCoordinator(context: owner)
            peerList = ChatPeerListCoordinator(context: owner)
            privateConversation = ChatPrivateConversationCoordinator(context: owner)
            publicConversation = ChatPublicConversationCoordinator(context: owner)
            transportEvent = ChatTransportEventCoordinator(context: owner)
            verification = ChatVerificationCoordinator(context: owner)
            vouch = ChatVouchCoordinator(context: owner)
            formatter = ChatMessageFormatter(viewModel: owner)
            bootstrapper = ChatViewModelBootstrapper(viewModel: owner)

            // Register async callbacks while the owner is live so firing them
            // after teardown exercises the exact async main-queue race.
            verification.setupNoiseCallbacks()
            vouch.setupNoiseCallbacks()
        }

        // Let any startup microtasks release transient references to owner.
        for _ in 0..<4 {
            await Task.yield()
        }
        #expect(weakOwner == nil)

        let peer = PeerID(str: "0102030405060708")
        let sampleMessage = BitchatMessage(
            id: "teardown-msg",
            sender: "alice",
            content: "@bob hello",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            senderPeerID: peer
        )

        // Synchronous and async entry points must all return safe defaults
        // without trapping on a dangling unowned context.
        var draft = "@al"
        composer.updateAutocomplete(for: draft, cursorPosition: draft.count)
        #expect(composer.completeNickname("alice", in: &draft) == draft.count)
        #expect(composer.parseMentions(from: "@alice hi").isEmpty)

        delivery.cleanupOldReadReceipts()
        #expect(delivery.deliveryStatus(for: sampleMessage.id) == nil)
        #expect(!delivery.updateMessageDeliveryStatus(sampleMessage.id, status: .sent))
        #expect(!delivery.updateAcknowledgedMessageDeliveryStatus(sampleMessage.id, status: .delivered(to: "alice", at: Date()), from: [peer]))

        _ = group.createGroup(named: "test")
        _ = group.inviteMember(nickname: "alice")
        _ = group.removeMember(nickname: "alice")
        _ = group.listGroups()
        group.refreshMemberNostrRoutingFromFavorites()
        #expect(!group.promoteCoAdmin(fingerprint: "fp", in: peer))
        #expect(!group.demoteCoAdmin(fingerprint: "fp", in: peer))
        group.replayPendingGroupKeyUpdates(forFingerprint: "fp", peerID: peer)
        group.handleGroupInvitePayload(from: peer, payload: Data())
        group.handleGroupKeyUpdatePayload(from: peer, payload: Data())

        lifecycle.handleDidBecomeActive()
        lifecycle.handleScreenshotCaptured()
        lifecycle.saveIdentityState()
        lifecycle.applicationWillTerminate()
        lifecycle.markPrivateMessagesAsRead(from: peer)
        #expect(lifecycle.getPrivateChatMessages(for: peer).isEmpty)

        liveVoice.handleVoiceFramePayload(from: peer, payload: Data(), timestamp: Date())
        liveVoice.handlePublicVoiceFramePayload(from: peer, nickname: "alice", payload: Data(), timestamp: Date())
        #expect(!liveVoice.absorbFinalizedVoiceNote(sampleMessage))
        liveVoice.resetForPanic()

        #expect(!outgoing.sendMessage("hello"))
        outgoing.sendMeshWave()

        peerIdentity.openMostRelevantPrivateChat()
        #expect(!peerIdentity.isPeerBlocked(peer))
        #expect(!peerIdentity.hasUnreadMessages(for: peer))
        peerIdentity.updatePrivateChatPeerIfNeeded()
        peerIdentity.startPrivateChat(with: peer)
        peerIdentity.endPrivateChat()
        peerIdentity.updateEncryptionStatusForPeers()
        #expect(peerIdentity.getEncryptionStatus(for: peer) == .none)
        #expect(!peerIdentity.resolveNickname(for: peer).isEmpty)
        #expect(peerIdentity.getMyFingerprint().isEmpty)
        #expect(peerIdentity.getPeerIDForNickname("alice") == nil)
        #expect(peerIdentity.nicknameForPeer(peer) == "anon")

        peerList.didUpdatePeerListSynchronously([peer])
        peerList.didUpdatePeerList([peer])

        privateConversation.sendPrivateMessage("hi", to: peer)
        privateConversation.sendPrivateEmote("* waves", localEcho: "* waves", to: peer)
        privateConversation.sendGeohashDM("hi", to: PeerID(nostr_: String(repeating: "a", count: 64)))
        privateConversation.flushPendingGeohashDMs()
        privateConversation.handlePrivateMessage(sampleMessage)
        #expect(!privateConversation.isDuplicateMessage(sampleMessage.id, targetPeerID: peer))
        #expect(!privateConversation.isMessageBlocked(sampleMessage))
        privateConversation.migratePrivateChatsIfNeeded(for: peer)

        #expect(publicConversation.visibleGeohashPeople().isEmpty)
        #expect(publicConversation.geohashParticipantCount(for: "9q8yy") == 0)
        #expect(!publicConversation.isBlocked(String(repeating: "a", count: 64)))
        publicConversation.blockGeohashUser(pubkeyHexLowercased: String(repeating: "a", count: 64), displayName: "alice")
        publicConversation.unblockGeohashUser(pubkeyHexLowercased: String(repeating: "a", count: 64), displayName: "alice")
        #expect(publicConversation.displayNameForNostrPubkey(String(repeating: "a", count: 64)) == "anon#aaaa")
        _ = publicConversation.currentPublicSender()
        publicConversation.removeMessage(withID: sampleMessage.id)
        publicConversation.clearCurrentPublicTimeline()
        publicConversation.addSystemMessage("notice")
        publicConversation.sendPublicRaw("raw")
        #expect(!publicConversation.handlePublicMessage(sampleMessage))
        publicConversation.checkForMentions(sampleMessage)
        #expect(publicConversation.actionHapticKind(for: sampleMessage) == nil)

        #expect(!transportEvent.didReceiveMessageSynchronously(sampleMessage))
        transportEvent.didReceivePublicMessageSynchronously(
            from: peer,
            nickname: "alice",
            content: "hi",
            timestamp: Date(),
            messageID: "m1",
            radioCopyTag: nil
        )
        transportEvent.didReceiveNoisePayloadSynchronously(from: peer, type: .privateMessage, payload: Data(), timestamp: Date())
        transportEvent.didConnectToPeerSynchronously(peer)
        transportEvent.didDisconnectFromPeerSynchronously(peer)

        verification.verifyFingerprint(for: peer)
        verification.unverifyFingerprint(for: peer)
        verification.loadVerifiedFingerprints()
        verification.handleVerifyChallengePayload(from: peer, payload: Data())
        verification.handleVerifyResponsePayload(from: peer, payload: Data())

        vouch.peerAuthenticated(peer, fingerprint: "fp")
        vouch.peersUpdated([peer])
        vouch.vouchToConnectedVerifiedPeers()
        #expect(!vouch.attemptVouch(to: peer, fingerprint: "fp"))
        vouch.handleVouchPayload(from: peer, payload: Data())

        _ = formatter.formatMessageAsText(sampleMessage, colorScheme: .dark)
        _ = formatter.formatMessageBody(sampleMessage, colorScheme: .dark)
        _ = formatter.formatMessageHeader(sampleMessage, colorScheme: .dark)
        _ = formatter.formatModernSenderName(sampleMessage, colorScheme: .dark)
        #expect(!formatter.isSelfMessage(sampleMessage))
        _ = formatter.colorForPeer(id: peer, isDark: true)
        _ = formatter.colorForSenderName("alice", isDark: true)

        bootstrapper.configure()

        // Drain the main queue so async tasks queued after owner teardown
        // (such as `peerList.didUpdatePeerList`) complete cleanly.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
