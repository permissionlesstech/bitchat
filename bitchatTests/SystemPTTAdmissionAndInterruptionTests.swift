//
// SystemPTTAdmissionAndInterruptionTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

private final class StubSessionApplier: SessionApplying, @unchecked Sendable {
    func setCategory(_ category: AudioSessionCoordinator.Category) throws {}
    func setActive(_ active: Bool, notifyOthersOnDeactivation: Bool) throws {}
}

private final class StubAudioRecorder: VoiceAudioRecording {
    private let url: URL
    private(set) var isRecording = false
    private(set) var stopCount = 0

    init(url: URL) {
        self.url = url
    }

    func prepareToRecord() -> Bool { true }

    func record(forDuration duration: TimeInterval) -> Bool {
        _ = duration
        try? Data([0xAA, 0xBB, 0xCC, 0xDD]).write(to: url)
        isRecording = true
        return true
    }

    func stop() {
        isRecording = false
        stopCount += 1
    }
}

private struct StubAudioRecorderFactory: VoiceAudioRecorderCreating {
    func makeRecorder(url: URL) throws -> any VoiceAudioRecording {
        StubAudioRecorder(url: url)
    }
}

private func makeIsolatedVoiceRecorder(
    coordinator: AudioSessionCoordinator,
    outputDirectory: URL
) -> VoiceRecorder {
    VoiceRecorder(
        sessionCoordinator: coordinator,
        recorderFactory: StubAudioRecorderFactory(),
        permissionGranted: { true },
        outputDirectory: outputDirectory
    )
}

@MainActor
private final class PermissionGrantedSession: VoiceCaptureSession {
    private let wrapped: VoiceCaptureSession

    init(wrapping wrapped: VoiceCaptureSession) {
        self.wrapped = wrapped
    }

    var isLive: Bool { wrapped.isLive }

    var onAudioLevel: (@Sendable (Float) -> Void)? {
        get { wrapped.onAudioLevel }
        set { wrapped.onAudioLevel = newValue }
    }

    var onInterrupted: (@MainActor () -> Void)? {
        get { wrapped.onInterrupted }
        set { wrapped.onInterrupted = newValue }
    }

    func requestPermission() async -> Bool { true }
    func start() async throws { try await wrapped.start() }
    func finish() async -> URL? { await wrapped.finish() }
    func cancel() async { await wrapped.cancel() }
    func panicCancelSynchronously() { wrapped.panicCancelSynchronously() }
}

@MainActor
private final class InterruptiblePTTCaptureStub: PTTCapturing {
    var onFrames: (([Data]) -> Void)?
    var onInterrupted: (@MainActor () -> Void)?
    private let coordinator: AudioSessionCoordinator
    private let encodedFramesOnStop: Int
    private var token: AudioSessionCoordinator.Token?
    private var outputURL: URL?
    private(set) var running = false

    init(coordinator: AudioSessionCoordinator, encodedFramesOnStop: Int = 40) {
        self.coordinator = coordinator
        self.encodedFramesOnStop = encodedFramesOnStop
    }

    func start(outputURL: URL) async throws {
        self.outputURL = outputURL
        try Data([0x11, 0x22, 0x33]).write(to: outputURL)
        let acquired = try await coordinator.acquire(.capture) { [weak self] in
            guard let self, self.running else { return }
            self.running = false
            if let token = self.token {
                self.token = nil
                self.coordinator.release(token)
            }
            self.onInterrupted?()
        }
        self.token = acquired
        self.running = true
    }

    func stop() -> (url: URL?, encodedFrames: Int) {
        running = false
        if let token {
            self.token = nil
            coordinator.release(token)
        }
        let url = outputURL
        outputURL = nil
        return (url, encodedFramesOnStop)
    }

    func cancel() {
        running = false
        if let token {
            self.token = nil
            coordinator.release(token)
        }
        if let outputURL {
            try? FileManager.default.removeItem(at: outputURL)
        }
        outputURL = nil
    }
}

@MainActor
struct SystemPTTAdmissionAndInterruptionTests {
    private static func isRecording(_ state: VoiceRecordingViewModel.State) -> Bool {
        if case .recording = state { return true }
        return false
    }

