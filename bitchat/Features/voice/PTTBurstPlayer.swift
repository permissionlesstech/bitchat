//
// PTTBurstPlayer.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

@preconcurrency import AVFoundation
import BitLogger
import Foundation

/// The engine operations behind live-burst playback, abstracted so the
/// player's lifecycle (jitter start, category-escalation restart, stop) is
/// unit-testable without real audio hardware.
@MainActor
protocol PTTPlaybackEngine: AnyObject {
    /// The object `AVAudioEngineConfigurationChange` notifications are posted
    /// for (nil for mocks — no observer is registered).
    var configChangeObject: AnyObject? { get }
    var isRunning: Bool { get }
    func start() async throws
    func play()
    func stop()
    func schedule(
        _ buffer: AVAudioPCMBuffer,
        completionType: PTTPlaybackCompletionType,
        completionHandler: @escaping @Sendable (PTTPlaybackCompletionEvent) -> Void
    )
}

/// The lifecycle point requested from `AVAudioPlayerNode` for a scheduled
/// buffer.
enum PTTPlaybackCompletionType: Equatable, Sendable {
    case dataPlayedBack
}

enum PTTPlaybackCompletionEvent: Equatable, Sendable {
    case dataConsumed
    case dataPlayedBack
    /// AVAudioPlayerNode invokes the requested callback when the node is
    /// stopped too. That is not audible completion and must remain replayable.
    case playbackStopped
}

/// One `AVAudioEngine` + `AVAudioPlayerNode` pair. Created fresh per (re)start:
/// an engine instantiated against an earlier audio-session configuration keeps
/// rendering to the stale route (same class of failure as the capture side's
/// fresh-engine-per-press rule).
@MainActor
private final class SystemPTTPlaybackEngine: PTTPlaybackEngine {
    private enum StartupError: Error { case invalidPCMFormat }

    // The worker owns the graph until the continuation returns it to
    // MainActor. No controller can play, stop or observe it mid-start.
    private final class Graph: @unchecked Sendable {
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()

        init() throws {
            guard let format = PTTAudioFormat.pcmFormat else { throw StartupError.invalidPCMFormat }
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            engine.prepare()
            try engine.start()
        }
    }

    private static let startupQueue = DispatchQueue(label: "chat.bitchat.ptt.playback-start", qos: .userInitiated)
    private var graph: Graph?

    var configChangeObject: AnyObject? { graph?.engine }
    var isRunning: Bool { graph?.engine.isRunning == true }

    func start() async throws {
        // Even accessing mainMixerNode can synchronously configure RemoteIO.
        // Keep graph creation and startup off the UI and session queues.
        graph = try await withCheckedThrowingContinuation { continuation in
            Self.startupQueue.async {
                continuation.resume(with: Result { try Graph() })
            }
        }
    }

    func play() {
        graph?.node.play()
    }

    func stop() {
        graph?.node.stop()
        graph?.engine.stop()
        graph = nil
    }

    func schedule(
        _ buffer: AVAudioPCMBuffer,
        completionType: PTTPlaybackCompletionType,
        completionHandler: @escaping @Sendable (PTTPlaybackCompletionEvent) -> Void
    ) {
        let callbackType: AVAudioPlayerNodeCompletionCallbackType = switch completionType {
        case .dataPlayedBack: .dataPlayedBack
        }
        guard let graph else { return }
        let scheduledEngine = graph.engine
        graph.node.scheduleBuffer(buffer, completionCallbackType: callbackType) { [weak scheduledEngine] callbackType in
            // Never touch the engine on the node's completion queue:
            // `AVAudioPlayerNode.stop()` holds the engine lock while it waits
            // synchronously for that queue, so `isRunning` here deadlocks a
            // main-thread stop (category-escalation rebuild, teardown).
            Self.completionClassifier.async { [weak scheduledEngine] in
                // The API invokes this callback when the player is stopped as
                // well. A configuration change can stop the engine before its
                // notification reaches MainActor, so do not misclassify that
                // flushed tail as audible playback.
                guard scheduledEngine?.isRunning == true else {
                    completionHandler(.playbackStopped)
                    return
                }
                switch callbackType {
                case .dataConsumed:
                    completionHandler(.dataConsumed)
                case .dataRendered:
                    completionHandler(.dataConsumed)
                case .dataPlayedBack:
                    completionHandler(.dataPlayedBack)
                @unknown default:
                    completionHandler(.playbackStopped)
                }
            }
        }
    }

