//
// WalkieTalkieTests.swift
// bitchatTests
//
// Focused unit coverage for walkie-talkie ergonomics: tap-to-hint, hands-free
// lock-to-talk, live audio metering reset, DM live-talker reporting, and
// one-tap speaker mute.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
#if os(iOS)
import SwiftUI
#endif
import Testing
@testable import bitchat

@MainActor
private final class StubVoiceCaptureSession: VoiceCaptureSession {
    let isLive: Bool
    var onAudioLevel: (@Sendable (Float) -> Void)?
    var permissionDelayNanoseconds: UInt64 = 0
    var finishURL: URL?
    private(set) var cancelCount = 0
    private(set) var finishCount = 0

    init(isLive: Bool = true, finishURL: URL? = nil) {
        self.isLive = isLive
        self.finishURL = finishURL
    }

    func requestPermission() async -> Bool {
        if permissionDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: permissionDelayNanoseconds)
        }
        return true
    }

    func start() async throws {}

    func finish() async -> URL? {
        finishCount += 1
        return finishURL
    }

    func cancel() async {
        cancelCount += 1
    }

    func panicCancelSynchronously() {
        cancelCount += 1
    }
}

@MainActor
private final class StubWalkieLiveContext: ChatLiveVoiceContext {
    var nickname = "me"
    var myPeerID = PeerID(str: "0102030405060708")
    var selectedPrivateChatPeer: PeerID?
    var isViewingPublicMeshTimeline = false
    var isAppActive = true
    var sendReadReceiptsEnabled = true

    var authorizedGroupID: Data?
    var authorizedGroupPeerID: PeerID?
    var authorizedSenderPeerID: PeerID?
    private(set) var appendedGroupMessages: [(message: BitchatMessage, groupPeerID: PeerID)] = []
    private(set) var publicTalker: String?
    private(set) var directTalker: LiveVoiceTalker?

    @discardableResult
    func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool { true }

    func isPeerBlocked(_ peerID: PeerID) -> Bool { false }
    func resolveNickname(for peerID: PeerID) -> String { "alice" }
    func handlePrivateMessage(_ message: BitchatMessage) {}
    func appendPublicMeshMessage(_ message: BitchatMessage) {}
    func upsertPrivateMessage(_ message: BitchatMessage, in peerID: PeerID) {}
    func upsertPublicMeshMessage(_ message: BitchatMessage) {}
    @discardableResult
    func removePrivateMessage(withID messageID: String) -> BitchatMessage? { nil }
    func hasSentReadReceipt(_ messageID: String) -> Bool { false }
    @discardableResult
    func markReadReceiptSent(_ messageID: String) -> Bool { true }
    func hasWithheldReadReceipt(_ messageID: String) -> Bool { false }
    @discardableResult
    func markReadReceiptWithheld(_ messageID: String) -> Bool { true }
    func removeMessage(withID messageID: String, cleanupFile: Bool) {}

    func setActivePublicVoiceTalker(_ nickname: String?) {
        publicTalker = nickname
    }

    func setActiveDirectVoiceTalker(_ talker: LiveVoiceTalker?) {
        directTalker = talker
    }

    func resolveAuthorizedGroupPeerID(forGroupID groupID: Data, senderPeerID: PeerID) -> PeerID? {
        guard groupID == authorizedGroupID, senderPeerID == authorizedSenderPeerID else { return nil }
        return authorizedGroupPeerID
    }

    func appendGroupLiveVoiceMessage(_ message: BitchatMessage, to groupPeerID: PeerID) {
        appendedGroupMessages.append((message, groupPeerID))
    }
    func autoListenPolicyKey(for peerID: PeerID) -> String { peerID.id }
    func autoListenPolicyFallbackKeys(for peerID: PeerID) -> [String] { [] }
}

@Suite("Walkie-Talkie Ergonomics", .serialized)
@MainActor
struct WalkieTalkieTests {