    @Test("handleSystemPTTTransmitBegan reports false when target is nil or another owner holds capture")
    func handleSystemPTTTransmitBeganReportsAdmissionStatus() async throws {
        let outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("system-ptt-admission-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outputDir) }

        let coordinator = AudioSessionCoordinator(session: StubSessionApplier())
        let recorder = makeIsolatedVoiceRecorder(
            coordinator: coordinator,
            outputDirectory: outputDir
        )

        let vm = VoiceRecordingViewModel()
        vm.sessionProvider = { PermissionGrantedSession(wrapping: VoiceNoteCaptureSession(recorder: recorder)) }

        // 1. Nil target returns false without claiming ownership.
        let nilAdmitted = ContentView.handleSystemPTTTransmitBegan(target: nil, voiceRecordingVM: vm)
        #expect(!nilAdmitted)
        #expect(vm.state == .idle)
        #expect(vm.holdOwner == nil)

        // 2. Active composer hold causes system PTT admission to return false.
        let composerOwner = UUID()
        vm.start(shouldShow: true, target: .publicMesh, owner: composerOwner)
        let started = await TestHelpers.waitUntil(
            { Self.isRecording(vm.state) },
            timeout: TestConstants.settleTimeout
        )
        #expect(started)

        let rejectedWhileBusy = ContentView.handleSystemPTTTransmitBegan(
            target: .publicMesh,
            voiceRecordingVM: vm
        )
        #expect(!rejectedWhileBusy)
        #expect(vm.isOwned(by: composerOwner))

        vm.cancel(owner: composerOwner)
        _ = await TestHelpers.waitUntil({ vm.state == .idle }, timeout: TestConstants.settleTimeout)

        // 3. Idle VM admits SystemPTTOwner.channel and returns true.
        let admittedWhenIdle = ContentView.handleSystemPTTTransmitBegan(
            target: .publicMesh,
            voiceRecordingVM: vm
        )
        #expect(admittedWhenIdle)
        #expect(vm.isOwned(by: ContentView.SystemPTTOwner.channel))

        vm.cancel(owner: ContentView.SystemPTTOwner.channel)
        _ = await TestHelpers.waitUntil({ vm.state == .idle }, timeout: TestConstants.settleTimeout)
    }

    @Test("Audio-session interruption stops VoiceRecordingViewModel out of .recording and delivers >= 1s partial classic and live notes")
    func audioSessionInterruptionExitsRecordingAndDeliversValidPartialNotes() async throws {
        let outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-interrupt-delivery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outputDir) }

        let alice = PeerID(str: "aaaabbbbcccc0009")
        let coordinator = AudioSessionCoordinator(session: StubSessionApplier())
        let recorder = makeIsolatedVoiceRecorder(
            coordinator: coordinator,
            outputDirectory: outputDir
        )

        var currentTime = Date()
        var interruptedDeliveries: [(URL, VoiceNoteTarget?)] = []

        // 1. Classic locked voice-note recording >= 1s delivers partial note and resets VM on interruption.
        let vm = VoiceRecordingViewModel()
        vm.now = { currentTime }
        vm.interruptedNoteHandler = { url, target in
            interruptedDeliveries.append((url, target))
        }
        vm.sessionProvider = { PermissionGrantedSession(wrapping: VoiceNoteCaptureSession(recorder: recorder)) }

        vm.start(shouldShow: true, target: .privateChat(alice), owner: WalkieTalkieOwner.pad)
        let classicStarted = await TestHelpers.waitUntil(
            { Self.isRecording(vm.state) },
            timeout: TestConstants.settleTimeout
        )
        #expect(classicStarted)
        vm.lockRecording(owner: WalkieTalkieOwner.pad)
        #expect(vm.isLockedRecording)

        currentTime = currentTime.addingTimeInterval(2.5)
        await coordinator.handleInterruptionBegan()

        let classicDelivered = await TestHelpers.waitUntil(
            { vm.state == .idle && interruptedDeliveries.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(classicDelivered)
        #expect(!vm.isLockedRecording)
        #expect(vm.holdOwner == nil)
        #expect(!vm.showAlert)
        #expect(interruptedDeliveries.first?.1 == .privateChat(alice))

        // 2. Live PTT session >= 1s emits END frame, delivers partial note, and resets VM on interruption.
        var sentBurstPayloads: [Data] = []
        let liveCapture = InterruptiblePTTCaptureStub(coordinator: coordinator, encodedFramesOnStop: 40)
        vm.sessionProvider = {
            PermissionGrantedSession(
                wrapping: PTTLiveVoiceSession(
                    sendPacket: { sentBurstPayloads.append($0) },
                    capture: liveCapture,
                    now: { currentTime },
                    outputDirectory: outputDir
                )
            )
        }

        vm.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
        let liveStarted = await TestHelpers.waitUntil(
            { Self.isRecording(vm.state) && vm.isLiveStreaming },
            timeout: TestConstants.settleTimeout
        )
        #expect(liveStarted)

        currentTime = currentTime.addingTimeInterval(2.5)
        await coordinator.handleInterruptionBegan()

        let liveDelivered = await TestHelpers.waitUntil(
            { vm.state == .idle && interruptedDeliveries.count == 2 },
            timeout: TestConstants.settleTimeout
        )
        #expect(liveDelivered)
        #expect(!vm.isLiveStreaming)
        #expect(vm.holdOwner == nil)
        #expect(interruptedDeliveries.last?.1 == .publicMesh)
        #expect(sentBurstPayloads.contains { payload in
            guard let packet = VoiceBurstPacket.decode(payload),
                  case .end = packet.kind else { return false }
            return true
        })

