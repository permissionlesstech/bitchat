//
// PTTCaptureEngine.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Accelerate
@preconcurrency import AVFoundation
import BitLogger
import Foundation
import Synchronization

/// Monotonic capture identity shared by main-actor lifecycle code and queued
/// engine callbacks. Removing a notification observer does not cancel a block
/// already enqueued on the main queue, so every callback must also prove it
/// still belongs to the current hold before mutating capture state.
final class PTTCaptureGeneration: Sendable {
    private let value = Mutex<UInt>(0)

    func begin() -> UInt {
        value.withLock { current in
            current &+= 1
            return current
        }
    }

    func invalidate() {
        value.withLock { $0 &+= 1 }
    }

    func invalidate(ifCurrent generation: UInt) -> Bool {
        value.withLock { current in
            guard current == generation else { return false }
            current &+= 1
            return true
        }
    }

    func isCurrent(_ generation: UInt) -> Bool {
        value.withLock { $0 == generation }
    }
}

/// Captures microphone audio for a live push-to-talk burst, producing both:
/// - live AAC frames via `onFrames` (called on the capture queue), and
/// - a finalized `.m4a` voice note on `stop()` — the same artifact
///   `VoiceRecorder` produces, so the existing voice-note send pipeline
///   handles delivery to receivers that missed the live stream.
/// `@unchecked Sendable`: every mutable property is confined to one executor —
/// the capture `queue` (resampler/encoder/file/counters) or the main actor
/// (`engine`, `engineStarted`, `sessionToken`) — or guarded by a lock (the
/// callbacks and `configChangeObserver`), so
/// weak references may cross the `@Sendable` tap/notification closures, which
/// immediately hop back to the owning executor.
final class PTTCaptureEngine: @unchecked Sendable {
    /// Hard cap matching `VoiceRecorder.maxRecordingDuration`: past it the
    /// engine keeps running (the UI owns the gesture) but stops encoding.
    private static let maxCaptureDuration: TimeInterval = 120

