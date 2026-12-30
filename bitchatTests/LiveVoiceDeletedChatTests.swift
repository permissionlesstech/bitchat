//
// LiveVoiceDeletedChatTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import AVFoundation
import BitFoundation
import CryptoKit
import Foundation
import Testing
@testable import bitchat

private final class LVDownloadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var starts = 0
    private var cancelled = false
    private var continuation: CheckedContinuation<(Data, Int), any Error>?

    var isStarted: Bool { lock.withLock { starts > 0 } }
    var wasCancelled: Bool { lock.withLock { cancelled } }

    func pause(_ cont: CheckedContinuation<(Data, Int), any Error>) {
        let drop = lock.withLock {
            starts += 1
            if cancelled { return true }
            continuation = cont
            return false
        }
        if drop { cont.resume(throwing: CancellationError()) }
    }

    func cancel() {
        let pending = lock.withLock {
            cancelled = true
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(throwing: CancellationError())
    }
}

@Suite("Live Voice Deleted Chat & Left Group Teardown Tests")
@MainActor
struct LiveVoiceDeletedChatTests {
    struct Harness {
        let vm: ChatViewModel
        let transport: MockTransport
        let fileStore: BLEIncomingFileStore
        let defaults: UserDefaults
        let cleanup: () -> Void
    }