    @Test("Quick tap surfaces brief hold hint instead of silent no-op")
    func test_quickTapShowsBriefHint() async {
        let vm = VoiceRecordingViewModel()
        let stub = StubVoiceCaptureSession(isLive: true)
        stub.permissionDelayNanoseconds = 200_000_000
        vm.sessionProvider = { stub }

        vm.start(shouldShow: true, target: .publicMesh)
        #expect(vm.state == .requestingPermission)

        // Release immediately before recording begins.
        vm.finish { _, _ in }

        #expect(vm.state == .idle)
        #expect(vm.briefHint != nil)
        #expect(vm.isLockedRecording == false)
        #expect(vm.audioLevel == 0)
    }

    @Test("Locking a recording latches hands-free until stopLockedRecording or panic")
    func test_lockRecordingLifecycle() async {
        let vm = VoiceRecordingViewModel()
        let stub = StubVoiceCaptureSession(isLive: true)
        vm.sessionProvider = { stub }

        vm.start(shouldShow: true, target: .publicMesh)
        // Wait for async start to enter .recording
        let started = await TestHelpers.waitUntil({
            if case .recording = vm.state { return true }
            return false
        })
        guard started, case .recording = vm.state else {
            Issue.record("Expected recording state, got \(vm.state)")
            return
        }

        vm.lockRecording()
        #expect(vm.isLockedRecording == true)

        // Live audio level callback propagates while active.
        stub.onAudioLevel?(0.75)
        let metered = await TestHelpers.waitUntil({ vm.audioLevel > 0.5 })
        #expect(metered)

        // Cancel clears lock and resets metering.
        vm.cancel()
        #expect(vm.state == .idle)
        #expect(vm.isLockedRecording == false)
        #expect(vm.audioLevel == 0)
    }