        // 3. Sub-second interruption (< 1s) resets to .idle silently without popping a "too short" alert.
        vm.sessionProvider = { PermissionGrantedSession(wrapping: VoiceNoteCaptureSession(recorder: recorder)) }
        vm.start(shouldShow: true, target: .publicMesh, owner: UUID())
        let shortStarted = await TestHelpers.waitUntil(
            { Self.isRecording(vm.state) },
            timeout: TestConstants.settleTimeout
        )
        #expect(shortStarted)

        currentTime = currentTime.addingTimeInterval(0.2)
        await coordinator.handleInterruptionBegan()

        let shortSettled = await TestHelpers.waitUntil(
            { vm.state == .idle },
            timeout: TestConstants.settleTimeout
        )
        #expect(shortSettled)
        #expect(!vm.showAlert)
        #expect(interruptedDeliveries.count == 2)
    }
}

extension WalkieTalkieTests {
    #if os(iOS) && canImport(PushToTalk)
    @Test("Rejected Lock-Screen PTT press rolls back SystemPTTChannelManager transmit state and reconciles external audio deactivation")
    @MainActor
    func test_rejectedSystemPTTPressRollsBackTransmitAndReconcilesDeactivation() async throws {
        let outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("system-ptt-reject-deactivate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outputDir) }

        let coordinator = AudioSessionCoordinator(session: StubSessionApplier())
        let recorder = makeIsolatedVoiceRecorder(
            coordinator: coordinator,
            outputDirectory: outputDir
        )

        var currentTime = Date()
        var interruptedDeliveries: [(URL, VoiceNoteTarget?)] = []
        let vm = VoiceRecordingViewModel()
        vm.now = { currentTime }
        vm.interruptedNoteHandler = { url, target in
            interruptedDeliveries.append((url, target))
        }
        vm.sessionProvider = { PermissionGrantedSession(wrapping: VoiceNoteCaptureSession(recorder: recorder)) }

        var stoppedChannelUUIDs: [UUID] = []
        let manager = SystemPTTChannelManager(
            isRuntimeAvailable: { true },
            stopSystemTransmitHandler: { stoppedChannelUUIDs.append($0) },
            audioSessionCoordinator: coordinator
        )
        ContentView.bindSystemPTTCallbacks(
            on: manager,
            voiceRecordingVM: vm,
            uiModel: nil
        )

        let channel = SystemPTTChannelInfo(
            channelKey: "mesh.public",
            displayName: "Nearby (#mesh)",
            target: .publicMesh
        )
        manager.joinChannel(channel)
        #expect(manager.isActive)

        // Start a locked in-app Walkie-Talkie recording first.
        vm.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
        let inAppStarted = await TestHelpers.waitUntil(
            {
                if case .recording = vm.state { return true }
                return false
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(inAppStarted)
        vm.lockRecording(owner: WalkieTalkieOwner.pad)

        // Simulate iOS PTChannelManager delegate firing transmitBegan + didActivate while in-app hold owns VM.
        manager.handleTransmitBegan(channelUUID: channel.channelUUID)
        manager.handleAudioSessionActivated()

        // Rejected admission must immediately clear isSystemTransmitting and request stopTransmitting.
        #expect(!manager.isSystemTransmitting)
        #expect(stoppedChannelUUIDs == [channel.channelUUID])
        #expect(vm.isOwned(by: WalkieTalkieOwner.pad))

        // When PTChannelManager finishes stopping and fires didDeactivate, VM exits .recording cleanly and delivers the partial note.
        currentTime = currentTime.addingTimeInterval(2.0)
        await manager.handleAudioSessionDeactivated()

        let reconciled = await TestHelpers.waitUntil(
            { vm.state == .idle && interruptedDeliveries.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(reconciled)
        #expect(!vm.isLockedRecording)
        #expect(vm.holdOwner == nil)
        #expect(interruptedDeliveries.first?.1 == .publicMesh)

        // Joining a channel with nil target also fails closed on transmitBegan and stops system transmit immediately.
        let unpinnedChannel = SystemPTTChannelInfo(
            channelKey: "unpinned.channel",
            displayName: "Unpinned",
            target: nil
        )
        manager.joinChannel(unpinnedChannel)
        manager.handleTransmitBegan(channelUUID: unpinnedChannel.channelUUID)
        #expect(!manager.isSystemTransmitting)
        #expect(stoppedChannelUUIDs == [channel.channelUUID, unpinnedChannel.channelUUID])
        #expect(vm.state == .idle)
    }
    #endif
}