    static func makeHarness() throws -> Harness {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("lv-\(UUID().uuidString)", isDirectory: true)
        let suite = "lv-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let keychain = MockKeychain()
        let transport = MockTransport()
        let history = EncryptedHistoryStore(
            keychain: keychain,
            fileURL: tempRoot.appendingPathComponent("h.enc"),
            persistenceEnabledProvider: { true }
        )
        let vm = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: MockIdentityManager(keychain),
            transport: transport,
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            encryptedHistoryStore: history
        )
        let fileStore = BLEIncomingFileStore(baseDirectory: tempRoot.appendingPathComponent("media", isDirectory: true))
        _ = try fileStore.incomingDirectory(subdirectory: "voicenotes/incoming")
        return Harness(vm: vm, transport: transport, fileStore: fileStore, defaults: defaults) {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private func makeCoordinator(
        vm: ChatViewModel,
        fileStore: BLEIncomingFileStore,
        blossom: BlossomMediaService? = nil,
        pinnedTarget: (@MainActor () -> VoiceNoteTarget?)? = nil,
        onLeavePTT: (@MainActor () -> Void)? = nil
    ) -> ChatLiveVoiceCoordinator {
        let coordinator = ChatLiveVoiceCoordinator(
            context: vm,
            fileStore: fileStore,
            blossomMediaService: blossom,
            sweepsOnInit: false,
            idleTimeoutSeconds: 60,
            pinnedSystemPTTTarget: pinnedTarget,
            reportSystemPTTRemoteSpeaker: { _ in },
            leaveSystemPTTChannel: onLeavePTT
        )
        coordinator.liveVoiceEnabled = { true }
        coordinator.isStealthMode = { false }
        coordinator.makeBurstPlayer = { nil }
        return coordinator
    }

    private func burst(_ fill: UInt8) -> Data {
        Data(repeating: fill, count: VoiceBurstPacket.burstIDSize)
    }

    private func makePlayer(session: GatedAudioSession) throws -> PTTBurstPlayer {
        let candidate = PTTBurstPlayer(
            coordinator: AudioSessionCoordinator(session: session),
            exclusivity: VoiceNotePlaybackCoordinator(),
            makeEngine: { MockPlaybackEngine() }
        )
        return try #require(candidate)
    }

    private func encodeFrames() throws -> [Data] {
        let encoder = try #require(PTTFrameEncoder())
        let format = try #require(PTTAudioFormat.pcmFormat)
        let count = AVAudioFrameCount(0.5 * PTTAudioFormat.sampleRate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
        buffer.frameLength = count
        let channel = try #require(buffer.floatChannelData?[0])
        for index in 0..<Int(count) {
            channel[index] = sinf(2 * .pi * 440 * Float(index) / Float(PTTAudioFormat.sampleRate)) * 0.4
        }
        return encoder.encode(buffer)
    }

    private func startBurst(
        _ id: Data,
        from peer: PeerID,
        groupID: Data? = nil,
        in coordinator: ChatLiveVoiceCoordinator,
        frames: [Data]? = nil,
        at timestamp: Date = Date()
    ) throws {
        let start = try #require(VoiceBurstPacket(burstID: id, seq: 0, kind: .start(codec: .aacLC16kMono), groupID: groupID))
        coordinator.handleVoiceFramePayload(from: peer, payload: start.encode(), timestamp: timestamp)
        let data = try #require(VoiceBurstPacket(burstID: id, seq: 1, kind: .frames(frames ?? [Data(repeating: 0xAA, count: 24)]), groupID: groupID))
        coordinator.handleVoiceFramePayload(from: peer, payload: data.encode(), timestamp: timestamp)
    }

    private func endBurst(
        _ id: Data,
        from peer: PeerID,
        groupID: Data? = nil,
        in coordinator: ChatLiveVoiceCoordinator,
        at timestamp: Date = Date()
    ) throws {
        let end = try #require(VoiceBurstPacket(burstID: id, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64), groupID: groupID))
        coordinator.handleVoiceFramePayload(from: peer, payload: end.encode(), timestamp: timestamp)
    }

    private func parkDrain(
        _ id: Data,
        from peer: PeerID,
        scope: VoiceBurstScope,
        in coordinator: ChatLiveVoiceCoordinator,
        frames: [Data],
        session: GatedAudioSession
    ) throws -> PTTBurstPlayer {
        let player = try makePlayer(session: session)
        try startBurst(id, from: peer, in: coordinator, frames: frames)
        try #require(coordinator.assemblies[.init(peerID: peer, scope: scope, burstID: id)]).player = player
        player.enqueue(frames)
        try endBurst(id, from: peer, in: coordinator)
        return player
    }

    private func note(_ id: String, sender: String, content: String, from peer: PeerID, at timestamp: Date = Date()) -> BitchatMessage {
        BitchatMessage(id: id, sender: sender, content: content, timestamp: timestamp, isRelay: false, isPrivate: true, senderPeerID: peer)
    }

    private func signedGroupState(_ group: BitchatGroup, key: Data, signer: Curve25519.Signing.PrivateKey) throws -> Data {
        try #require(GroupStatePayload.makeSigned(group: group, key: key) { try? signer.signature(for: $0) }?.encode())
    }

    private func makeGroup(_ harness: Harness, name: String, memberKey: Data) throws -> (BitchatGroup, PeerID) {
        let meMember = GroupMember(fingerprint: harness.vm.myNoiseFingerprint(), signingKey: harness.vm.mySigningPublicKey(), nickname: harness.vm.nickname)
        let memberFP = memberKey.sha256Fingerprint()
        let memberPeer = PeerID(publicKey: memberKey)
        harness.transport.peerFingerprints[memberPeer] = memberFP
        let base = try #require(harness.vm.groupStore.createGroup(named: name, creator: meMember))
        let group = BitchatGroup(
            groupID: base.groupID,
            name: name,
            epoch: base.epoch + 1,
            members: [meMember, GroupMember(fingerprint: memberFP, signingKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation, nickname: "bob")],
            creatorFingerprint: meMember.fingerprint
        )
        _ = harness.vm.groupStore.upsert(group, key: Data(repeating: 0x44, count: BitchatGroup.keyLength))
        return (group, memberPeer)
    }

    @Test("DM delete stops live voice and blocks unseen pre-deletion bursts")
    func dmDeleteStopsStateAndBlocksUnseenLateBursts() async throws {
        let harness = try Self.makeHarness()
        defer { harness.cleanup() }
        let aliceKey = Data(repeating: 0x1A, count: 32)
        let aliceShort = PeerID(publicKey: aliceKey)
        let aliceHex = PeerID(hexData: aliceKey)
        var leaveCalls = 0
        let coordinator = makeCoordinator(vm: harness.vm, fileStore: harness.fileStore, pinnedTarget: { .privateChat(aliceShort) }, onLeavePTT: { leaveCalls += 1 })
        harness.vm.liveVoiceCoordinator = coordinator

        let frames = try encodeFrames()
        let activeSession = GatedAudioSession()
        let drainSession = GatedAudioSession()
        defer {
            activeSession.open()
            drainSession.open()
        }
        let drainPlayer = try parkDrain(burst(0x12), from: aliceShort, scope: .directMessage, in: coordinator, frames: frames, session: drainSession)
        let activePlayer = try makePlayer(session: activeSession)
        let activeID = burst(0x11)
        try startBurst(activeID, from: aliceShort, in: coordinator, frames: frames)
        let activeAssembly = try #require(coordinator.assemblies[.init(peerID: aliceShort, scope: .directMessage, burstID: activeID)])
        activeAssembly.player = activePlayer
        let liveURL = activeAssembly.fileURL
        let preDelete = Date().addingTimeInterval(-5)

        harness.vm.deleteInboxConversation(peerID: aliceHex, pinKey: aliceHex.id, isGroup: false)
        #expect(coordinator.assemblies.isEmpty)
        #expect(coordinator.drainingPlayers.isEmpty)
        #expect(coordinator.finishedBursts.isEmpty)
        #expect(activePlayer.stopped)
        #expect(drainPlayer.stopped)
        #expect(!FileManager.default.fileExists(atPath: liveURL.path))
        #expect(harness.vm.activeDirectVoiceTalker == nil)
        #expect(leaveCalls == 1)
        try endBurst(activeID, from: aliceShort, in: coordinator)

        let unseenID = burst(0x13)
        try startBurst(unseenID, from: aliceShort, in: coordinator, frames: frames, at: preDelete)
        #expect(coordinator.assemblies.isEmpty)
        #expect(harness.vm.conversations.conversationsByID[.directPeer(aliceShort)] == nil)
        try startBurst(unseenID, from: aliceShort, in: coordinator, frames: frames, at: Date().addingTimeInterval(30))
        try endBurst(unseenID, from: aliceShort, in: coordinator, at: Date().addingTimeInterval(30))
        #expect(coordinator.assemblies.isEmpty)
        harness.vm.handlePrivateMessage(note("late-unseen", sender: "alice", content: "\(MimeType.Category.audio.messagePrefix)voice_\(unseenID.hexEncodedString()).m4a", from: aliceShort, at: Date().addingTimeInterval(30)))
        #expect(harness.vm.conversations.conversationsByID[.directPeer(aliceShort)] == nil)

        let frameOnlyID = burst(0x15)
        let frameOnly = try #require(VoiceBurstPacket(burstID: frameOnlyID, seq: 1, kind: .frames(frames)))
        coordinator.handleVoiceFramePayload(from: aliceShort, payload: frameOnly.encode(), timestamp: Date().addingTimeInterval(30))
        #expect(coordinator.assemblies.isEmpty)
        #expect(harness.vm.conversations.conversationsByID[.directPeer(aliceShort)] == nil)

        coordinator.handlePublicVoiceFramePayload(from: aliceShort, nickname: "alice", payload: frameOnly.encode(), timestamp: Date())
        #expect(coordinator.assemblies[.init(peerID: aliceShort, scope: .publicMesh, burstID: frameOnlyID)] != nil)

        try startBurst(frameOnlyID, from: aliceShort, in: coordinator, frames: frames, at: Date().addingTimeInterval(30))
        #expect(coordinator.assemblies[.init(peerID: aliceShort, scope: .directMessage, burstID: frameOnlyID)] != nil)
    }

    @Test("Group leave, creator removal, and rejoin suppress live voice and stale bursts")
    func groupLeaveRemovalAndRejoinSuppressStaleBursts() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let isolatedCache = FileManager.default.temporaryDirectory
                .appendingPathComponent("lv-cache-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: isolatedCache) }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(isolatedCache) {
                let harness = try Self.makeHarness()
                defer {
                    BlossomMediaService.clearEncryptedRemoteMediaCache()
                    harness.cleanup()
                }
                PrivacyModeSettings.setMode(.everyday, in: harness.defaults)
                PrivacyModeSettings.setPersistPrivateHistory(true, in: harness.defaults)
                harness.vm.completeInitialPrivateHistoryRestoreSynchronouslyIfNeeded()

                let gate = LVDownloadGate()
                defer { gate.cancel() }
                let plaintext = try TestAudioFixtures.makeM4A(frequencyScale: 0.21)
                let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
                let descriptor = EncryptedRemoteMediaDescriptor(
                    v: EncryptedRemoteMediaDescriptor.currentVersion,
                    u: "https://nostr.download/\(sealed.cipherSha256Hex).bin",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "audio/mp4",
                    n: "voice_\(burst(0x24).hexEncodedString()).m4a",
                    s: plaintext.count
                )
                let marker = try EncryptedRemoteMedia.encodeMarker(descriptor)
                let blossom = BlossomMediaService(
                    defaults: harness.defaults,
                    dependencies: .init(awaitTorReady: { true }, isNetworkActivationAllowed: { true }, performRequest: { _, _ in
                        try await withTaskCancellationHandler {
                            try await withCheckedThrowingContinuation { gate.pause($0) }
                        } onCancel: {
                            gate.cancel()
                        }
                    }, now: { Date() })
                )

                @MainActor final class TargetBox { var value: VoiceNoteTarget? }
                let pinned = TargetBox()
                var leaves = 0
                let coordinator = makeCoordinator(vm: harness.vm, fileStore: harness.fileStore, blossom: blossom, pinnedTarget: { pinned.value }, onLeavePTT: { leaves += 1 })
                harness.vm.liveVoiceCoordinator = coordinator
                let frames = try encodeFrames()

                let (leftGroup, bobPeer) = try makeGroup(harness, name: "LeaveCrew", memberKey: Data(repeating: 0xB2, count: 32))
                pinned.value = .privateChat(leftGroup.peerID)
                try startBurst(burst(0x24), from: bobPeer, groupID: leftGroup.groupID, in: coordinator)
                try endBurst(burst(0x24), from: bobPeer, groupID: leftGroup.groupID, in: coordinator)
                #expect(coordinator.absorbFinalizedVoiceNote(note("lv-up", sender: "bob", content: marker, from: bobPeer), groupPeerID: leftGroup.peerID))
                #expect(await TestHelpers.waitUntil({ gate.isStarted }, timeout: TestConstants.settleTimeout))
                _ = try #require(BlossomMediaService.precacheDecryptedFile(
                    plaintext: plaintext,
                    descriptor: descriptor,
                    defaults: harness.defaults,
                    allowDiskCache: true
                ))
                _ = try #require(BlossomMediaService.cachedDecryptedFileURL(for: descriptor))
                try startBurst(burst(0x21), from: bobPeer, groupID: leftGroup.groupID, in: coordinator, frames: frames)
                _ = harness.vm.groupCoordinator.leaveGroup(peerID: leftGroup.peerID)
                #expect(coordinator.assemblies.isEmpty)
                #expect(coordinator.finishedBursts.isEmpty)
                #expect(leaves == 1)
                #expect(await TestHelpers.waitUntil({ gate.wasCancelled }, timeout: TestConstants.settleTimeout))
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)

