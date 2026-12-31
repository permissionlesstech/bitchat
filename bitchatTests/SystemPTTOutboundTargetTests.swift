//
// SystemPTTOutboundTargetTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@MainActor
private final class StubPTTCapture: PTTCapturing {
    var onFrames: (([Data]) -> Void)?
    private var outputURL: URL?

    func start(outputURL: URL) async throws {
        self.outputURL = outputURL
        try Data([0x00]).write(to: outputURL)
    }

    func emitSampleFrame() {
        onFrames?([Data(repeating: 0x42, count: 40)])
    }

    func stop() -> (url: URL?, encodedFrames: Int) {
        (url: outputURL, encodedFrames: 1)
    }

    func cancel() {
        // The real engine sends no frames after a cancel.
        onFrames = nil
    }
}

@MainActor
private final class ImmediateVoiceCaptureSession: VoiceCaptureSession {
    let wrapped: VoiceCaptureSession
    let fileURL: URL

    init(wrapping wrapped: VoiceCaptureSession, fileURL: URL) {
        self.wrapped = wrapped
        self.fileURL = fileURL
    }

    var isLive: Bool { wrapped.isLive }

    func requestPermission() async -> Bool { true }
    func start() async throws { try await wrapped.start() }
    func finish() async -> URL? {
        _ = await wrapped.finish()
        return fileURL
    }
    func cancel() async { await wrapped.cancel() }
    func panicCancelSynchronously() { wrapped.panicCancelSynchronously() }
}

@MainActor
private func makeOutboundTargetTestViewModel() -> (viewModel: ChatViewModel, transport: MockTransport, cleanup: () -> Void) {
    let keychain = MockKeychain()
    let keychainHelper = MockKeychainHelper()
    let idBridge = NostrIdentityBridge(keychain: keychainHelper)
    let identityManager = MockIdentityManager(keychain)
    let transport = MockTransport()
    let udSuite = "SystemPTTOutboundTargetTests.ud.\(UUID().uuidString)"
    let locSuite = "SystemPTTOutboundTargetTests.loc.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: udSuite)!
    let locDefaults = UserDefaults(suiteName: locSuite)!
    let locationManager = LocationChannelManager(storage: locDefaults)

    let viewModel = ChatViewModel(
        keychain: keychain,
        idBridge: idBridge,
        identityManager: identityManager,
        transport: transport,
        locationManager: locationManager,
        userDefaults: defaults,
        panicMediaWipe: {},
        panicNetworkLifecycle: .noop
    )
    return (viewModel, transport, {
        defaults.removePersistentDomain(forName: udSuite)
        locDefaults.removePersistentDomain(forName: locSuite)
    })
}

@MainActor
struct SystemPTTOutboundTargetTests {
    @Test("Explicit DM PTT target never broadcasts live frames to #mesh when #mesh is open on screen")
    func explicitDirectTargetStreamsToPinnedPeerWhileViewingPublicMesh() async throws {
        let (viewModel, transport, cleanup) = makeOutboundTargetTestViewModel()
        defer { cleanup() }
        viewModel.liveVoiceCoordinator.liveVoiceEnabled = { true }

        let aliceKey = Data(repeating: 0x3A, count: 32)
        let aliceStable = PeerID(hexData: aliceKey)
        let aliceShort = PeerID(publicKey: aliceKey)
        transport.connectedPeers.insert(aliceShort)
        transport.peerNoiseStates[aliceShort] = .established

        // Leave public #mesh open in the UI while @Alice (64-hex stable key) is pinned on Lock Screen.
        viewModel.selectedPrivateChatPeer = nil
        viewModel.activeChannel = .mesh

        let capture = StubPTTCapture()
        let session = viewModel.makeVoiceCaptureSession(
            for: .privateChat(aliceStable),
            capture: capture
        )
        #expect(session.isLive)

        try await session.start()
        capture.emitSampleFrame()
        _ = await session.finish()

        #expect(transport.sentVoiceBroadcasts.isEmpty)
        #expect(!transport.sentVoiceFrames.isEmpty)
        #expect(transport.sentVoiceFrames.allSatisfy { $0.1 == aliceShort })
    }