    /// Recreated on every `start()`: an engine whose input unit was
    /// instantiated against an earlier (playback-only or inactive) audio
    /// session keeps reporting a dead 0 Hz / 2 ch input format and fails to
    /// enable the mic (AURemoteIO -10851, observed on iPhone field tests).
    private var engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "chat.bitchat.ptt.capture", qos: .userInitiated)
    private let coordinator: AudioSessionCoordinator
    @MainActor private var sessionToken: AudioSessionCoordinator.Token?
    private let captureGeneration = PTTCaptureGeneration()

    // Capture-queue-confined state.
    private var resampler: PTTInputResampler?
    private var encoder: PTTFrameEncoder?
    private var file: AVAudioFile?
    private var fileURL: URL?
    private var encodedFrameCount = 0
    private var running = false
    private var captureStart = Date()
    /// Whether `engine.start()` succeeded for the current capture
    /// (see `stopEngineIfStarted`).
    private struct ObserverBox: @unchecked Sendable {
        let value: NSObjectProtocol
    }

    @MainActor private var engineStarted = false
    private let configChangeObserver = Mutex<ObserverBox?>(nil)
    /// The main actor sets the callbacks while the capture queue reads them.
    private let callbackLock = NSLock()
    private var framesCallback: (([Data]) -> Void)?
    private var audioLevelCallback: (@Sendable (Float) -> Void)?
    /// Called on the capture queue with each batch of encoded AAC frames.
    var onFrames: (([Data]) -> Void)? {
        get { callbackLock.withLock { framesCallback } }
        set { callbackLock.withLock { framesCallback = newValue } }
    }
    /// Called on the capture queue with normalized input loudness in `0...1`
    /// for live voice-level rings in the walkie-talkie UI.
    var onAudioLevel: (@Sendable (Float) -> Void)? {
        get { callbackLock.withLock { audioLevelCallback } }
        set { callbackLock.withLock { audioLevelCallback = newValue } }
    }
    private var lastLevelEmit = Date.distantPast

    enum CaptureError: Error {
        case inputUnavailable
        case audioSetupFailed
    }

    init(coordinator: AudioSessionCoordinator = .shared) {
        self.coordinator = coordinator
    }

    deinit {
        let observer = configChangeObserver.withLock { current -> ObserverBox? in
            let existing = current
            current = nil
            return existing
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer.value)
        }
    }

    /// Async because acquiring the session hops its blocking IPC off the main
    /// actor (a PTT press used to stall main >1 s in `setActive`); the engine
    /// itself still starts back on main once the session is configured.
    @MainActor
    func start(outputURL: URL) async throws {
        let generation = captureGeneration.begin()
        let token = try await coordinator.acquire(.capture) { [weak self] in
            self?.handleInterruption(for: generation)
        }
        // The hold ended (stop/cancel) while the session was activating:
        // starting the engine now would leave a hot mic after release.
        guard captureGeneration.isCurrent(generation) else {
            coordinator.release(token)
            throw CancellationError()
        }
        sessionToken = token
        do {
            try beginCapture(outputURL: outputURL, generation: generation)
        } catch {
            releaseSessionToken()
            throw error
        }
    }

    @MainActor
    private func beginCapture(outputURL: URL, generation: UInt) throws {
        // Fresh engine per capture so its input unit binds to the session
        // that is active *now* (see `engine` doc comment).
        engine = AVAudioEngine()
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            SecureLogger.error("PTT: capture input unavailable (input reports \(Int(inputFormat.sampleRate)) Hz, \(inputFormat.channelCount) ch)", category: .voice)
            throw CaptureError.inputUnavailable
        }
        guard let resampler = PTTInputResampler(inputFormat: inputFormat),
              let encoder = PTTFrameEncoder(),
              let pcmFormat = PTTAudioFormat.pcmFormat
        else { throw CaptureError.audioSetupFailed }

        let file = try Self.makeCaptureOutputFile(at: outputURL, pcmFormat: pcmFormat)

        startCaptureStateOnQueue(
            resampler: resampler,
            encoder: encoder,
            file: file,
            outputURL: outputURL
        )
        installInputTap(on: engine.inputNode, format: inputFormat, generation: generation)
        // Route/category changes reconfigure the engine underneath the tap;
        // stop and finalize cleanly — the .m4a captured so far still sends.
        // Registered before start() so no reconfigure lands unobserved
        // (handleInterruption also validates this capture generation).
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleInterruption(for: generation)
            }
        }
        let observerBox = ObserverBox(value: observer)
        let previousObserver = configChangeObserver.withLock { current -> ObserverBox? in
            let previous = current
            current = observerBox
            return previous
        }
        if let previousObserver {
            NotificationCenter.default.removeObserver(previousObserver.value)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            SecureLogger.error("PTT: capture engine failed to start (input: \(Int(inputFormat.sampleRate)) Hz, \(inputFormat.channelCount) ch): \(error)", category: .voice)
            let failedObserver = configChangeObserver.withLock { current -> ObserverBox? in
                let existing = current
                current = nil
                return existing
            }
            if let failedObserver {
                NotificationCenter.default.removeObserver(failedObserver.value)
            }
            engine.inputNode.removeTap(onBus: 0)
            teardownOnQueue(deleteFile: true)
            throw error
        }
        engineStarted = true
        SecureLogger.info("PTT: capture engine running (input: \(Int(inputFormat.sampleRate)) Hz, \(inputFormat.channelCount) ch)", category: .voice)
    }

    /// Stops capture and finalizes the `.m4a`. Returns the file URL and the
    /// number of encoded AAC frames (each `PTTAudioFormat.frameDuration` long).
    @MainActor
    func stop() -> (url: URL?, encodedFrames: Int) {
        captureGeneration.invalidate()
        stopEngineIfStarted()
        let result = finalizeCaptureOnQueue()
        releaseSessionToken()
        return result
    }

    @MainActor
    func cancel() {
        captureGeneration.invalidate()
        stopEngineIfStarted()
        teardownOnQueue(deleteFile: true)
        releaseSessionToken()
    }

    /// Audio session interrupted (call, Siri) or the engine was reconfigured
    /// mid-capture: behave like `stop()` — finalize the `.m4a` container but
    /// keep `fileURL`/`encodedFrameCount` so the caller's pending `stop()`
    /// still returns the note for delivery.
    @MainActor
    private func handleInterruption(for generation: UInt) {
        // Also invalidate a start whose acquire has registered its token but
        // has not returned to this actor yet. Without this bump the callback
        // is lost while `engineStarted == false`, and the resumed start can
        // open the mic after the stop signal.
        guard captureGeneration.invalidate(ifCurrent: generation) else { return }
        guard engineStarted else {
            releaseSessionToken()
            return
        }
        stopEngineIfStarted()
        finalizeInterruptedCaptureOnQueue()
        releaseSessionToken()
        SecureLogger.info("PTT: capture interrupted — burst finalized early", category: .voice)
    }

    /// Touching `inputNode` on an engine that never started instantiates its
    /// input unit against whatever session is active and spams AURemoteIO
    /// errors — a canceled-before-start hold must not touch the engine.
    @MainActor
    private func stopEngineIfStarted() {
        let observer = configChangeObserver.withLock { current -> ObserverBox? in
            let existing = current
            current = nil
            return existing
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer.value)
        }
        guard engineStarted else { return }
        engineStarted = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    @MainActor
    private func releaseSessionToken() {
        guard let token = sessionToken else { return }
        sessionToken = nil
        coordinator.release(token)
    }

    // MARK: - Capture queue

    /// Builds the `AVAudioInputNode` tap closure from a `nonisolated` context
    /// so Swift 6 does not infer `@MainActor` isolation on the non-`@Sendable`
    /// Objective-C `AVAudioNodeTapBlock` (which CoreAudio invokes on its
    /// real-time audio render thread).
    nonisolated func makeInputTapBlock(generation: UInt) -> AVAudioNodeTapBlock {
        { [weak self] buffer, _ in
            guard let copied = Self.copyPCMBuffer(buffer) else { return }
            self?.queue.async { [weak self] in
                self?.process(copied, generation: generation)
            }
        }
    }

    private nonisolated func installInputTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        generation: UInt
    ) {
        inputNode.installTap(
            onBus: 0,
            bufferSize: 4096,
            format: format,
            block: makeInputTapBlock(generation: generation)
        )
    }

    private nonisolated func startCaptureStateOnQueue(
        resampler: PTTInputResampler,
        encoder: PTTFrameEncoder,
        file: AVAudioFile,
        outputURL: URL
    ) {
        queue.sync {
            self.resampler = resampler
            self.encoder = encoder
            self.file = file
            self.fileURL = outputURL
            self.encodedFrameCount = 0
            self.captureStart = Date()
            self.running = true
        }
    }

    private nonisolated func finalizeCaptureOnQueue() -> (url: URL?, encodedFrames: Int) {
        queue.sync {
            let url = fileURL
            let frames = encodedFrameCount
            teardown(deleteFile: false)
            if let url {
                BLEIncomingFileStore.applyMediaProtectionAndBackupExclusion(to: url)
            }
            return (url, frames)
        }
    }

    private nonisolated func teardownOnQueue(deleteFile: Bool) {
        queue.sync {
            teardown(deleteFile: deleteFile)
        }
    }

    private nonisolated func finalizeInterruptedCaptureOnQueue() {
        queue.sync {
            running = false
            // Releasing the AVAudioFile finalizes the .m4a container.
            file = nil
            encoder = nil
            resampler = nil
            if let url = fileURL {
                BLEIncomingFileStore.applyMediaProtectionAndBackupExclusion(to: url)
            }
        }
    }

    private func process(_ buffer: AVAudioPCMBuffer, generation: UInt) {
        guard captureGeneration.isCurrent(generation),
              running,
              Date().timeIntervalSince(captureStart) < Self.maxCaptureDuration,
              let resampled = resampler?.resample(buffer)
        else { return }

        if let onAudioLevel {
            let now = Date()
            if now.timeIntervalSince(lastLevelEmit) >= 0.05 {
                lastLevelEmit = now
                onAudioLevel(Self.normalizedLevel(from: resampled))
            }
        }

        do {
            try file?.write(from: resampled)
        } catch {
            SecureLogger.error("PTT capture file write failed: \(error)", category: .voice)
        }

        guard let frames = encoder?.encode(resampled), !frames.isEmpty else { return }
        encodedFrameCount += frames.count
        onFrames?(frames)
    }

    private static func normalizedLevel(from buffer: AVAudioPCMBuffer) -> Float {
        let count = Int(buffer.frameLength)
        guard count > 0, let channelData = buffer.floatChannelData else { return 0 }
        var rms: Float = 0
        vDSP_rmsqv(channelData[0], 1, &rms, vDSP_Length(count))
        guard rms > 0.0001 else { return 0 }
        // Map roughly -50 dB..0 dB into 0...1 for a responsive voice halo.
        let db = 20 * log10(rms)
        return min(max((db + 50) / 50, 0), 1)
    }

    private func teardown(deleteFile: Bool) {
        running = false
        // Releasing the AVAudioFile finalizes the .m4a container.
        file = nil
        encoder = nil
        resampler = nil
        if deleteFile, let url = fileURL {
            try? FileManager.default.removeItem(at: url)
        }
        fileURL = nil
    }

    /// Opens the outgoing `.m4a` capture file and stamps explicit media
    /// protection attributes and backup exclusion on it.
    static func makeCaptureOutputFile(
        at outputURL: URL,
        pcmFormat: AVAudioFormat,
        fileManager: FileManager = .default
    ) throws -> AVAudioFile {
        let file = try AVAudioFile(
            forWriting: outputURL,
            settings: PTTAudioFormat.voiceNoteFileSettings,
            commonFormat: pcmFormat.commonFormat,
            interleaved: pcmFormat.isInterleaved
        )
        BLEIncomingFileStore.applyMediaProtectionAndBackupExclusion(
            to: outputURL,
            fileManager: fileManager
        )
        return file
    }

    /// Copies PCM samples from CoreAudio's tap buffer into an owned buffer before
    /// handing off asynchronously so CoreAudio cannot recycle storage mid-encode.
    static func copyPCMBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frameLength = buffer.frameLength
        guard frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: frameLength)
        else { return nil }
        copy.frameLength = frameLength
        let srcList = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard srcList.count == dstList.count else { return nil }
        for index in 0..<srcList.count {
            let byteCount = Int(srcList[index].mDataByteSize)
            guard byteCount <= Int(dstList[index].mDataByteSize) else { return nil }
            guard byteCount > 0,
                  let srcData = srcList[index].mData,
                  let dstData = dstList[index].mData else { continue }
            memcpy(dstData, srcData, byteCount)
            dstList[index].mDataByteSize = srcList[index].mDataByteSize
        }
        return copy
    }
}
