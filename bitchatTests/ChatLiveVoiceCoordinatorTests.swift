//
// ChatLiveVoiceCoordinatorTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import AVFoundation
import Testing
import Combine
import Foundation
import BitFoundation
@testable import bitchat

@MainActor
private final class MockChatLiveVoiceContext: ChatLiveVoiceContext {
    var nickname = "me"
    var myPeerID = PeerID(str: "0102030405060708")
    var selectedPrivateChatPeer: PeerID?
    var isAppActive = true
    var sendReadReceiptsEnabled = true
    var routeReadReceiptResult = true
    var isViewingPublicMeshTimeline = false
    var blockedPeers: Set<PeerID> = []
    var nicknamesByPeerID: [PeerID: String] = [:]
    var authorizedGroups: [Data: (groupPeerID: PeerID, members: Set<PeerID>)] = [:]

    private(set) var handledPrivateMessages: [BitchatMessage] = []
    private(set) var appendedPublicMessages: [BitchatMessage] = []
    private(set) var upsertedMessages: [(message: BitchatMessage, peerID: PeerID)] = []
    private(set) var upsertedPublicMessages: [BitchatMessage] = []
    private(set) var removedMessageIDs: [String] = []
    private(set) var sentReadReceipts: [(receipt: ReadReceipt, peerID: PeerID)] = []
    private(set) var talkerUpdates: [String?] = []
    private(set) var directTalkerUpdates: [LiveVoiceTalker?] = []
    private(set) var appendedGroupMessages: [(message: BitchatMessage, groupPeerID: PeerID)] = []
    private(set) var privateMutationLog: [String] = []
    private var readReceiptMessageIDs: Set<String> = []
    var directConversationPeerIDByMessageID: [String: PeerID] = [:]
    var trustedRemoteMediaPeers: Set<PeerID> = []
    var diskCacheAllowedPeers: Set<PeerID> = []
    var onRemovePrivateMessage: (() -> Void)?

    func directConversationPeerID(containingMessageID messageID: String) -> PeerID? {
        directConversationPeerIDByMessageID[messageID]
    }
    func isTrustedRemoteMediaPeer(_ peerID: PeerID) -> Bool {
        trustedRemoteMediaPeers.contains(peerID)
    }
    func allowsEncryptedMediaDiskCache(for peerID: PeerID) -> Bool {
        diskCacheAllowedPeers.contains(peerID)
    }

    func isPeerBlocked(_ peerID: PeerID) -> Bool { blockedPeers.contains(peerID) }
    func resolveNickname(for peerID: PeerID) -> String { nicknamesByPeerID[peerID] ?? "alice" }
    func setActiveDirectVoiceTalker(_ talker: LiveVoiceTalker?) {
        if directTalkerUpdates.last ?? nil != talker {
            directTalkerUpdates.append(talker)
        }
    }
    func resolveAuthorizedGroupPeerID(forGroupID groupID: Data, senderPeerID: PeerID) -> PeerID? {
        guard let group = authorizedGroups[groupID],
              group.members.contains(senderPeerID) else {
            return nil
        }
        return group.groupPeerID
    }
    func appendGroupLiveVoiceMessage(_ message: BitchatMessage, to groupPeerID: PeerID) {
        appendedGroupMessages.append((message, groupPeerID))
    }
    func autoListenPolicyKey(for peerID: PeerID) -> String { peerID.id }
    func autoListenPolicyFallbackKeys(for peerID: PeerID) -> [String] { [] }
    func handlePrivateMessage(_ message: BitchatMessage) { handledPrivateMessages.append(message) }
    func appendPublicMeshMessage(_ message: BitchatMessage) { appendedPublicMessages.append(message) }
    func upsertPrivateMessage(_ message: BitchatMessage, in peerID: PeerID) {
        upsertedMessages.append((message, peerID))
        privateMutationLog.append("upsert:\(message.id)")
    }
    func upsertPublicMeshMessage(_ message: BitchatMessage) {
        upsertedPublicMessages.append(message)
    }
    @discardableResult
    func removePrivateMessage(withID messageID: String) -> BitchatMessage? {
        removedMessageIDs.append(messageID)
        privateMutationLog.append("remove:\(messageID)")
        onRemovePrivateMessage?()
        return nil
    }
    func hasSentReadReceipt(_ messageID: String) -> Bool {
        readReceiptMessageIDs.contains(messageID)
    }
    func markReadReceiptSent(_ messageID: String) -> Bool {
        readReceiptMessageIDs.insert(messageID).inserted
    }
    private(set) var withheldReadReceiptIDs: Set<String> = []
    func hasWithheldReadReceipt(_ messageID: String) -> Bool {
        withheldReadReceiptIDs.contains(messageID)
    }
    @discardableResult
    func markReadReceiptWithheld(_ messageID: String) -> Bool {
        guard readReceiptMessageIDs.insert(messageID).inserted else { return false }
        withheldReadReceiptIDs.insert(messageID)
        return true
    }
    @discardableResult
    func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool {
        sentReadReceipts.append((receipt, peerID))
        return routeReadReceiptResult
    }
    func removeMessage(withID messageID: String, cleanupFile: Bool) {
        removedMessageIDs.append(messageID)
    }
    func setActivePublicVoiceTalker(_ nickname: String?) {
        if talkerUpdates.last ?? nil != nickname {
            talkerUpdates.append(nickname)
        }
    }
}

@MainActor
struct ChatLiveVoiceCoordinatorTests {
    private let peer = PeerID(str: "aaaabbbbcccc0001")

    private func makeBurstID(_ fill: UInt8) -> Data {
        Data(repeating: fill, count: VoiceBurstPacket.burstIDSize)
    }

    private func send(_ packet: VoiceBurstPacket, to coordinator: ChatLiveVoiceCoordinator, from peerID: PeerID) {
        coordinator.handleVoiceFramePayload(from: peerID, payload: packet.encode(), timestamp: Date())
    }

    private func captureSuffix(burstID: Data, peerID: PeerID, scope: VoiceBurstScope) -> String {
        "\(burstID.hexEncodedString())_\(peerID.id)_\(scope == .directMessage ? "dm" : "mesh").aac"
    }

    /// Name of a capture still streaming in.
    private func liveCaptureName(burstID: Data, peerID: PeerID, scope: VoiceBurstScope = .directMessage) -> String {
        "voice_live_" + captureSuffix(burstID: burstID, peerID: peerID, scope: scope)
    }

    /// Name a finished capture is promoted to when it becomes the bubble's
    /// replayable fallback.
    private func fallbackName(burstID: Data, peerID: PeerID, scope: VoiceBurstScope = .directMessage) -> String {
        "voice_" + captureSuffix(burstID: burstID, peerID: peerID, scope: scope)
    }