    @Test("Explicit #mesh PTT target broadcasts to #mesh instead of streaming into the open DM")
    func explicitPublicMeshTargetBroadcastsWhileViewingPrivateDM() async throws {
        let (viewModel, transport, cleanup) = makeOutboundTargetTestViewModel()
        defer { cleanup() }
        viewModel.liveVoiceCoordinator.liveVoiceEnabled = { true }

        let aliceShort = PeerID(str: "aaaabbbbcccc0001")
        transport.connectedPeers.insert(aliceShort)
        transport.peerNoiseStates[aliceShort] = .established

        // Leave @Alice DM open in the UI while #mesh is pinned on Lock Screen.
        viewModel.selectedPrivateChatPeer = aliceShort
        viewModel.activeChannel = .mesh

        let capture = StubPTTCapture()
        let session = viewModel.makeVoiceCaptureSession(
            for: .publicMesh,
            capture: capture
        )
        #expect(session.isLive)

        try await session.start()
        capture.emitSampleFrame()
        _ = await session.finish()

        #expect(transport.sentVoiceFrames.isEmpty)
        #expect(!transport.sentVoiceBroadcasts.isEmpty)
    }

    @Test("Explicit group PTT target fans out group-scoped live frames to reachable group members even when another chat is open")
    func explicitGroupTargetStreamsToGroupMembersWhileViewingOtherDM() async throws {
        let (viewModel, transport, cleanup) = makeOutboundTargetTestViewModel()
        defer { cleanup() }
        viewModel.liveVoiceCoordinator.liveVoiceEnabled = { true }

        let creatorFingerprint = String(repeating: "a", count: 64)
        let bobFingerprint = String(repeating: "b", count: 64)
        let bobShort = PeerID(str: String(bobFingerprint.prefix(16)))
        let charlieShort = PeerID(str: "ccccddddeeee0003")
        transport.connectedPeers.formUnion([bobShort, charlieShort])
        transport.peerNoiseStates[bobShort] = .established
        transport.peerNoiseStates[charlieShort] = .established

        var randomGroupBytes = [UInt8](repeating: 0, count: BitchatGroup.groupIDLength)
        let uuidBytes = withUnsafeBytes(of: UUID().uuid) { Array($0) }
        for index in 0..<BitchatGroup.groupIDLength {
            randomGroupBytes[index] = uuidBytes[index]
        }
        let groupID = Data(randomGroupBytes)
        let group = BitchatGroup(
            groupID: groupID,
            name: "Medics",
            epoch: 1,
            members: [
                GroupMember(
                    fingerprint: creatorFingerprint,
                    signingKey: Data(repeating: 0x11, count: 32),
                    nickname: "me"
                ),
                GroupMember(
                    fingerprint: bobFingerprint,
                    signingKey: Data(repeating: 0x22, count: 32),
                    nickname: "bob"
                )
            ],
            creatorFingerprint: creatorFingerprint
        )
        #expect(viewModel.groupStore.upsert(group, key: Data(repeating: 0x99, count: BitchatGroup.keyLength)))
        defer { viewModel.groupStore.removeGroup(withID: groupID) }

        // Open @Charlie 1:1 DM on screen while #Medics group is pinned on Lock Screen.
        viewModel.selectedPrivateChatPeer = charlieShort

        let capture = StubPTTCapture()
        let session = viewModel.makeVoiceCaptureSession(
            for: .privateChat(group.peerID),
            capture: capture
        )
        #expect(session.isLive)

        try await session.start()
        capture.emitSampleFrame()
        _ = await session.finish()

        #expect(transport.sentVoiceBroadcasts.isEmpty)
        #expect(!transport.sentVoiceFrames.isEmpty)
        #expect(transport.sentVoiceFrames.allSatisfy { $0.1 == bobShort })
        let decodedStart = try #require(VoiceBurstPacket.decode(transport.sentVoiceFrames[0].0))
        #expect(decodedStart.groupID == groupID)
    }

