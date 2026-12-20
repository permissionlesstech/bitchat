//
// VoiceCaptureSessionTests.swift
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
    var stopResult: (url: URL?, encodedFrames: Int)
    var startError: Error?
    private(set) var startCount = 0
    private(set) var cancelCount = 0

    init(
        stopResult: (url: URL?, encodedFrames: Int),
        startError: Error? = nil
    ) {
        self.stopResult = stopResult
        self.startError = startError
    }

    func start(outputURL: URL) async throws {
        startCount += 1
        if let startError {
            throw startError
        }
    }

    func stop() -> (url: URL?, encodedFrames: Int) {
        stopResult
    }

    func cancel() {
        cancelCount += 1
    }
}

private final class CaptureLeaseSession: SessionApplying, @unchecked Sendable {
    private let lock = NSLock()
    private let activationGate = DispatchSemaphore(value: 0)
    private let activationBegan = SessionTestAsyncEvent()
    private let shouldGateFirstActivation: Bool
    private var gatedFirstActivation = false
    private var _activationCalls: [Bool] = []

    init(gateFirstActivation: Bool = false) {
        self.shouldGateFirstActivation = gateFirstActivation
    }

    var activationCalls: [Bool] { lock.withLock { _activationCalls } }

    func setCategory(_ category: AudioSessionCoordinator.Category) throws {}

    func setActive(_ active: Bool, notifyOthersOnDeactivation: Bool) throws {
        let shouldWait = lock.withLock { () -> Bool in
            _activationCalls.append(active)
            guard active, shouldGateFirstActivation, !gatedFirstActivation else { return false }
            gatedFirstActivation = true
            return true
        }
        if shouldWait {
            activationBegan.signal()
            activationGate.wait()
        }
    }

    func waitUntilActivationBegan() async {
        await activationBegan.wait()
    }

    func resumeActivation() {
        activationGate.signal()
    }
}

@MainActor
private final class GatedVoiceCaptureSession: VoiceCaptureSession {
    let isLive = false
    private let startError: Error?
    private let gatePermission: Bool
    private let gateStart: Bool
    private(set) var permissionStarted = false
    private(set) var startCalled = false
    private(set) var finishStarted = false
    private(set) var cancelCount = 0
    private(set) var panicCancelCount = 0
    private var permissionContinuation: CheckedContinuation<Bool, Never>?
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var finishContinuation: CheckedContinuation<URL?, Never>?

    init(
        startError: Error? = nil,
        gatePermission: Bool = false,
        gateStart: Bool = false
    ) {
        self.startError = startError
        self.gatePermission = gatePermission
        self.gateStart = gateStart
    }

    func requestPermission() async -> Bool {
        permissionStarted = true
        guard gatePermission else { return true }
        return await withCheckedContinuation { continuation in
            permissionContinuation = continuation
        }
    }

    func start() async throws {
        startCalled = true
        if gateStart {
            await withCheckedContinuation { continuation in
                startContinuation = continuation
            }
        }
        if let startError { throw startError }
    }

    func finish() async -> URL? {
        finishStarted = true
        return await withCheckedContinuation { continuation in
            finishContinuation = continuation
        }
    }

    func cancel() async {
        cancelCount += 1
    }

    func panicCancelSynchronously() {
        panicCancelCount += 1
    }

    func resolvePermission(_ granted: Bool) {
        let continuation = permissionContinuation
        permissionContinuation = nil
        continuation?.resume(returning: granted)
    }

    func resolveStart() {
        let continuation = startContinuation
        startContinuation = nil
        continuation?.resume()
    }

    func resolveFinish(with url: URL?) {
        let continuation = finishContinuation
        finishContinuation = nil
        continuation?.resume(returning: url)
    }
}

private final class SessionTestAsyncEvent: @unchecked Sendable {
    private let lock = NSLock()
    private var isSignaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeImmediately = lock.withLock { () -> Bool in
                guard !isSignaled else { return true }
                waiters.append(continuation)
                return false
            }
            if resumeImmediately {
                continuation.resume()
            }
        }
    }

    func signal() {
        let continuations = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !isSignaled else { return [] }
            isSignaled = true
            defer { waiters.removeAll() }
            return waiters
        }
        continuations.forEach { $0.resume() }
    }
}

private final class SessionTestPaddingGate: @unchecked Sendable {
    private let lock = NSLock()
    private let entered = SessionTestAsyncEvent()
    private var isOpen = false
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeImmediately = lock.withLock { () -> Bool in
                guard !isOpen else { return true }
                openWaiters.append(continuation)
                return false
            }
            entered.signal()
            if resumeImmediately {
                continuation.resume()
            }
        }
    }

    func waitUntilEntered() async {
        await entered.wait()
    }

    func open() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { openWaiters.removeAll() }
            return openWaiters
        }
        waiters.forEach { $0.resume() }
    }
}

@MainActor
private final class SpyPTTCapture: PTTCapturing {
    var onFrames: (([Data]) -> Void)?
    private let framesToEmit: [Data]
    private let encodedFramesOnStop: Int
    private let deleteOnCancel: Bool
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var cancelCount = 0
    private(set) var startedURL: URL?

    init(
        framesToEmit: [Data] = [],
        encodedFramesOnStop: Int = 60,
        deleteOnCancel: Bool = true
    ) {
        self.framesToEmit = framesToEmit
        self.encodedFramesOnStop = encodedFramesOnStop
        self.deleteOnCancel = deleteOnCancel
    }

    func start(outputURL: URL) async throws {
        startCount += 1
        startedURL = outputURL
        try Data([0x01, 0x02]).write(to: outputURL)
        if !framesToEmit.isEmpty {
            onFrames?(framesToEmit)
        }
    }

    func stop() -> (url: URL?, encodedFrames: Int) {
        stopCount += 1
        return (startedURL, encodedFramesOnStop)
    }

    func cancel() {
        cancelCount += 1
        if deleteOnCancel, let url = startedURL {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

private final class CaptureTestAudioRecorder: VoiceAudioRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var _isRecording = false
    private var _stopCallCount = 0

    var isRecording: Bool { lock.withLock { _isRecording } }
    var stopCallCount: Int { lock.withLock { _stopCallCount } }

    func prepareToRecord() -> Bool { true }

    func record(forDuration duration: TimeInterval) -> Bool {
        lock.withLock { _isRecording = true }
        return true
    }

    func stop() {
        lock.withLock {
            _stopCallCount += 1
            _isRecording = false
        }
    }
}

private final class CaptureTestAudioRecorderFactory: VoiceAudioRecorderCreating, @unchecked Sendable {
    private let lock = NSLock()
    private var _recorders: [CaptureTestAudioRecorder] = []
    private var _urls: [URL] = []

    var recorders: [CaptureTestAudioRecorder] { lock.withLock { _recorders } }
    var urls: [URL] { lock.withLock { _urls } }

    func makeRecorder(url: URL) throws -> any VoiceAudioRecording {
        try Data([0x01]).write(to: url)
        let recorder = CaptureTestAudioRecorder()
        lock.withLock {
            _recorders.append(recorder)
            _urls.append(url)
        }
        return recorder
    }
}

private final class OutboundVoiceFrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var packets: [BitchatPacket] = []

    func record(_ packet: BitchatPacket) {
        lock.withLock {
            packets.append(packet)
        }
    }

    func voiceFramePackets() -> [BitchatPacket] {
        lock.withLock {
            packets.filter { $0.type == MessageType.voiceFrame.rawValue }
        }
    }

    #if os(iOS)
    func fileTransferPackets() -> [BitchatPacket] {
        lock.withLock {
            packets.filter { $0.type == MessageType.fileTransfer.rawValue }
        }
    }
    #endif

    func reset() {
        lock.withLock {
            packets.removeAll()
        }
    }
}

@Suite(.serialized)
@MainActor
struct VoiceCaptureSessionTests {
    private func waitUntil(
        _ condition: () -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(TestConstants.settleTimeout))
        while !condition(), ContinuousClock.now < deadline {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(condition(), sourceLocation: sourceLocation)
    }