    private func incomingFileURL(named name: String) -> URL? {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        ) else { return nil }
        return base
            .appendingPathComponent("files/voicenotes/incoming", isDirectory: true)
            .appendingPathComponent(name)
    }

    private func incomingFileURL(burstID: Data, peerID: PeerID, scope: VoiceBurstScope = .directMessage) -> URL? {
        incomingFileURL(named: liveCaptureName(burstID: burstID, peerID: peerID, scope: scope))
    }

    private func fallbackFileURL(burstID: Data, peerID: PeerID, scope: VoiceBurstScope = .directMessage) -> URL? {
        incomingFileURL(named: fallbackName(burstID: burstID, peerID: peerID, scope: scope))
    }

    /// Fresh store rooted in its own temp directory so quota/sweep tests
    /// never touch the shared application-support media directories.
    private func makeTempStore() throws -> (store: BLEIncomingFileStore, incoming: URL, cleanup: () -> Void) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ptt-store-\(UUID().uuidString)", isDirectory: true)
        let store = BLEIncomingFileStore(baseDirectory: base)
        let incoming = try store.incomingDirectory(subdirectory: "voicenotes/incoming")
        return (store, incoming, { try? FileManager.default.removeItem(at: base) })
    }

    private func setModificationDate(_ date: Date, at url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    @Test func burstCreatesBubbleAndPersistsFramesInOrder() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }
        let burstID = makeBurstID(0xA1)
        defer { fallbackFileURL(burstID: burstID, peerID: peer).map { try? FileManager.default.removeItem(at: $0) } }

        let frame1 = Data(repeating: 0x01, count: 60)
        let frame2 = Data(repeating: 0x02, count: 60)

        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        #expect(context.handledPrivateMessages.count == 1)
        let bubble = try #require(context.handledPrivateMessages.first)
        #expect(bubble.isPrivate)
        #expect(bubble.senderPeerID == peer)
        #expect(bubble.content == "[voice] voice_live_\(burstID.hexEncodedString())_\(peer.id)_dm.aac")
        #expect(coordinator.isLiveVoiceMessage(bubble))

        // Deliver out of order: seq 2 buffers behind the seq-1 hole, then
        // seq 1 releases both in order.
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .frames([frame2]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([frame1]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 3, kind: .end(totalDataPackets: 2, durationMs: 128))), to: coordinator, from: peer)

        // The finished capture is promoted off its voice_live_ name.
        let url = try #require(fallbackFileURL(burstID: burstID, peerID: peer))
        let written = try Data(contentsOf: url)
        var expected = ADTSFramer.frame(frame1)
        expected.append(ADTSFramer.frame(frame2))
        #expect(written == expected)
        let liveURL = try #require(incomingFileURL(burstID: burstID, peerID: peer))
        #expect(!FileManager.default.fileExists(atPath: liveURL.path))

        // Burst ended: no longer live, bubble republished pointing at the
        // promoted file.
        #expect(!coordinator.isLiveVoiceMessage(bubble))
        let republished = try #require(context.upsertedMessages.last { $0.message.id == bubble.id })
        #expect(republished.message.content == "[voice] \(fallbackName(burstID: burstID, peerID: peer))")
        #expect(context.removedMessageIDs.isEmpty)
    }

    private final class SilentPlaybackEngine: PTTPlaybackEngine {
        var configChangeObject: AnyObject? { nil }
        func start() throws {}
        func play() {}
        func stop() {}
        func schedule(
            _ buffer: AVAudioPCMBuffer,
            completionType: PTTPlaybackCompletionType,
            completionHandler: @escaping @Sendable (PTTPlaybackCompletionEvent) -> Void
        ) {}
    }

    private struct SilentSession: SessionApplying {
        func setCategory(_ category: AudioSessionCoordinator.Category) throws {}
        func setActive(_ active: Bool, notifyOthersOnDeactivation: Bool) throws {}
    }

    private func encodeSineFrames(seconds: Double = 0.4) throws -> [Data] {
        let encoder = try #require(PTTFrameEncoder())
        let format = try #require(PTTAudioFormat.pcmFormat)
        let totalFrames = AVAudioFrameCount(seconds * PTTAudioFormat.sampleRate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames))
        buffer.frameLength = totalFrames
        let channel = try #require(buffer.floatChannelData?[0])
        for i in 0..<Int(totalFrames) {
            channel[i] = sinf(2 * .pi * 440 * Float(i) / Float(PTTAudioFormat.sampleRate)) * 0.5
        }
        return encoder.encode(buffer)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(TestConstants.settleTimeout))
        while !condition(), ContinuousClock.now < deadline {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(condition())
    }

    private func makeIsolatedBurstPlayer() throws -> PTTBurstPlayer {
        let candidate = PTTBurstPlayer(
            coordinator: AudioSessionCoordinator(session: SilentSession()),
            exclusivity: VoiceNotePlaybackCoordinator(),
            makeEngine: { SilentPlaybackEngine() }
        )
        return try #require(candidate)
    }

    @Test func leavingTheChatStopsTheTailOfAFinishedBurst() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let wasMuted = PTTSettings.isAutoListenMuted
            defer { PTTSettings.isAutoListenMuted = wasMuted }
            PTTSettings.isAutoListenMuted = false
            let (store, _, cleanup) = try makeTempStore()
            defer { cleanup() }
            let context = MockChatLiveVoiceContext()
            context.selectedPrivateChatPeer = peer
            let coordinator = ChatLiveVoiceCoordinator(context: context, fileStore: store, sweepsOnInit: false)
            coordinator.liveVoiceEnabled = { true }
            coordinator.isForegroundAppActive = { true }
            let player = try makeIsolatedBurstPlayer()
            coordinator.makeBurstPlayer = { player }
            let burstID = makeBurstID(0xD8)
            let frames = try encodeSineFrames()
            send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
            send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames(frames))), to: coordinator, from: peer)
            send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 400))), to: coordinator, from: peer)
            await waitUntil { player.isPlaying }
            #expect(!player.stopped)

            context.selectedPrivateChatPeer = nil
            coordinator.stopPlaybackOutsideVisibleConversation()
            #expect(player.stopped)
        }
    }

    @Test func leavingTheChatStopsPlaybackAndKeepsRecording() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let wasMuted = PTTSettings.isAutoListenMuted
            defer { PTTSettings.isAutoListenMuted = wasMuted }
            PTTSettings.isAutoListenMuted = false
            let (store, _, cleanup) = try makeTempStore()
            defer { cleanup() }
            let context = MockChatLiveVoiceContext()
            context.selectedPrivateChatPeer = peer
            let coordinator = ChatLiveVoiceCoordinator(context: context, fileStore: store, sweepsOnInit: false)
            coordinator.liveVoiceEnabled = { true }
            coordinator.isForegroundAppActive = { true }
            let player = try makeIsolatedBurstPlayer()
            coordinator.makeBurstPlayer = { player }
            let frames = try encodeSineFrames()
            send(try #require(VoiceBurstPacket(burstID: makeBurstID(0xD7), seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
            send(try #require(VoiceBurstPacket(burstID: makeBurstID(0xD7), seq: 1, kind: .frames(frames))), to: coordinator, from: peer)
            let bubble = try #require(context.handledPrivateMessages.first)
            await waitUntil { player.isPlaying }
            #expect(!player.stopped)

            context.selectedPrivateChatPeer = nil
            coordinator.stopPlaybackOutsideVisibleConversation()
            #expect(player.stopped)
            #expect(coordinator.isLiveVoiceMessage(bubble))
        }
    }

    @Test func leavingTheVisibleConversationStopsPlaybackThroughSelectionWiring() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let wasMuted = PTTSettings.isAutoListenMuted
            let wasPublicAutoPlay = PTTSettings.publicAutoPlayEnabled
            defer {
                PTTSettings.isAutoListenMuted = wasMuted
                PTTSettings.publicAutoPlayEnabled = wasPublicAutoPlay
            }
            PTTSettings.isAutoListenMuted = false
            PTTSettings.publicAutoPlayEnabled = true

            let keychain = MockKeychain()
            let defaults = UserDefaults(suiteName: "ChatLiveVoiceCoordinatorTests.wire.\(UUID().uuidString)")!
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: MockIdentityManager(keychain),
                transport: MockTransport(),
                userDefaults: defaults,
                panicMediaWipe: {}
            )
            let (store, _, cleanup) = try makeTempStore()
            defer { cleanup() }
            let coordinator = ChatLiveVoiceCoordinator(
                context: viewModel,
                fileStore: store,
                sweepsOnInit: false
            )
            coordinator.liveVoiceEnabled = { true }
            coordinator.isForegroundAppActive = { true }
            viewModel.liveVoiceCoordinator = coordinator

            let dmPlayer = try makeIsolatedBurstPlayer()
            coordinator.makeBurstPlayer = { dmPlayer }
            viewModel.selectedPrivateChatPeer = peer
            let dmFrames = try encodeSineFrames()
            send(
                try #require(VoiceBurstPacket(burstID: makeBurstID(0xD9), seq: 0, kind: .start(codec: .aacLC16kMono))),
                to: coordinator,
                from: peer
            )
            send(
                try #require(VoiceBurstPacket(burstID: makeBurstID(0xD9), seq: 1, kind: .frames(dmFrames))),
                to: coordinator,
                from: peer
            )
            await waitUntil { dmPlayer.isPlaying }
            #expect(!dmPlayer.stopped)
            viewModel.selectedPrivateChatPeer = nil
            #expect(dmPlayer.stopped)

            let meshPlayer = try makeIsolatedBurstPlayer()
            coordinator.makeBurstPlayer = { meshPlayer }
            viewModel.activeChannel = .mesh
            let meshFrames = try encodeSineFrames()
            coordinator.handlePublicVoiceFramePayload(
                from: peer,
                nickname: "alice",
                payload: try #require(VoiceBurstPacket(burstID: makeBurstID(0xDA), seq: 0, kind: .start(codec: .aacLC16kMono))).encode(),
                timestamp: Date()
            )
            coordinator.handlePublicVoiceFramePayload(
                from: peer,
                nickname: "alice",
                payload: try #require(VoiceBurstPacket(burstID: makeBurstID(0xDA), seq: 1, kind: .frames(meshFrames))).encode(),
                timestamp: Date()
            )
            await waitUntil { meshPlayer.isPlaying }
            #expect(!meshPlayer.stopped)
            viewModel.activeChannel = .location(GeohashChannel(level: .city, geohash: "u4pruy"))
            #expect(meshPlayer.stopped)
        }
    }

    @Test func absorbsFinalizedNoteIntoLiveBubble() throws {
        let context = MockChatLiveVoiceContext()
        context.selectedPrivateChatPeer = peer
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }
        coordinator.makeBurstPlayer = { nil }
        let burstID = makeBurstID(0xB2)
        let hex = burstID.hexEncodedString()
        let fileName = "voice_\(hex).m4a"
        let stableMessageID = try #require(PrivateMediaMessageIdentity.stableID(
            senderPeerID: peer,
            recipientPeerID: context.myPeerID,
            fileName: fileName
        ))

        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 7, count: 50)]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)
        let bubble = try #require(context.handledPrivateMessages.first)
        // The user read the live bubble, then left before the finalized file
        // arrived. Stable-ID adoption must preserve that read state.
        #expect(context.markReadReceiptSent(bubble.id))
        context.selectedPrivateChatPeer = nil

        let note = BitchatMessage(
            id: stableMessageID,
            sender: "alice",
            content: "[voice] \(fileName)",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "me",
            senderPeerID: peer
        )
        #expect(coordinator.absorbFinalizedVoiceNote(note))

        // The finalized note adopts the sender-correlatable ID, removes the
        // receiver-local live ID, and emits a fresh READ now that the sender
        // has created its finalized media row.
        let replacement = try #require(context.upsertedMessages.last)
        #expect(replacement.message.id == stableMessageID)
        #expect(replacement.message.content == note.content)
        #expect(replacement.peerID == peer)
        #expect(context.removedMessageIDs.contains(bubble.id))
        #expect(Array(context.privateMutationLog.suffix(2)) == [
            "upsert:\(stableMessageID)",
            "remove:\(bubble.id)"
        ])
        #expect(context.sentReadReceipts.count == 1)
        #expect(context.sentReadReceipts.first?.receipt.originalMessageID == stableMessageID)
        #expect(context.sentReadReceipts.first?.peerID == peer)
        // The promoted partial capture is deleted in favor of the note.
        let url = try #require(fallbackFileURL(burstID: burstID, peerID: peer))
        #expect(!FileManager.default.fileExists(atPath: url.path))

        // Absorption is one-shot.
        #expect(!coordinator.absorbFinalizedVoiceNote(note))
    }

    @Test func absorbDoesNotEmitReadReceiptWhenBackgroundedOrDisabled() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }
        coordinator.makeBurstPlayer = { nil }

        let burstID = makeBurstID(0xC1)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 7, count: 50)]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)

        // Chat is selected, but app is backgrounded/locked: must NOT emit READ.
        context.selectedPrivateChatPeer = peer
        context.isAppActive = false
        let fileName = "voice_\(burstID.hexEncodedString()).m4a"
        let note = BitchatMessage(
            id: "stable-bg-voice",
            sender: "alice",
            content: "[voice] \(fileName)",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "me",
            senderPeerID: peer
        )
        #expect(coordinator.absorbFinalizedVoiceNote(note))
        #expect(context.sentReadReceipts.isEmpty)
        #expect(!context.hasSentReadReceipt("stable-bg-voice"))

        // Active app, but read receipts disabled: also must NOT emit READ.
        let burstID2 = makeBurstID(0xC2)
        send(try #require(VoiceBurstPacket(burstID: burstID2, seq: 1, kind: .frames([Data(repeating: 7, count: 50)]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID2, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)

        context.isAppActive = true
        context.sendReadReceiptsEnabled = false
        let note2 = BitchatMessage(
            id: "stable-disabled-voice",
            sender: "alice",
            content: "[voice] voice_\(burstID2.hexEncodedString()).m4a",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "me",
            senderPeerID: peer
        )
        #expect(coordinator.absorbFinalizedVoiceNote(note2))
        #expect(context.sentReadReceipts.isEmpty)
        // The read is recorded as withheld, so turning receipts on later never sends it.
        #expect(context.hasWithheldReadReceipt("stable-disabled-voice"))
    }

    @Test func absorbKeepsWithheldBubbleReadWithheldAfterReceiptsTurnOn() throws {
        let context = MockChatLiveVoiceContext()
        context.selectedPrivateChatPeer = peer
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }
        coordinator.makeBurstPlayer = { nil }
        let burstID = makeBurstID(0xC3)

        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 7, count: 50)]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)
        let bubble = try #require(context.handledPrivateMessages.first)
        // The user read the live bubble with receipts off, left the chat, and
        // turned receipts on before the finalized file arrived.
        #expect(context.markReadReceiptWithheld(bubble.id))
        context.selectedPrivateChatPeer = nil
        context.sendReadReceiptsEnabled = true

        let note = BitchatMessage(
            id: "stable-withheld-voice",
            sender: "alice",
            content: "[voice] voice_\(burstID.hexEncodedString()).m4a",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "me",
            senderPeerID: peer
        )
        #expect(coordinator.absorbFinalizedVoiceNote(note))

        // The adopted ID keeps the withheld state: no READ now, and none on a
        // later read pass.
        #expect(context.sentReadReceipts.isEmpty)
        #expect(context.hasWithheldReadReceipt("stable-withheld-voice"))
    }

    @Test func absorbSendsReadForWithheldBubbleWhenUserViewsFinishedNote() throws {
        let context = MockChatLiveVoiceContext()
        context.selectedPrivateChatPeer = peer
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }
        coordinator.makeBurstPlayer = { nil }
        let burstID = makeBurstID(0xC4)

        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 7, count: 50)]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)
        let bubble = try #require(context.handledPrivateMessages.first)
        #expect(context.markReadReceiptWithheld(bubble.id))
        // Receipts are on again and the chat is open when the note arrives:
        // the user reads the finished note now, so its READ goes out.
        context.sendReadReceiptsEnabled = true

        let note = BitchatMessage(
            id: "stable-viewed-voice",
            sender: "alice",
            content: "[voice] voice_\(burstID.hexEncodedString()).m4a",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "me",
            senderPeerID: peer
        )
        #expect(coordinator.absorbFinalizedVoiceNote(note))

        #expect(context.sentReadReceipts.map(\.receipt.originalMessageID) == ["stable-viewed-voice"])
        #expect(!context.hasWithheldReadReceipt("stable-viewed-voice"))
    }

    @Test func absorbIgnoresUnrelatedVoiceNotes() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }

        // A classic voice note (date-stamped name) and a live-capture name
        // must both pass through untouched.
        let classic = BitchatMessage(
            sender: "alice", content: "[voice] voice_20260708_1201.m4a", timestamp: Date(),
            isRelay: false, isPrivate: true, recipientNickname: "me", senderPeerID: peer
        )
        #expect(!coordinator.absorbFinalizedVoiceNote(classic))
        let liveCapture = BitchatMessage(
            sender: "alice", content: "[voice] voice_live_aabbccdd00112233.aac", timestamp: Date(),
            isRelay: false, isPrivate: true, recipientNickname: "me", senderPeerID: peer
        )
        #expect(!coordinator.absorbFinalizedVoiceNote(liveCapture))
        // Unknown burst ID.
        let unknown = BitchatMessage(
            sender: "alice", content: "[voice] voice_ffffffffffffffff.m4a", timestamp: Date(),
            isRelay: false, isPrivate: true, recipientNickname: "me", senderPeerID: peer
        )
        #expect(!coordinator.absorbFinalizedVoiceNote(unknown))
    }

    @Test func canceledBurstRemovesBubbleAndFile() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }
        let burstID = makeBurstID(0xC3)

        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 9, count: 40)]))), to: coordinator, from: peer)
        let bubble = try #require(context.handledPrivateMessages.first)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .canceled)), to: coordinator, from: peer)

        #expect(context.removedMessageIDs == [bubble.id])
        let url = try #require(incomingFileURL(burstID: burstID, peerID: peer))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!coordinator.isLiveVoiceMessage(bubble))
    }

    @Test func emptyBurstLeavesNoBubble() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }
        let burstID = makeBurstID(0xD4)

        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        let bubble = try #require(context.handledPrivateMessages.first)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .end(totalDataPackets: 0, durationMs: 0))), to: coordinator, from: peer)

        // Nothing audible arrived: the placeholder bubble is withdrawn.
        #expect(context.removedMessageIDs == [bubble.id])
    }

    @Test func ignoresBlockedPeersAndUnknownControlPackets() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }

        context.blockedPeers = [peer]
        send(try #require(VoiceBurstPacket(burstID: makeBurstID(0xE5), seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        #expect(context.handledPrivateMessages.isEmpty)

        context.blockedPeers = []
        // END/CANCELED for a burst that never started must not create state.
        send(try #require(VoiceBurstPacket(burstID: makeBurstID(0xE6), seq: 5, kind: .end(totalDataPackets: 4, durationMs: 256))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: makeBurstID(0xE7), seq: 5, kind: .canceled)), to: coordinator, from: peer)
        #expect(context.handledPrivateMessages.isEmpty)
    }

    @Test func concurrentAssemblyCapDropsExtraBursts() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }

        var cleanup: [Data] = []
        defer {
            for burstID in cleanup {
                incomingFileURL(burstID: burstID, peerID: peer).map { try? FileManager.default.removeItem(at: $0) }
            }
        }
        for i in 0..<TransportConfig.pttMaxConcurrentAssemblies {
            let burstID = makeBurstID(UInt8(0x10 + i))
            cleanup.append(burstID)
            send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        }
        #expect(context.handledPrivateMessages.count == TransportConfig.pttMaxConcurrentAssemblies)

        send(try #require(VoiceBurstPacket(burstID: makeBurstID(0xFF), seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        #expect(context.handledPrivateMessages.count == TransportConfig.pttMaxConcurrentAssemblies)
    }

    @Test func liveVoiceToggleOffDropsInboundFrames() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { false }
        let burstID = makeBurstID(0xE8)

        // Off means classic-notes-only: no live bubble, no partial file.
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 5, count: 40)]))), to: coordinator, from: peer)
        #expect(context.handledPrivateMessages.isEmpty)
        let url = try #require(incomingFileURL(burstID: burstID, peerID: peer))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func publicBurstCreatesMeshBubbleAndTracksTalker() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }
        let burstID = makeBurstID(0x71)
        defer {
            incomingFileURL(burstID: burstID, peerID: peer, scope: .publicMesh).map { try? FileManager.default.removeItem(at: $0) }
            fallbackFileURL(burstID: burstID, peerID: peer, scope: .publicMesh).map { try? FileManager.default.removeItem(at: $0) }
        }

        func sendPublic(_ packet: VoiceBurstPacket) {
            coordinator.handlePublicVoiceFramePayload(from: peer, nickname: "bob", payload: packet.encode(), timestamp: Date())
        }

        sendPublic(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))))
        sendPublic(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 3, count: 50)]))))

        // Bubble appends straight to the mesh store with the verified
        // nickname, and the floor-courtesy indicator names the talker.
        #expect(context.handledPrivateMessages.isEmpty)
        let bubble = try #require(context.appendedPublicMessages.first)
        #expect(!bubble.isPrivate)
        #expect(bubble.sender == "bob")
        #expect(context.talkerUpdates.last == "bob")

        sendPublic(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))))
        // Burst over: talker cleared, bubble republished into the mesh store.
        #expect(context.talkerUpdates.last == .some(nil))
        #expect(context.upsertedPublicMessages.contains { $0.id == bubble.id })

        // The broadcast finalized note absorbs into the same bubble.
        let note = BitchatMessage(
            sender: "bob", content: "[voice] voice_\(burstID.hexEncodedString()).m4a", timestamp: Date(),
            isRelay: false, isPrivate: false, senderPeerID: peer
        )
        #expect(coordinator.absorbFinalizedVoiceNote(note))
        let replacement = try #require(context.upsertedPublicMessages.last)
        #expect(replacement.id == bubble.id)
        #expect(replacement.content == note.content)
        #expect(!replacement.isPrivate)
    }

    @Test func absorbEnforcesScopeBinding() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }
        let burstID = makeBurstID(0x72)
        defer { fallbackFileURL(burstID: burstID, peerID: peer).map { try? FileManager.default.removeItem(at: $0) } }

        // A DM burst...
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 4, count: 40)]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)

        // ...must not be replaced by a *public* note claiming the same burst.
        let publicNote = BitchatMessage(
            sender: "alice", content: "[voice] voice_\(burstID.hexEncodedString()).m4a", timestamp: Date(),
            isRelay: false, isPrivate: false, senderPeerID: peer
        )
        #expect(!coordinator.absorbFinalizedVoiceNote(publicNote))
    }

    @Test func burstIDParsingFromFileNames() {
        let expected = Data(hexString: "00112233445566ff")
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "voice_00112233445566ff.m4a") == expected)
        // BLEIncomingFileStore prefixes persisted files with "<UUID>_".
        #expect(
            ChatLiveVoiceCoordinator.burstID(
                fromVoiceFileName: "\(UUID().uuidString)_voice_00112233445566ff.m4a"
            ) == expected
        )
        #expect(
            ChatLiveVoiceCoordinator.burstID(
                fromVoiceFileName: "\(UUID().uuidString.lowercased())_voice_00112233445566ff (1).m4a"
            ) == expected
        )
        // Uniquified and suffixed .m4a copies keep the leading hex run.
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "voice_00112233445566ff (1).m4a") == expected)
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "voice_00112233445566ff_live.m4a") == expected)
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "voice_20260708_120000.m4a") == nil)
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "voice_live_00112233445566ff.aac") == nil)
        #expect(
            ChatLiveVoiceCoordinator.burstID(
                fromVoiceFileName: "\(UUID().uuidString)_voice_live_00112233445566ff.aac"
            ) == nil
        )
        // Per-peer, per-scope live capture and promoted .aac fallback names must stay unabsorbable.
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "voice_live_00112233445566ff_aaaabbbbcccc0001.aac") == nil)
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "voice_live_00112233445566ff_aaaabbbbcccc0001_dm.aac") == nil)
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "voice_live_00112233445566ff_aaaabbbbcccc0001_mesh.aac") == nil)
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "voice_00112233445566ff_aaaabbbbcccc0001_dm.aac") == nil)
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "../voice_00112233445566ff.m4a") == nil)
        #expect(ChatLiveVoiceCoordinator.burstID(fromVoiceFileName: "other.m4a") == nil)
    }

    @Test func absorbsBLEIncomingFileStoreUUIDPrefixedFinalizedVoiceNote() throws {
        let (store, incoming, cleanup) = try makeTempStore()
        defer { cleanup() }

        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, fileStore: store, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }

        let burstID = makeBurstID(0xB9)
        let originalFileName = "voice_\(burstID.hexEncodedString()).m4a"
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 0x07, count: 50)]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)

        let bubble = try #require(context.handledPrivateMessages.first)
        let fallbackURL = incoming.appendingPathComponent(fallbackName(burstID: burstID, peerID: peer))
        #expect(FileManager.default.fileExists(atPath: fallbackURL.path))

        // Persist the finalized note through the real BLEIncomingFileStore,
        // which produces "<UUID>_voice_<burstID>.m4a".
        let savedURL = try #require(store.save(
            data: Data("finalized-m4a".utf8),
            preferredName: originalFileName,
            subdirectory: "voicenotes/incoming",
            fallbackExtension: "m4a",
            defaultPrefix: "voice"
        ))
        #expect(savedURL.lastPathComponent != originalFileName)
        #expect(savedURL.lastPathComponent.hasSuffix("_\(originalFileName)"))

        let stableID = try #require(PrivateMediaMessageIdentity.stableID(
            senderPeerID: peer,
            recipientPeerID: context.myPeerID,
            fileName: originalFileName
        ))
        let finalizedNote = BitchatMessage(
            id: stableID,
            sender: "alice",
            content: "[voice] \(savedURL.lastPathComponent)",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "me",
            senderPeerID: peer
        )

        #expect(coordinator.absorbFinalizedVoiceNote(finalizedNote))
        let replacement = try #require(context.upsertedMessages.last)
        #expect(replacement.message.id == stableID)
        #expect(replacement.message.content == finalizedNote.content)
        #expect(replacement.peerID == peer)
        #expect(context.removedMessageIDs.contains(bubble.id))
        #expect(!FileManager.default.fileExists(atPath: fallbackURL.path))
    }

    @Test func absorbsFinalizedVoiceNoteAcrossShortIDAndStableNoiseKeyAndMigratedThread() throws {
        let (store, incoming, cleanup) = try makeTempStore()
        defer { cleanup() }

        let noiseKey = Data(repeating: 0x22, count: 32)
        let stableNoisePeer = PeerID(hexData: noiseKey)
        let shortPeer = PeerID(publicKey: noiseKey)
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, fileStore: store, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }

        let burstID = makeBurstID(0xBA)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 0x05, count: 48)]))), to: coordinator, from: shortPeer)
        let bubble = try #require(context.handledPrivateMessages.first)
        // Simulate DM migration from short BLE ID to stable 64-hex Noise key.
        context.directConversationPeerIDByMessageID[bubble.id] = stableNoisePeer
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: shortPeer)

        // Republish on burst end targets the migrated conversation key.
        #expect(context.upsertedMessages.last?.peerID == stableNoisePeer)

        let finalizedNote = BitchatMessage(
            id: "nostr-blossom-finalized-1",
            sender: "alice",
            content: "[voice] \(UUID().uuidString)_voice_\(burstID.hexEncodedString()).m4a",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "me",
            senderPeerID: stableNoisePeer
        )

        #expect(coordinator.absorbFinalizedVoiceNote(finalizedNote))
        let replacement = try #require(context.upsertedMessages.last)
        #expect(replacement.message.id == finalizedNote.id)
        #expect(replacement.message.content == finalizedNote.content)
        #expect(replacement.peerID == stableNoisePeer)
        #expect(context.removedMessageIDs.contains(bubble.id))
        let fallbackURL = incoming.appendingPathComponent(fallbackName(burstID: burstID, peerID: shortPeer))
        #expect(!FileManager.default.fileExists(atPath: fallbackURL.path))
    }

    @Test func collidingBurstIDFromAnotherPeerCannotHijackAssembly() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }
        let burstID = makeBurstID(0x73)
        let attacker = PeerID(str: "ddddeeeeffff0002")
        defer {
            fallbackFileURL(burstID: burstID, peerID: peer).map { try? FileManager.default.removeItem(at: $0) }
            incomingFileURL(burstID: burstID, peerID: attacker).map { try? FileManager.default.removeItem(at: $0) }
        }

        // The victim starts a burst; the attacker races a START reusing the
        // observed burst ID from a different peer.
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: attacker)

        // Two distinct bubbles on two distinct files — no capture.
        #expect(context.handledPrivateMessages.count == 2)
        let victimBubble = try #require(context.handledPrivateMessages.first)
        let attackerBubble = try #require(context.handledPrivateMessages.last)
        #expect(victimBubble.id != attackerBubble.id)
        #expect(victimBubble.content != attackerBubble.content)

        // The victim's frames still land in the victim's file, untouched by
        // the attacker's assembly.
        let victimFrame = Data(repeating: 0x0A, count: 60)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([victimFrame]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)
        let victimURL = try #require(fallbackFileURL(burstID: burstID, peerID: peer))
        #expect(try Data(contentsOf: victimURL) == ADTSFramer.frame(victimFrame))
        let attackerURL = try #require(incomingFileURL(burstID: burstID, peerID: attacker))
        #expect((try? Data(contentsOf: attackerURL))?.isEmpty == true)
        #expect(!coordinator.isLiveVoiceMessage(victimBubble))
        #expect(coordinator.isLiveVoiceMessage(attackerBubble))
    }

    @Test func sameBurstIDCoexistsAcrossScopes() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }
        let burstID = makeBurstID(0x74)
        defer {
            fallbackFileURL(burstID: burstID, peerID: peer).map { try? FileManager.default.removeItem(at: $0) }
            fallbackFileURL(burstID: burstID, peerID: peer, scope: .publicMesh).map { try? FileManager.default.removeItem(at: $0) }
        }

        // A DM burst and a public burst reusing the same burst ID open
        // independent assemblies instead of colliding.
        let dmFrame = Data(repeating: 6, count: 50)
        let publicFrame = Data(repeating: 7, count: 50)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([dmFrame]))), to: coordinator, from: peer)
        coordinator.handlePublicVoiceFramePayload(
            from: peer,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([publicFrame]))).encode(),
            timestamp: Date()
        )
        #expect(context.handledPrivateMessages.count == 1)
        #expect(context.appendedPublicMessages.count == 1)
        let dmBubble = try #require(context.handledPrivateMessages.first)
        let publicBubble = try #require(context.appendedPublicMessages.first)

        // Ending the public burst leaves the DM assembly live.
        coordinator.handlePublicVoiceFramePayload(
            from: peer,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))).encode(),
            timestamp: Date()
        )
        #expect(!coordinator.isLiveVoiceMessage(publicBubble))
        #expect(coordinator.isLiveVoiceMessage(dmBubble))

        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)
        #expect(!coordinator.isLiveVoiceMessage(dmBubble))

        // The scope in the file name keeps the two captures on distinct
        // paths: both survive with intact contents instead of one truncating
        // or deleting the other (both promoted off their live names by now).
        let dmURL = try #require(fallbackFileURL(burstID: burstID, peerID: peer))
        let publicURL = try #require(fallbackFileURL(burstID: burstID, peerID: peer, scope: .publicMesh))
        #expect(dmURL != publicURL)
        #expect(try Data(contentsOf: dmURL) == ADTSFramer.frame(dmFrame))
        #expect(try Data(contentsOf: publicURL) == ADTSFramer.frame(publicFrame))

        // Absorption still routes each note by its scope.
        let dmNote = BitchatMessage(
            sender: "alice", content: "[voice] voice_\(burstID.hexEncodedString()).m4a", timestamp: Date(),
            isRelay: false, isPrivate: true, recipientNickname: "me", senderPeerID: peer
        )
        #expect(coordinator.absorbFinalizedVoiceNote(dmNote))
        #expect(try #require(context.upsertedMessages.last).message.id == dmNote.id)
        #expect(context.removedMessageIDs.contains(dmBubble.id))
    }

    @Test func finalizedNoteBindsToItsAuthenticatedSender() throws {
        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(context: context, sweepsOnInit: false)
        coordinator.liveVoiceEnabled = { true }
        let burstID = makeBurstID(0x75)
        let hex = burstID.hexEncodedString()
        let attacker = PeerID(str: "ddddeeeeffff0002")
        defer {
            fallbackFileURL(burstID: burstID, peerID: peer).map { try? FileManager.default.removeItem(at: $0) }
            fallbackFileURL(burstID: burstID, peerID: attacker).map { try? FileManager.default.removeItem(at: $0) }
        }

        // The attacker's colliding burst finishes FIRST, then the victim's.
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 1, count: 40)]))), to: coordinator, from: attacker)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: attacker)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 2, count: 40)]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)
        #expect(context.handledPrivateMessages.count == 2)
        let attackerBubble = try #require(context.handledPrivateMessages.first)
        let victimBubble = try #require(context.handledPrivateMessages.last)

        // The real sender's note absorbs into the real sender's bubble.
        let note = BitchatMessage(
            sender: "alice", content: "[voice] voice_\(hex).m4a", timestamp: Date(),
            isRelay: false, isPrivate: true, recipientNickname: "me", senderPeerID: peer
        )
        #expect(coordinator.absorbFinalizedVoiceNote(note))
        let replacement = try #require(context.upsertedMessages.last)
        #expect(replacement.message.id == note.id)
        #expect(replacement.peerID == peer)
        #expect(context.removedMessageIDs.contains(victimBubble.id))

        // The attacker's note can only ever claim the attacker's own bubble.
        let attackerNote = BitchatMessage(
            sender: "mallory", content: "[voice] voice_\(hex).m4a", timestamp: Date(),
            isRelay: false, isPrivate: true, recipientNickname: "me", senderPeerID: attacker
        )
        #expect(coordinator.absorbFinalizedVoiceNote(attackerNote))
        let attackerReplacement = try #require(context.upsertedMessages.last)
        #expect(attackerReplacement.message.id == attackerNote.id)
        #expect(attackerReplacement.peerID == attacker)
        #expect(context.removedMessageIDs.contains(attackerBubble.id))

        // Both registry entries are consumed — nothing left to hijack.
        #expect(!coordinator.absorbFinalizedVoiceNote(note))
    }

    @Test func liveBurstEnforcesIncomingMediaQuota() async throws {
        let (store, incoming, cleanup) = try makeTempStore()
        defer { cleanup() }

        // Pre-seed enough finalized media that the burst's reservation pushes
        // usage over the 100 MB quota: the oldest file must be evicted.
        let oldURL = incoming.appendingPathComponent("voice_old.m4a")
        let newURL = incoming.appendingPathComponent("voice_new.m4a")
        try Data(count: 60 * 1024 * 1024).write(to: oldURL)
        try Data(count: 45 * 1024 * 1024).write(to: newURL)
        try setModificationDate(Date(timeIntervalSinceNow: -3600), at: oldURL)
        try setModificationDate(Date(timeIntervalSinceNow: -60), at: newURL)

        let context = MockChatLiveVoiceContext()
        // Use a generous idle timeout: writing the 105 MiB test file below can
        // exceed the 5s production default under parallel simulator I/O load.
        let coordinator = ChatLiveVoiceCoordinator(context: context, fileStore: store, idleTimeoutSeconds: 60)
        coordinator.liveVoiceEnabled = { true }
        let burstID = makeBurstID(0x76)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        await coordinator._test_drainQuotaQueue()

        // Oldest evicted, newer survivor + reservation fit under the quota,
        // and the capture file lives under the injected store's base.
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(FileManager.default.fileExists(atPath: newURL.path))
        let liveURL = incoming.appendingPathComponent(liveCaptureName(burstID: burstID, peerID: peer))
        #expect(FileManager.default.fileExists(atPath: liveURL.path))
        let remaining = try FileManager.default.contentsOfDirectory(at: incoming, includingPropertiesForKeys: [.fileSizeKey])
            .compactMap { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
            .reduce(0, +)
        #expect(remaining + TransportConfig.pttMaxBurstBytes <= 100 * 1024 * 1024)
    }

    @Test func inFlightLiveCaptureIsNeverEvicted() async throws {
        let (store, incoming, cleanup) = try makeTempStore()
        defer { cleanup() }

        let context = MockChatLiveVoiceContext()
        // Use a generous idle timeout: writing the 105 MiB test file below can
        // exceed the 5s production default under parallel simulator I/O load.
        let coordinator = ChatLiveVoiceCoordinator(context: context, fileStore: store, idleTimeoutSeconds: 60)
        coordinator.liveVoiceEnabled = { true }
        let burstID = makeBurstID(0x77)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 8, count: 60)]))), to: coordinator, from: peer)
        await coordinator._test_drainQuotaQueue()
        let liveURL = incoming.appendingPathComponent(liveCaptureName(burstID: burstID, peerID: peer))
        #expect(FileManager.default.fileExists(atPath: liveURL.path))

        // Make the streaming partial the LRU-oldest candidate, then blow the
        // quota and open a second burst to trigger eviction.
        try setModificationDate(Date(timeIntervalSinceNow: -7200), at: liveURL)
        let bigURL = incoming.appendingPathComponent("voice_big.m4a")
        try Data(count: 105 * 1024 * 1024).write(to: bigURL)
        send(try #require(VoiceBurstPacket(burstID: makeBurstID(0x78), seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        await coordinator._test_drainQuotaQueue()

        // Eviction skipped the in-flight partial and deleted the big file.
        #expect(FileManager.default.fileExists(atPath: liveURL.path))
        #expect(!FileManager.default.fileExists(atPath: bigURL.path))
    }

    @Test func resetForPanicDrainsInFlightAndFencesQueuedQuotaEnforcement() async throws {
        final class BlockingQuotaFileManager: FileManager {
            private let lock = NSLock()
            let allowFirstScanExit = DispatchSemaphore(value: 0)
            private var _scanCount = 0
            private var _firstScanStarted = false
            private var _firstScanFinished = false

            var scanCount: Int { lock.withLock { _scanCount } }
            var firstScanStarted: Bool { lock.withLock { _firstScanStarted } }
            var firstScanFinished: Bool { lock.withLock { _firstScanFinished } }

            override func contentsOfDirectory(
                at url: URL,
                includingPropertiesForKeys keys: [URLResourceKey]?,
                options mask: FileManager.DirectoryEnumerationOptions = []
            ) throws -> [URL] {
                if url.lastPathComponent == "incoming",
                   url.deletingLastPathComponent().lastPathComponent == "voicenotes" {
                    let isFirst: Bool = lock.withLock {
                        _scanCount += 1
                        return _scanCount == 1
                    }
                    if isFirst {
                        lock.withLock { _firstScanStarted = true }
                        _ = allowFirstScanExit.wait(timeout: .now() + TestConstants.settleTimeout)
                        lock.withLock { _firstScanFinished = true }
                    }
                }
                return try super.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: keys,
                    options: mask
                )
            }
        }

        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ptt-panic-quota-\(UUID().uuidString)", isDirectory: true)
        let fileManager = BlockingQuotaFileManager()
        let allowFirstScanExit = fileManager.allowFirstScanExit
        defer {
            allowFirstScanExit.signal()
            try? FileManager.default.removeItem(at: base)
        }
        let store = BLEIncomingFileStore(fileManager: fileManager, baseDirectory: base)
        _ = try store.incomingDirectory(subdirectory: "voicenotes/incoming")

        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            leaveSystemPTTChannel: {}
        )
        coordinator.liveVoiceEnabled = { true }

        // Start burst 1 so its quota scan is actively in flight on quotaQueue.
        send(try #require(VoiceBurstPacket(burstID: makeBurstID(0x81), seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        let started = await TestHelpers.waitUntil(
            { fileManager.firstScanStarted },
            timeout: TestConstants.settleTimeout
        )
        #expect(started)

        // Start burst 2 while burst 1 blocks quotaQueue, so burst 2's quota task is queued behind it.
        send(try #require(VoiceBurstPacket(burstID: makeBurstID(0x82), seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)

        var released = false
        context.onRemovePrivateMessage = {
            guard !released else { return }
            released = true
            DispatchQueue.global().async {
                Thread.sleep(forTimeInterval: 0.05)
                allowFirstScanExit.signal()
            }
        }

        coordinator.resetForPanic()

        // The in-flight scan must finish before resetForPanic() returns, and the
        // queued pre-panic quota closure from burst 2 must be fenced out.
        #expect(fileManager.firstScanFinished)
        #expect(fileManager.scanCount == 1)

        await coordinator._test_drainQuotaQueue()
        #expect(fileManager.scanCount == 1)

        // Post-panic bursts continue enforcing quota normally.
        send(try #require(VoiceBurstPacket(burstID: makeBurstID(0x83), seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        await coordinator._test_drainQuotaQueue()
        #expect(fileManager.scanCount == 2)
    }

    @Test func startupSweepRemovesStaleLiveCapturesOnly() throws {
        let (store, incoming, cleanup) = try makeTempStore()
        defer { cleanup() }

        // A partial capture orphaned by a previous session; a finalized note
        // and a promoted fallback capture that must both survive the sweep.
        let stale = incoming.appendingPathComponent("voice_live_00aa00aa00aa00aa_ddddeeeeffff0002_dm.aac")
        let finalized = incoming.appendingPathComponent("voice_00112233445566ff.m4a")
        let promoted = incoming.appendingPathComponent("voice_00bb00bb00bb00bb_ddddeeeeffff0002_dm.aac")
        try Data([0x01]).write(to: stale)
        try Data([0x02]).write(to: finalized)
        try Data([0x03]).write(to: promoted)

        let context = MockChatLiveVoiceContext()
        _ = ChatLiveVoiceCoordinator(context: context, fileStore: store)

        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: finalized.path))
        #expect(FileManager.default.fileExists(atPath: promoted.path))
    }

    @Test func asyncStartupSweepRemovesStaleLiveCapturesOffMain() async throws {
        let (store, incoming, cleanup) = try makeTempStore()
        defer { cleanup() }

        let stale = incoming.appendingPathComponent("voice_live_00cc00cc00cc00cc_ddddeeeeffff0002_dm.aac")
        let finalized = incoming.appendingPathComponent("voice_00112233445566ff.m4a")
        try Data([0x01]).write(to: stale)
        try Data([0x02]).write(to: finalized)

        let context = MockChatLiveVoiceContext()
        _ = ChatLiveVoiceCoordinator(context: context, fileStore: store, sweepsOnInit: true, asyncStartupSweep: true)

        let swept = await TestHelpers.waitUntil(
            { !FileManager.default.fileExists(atPath: stale.path) },
            timeout: TestConstants.settleTimeout
        )
        #expect(swept)
        #expect(FileManager.default.fileExists(atPath: finalized.path))
    }

    @Test func asyncStartupSweepDoesNotDeleteActiveCaptureStartedImmediatelyAfterInit() async throws {
        let (store, incoming, cleanup) = try makeTempStore()
        defer { cleanup() }

        let stale = incoming.appendingPathComponent("voice_live_0000000000000000_peer_dm.aac")
        try Data([0x01]).write(to: stale)

        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: true,
            asyncStartupSweep: true
        )
        coordinator.liveVoiceEnabled = { true }

        // Immediately start a live burst before the detached startup sweep runs.
        let burstID = makeBurstID(0x88)
        let frame = Data(repeating: 0x0E, count: 60)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([frame]))), to: coordinator, from: peer)

        let liveCapture = incoming.appendingPathComponent(
            "voice_live_\(burstID.hexEncodedString())_\(peer.id)_dm.aac"
        )
        let fallbackURL = incoming.appendingPathComponent(fallbackName(burstID: burstID, peerID: peer))
        #expect(FileManager.default.fileExists(atPath: liveCapture.path))

        let swept = await TestHelpers.waitUntil(
            { !FileManager.default.fileExists(atPath: stale.path) },
            timeout: TestConstants.settleTimeout
        )
        #expect(swept)
        // Under heavy parallel CI load the 3s idle timer may already have
        // promoted the active capture to its fallback name while waiting on the
        // `.utility` sweep; either way, the sweep must never have deleted it.
        #expect(
            FileManager.default.fileExists(atPath: liveCapture.path)
                || FileManager.default.fileExists(atPath: fallbackURL.path)
        )

        // Finalizing the burst (no-op if idle timer already finalized) must
        // leave the full audio intact at the promoted fallback path.
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)
        #expect(try Data(contentsOf: fallbackURL) == ADTSFramer.frame(frame))
    }

    @Test func finalizedFallbackSurvivesNextStartupSweep() throws {
        let (store, incoming, cleanup) = try makeTempStore()
        defer { cleanup() }

        // A burst finishes without its finalized note (live-only burst or
        // sender out of range): the capture is the row's only audio.
        let context = MockChatLiveVoiceContext()
        // Use a generous idle timeout: writing the 105 MiB test file below can
        // exceed the 5s production default under parallel simulator I/O load.
        let coordinator = ChatLiveVoiceCoordinator(context: context, fileStore: store, idleTimeoutSeconds: 60)
        coordinator.liveVoiceEnabled = { true }
        let burstID = makeBurstID(0x79)
        let frame = Data(repeating: 0x0B, count: 60)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([frame]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)

        // The republished row points at the promoted (non-live) name, and
        // that file holds the burst's audio.
        let republished = try #require(context.upsertedMessages.last)
        #expect(republished.message.content == "[voice] \(fallbackName(burstID: burstID, peerID: peer))")
        let fallbackURL = incoming.appendingPathComponent(fallbackName(burstID: burstID, peerID: peer))
        #expect(try Data(contentsOf: fallbackURL) == ADTSFramer.frame(frame))

        // A later coordinator startup (same store) sweeps in-flight partials
        // only: the row's fallback audio must survive and stay playable.
        _ = ChatLiveVoiceCoordinator(context: MockChatLiveVoiceContext(), fileStore: store)
        #expect(try Data(contentsOf: fallbackURL) == ADTSFramer.frame(frame))
    }

    @Test func promotedFallbackIsQuotaEvictable() throws {
        let (store, incoming, cleanup) = try makeTempStore()
        defer { cleanup() }

        let context = MockChatLiveVoiceContext()
        // Use a generous idle timeout: writing the 105 MiB test file below can
        // exceed the 5s production default under parallel simulator I/O load.
        let coordinator = ChatLiveVoiceCoordinator(context: context, fileStore: store, idleTimeoutSeconds: 60)
        coordinator.liveVoiceEnabled = { true }
        let burstID = makeBurstID(0x7A)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 0x0C, count: 60)]))), to: coordinator, from: peer)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: peer)
        let fallbackURL = incoming.appendingPathComponent(fallbackName(burstID: burstID, peerID: peer))
        #expect(FileManager.default.fileExists(atPath: fallbackURL.path))

        // Once promoted, the capture is ordinary finalized media: as the
        // LRU-oldest file it is evicted, not skipped, when quota pressure
        // arrives.
        try setModificationDate(Date(timeIntervalSinceNow: -7200), at: fallbackURL)
        let bigURL = incoming.appendingPathComponent("voice_big.m4a")
        try Data(count: 105 * 1024 * 1024).write(to: bigURL)
        store.enforceQuota(reservingBytes: 0)

        #expect(!FileManager.default.fileExists(atPath: fallbackURL.path))
    }

    @Test func idleTimeoutFinalizesUnendedBurstAndPromotesFallback() async throws {
        let (store, incoming, cleanup) = try makeTempStore()
        defer { cleanup() }

        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 0.05
        )
        coordinator.liveVoiceEnabled = { true }

        let burstID = makeBurstID(0x91)
        let frame = Data(repeating: 0x05, count: 40)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([frame]))), to: coordinator, from: peer)
        let bubble = try #require(context.handledPrivateMessages.first)
        #expect(coordinator.isLiveVoiceMessage(bubble))

        let finalized = await TestHelpers.waitUntil(
            { !coordinator.isLiveVoiceMessage(bubble) },
            timeout: TestConstants.settleTimeout
        )
        #expect(finalized)

        let fallbackURL = incoming.appendingPathComponent(fallbackName(burstID: burstID, peerID: peer))
        #expect(try Data(contentsOf: fallbackURL) == ADTSFramer.frame(frame))
    }

    @Test func rescheduleIdleTimeoutExtendsMonotonicDeadlineAndFinalizesAllFrames() async throws {
        let (store, incoming, cleanup) = try makeTempStore()
        defer { cleanup() }

        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 0.05
        )
        coordinator.liveVoiceEnabled = { true }

        let burstID = makeBurstID(0x94)
        let frame1 = Data(repeating: 0x05, count: 40)
        let frame2 = Data(repeating: 0x06, count: 44)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([frame1]))), to: coordinator, from: peer)
        let bubble = try #require(context.handledPrivateMessages.first)
        let firstDeadline = try #require(coordinator._test_idleDeadline(forBurstID: burstID, peerID: peer))

        // Ensure at least one monotonic tick elapses without yielding off MainActor
        // so the test cannot flake even if the runner stalls before packet 2.
        let mark = ContinuousClock.now
        while ContinuousClock.now == mark {
            continue
        }

        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .frames([frame2]))), to: coordinator, from: peer)
        let extendedDeadline = try #require(coordinator._test_idleDeadline(forBurstID: burstID, peerID: peer))
        #expect(extendedDeadline > firstDeadline)
        #expect(coordinator.isLiveVoiceMessage(bubble))

        let finalized = await TestHelpers.waitUntil(
            { !coordinator.isLiveVoiceMessage(bubble) },
            timeout: TestConstants.settleTimeout
        )
        #expect(finalized)
        #expect(ContinuousClock.now >= extendedDeadline)
        #expect(coordinator._test_idleDeadline(forBurstID: burstID, peerID: peer) == nil)

        let fallbackURL = incoming.appendingPathComponent(fallbackName(burstID: burstID, peerID: peer))
        #expect(try Data(contentsOf: fallbackURL) == ADTSFramer.frame(frame1) + ADTSFramer.frame(frame2))
    }

    @Test func canceledAssemblyIdleTaskDoesNotFinalizeReplacementWithSameBurstID() async throws {
        let (store, incoming, cleanup) = try makeTempStore()
        defer { cleanup() }

        let context = MockChatLiveVoiceContext()
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 0.05
        )
        coordinator.liveVoiceEnabled = { true }

        let burstID = makeBurstID(0x92)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: peer)
        let firstBubble = try #require(context.handledPrivateMessages.first)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .canceled)), to: coordinator, from: peer)
        #expect(context.removedMessageIDs == [firstBubble.id])

        // Re-open with the same (peer, scope, burstID) and verify the replacement
        // stays independent and finalizes its own frame cleanly at its deadline.
        let frame = Data(repeating: 0x07, count: 48)
        send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([frame]))), to: coordinator, from: peer)
        let replacementBubble = try #require(context.handledPrivateMessages.last)
        #expect(replacementBubble.id != firstBubble.id)
        #expect(coordinator.isLiveVoiceMessage(replacementBubble))

        let finalized = await TestHelpers.waitUntil(
            { !coordinator.isLiveVoiceMessage(replacementBubble) },
            timeout: TestConstants.settleTimeout
        )
        #expect(finalized)

        let fallbackURL = incoming.appendingPathComponent(fallbackName(burstID: burstID, peerID: peer))
        #expect(try Data(contentsOf: fallbackURL) == ADTSFramer.frame(frame))
    }

    @Test func idleTaskDoesNotRetainCoordinatorAcrossSleep() async throws {
        let (store, _, cleanup) = try makeTempStore()
        defer { cleanup() }

        var context: MockChatLiveVoiceContext? = MockChatLiveVoiceContext()
        var coordinator: ChatLiveVoiceCoordinator? = ChatLiveVoiceCoordinator(
            context: try #require(context),
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 0.05
        )
        coordinator?.liveVoiceEnabled = { true }
        let weakCoordinator = { [weak coordinator] in coordinator }

        let burstID = makeBurstID(0x93)
        send(
            try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 0x09, count: 40)]))),
            to: try #require(coordinator),
            from: peer
        )
        // Let idleTask enter Task.sleep, then drop coordinator and its unowned context.
        await Task.yield()
        coordinator = nil
        context = nil
        #expect(weakCoordinator() == nil)

        try? await Task.sleep(nanoseconds: 80_000_000)
    }

    @Test func pinnedPublicMeshIgnoresDirectAndGroupBurstsAndClearsWhenMeshTalkerStops() throws {
        let (store, _, cleanup) = try makeTempStore()
        defer { cleanup() }

        let context = MockChatLiveVoiceContext()
        let alice = PeerID(str: "aaaabbbbcccc0001")
        let bob = PeerID(str: "bbbbccccdddd0002")
        let carol = PeerID(str: "ccccddddeeee0003")
        let groupID = Data(repeating: 0x41, count: BitchatGroup.groupIDLength)
        let groupPeerID = PeerID(groupID: groupID)
        context.nicknamesByPeerID = [alice: "alice", carol: "carol"]
        context.authorizedGroups[groupID] = (groupPeerID: groupPeerID, members: [carol])
        // Viewing Alice's DM in the app while #mesh is pinned on Lock Screen.
        context.selectedPrivateChatPeer = alice

        var reportedSpeakers: [String?] = []
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 60,
            pinnedSystemPTTTarget: { .publicMesh },
            reportSystemPTTRemoteSpeaker: { reportedSpeakers.append($0) }
        )
        coordinator.liveVoiceEnabled = { true }
        coordinator.makeBurstPlayer = { nil }

        let dmBurstID = makeBurstID(0xA2)
        send(try #require(VoiceBurstPacket(burstID: dmBurstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: alice)
        let groupBurstID = makeBurstID(0xA3)
        send(try #require(VoiceBurstPacket(burstID: groupBurstID, seq: 0, kind: .start(codec: .aacLC16kMono), groupID: groupID)), to: coordinator, from: carol)

        // In-app direct indicator sees Alice, while pinned #mesh banner must stay clear.
        #expect(context.directTalkerUpdates.last == LiveVoiceTalker(peerID: alice, nickname: "alice"))
        #expect(reportedSpeakers.allSatisfy { $0 == nil })

        // While Alice's DM and Carol's group bursts are still active, Bob talks on #mesh.
        let meshBurstID = makeBurstID(0xA4)
        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurstID, seq: 0, kind: .start(codec: .aacLC16kMono))).encode(),
            timestamp: Date()
        )
        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurstID, seq: 1, kind: .frames([Data(repeating: 0x11, count: 40)]))).encode(),
            timestamp: Date()
        )
        #expect(reportedSpeakers.last == "bob")

        // When Bob stops talking on #mesh, the pinned #mesh banner clears instead of leaking Alice.
        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))).encode(),
            timestamp: Date()
        )
        #expect(reportedSpeakers.last == .some(nil))

        // Cleanup remaining bursts.
        send(try #require(VoiceBurstPacket(burstID: dmBurstID, seq: 1, kind: .canceled)), to: coordinator, from: alice)
        send(try #require(VoiceBurstPacket(burstID: groupBurstID, seq: 1, kind: .canceled, groupID: groupID)), to: coordinator, from: carol)
    }

    @Test func pinnedDirectChatIgnoresPublicMeshOtherDMsAndGroupBursts() throws {
        let (store, _, cleanup) = try makeTempStore()
        defer { cleanup() }

        let context = MockChatLiveVoiceContext()
        let alice = PeerID(str: "aaaabbbbcccc0001")
        let bob = PeerID(str: "bbbbccccdddd0002")
        let charlie = PeerID(str: "ccccddddeeee0003")
        let groupID = Data(repeating: 0x42, count: BitchatGroup.groupIDLength)
        let groupPeerID = PeerID(groupID: groupID)
        context.nicknamesByPeerID = [alice: "alice", charlie: "charlie"]
        context.authorizedGroups[groupID] = (groupPeerID: groupPeerID, members: [alice])
        // Viewing #mesh or another DM in the app while @Alice is pinned on Lock Screen.
        context.selectedPrivateChatPeer = nil
        context.isViewingPublicMeshTimeline = true

        var reportedSpeakers: [String?] = []
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 60,
            pinnedSystemPTTTarget: { .privateChat(alice) },
            reportSystemPTTRemoteSpeaker: { reportedSpeakers.append($0) }
        )
        coordinator.liveVoiceEnabled = { true }
        coordinator.makeBurstPlayer = { nil }

        // Bob talks on #mesh, Charlie talks in @Charlie DM, Alice talks inside #medics group.
        let meshBurstID = makeBurstID(0xB1)
        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurstID, seq: 0, kind: .start(codec: .aacLC16kMono))).encode(),
            timestamp: Date()
        )
        let charlieBurstID = makeBurstID(0xB3)
        send(try #require(VoiceBurstPacket(burstID: charlieBurstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: charlie)
        let aliceGroupBurstID = makeBurstID(0xB4)
        send(try #require(VoiceBurstPacket(burstID: aliceGroupBurstID, seq: 0, kind: .start(codec: .aacLC16kMono), groupID: groupID)), to: coordinator, from: alice)

        #expect(reportedSpeakers.allSatisfy { $0 == nil })

        // Now Alice starts a 1:1 DM burst: pinned @Alice banner surfaces "alice".
        let aliceDMBurstID = makeBurstID(0xB5)
        send(try #require(VoiceBurstPacket(burstID: aliceDMBurstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: alice)
        send(try #require(VoiceBurstPacket(burstID: aliceDMBurstID, seq: 1, kind: .frames([Data(repeating: 0x22, count: 40)]))), to: coordinator, from: alice)
        #expect(reportedSpeakers.last == "alice")

        // When Alice stops her 1:1 DM burst, the banner clears even while Bob/Charlie/group remain active.
        send(try #require(VoiceBurstPacket(burstID: aliceDMBurstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: alice)
        #expect(reportedSpeakers.last == .some(nil))

        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurstID, seq: 1, kind: .canceled)).encode(),
            timestamp: Date()
        )
        send(try #require(VoiceBurstPacket(burstID: charlieBurstID, seq: 1, kind: .canceled)), to: coordinator, from: charlie)
        send(try #require(VoiceBurstPacket(burstID: aliceGroupBurstID, seq: 1, kind: .canceled, groupID: groupID)), to: coordinator, from: alice)
    }

    @Test func pinnedDirectChatMatchesBetweenShortAndStable64HexPeerIDs() throws {
        let (store, _, cleanup) = try makeTempStore()
        defer { cleanup() }

        let aliceKey = Data(repeating: 0x5A, count: 32)
        let aliceStable = PeerID(hexData: aliceKey)
        let aliceShort = PeerID(publicKey: aliceKey)
        let bobKey = Data(repeating: 0x6B, count: 32)
        let bobStable = PeerID(hexData: bobKey)

        #expect(aliceStable.isNoiseKeyHex)
        #expect(aliceShort.isShort)
        #expect(aliceStable.toShort() == aliceShort)

        let context = MockChatLiveVoiceContext()
        context.nicknamesByPeerID = [
            aliceShort: "alice",
            aliceStable: "alice-stable",
            bobStable: "bob"
        ]

        var pinnedTarget: VoiceNoteTarget? = .privateChat(aliceStable)
        var reportedSpeakers: [String?] = []
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 60,
            pinnedSystemPTTTarget: { pinnedTarget },
            reportSystemPTTRemoteSpeaker: { reportedSpeakers.append($0) }
        )
        coordinator.liveVoiceEnabled = { true }

        // Pinned 64-hex stable ID matches inbound 16-hex short ID burst.
        let burstA = makeBurstID(0xC4)
        send(try #require(VoiceBurstPacket(burstID: burstA, seq: 1, kind: .frames([Data(repeating: 0x31, count: 40)]))), to: coordinator, from: aliceShort)
        #expect(reportedSpeakers.last == "alice")
        send(try #require(VoiceBurstPacket(burstID: burstA, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: aliceShort)
        #expect(reportedSpeakers.last == .some(nil))

        // Unrelated 64-hex stable peer ID must not match Alice's 16-hex short pin.
        pinnedTarget = .privateChat(aliceShort)
        let bobBurst = makeBurstID(0xC5)
        send(try #require(VoiceBurstPacket(burstID: bobBurst, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: bobStable)
        #expect(reportedSpeakers.last == .some(nil))
        send(try #require(VoiceBurstPacket(burstID: bobBurst, seq: 1, kind: .canceled)), to: coordinator, from: bobStable)

        // Pinned 16-hex short ID matches inbound 64-hex stable ID burst.
        let burstB = makeBurstID(0xC6)
        send(try #require(VoiceBurstPacket(burstID: burstB, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: aliceStable)
        #expect(reportedSpeakers.last == "alice-stable")
        send(try #require(VoiceBurstPacket(burstID: burstB, seq: 1, kind: .canceled)), to: coordinator, from: aliceStable)
        #expect(reportedSpeakers.last == .some(nil))

        // Pinned `noise:`-prefixed 64-hex stable ID also resolves via `toShort()`.
        pinnedTarget = .privateChat(PeerID(str: "noise:\(aliceStable.id)"))
        let burstC = makeBurstID(0xC7)
        send(try #require(VoiceBurstPacket(burstID: burstC, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: aliceShort)
        #expect(reportedSpeakers.last == "alice")
        send(try #require(VoiceBurstPacket(burstID: burstC, seq: 1, kind: .canceled)), to: coordinator, from: aliceShort)
        #expect(reportedSpeakers.last == .some(nil))
    }

    @Test func pinnedGroupChatMatchesOnlyAuthorizedGroupAndClearsWhenGroupTalkerStops() throws {
        let (store, _, cleanup) = try makeTempStore()
        defer { cleanup() }

        let alice = PeerID(str: "aaaabbbbcccc0001")
        let bob = PeerID(str: "bbbbccccdddd0002")
        let carol = PeerID(str: "ccccddddeeee0003")
        let medicsGroupID = Data(repeating: 0x51, count: BitchatGroup.groupIDLength)
        let medicsPeerID = PeerID(groupID: medicsGroupID)
        let otherGroupID = Data(repeating: 0x52, count: BitchatGroup.groupIDLength)
        let otherPeerID = PeerID(groupID: otherGroupID)

        let context = MockChatLiveVoiceContext()
        context.nicknamesByPeerID = [alice: "alice", bob: "bob"]
        context.authorizedGroups[medicsGroupID] = (groupPeerID: medicsPeerID, members: [alice, bob])
        context.authorizedGroups[otherGroupID] = (groupPeerID: otherPeerID, members: [bob])

        var reportedSpeakers: [String?] = []
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 60,
            pinnedSystemPTTTarget: { .privateChat(medicsPeerID) },
            reportSystemPTTRemoteSpeaker: { reportedSpeakers.append($0) }
        )
        coordinator.liveVoiceEnabled = { true }

        // 1:1 DM from Alice, another group from Bob, and #mesh from Carol must not match #medics.
        let dmBurst = makeBurstID(0xD1)
        let otherGroupBurst = makeBurstID(0xD2)
        let meshBurst = makeBurstID(0xD3)
        send(try #require(VoiceBurstPacket(burstID: dmBurst, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: alice)
        send(try #require(VoiceBurstPacket(burstID: otherGroupBurst, seq: 0, kind: .start(codec: .aacLC16kMono), groupID: otherGroupID)), to: coordinator, from: bob)
        coordinator.handlePublicVoiceFramePayload(
            from: carol,
            nickname: "carol",
            payload: try #require(VoiceBurstPacket(burstID: meshBurst, seq: 0, kind: .start(codec: .aacLC16kMono))).encode(),
            timestamp: Date()
        )
        #expect(reportedSpeakers.allSatisfy { $0 == nil })

        // Alice speaks in #medics -> reports "alice".
        let medicsAliceBurst = makeBurstID(0xD6)
        send(try #require(VoiceBurstPacket(burstID: medicsAliceBurst, seq: 1, kind: .frames([Data(repeating: 0x44, count: 40)]), groupID: medicsGroupID)), to: coordinator, from: alice)
        #expect(reportedSpeakers.last == "alice")

        // Bob also speaks in #medics; Alice stops while Bob continues -> transitions to "bob".
        let medicsBobBurst = makeBurstID(0xD7)
        send(try #require(VoiceBurstPacket(burstID: medicsBobBurst, seq: 1, kind: .frames([Data(repeating: 0x45, count: 40)]), groupID: medicsGroupID)), to: coordinator, from: bob)
        send(try #require(VoiceBurstPacket(burstID: medicsAliceBurst, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64), groupID: medicsGroupID)), to: coordinator, from: alice)
        #expect(reportedSpeakers.last == "bob")

        // Bob stops -> clears to nil even though unrelated DM/group/mesh bursts remain active.
        send(try #require(VoiceBurstPacket(burstID: medicsBobBurst, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64), groupID: medicsGroupID)), to: coordinator, from: bob)
        #expect(reportedSpeakers.last == .some(nil))

        send(try #require(VoiceBurstPacket(burstID: dmBurst, seq: 1, kind: .canceled)), to: coordinator, from: alice)
        send(try #require(VoiceBurstPacket(burstID: otherGroupBurst, seq: 1, kind: .canceled, groupID: otherGroupID)), to: coordinator, from: bob)
        coordinator.handlePublicVoiceFramePayload(
            from: carol,
            nickname: "carol",
            payload: try #require(VoiceBurstPacket(burstID: meshBurst, seq: 1, kind: .canceled)).encode(),
            timestamp: Date()
        )
    }

    @Test func unpinnedOrGeoTargetNeverSurfacesAnySpeaker() throws {
        let (store, _, cleanup) = try makeTempStore()
        defer { cleanup() }

        let alice = PeerID(str: "aaaabbbbcccc0001")
        let bob = PeerID(str: "bbbbccccdddd0002")
        let context = MockChatLiveVoiceContext()
        context.nicknamesByPeerID = [alice: "alice"]

        var pinnedTarget: VoiceNoteTarget?
        var reportedSpeakers: [String?] = []
        let targetChanges = PassthroughSubject<Void, Never>()
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 60,
            pinnedSystemPTTTarget: { pinnedTarget },
            reportSystemPTTRemoteSpeaker: { reportedSpeakers.append($0) },
            systemPTTTargetChanges: targetChanges.eraseToAnyPublisher()
        )
        coordinator.liveVoiceEnabled = { true }

        let dmBurst = makeBurstID(0xE1)
        let meshBurst = makeBurstID(0xE2)
        send(try #require(VoiceBurstPacket(burstID: dmBurst, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: alice)
        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurst, seq: 0, kind: .start(codec: .aacLC16kMono))).encode(),
            timestamp: Date()
        )

        let nonDirectTargets: [PeerID] = [
            PeerID(nostr_: String(repeating: "a", count: 64)),
            PeerID(nostr: String(repeating: "b", count: 64)),
            PeerID(bridge: String(repeating: "c", count: 64)),
            PeerID(str: "mesh:peer"),
            PeerID(str: "")
        ]
        for nonDirectPeerID in nonDirectTargets {
            pinnedTarget = .privateChat(nonDirectPeerID)
            targetChanges.send()
        }

        #expect(reportedSpeakers.allSatisfy { $0 == nil })

        send(try #require(VoiceBurstPacket(burstID: dmBurst, seq: 1, kind: .canceled)), to: coordinator, from: alice)
        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurst, seq: 1, kind: .canceled)).encode(),
            timestamp: Date()
        )
    }

    @Test func switchingPinnedChannelWhileTalkerIsActiveSyncsRemoteSpeaker() throws {
        let (store, _, cleanup) = try makeTempStore()
        defer { cleanup() }

        let alice = PeerID(str: "aaaabbbbcccc0001")
        let bob = PeerID(str: "bbbbccccdddd0002")
        let carol = PeerID(str: "ccccddddeeee0003")
        let dave = PeerID(str: "ddddeeeeffff0004")
        let groupID = Data(repeating: 0x61, count: BitchatGroup.groupIDLength)
        let groupPeerID = PeerID(groupID: groupID)

        let context = MockChatLiveVoiceContext()
        context.nicknamesByPeerID = [alice: "alice", carol: "carol"]
        context.authorizedGroups[groupID] = (groupPeerID: groupPeerID, members: [carol])

        var pinnedTarget: VoiceNoteTarget?
        var reportedSpeakers: [String?] = []
        let targetChanges = PassthroughSubject<Void, Never>()
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 60,
            pinnedSystemPTTTarget: { pinnedTarget },
            reportSystemPTTRemoteSpeaker: { reportedSpeakers.append($0) },
            systemPTTTargetChanges: targetChanges.eraseToAnyPublisher()
        )
        coordinator.liveVoiceEnabled = { true }

        // Start bursts across DM, #mesh, and group while unpinned.
        let dmBurst = makeBurstID(0xF1)
        let meshBurst = makeBurstID(0xF2)
        let groupBurst = makeBurstID(0xF3)
        send(try #require(VoiceBurstPacket(burstID: dmBurst, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: alice)
        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurst, seq: 0, kind: .start(codec: .aacLC16kMono))).encode(),
            timestamp: Date()
        )
        send(try #require(VoiceBurstPacket(burstID: groupBurst, seq: 0, kind: .start(codec: .aacLC16kMono), groupID: groupID)), to: coordinator, from: carol)
        #expect(reportedSpeakers.allSatisfy { $0 == nil })

        // Pin #mesh mid-burst -> surfaces "bob".
        pinnedTarget = .publicMesh
        targetChanges.send()
        #expect(reportedSpeakers.last == "bob")

        // Switch pin to @Alice mid-burst -> surfaces "alice".
        pinnedTarget = .privateChat(alice)
        targetChanges.send()
        #expect(reportedSpeakers.last == "alice")

        // Switch pin to #medics group mid-burst -> surfaces "carol".
        pinnedTarget = .privateChat(groupPeerID)
        targetChanges.send()
        #expect(reportedSpeakers.last == "carol")

        // Switch pin to quiet peer @Dave -> clears to nil.
        pinnedTarget = .privateChat(dave)
        targetChanges.send()
        #expect(reportedSpeakers.last == .some(nil))

        // Switch back to @Alice while Alice is still talking -> surfaces "alice" again.
        pinnedTarget = .privateChat(alice)
        targetChanges.send()
        #expect(reportedSpeakers.last == "alice")

        // Unpin -> clears to nil.
        pinnedTarget = nil
        targetChanges.send()
        #expect(reportedSpeakers.last == .some(nil))

        send(try #require(VoiceBurstPacket(burstID: dmBurst, seq: 1, kind: .canceled)), to: coordinator, from: alice)
        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurst, seq: 1, kind: .canceled)).encode(),
            timestamp: Date()
        )
        send(try #require(VoiceBurstPacket(burstID: groupBurst, seq: 1, kind: .canceled, groupID: groupID)), to: coordinator, from: carol)
    }

    @Test func resetForPanicClearsPinnedRemoteSpeaker() throws {
        let (store, _, cleanup) = try makeTempStore()
        defer { cleanup() }

        let alice = PeerID(str: "aaaabbbbcccc0001")
        let bob = PeerID(str: "bbbbccccdddd0002")
        let context = MockChatLiveVoiceContext()
        context.nicknamesByPeerID = [alice: "alice"]

        var reportedSpeakers: [String?] = []
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 60,
            pinnedSystemPTTTarget: { .privateChat(alice) },
            reportSystemPTTRemoteSpeaker: { reportedSpeakers.append($0) },
            leaveSystemPTTChannel: {}
        )
        coordinator.liveVoiceEnabled = { true }

        let dmBurst = makeBurstID(0xF6)
        let meshBurst = makeBurstID(0xF7)
        send(try #require(VoiceBurstPacket(burstID: dmBurst, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: alice)
        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurst, seq: 0, kind: .start(codec: .aacLC16kMono))).encode(),
            timestamp: Date()
        )
        #expect(reportedSpeakers.last == "alice")

        coordinator.resetForPanic()
        #expect(reportedSpeakers.last == .some(nil))
        #expect(context.talkerUpdates.last == .some(nil))
        #expect(context.directTalkerUpdates.last == .some(nil))
    }

    #if os(iOS)
    @Test func systemPTTChannelManagerIntegrationTracksPinnedChannelAcrossJoinsAndLeaves() async throws {
        @MainActor
        final class SpeakerRecorder {
            var reported: [String?] = []
        }

        let (store, _, cleanup) = try makeTempStore()
        defer { cleanup() }

        let alice = PeerID(str: "aaaabbbbcccc0001")
        let bob = PeerID(str: "bbbbccccdddd0002")
        let context = MockChatLiveVoiceContext()
        context.nicknamesByPeerID = [alice: "alice"]

        let pttManager = SystemPTTChannelManager(isRuntimeAvailable: { true })
        let recorder = SpeakerRecorder()
        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 60,
            pinnedSystemPTTTarget: { pttManager.activeChannel?.target },
            reportSystemPTTRemoteSpeaker: { recorder.reported.append($0) },
            systemPTTTargetChanges: ChatLiveVoiceCoordinator.systemPTTTargetChanges(for: pttManager)
        )
        coordinator.liveVoiceEnabled = { true }

        let dmBurst = makeBurstID(0xF4)
        let meshBurst = makeBurstID(0xF5)
        send(try #require(VoiceBurstPacket(burstID: dmBurst, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: alice)
        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurst, seq: 0, kind: .start(codec: .aacLC16kMono))).encode(),
            timestamp: Date()
        )
        #expect(recorder.reported.allSatisfy { $0 == nil })

        // Join #mesh -> syncs to "bob".
        pttManager.joinChannel(SystemPTTChannelInfo(channelKey: "mesh.public", displayName: "Nearby (#mesh)", target: .publicMesh))
        let syncedMesh = await TestHelpers.waitUntil(
            { recorder.reported.last == "bob" },
            timeout: TestConstants.settleTimeout
        )
        #expect(syncedMesh)

        // Leave and join @Alice -> syncs to "alice".
        pttManager.leaveCurrentChannel()
        let clearedAfterLeave = await TestHelpers.waitUntil(
            { recorder.reported.last == .some(nil) },
            timeout: TestConstants.settleTimeout
        )
        #expect(clearedAfterLeave)

        pttManager.joinChannel(SystemPTTChannelInfo(channelKey: "fp-alice", displayName: "@alice", target: .privateChat(alice)))
        let syncedAlice = await TestHelpers.waitUntil(
            { recorder.reported.last == "alice" },
            timeout: TestConstants.settleTimeout
        )
        #expect(syncedAlice)

        // Ending Alice's burst clears even while Bob is still talking on #mesh.
        send(try #require(VoiceBurstPacket(burstID: dmBurst, seq: 1, kind: .canceled)), to: coordinator, from: alice)
        #expect(recorder.reported.last == .some(nil))

        pttManager.leaveCurrentChannel()
        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurst, seq: 1, kind: .canceled)).encode(),
            timestamp: Date()
        )
    }
    #endif

    @Test @MainActor func remoteAudioUpgradeEnforcesTrustStealthAndDiskCachePolicy() async throws {
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            func get() -> Int { lock.withLock { value } }
        }

        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("live-voice-upgrade-gate-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let (store, incoming, cleanup) = try makeTempStore()
                defer { cleanup() }

                @MainActor
                func hasLiveCapture(_ burstByte: UInt8) throws -> Bool {
                    let hex = makeBurstID(burstByte).hexEncodedString()
                    return try FileManager.default.contentsOfDirectory(atPath: incoming.path)
                        .contains { $0.contains(hex) }
                }

                let alice = PeerID(str: "aaaabbbbcccc0001")
                let suite = "live-voice-upgrade-gate-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                defer {
                    defaults.removePersistentDomain(forName: suite)
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                }

                let plaintext = try TestAudioFixtures.makeM4A(frequencyScale: 0.12)
                let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)

                let fetchCount = CounterBox()
                let blossom = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            fetchCount.increment()
                            return (sealed.ciphertext, 200)
                        },
                        now: { Date() }
                    )
                )

                @MainActor
                func runAttempt(
                    burstByte: UInt8,
                    trusted: Bool,
                    diskCacheAllowed: Bool,
                    stealth: Bool
                ) async throws -> (
                    absorbed: Bool,
                    context: MockChatLiveVoiceContext,
                    coordinator: ChatLiveVoiceCoordinator,
                    marker: String,
                    descriptor: EncryptedRemoteMediaDescriptor
                ) {
                    let context = MockChatLiveVoiceContext()
                    context.nicknamesByPeerID = [alice: "alice"]
                    if trusted { context.trustedRemoteMediaPeers.insert(alice) }
                    if diskCacheAllowed { context.diskCacheAllowedPeers.insert(alice) }

                    let coordinator = ChatLiveVoiceCoordinator(
                        context: context,
                        fileStore: store,
                        blossomMediaService: blossom,
                        sweepsOnInit: false,
                        idleTimeoutSeconds: 60
                    )
                    coordinator.liveVoiceEnabled = { true }
                    coordinator.isStealthMode = { stealth }

                    let burstID = makeBurstID(burstByte)
                    let fileName = "voice_\(burstID.hexEncodedString()).m4a"
                    send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: alice)
                    send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 0x33, count: 40)]))), to: coordinator, from: alice)
                    send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: alice)

                    let descriptor = EncryptedRemoteMediaDescriptor(
                        v: 1,
                        u: "https://nostr.download/\(sealed.cipherSha256Hex).bin",
                        k: Base64URLCoding.encode(sealed.keyData),
                        h: sealed.cipherSha256Hex,
                        p: sealed.plainSha256Hex,
                        m: "audio/mp4",
                        n: fileName,
                        s: plaintext.count
                    )
                    let marker = try EncryptedRemoteMedia.encodeMarker(descriptor)
                    let remoteMsg = BitchatMessage(
                        id: "remote-\(burstByte)",
                        sender: "alice",
                        content: marker,
                        timestamp: Date(),
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: alice
                    )
                    let absorbed = coordinator.absorbFinalizedVoiceNote(remoteMsg)
                    await Task.yield()
                    return (absorbed, context, coordinator, marker, descriptor)
                }

                // 1. Untrusted peer: absorbs live bubble without triggering any network fetch.
                // The row keeps the marker, so the user can tap to load the full note.
                let untrusted = try await runAttempt(burstByte: 0xE1, trusted: false, diskCacheAllowed: true, stealth: false)
                #expect(untrusted.absorbed)
                #expect(fetchCount.get() == 0)
                #expect(untrusted.context.upsertedMessages.last?.message.content == untrusted.marker)
                #expect(try !hasLiveCapture(0xE1))
                withExtendedLifetime(untrusted.coordinator) {}

                // 2. Trusted peer in Stealth Mode: never starts network fetch.
                let stealth = try await runAttempt(burstByte: 0xE2, trusted: true, diskCacheAllowed: true, stealth: true)
                #expect(stealth.absorbed)
                #expect(fetchCount.get() == 0)
                #expect(stealth.context.upsertedMessages.last?.message.content == stealth.marker)
                #expect(try !hasLiveCapture(0xE2))
                withExtendedLifetime(stealth.coordinator) {}

                // 3. Trusted peer in `.ephemeral` (`duration == 0`) chat: never starts network fetch or writes disk.
                let ephemeral = try await runAttempt(burstByte: 0xE3, trusted: true, diskCacheAllowed: false, stealth: false)
                #expect(ephemeral.absorbed)
                #expect(fetchCount.get() == 0)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: ephemeral.descriptor) == nil)
                #expect(ephemeral.context.upsertedMessages.last?.message.content == ephemeral.marker)
                #expect(try !hasLiveCapture(0xE3))
                withExtendedLifetime(ephemeral.coordinator) {}

                // 4. Trusted Everyday peer with disk cache allowed: downloads and upgrades the row.
                // Keep `allowed.coordinator` alive until upgrade completes so `deinit` does not cancel
                // `pendingRemoteUpgradeTasks` mid-flight under parallel CI load.
                let allowed = try await runAttempt(burstByte: 0xE4, trusted: true, diskCacheAllowed: true, stealth: false)
                #expect(allowed.absorbed)
                let upgraded = await TestHelpers.waitUntil(
                    { allowed.context.upsertedMessages.contains { $0.message.content == allowed.marker } },
                    timeout: TestConstants.settleTimeout
                )
                #expect(upgraded)
                #expect(fetchCount.get() == 1)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: allowed.descriptor) != nil)
                withExtendedLifetime(allowed.coordinator) {}
            }
        }
    }

    @Test @MainActor func remoteAudioUpgradeLeavesNoFileWhenTrustIsLostMidDownload() async throws {
        final class DownloadGate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<(Data, Int), any Error>?
            func pause(_ cont: CheckedContinuation<(Data, Int), any Error>) { lock.withLock { continuation = cont } }
            var isStarted: Bool { lock.withLock { continuation != nil } }
            func resume(returning value: (Data, Int)) {
                let cont = lock.withLock { () -> CheckedContinuation<(Data, Int), any Error>? in
                    defer { continuation = nil }
                    return continuation
                }
                cont?.resume(returning: value)
            }
        }

        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("live-voice-upgrade-trust-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let (store, _, cleanup) = try makeTempStore()
                defer { cleanup() }

                let alice = PeerID(str: "aaaabbbbcccc0001")
                let suite = "live-voice-upgrade-trust-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                defer {
                    defaults.removePersistentDomain(forName: suite)
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                }

                let plaintext = try TestAudioFixtures.makeM4A(frequencyScale: 0.16)
                let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
                let gate = DownloadGate()
                let blossom = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            try await withCheckedThrowingContinuation { gate.pause($0) }
                        },
                        now: { Date() }
                    )
                )

                let context = MockChatLiveVoiceContext()
                context.nicknamesByPeerID = [alice: "alice"]
                context.trustedRemoteMediaPeers.insert(alice)
                context.diskCacheAllowedPeers.insert(alice)
                let coordinator = ChatLiveVoiceCoordinator(
                    context: context,
                    fileStore: store,
                    blossomMediaService: blossom,
                    sweepsOnInit: false,
                    idleTimeoutSeconds: 60
                )
                coordinator.liveVoiceEnabled = { true }
                coordinator.isStealthMode = { false }

                let burstID = makeBurstID(0xE9)
                send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: alice)
                send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 0x35, count: 40)]))), to: coordinator, from: alice)
                send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: alice)

                let descriptor = EncryptedRemoteMediaDescriptor(
                    v: 1,
                    u: "https://nostr.download/\(sealed.cipherSha256Hex).bin",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "audio/mp4",
                    n: "voice_\(burstID.hexEncodedString()).m4a",
                    s: plaintext.count
                )
                let marker = try EncryptedRemoteMedia.encodeMarker(descriptor)
                #expect(coordinator.absorbFinalizedVoiceNote(BitchatMessage(
                    id: "remote-trust",
                    sender: "alice",
                    content: marker,
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: alice
                )))
                #expect(await TestHelpers.waitUntil({ gate.isStarted }, timeout: TestConstants.settleTimeout))

                context.trustedRemoteMediaPeers.remove(alice)
                // A copy that is already there shows when the download has ended:
                // the coordinator removes it.
                _ = try #require(BlossomMediaService.precacheDecryptedFile(
                    plaintext: plaintext,
                    descriptor: descriptor,
                    defaults: defaults,
                    allowDiskCache: true
                ))
                gate.resume(returning: (sealed.ciphertext, 200))
                #expect(await TestHelpers.waitUntil(
                    { BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil },
                    timeout: TestConstants.settleTimeout
                ))
                #expect(!context.upsertedMessages.contains { $0.message.content == marker })
                withExtendedLifetime(coordinator) {}
            }
        }
    }

    @Test @MainActor func remoteAudioUpgradeDoesNotTrapWhenContextDeallocatesMidDownload() async throws {
        final class DownloadGate: @unchecked Sendable {
            private let lock = NSLock()
            private var started = false
            private var continuation: CheckedContinuation<(Data, Int), any Error>?

            func pause(_ cont: CheckedContinuation<(Data, Int), any Error>) {
                lock.withLock {
                    started = true
                    continuation = cont
                }
            }
            var isStarted: Bool { lock.withLock { started } }
            func resume(returning value: (Data, Int)) {
                let cont: CheckedContinuation<(Data, Int), any Error>? = lock.withLock {
                    defer { continuation = nil }
                    return continuation
                }
                cont?.resume(returning: value)
            }
        }

        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("live-voice-upgrade-dealloc-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let (store, _, cleanup) = try makeTempStore()
                defer { cleanup() }

                let alice = PeerID(str: "aaaabbbbcccc0001")
                let suite = "live-voice-upgrade-dealloc-\(UUID().uuidString)"
                let defaults = try #require(UserDefaults(suiteName: suite))
                PrivacyModeSettings.setMode(.everyday, in: defaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
                defer {
                    defaults.removePersistentDomain(forName: suite)
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                }

                let plaintext = try TestAudioFixtures.makeM4A(frequencyScale: 0.20)
                let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)

                let gate = DownloadGate()
                let blossom = BlossomMediaService(
                    defaults: defaults,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            try await withCheckedThrowingContinuation { cont in
                                gate.pause(cont)
                            }
                        },
                        now: { Date() }
                    )
                )

                let burstID = makeBurstID(0xE8)
                let descriptor = EncryptedRemoteMediaDescriptor(
                    v: 1,
                    u: "https://nostr.download/\(sealed.cipherSha256Hex).bin",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "audio/mp4",
                    n: "voice_\(burstID.hexEncodedString()).m4a",
                    s: plaintext.count
                )
                let marker = try EncryptedRemoteMedia.encodeMarker(descriptor)

                weak var weakContext: MockChatLiveVoiceContext?
                let coordinator: ChatLiveVoiceCoordinator
                do {
                    let context = MockChatLiveVoiceContext()
                    weakContext = context
                    context.nicknamesByPeerID = [alice: "alice"]
                    context.trustedRemoteMediaPeers.insert(alice)
                    context.diskCacheAllowedPeers.insert(alice)

                    coordinator = ChatLiveVoiceCoordinator(
                        context: context,
                        fileStore: store,
                        blossomMediaService: blossom,
                        sweepsOnInit: false,
                        idleTimeoutSeconds: 60
                    )
                    coordinator.liveVoiceEnabled = { true }
                    coordinator.isStealthMode = { false }

                    send(try #require(VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono))), to: coordinator, from: alice)
                    send(try #require(VoiceBurstPacket(burstID: burstID, seq: 1, kind: .frames([Data(repeating: 0x34, count: 40)]))), to: coordinator, from: alice)
                    send(try #require(VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64))), to: coordinator, from: alice)

                    let remoteMsg = BitchatMessage(
                        id: "remote-dealloc",
                        sender: "alice",
                        content: marker,
                        timestamp: Date(),
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: alice
                    )
                    #expect(coordinator.absorbFinalizedVoiceNote(remoteMsg))
                    #expect(await TestHelpers.waitUntil(
                        { gate.isStarted },
                        timeout: TestConstants.settleTimeout
                    ))
                }

                // Context has deallocated while coordinator is still alive; seed a sentinel
                // cache entry while the download is paused at `gate` so `waitUntil` genuinely
                // observes the post-download `guard let context` invalidation instead of
                // returning early before the task resumes.
                #expect(weakContext == nil)
                let sentinel = try #require(
                    BlossomMediaService.precacheDecryptedFile(
                        plaintext: plaintext,
                        descriptor: descriptor,
                        defaults: defaults,
                        allowDiskCache: true
                    )
                )
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == sentinel)
                gate.resume(returning: (sealed.ciphertext, 200))
                let invalidated = await TestHelpers.waitUntil(
                    { BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil },
                    timeout: TestConstants.settleTimeout
                )
                #expect(invalidated)
                withExtendedLifetime(coordinator) {}
            }
        }
    }
}