    /// Serial so completions keep their scheduling order.
    nonisolated private static let completionClassifier = DispatchQueue(label: "chat.bitchat.ptt.playback-completion")
}

/// Completion callbacks arrive off the main actor, while engine rebuilds are
/// serialized on it. This small lock-backed latch lets a rebuild atomically
/// claim only buffers whose completion has not already fired — even when the
/// callback's hop back to the main actor is still queued.
private final class PTTPlaybackCompletionState: @unchecked Sendable {
    private enum State {
        case scheduled
        case completed
        case retired
    }

    private let lock = NSLock()
    private var state: State = .scheduled

    /// Returns true exactly once when playback completion wins the race with
    /// an engine rebuild or stop.
    func complete() -> Bool {
        lock.withLock {
            guard case .scheduled = state else { return false }
            state = .completed
            return true
        }
    }

    /// Returns true exactly once when a rebuild or stop claims this
    /// still-pending schedule. Later callbacks from that engine are stale.
    func retireIfPending() -> Bool {
        lock.withLock {
            guard case .scheduled = state else { return false }
            state = .retired
            return true
        }
    }
}

/// Confines stateful AAC decoding to a private serial queue off `@MainActor`.
final class PTTDecodeWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "chat.bitchat.ptt.decode", qos: .userInitiated)
    private let decoder: PTTFrameDecoder
    private let lock = NSLock()
    private var isCancelled = false
    #if DEBUG
    private var completedBatches = 0
    #endif

    init(decoder: PTTFrameDecoder) {
        self.decoder = decoder
    }

    func cancel() {
        lock.withLock { isCancelled = true }
    }

    private var cancelled: Bool {
        lock.withLock { isCancelled }
    }

    func decode(_ frames: [Data], completion: @escaping @Sendable ([AVAudioPCMBuffer]) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.cancelled else { return }
            var decoded: [AVAudioPCMBuffer] = []
            decoded.reserveCapacity(frames.count)
            for frame in frames {
                guard !self.cancelled else { return }
                if let pcm = self.decoder.decode(frame) {
                    decoded.append(pcm)
                }
            }
            guard !self.cancelled else { return }
            #if DEBUG
            self.lock.withLock { self.completedBatches += 1 }
            #endif
            completion(decoded)
        }
    }

    #if DEBUG
    var _test_completedBatchCount: Int {
        lock.withLock { completedBatches }
    }

    func _test_drain() async {
        let queue = self.queue
        await withCheckedContinuation { continuation in
            queue.async {
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
        }
    }
    #endif
}

/// Plays one inbound live voice burst with a small jitter buffer.
///
/// Frames are decoded and scheduled back-to-back on an `AVAudioPlayerNode`;
/// an underrun (missing/late packets) simply pauses output until the next
/// buffer arrives, which self-heals timing without explicit silence
/// insertion. Playback starts once `TransportConfig.pttJitterBufferSeconds`
/// of audio is queued or `pttJitterDeadlineSeconds` has elapsed.
///
/// Talk-over is bidirectional: when push-to-talk capture starts while this
/// burst plays, the session category escalates underneath the engine — the
/// player rebuilds a fresh engine against the new configuration and keeps
/// streaming instead of dying. Real interruptions (phone call, route device
/// gone) still stop it; the burst keeps assembling to file either way.
@MainActor
final class PTTBurstPlayer {
    /// Restart-on-reconfigure ceiling: a burst is at most ~2 minutes, so a
    /// handful of category/route changes is plenty — beyond it something is
    /// thrashing and stopping cleanly beats an engine-rebuild loop.
    private static let maxEngineRestarts = 8

    private let makeEngine: @MainActor () -> PTTPlaybackEngine
    private var engine: PTTPlaybackEngine?
    private let decodeWorker: PTTDecodeWorker
    private let coordinator: AudioSessionCoordinator
    /// Injectable so tests don't fight over the app-wide exclusive-playback
    /// slot (a parallel test's `play()` would stop this player mid-test).
    private let exclusivity: VoiceNotePlaybackCoordinator