    private func isRecording(_ state: VoiceRecordingViewModel.State) -> Bool {
        if case .recording = state { return true }
        return false
    }

    @Test func staleCaptureCallbackCannotInvalidateNewGeneration() {
        let generations = PTTCaptureGeneration()
        let old = generations.begin()
        generations.invalidate()
        let current = generations.begin()

        #expect(!generations.invalidate(ifCurrent: old))
        #expect(generations.isCurrent(current))
        #expect(generations.invalidate(ifCurrent: current))
        #expect(!generations.isCurrent(current))
    }

    @Test func coordinatorCancellationIsNotReportedAsAStartedCapture() async {
        let capture = StubPTTCapture(
            stopResult: (nil, 0),
            startError: CancellationError()
        )
        let session = PTTLiveVoiceSession(
            sendPacket: { _ in },
            capture: capture
        )

        await #expect(throws: CancellationError.self) {
            try await session.start()
        }
    }

    @Test func interruptedShortCaptureIsCanceledEvenAfterLongHold() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ptt-interrupted-test-\(UUID().uuidString).m4a")
        _ = FileManager.default.createFile(atPath: url.path, contents: Data([0x00]))
        defer { try? FileManager.default.removeItem(at: url) }

        let capture = StubPTTCapture(stopResult: (url, 1))
        var sentPackets: [Data] = []
        var now = Date()
        let session = PTTLiveVoiceSession(
            sendPacket: { sentPackets.append($0) },
            capture: capture,
            now: { now },
            burstID: Data(repeating: 0xA5, count: 8)
        )

        try await session.start()
        now = now.addingTimeInterval(2)
        let result = await session.finish()

