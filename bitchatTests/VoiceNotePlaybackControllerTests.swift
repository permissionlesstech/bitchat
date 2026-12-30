//
// VoiceNotePlaybackControllerTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Testing
import AVFoundation
import Foundation
@testable import bitchat

/// Thread-safe: the coordinator invokes it on its private serial queue (the
/// blocking session IPC runs off the main thread) while the test reads from
/// the main actor.
private final class RecordingAudioSession: SessionApplying, @unchecked Sendable {
    private let lock = NSLock()
    private var _activationCalls: [Bool] = []
    private var _categoryCallCount = 0
    private var _categoryError: Error?

    var activationCalls: [Bool] { lock.withLock { _activationCalls } }
    var categoryCallCount: Int { lock.withLock { _categoryCallCount } }
    var categoryError: Error? {
        get { lock.withLock { _categoryError } }
        set { lock.withLock { _categoryError = newValue } }
    }

    func setCategory(_ category: AudioSessionCoordinator.Category) throws {
        try lock.withLock {
            _categoryCallCount += 1
            if let error = _categoryError {
                _categoryError = nil
                throw error
            }
        }
        #expect(!Thread.isMainThread)
    }

    func setActive(_ active: Bool, notifyOthersOnDeactivation: Bool) throws {
        #expect(!Thread.isMainThread)
        lock.withLock { _activationCalls.append(active) }
    }
}

private struct PlaybackSessionError: Error {}