                let creatorNoise = Data(repeating: 0xC1, count: 32)
                FavoritesPersistenceService.shared.establishMutualFavorite(peerNoisePublicKey: creatorNoise, peerNostrPublicKey: nil, peerNickname: "creator")
                defer { FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: creatorNoise) }
                let creatorKey = Curve25519.Signing.PrivateKey()
                let creatorFP = creatorNoise.sha256Fingerprint()
                let creatorPeer = PeerID(str: String(creatorFP.prefix(16)))
                harness.transport.peerFingerprints[creatorPeer] = creatorFP
                let meMember = GroupMember(fingerprint: harness.vm.myNoiseFingerprint(), signingKey: harness.vm.mySigningPublicKey(), nickname: harness.vm.nickname)
                let creator = GroupMember(fingerprint: creatorFP, signingKey: creatorKey.publicKey.rawRepresentation, nickname: "creator")
                let groupID = Data((0..<16).map { UInt8($0 + 10) })
                harness.vm.groupCoordinator.handleGroupInvitePayload(from: creatorPeer, payload: try signedGroupState(.init(groupID: groupID, name: "Kick", epoch: 1, members: [creator, meMember], creatorFingerprint: creatorFP), key: Data(repeating: 0x55, count: BitchatGroup.keyLength), signer: creatorKey))
                let joined = try #require(harness.vm.groupStore.group(withID: groupID))
                pinned.value = .privateChat(joined.peerID)
                let staleID = burst(0x26)
                try startBurst(staleID, from: creatorPeer, groupID: groupID, in: coordinator)
                try endBurst(staleID, from: creatorPeer, groupID: groupID, in: coordinator)
                let preRemovalAt = Date().addingTimeInterval(-1)
                harness.vm.groupCoordinator.handleGroupKeyUpdatePayload(from: creatorPeer, payload: try signedGroupState(.init(groupID: groupID, name: "Kick", epoch: 2, members: [creator], creatorFingerprint: creatorFP), key: Data(count: BitchatGroup.keyLength), signer: creatorKey))
                #expect(coordinator.finishedBursts.isEmpty)
                #expect(leaves == 2)

                harness.vm.groupCoordinator.handleGroupInvitePayload(from: creatorPeer, payload: try signedGroupState(.init(groupID: groupID, name: "Kick", epoch: 3, members: [creator, meMember], creatorFingerprint: creatorFP), key: Data(repeating: 0x63, count: BitchatGroup.keyLength), signer: creatorKey))
                let before = harness.vm.privateMessages(for: joined.peerID).count
                #expect(coordinator.absorbFinalizedVoiceNote(note("stale", sender: "creator", content: "\(MimeType.Category.audio.messagePrefix)voice_\(staleID.hexEncodedString()).m4a", from: creatorPeer), groupPeerID: joined.peerID))
                #expect(harness.vm.privateMessages(for: joined.peerID).count == before)
                let unseenID = burst(0x28)
                try startBurst(unseenID, from: creatorPeer, groupID: groupID, in: coordinator, at: preRemovalAt)
                #expect(coordinator.assemblies.isEmpty)
                #expect(harness.vm.privateMessages(for: joined.peerID).count == before)
                try startBurst(unseenID, from: creatorPeer, groupID: groupID, in: coordinator, at: Date().addingTimeInterval(30))
                #expect(coordinator.assemblies.isEmpty)
                #expect(harness.vm.privateMessages(for: joined.peerID).count == before)
                let frameOnlyID = burst(0x27)
                let frameOnly = try #require(VoiceBurstPacket(burstID: frameOnlyID, seq: 1, kind: .frames(frames), groupID: groupID))
                coordinator.handleVoiceFramePayload(from: creatorPeer, payload: frameOnly.encode(), timestamp: Date().addingTimeInterval(30))
                #expect(coordinator.assemblies.isEmpty)
                #expect(harness.vm.privateMessages(for: joined.peerID).count == before)
                try startBurst(frameOnlyID, from: creatorPeer, groupID: groupID, in: coordinator, at: Date().addingTimeInterval(30))
                #expect(coordinator.assemblies.count == 1)
            }
        }
    }

    @Test("Noise aliases match while Nostr location/account DMs, malformed IDs, #mesh, and groups stay isolated")
    func aliasMatchingAndNostrLocationIsolation() throws {
        let harness = try Self.makeHarness()
        defer { harness.cleanup() }
        let aliceKey = Data(repeating: 0x7A, count: 32)
        let aliceShort = PeerID(publicKey: aliceKey)
        let aliceHex = PeerID(hexData: aliceKey)
        let aliceNoise = PeerID(str: "noise:\(aliceKey.hexEncodedString())")
        let bobKey = Data(repeating: 0x8C, count: 32)
        let bob = PeerID(publicKey: bobKey)
        var leaves = 0
        let coordinator = makeCoordinator(vm: harness.vm, fileStore: harness.fileStore, pinnedTarget: { .privateChat(aliceNoise) }, onLeavePTT: { leaves += 1 })
        harness.vm.liveVoiceCoordinator = coordinator
        let alicePubkey = String(repeating: "b2", count: 32)
        let aliceAccount = PeerID(nostr_: alicePubkey)
        let aliceLoc = PeerID(nostr_: alicePubkey, geohash: "u4pru")
        harness.vm.registerNostrKeyMapping(alicePubkey, for: aliceHex)
        harness.vm.registerGeoDMGeohash("u4pru", for: aliceLoc)
        let frames = try encodeFrames()
        let session = GatedAudioSession()
        defer { session.open() }
        let drain = try parkDrain(burst(0x52), from: aliceShort, scope: .directMessage, in: coordinator, frames: frames, session: session)
        let meshStart = try #require(VoiceBurstPacket(burstID: burst(0x71), seq: 0, kind: .start(codec: .aacLC16kMono)))
        coordinator.handlePublicVoiceFramePayload(from: bob, nickname: "bob", payload: meshStart.encode(), timestamp: Date())
        let (bobGroup, _) = try makeGroup(harness, name: "BobGroup", memberKey: bobKey)
        try startBurst(burst(0x75), from: bob, groupID: bobGroup.groupID, in: coordinator, frames: frames)

        harness.vm.deleteInboxConversation(peerID: aliceHex, pinKey: aliceHex.id, isGroup: false)
        #expect(drain.stopped)
        #expect(leaves == 1)
        #expect(coordinator.assemblies.count == 2)
        #expect(harness.vm.activePublicVoiceTalker == "bob")
        #expect(harness.vm.activeDirectVoiceTalker?.peerID == bobGroup.peerID)
        let canceledAudio = "\(MimeType.Category.audio.messagePrefix)voice_\(burst(0x52).hexEncodedString()).m4a"
        #expect(coordinator.absorbFinalizedVoiceNote(note("acct-late", sender: "alice", content: canceledAudio, from: aliceAccount)))
        #expect(!coordinator.absorbFinalizedVoiceNote(note("loc-same-burst", sender: "alice", content: canceledAudio, from: aliceLoc)))

        let pubkey = String(repeating: "a1", count: 32)
        let locA = PeerID(nostr_: pubkey, geohash: "u4pru")
        let locB = PeerID(nostr_: pubkey, geohash: "9q8yy")
        let account = PeerID(nostr_: pubkey)
        let malformed = PeerID(str: "0x" + String(repeating: "a", count: 62))
        #expect(!ChatLiveVoiceCoordinator.matches(target: .privateChat(locB), in: [locA]))
        #expect(!ChatLiveVoiceCoordinator.matches(target: .privateChat(account), in: [locA]))
        #expect(!ChatLiveVoiceCoordinator.peerMatchesRemoved(malformed, in: [PeerID(str: "0123456789abcdef")]))
        #expect(!ChatLiveVoiceCoordinator.matches(scope: .publicMesh, peerID: bob, in: [bob]))
    }

}

#if os(iOS)
extension ChatLiveVoiceCoordinatorTests {
    @Test("Deleting a DM leaves its pinned shared System PTT channel")
    @MainActor
    func sharedPinnedPTTTeardown() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let ptt = SystemPTTChannelManager.shared
            try #require(ptt.isRuntimeSupported)
            defer { ptt.leaveCurrentChannel(abortActiveCapture: true) }
            let harness = try LiveVoiceDeletedChatTests.makeHarness()
            defer { harness.cleanup() }
            let peer = PeerID(str: "bbbbccccdddd0004")
            let info = SystemPTTChannelInfo(channelKey: peer.id, displayName: "@bob", target: .privateChat(peer))
            let coordinator = ChatLiveVoiceCoordinator(context: harness.vm, fileStore: harness.fileStore, sweepsOnInit: false, idleTimeoutSeconds: 60)
            coordinator.liveVoiceEnabled = { true }
            coordinator.makeBurstPlayer = { nil }
            harness.vm.liveVoiceCoordinator = coordinator
            ptt.joinChannel(info)
            harness.vm.deleteInboxConversation(peerID: peer, pinKey: peer.id, isGroup: false)
            #expect(ptt.activeChannel == nil)
        }
    }
}
#endif