        #expect(result == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let packet = try #require(sentPackets.last.flatMap(VoiceBurstPacket.decode))
        guard case .canceled = packet.kind else {
            Issue.record("Expected a canceled control packet for a subsecond interrupted capture")
            return
        }
    }

    @Test func droppingSessionTokenReleasesItsCoordinatorHold() async throws {
        let rawSession = CaptureLeaseSession()
        let coordinator = AudioSessionCoordinator(session: rawSession)
        var token: AudioSessionCoordinator.Token? = try await coordinator.acquire(.capture) {}
        #expect(token != nil)

        token = nil
        await coordinator.drain()

        #expect(rawSession.activationCalls == [true, false])
    }

    @Test func rejectedNewHoldAndStaleFinalizeLeaveNewerGenerationIdle() async {
        let oldSession = GatedVoiceCaptureSession()
        let newSession = GatedVoiceCaptureSession(
            startError: VoiceRecorder.RecorderError.recordingInProgress
        )
        var sessions: [GatedVoiceCaptureSession] = [oldSession, newSession]
        let viewModel = VoiceRecordingViewModel()
        viewModel.sessionProvider = { sessions.removeFirst() }

        viewModel.start(shouldShow: true)
        await waitUntil { self.isRecording(viewModel.state) }
        viewModel.finish(completion: { _, _ in })
        await waitUntil { oldSession.finishStarted }

        viewModel.start(shouldShow: true)
        await waitUntil { newSession.cancelCount == 1 && viewModel.state == .idle }
        #expect(viewModel.state == .idle)

        // The older finalize now fails after the newer press has completed.
        // It must not replace the newer generation's idle state with an alert.
        oldSession.resolveFinish(with: nil)
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(viewModel.state == .idle)
    }

    @Test func panicSynchronouslyCancelsActiveCaptureAndResetsUI() async {
        let session = GatedVoiceCaptureSession()
        let viewModel = VoiceRecordingViewModel()
        viewModel.sessionProvider = { session }

        viewModel.start(shouldShow: true)
        await waitUntil { self.isRecording(viewModel.state) }

        viewModel.panicWipe()

        #expect(session.panicCancelCount == 1)
        #expect(viewModel.state == .idle)
        #expect(!viewModel.isLiveStreaming)
    }

    @Test func panicInvalidatesARecordingAlreadyFinalizing() async throws {
        let session = GatedVoiceCaptureSession()
        let viewModel = VoiceRecordingViewModel()
        viewModel.sessionProvider = { session }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-panic-\(UUID().uuidString).m4a")
        try Data([0x01]).write(to: url)
        var delivered = false

        viewModel.start(shouldShow: true)
        await waitUntil { self.isRecording(viewModel.state) }
        viewModel.finish { _, _ in delivered = true }
        await waitUntil { session.finishStarted }

        viewModel.panicWipe()
        session.resolveFinish(with: url)
        await waitUntil {
            !FileManager.default.fileExists(atPath: url.path)
        }

        #expect(!delivered)
        #expect(viewModel.state == .idle)
    }

    @Test func holdStartTargetPreservedAcrossAsyncFinalize() async throws {
        let session = GatedVoiceCaptureSession()
        let viewModel = VoiceRecordingViewModel()
        viewModel.sessionProvider = { session }
        var now = Date()
        viewModel.now = { now }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-target-\(UUID().uuidString).m4a")
        try Data([0x01]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let alice = PeerID(str: "a1a1a1a1a1a1a1a1")
        var deliveredTarget: VoiceNoteTarget?
        var deliveredURL: URL?

        viewModel.start(shouldShow: true, target: .privateChat(alice))
        await waitUntil { self.isRecording(viewModel.state) }
        // Pass VoiceRecorder.minRecordingDuration (1 s) without a real wait.
        now = now.addingTimeInterval(2)
        viewModel.finish { receivedURL, target in
            deliveredURL = receivedURL
            deliveredTarget = target
        }
        await waitUntil { session.finishStarted }
        session.resolveFinish(with: url)
        await waitUntil { deliveredURL != nil }

        #expect(deliveredURL == url)
        #expect(deliveredTarget == .privateChat(alice))
    }

    @Test func liveSessionPanicStopsCaptureWithoutSendingControl() {
        let capture = StubPTTCapture(stopResult: (nil, 0))
        var sentPackets: [Data] = []
        let session = PTTLiveVoiceSession(
            sendPacket: { sentPackets.append($0) },
            capture: capture
        )

        session.panicCancelSynchronously()

        #expect(capture.cancelCount == 1)
        #expect(sentPackets.isEmpty)
    }

    private final class PermissionGrantedVoiceCaptureSession: VoiceCaptureSession {
        private let wrapped: VoiceCaptureSession
        private(set) var finishCompleted = false

        init(wrapping wrapped: VoiceCaptureSession) {
            self.wrapped = wrapped
        }

        var isLive: Bool { wrapped.isLive }
        var onAudioLevel: (@Sendable (Float) -> Void)? {
            get { wrapped.onAudioLevel }
            set { wrapped.onAudioLevel = newValue }
        }

        func requestPermission() async -> Bool { true }
        func start() async throws { try await wrapped.start() }
        func finish() async -> URL? {
            defer { finishCompleted = true }
            return await wrapped.finish()
        }
        func cancel() async { await wrapped.cancel() }
        func panicCancelSynchronously() { wrapped.panicCancelSynchronously() }
    }

    nonisolated private static func makeTestVoiceRecorder(
        coordinator: AudioSessionCoordinator,
        factory: CaptureTestAudioRecorderFactory,
        outputDirectory: URL,
        waitForStopPadding: (@Sendable (TimeInterval) async -> Void)? = nil
    ) -> VoiceRecorder {
        VoiceRecorder(
            sessionCoordinator: coordinator,
            recorderFactory: factory,
            permissionGranted: { true },
            paddingInterval: 0.05,
            outputDirectory: outputDirectory,
            testingHooks: VoiceRecorder.TestingHooks(waitForStopPadding: waitForStopPadding)
        )
    }

    private func makeIsolatedPanicVoiceHarness(
        onWipeMedia: @escaping () -> Void = {}
    ) -> (
        viewModel: ChatViewModel,
        uiModel: ConversationUIModel,
        appChromeModel: AppChromeModel,
        ble: BLEService,
        cleanup: () -> Void
    ) {
        let suite = "bitchat.tests.voicepanic.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        let keychain = MockKeychain()
        let identityManager = MockIdentityManager(keychain)
        let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
        let ble = BLEService(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            initializeBluetoothManagers: false
        )
        let locationManager = LocationChannelManager(storage: defaults)
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            transport: ble,
            locationManager: locationManager,
            userDefaults: defaults,
            readReceiptsDefaults: defaults,
            panicMediaWipe: onWipeMedia
        )
        let privateInboxModel = PrivateInboxModel(conversations: viewModel.conversations)
        let appChromeModel = AppChromeModel(
            chatViewModel: viewModel,
            privateInboxModel: privateInboxModel
        )
        let privateConversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: LocationChannelsModel(manager: locationManager)
        )
        let uiModel = ConversationUIModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel,
            conversations: viewModel.conversations
        )
        return (viewModel, uiModel, appChromeModel, ble, {
            ble.stopServices()
            defaults.removePersistentDomain(forName: suite)
        })
    }

    @Test func panicPreparationAbortsLivePTTBeforeSystemChannelLeave() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let outputDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-live-panic-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: outputDirectory) }

            var cancelCountAtMediaWipe = -1
            var captureRef: SpyPTTCapture?
            let harness = makeIsolatedPanicVoiceHarness {
                cancelCountAtMediaWipe = captureRef?.cancelCount ?? -1
            }
            defer { harness.cleanup() }

            let collector = OutboundVoiceFrameCollector()
            harness.ble._test_onOutboundPacket = collector.record

            let capture = SpyPTTCapture(
                framesToEmit: [Data(repeating: 0xAA, count: 130)],
                encodedFramesOnStop: 60
            )
            captureRef = capture

            var now = Date()
            let liveSession = PTTLiveVoiceSession(
                sendPacket: { packet in
                    harness.ble.sendVoiceFrameBroadcast(packet)
                },
                capture: capture,
                now: { now },
                burstID: Data(repeating: 0x3C, count: VoiceBurstPacket.burstIDSize),
                outputDirectory: outputDirectory
            )
            let vm = VoiceRecordingViewModel()
            vm.now = { now }
            vm.sessionProvider = { PermissionGrantedVoiceCaptureSession(wrapping: liveSession) }

            let systemOwner = "system-ptt-test-owner"
            vm.start(shouldShow: true, target: .publicMesh, owner: systemOwner)
            await waitUntil { self.isRecording(vm.state) }
            now = now.addingTimeInterval(2)

            await harness.ble._test_drainAllPipelines()
            collector.reset()
            var cancelCountAtLeave = -1
            var stopCountAtLeave = -1
            var stateAtLeave: VoiceRecordingViewModel.State?
            var holdOwnerAtLeave: AnyHashable?
            var delivered = false

            ContentView.prepareForPanic(
                voiceRecordingVM: vm,
                draftModel: nil,
                leaveSystemPTTChannel: {
                    cancelCountAtLeave = capture.cancelCount
                    stopCountAtLeave = capture.stopCount
                    stateAtLeave = vm.state
                    holdOwnerAtLeave = vm.holdOwner
                    vm.finish(owner: systemOwner) { _, _ in delivered = true }
                }
            )
            _ = harness.viewModel.panicClearAllData()
            for _ in 0..<20 {
                await Task.yield()
            }
            await harness.ble._test_drainAllPipelines()

            #expect(cancelCountAtLeave == 1)
            #expect(stopCountAtLeave == 0)
            #expect(stateAtLeave == .idle)
            #expect(holdOwnerAtLeave == nil)
            #expect(cancelCountAtMediaWipe == 1)
            #expect(capture.startCount == 1)
            #expect(capture.stopCount == 0)
            #expect(!delivered)
            #expect(collector.voiceFramePackets().isEmpty)
            #expect(vm.state == .idle)
            #expect(vm.holdOwner == nil)
        }
    }

    @Test func panicPreparationAbortsVoiceNoteBeforeSystemChannelLeave() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-note-panic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let session = CaptureLeaseSession()
        let coordinator = AudioSessionCoordinator(session: session)
        let factory = CaptureTestAudioRecorderFactory()
        let recorder = Self.makeTestVoiceRecorder(
            coordinator: coordinator,
            factory: factory,
            outputDirectory: directory
        )
        let captureSession = VoiceNoteCaptureSession(recorder: recorder)
        let vm = VoiceRecordingViewModel()
        vm.sessionProvider = { PermissionGrantedVoiceCaptureSession(wrapping: captureSession) }

        let systemOwner = "system-ptt-test-owner"
        vm.start(shouldShow: true, target: .publicMesh, owner: systemOwner)
        await waitUntil { self.isRecording(vm.state) && factory.recorders.count == 1 }
        let activeRecorder = try #require(factory.recorders.first)
        let captureURL = try #require(factory.urls.first)

        var stopCountAtLeave = -1
        var isRecordingAtLeave = true
        var fileExistsAtLeave = true
        var delivered = false

        ContentView.prepareForPanic(
            voiceRecordingVM: vm,
            draftModel: nil,
            leaveSystemPTTChannel: {
                stopCountAtLeave = activeRecorder.stopCallCount
                isRecordingAtLeave = activeRecorder.isRecording
                fileExistsAtLeave = FileManager.default.fileExists(atPath: captureURL.path)
                vm.finish(owner: systemOwner) { _, _ in delivered = true }
            }
        )
        await coordinator.drain()

        #expect(stopCountAtLeave == 1)
        #expect(!isRecordingAtLeave)
        #expect(!fileExistsAtLeave)
        #expect(activeRecorder.stopCallCount == 1)
        #expect(!activeRecorder.isRecording)
        #expect(!FileManager.default.fileExists(atPath: captureURL.path))
        #expect(!delivered)
        #expect(session.activationCalls == [true, false])
        #expect(vm.state == .idle)
        #expect(vm.holdOwner == nil)
    }

    @Test func panicWipeAbortsAlreadyFinalizingLiveAndVoiceNoteSessionsSynchronously() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            // 1. Live capture released right before panic wipe must still abort synchronously
            // without flushing residue or sending control packets.
            let outputDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-live-panic-pending-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: outputDirectory) }

            var cancelCountAtMediaWipe = -1
            var captureRef: SpyPTTCapture?
            let harness = makeIsolatedPanicVoiceHarness {
                cancelCountAtMediaWipe = captureRef?.cancelCount ?? -1
            }
            defer { harness.cleanup() }

            let collector = OutboundVoiceFrameCollector()
            harness.ble._test_onOutboundPacket = collector.record

            let capture = SpyPTTCapture(
                framesToEmit: [Data(repeating: 0xAA, count: 130)],
                encodedFramesOnStop: 60
            )
            captureRef = capture

            var now = Date()
            let liveSession = PTTLiveVoiceSession(
                sendPacket: { packet in
                    harness.ble.sendVoiceFrameBroadcast(packet)
                },
                capture: capture,
                now: { now },
                burstID: Data(repeating: 0x3C, count: VoiceBurstPacket.burstIDSize),
                outputDirectory: outputDirectory
            )
            let liveVM = VoiceRecordingViewModel()
            liveVM.now = { now }
            liveVM.sessionProvider = { PermissionGrantedVoiceCaptureSession(wrapping: liveSession) }

            liveVM.start(shouldShow: true, target: .publicMesh)
            await waitUntil { self.isRecording(liveVM.state) }
            now = now.addingTimeInterval(2)

            await harness.ble._test_drainAllPipelines()
            collector.reset()
            var liveDelivered = false
            liveVM.finish { _, _ in liveDelivered = true }
            liveVM.panicWipe()
            _ = harness.viewModel.panicClearAllData()
            for _ in 0..<20 {
                await Task.yield()
            }
            await harness.ble._test_drainAllPipelines()

            #expect(cancelCountAtMediaWipe == 1)
            #expect(capture.startCount == 1)
            #expect(capture.stopCount == 0)
            #expect(!liveDelivered)
            #expect(collector.voiceFramePackets().isEmpty)
            #expect(liveVM.state == .idle)
            #expect(liveVM.holdOwner == nil)

            // 2. Classic voice note suspended mid-finalize padding must stop its
            // recorder and delete its file before panicWipe() returns, then keep
            // state idle without presenting a failure alert.
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-note-panic-pending-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            let session = CaptureLeaseSession()
            let coordinator = AudioSessionCoordinator(session: session)
            let factory = CaptureTestAudioRecorderFactory()
            let paddingGate = SessionTestPaddingGate()
            let recorder = Self.makeTestVoiceRecorder(
                coordinator: coordinator,
                factory: factory,
                outputDirectory: directory
            ) { _ in
                await paddingGate.wait()
            }
            let captureSession = VoiceNoteCaptureSession(recorder: recorder)
            let wrappedNoteSession = PermissionGrantedVoiceCaptureSession(wrapping: captureSession)
            let noteVM = VoiceRecordingViewModel()
            noteVM.sessionProvider = { wrappedNoteSession }

            noteVM.start(shouldShow: true, target: .publicMesh)
            await waitUntil { self.isRecording(noteVM.state) && factory.recorders.count == 1 }
            let activeRecorder = try #require(factory.recorders.first)
            let captureURL = try #require(factory.urls.first)

            var noteDelivered = false
            noteVM.finish { _, _ in noteDelivered = true }
            await paddingGate.waitUntilEntered()
            noteVM.panicWipe()

            #expect(activeRecorder.stopCallCount == 1)
            #expect(!activeRecorder.isRecording)
            #expect(!FileManager.default.fileExists(atPath: captureURL.path))

            paddingGate.open()
            await waitUntil { wrappedNoteSession.finishCompleted }
            await coordinator.drain()

            #expect(!noteDelivered)
            #expect(activeRecorder.stopCallCount == 1)
            #expect(noteVM.state == .idle)
            #expect(noteVM.holdOwner == nil)
            #expect(session.activationCalls == [true, false])
        }
    }

    #if os(iOS)
    @Test func appChromePanicPreparationAbortsSystemPTTBeforeChannelLeave() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let outputDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-live-appchrome-panic-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: outputDirectory) }

            var cancelCountAtMediaWipe = -1
            var captureRef: SpyPTTCapture?
            let harness = makeIsolatedPanicVoiceHarness {
                cancelCountAtMediaWipe = captureRef?.cancelCount ?? -1
            }
            defer { harness.cleanup() }

            let collector = OutboundVoiceFrameCollector()
            harness.ble._test_onOutboundPacket = collector.record

            let capture = SpyPTTCapture(
                framesToEmit: [Data(repeating: 0xBB, count: 130)],
                encodedFramesOnStop: 60
            )
            captureRef = capture

            var now = Date()
            let liveSession = PTTLiveVoiceSession(
                sendPacket: { packet in
                    harness.ble.sendVoiceFrameBroadcast(packet)
                },
                capture: capture,
                now: { now },
                burstID: Data(repeating: 0x6D, count: VoiceBurstPacket.burstIDSize),
                outputDirectory: outputDirectory
            )
            let vm = VoiceRecordingViewModel()
            vm.now = { now }
            vm.sessionProvider = { PermissionGrantedVoiceCaptureSession(wrapping: liveSession) }

            let manager = SystemPTTChannelManager(isRuntimeAvailable: { true })
            ContentView.bindSystemPTTCallbacks(
                on: manager,
                voiceRecordingVM: vm,
                uiModel: harness.uiModel
            )
            let draftModel = ComposerDraftModel()
            draftModel.messageText = "secret draft"
            var cancelCountAtLeave = -1
            harness.appChromeModel.setPanicPreparation({
                ContentView.prepareForPanic(
                    voiceRecordingVM: vm,
                    draftModel: draftModel,
                    leaveSystemPTTChannel: {
                        cancelCountAtLeave = capture.cancelCount
                        manager.onSystemTransmitEnded?()
                        manager.leaveCurrentChannel()
                    }
                )
            }, id: draftModel.id)

            manager.joinChannel(
                SystemPTTChannelInfo(channelKey: "mesh.public", displayName: "Nearby (#mesh)", target: .publicMesh)
            )
            manager.onSystemTransmitBegan?(.publicMesh)
            await waitUntil { self.isRecording(vm.state) }
            now = now.addingTimeInterval(2)

            await harness.ble._test_drainAllPipelines()
            collector.reset()
            harness.appChromeModel.panicClearAllData()
            for _ in 0..<20 {
                await Task.yield()
            }
            await harness.ble._test_drainAllPipelines()

            #expect(cancelCountAtLeave == 1)
            #expect(cancelCountAtMediaWipe == 1)
            #expect(capture.startCount == 1)
            #expect(capture.stopCount == 0)
            #expect(collector.voiceFramePackets().isEmpty)
            #expect(vm.state == .idle)
            #expect(vm.holdOwner == nil)
            #expect(!manager.isActive)
            #expect(manager.activeChannel == nil)
            #expect(draftModel.messageText.isEmpty)
        }
    }

    @Test func systemPTTCallbacksDeliverLegitimateRecordingThroughDedicatedOwner() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let outputDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-live-system-ptt-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: outputDirectory) }

            let harness = makeIsolatedPanicVoiceHarness()
            defer { harness.cleanup() }

            let collector = OutboundVoiceFrameCollector()
            harness.ble._test_onOutboundPacket = collector.record

            let capture = SpyPTTCapture(
                framesToEmit: [Data(repeating: 0xAA, count: 130)],
                encodedFramesOnStop: 60
            )

            var now = Date()
            let liveSession = PTTLiveVoiceSession(
                sendPacket: { packet in
                    harness.ble.sendVoiceFrameBroadcast(packet)
                },
                capture: capture,
                now: { now },
                burstID: Data(repeating: 0x5A, count: VoiceBurstPacket.burstIDSize),
                outputDirectory: outputDirectory
            )
            let vm = VoiceRecordingViewModel()
            vm.now = { now }
            vm.sessionProvider = { PermissionGrantedVoiceCaptureSession(wrapping: liveSession) }

            let manager = SystemPTTChannelManager(isRuntimeAvailable: { true })
            ContentView.bindSystemPTTCallbacks(
                on: manager,
                voiceRecordingVM: vm,
                uiModel: harness.uiModel
            )

            manager.joinChannel(
                SystemPTTChannelInfo(channelKey: "mesh.public", displayName: "Nearby (#mesh)", target: .publicMesh)
            )
            manager.onSystemTransmitBegan?(.publicMesh)
            await waitUntil { self.isRecording(vm.state) }

            #expect(vm.holdOwner == AnyHashable(ContentView.SystemPTTOwner.channel))
            #expect(vm.isLiveStreaming)

            now = now.addingTimeInterval(2)
            manager.onSystemTransmitEnded?()
            await waitUntil { vm.state == .idle && capture.stopCount == 1 }
            await waitUntil {
                !harness.viewModel.messages.isEmpty &&
                !collector.fileTransferPackets().isEmpty &&
                collector.voiceFramePackets().contains { packet in
                    guard let decoded = VoiceBurstPacket.decode(packet.payload),
                          case .end = decoded.kind else { return false }
                    return true
                }
            }
            await harness.ble._test_drainAllPipelines()

            #expect(vm.holdOwner == nil)
            #expect(capture.startCount == 1)
            #expect(harness.viewModel.messages.contains {
                $0.content.hasPrefix(MimeType.Category.audio.messagePrefix)
            })
        }
    }

    @Test func systemPTTCallbacksAndInAppControlsCannotClobberEachOther() async {
        await SharedStateTestGate.shared.withSharedAccess {
            let harness = makeIsolatedPanicVoiceHarness()
            defer { harness.cleanup() }

            let manager = SystemPTTChannelManager(isRuntimeAvailable: { true })
            let composerOwner = UUID()

            // 1. System PTT starts with its dedicated owner; in-app and unowned controls cannot start, lock, or clobber it,
            // and both composer HUD cancel and Walkie-Talkie active-hint controls stay suppressed.
            let sessionA = GatedVoiceCaptureSession()
            let vmA = VoiceRecordingViewModel()
            vmA.sessionProvider = { sessionA }
            ContentView.bindSystemPTTCallbacks(
                on: manager,
                voiceRecordingVM: vmA,
                uiModel: harness.uiModel
            )

            // 0. Bound system PTT callback fails closed when target is nil.
            manager.onSystemTransmitBegan?(nil)
            #expect(vmA.state == .idle)
            #expect(vmA.holdOwner == nil)
            #expect(!sessionA.permissionStarted)
            #expect(!sessionA.startCalled)

            manager.onSystemTransmitBegan?(.publicMesh)
            await waitUntil { self.isRecording(vmA.state) }
            #expect(vmA.holdOwner == AnyHashable(ContentView.SystemPTTOwner.channel))
            #expect(ContentComposerView.activeCancelOwner(in: vmA, micOwnerID: composerOwner) == nil)
            #expect(WalkieTalkieSheetView.secondaryControl(for: vmA) == .foreignActiveHidden)

            vmA.start(shouldShow: true, target: .publicMesh, owner: composerOwner)
            vmA.lockRecording(owner: composerOwner)
            vmA.finish(owner: composerOwner) { _, _ in }
            vmA.cancel(owner: composerOwner)
            vmA.controlRemoved(owner: composerOwner)
            vmA.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
            vmA.lockRecording(owner: WalkieTalkieOwner.pad)
            vmA.stopLockedRecording(owner: WalkieTalkieOwner.pad) { _, _ in }
            vmA.finish(owner: WalkieTalkieOwner.pad) { _, _ in }
            vmA.cancel(owner: WalkieTalkieOwner.pad)
            vmA.controlRemoved(owner: WalkieTalkieOwner.pad)
            vmA.lockRecording()
            vmA.finish { _, _ in }
            vmA.cancel()

            #expect(self.isRecording(vmA.state))
            #expect(!vmA.isLockedRecording)
            #expect(vmA.holdOwner == AnyHashable(ContentView.SystemPTTOwner.channel))
            #expect(WalkieTalkieSheetView.secondaryControl(for: vmA) == .foreignActiveHidden)
            #expect(!sessionA.finishStarted)
            #expect(sessionA.cancelCount == 0)

            manager.onSystemTransmitEnded?()
            await waitUntil { sessionA.finishStarted }
            #expect(vmA.state == .idle)
            #expect(vmA.holdOwner == nil)

            // 2. Composer owns hold; system PTT begin/end cannot clobber it.
            let sessionB = GatedVoiceCaptureSession()
            let vmB = VoiceRecordingViewModel()
            vmB.sessionProvider = { sessionB }
            ContentView.bindSystemPTTCallbacks(
                on: manager,
                voiceRecordingVM: vmB,
                uiModel: harness.uiModel
            )

            vmB.start(shouldShow: true, target: .publicMesh, owner: composerOwner)
            await waitUntil { self.isRecording(vmB.state) }

            manager.onSystemTransmitBegan?(nil)
            manager.onSystemTransmitBegan?(.publicMesh)
            manager.onSystemTransmitEnded?()
            #expect(self.isRecording(vmB.state))
            #expect(vmB.holdOwner == AnyHashable(composerOwner))
            #expect(!sessionB.finishStarted)

            vmB.finish(owner: composerOwner) { _, _ in }
            await waitUntil { sessionB.finishStarted }
            #expect(vmB.state == .idle)

            // 3. Locked Walkie-Talkie pad hold cannot be clobbered by system PTT end.
            let sessionC = GatedVoiceCaptureSession()
            let vmC = VoiceRecordingViewModel()
            vmC.sessionProvider = { sessionC }
            ContentView.bindSystemPTTCallbacks(
                on: manager,
                voiceRecordingVM: vmC,
                uiModel: harness.uiModel
            )

            vmC.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
            await waitUntil { self.isRecording(vmC.state) }
            vmC.lockRecording(owner: WalkieTalkieOwner.pad)

            manager.onSystemTransmitBegan?(.publicMesh)
            manager.onSystemTransmitEnded?()
            #expect(self.isRecording(vmC.state))
            #expect(vmC.isLockedRecording)
            #expect(vmC.holdOwner == AnyHashable(WalkieTalkieOwner.pad))
            #expect(!sessionC.finishStarted)

            vmC.cancel(owner: WalkieTalkieOwner.pad)
            await waitUntil { sessionC.cancelCount == 1 }
            #expect(vmC.state == .idle)
        }
    }
    #endif

    @Test func holdOwnerIsolationPreventsCrossControlClobberInBothDirections() async {
        let composerOwner = UUID()
        let walkieOwner = UUID()

        // Direction 1: composer owns hold; nil and foreign owners cannot start, lock, or clobber it.
        let sessionA = GatedVoiceCaptureSession()
        let vmA = VoiceRecordingViewModel()
        vmA.sessionProvider = { sessionA }
        #expect(WalkieTalkieSheetView.secondaryControl(for: vmA) == .idleHint)
        vmA.start(shouldShow: true, target: .publicMesh, owner: composerOwner)
        await waitUntil { self.isRecording(vmA.state) }
        #expect(WalkieTalkieSheetView.secondaryControl(for: vmA) == .foreignActiveHidden)

        vmA.start(shouldShow: true, target: .publicMesh, owner: walkieOwner)
        vmA.start(shouldShow: true, target: .publicMesh)
        vmA.lockRecording()
        vmA.lockRecording(owner: walkieOwner)
        #expect(!vmA.isLockedRecording)

        vmA.finish { _, _ in }
        vmA.cancel()
        vmA.stopLockedRecording { _, _ in }
        vmA.finish(owner: walkieOwner) { _, _ in }
        vmA.cancel(owner: walkieOwner)
        vmA.stopLockedRecording(owner: walkieOwner) { _, _ in }
        vmA.controlRemoved(owner: walkieOwner)
        #expect(self.isRecording(vmA.state))
        #expect(vmA.holdOwner == AnyHashable(composerOwner))
        #expect(!sessionA.finishStarted)
        #expect(sessionA.cancelCount == 0)

        vmA.lockRecording(owner: composerOwner)
        #expect(vmA.isLockedRecording)

        vmA.finish(owner: composerOwner) { _, _ in }
        await waitUntil { sessionA.finishStarted }
        #expect(vmA.state == .idle)
        #expect(vmA.holdOwner == nil)
        #expect(!vmA.isLockedRecording)

        // Direction 2: unowned hold (owner: nil); non-nil owner cannot start, lock, or clobber it.
        let sessionB = GatedVoiceCaptureSession()
        let vmB = VoiceRecordingViewModel()
        vmB.sessionProvider = { sessionB }
        vmB.start(shouldShow: true, target: .publicMesh)
        await waitUntil { self.isRecording(vmB.state) }
        #expect(WalkieTalkieSheetView.secondaryControl(for: vmB) == .foreignActiveHidden)

        vmB.start(shouldShow: true, target: .publicMesh, owner: walkieOwner)
        vmB.lockRecording(owner: walkieOwner)
        #expect(!vmB.isLockedRecording)

        vmB.finish(owner: walkieOwner) { _, _ in }
        vmB.cancel(owner: walkieOwner)
        vmB.stopLockedRecording(owner: walkieOwner) { _, _ in }
        vmB.controlRemoved(owner: walkieOwner)
        #expect(self.isRecording(vmB.state))
        #expect(vmB.holdOwner == nil)
        #expect(!sessionB.finishStarted)
        #expect(sessionB.cancelCount == 0)

        vmB.lockRecording()
        #expect(vmB.isLockedRecording)
        vmB.stopLockedRecording { _, _ in }
        await waitUntil { sessionB.finishStarted }
        #expect(vmB.state == .idle)
        #expect(!vmB.isLockedRecording)
    }

    @Test func walkieTalkieLockedHoldSurvivesRemountAndCanCancelFromComposerHUD() async throws {
        let composerOwner = UUID()

        // 1. Locked Walkie-Talkie hold survives unmount/remount and can be canceled from the composer HUD.
        let sessionA = GatedVoiceCaptureSession()
        let vm = VoiceRecordingViewModel()
        vm.sessionProvider = { sessionA }

        var activePadHoldGeneration: UInt64?
        vm.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
        activePadHoldGeneration = vm.isOwned(by: WalkieTalkieOwner.pad) ? vm.holdGeneration : nil
        await waitUntil { self.isRecording(vm.state) }
        #expect(WalkieTalkieSheetView.secondaryControl(for: vm) == .activeGestureHint)

        vm.lockRecording(owner: composerOwner)
        #expect(!vm.isLockedRecording)
        vm.lockRecording(owner: WalkieTalkieOwner.pad)
        #expect(vm.isLockedRecording)
        #expect(WalkieTalkieSheetView.secondaryControl(for: vm) == .lockedCancel)

        // Sheet dismiss / Duo unfold / cockpit switch runs onDisappear while locked: hold must persist.
        WalkieTalkieSheetView.handlePadDisappear(
            voiceRecordingVM: vm,
            activePadHoldGeneration: &activePadHoldGeneration
        )
        #expect(activePadHoldGeneration == nil)
        #expect(self.isRecording(vm.state))
        #expect(vm.isLockedRecording)
        #expect(vm.isOwned(by: WalkieTalkieOwner.pad))
        #expect(WalkieTalkieSheetView.secondaryControl(for: vm) == .lockedCancel)

        // Unrelated composer mic gestures or unowned callers cannot stop or cancel the locked hold directly.
        vm.stopLockedRecording(owner: composerOwner) { _, _ in }
        vm.finish(owner: composerOwner) { _, _ in }
        vm.cancel(owner: composerOwner)
        vm.stopLockedRecording { _, _ in }
        vm.finish { _, _ in }
        vm.cancel()
        #expect(self.isRecording(vm.state))
        #expect(vm.isLockedRecording)
        #expect(vm.isOwned(by: WalkieTalkieOwner.pad))
        #expect(!sessionA.finishStarted)
        #expect(sessionA.cancelCount == 0)

        let cancelOwner = try #require(ContentComposerView.activeCancelOwner(in: vm, micOwnerID: composerOwner))
        #expect(cancelOwner == AnyHashable(WalkieTalkieOwner.pad))

        vm.cancel(owner: cancelOwner)
        await waitUntil { sessionA.cancelCount == 1 }
        #expect(vm.state == .idle)
        #expect(!vm.isLockedRecording)
        #expect(vm.holdOwner == nil)
        #expect(WalkieTalkieSheetView.secondaryControl(for: vm) == .idleHint)

        // 2. Re-mounted Walkie-Talkie view can stop and deliver a previously locked hold.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("walkie-remount-send-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let noteURL = directory.appendingPathComponent("locked-note.m4a")
        try Data([0x01, 0x02]).write(to: noteURL)

        var now = Date()
        let sessionB = GatedVoiceCaptureSession()
        let sendVM = VoiceRecordingViewModel()
        sendVM.now = { now }
        sendVM.sessionProvider = { sessionB }

        var sendPadHoldGeneration: UInt64?
        sendVM.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
        sendPadHoldGeneration = sendVM.isOwned(by: WalkieTalkieOwner.pad) ? sendVM.holdGeneration : nil
        await waitUntil { self.isRecording(sendVM.state) }
        sendVM.lockRecording(owner: WalkieTalkieOwner.pad)

        WalkieTalkieSheetView.handlePadDisappear(
            voiceRecordingVM: sendVM,
            activePadHoldGeneration: &sendPadHoldGeneration
        )
        #expect(sendVM.isOwned(by: WalkieTalkieOwner.pad))

        now = now.addingTimeInterval(2)
        var deliveredURL: URL?
        var deliveredTarget: VoiceNoteTarget?
        sendVM.stopLockedRecording(owner: WalkieTalkieOwner.pad) { url, target in
            deliveredURL = url
            deliveredTarget = target
        }
        await waitUntil { sessionB.finishStarted }
        sessionB.resolveFinish(with: noteURL)
        await waitUntil { deliveredURL != nil }

        #expect(deliveredURL == noteURL)
        #expect(deliveredTarget == .publicMesh)
        #expect(sendVM.state == .idle)
        #expect(!sendVM.isLockedRecording)
        #expect(sendVM.holdOwner == nil)
    }

    @Test func holdIsolationHoldsAcrossPermissionAndPreparingPhasesAndDismissalCancelsPendingPermission() async {
        let composerOwner = UUID()
        let foreignOwner = UUID()

        // 1. Cross-control isolation holds throughout .requestingPermission and .preparing.
        let sessionA = GatedVoiceCaptureSession(gatePermission: true, gateStart: true)
        let vm = VoiceRecordingViewModel()
        vm.sessionProvider = { sessionA }

        vm.start(shouldShow: true, target: .publicMesh, owner: composerOwner)
        await waitUntil { sessionA.permissionStarted }
        #expect(vm.state == .requestingPermission)

        vm.start(shouldShow: true, target: .publicMesh, owner: foreignOwner)
        vm.lockRecording(owner: foreignOwner)
        vm.finish(owner: foreignOwner) { _, _ in }
        vm.cancel(owner: foreignOwner)
        vm.controlRemoved(owner: foreignOwner)
        vm.finish { _, _ in }
        vm.cancel()
        #expect(vm.state == .requestingPermission)
        #expect(vm.isOwned(by: composerOwner))

        sessionA.resolvePermission(true)
        await waitUntil { sessionA.startCalled }
        #expect(vm.state == .preparing)

        vm.start(shouldShow: true, target: .publicMesh, owner: foreignOwner)
        vm.lockRecording(owner: foreignOwner)
        vm.finish(owner: foreignOwner) { _, _ in }
        vm.cancel(owner: foreignOwner)
        vm.controlRemoved(owner: foreignOwner)
        vm.finish { _, _ in }
        vm.cancel()
        #expect(vm.state == .preparing)
        #expect(vm.isOwned(by: composerOwner))

        sessionA.resolveStart()
        await waitUntil { self.isRecording(vm.state) }
        vm.cancel(owner: composerOwner)
        await waitUntil { sessionA.cancelCount == 1 }
        #expect(vm.state == .idle)

        // 2. Dismissing WalkieTalkieSheetView during .requestingPermission cancels the pending hold.
        let sessionB = GatedVoiceCaptureSession(gatePermission: true)
        let padVM = VoiceRecordingViewModel()
        padVM.sessionProvider = { sessionB }

        padVM.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
        var activePadHoldGeneration: UInt64? = padVM.isOwned(by: WalkieTalkieOwner.pad)
            ? padVM.holdGeneration
            : nil
        await waitUntil { sessionB.permissionStarted }
        #expect(padVM.state == .requestingPermission)

        WalkieTalkieSheetView.handlePadDisappear(
            voiceRecordingVM: padVM,
            activePadHoldGeneration: &activePadHoldGeneration
        )
        #expect(activePadHoldGeneration == nil)
        #expect(padVM.state == .idle)
        #expect(padVM.holdOwner == nil)

        sessionB.resolvePermission(true)
        for _ in 0..<20 {
            await Task.yield()
        }
        #expect(!sessionB.startCalled)
        #expect(padVM.state == .idle)
        #expect(padVM.holdOwner == nil)

        // 3. Dismissing a separate idle WalkieTalkieSheetView (activePadHoldGeneration == nil) cannot cancel an active pad hold.
        let sessionC = GatedVoiceCaptureSession()
        padVM.sessionProvider = { sessionC }
        padVM.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
        await waitUntil { self.isRecording(padVM.state) }

        var idleUnmountedPadGeneration: UInt64?
        WalkieTalkieSheetView.handlePadDisappear(
            voiceRecordingVM: padVM,
            activePadHoldGeneration: &idleUnmountedPadGeneration
        )
        #expect(self.isRecording(padVM.state))
        #expect(padVM.isOwned(by: WalkieTalkieOwner.pad))

        padVM.cancel(owner: WalkieTalkieOwner.pad)
        await waitUntil { sessionC.cancelCount == 1 }
        #expect(padVM.state == .idle)

        // 4. Stale activePadHoldGeneration after a permission-denied / cancelled gesture cannot clobber a newer remounted pad hold.
        let sessionD = GatedVoiceCaptureSession(gatePermission: true)
        padVM.sessionProvider = { sessionD }
        padVM.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
        var staleSheetGeneration: UInt64? = padVM.isOwned(by: WalkieTalkieOwner.pad)
            ? padVM.holdGeneration
            : nil
        await waitUntil { sessionD.permissionStarted }
        sessionD.resolvePermission(false)
        await waitUntil { padVM.state == .permissionDenied }
        padVM.showAlert = false
        #expect(padVM.state == .idle)
        #expect(padVM.holdOwner == nil)

        let sessionE = GatedVoiceCaptureSession()
        padVM.sessionProvider = { sessionE }
        padVM.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
        await waitUntil { self.isRecording(padVM.state) }

        WalkieTalkieSheetView.handlePadDisappear(
            voiceRecordingVM: padVM,
            activePadHoldGeneration: &staleSheetGeneration
        )
        #expect(staleSheetGeneration == nil)
        #expect(self.isRecording(padVM.state))
        #expect(padVM.isOwned(by: WalkieTalkieOwner.pad))
        #expect(sessionE.cancelCount == 0)

        padVM.cancel(owner: WalkieTalkieOwner.pad)
        await waitUntil { sessionE.cancelCount == 1 }
        #expect(padVM.state == .idle)

        // 5. Locking while suspended in .preparing resets isLockedRecording if start() fails.
        let sessionF = GatedVoiceCaptureSession(
            startError: VoiceRecorder.RecorderError.recordingInProgress,
            gateStart: true
        )
        padVM.sessionProvider = { sessionF }
        padVM.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
        await waitUntil { sessionF.startCalled }
        #expect(padVM.state == .preparing)

        padVM.lockRecording(owner: WalkieTalkieOwner.pad)
        #expect(padVM.isLockedRecording)

        sessionF.resolveStart()
        await waitUntil { padVM.state == .idle }
        #expect(!padVM.isLockedRecording)
        #expect(padVM.holdOwner == nil)
    }

    @Test("clearPersistedPrivateHistory cancels locked and finalizing voice recordings without clearing drafts or System PTT channels")
    func clearPersistedPrivateHistoryAbortsLockedAndFinalizingVoiceRecordings() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let mediaRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-local-wipe-active-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: mediaRoot) }

            let fileStore = BLEIncomingFileStore(
                baseDirectory: mediaRoot,
                persistenceEnabledProvider: { true }
            )
            let outgoingVoiceDir = try BLEIncomingFileStore.createMediaDirectoryTree(
                in: mediaRoot,
                subdirectory: "voicenotes/outgoing"
            )
            let harness = makeIsolatedPanicVoiceHarness()
            defer { harness.cleanup() }

            let draftModel = ComposerDraftModel()
            draftModel.replaceText("keep my draft")

            let vm = VoiceRecordingViewModel()
            harness.appChromeModel.setLocalMediaWipePreparation({ [weak vm] in
                ContentView.prepareForLocalMediaWipe(voiceRecordingVM: vm)
            }, id: draftModel.id)
            defer { harness.appChromeModel.setLocalMediaWipePreparation(nil, id: draftModel.id) }

            // Unregistering a second window must leave the first window's hook intact.
            let secondWindowID = UUID()
            harness.appChromeModel.setLocalMediaWipePreparation({}, id: secondWindowID)
            harness.appChromeModel.setLocalMediaWipePreparation(nil, id: secondWindowID)

            try await LocalBLEMediaTestScope.$storeOverride.withValue(fileStore) {
                // 1. Locked walkie recording stays active until local media wipe cancels it.
                let lockedSession = CaptureLeaseSession()
                let lockedCoordinator = AudioSessionCoordinator(session: lockedSession)
                let lockedFactory = CaptureTestAudioRecorderFactory()
                let lockedRecorder = Self.makeTestVoiceRecorder(
                    coordinator: lockedCoordinator,
                    factory: lockedFactory,
                    outputDirectory: outgoingVoiceDir
                )
                let lockedCapture = VoiceNoteCaptureSession(recorder: lockedRecorder)
                vm.sessionProvider = { PermissionGrantedVoiceCaptureSession(wrapping: lockedCapture) }

                vm.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
                #expect(await TestHelpers.waitUntil({
                    self.isRecording(vm.state) && lockedFactory.recorders.count == 1
                }))
                vm.lockRecording(owner: WalkieTalkieOwner.pad)
                #expect(vm.isLockedRecording)
                let activeRecorder = try #require(lockedFactory.recorders.first)
                let lockedURL = try #require(lockedFactory.urls.first)
                #expect(FileManager.default.fileExists(atPath: lockedURL.path))

                #if os(iOS)
                let everydayPTTChannel = SystemPTTChannelInfo(
                    channelKey: "mesh.public",
                    displayName: "Nearby (#mesh)",
                    target: .publicMesh
                )
                SystemPTTChannelManager.shared.joinChannel(everydayPTTChannel)
                defer { SystemPTTChannelManager.shared.leaveCurrentChannel() }
                #expect(SystemPTTChannelManager.shared.isActive)
                #expect(SystemPTTChannelManager.shared.activeChannel == everydayPTTChannel)
                #endif

                harness.appChromeModel.clearPersistedPrivateHistory()
                #if os(iOS)
                #expect(SystemPTTChannelManager.shared.isActive)
                #expect(SystemPTTChannelManager.shared.activeChannel == everydayPTTChannel)
                SystemPTTChannelManager.shared.leaveCurrentChannel()
                #endif
                await lockedCoordinator.drain()

                #expect(activeRecorder.stopCallCount == 1)
                #expect(!activeRecorder.isRecording)
                #expect(!FileManager.default.fileExists(atPath: lockedURL.path))
                #expect(vm.state == .idle)
                #expect(!vm.isLockedRecording)
                #expect(vm.holdOwner == nil)
                #expect(lockedSession.activationCalls == [true, false])
                #expect(draftModel.messageText == "keep my draft")

                // 2. Finalizing session in pendingShutdownSessions is also aborted before wipe.
                let paddingGate = SessionTestPaddingGate()
                defer { paddingGate.open() }
                let finalizeSession = CaptureLeaseSession()
                let finalizeCoordinator = AudioSessionCoordinator(session: finalizeSession)
                let finalizeFactory = CaptureTestAudioRecorderFactory()
                let finalizeRecorder = Self.makeTestVoiceRecorder(
                    coordinator: finalizeCoordinator,
                    factory: finalizeFactory,
                    outputDirectory: outgoingVoiceDir,
                    waitForStopPadding: { _ in await paddingGate.wait() }
                )
                let finalizeCapture = VoiceNoteCaptureSession(recorder: finalizeRecorder)
                vm.sessionProvider = { PermissionGrantedVoiceCaptureSession(wrapping: finalizeCapture) }

                var now = Date()
                vm.now = { now }
                vm.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
                #expect(await TestHelpers.waitUntil({
                    self.isRecording(vm.state) && finalizeFactory.recorders.count == 1
                }))
                let finalizingRecorder = try #require(finalizeFactory.recorders.first)
                let finalizingURL = try #require(finalizeFactory.urls.first)
                now = now.addingTimeInterval(2)

                var delivered = false
                vm.finish(owner: WalkieTalkieOwner.pad) { _, _ in delivered = true }
                await paddingGate.waitUntilEntered()

                harness.viewModel.clearPersistedPrivateHistory()
                paddingGate.open()
                await finalizeCoordinator.drain()

                #expect(finalizingRecorder.stopCallCount == 1)
                #expect(!finalizingRecorder.isRecording)
                #expect(!FileManager.default.fileExists(atPath: finalizingURL.path))
                #expect(!delivered)
                #expect(finalizeSession.activationCalls == [true, false])
                let remaining = (try? FileManager.default.contentsOfDirectory(
                    at: outgoingVoiceDir,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )) ?? []
                #expect(remaining.isEmpty)
            }
        }
    }

    @Test("The background media purge stops a locked voice recording before it deletes the file")
    func backgroundMediaPurgeStopsLockedVoiceRecording() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let mediaRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-background-purge-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: mediaRoot) }
            let fileStore = BLEIncomingFileStore(
                baseDirectory: mediaRoot,
                persistenceEnabledProvider: { false }
            )
            let outgoingVoiceDir = try BLEIncomingFileStore.createMediaDirectoryTree(
                in: mediaRoot,
                subdirectory: "voicenotes/outgoing"
            )
            let harness = makeIsolatedPanicVoiceHarness()
            defer { harness.cleanup() }

            let coordinator = AudioSessionCoordinator(session: CaptureLeaseSession())
            let factory = CaptureTestAudioRecorderFactory()
            let capture = VoiceNoteCaptureSession(recorder: Self.makeTestVoiceRecorder(
                coordinator: coordinator,
                factory: factory,
                outputDirectory: outgoingVoiceDir
            ))
            let vm = VoiceRecordingViewModel()
            vm.sessionProvider = { PermissionGrantedVoiceCaptureSession(wrapping: capture) }
            let windowID = UUID()
            harness.appChromeModel.setLocalMediaWipePreparation({ [weak vm] in
                ContentView.prepareForLocalMediaWipe(voiceRecordingVM: vm)
            }, id: windowID)
            defer { harness.appChromeModel.setLocalMediaWipePreparation(nil, id: windowID) }

            try await LocalBLEMediaTestScope.$storeOverride.withValue(fileStore) {
                vm.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
                #expect(await TestHelpers.waitUntil({
                    self.isRecording(vm.state) && factory.recorders.count == 1
                }))
                vm.lockRecording(owner: WalkieTalkieOwner.pad)
                let recorder = try #require(factory.recorders.first)
                let recordingURL = try #require(factory.urls.first)

                harness.viewModel.purgeLocalMediaForBackground()
                await coordinator.drain()

                #expect(!FileManager.default.fileExists(atPath: recordingURL.path))
                #expect(!recorder.isRecording)
                #expect(vm.state == .idle)
            }
        }
    }

    @Test("clearPersistedPrivateHistory cancels suspended capture acquires in VoiceRecorder and PTTCaptureEngine")
    func clearPersistedPrivateHistoryCancelsSuspendedAcquireCaptures() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let mediaRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-local-wipe-suspended-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: mediaRoot) }

            let fileStore = BLEIncomingFileStore(
                baseDirectory: mediaRoot,
                persistenceEnabledProvider: { true }
            )
            let outgoingVoiceDir = try BLEIncomingFileStore.createMediaDirectoryTree(
                in: mediaRoot,
                subdirectory: "voicenotes/outgoing"
            )
            let harness = makeIsolatedPanicVoiceHarness()
            defer { harness.cleanup() }

            let vm = VoiceRecordingViewModel()
            let windowID = UUID()
            harness.appChromeModel.setLocalMediaWipePreparation({ [weak vm] in
                ContentView.prepareForLocalMediaWipe(voiceRecordingVM: vm)
            }, id: windowID)
            defer { harness.appChromeModel.setLocalMediaWipePreparation(nil, id: windowID) }

            await LocalBLEMediaTestScope.$storeOverride.withValue(fileStore) {
                // 1. VoiceRecorder.startRecording suspended in AudioSessionCoordinator.acquire(.capture).
                let voiceSession = CaptureLeaseSession(gateFirstActivation: true)
                defer { voiceSession.resumeActivation() }
                let voiceCoordinator = AudioSessionCoordinator(session: voiceSession)
                let voiceFactory = CaptureTestAudioRecorderFactory()
                let voiceRecorder = Self.makeTestVoiceRecorder(
                    coordinator: voiceCoordinator,
                    factory: voiceFactory,
                    outputDirectory: outgoingVoiceDir
                )
                let voiceCapture = VoiceNoteCaptureSession(recorder: voiceRecorder)
                vm.sessionProvider = { PermissionGrantedVoiceCaptureSession(wrapping: voiceCapture) }

                vm.start(shouldShow: true, target: .publicMesh, owner: ContentView.SystemPTTOwner.channel)
                await voiceSession.waitUntilActivationBegan()
                #expect(vm.state == .preparing)

                harness.appChromeModel.clearPersistedPrivateHistory()
                #expect(vm.state == .idle)
                #expect(vm.holdOwner == nil)

                voiceSession.resumeActivation()
                await voiceCoordinator.drain()
                #expect(await TestHelpers.waitUntil({
                    voiceSession.activationCalls == [true, false]
                }))
                #expect(voiceFactory.recorders.isEmpty)
                let filesAfterVoice = (try? FileManager.default.contentsOfDirectory(
                    at: outgoingVoiceDir,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )) ?? []
                #expect(filesAfterVoice.isEmpty)

                // 2. PTTCaptureEngine.start suspended in AudioSessionCoordinator.acquire(.capture).
                let pttSession = CaptureLeaseSession(gateFirstActivation: true)
                defer { pttSession.resumeActivation() }
                let pttCoordinator = AudioSessionCoordinator(session: pttSession)
                let pttEngine = PTTCaptureEngine(coordinator: pttCoordinator)
                let pttCapture = PTTLiveVoiceSession(
                    sendPacket: { _ in },
                    capture: pttEngine,
                    burstID: Data(repeating: 0x4E, count: VoiceBurstPacket.burstIDSize),
                    outputDirectory: outgoingVoiceDir
                )
                vm.sessionProvider = { PermissionGrantedVoiceCaptureSession(wrapping: pttCapture) }

                vm.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
                await pttSession.waitUntilActivationBegan()
                #expect(vm.state == .preparing)

                harness.appChromeModel.clearPersistedPrivateHistory()
                #expect(vm.state == .idle)
                #expect(vm.holdOwner == nil)

                pttSession.resumeActivation()
                await pttCoordinator.drain()
                #expect(await TestHelpers.waitUntil({
                    pttSession.activationCalls == [true, false]
                }))
                let filesAfterPTT = (try? FileManager.default.contentsOfDirectory(
                    at: outgoingVoiceDir,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )) ?? []
                #expect(filesAfterPTT.isEmpty)
            }
        }
    }
}
