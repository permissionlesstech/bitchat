//
// VoiceRecordingViewModel.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Foundation
import Observation

/// Destination captured when a voice-note hold begins so leaving or switching
/// chats while the recording finalizes can never re-route a private voice note
/// onto the public mesh (or into a different DM).
enum VoiceNoteTarget: Equatable {
    case publicMesh
    case privateChat(PeerID)
}

@Observable
@MainActor
final class VoiceRecordingViewModel {
    enum State: Equatable {
        case idle
        case requestingPermission
        case permissionDenied
        case preparing
        case recording(startDate: Date)
        case error(message: String)

        var isActive: Bool {
            switch self {
            case .preparing, .recording: true
            case .idle, .requestingPermission, .permissionDenied, .error: false
            }
        }

        var alertMessage: String {
            switch self {
            case .error(let message): message
            case .permissionDenied: String(localized: "voice.error.mic_permission", defaultValue: "microphone access is required to record voice notes.", comment: "Alert message when the microphone permission is denied")
            case .idle, .requestingPermission, .preparing, .recording: ""
            }
        }

        fileprivate func duration(for date: Date) -> TimeInterval {
            switch self {
            case .idle, .requestingPermission, .preparing, .permissionDenied, .error: 0
            case .recording(let startDate): date.timeIntervalSince(startDate)
            }
        }
    }

    /// Tracked independently from `state` so `.alert(isPresented: $voiceRecording.showAlert)`
    /// on root `ContentView` does not invalidate the whole view tree during normal
    /// `.idle ↔ .requestingPermission ↔ .preparing ↔ .recording` transitions.
    private(set) var hasAlertError = false

    var showAlert: Bool {
        get { hasAlertError }
        set {
            guard !newValue, hasAlertError else { return }
            state = .idle
        }
    }

    private(set) var state = State.idle {
        didSet {
            let isAlert: Bool
            switch state {
            case .permissionDenied, .error:
                isAlert = true
            case .idle, .requestingPermission, .preparing, .recording:
                isAlert = false
            }
            if hasAlertError != isAlert {
                hasAlertError = isAlert
            }
        }
    }
    /// True while the active session streams audio live (push-to-talk); the
    /// composer switches its recording HUD to the LIVE treatment.
    private(set) var isLiveStreaming = false
    /// Live normalized microphone level (`0...1`) while transmitting, used by
    /// the walkie-talkie deck's pulsing halo ring.
    private(set) var audioLevel: Float = 0
    /// True when the user slid up in the walkie-talkie deck to latch hands-free.
    private(set) var isLockedRecording = false
    /// Brief non-modal hint shown above the composer on a quick tap (e.g., "Hold to talk").
    private(set) var briefHint: String? = nil

    /// Delivery callback used when an active `.recording` hold is terminated
    /// externally by an OS audio-session interruption rather than a UI control.
    @ObservationIgnored var interruptedNoteHandler: ((URL, VoiceNoteTarget?) -> Void)?
    /// Supplies the capture backend per press when `targetSessionProvider` is nil.
    @ObservationIgnored var sessionProvider: () -> VoiceCaptureSession = { VoiceNoteCaptureSession() }
    /// Target-aware capture backend provider so holds bound to an explicit
    /// `VoiceNoteTarget` (such as Lock-Screen / Dynamic Island Push-to-Talk)
    /// stream live frames to that pinned target rather than the UI's open chat.
    @ObservationIgnored var targetSessionProvider: ((VoiceNoteTarget?) -> VoiceCaptureSession)?
    /// Clock for the recording start and the minimum-duration check.
    /// Tests set it to pass `VoiceRecorder.minRecordingDuration` without a sleep.
    @ObservationIgnored var now: () -> Date = Date.init
    @ObservationIgnored private var activeSession: VoiceCaptureSession?
    /// Conversation captured at hold-start for the active recording.
    @ObservationIgnored private var capturedTarget: VoiceNoteTarget?
    /// Monotonic press identity. A slow permission/start/finalize task from an
    /// older hold may still deliver its file, but it must never mutate the UI
    /// state of a newer hold.
    @ObservationIgnored private(set) var holdGeneration: UInt64 = 0
    /// Monotonic panic-wipe epoch, separate from `holdGeneration` so starting
    /// a second press during finalize padding does not discard the just-released
    /// voice note, while a panic wipe blocks every in-flight delivery.
    @ObservationIgnored private var panicEpoch: UInt64 = 0
    /// Control token owning the active hold, so a departing view's `onDisappear`
    /// (e.g. sheet dismissing during unfold) never cancels a newer hold started
    /// by another presenter.
    private(set) var holdOwner: AnyHashable? = nil
    /// Sessions handed off to an asynchronous `cancel()` or `finish()` task
    /// that have not settled yet, so `panicWipe()` still aborts capture
    /// synchronously before media deletion proceeds.
    @ObservationIgnored private var pendingShutdownSessions: [UUID: VoiceCaptureSession] = [:]
    @ObservationIgnored private var hintDismissTask: Task<Void, Never>?