    @Test("Leaving a group stops a locked live hold for that group")
    func leaveGroupStopsLockedLiveHold() async throws {
        let (viewModel, transport, cleanup) = makeOutboundTargetTestViewModel()
        defer { cleanup() }
        viewModel.liveVoiceCoordinator.liveVoiceEnabled = { true }

        let bobFingerprint = String(repeating: "b", count: 64)
        let bobShort = PeerID(str: String(bobFingerprint.prefix(16)))
        transport.connectedPeers.insert(bobShort)
        transport.peerNoiseStates[bobShort] = .established
        let me = GroupMember(
            fingerprint: viewModel.myNoiseFingerprint(),
            signingKey: viewModel.mySigningPublicKey(),
            nickname: viewModel.nickname
        )
        let bob = GroupMember(
            fingerprint: bobFingerprint,
            signingKey: Data(repeating: 0x22, count: 32),
            nickname: "bob"
        )
        let group = try #require(viewModel.groupStore.createGroup(named: "Medics", creator: me))
        #expect(viewModel.groupStore.updateRoster(groupID: group.groupID, members: [me, bob]) != nil)
        let target = VoiceNoteTarget.privateChat(group.peerID)

        let capture = StubPTTCapture()
        let tempNote = FileManager.default.temporaryDirectory
            .appendingPathComponent("ptt-leave-\(UUID().uuidString).m4a")
        let recordingVM = VoiceRecordingViewModel()
        recordingVM.targetSessionProvider = { target in
            ImmediateVoiceCaptureSession(
                wrapping: viewModel.makeVoiceCaptureSession(for: target, capture: capture),
                fileURL: tempNote
            )
        }
        let uiModel = ConversationUIModel(
            chatViewModel: viewModel,
            privateConversationModel: PrivateConversationModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: viewModel.locationManager)
            ),
            conversations: viewModel.conversations
        )
        uiModel.setVoiceCaptureRecorder(recordingVM, id: UUID())

        recordingVM.start(shouldShow: true, target: target, owner: "pad")
        #expect(await TestHelpers.waitUntil(
            { if case .recording = recordingVM.state { return true }; return false },
            timeout: TestConstants.settleTimeout
        ))
        recordingVM.lockRecording(owner: "pad")
        capture.emitSampleFrame()
        let framesBeforeLeave = transport.sentVoiceFrames.count
        #expect(framesBeforeLeave > 0)

        _ = viewModel.groupCoordinator.leaveGroup(peerID: group.peerID)

        #expect(recordingVM.state == .idle)
        #expect(!recordingVM.isLockedRecording)
        capture.emitSampleFrame()
        #expect(transport.sentVoiceFrames.count == framesBeforeLeave)
    }

    @Test("VoiceRecordingViewModel passes pinned target to targetSessionProvider, fails closed on nil target, and isolates SystemPTTOwner.channel")
    func voiceRecordingViewModelForwardsTargetAndSystemPTTNilTargetFailsClosed() async throws {
        let tempNote = FileManager.default.temporaryDirectory
            .appendingPathComponent("ptt-target-\(UUID().uuidString).m4a")
        try Data([0x01, 0x02]).write(to: tempNote)
        defer { try? FileManager.default.removeItem(at: tempNote) }

        let alice = PeerID(str: "aaaabbbbcccc0001")
        var requestedTargets: [VoiceNoteTarget?] = []
        var finishedTargets: [VoiceNoteTarget?] = []
        var currentTime = Date()

        let recordingVM = VoiceRecordingViewModel()
        recordingVM.now = { currentTime }
        let capture = StubPTTCapture()
        recordingVM.targetSessionProvider = { target in
            requestedTargets.append(target)
            let live = PTTLiveVoiceSession(sendPacket: { _ in }, capture: capture)
            return ImmediateVoiceCaptureSession(wrapping: live, fileURL: tempNote)
        }

        // Nil Lock-Screen PTT target must fail closed without starting capture or claiming ownership.
        ContentView.handleSystemPTTTransmitBegan(target: nil, voiceRecordingVM: recordingVM)
        #expect(recordingVM.state == .idle)
        #expect(recordingVM.holdOwner == nil)
        #expect(requestedTargets.isEmpty)

        // Explicit Lock-Screen PTT target routes live session creation, claims SystemPTTOwner.channel,
        // ignores unowned/foreign stops, and delivers through handleSystemPTTTransmitEnded.
        ContentView.handleSystemPTTTransmitBegan(
            target: .privateChat(alice),
            voiceRecordingVM: recordingVM
        )
        let started = await TestHelpers.waitUntil(
            {
                if case .recording = recordingVM.state { return true }
                return false
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(started)
        #expect(requestedTargets == [.privateChat(alice)])
        #expect(recordingVM.holdOwner == AnyHashable(ContentView.SystemPTTOwner.channel))

        let foreignOwner = UUID()
        recordingVM.finish { _, deliveredTarget in
            finishedTargets.append(deliveredTarget)
        }
        recordingVM.finish(owner: foreignOwner) { _, deliveredTarget in
            finishedTargets.append(deliveredTarget)
        }
        recordingVM.cancel(owner: WalkieTalkieOwner.pad)
        if case .recording = recordingVM.state {
            // Still recording under dedicated channel owner.
        } else {
            Issue.record("Expected SystemPTTOwner.channel recording to ignore unowned and foreign stops")
        }
        #expect(recordingVM.holdOwner == AnyHashable(ContentView.SystemPTTOwner.channel))
        #expect(finishedTargets.isEmpty)

        currentTime = currentTime.addingTimeInterval(2)
        ContentView.handleSystemPTTTransmitEnded(voiceRecordingVM: recordingVM) { _, deliveredTarget in
            finishedTargets.append(deliveredTarget)
        }
        let finished = await TestHelpers.waitUntil(
            { !finishedTargets.isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(finished)
        #expect(finishedTargets == [.privateChat(alice)])
        #expect(recordingVM.state == .idle)
        #expect(recordingVM.holdOwner == nil)

        // Active in-app hold cannot be started over or ended by Lock-Screen PTT handlers.
        requestedTargets.removeAll()
        finishedTargets.removeAll()
        let composerOwner = UUID()
        recordingVM.start(shouldShow: true, target: .publicMesh, owner: composerOwner)
        let composerStarted = await TestHelpers.waitUntil(
            {
                if case .recording = recordingVM.state { return true }
                return false
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(composerStarted)
        #expect(requestedTargets == [.publicMesh])

        currentTime = currentTime.addingTimeInterval(2)
        ContentView.handleSystemPTTTransmitBegan(
            target: .privateChat(alice),
            voiceRecordingVM: recordingVM
        )
        ContentView.handleSystemPTTTransmitEnded(voiceRecordingVM: recordingVM) { _, deliveredTarget in
            finishedTargets.append(deliveredTarget)
        }
        #expect(requestedTargets == [.publicMesh])
        #expect(finishedTargets.isEmpty)
        #expect(recordingVM.holdOwner == AnyHashable(composerOwner))

        recordingVM.finish(owner: composerOwner) { _, deliveredTarget in
            finishedTargets.append(deliveredTarget)
        }
        let composerFinished = await TestHelpers.waitUntil(
            { !finishedTargets.isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(composerFinished)
        #expect(finishedTargets == [.publicMesh])
        #expect(recordingVM.state == .idle)
        #expect(recordingVM.holdOwner == nil)
    }
}