    @Test("Direct message live burst publishes activeDirectVoiceTalker and clears on cancel")
    func test_directTalkerIndicatorTracksActiveBurst() {
        let context = StubWalkieLiveContext()
        let peer = PeerID(str: "aaaabbbbcccc0001")
        context.selectedPrivateChatPeer = peer

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WalkieTalkieTests-\(UUID().uuidString)", isDirectory: true)
        let store = BLEIncomingFileStore(baseDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false
        )
        coordinator.liveVoiceEnabled = { true }
        // No real AVAudioEngine in the iOS test host: it can hang CoreAudio.
        coordinator.makeBurstPlayer = { nil }

        let burstID = Data(repeating: 0x42, count: VoiceBurstPacket.burstIDSize)
        guard let startPacket = VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono)),
              let cancelPacket = VoiceBurstPacket(burstID: burstID, seq: 1, kind: .canceled) else {
            Issue.record("Failed to build voice burst packets")
            return
        }

        coordinator.handleVoiceFramePayload(from: peer, payload: startPacket.encode(), timestamp: Date())
        #expect(context.directTalker == LiveVoiceTalker(peerID: peer, nickname: "alice"))
        #expect(context.publicTalker == nil)

        // Mute active playback does not cancel the live assembly or indicator.
        coordinator.muteActivePlayback()
        #expect(context.directTalker == LiveVoiceTalker(peerID: peer, nickname: "alice"))

        coordinator.handleVoiceFramePayload(from: peer, payload: cancelPacket.encode(), timestamp: Date())
        #expect(context.directTalker == nil)
    }

    @Test("Group-scoped VoiceBurstPacket round-trips and fits single-frame budget")
    func test_groupScopedVoiceBurstPacketRoundTrip() {
        let burstID = Data(repeating: 0xAA, count: VoiceBurstPacket.burstIDSize)
        let groupID = Data(repeating: 0xBB, count: BitchatGroup.groupIDLength)
        let frame = Data(repeating: 0x55, count: 130)

        let start = VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono), groupID: groupID)!
        let decodedStart = VoiceBurstPacket.decode(start.encode())
        #expect(decodedStart == start)
        #expect(decodedStart?.groupID == groupID)

        let end = VoiceBurstPacket(burstID: burstID, seq: 2, kind: .end(totalDataPackets: 1, durationMs: 64), groupID: groupID)!
        #expect(VoiceBurstPacket.decode(end.encode()) == end)

        let canceled = VoiceBurstPacket(burstID: burstID, seq: 3, kind: .canceled, groupID: groupID)!
        #expect(VoiceBurstPacket.decode(canceled.encode()) == canceled)

        var packetizer = VoiceBurstPacketizer(burstID: burstID, groupID: groupID)
        _ = packetizer.add(frame)
        let packets = packetizer.flush()
        #expect(packets.count == 1)
        #expect(packets[0].count <= TransportConfig.pttMaxBurstContentBytes)
        let decodedData = VoiceBurstPacket.decode(packets[0])
        #expect(decodedData?.groupID == groupID)
        #expect(decodedData?.kind == .frames([frame]))
    }

    @Test("Group live voice routes to authorized group and drops unauthorized sender")
    func test_groupLiveVoiceAuthorizationAndRouting() {
        let context = StubWalkieLiveContext()
        let sender = PeerID(str: "aaaabbbbcccc0002")
        let intruder = PeerID(str: "deadbeefcafe0003")
        let groupID = Data(repeating: 0x77, count: BitchatGroup.groupIDLength)
        let groupPeerID = PeerID(groupID: groupID)
        context.authorizedGroupID = groupID
        context.authorizedGroupPeerID = groupPeerID
        context.authorizedSenderPeerID = sender
        context.selectedPrivateChatPeer = groupPeerID

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WalkieGroupTests-\(UUID().uuidString)", isDirectory: true)
        let store = BLEIncomingFileStore(baseDirectory: tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coordinator = ChatLiveVoiceCoordinator(
            context: context,
            fileStore: store,
            sweepsOnInit: false
        )
        coordinator.liveVoiceEnabled = { true }
        // No real AVAudioEngine in the iOS test host: it can hang CoreAudio.
        coordinator.makeBurstPlayer = { nil }

        let burstID = Data(repeating: 0x33, count: VoiceBurstPacket.burstIDSize)
        let startPacket = VoiceBurstPacket(burstID: burstID, seq: 0, kind: .start(codec: .aacLC16kMono), groupID: groupID)!

        // Unauthorized peer is rejected before creating a bubble or talker banner.
        coordinator.handleVoiceFramePayload(from: intruder, payload: startPacket.encode(), timestamp: Date())
        #expect(context.appendedGroupMessages.isEmpty)
        #expect(context.directTalker == nil)

        // Authorized group member routes directly into the group timeline.
        coordinator.handleVoiceFramePayload(from: sender, payload: startPacket.encode(), timestamp: Date())
        #expect(context.appendedGroupMessages.count == 1)
        #expect(context.appendedGroupMessages.first?.groupPeerID == groupPeerID)
        #expect(context.directTalker == LiveVoiceTalker(peerID: groupPeerID, nickname: "alice"))
    }

    @Test("Per-chat auto-listen rules isolate public #mesh from trusted DMs and groups")
    func test_perChatAutoListenRules() {
        let suite = "bitchat.tests.autolisten.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // Public Nearby auto-play defaults OFF even when Live Voice is ON.
        #expect(!PTTSettings.publicAutoPlayEnabled(in: defaults))
        #expect(
            !PTTSettings.shouldAutoPlayInbound(
                isPublicMesh: true,
                chatKey: nil,
                isChatMuted: false,
                liveEnabled: true,
                publicAutoPlay: PTTSettings.publicAutoPlayEnabled(in: defaults),
                isSpeakerMuted: false,
                defaults: defaults
            )
        )

        // Trusted DM auto-plays by default unless chat is muted or overridden to .never.
        #expect(
            PTTSettings.shouldAutoPlayInbound(
                isPublicMesh: false,
                chatKey: "fp-alice",
                isChatMuted: false,
                liveEnabled: true,
                publicAutoPlay: false,
                isSpeakerMuted: false,
                defaults: defaults
            )
        )
        #expect(
            !PTTSettings.shouldAutoPlayInbound(
                isPublicMesh: false,
                chatKey: "fp-alice",
                isChatMuted: true,
                liveEnabled: true,
                publicAutoPlay: false,
                isSpeakerMuted: false,
                defaults: defaults
            )
        )

        // Per-chat .always overrides muted chat; .never blocks unmuted chat.
        PTTSettings.setChatAutoListenPolicy(.always, for: "fp-alice", in: defaults)
        #expect(
            PTTSettings.shouldAutoPlayInbound(
                isPublicMesh: false,
                chatKey: "fp-alice",
                isChatMuted: true,
                liveEnabled: true,
                publicAutoPlay: false,
                isSpeakerMuted: false,
                defaults: defaults
            )
        )

        PTTSettings.setChatAutoListenPolicy(.never, for: "fp-alice", in: defaults)
        #expect(
            !PTTSettings.shouldAutoPlayInbound(
                isPublicMesh: false,
                chatKey: "fp-alice",
                isChatMuted: false,
                liveEnabled: true,
                publicAutoPlay: false,
                isSpeakerMuted: false,
                defaults: defaults
            )
        )

        // Panic reset restores defaults.
        PTTSettings.setPublicAutoPlayEnabled(true, in: defaults)
        PTTSettings.reset(in: defaults)
        #expect(!PTTSettings.publicAutoPlayEnabled(in: defaults))
        #expect(PTTSettings.chatAutoListenPolicy(for: "fp-alice", in: defaults) == .automatic)
    }

    #if os(iOS)
    @Test("SystemPTTChannelInfo generates deterministic distinct UUIDs per channel")
    func test_systemPTTChannelDeterministicUUIDAndLifecycle() {
        let nearby1 = SystemPTTChannelInfo(channelKey: "mesh.public", displayName: "Nearby (#mesh)", target: .publicMesh)
        let nearby2 = SystemPTTChannelInfo(channelKey: "mesh.public", displayName: "Nearby (#mesh)", target: .publicMesh)
        let dm = SystemPTTChannelInfo(channelKey: "fp-alice", displayName: "@alice", target: .privateChat(PeerID(str: "aaaabbbbcccc0001")))

        #expect(nearby1.channelUUID == nearby2.channelUUID)
        #expect(nearby1.channelUUID != dm.channelUUID)

        let manager = SystemPTTChannelManager.shared
        manager.joinChannel(nearby1)
        #expect(manager.isActive)
        #expect(manager.activeChannel == nearby1)
        manager.leaveCurrentChannel()
        #expect(!manager.isActive)
        #expect(manager.activeChannel == nil)
    }

    @Test("SystemPTTChannelManager degrades cleanly when PushToTalk runtime is unavailable")
    func test_systemPTTDegradesCleanlyWhenRuntimeUnavailable() {
        let suiteName = "bitchat.tests.walkie.unavailable.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(SystemPTTChannelManager.defaultRuntimeAvailability())

        let info = SystemPTTChannelInfo(channelKey: "mesh.public", displayName: "Nearby (#mesh)", target: .publicMesh)
        let manager = SystemPTTChannelManager(isRuntimeAvailable: { false })
        #expect(!manager.isRuntimeSupported)
        #expect(!WalkieTalkieSheetView.shouldShowSystemPTTControl(for: manager))
        #expect(WalkieTalkieSheetView.shouldShowSystemPTTControl(for: .shared))

        WalkieTalkieSheetView.toggleSystemPTT(
            info: info,
            systemPTT: manager,
            defaults: defaults
        )
        #expect(!manager.isActive)
        #expect(manager.activeChannel == nil)
        #expect(manager.status == .unavailable(reason: SystemPTTChannelManager.iosOnlyUnavailableReason))
        #expect(!PTTSettings.liveVoiceEnabled(in: defaults))
    }

    @Test("Walkie-Talkie Lock-Screen PTT enables Live Voice only after join activates and preserves mid-join edits")
    func test_walkieTalkieSystemPTTEnablesLiveVoiceOnlyAfterJoinActivates() {
        let suiteName = "bitchat.tests.walkie.pin-live.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        struct FakePTTError: LocalizedError {
            var errorDescription: String? { "Invalid platform" }
        }

        let info = SystemPTTChannelInfo(channelKey: "mesh.public", displayName: "Nearby (#mesh)", target: .publicMesh)

        // 1. Synchronous/capability failure (e.g. Simulator or missing entitlement) must not enable Live Voice.
        let throwingManager = SystemPTTChannelManager(
            isRuntimeAvailable: { true },
            isStealthModeProvider: { false },
            joinSystemChannelHandler: { _, _ in throw FakePTTError() }
        )
        WalkieTalkieSheetView.toggleSystemPTT(
            info: info,
            systemPTT: throwingManager,
            defaults: defaults
        )
        #expect(throwingManager.status == .unavailable(reason: SystemPTTChannelManager.capabilityRequiredReason))
        #expect(!PTTSettings.liveVoiceEnabled(in: defaults))

        // 2. Delegate join failure, duplicate taps while `.connecting`, and mid-connect leave must not enable Live Voice.
        var joinRequests: [(UUID, String)] = []
        var leftUUIDs: [UUID] = []
        let asyncManager = SystemPTTChannelManager(
            isRuntimeAvailable: { true },
            isStealthModeProvider: { false },
            leaveSystemChannelHandler: { leftUUIDs.append($0) },
            joinSystemChannelHandler: { uuid, name in joinRequests.append((uuid, name)) }
        )

        WalkieTalkieSheetView.toggleSystemPTT(
            info: info,
            systemPTT: asyncManager,
            defaults: defaults
        )
        #expect(asyncManager.status == .connecting)
        #expect(joinRequests.count == 1)
        #expect(!PTTSettings.liveVoiceEnabled(in: defaults))

        // Duplicate tap while `.connecting` is ignored.
        WalkieTalkieSheetView.toggleSystemPTT(
            info: info,
            systemPTT: asyncManager,
            defaults: defaults
        )
        #expect(joinRequests.count == 1)

        asyncManager.handleFailedToJoin(channelUUID: info.channelUUID, error: FakePTTError())
        #expect(asyncManager.status == .unavailable(reason: "Invalid platform"))
        #expect(!PTTSettings.liveVoiceEnabled(in: defaults))

        // Cancelling mid-connect clears the pending activation even if a late didJoin arrives.
        WalkieTalkieSheetView.toggleSystemPTT(
            info: info,
            systemPTT: asyncManager,
            defaults: defaults
        )
        asyncManager.leaveCurrentChannel()
        asyncManager.handleDidJoin(channelUUID: info.channelUUID)
        #expect(!asyncManager.isActive)
        #expect(!PTTSettings.liveVoiceEnabled(in: defaults))
        asyncManager.handleDidLeave(channelUUID: info.channelUUID)

        // 3. Unrelated PTT setting edits (cue tones / public autoplay) while `.connecting` do NOT cancel opt-in.
        WalkieTalkieSheetView.toggleSystemPTT(
            info: info,
            systemPTT: asyncManager,
            defaults: defaults
        )
        PTTSettings.setToneCuesEnabled(false, in: defaults)
        PTTSettings.setPublicAutoPlayEnabled(true, in: defaults)
        asyncManager.handleDidJoin(channelUUID: info.channelUUID)
        #expect(asyncManager.isActive)
        #expect(asyncManager.status == .active(channelName: info.displayName))
        #expect(PTTSettings.liveVoiceEnabled(in: defaults))

        WalkieTalkieSheetView.toggleSystemPTT(
            info: info,
            systemPTT: asyncManager,
            defaults: defaults
        )
        #expect(!asyncManager.isActive)
        asyncManager.handleDidLeave(channelUUID: info.channelUUID)

        // 4. Starting with Live Voice already on and turning it OFF while `.connecting` preserves `false`.
        #expect(PTTSettings.liveVoiceEnabled(in: defaults))
        WalkieTalkieSheetView.toggleSystemPTT(
            info: info,
            systemPTT: asyncManager,
            defaults: defaults
        )
        #expect(asyncManager.status == .connecting)
        PTTSettings.setLiveVoiceEnabled(false, in: defaults)
        asyncManager.handleDidJoin(channelUUID: info.channelUUID)
        #expect(asyncManager.isActive)
        #expect(!PTTSettings.liveVoiceEnabled(in: defaults))

        asyncManager.leaveCurrentChannel()
        asyncManager.handleDidLeave(channelUUID: info.channelUUID)

        // 5. Starting with Live Voice off and toggling `true -> false` while `.connecting` also preserves `false`.
        #expect(!PTTSettings.liveVoiceEnabled(in: defaults))
        WalkieTalkieSheetView.toggleSystemPTT(
            info: info,
            systemPTT: asyncManager,
            defaults: defaults
        )
        PTTSettings.setLiveVoiceEnabled(true, in: defaults)
        PTTSettings.setLiveVoiceEnabled(false, in: defaults)
        asyncManager.handleDidJoin(channelUUID: info.channelUUID)
        #expect(asyncManager.isActive)
        #expect(!PTTSettings.liveVoiceEnabled(in: defaults))
    }

    @Test("SystemPTTChannelManager redacts Lock-Screen channel and speaker labels in Stealth Mode")
    func test_systemPTTStealthRedaction() {
        #expect(
            SystemPTTChannelManager.lockScreenChannelName(for: "@alice", isStealthMode: false) == "@alice · PTT"
        )
        let stealthChannel = SystemPTTChannelManager.lockScreenChannelName(for: "@alice", isStealthMode: true)
        #expect(stealthChannel == SystemPTTChannelManager.redactedChannelName)
        #expect(!stealthChannel.contains("alice"))
        #expect(!stealthChannel.lowercased().contains("bitchat"))

        #expect(
            SystemPTTChannelManager.lockScreenSpeakerName(for: "alice", isStealthMode: false) == "alice"
        )
        let stealthSpeaker = SystemPTTChannelManager.lockScreenSpeakerName(for: "alice", isStealthMode: true)
        #expect(stealthSpeaker == SystemPTTChannelManager.redactedSpeakerName)
        #expect(stealthSpeaker?.contains("alice") == false)
        #expect(SystemPTTChannelManager.lockScreenSpeakerName(for: nil, isStealthMode: true) == nil)
        #expect(SystemPTTChannelManager.lockScreenSpeakerName(for: nil, isStealthMode: false) == nil)

        // Joining in Stealth Mode caches only the redacted label for restoration.
        let dm = SystemPTTChannelInfo(
            channelKey: "fp-alice-stealth",
            displayName: "@alice",
            target: .privateChat(PeerID(str: "aaaabbbbcccc0002"))
        )
        let stealthManager = SystemPTTChannelManager(
            isRuntimeAvailable: { true },
            isStealthModeProvider: { true }
        )
        stealthManager.joinChannel(dm)
        let restored = stealthManager.restoredChannelDescriptorName(for: dm.channelUUID)
        #expect(restored == SystemPTTChannelManager.redactedChannelName)
        #expect(!restored.contains("alice"))
    }

    @Test("SystemPTTChannelManager leaves restored channels and clears cached names on leave/wipe")
    func test_systemPTTRestoredChannelLeaveAndCacheClear() {
        var leftUUIDs: [UUID] = []
        let manager = SystemPTTChannelManager(
            isRuntimeAvailable: { true },
            isStealthModeProvider: { false },
            leaveSystemChannelHandler: { leftUUIDs.append($0) }
        )

        // Normal join caches the Everyday Mode label and clears it on leave.
        let group = SystemPTTChannelInfo(
            channelKey: "group-medics",
            displayName: "North Gate Medics",
            target: .privateChat(PeerID(str: "aaaabbbbcccc0003"))
        )
        manager.joinChannel(group)
        #expect(manager.restoredChannelDescriptorName(for: group.channelUUID) == "North Gate Medics · PTT")
        manager.leaveCurrentChannel()
        #expect(leftUUIDs == [group.channelUUID])
        #expect(manager.restoredChannelDescriptorName(for: group.channelUUID) == "bitchat")
        manager.handleDidLeave(channelUUID: group.channelUUID)

        // Restored channel (iOS called didJoinChannel after relaunch while activeChannel is nil)
        // must still be left by leaveCurrentChannel() (e.g., on panic wipe).
        let restoredUUID = UUID()
        manager.handleDidJoin(channelUUID: restoredUUID)
        #expect(manager.isActive)
        #expect(manager.activeChannel == nil)

        manager.leaveCurrentChannel()
        #expect(!manager.isActive)
        #expect(leftUUIDs == [group.channelUUID, restoredUUID])

        // If iOS rejects leaveChannel, the UUID stays queued so a subsequent
        // leave/wipe retries it until didLeaveChannel confirms removal.
        struct FakeLeaveError: Error {}
        manager.handleFailedToLeave(channelUUID: restoredUUID, error: FakeLeaveError())
        manager.leaveCurrentChannel()
        #expect(leftUUIDs == [group.channelUUID, restoredUUID, restoredUUID])
        manager.handleDidLeave(channelUUID: restoredUUID)
        manager.leaveCurrentChannel()
        #expect(leftUUIDs == [group.channelUUID, restoredUUID, restoredUUID])

        // Leaving a restored channel via iOS delegate callback also returns status to .idle.
        let secondRestoredUUID = UUID()
        manager.handleDidJoin(channelUUID: secondRestoredUUID)
        #expect(manager.isActive)
        manager.handleDidLeave(channelUUID: secondRestoredUUID)
        #expect(!manager.isActive)
        #expect(manager.status == .idle)
    }

    @Test(
        "A failed leave redacts the Lock-Screen channel in Everyday and Stealth Mode",
        arguments: [false, true]
    )
    func test_systemPTTFailedLeaveRedactsChannel(isStealthMode: Bool) {
        var leftUUIDs: [UUID] = []
        var redactedUUIDs: [UUID] = []
        let manager = SystemPTTChannelManager(
            isRuntimeAvailable: { true },
            isStealthModeProvider: { isStealthMode },
            leaveSystemChannelHandler: { leftUUIDs.append($0) },
            redactSystemChannelHandler: { redactedUUIDs.append($0) }
        )
        let dm = SystemPTTChannelInfo(
            channelKey: "fp-carol-failed-leave",
            displayName: "@carol",
            target: .privateChat(PeerID(str: "aaaabbbbcccc0007"))
        )
        manager.joinChannel(dm)

        // Panic Wipe or Stealth entry asks iOS to leave. Nothing is redacted yet.
        manager.leaveCurrentChannel()
        #expect(leftUUIDs == [dm.channelUUID])
        #expect(redactedUUIDs.isEmpty)

        // iOS rejects the leave and keeps "@carol · PTT" on the Lock Screen,
        // so the channel must be redacted in both modes.
        struct FakeLeaveError: Error {}
        manager.handleFailedToLeave(channelUUID: dm.channelUUID, error: FakeLeaveError())
        #expect(redactedUUIDs == [dm.channelUUID])

        // The UUID stays queued, so the next leave retries it.
        manager.leaveCurrentChannel()
        #expect(leftUUIDs == [dm.channelUUID, dm.channelUUID])
    }

    @Test("Late callbacks from a superseded channel do not clear the active channel")
    func test_systemPTTIgnoresSupersededChannelCallbacks() {
        var leftUUIDs: [UUID] = []
        let manager = SystemPTTChannelManager(
            isRuntimeAvailable: { true },
            isStealthModeProvider: { false },
            leaveSystemChannelHandler: { leftUUIDs.append($0) }
        )
        let channelA = SystemPTTChannelInfo(
            channelKey: "fp-channel-a",
            displayName: "@alice",
            target: .privateChat(PeerID(str: "aaaabbbbcccc0005"))
        )
        let channelB = SystemPTTChannelInfo(
            channelKey: "fp-channel-b",
            displayName: "@bob",
            target: .privateChat(PeerID(str: "aaaabbbbcccc0006"))
        )

        manager.joinChannel(channelA)
        manager.joinChannel(channelB)
        #expect(manager.activeChannel == channelB)

        // Late join/leave for channel A must not overwrite or wipe channel B.
        manager.handleDidJoin(channelUUID: channelA.channelUUID)
        manager.handleDidLeave(channelUUID: channelA.channelUUID)

        #expect(manager.isActive)
        #expect(manager.activeChannel == channelB)
        #expect(manager.restoredChannelDescriptorName(for: channelB.channelUUID) == "@bob · PTT")
        #expect(leftUUIDs.isEmpty)
    }

    @Test("Switching into Stealth Mode unpins any active Lock-Screen PTT channel")
    func test_applyStealthModeLeavesActiveSystemPTTChannel() {
        let suiteName = "bitchat.tests.walkie.stealth.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var leftUUIDs: [UUID] = []
        let manager = SystemPTTChannelManager(
            isRuntimeAvailable: { true },
            isStealthModeProvider: { false },
            leaveSystemChannelHandler: { leftUUIDs.append($0) }
        )
        let dm = SystemPTTChannelInfo(
            channelKey: "fp-bob",
            displayName: "@bob",
            target: .privateChat(PeerID(str: "aaaabbbbcccc0004"))
        )
        manager.joinChannel(dm)
        #expect(manager.isActive)

        let isolatedActivation = makeIsolatedNetworkActivation(storage: defaults)

        PrivacyModeSettings.applyMode(
            .stealth,
            in: defaults,
            networkActivation: isolatedActivation,
            systemPTT: manager
        )
        #expect(!manager.isActive)
        #expect(leftUUIDs == [dm.channelUUID])
        #expect(manager.restoredChannelDescriptorName(for: dm.channelUUID) == "bitchat")
    }

    private func makeIsolatedNetworkActivation(storage: UserDefaults) -> NetworkActivationService {
        final class NoopReachability: NetworkReachabilityMonitoring {
            var isReachable: Bool { true }
            var reachabilityPublisher: AnyPublisher<Bool, Never> { Empty().eraseToAnyPublisher() }
            var pathChangeEventPublisher: AnyPublisher<NetworkPathChangeEvent, Never> { Empty().eraseToAnyPublisher() }
            func start() {}
            func stop() {}
        }
        final class NoopTor: NetworkActivationTorControlling {
            func setAutoStartAllowed(_ allowed: Bool) {}
            func startIfNeeded() {}
            func shutdownCompletely() {}
            func handleNetworkPathChange(interfaceChanged: Bool) {}
        }
        final class NoopRelays: NetworkActivationRelayControlling {
            func connect() {}
            func disconnect() {}
            func resetForPanicWipe() {}
            func resetForNetworkRecovery() {}
            func recoverFailedRelays() {}
        }
        final class NoopProxy: NetworkActivationProxyControlling {
            func setProxyMode(useTor: Bool) {}
            func rebuild() {}
        }
        return NetworkActivationService(
            storage: storage,
            locationPermissionPublisher: Empty().eraseToAnyPublisher(),
            mutualFavoritesPublisher: Empty().eraseToAnyPublisher(),
            permissionProvider: { .authorized },
            mutualFavoritesProvider: { [] },
            reachabilityMonitor: NoopReachability(),
            torController: NoopTor(),
            relayController: NoopRelays(),
            proxyController: NoopProxy(),
            notificationCenter: NotificationCenter()
        )
    }

    @Test("SystemPTTChannelManager coalesces warmup calls and retries cleanly after failure")
    func test_systemPTTWarmupCoalescesAndRetriesAfterFailure() async {
        struct FakeLoadError: Error {}
        var loadCount = 0
        var pendingCompletions: [@Sendable (Result<SystemPTTChannelManager.ChannelManagerBox, Error>) -> Void] = []

        let manager = SystemPTTChannelManager(
            isRuntimeAvailable: { true },
            channelManagerLoader: { completion in
                loadCount += 1
                pendingCompletions.append(completion)
            }
        )

        // Overlapping warmUpIfNeeded() calls must share one underlying creation.
        manager.warmUpIfNeeded()
        manager.warmUpIfNeeded()
        #expect(loadCount == 1)
        #expect(pendingCompletions.count == 1)

        // A failed initialization clears in-flight state so later warmups can retry.
        pendingCompletions.removeFirst()(.failure(FakeLoadError()))
        try? await Task.sleep(nanoseconds: 50_000_000)

        manager.warmUpIfNeeded()
        #expect(loadCount == 2)
        #expect(pendingCompletions.count == 1)

        // Once initialized, subsequent warmUpIfNeeded() calls are no-ops.
        let fakeManager = NSObject()
        pendingCompletions.removeFirst()(.success(SystemPTTChannelManager.ChannelManagerBox(value: fakeManager)))
        try? await Task.sleep(nanoseconds: 50_000_000)

        manager.warmUpIfNeeded()
        #expect(loadCount == 2)
    }

    @Test("Walkie-Talkie modal sheet uses a tall detent and grabber clearance so chrome does not clip")
    func test_walkieTalkieSheetDetentAndTopClearance() {
        #expect(WalkieTalkieSheetView.iOSDefaultDetentHeight >= 580)
        #expect(
            WalkieTalkieSheetView.iOSPresentationDetents
                == [.height(WalkieTalkieSheetView.iOSDefaultDetentHeight), .large]
        )
        #expect(!WalkieTalkieSheetView.iOSPresentationDetents.contains(.medium))
        #expect(WalkieTalkieSheetView.iOSModalTopPadding > ChromeMetrics.sheetHeaderTopPadding)
    }
    #endif
}