    func formattedDuration(for date: Date) -> String {
        let clamped = max(0, state.duration(for: date))
        let totalMilliseconds = Int(clamped * 1000)
        let minutes = totalMilliseconds / 60_000
        let seconds = (totalMilliseconds % 60_000) / 1_000
        let centiseconds = (totalMilliseconds % 1_000) / 10
        return String(format: "%02d:%02d.%02d", minutes, seconds, centiseconds)
    }

    func start(
        shouldShow: Bool,
        target: VoiceNoteTarget? = nil,
        owner: AnyHashable? = nil
    ) {
        guard shouldShow, state == .idle else { return }
        guard holdOwner == nil || holdOwner == owner else { return }
        clearBriefHint()
        holdGeneration &+= 1
        let generation = holdGeneration
        let session = targetSessionProvider?(target) ?? sessionProvider()
        session.onAudioLevel = { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self,
                      self.holdGeneration == generation,
                      self.state.isActive else { return }
                self.audioLevel = level
            }
        }
        session.onInterrupted = { [weak self, weak session] in
            guard let self, let session else { return }
            self.handleSessionInterruption(generation: generation, session: session)
        }
        SecureLogger.info("PTT: mic hold began (backend: \(session.isLive ? "live" : "classic"))", category: .voice)
        activeSession = session
        capturedTarget = target
        holdOwner = owner
        isLockedRecording = false
        audioLevel = 0
        state = .requestingPermission
        Task {
            let granted = await session.requestPermission()
            guard generation == holdGeneration,
                  state == .requestingPermission,
                  activeSession === session
            else { return }
            guard granted else {
                state = .permissionDenied
                activeSession = nil
                holdOwner = nil
                return
            }
            state = .preparing
            do {
                try await session.start()
                guard generation == holdGeneration,
                      state == .preparing,
                      activeSession === session
                else {
                    await session.cancel()
                    return
                }
                state = .recording(startDate: now())
                isLiveStreaming = session.isLive
                WalkieFeedback.micArmed(isLive: session.isLive)
            } catch VoiceRecorder.RecorderError.recordingInProgress {
                // The previous classic hold may still be in its intentional
                // finalize-padding window. This press owns no recorder, so
                // its owner-scoped cancel is harmless; return to idle instead
                // of surfacing a false capture failure while the prior note
                // finishes and delivers normally.
                SecureLogger.info("Voice recording start deferred while the previous hold finalizes", category: .voice)
                await session.cancel()
                guard generation == holdGeneration,
                      state == .preparing,
                      activeSession === session
                else { return }
                activeSession = nil
                holdOwner = nil
                isLockedRecording = false
                state = .idle
            } catch {
                SecureLogger.error("Voice recording failed to start: \(error)", category: .voice)
                await session.cancel()
                guard generation == holdGeneration,
                      state == .preparing,
                      activeSession === session
                else { return }
                // The live engine and the classic recorder are separate
                // capture stacks: when the live one hits an audio-route
                // glitch, fall back within the same hold so the user still
                // gets a voice note instead of an error.
                if session.isLive {
                    let fallback = VoiceNoteCaptureSession()
                    fallback.onInterrupted = { [weak owner = self, weak fallback] in
                        guard let owner, let fallback else { return }
                        owner.handleSessionInterruption(generation: generation, session: fallback)
                    }
                    activeSession = fallback
                    do {
                        try await fallback.start()
                        guard generation == holdGeneration,
                              state == .preparing,
                              activeSession === fallback
                        else {
                            await fallback.cancel()
                            return
                        }
                        SecureLogger.warning("PTT: live capture failed — fell back to classic voice note", category: .voice)
                        state = .recording(startDate: now())
                        isLiveStreaming = false
                        WalkieFeedback.micArmed(isLive: false)
                        return
                    } catch {
                        SecureLogger.error("Voice recording fallback failed to start: \(error)", category: .voice)
                        await fallback.cancel()
                        guard generation == holdGeneration, state == .preparing else { return }
                    }
                }
                activeSession = nil
                holdOwner = nil
                isLockedRecording = false
                state = .error(message: String(localized: "voice.error.start_failed", defaultValue: "could not start recording.", comment: "Alert message when the recorder fails to start"))
            }
        }
    }

    func isOwned(by owner: AnyHashable) -> Bool {
        holdOwner == owner
    }

    func lockRecording(owner: AnyHashable? = nil) {
        guard holdOwner == owner, state.isActive, !isLockedRecording else { return }
        isLockedRecording = true
        WalkieFeedback.detent()
    }

    func stopLockedRecording(
        owner: AnyHashable? = nil,
        completion: ((URL, VoiceNoteTarget?) -> Void)?
    ) {
        guard holdOwner == owner else { return }
        isLockedRecording = false
        finish(owner: owner, completion: completion)
    }

    func finish(
        owner: AnyHashable? = nil,
        completion: ((URL, VoiceNoteTarget?) -> Void)?
    ) {
        guard holdOwner == owner else { return }
        let previousState = state
        let wasLive = isLiveStreaming

        switch previousState {
        case .permissionDenied, .error:
            holdOwner = nil
            return
        case .idle, .requestingPermission, .preparing, .recording:
            break
        }

        state = .idle
        isLiveStreaming = false
        isLockedRecording = false
        audioLevel = 0
        holdOwner = nil
        let session = activeSession
        let target = capturedTarget
        let generation = holdGeneration
        let epoch = panicEpoch
        activeSession = nil
        capturedTarget = nil

        guard case .recording(let startDate) = previousState, let completion, let session else {
            // A quick press releases before the recorder spins up; show a subtle
            // non-modal hint instead of failing silently so users know to hold.
            SecureLogger.info("PTT: mic released before recording started (state was \(previousState)) — hold longer to record", category: .voice)
            if completion != nil, previousState == .requestingPermission || previousState == .preparing {
                showBriefHint(
                    session?.isLive == true
                    ? String(localized: "walkie.hint.hold_live", defaultValue: "Hold to talk live", comment: "Brief hint shown when the user taps instead of holding the mic while live voice is armed")
                    : String(localized: "walkie.hint.hold_to_talk", defaultValue: "Hold to talk", comment: "Brief hint shown when the user taps instead of holding the mic button")
                )
            } else if completion == nil, case .recording = previousState {
                WalkieFeedback.canceled()
            }
            if let session {
                scheduleSessionShutdown(session) {
                    await session.cancel()
                }
            }
            return
        }

        WalkieFeedback.micReleased(isLive: wasLive)

        scheduleSessionShutdown(session) {
            let finalDuration = self.now().timeIntervalSince(startDate)
            if let url = await session.finish() {
                // Only panic wipes discard a released note; a newer press
                // started during finalize padding lets the finished note deliver.
                guard epoch == self.panicEpoch else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                guard self.isValidRecording(at: url, duration: finalDuration) else {
                    self.presentInvalidRecordingError(
                        duration: finalDuration,
                        generation: generation,
                        epoch: epoch
                    )
                    return
                }
                completion(url, target)
            } else {
                self.presentInvalidRecordingError(
                    duration: finalDuration,
                    generation: generation,
                    epoch: epoch
                )
            }
        }
    }

    func cancel(owner: AnyHashable? = nil) {
        finish(owner: owner, completion: nil)
    }

    /// Called when a mic control disappears (sheet dismissal, layout change,
    /// tab switch). Only cancels a hold owned by `owner` (and matching
    /// `expectedGeneration`, when supplied, so a stale disappearing view never
    /// cancels a newer hold started after remount).
    func controlRemoved(owner: AnyHashable, expectedGeneration: UInt64? = nil) {
        guard holdOwner == owner else { return }
        if let expectedGeneration, holdGeneration != expectedGeneration { return }
        finish(owner: owner, completion: nil)
    }

    /// Invalidates in-flight permission/start/finalize callbacks and tears
    /// down active or finalizing capture before the panic transaction continues.
    func panicWipe() {
        panicEpoch &+= 1
        holdGeneration &+= 1
        clearBriefHint()
        let session = activeSession
        let pendingSessions = Array(pendingShutdownSessions.values)
        activeSession = nil
        pendingShutdownSessions.removeAll()
        capturedTarget = nil
        holdOwner = nil
        state = .idle
        isLiveStreaming = false
        isLockedRecording = false
        audioLevel = 0
        session?.panicCancelSynchronously()
        for pending in pendingSessions {
            pending.panicCancelSynchronously()
        }
    }

    private func handleSessionInterruption(
        generation: UInt64,
        session: VoiceCaptureSession
    ) {
        guard generation == holdGeneration, activeSession === session else { return }
        let previousState = state
        let wasLive = isLiveStreaming
        let target = capturedTarget
        let epoch = panicEpoch
        let completion = interruptedNoteHandler

        state = .idle
        isLiveStreaming = false
        isLockedRecording = false
        audioLevel = 0
        holdOwner = nil
        activeSession = nil
        capturedTarget = nil

        guard case .recording(let startDate) = previousState else {
            scheduleSessionShutdown(session) {
                await session.cancel()
            }
            return
        }

        WalkieFeedback.micReleased(isLive: wasLive)

        scheduleSessionShutdown(session) {
            let finalDuration = self.now().timeIntervalSince(startDate)
            guard let url = await session.finish() else { return }
            guard epoch == self.panicEpoch else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            guard self.isValidRecording(at: url, duration: finalDuration) else {
                return
            }
            if let completion {
                completion(url, target)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func scheduleSessionShutdown(
        _ session: VoiceCaptureSession,
        operation: @escaping @MainActor () async -> Void
    ) {
        let shutdownID = UUID()
        pendingShutdownSessions[shutdownID] = session
        Task {
            defer { pendingShutdownSessions.removeValue(forKey: shutdownID) }
            await operation()
        }
    }

    private func presentInvalidRecordingError(
        duration: TimeInterval,
        generation: UInt64,
        epoch: UInt64
    ) {
        guard epoch == panicEpoch, generation == holdGeneration, state == .idle else { return }
        state = .error(
            message: duration < VoiceRecorder.minRecordingDuration
            ? String(localized: "voice.error.too_short", defaultValue: "recording is too short.", comment: "Alert message when a voice note is released too quickly to save")
            : String(localized: "voice.error.save_failed", defaultValue: "recording failed to save.", comment: "Alert message when a finished voice note cannot be saved")
        )
    }

    private func showBriefHint(_ message: String) {
        hintDismissTask?.cancel()
        briefHint = message
        hintDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            self?.briefHint = nil
        }
    }

    private func clearBriefHint() {
        hintDismissTask?.cancel()
        hintDismissTask = nil
        if briefHint != nil {
            briefHint = nil
        }
    }

    private func isValidRecording(at url: URL, duration: TimeInterval) -> Bool {
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let fileSize = attributes[.size] as? NSNumber,
           fileSize.intValue > 0,
           duration >= VoiceRecorder.minRecordingDuration {
            return true
        }
        try? FileManager.default.removeItem(at: url)
        return false
    }
}