/// Suspends the first handoff only. A replacement can finish before the
/// original player is returned from the preparation queue.
@MainActor
private final class PlaybackGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    var waiting: Bool { continuation != nil }
    private(set) var resumed = false

    func wait() async {
        guard !isOpen, continuation == nil else { return }
        await withCheckedContinuation { continuation = $0 }
        resumed = true
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

// Real AVAudioPlayer instances share the same audio hardware.
@Suite(.serialized)
@MainActor
struct VoiceNotePlaybackControllerTests {
    /// A short silent PCM file `AVAudioPlayer` can open on the test host.
    private func makeTempVoiceNote(seconds: Double = 0.2) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-note-test-\(UUID().uuidString).caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try file.write(from: buffer)
        return url
    }

    /// Waits for an async settle, then asserts.
    ///
    /// The deadline is deliberately far larger than the work it waits on. Every
    /// condition here depends on a `@MainActor` Task that playback schedules
    /// (the session acquire and its failure path), and on a CI runner executing
    /// many suites in parallel that Task can simply not be scheduled for
    /// seconds. At five seconds this timed out on CI and reported *two*
    /// failures — the wait itself, and the `!isPlaying` that the un-run failure
    /// path had not yet reset — which reads like a playback bug rather than a
    /// starved scheduler.
    ///
    /// A generous deadline costs nothing when the condition holds, since this
    /// returns as soon as it does; it only extends the genuine-failure case.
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

    @Test func seekWhilePausedDoesNotAcquireSession() throws {
        let session = RecordingAudioSession()
        let coordinator = AudioSessionCoordinator(session: session)
        let url = try makeTempVoiceNote()
        defer { try? FileManager.default.removeItem(at: url) }

        let controller = VoiceNotePlaybackController(
            url: url,
            sessionCoordinator: coordinator,
            exclusivity: VoiceNotePlaybackCoordinator()
        )
        controller.seek(to: 0.5)

        // The scrub position moved (the player is real and ready)...
        #expect(controller.progress > 0.25)
        // ...but nothing is audible, so the session must not be held: an
        // acquired-while-paused token on a discarded row would pin the
        // session (and any escalated category) forever.
        #expect(session.activationCalls.isEmpty)
        #expect(!controller.isPlaying)
    }

    @Test func pausingDuringPreparationPreservesScrubPositionForResume() async throws {
        let session = RecordingAudioSession()
        let gate = PlaybackGate()
        defer { gate.open() }
        let coordinator = AudioSessionCoordinator(
            session: session,
            testingHooks: .init(beforePlayerHandoff: { await gate.wait() })
        )
        let url = try makeTempVoiceNote(seconds: 30)
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = VoiceNotePlaybackController(
            url: url,
            sessionCoordinator: coordinator,
            exclusivity: VoiceNotePlaybackCoordinator()
        )

        controller.play()
        await waitUntil { gate.waiting }
        controller.seek(to: 0.5)
        controller.pause()
        #expect(!controller.isPlaybackStartPending)
        gate.open()
        await waitUntil { session.activationCalls == [true, false] }
        #expect(!controller.isPlaying)
        #expect(controller.currentTime == 15)

        controller.play()
        await waitUntil { !controller.isPlaybackStartPending }
        #expect(controller.isPlaying)
        #expect(controller.currentTime >= 14.9)
        controller.seek(to: 0.25)
        #expect(controller.isPlaying)
        #expect(abs(controller.currentTime - 7.5) < 1)
        controller.stop()
        await waitUntil { session.activationCalls == [true, false, true, false] }
        await coordinator.drain()
    }

    @Test func latePreparationCannotReplaceNewerPlayback() async throws {
        let session = RecordingAudioSession()
        let gate = PlaybackGate()
        defer { gate.open() }
        let coordinator = AudioSessionCoordinator(
            session: session,
            testingHooks: .init(beforePlayerHandoff: { await gate.wait() })
        )
        let url = try makeTempVoiceNote(seconds: 30)
        defer { try? FileManager.default.removeItem(at: url) }
        let replacement = try makeTempVoiceNote(seconds: 15)
        defer { try? FileManager.default.removeItem(at: replacement) }
        let controller = VoiceNotePlaybackController(
            url: url,
            sessionCoordinator: coordinator,
            exclusivity: VoiceNotePlaybackCoordinator()
        )

        controller.play()
        await waitUntil { gate.waiting }
        controller.replaceURL(replacement)
        controller.play()
        await waitUntil { !controller.isPlaybackStartPending }
        #expect(controller.isPlaying)
        gate.open()
        await waitUntil { gate.resumed }
        #expect(controller.isPlaying)
        #expect(controller.duration == 15)
        #expect(session.activationCalls == [true])

        controller.stop()
        await waitUntil { session.activationCalls == [true, false] }
        await coordinator.drain()
    }

    enum PendingPlaybackExit: CaseIterable { case stop, routeLoss, discardRow }

    @Test(arguments: PendingPlaybackExit.allCases)
    func ephemeralPlayerDiscardsCancelledPreparation(_ exit: PendingPlaybackExit) async throws {
        let session = RecordingAudioSession()
        let gate = PlaybackGate()
        defer { gate.open() }
        let coordinator = AudioSessionCoordinator(
            session: session,
            testingHooks: .init(beforePlayerHandoff: { await gate.wait() })
        )
        let url = try makeTempVoiceNote(seconds: 30)
        defer { try? FileManager.default.removeItem(at: url) }
        var ephemeral: EphemeralDataAudioPlayer? = EphemeralDataAudioPlayer(
            data: try Data(contentsOf: url),
            sessionCoordinator: coordinator,
            exclusivity: VoiceNotePlaybackCoordinator()
        )
        let rowWasDiscarded = { [weak ephemeral] in ephemeral == nil }

        ephemeral?.play()
        await waitUntil { gate.waiting }
        switch exit {
        case .stop: ephemeral?.stop()
        case .routeLoss: await coordinator.handleRouteDeviceUnavailable()
        case .discardRow:
            ephemeral = nil
            #expect(rowWasDiscarded())
        }
        #expect(ephemeral?.isPlaybackStartPending != true)
        gate.open()
        await waitUntil { session.activationCalls == [true, false] }
        #expect(ephemeral?.isPlaying != true)
        await coordinator.drain()
    }

    @Test func routeLossBlocksHandoffEvenBeforeInterruptionCallbackArrives() async throws {
        let session = RecordingAudioSession()
        let preparation = PlaybackGate()
        let callback = PlaybackGate()
        defer {
            preparation.open()
            callback.open()
        }
        let coordinator = AudioSessionCoordinator(
            session: session,
            testingHooks: .init(
                beforeCallbackDelivery: { await callback.wait() },
                beforePlayerHandoff: { await preparation.wait() }
            )
        )
        let url = try makeTempVoiceNote(seconds: 30)
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = VoiceNotePlaybackController(
            url: url,
            sessionCoordinator: coordinator,
            exclusivity: VoiceNotePlaybackCoordinator()
        )

        controller.play()
        await waitUntil { preparation.waiting }
        let routeLoss = Task { await coordinator.handleRouteDeviceUnavailable() }
        await waitUntil { callback.waiting }
        preparation.open()
        await waitUntil { !controller.isPlaybackStartPending }
        #expect(!controller.isPlaying)
        callback.open()
        await routeLoss.value
        await waitUntil { session.activationCalls == [true, false] }
        await coordinator.drain()
    }

    @Test func deinitReleasesSessionAndStopsPlayback() async throws {
        let session = RecordingAudioSession()
        let coordinator = AudioSessionCoordinator(session: session)
        let url = try makeTempVoiceNote(seconds: 30)
        defer { try? FileManager.default.removeItem(at: url) }

        // Fresh exclusivity slot: a parallel test's play() must not pause
        // this controller while its session acquire is in flight.
        var controller: VoiceNotePlaybackController? = VoiceNotePlaybackController(
            url: url,
            sessionCoordinator: coordinator,
            exclusivity: VoiceNotePlaybackCoordinator()
        )
        controller?.play()
        // Wait for the player to start, not just for the session to activate.
        // Dropping the controller during handoff would exercise a different path.
        await waitUntil {
            session.activationCalls == [true] && controller?.isPlaybackStartPending == false
        }
        #expect(controller?.isPlaying == true)

        // Navigating away discards the row's @StateObject mid-playback:
        // deinit must release the session hold (a fire-and-forget hop onto
        // the coordinator's queue).
        controller = nil

        await waitUntil { session.activationCalls == [true, false] }
        await coordinator.drain()
    }

    @Test func activationFailureDoesNotStartUnregisteredPlayback() async throws {
        let session = RecordingAudioSession()
        session.categoryError = PlaybackSessionError()
        let coordinator = AudioSessionCoordinator(session: session)
        let url = try makeTempVoiceNote(seconds: 30)
        defer { try? FileManager.default.removeItem(at: url) }

        let controller = VoiceNotePlaybackController(
            url: url,
            sessionCoordinator: coordinator,
            exclusivity: VoiceNotePlaybackCoordinator()
        )
        controller.play()

        await waitUntil {
            session.categoryCallCount == 1 && !controller.isPlaybackStartPending
        }

        #expect(session.activationCalls.isEmpty)
        #expect(!controller.isPlaying)
        #expect(controller.currentTime == 0)
    }

    @Test func ephemeralDataAudioPlayerAcquiresAndReleasesSessionAcrossStopInterruptionAndDeinit() async throws {
        let session = RecordingAudioSession()
        let coordinator = AudioSessionCoordinator(session: session)
        let url = try makeTempVoiceNote(seconds: 30)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try Data(contentsOf: url)

        var ephemeral: EphemeralDataAudioPlayer? = EphemeralDataAudioPlayer(
            data: data,
            sessionCoordinator: coordinator,
            exclusivity: VoiceNotePlaybackCoordinator()
        )
        #expect(session.activationCalls.isEmpty)

        // 1. Play acquires .playback session; stop releases it cleanly.
        ephemeral?.play()
        await waitUntil { session.activationCalls == [true] && ephemeral?.isPlaybackStartPending == false }
        #expect(ephemeral?.isPlaying == true)

        ephemeral?.stop()
        await waitUntil { session.activationCalls == [true, false] }
        #expect(ephemeral?.isPlaying == false)
        #expect(ephemeral?.progress == 0)

        // 2. Route-loss callback stops playback and deactivates the session.
        ephemeral?.play()
        await waitUntil { session.activationCalls == [true, false, true] && ephemeral?.isPlaybackStartPending == false }
        await coordinator.handleRouteDeviceUnavailable()
        await waitUntil { session.activationCalls == [true, false, true, false] }
        #expect(ephemeral?.isPlaying == false)

        // 3. System audio interruption stops playback and releases the token
        //    (OS already deactivated session, so next play re-activates cleanly).
        ephemeral?.play()
        await waitUntil { session.activationCalls == [true, false, true, false, true] && ephemeral?.isPlaybackStartPending == false }
        await coordinator.handleInterruptionBegan()
        await coordinator.drain()
        #expect(ephemeral?.isPlaying == false)

        // 4. Deinit mid-playback stops audio and releases the session hold.
        ephemeral?.play()
        await waitUntil { session.activationCalls == [true, false, true, false, true, true] && ephemeral?.isPlaybackStartPending == false }
        ephemeral = nil
        await waitUntil { session.activationCalls == [true, false, true, false, true, true, false] }
        await coordinator.drain()
    }

    @Test func ephemeralDataAudioPlayerHandlesActivationFailureAndCorruptDataWithoutLeakingSession() async throws {
        // 1. Activation failure leaves playback stopped with no session hold.
        let failingSession = RecordingAudioSession()
        failingSession.categoryError = PlaybackSessionError()
        let failingCoordinator = AudioSessionCoordinator(session: failingSession)
        let url = try makeTempVoiceNote(seconds: 30)
        defer { try? FileManager.default.removeItem(at: url) }
        let validData = try Data(contentsOf: url)

        let failingPlayer = EphemeralDataAudioPlayer(
            data: validData,
            sessionCoordinator: failingCoordinator,
            exclusivity: VoiceNotePlaybackCoordinator()
        )
        failingPlayer.play()
        await waitUntil {
            failingSession.categoryCallCount == 1 && !failingPlayer.isPlaybackStartPending
        }
        #expect(failingSession.activationCalls.isEmpty)
        #expect(!failingPlayer.isPlaying)

        // 2. Undecodable bytes fail cleanly without acquiring a session token.
        let decodeSession = RecordingAudioSession()
        let decodeCoordinator = AudioSessionCoordinator(session: decodeSession)
        let decodeExclusivity = VoiceNotePlaybackCoordinator()
        let corruptPlayer = EphemeralDataAudioPlayer(
            data: Data("not-valid-audio".utf8),
            sessionCoordinator: decodeCoordinator,
            exclusivity: decodeExclusivity
        )
        corruptPlayer.play()
        await decodeCoordinator.drain()
        #expect(decodeSession.activationCalls.isEmpty)
        #expect(!corruptPlayer.isPlaying)
        decodeExclusivity.stopAllForPanic()
        #expect(corruptPlayer.wipedByPanic)
    }

    @Test func stopAllForPanicReleasesPreparedAndActivePlayersSoDeletedFilesCannotReplay() async throws {
        let session = RecordingAudioSession()
        let coordinator = AudioSessionCoordinator(session: session)
        let exclusivity = VoiceNotePlaybackCoordinator()

        let activeURL = try makeTempVoiceNote(seconds: 10)
        let scrubbedURL = try makeTempVoiceNote(seconds: 10)
        defer {
            try? FileManager.default.removeItem(at: activeURL)
            try? FileManager.default.removeItem(at: scrubbedURL)
        }
        let ephemeralBytes = try Data(contentsOf: activeURL)

        let activeController = VoiceNotePlaybackController(
            url: activeURL,
            sessionCoordinator: coordinator,
            exclusivity: exclusivity
        )
        let scrubbedController = VoiceNotePlaybackController(
            url: scrubbedURL,
            sessionCoordinator: coordinator,
            exclusivity: exclusivity
        )
        let ephemeralPlayer = EphemeralDataAudioPlayer(
            data: ephemeralBytes,
            sessionCoordinator: coordinator,
            exclusivity: exclusivity
        )

        activeController.play()
        await waitUntil { session.activationCalls == [true] && !activeController.isPlaybackStartPending }
        scrubbedController.seek(to: 0.5)
        await ephemeralPlayer.loadDurationIfNeeded()
        #expect(scrubbedController.progress > 0.25)
        #expect(scrubbedController.duration > 0)
        #expect(ephemeralPlayer.duration > 0)

        // Simulate panic wipe unlinking voice-note files on disk and tearing down audio playback.
        try FileManager.default.removeItem(at: activeURL)
        try FileManager.default.removeItem(at: scrubbedURL)
        exclusivity.stopAllForPanic()
        await waitUntil { session.activationCalls == [true, false] }

        #expect(!activeController.isPlaying)
        #expect(activeController.duration == 0)
        #expect(activeController.progress == 0)
        #expect(scrubbedController.duration == 0)
        #expect(scrubbedController.progress == 0)
        #expect(ephemeralPlayer.duration == 0)

        // Neither the unlinked file controllers nor the wiped ephemeral buffer may replay post-panic.
        activeController.play()
        #expect(!activeController.isPlaying)
        scrubbedController.play()
        #expect(!scrubbedController.isPlaying)
        ephemeralPlayer.play()
        #expect(!ephemeralPlayer.isPlaying)
        await coordinator.drain()
    }

    @Test func restartingPlaybackSessionDirectlyReleasesPreviousToken() async throws {
        let session = RecordingAudioSession()
        let coordinator = AudioSessionCoordinator(session: session)
        let url = try makeTempVoiceNote(seconds: 30)
        defer { try? FileManager.default.removeItem(at: url) }

        let playbackSession = VoiceNotePlaybackSession(coordinator: coordinator)
        var firstReady = false
        playbackSession.start(try AVAudioPlayer(contentsOf: url), onInterrupted: {}) { prepared in
            firstReady = prepared != nil
        }
        await waitUntil { firstReady }
        #expect(session.activationCalls == [true])

        var secondReady = false
        playbackSession.start(try AVAudioPlayer(contentsOf: url), onInterrupted: {}) { prepared in
            secondReady = prepared != nil
        }
        await waitUntil { secondReady }

        playbackSession.release()
        await waitUntil { session.activationCalls.last == false }
        await coordinator.drain()
        #expect(session.activationCalls == [true, false, true, false])
    }

    @Test func offMainDeallocationInvalidatesTimersAndStopsPlayersOnMainThread() async throws {
        final class ReleaseBox<Value>: @unchecked Sendable {
            var value: Value?
            init(_ value: Value) { self.value = value }
        }

        let session = RecordingAudioSession()
        let coordinator = AudioSessionCoordinator(session: session)
        let url = try makeTempVoiceNote(seconds: 30)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try Data(contentsOf: url)

        let (controllerBox, controllerDeallocated): (ReleaseBox<VoiceNotePlaybackController>, () -> Bool) = await {
            let controller = VoiceNotePlaybackController(
                url: url,
                sessionCoordinator: coordinator,
                exclusivity: VoiceNotePlaybackCoordinator()
            )
            controller.play()
            await waitUntil {
                session.activationCalls == [true] && !controller.isPlaybackStartPending
            }
            #expect(controller.isPlaying)
            return (ReleaseBox(controller), { [weak controller] in controller == nil })
        }()

        let releasedControllerOffMain = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let offMain = !Thread.isMainThread
                controllerBox.value = nil
                continuation.resume(returning: offMain)
            }
        }
        #expect(releasedControllerOffMain)
        #expect(controllerDeallocated())

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        await waitUntil { session.activationCalls == [true, false] }

        let (ephemeralBox, ephemeralDeallocated): (ReleaseBox<EphemeralDataAudioPlayer>, () -> Bool) = await {
            let ephemeral = EphemeralDataAudioPlayer(
                data: data,
                sessionCoordinator: coordinator,
                exclusivity: VoiceNotePlaybackCoordinator()
            )
            ephemeral.play()
            await waitUntil {
                session.activationCalls == [true, false, true] && !ephemeral.isPlaybackStartPending
            }
            #expect(ephemeral.isPlaying)
            return (ReleaseBox(ephemeral), { [weak ephemeral] in ephemeral == nil })
        }()

        let releasedEphemeralOffMain = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let offMain = !Thread.isMainThread
                ephemeralBox.value = nil
                continuation.resume(returning: offMain)
            }
        }
        #expect(releasedEphemeralOffMain)
        #expect(ephemeralDeallocated())

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        await waitUntil { session.activationCalls == [true, false, true, false] }
        await coordinator.drain()
    }
}