    private var queuedBuffers: [AVAudioPCMBuffer] = []
    private var queuedDuration: TimeInterval = 0
    /// Number of frame batches currently decoding on `decodeWorker`. Keeps
    /// `finishAfterDrain()` from treating an in-flight decode as already drained.
    private var pendingDecodeCount = 0
    private struct ScheduledBuffer {
        let id: UInt64
        let buffer: AVAudioPCMBuffer
        let completionState: PTTPlaybackCompletionState
    }
    /// Buffers handed to the current engine whose completion has not yet
    /// been processed on the main actor. Keeping the buffers themselves lets
    /// a category-escalation rebuild replay the unfinished tail in order.
    private var scheduledBuffers: [ScheduledBuffer] = []
    private var nextScheduledBufferID: UInt64 = 0
    /// Bumped on every engine rebuild or stop so completion tasks from a
    /// torn-down engine cannot mutate the current generation's pending list.
    private var engineGeneration = 0
    private var engineRestarts = 0
    private var jitterDeadlineReached = false
    private var finished = false
    /// Latched off (internal read so tests can await the async failure path).
    private(set) var stopped = false
    /// Session activation and graph startup both suspend. Keep accepting
    /// decoded frames, but never launch a second startup for this burst.
    private var starting = false
    private var reconfiguredDuringStart = false
    private var deadlineTask: Task<Void, Never>?
    private var sessionToken: AudioSessionCoordinator.Token?
    /// Reserved before the session acquire suspends. Activation succeeds only
    /// if no newer playback request claimed the floor in the meantime.
    private var playbackReservation: VoiceNotePlaybackCoordinator.Reservation?
    private var configChangeObserver: NSObjectProtocol?

    private(set) var isPlaying = false

    /// Fires exactly once when the player stops for good (drain-out, cancel,
    /// interruption, failure). `ChatLiveVoiceCoordinator` uses it to unpark
    /// the draining player it keeps alive after the assembly — the player's
    /// only long-lived owner — is discarded on burst END.
    var onStopped: (() -> Void)?

    init?(
        coordinator: AudioSessionCoordinator? = nil,
        exclusivity: VoiceNotePlaybackCoordinator? = nil,
        makeEngine: (@MainActor () -> PTTPlaybackEngine)? = nil
    ) {
        guard let decoder = PTTFrameDecoder() else { return nil }
        self.decodeWorker = PTTDecodeWorker(decoder: decoder)
        self.coordinator = coordinator ?? .shared
        self.exclusivity = exclusivity ?? .shared
        self.makeEngine = makeEngine ?? { SystemPTTPlaybackEngine() }

        deadlineTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(TransportConfig.pttJitterDeadlineSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.jitterDeadlineReached = true
            self?.startIfReady()
        }
    }

    deinit {
        decodeWorker.cancel()
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        deadlineTask?.cancel()
    }

