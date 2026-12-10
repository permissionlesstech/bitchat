//
// WalkieTalkieSystemPTTSpeakerTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

#if os(iOS)
import BitFoundation
import Combine
import Foundation
import Testing
@testable import bitchat

extension WalkieTalkieTests {
    @MainActor
    private final class SystemPTTSpeakerIntegrationContext: ChatLiveVoiceContext {
        let nickname = "me"
        let myPeerID = PeerID(str: "0102030405060708")
        var selectedPrivateChatPeer: PeerID?
        let isAppActive = true
        let sendReadReceiptsEnabled = true
        let isViewingPublicMeshTimeline = false
        let pttManager: SystemPTTChannelManager
        var nicknamesByPeerID: [PeerID: String] = [:]
        private(set) var reportedSpeakers: [String?] = []

        init(pttManager: SystemPTTChannelManager) {
            self.pttManager = pttManager
        }

        var pinnedSystemPTTTarget: VoiceNoteTarget? {
            pttManager.activeChannel?.target
        }

        var systemPTTTargetChanges: AnyPublisher<Void, Never>? {
            ChatLiveVoiceCoordinator.systemPTTTargetChanges(for: pttManager)
        }

        func autoListenPolicyKey(for peerID: PeerID) -> String { peerID.id }
        func autoListenPolicyFallbackKeys(for peerID: PeerID) -> [String] { [] }
        func reportSystemPTTRemoteSpeaker(_ nickname: String?) {
            reportedSpeakers.append(nickname)
        }

        func clearReportedSpeakers() {
            reportedSpeakers.removeAll()
        }

        func leaveSystemPTTChannel() {
            pttManager.leaveCurrentChannel()
        }

        func isPeerBlocked(_ peerID: PeerID) -> Bool { false }
        func resolveNickname(for peerID: PeerID) -> String { nicknamesByPeerID[peerID] ?? "alice" }
        func handlePrivateMessage(_ message: BitchatMessage) {}
        func appendPublicMeshMessage(_ message: BitchatMessage) {}
        func upsertPrivateMessage(_ message: BitchatMessage, in peerID: PeerID) {}
        func upsertPublicMeshMessage(_ message: BitchatMessage) {}
        func removePrivateMessage(withID messageID: String) -> BitchatMessage? { nil }
        func hasSentReadReceipt(_ messageID: String) -> Bool { false }
        func markReadReceiptSent(_ messageID: String) -> Bool { true }
        func hasWithheldReadReceipt(_ messageID: String) -> Bool { false }
        func markReadReceiptWithheld(_ messageID: String) -> Bool { true }
        func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool { true }
        func removeMessage(withID messageID: String, cleanupFile: Bool) {}
        func setActivePublicVoiceTalker(_ nickname: String?) {}
    }

    @Test("ChatLiveVoiceCoordinator coalesces SystemPTTChannelManager joins and leaves to single speaker updates")
    @MainActor
    func test_liveVoiceCoordinatorCoalescesSystemPTTChannelTransitions() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ptt-walkie-speaker-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = BLEIncomingFileStore(baseDirectory: base)
        _ = try store.incomingDirectory(subdirectory: "voicenotes/incoming")

        let alice = PeerID(str: "aaaabbbbcccc0001")
        let bob = PeerID(str: "bbbbccccdddd0002")
        let pttManager = SystemPTTChannelManager(isRuntimeAvailable: { true })
        let context = SystemPTTSpeakerIntegrationContext(pttManager: pttManager)
        context.nicknamesByPeerID = [alice: "alice"]

        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false,
            idleTimeoutSeconds: 60
        )
        coordinator.liveVoiceEnabled = { true }
        coordinator.makeBurstPlayer = { nil }

        let dmBurst = Data(repeating: 0xF4, count: VoiceBurstPacket.burstIDSize)
        let meshBurst = Data(repeating: 0xF5, count: VoiceBurstPacket.burstIDSize)
        coordinator.handleVoiceFramePayload(
            from: alice,
            payload: try #require(VoiceBurstPacket(burstID: dmBurst, seq: 0, kind: .start(codec: .aacLC16kMono))).encode(),
            timestamp: Date()
        )
        coordinator.handlePublicVoiceFramePayload(
            from: bob,
            nickname: "bob",
            payload: try #require(VoiceBurstPacket(burstID: meshBurst, seq: 0, kind: .start(codec: .aacLC16kMono))).encode(),
            timestamp: Date()
        )
        #expect(context.reportedSpeakers == [nil, nil])

        // Join #mesh -> coalesces `$activeChannel` + `$status` into a single `"bob"` emission.
        context.clearReportedSpeakers()
        pttManager.joinChannel(
            SystemPTTChannelInfo(channelKey: "mesh.public", displayName: "Nearby (#mesh)", target: .publicMesh)
        )
        let syncedMesh = await TestHelpers.waitUntil(
            { !context.reportedSpeakers.isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(syncedMesh)
        #expect(context.reportedSpeakers == ["bob"])

        // Leave #mesh -> single `nil` emission.
        context.clearReportedSpeakers()
        pttManager.leaveCurrentChannel()
        let clearedAfterLeave = await TestHelpers.waitUntil(
            { !context.reportedSpeakers.isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(clearedAfterLeave)
        #expect(context.reportedSpeakers == [nil])

        // Join @Alice -> single `"alice"` emission.
        context.clearReportedSpeakers()
        pttManager.joinChannel(
            SystemPTTChannelInfo(channelKey: "fp-alice", displayName: "@alice", target: .privateChat(alice))
        )
        let syncedAlice = await TestHelpers.waitUntil(
            { !context.reportedSpeakers.isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(syncedAlice)
        #expect(context.reportedSpeakers == ["alice"])

        // Ending Alice's burst clears to `nil` even while Bob is still talking on #mesh.
        context.clearReportedSpeakers()
        coordinator.handleVoiceFramePayload(
            from: alice,
            payload: try #require(VoiceBurstPacket(burstID: dmBurst, seq: 1, kind: .canceled)).encode(),
            timestamp: Date()
        )
        #expect(context.reportedSpeakers == [nil])

        // Panic wipe leaves the injected `pttManager` channel via `context.leaveSystemPTTChannel()`.
        coordinator.resetForPanic()
        #expect(!pttManager.isActive)
        #expect(pttManager.activeChannel == nil)
    }
}
#endif
