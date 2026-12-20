import BitLogger
import Foundation
import AVFoundation

/// The small surface of `AVAudioRecorder` that `VoiceRecorder` owns. Keeping
/// it behind a protocol lets lifecycle races be tested without opening the
/// microphone on the test host.
protocol VoiceAudioRecording: AnyObject {
    var isRecording: Bool { get }
    func prepareToRecord() -> Bool
    func record(forDuration duration: TimeInterval) -> Bool
    func stop()
}

extension AVAudioRecorder: VoiceAudioRecording {}

protocol VoiceAudioRecorderCreating {
    func makeRecorder(url: URL) throws -> any VoiceAudioRecording
}

private struct SystemVoiceAudioRecorderFactory: VoiceAudioRecorderCreating {
    func makeRecorder(url: URL) throws -> any VoiceAudioRecording {
        try AVAudioRecorder(url: url, settings: PTTAudioFormat.voiceNoteFileSettings)
    }
}

/// Manages audio capture for mesh voice notes with predictable encoding settings.
actor VoiceRecorder {
    enum RecorderError: Error, Equatable {
        case microphoneAccessDenied
        case recordingInProgress
        case failedToStartRecording
    }

    static let shared = VoiceRecorder()

    static let minRecordingDuration: TimeInterval = 1

    /// Identity of one press/hold. Every lifecycle mutation must present the
    /// same owner that started the recorder, so a stale finish or cancel from
    /// another hold cannot stop or delete the current recording.
    final class RecordingOwner: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func markCancelled() {
            lock.withLock { cancelled = true }
        }
    }

    /// Test-only scheduling seams for lifecycle boundaries that otherwise rely
    /// on wall-clock sleeps. Production uses the real padding delay.
    struct TestingHooks: Sendable {
        let waitForStopPadding: (@Sendable (TimeInterval) async -> Void)?

        init(waitForStopPadding: (@Sendable (TimeInterval) async -> Void)? = nil) {
            self.waitForStopPadding = waitForStopPadding
        }
    }

    private let sessionCoordinator: AudioSessionCoordinator
    private let recorderFactory: any VoiceAudioRecorderCreating
    private let permissionGranted: () -> Bool
    private let paddingInterval: TimeInterval
    private let maxRecordingDuration: TimeInterval
    private let outputDirectory: URL?
    private let testingHooks: TestingHooks
    private let now: @Sendable () -> Date

    private var recorder: (any VoiceAudioRecording)?
    private var currentURL: URL?
    private var sessionToken: AudioSessionCoordinator.Token?
    private var activeOwner: RecordingOwner?
    private var activeInterruptionHandler: (@Sendable () -> Void)?
    /// True only while `startRecording()` is suspended in session acquire.
    /// A second start is rejected instead of superseding the first one.
    private var startInFlight = false

    init(
        sessionCoordinator: AudioSessionCoordinator = .shared,
        recorderFactory: any VoiceAudioRecorderCreating = SystemVoiceAudioRecorderFactory(),
        permissionGranted: (() -> Bool)? = nil,
        paddingInterval: TimeInterval = 0,
        maxRecordingDuration: TimeInterval = 120,
        outputDirectory: URL? = nil,
        testingHooks: TestingHooks = TestingHooks(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.sessionCoordinator = sessionCoordinator
        self.recorderFactory = recorderFactory
        self.permissionGranted = permissionGranted ?? Self.hasSystemPermission
        self.paddingInterval = paddingInterval
        self.maxRecordingDuration = maxRecordingDuration
        self.outputDirectory = outputDirectory
        self.testingHooks = testingHooks
        self.now = now
    }

    // MARK: - Permissions

    nonisolated
    func requestPermission() async -> Bool {
        #if os(iOS)
        return await AVAudioApplication.requestRecordPermission()
        #elseif os(macOS)
        return await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
        #else
        return true
        #endif
    }

    // MARK: - Recording Lifecycle

    @discardableResult
    func startRecording(
        owner: RecordingOwner,
        onInterrupted: (@Sendable () -> Void)? = nil
    ) async throws -> URL {
        guard !owner.isCancelled else {
            throw CancellationError()
        }

        if activeOwner != nil {
            throw RecorderError.recordingInProgress
        }

        guard permissionGranted() else {
            throw RecorderError.microphoneAccessDenied
        }

        activeOwner = owner
        activeInterruptionHandler = onInterrupted
        startInFlight = true

        // The acquire suspends while the blocking session IPC runs on the
        // coordinator's queue (never this actor's thread or main).
        let token: AudioSessionCoordinator.Token
        do {
            token = try await sessionCoordinator.acquire(.capture) { [weak self] in
                Task { await self?.handleSessionInterruption(for: owner) }
            }
        } catch {
            guard activeOwner === owner else {
                throw CancellationError()
            }
            startInFlight = false
            activeOwner = nil
            activeInterruptionHandler = nil
            throw error
        }

        // Actor reentrancy: release/cancel may have ended this hold while the
        // blocking session activation was still in progress.
        guard activeOwner === owner, startInFlight, !owner.isCancelled else {
            if activeOwner === owner {
                activeOwner = nil
                activeInterruptionHandler = nil
                startInFlight = false
            }
            sessionCoordinator.release(token)
            throw CancellationError()
        }
        startInFlight = false
        sessionToken = token

        var outputURL: URL?
        do {
            let newURL = try makeOutputURL()
            outputURL = newURL
            let audioRecorder = try recorderFactory.makeRecorder(url: newURL)
            guard audioRecorder.prepareToRecord() else {
                throw RecorderError.failedToStartRecording
            }
            guard audioRecorder.record(forDuration: maxRecordingDuration) else {
                throw RecorderError.failedToStartRecording
            }
            BLEIncomingFileStore.applyMediaProtectionAndBackupExclusion(to: newURL)

            recorder = audioRecorder
            currentURL = newURL
            return newURL
        } catch {
            releaseSessionToken()
            recorder = nil
            currentURL = nil
            activeOwner = nil
            activeInterruptionHandler = nil
            if let outputURL {
                try? FileManager.default.removeItem(at: outputURL)
            }
            throw error
        }
    }

    func stopRecording(owner: RecordingOwner) async -> URL? {
        guard activeOwner === owner else { return nil }

        // `finish()` can race a still-suspended start on a direct caller even
        // though the UI normally routes quick releases through cancel().
        if startInFlight {
            activeOwner = nil
            activeInterruptionHandler = nil
            startInFlight = false
            return nil
        }

        guard let activeRecorder = recorder else {
            let sessionURL = currentURL
            releaseSessionToken()
            currentURL = nil
            activeOwner = nil
            activeInterruptionHandler = nil
            return sessionURL
        }

        let sessionURL = currentURL

        if activeRecorder.isRecording, paddingInterval > 0 {
            if let waitForStopPadding = testingHooks.waitForStopPadding {
                await waitForStopPadding(paddingInterval)
            } else {
                try? await Task.sleep(nanoseconds: UInt64(paddingInterval * 1_000_000_000))
            }
        }

        // Cancellation or interruption may have run during the padding sleep.
        // Only the recorder whose stop began here may be finalized by it.
        guard activeOwner === owner,
              let recorder = self.recorder,
              recorder === activeRecorder
        else { return nil }

        if activeRecorder.isRecording {
            activeRecorder.stop()
        }
        if let sessionURL {
            BLEIncomingFileStore.applyMediaProtectionAndBackupExclusion(to: sessionURL)
        }
        releaseSessionToken()
        self.recorder = nil
        currentURL = nil
        activeOwner = nil
        activeInterruptionHandler = nil

        return sessionURL
    }

    func cancelRecording(owner: RecordingOwner) async {
        guard activeOwner === owner else { return }

        // Invalidate ownership before cleanup. An actor-reentrant start whose
        // session acquire resumes later will observe the mismatch and release
        // its token without opening the microphone.
        activeOwner = nil
        activeInterruptionHandler = nil
        startInFlight = false
        if let recorder, recorder.isRecording {
            recorder.stop()
        }
        releaseSessionToken()
        if let currentURL {
            try? FileManager.default.removeItem(at: currentURL)
        }
        recorder = nil
        currentURL = nil
    }

    /// Panic is a synchronous security boundary: the caller wants the
    /// microphone, audio-session lease, and partial file closed before rotating
    /// identities or deleting the media tree, but must never deadlock the main
    /// thread if AVFoundation blocks waiting for main. Use a detached task and
    /// a bounded wait so panic wipe always proceeds.
    nonisolated
    func panicCancelSynchronously(owner: RecordingOwner) {
        owner.markCancelled()
        let finished = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await self.cancelRecording(owner: owner)
            finished.signal()
        }
        if finished.wait(timeout: .now() + .seconds(2)) == .timedOut {
            SecureLogger.warning(
                "VoiceRecorder: panicCancelSynchronously timed out after 2s; proceeding with panic wipe",
                category: .security
            )
        }
    }

    /// The audio session was interrupted (call, Siri) or reconfigured: stop
    /// the recorder but keep `recorder`/`currentURL` so the caller's pending
    /// `stopRecording()` still returns the partial note.
    private func handleSessionInterruption(for owner: RecordingOwner) async {
        // A callback captured for a released token must never stop a newer
        // recording. Conversely, an interruption delivered while acquire is
        // still suspended invalidates that acquire before it can open the mic.
        guard activeOwner === owner else { return }
        let interruptionHandler = activeInterruptionHandler
        activeInterruptionHandler = nil
        if startInFlight {
            activeOwner = nil
            startInFlight = false
            return
        }
        startInFlight = false
        if let recorder, recorder.isRecording {
            recorder.stop()
        }
        releaseSessionToken()
        interruptionHandler?()
    }

    // MARK: - Helpers

    private static func hasSystemPermission() -> Bool {
        #if os(iOS)
        AVAudioApplication.shared.recordPermission == .granted
        #elseif os(macOS)
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        #else
        true
        #endif
    }

    nonisolated static func makeOutgoingVoiceNoteURL(
        fileName: String,
        outputDirectory: URL? = nil
    ) throws -> URL {
        let baseDirectory: URL
        if let outputDirectory {
            baseDirectory = outputDirectory
            try BLEIncomingFileStore.createProtectedDirectory(at: baseDirectory)
        } else {
            baseDirectory = try BLEIncomingFileStore.createMediaDirectoryTree(
                subdirectory: "voicenotes/outgoing"
            )
        }
        return baseDirectory.appendingPathComponent(fileName)
    }

    private func makeOutputURL() throws -> URL {
        let fileName = OutgoingMediaFilename.voiceNoteFileName(date: now())
        return try Self.makeOutgoingVoiceNoteURL(fileName: fileName, outputDirectory: outputDirectory)
    }

    /// Fire-and-forget: the coordinator hops the blocking deactivation IPC
    /// onto its own queue.
    private func releaseSessionToken() {
        guard let token = sessionToken else { return }
        sessionToken = nil
        sessionCoordinator.release(token)
    }
}