    /// Decodes frames off-main (in burst order) and schedules/queues them on
    /// `@MainActor`. Starts playback when the jitter buffer fills.
    func enqueue(_ frames: [Data]) {
        guard !stopped, !frames.isEmpty else { return }
        pendingDecodeCount += 1
        decodeWorker.decode(frames) { [weak self] decoded in
            // Serial decodeWorker -> serial DispatchQueue.main preserves strict
            // FIFO delivery across consecutive batches without Task reordering.
            nonisolated(unsafe) let decodedBuffers = decoded
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    self.pendingDecodeCount = max(0, self.pendingDecodeCount - 1)
                    for pcm in decodedBuffers {
                        if let engine = self.engine {
                            self.schedule(pcm, on: engine)
                        } else {
                            self.queuedBuffers.append(pcm)
                            self.queuedDuration += Double(pcm.frameLength) / PTTAudioFormat.sampleRate
                        }
                    }
                    self.startIfReady()
                    self.stopIfDrained()
                }
            }
        }
    }

    /// The burst ended: stop once everything scheduled has played out.
    func finishAfterDrain() {
        finished = true
        // The complete burst is queued — no jitter left to wait for. This
        // also matters when END lands while the async session acquire is
        // still in flight: the queued audio must play out, not be treated
        // as already drained.
        startIfReady()
        stopIfDrained()
    }

    /// Immediate stop (cancel, another playback taking over, interruption,
    /// teardown).
    func stop() {
        guard !stopped else { return }
        stopped = true
        pendingDecodeCount = 0
        decodeWorker.cancel()
        deadlineTask?.cancel()
        removeConfigObserver()
        queuedBuffers = []
        retireScheduledBuffers()
        engine?.stop()
        engine = nil
        isPlaying = false
        // Hold the session while any off-main startup finishes. The
        // handoff stops a cancelled graph before releasing its token.
        if !starting { releaseSessionToken() }
        exclusivity.deactivate(self)
        onStopped?()
    }

    private func startIfReady() {
        guard engine == nil, !starting, !stopped, !queuedBuffers.isEmpty else { return }
        guard finished || jitterDeadlineReached || queuedDuration >= TransportConfig.pttJitterBufferSeconds else { return }

        // Acquiring the session suspends for its blocking IPC (off the main
        // actor); frames arriving meanwhile keep queueing and are flushed
        // onto the engine once it starts.
        starting = true
        playbackReservation = exclusivity.reserve(self)
        Task { [weak self] in
            await self?.acquireSessionAndStart()
        }
    }

    private func acquireSessionAndStart() async {
        let token: AudioSessionCoordinator.Token
        do {
            token = try await coordinator.acquire(
                .playback,
                onInterrupted: { [weak self] in self?.stop() },
                onCategoryEscalated: { [weak self] in self?.restartEngine() }
            )
        } catch {
            starting = false
            SecureLogger.error("PTT playback session activation failed: \(error)", category: .voice)
            // Playing unregistered would leave the engine exposed: another
            // holder's last release deactivates the session mid-play, and no
            // interruption/escalation fan-out ever reaches us. Bail like the
            // engine-start failure below; the burst still assembles to file.
            // (stop() also fires onStopped so a parked draining player is
            // unparked instead of leaking.)
            stop()
            return
        }
        sessionToken = token
        await startEngine(retryOnFailure: true)
    }

    private var canStart: Bool {
        guard !stopped, sessionToken?.canStartPlayback == true, let playbackReservation else { return false }
        return exclusivity.isCurrent(playbackReservation, for: self)
    }

    private func startEngine(retryOnFailure: Bool) async {
        defer {
            starting = false
            if stopped { releaseSessionToken() }
        }
        var canRetry = retryOnFailure
        while canStart {
            reconfiguredDuringStart = false
            let candidate = makeEngine()
            do {
                try await candidate.start()
            } catch {
                candidate.stop()
                SecureLogger.warning("PTT playback engine failed to start: \(error)", category: .voice)
                // A simultaneous capture can change the category while
                // RemoteIO starts. Retry initial startup once on a new graph.
                guard canRetry, claimRestart() else { break }
                canRetry = false
                continue
            }

            // Revalidate after suspension. A mute, interruption, or newer
            // playback reservation must never let this candidate play.
            guard canStart, let playbackReservation else {
                candidate.stop()
                break
            }
            registerConfigObserver(for: candidate)
            // A route change before registration can already have stopped
            // this engine. A category escalation requires a fresh graph too.
            if reconfiguredDuringStart || !candidate.isRunning {
                removeConfigObserver()
                engineGeneration += 1
                candidate.stop()
                guard claimRestart() else { break }
                continue
            }
            guard exclusivity.activate(self, reservation: playbackReservation) else {
                removeConfigObserver()
                candidate.stop()
                break
            }
            engine = candidate
            isPlaying = true
            candidate.play()
            for buffer in queuedBuffers {
                schedule(buffer, on: candidate)
            }
            queuedBuffers = []
            queuedDuration = 0
            stopIfDrained()
            return
        }
        stop()
    }

    private func claimRestart() -> Bool {
        engineRestarts += 1
        return engineRestarts <= Self.maxEngineRestarts
    }

    /// The audio session was reconfigured underneath the running engine
    /// (category escalation for talk-over, or an engine configuration
    /// change): rebuild a fresh engine against the new configuration and
    /// keep streaming. Buffers already completed stay completed; the
    /// unfinished scheduled tail is replayed in order on the fresh engine,
    /// and frames still arriving continue scheduling after it.
    private func restartEngine() {
        guard !stopped else { return }
        if starting {
            reconfiguredDuringStart = true
            return
        }
        guard let engine else { return }
        guard claimRestart() else {
            SecureLogger.warning("PTT playback: engine reconfigured \(engineRestarts) times in one burst — stopping", category: .voice)
            stop()
            return
        }

        removeConfigObserver()
        // Claim the unfinished tail before stopping the old engine. Stopping
        // a player node may itself invoke its completion handlers; retiring
        // the claimed entries first makes those callbacks unambiguously stale.
        // A completion that fired just before this rebuild wins the latch and
        // is excluded even if its MainActor task has not run yet.
        let buffersToReplay = scheduledBuffers.compactMap { scheduled in
            scheduled.completionState.retireIfPending() ? scheduled.buffer : nil
        }
        scheduledBuffers = []
        engineGeneration += 1
        engine.stop()
        self.engine = nil
        guard !finished || !buffersToReplay.isEmpty || pendingDecodeCount > 0 else {
            stop()
            return
        }
        // Decode completions arriving during the rebuild append behind the
        // unfinished tail. Keep the existing session and reservation.
        queuedBuffers = buffersToReplay
        starting = true
        Task { [weak self] in
            await self?.startEngine(retryOnFailure: false)
        }
    }

    private func registerConfigObserver(for engine: PTTPlaybackEngine) {
        let generation = engineGeneration
        guard let object = engine.configChangeObject else { return }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: object,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.engineGeneration == generation else { return }
                self.restartEngine()
            }
        }
    }

    private func removeConfigObserver() {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
    }

    private func schedule(_ buffer: AVAudioPCMBuffer, on engine: PTTPlaybackEngine) {
        let id = nextScheduledBufferID
        nextScheduledBufferID &+= 1
        let completionState = PTTPlaybackCompletionState()
        scheduledBuffers.append(ScheduledBuffer(
            id: id,
            buffer: buffer,
            completionState: completionState
        ))
        let generation = engineGeneration
        engine.schedule(buffer, completionType: .dataPlayedBack) { [weak self, completionState] event in
            guard event == .dataPlayedBack else { return }
            // Mark completion before hopping to MainActor. A rebuild can then
            // distinguish already-completed audio from an unfinished tail
            // even when this task has not run yet.
            guard completionState.complete() else { return }
            Task { @MainActor [weak self] in
                guard let self, self.engineGeneration == generation else { return }
                if self.scheduledBuffers.first?.id == id {
                    self.scheduledBuffers.removeFirst()
                } else {
                    self.scheduledBuffers.removeAll { $0.id == id }
                }
                self.stopIfDrained()
            }
        }
    }

    private func retireScheduledBuffers() {
        engineGeneration += 1
        for scheduled in scheduledBuffers {
            _ = scheduled.completionState.retireIfPending()
        }
        scheduledBuffers = []
    }

    private func stopIfDrained() {
        guard finished, pendingDecodeCount == 0, scheduledBuffers.isEmpty else { return }
        // Started: everything scheduled has played out. Never started with
        // nothing queued or in flight (e.g. no decodable frames): nothing
        // will ever play. Otherwise the engine start is still pending (the
        // async session acquire) and the queued audio must play out first.
        guard engine != nil || (!starting && queuedBuffers.isEmpty) else { return }
        stop()
    }

    private func releaseSessionToken() {
        sessionToken.map(coordinator.release)
        sessionToken = nil
    }

    #if DEBUG
    var _test_pendingDecodeCount: Int { pendingDecodeCount }
    var _test_completedDecodeBatchCount: Int { decodeWorker._test_completedBatchCount }

    func _test_drainDecodeQueue() async {
        await decodeWorker._test_drain()
    }
    #endif
}

extension PTTBurstPlayer: ExclusivePlayback {
    /// A live stream can't meaningfully pause; yielding the floor stops it.
    /// The burst keeps assembling to file, so nothing is lost.
    nonisolated func pauseForExclusivity() {
        Task { @MainActor [weak self] in
            self?.stop()
        }
    }
}
