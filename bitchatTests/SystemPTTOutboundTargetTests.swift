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

    func cancel() {}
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

    @Test("VoiceRecordingViewModel passes pinned target to targetSessionProvider, and nil Lock-Screen target fails closed")
    func voiceRecordingViewModelForwardsTargetAndSystemPTTNilTargetFailsClosed() async throws {
        let tempNote = FileManager.default.temporaryDirectory
            .appendingPathComponent("ptt-target-\(UUID().uuidString).m4a")
        try Data([0x01, 0x02]).write(to: tempNote)
        defer { try? FileManager.default.removeItem(at: tempNote) }

        let alice = PeerID(str: "aaaabbbbcccc0001")
        var requestedTargets: [VoiceNoteTarget?] = []
        var finishedTargets: [VoiceNoteTarget?] = []

        let recordingVM = VoiceRecordingViewModel()
        let capture = StubPTTCapture()
        recordingVM.targetSessionProvider = { target in
            requestedTargets.append(target)
            let live = PTTLiveVoiceSession(sendPacket: { _ in }, capture: capture)
            return ImmediateVoiceCaptureSession(wrapping: live, fileURL: tempNote)
        }

        // Nil Lock-Screen PTT target must fail closed without starting capture.
        ContentView.handleSystemPTTTransmitBegan(target: nil, voiceRecordingVM: recordingVM)
        #expect(recordingVM.state == .idle)
        #expect(requestedTargets.isEmpty)

        // Explicit Lock-Screen PTT target routes both live session creation and finalized note delivery.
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

        recordingVM.now = { Date().addingTimeInterval(2) }
        recordingVM.finish { _, deliveredTarget in
            finishedTargets.append(deliveredTarget)
        }
        let finished = await TestHelpers.waitUntil(
            { !finishedTargets.isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(finished)
        #expect(finishedTargets == [.privateChat(alice)])
    }
}
