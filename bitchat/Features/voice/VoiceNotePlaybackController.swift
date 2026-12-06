import Foundation
import AVFoundation
import BitLogger

/// Controls playback for a single voice note and coordinates exclusive playback across the app.
@MainActor
final class VoiceNotePlaybackController: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var progress: Double = 0

    /// Internal lifecycle visibility for deterministic acquisition tests.
    var isPlaybackStartPending: Bool { sessionAcquireInFlight }

    /// rounded so 4.9s shows "00:05"
    var roundedDuration: Int {
        guard duration.isFinite, duration >= 0 else { return 0 }
        return Int(min(duration, Double(Int.max / 2)).rounded())
    }

    /// ceil so "00:01" stays visible until playback ends, capped to rounded duration
    var remainingSeconds: Int {
        guard duration.isFinite, currentTime.isFinite else { return 0 }
        let remaining = max(0, duration - currentTime)
        return min(roundedDuration, Int(ceil(min(remaining, Double(Int.max / 2)))))
    }

    private nonisolated(unsafe) var player: AVAudioPlayer?
    private nonisolated(unsafe) var timer: Timer?
    private var url: URL
    /// Test seam; `AudioSessionCoordinator.shared` when nil.
    private let sessionCoordinatorOverride: AudioSessionCoordinator?
    /// Injectable so tests don't fight over the app-wide exclusive-playback
    /// slot (a parallel test's `play()` would pause this controller mid-test).
    private let exclusivity: VoiceNotePlaybackCoordinator
    private var sessionToken: AudioSessionCoordinator.Token?
    /// A session acquire is in flight (it suspends off-main for the blocking
    /// session IPC); gates against double acquisition on rapid play taps.
    private var sessionAcquireInFlight = false

    init(
        url: URL,
        sessionCoordinator: AudioSessionCoordinator? = nil,
        exclusivity: VoiceNotePlaybackCoordinator? = nil
    ) {
        self.url = url
        self.sessionCoordinatorOverride = sessionCoordinator
        self.exclusivity = exclusivity ?? .shared
        super.init()
        // Don't load anything eagerly - wait until user interaction or view is fully displayed
    }

    func setDurationIfUnloaded(_ loadedDuration: TimeInterval) {
        guard duration == 0, loadedDuration.isFinite, loadedDuration > 0 else { return }
        duration = loadedDuration
    }

    func loadDuration() {
        guard duration == 0 else { return }
        if let cached = WaveformCache.shared.cachedDuration(for: url), cached.isFinite, cached > 0 {
            duration = cached
            return
        }

        let targetURL = url
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                // Header-only duration read via AVAudioFile avoids instantiating
                // a throwaway AVAudioPlayer / CoreAudio render graph per row.
                let audioFile = try AVAudioFile(forReading: targetURL)
                let sampleRate = audioFile.processingFormat.sampleRate
                let loadedDuration = sampleRate > 0 ? Double(audioFile.length) / sampleRate : 0
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.url == targetURL, self.duration == 0, loadedDuration > 0 else { return }
                        self.duration = loadedDuration
                    }
                }
            } catch {
                SecureLogger.error("Failed to load audio duration: \(error)", category: .voice)
            }
        }
    }

    deinit {
        timer?.invalidate()
        player?.stop()
    }

    func replaceURL(_ url: URL) {
        guard url != self.url else { return }
        stop()
        self.url = url
        player = nil
        duration = 0
        // Duration will be loaded on demand when needed
    }

    func togglePlayback() {
        isPlaying ? pause() : play()
    }

    func play() {
        guard ensurePlayerReady() else { return }
        exclusivity.activate(self)
        isPlaying = true
        startTimer()
        updateProgress()
        // Acquired here (not in ensurePlayerReady): scrubbing a paused note
        // must not hold the session while nothing is audible. The session
        // calls block on audio-server IPC, so they run off the main thread;
        // the player starts once the session is configured.
        startPlayerAfterAcquiringSession()
    }

    func pause() {
        player?.pause()
        stopTimer()
        updateProgress()
        isPlaying = false
        releaseSession()
    }

    func stop() {
        player?.stop()
        player?.currentTime = 0
        stopTimer()
        updateProgress()
        isPlaying = false
        releaseSession()
        exclusivity.deactivate(self)
    }

    func seek(to fraction: Double) {
        guard ensurePlayerReady() else { return }
        let clamped = max(0, min(1, fraction))
        if let player = player {
            player.currentTime = clamped * player.duration
            // While the session acquire is still in flight, don't start
            // audio pre-activation — the pending acquire's completion starts
            // playback (from the new position) once the session resolves.
            if isPlaying, !sessionAcquireInFlight {
                startPreparedPlayer()
            }
            updateProgress()
        }
    }

    // MARK: - AVAudioPlayerDelegate

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        // Delegate callback may be on background thread - ensure main thread for UI updates
        let finishedPlayerID = ObjectIdentifier(player)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self,
                      let currentPlayer = self.player,
                      ObjectIdentifier(currentPlayer) == finishedPlayerID else { return }
                self.stopTimer()
                self.updateProgress()
                self.isPlaying = false
                self.releaseSession()
                self.exclusivity.deactivate(self)
            }
        }
    }

    // MARK: - Private Helpers

    private func preparePlayer(for url: URL) {
        // Load metadata synchronously, but do not call prepareToPlay here:
        // paused scrubbing reaches this path and must not acquire playback
        // hardware outside the AudioSessionCoordinator token lifetime.
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            self.player = player
            exclusivity.registerPrepared(self)
            duration = player.duration
            currentTime = player.currentTime
            progress = duration > 0 ? currentTime / duration : 0
        } catch {
            SecureLogger.error("Voice note playback failed for \(url.lastPathComponent): \(error)", category: .voice)
            player = nil
            duration = 0
            currentTime = 0
            progress = 0
        }
    }

    private func ensurePlayerReady() -> Bool {
        if player == nil {
            preparePlayer(for: url)
        }
        return player != nil
    }

    /// All entry points (SwiftUI actions, `pauseForExclusivity`, the
    /// delegate's main-queue hop) run on the main thread; the acquire itself
    /// suspends while the blocking session IPC runs on the coordinator's
    /// queue, and the player starts when it resolves. An acquire failure
    /// leaves playback stopped: starting without a registered token would
    /// bypass interruption fan-out and the coordinator's refcount. A
    /// pause/stop landing mid-acquire hands the token straight back.
    private func startPlayerAfterAcquiringSession() {
        if sessionToken != nil {
            startPreparedPlayer()
            return
        }
        guard !sessionAcquireInFlight else { return }
        sessionAcquireInFlight = true
        let coordinator = sessionCoordinatorOverride ?? AudioSessionCoordinator.shared
        Task { @MainActor [weak self] in
            var token: AudioSessionCoordinator.Token?
            do {
                token = try await coordinator.acquire(.playback) { [weak self] in
                    self?.pause()
                }
            } catch {
                SecureLogger.error("Failed to activate audio session: \(error)", category: .voice)
            }
            guard let self else {
                // The row was discarded while acquiring; deinit had no token
                // to release yet.
                token.map(coordinator.release)
                return
            }
            self.sessionAcquireInFlight = false
            guard self.isPlaying else {
                // Paused/stopped while the session was activating.
                token.map(coordinator.release)
                return
            }
            guard let token else {
                self.failPlaybackStart()
                return
            }
            self.sessionToken = token
            self.startPreparedPlayer()
        }
    }

    @discardableResult
    private func startPreparedPlayer() -> Bool {
        guard let player,
              player.prepareToPlay(),
              player.play()
        else {
            SecureLogger.error("Voice note player refused to start " + url.lastPathComponent, category: .voice)
            failPlaybackStart()
            return false
        }
        return true
    }

    private func failPlaybackStart() {
        player?.pause()
        stopTimer()
        updateProgress()
        isPlaying = false
        releaseSession()
        exclusivity.deactivate(self)
    }

    private func releaseSession() {
        sessionToken.map((sessionCoordinatorOverride ?? .shared).release)
        sessionToken = nil
    }

    private func startTimer() {
        if timer != nil { return }
        let newTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateProgress()
            }
        }
        newTimer.tolerance = 0.015
        timer = newTimer
        RunLoop.main.add(newTimer, forMode: .common)
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func updateProgress() {
        guard let player = player else {
            if currentTime != 0 { currentTime = 0 }
            if duration != 0 { duration = 0 }
            if progress != 0 { progress = 0 }
            return
        }
        let nextTime = player.currentTime
        let nextDuration = player.duration
        let nextProgress = nextDuration > 0 ? nextTime / nextDuration : 0
        if duration != nextDuration {
            duration = nextDuration
        }
        if abs(currentTime - nextTime) > 1e-4 {
            currentTime = nextTime
        }
        if abs(progress - nextProgress) > 1e-4 {
            progress = nextProgress
        }
    }
}

/// Something that can hold the app's single audio-playback slot and yield it
/// when another playback starts (voice notes pause; live bursts stop).
@MainActor
protocol ExclusivePlayback: AnyObject {
    func pauseForExclusivity()
    func stopForPanic()
}

extension ExclusivePlayback {
    func stopForPanic() {
        pauseForExclusivity()
    }
}

extension VoiceNotePlaybackController: ExclusivePlayback {
    func pauseForExclusivity() {
        pause()
    }

    func stopForPanic() {
        stopTimer()
        player?.stop()
        player = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        progress = 0
        releaseSession()
        exclusivity.deactivate(self)
    }
}

/// Ensures only one voice playback (note or live burst) runs at a time.
@MainActor
final class VoiceNotePlaybackCoordinator {
    static let shared = VoiceNotePlaybackCoordinator()

    struct Reservation: Equatable {
        fileprivate let generation: UInt64
    }

    private weak var activeController: (any ExclusivePlayback)?
    private weak var latestReservedController: (any ExclusivePlayback)?
    private let preparedControllers = NSHashTable<AnyObject>.weakObjects()
    private var latestReservation = Reservation(generation: 0)

    /// Internal so tests can isolate their own exclusivity slot; the app
    /// uses `shared`.
    init() {}

    /// Tracks any controller holding an open `AVAudioPlayer` or in-memory audio
    /// buffer (including paused scrubbed notes) so `stopAllForPanic()` tears it down.
    func registerPrepared(_ controller: any ExclusivePlayback) {
        preparedControllers.add(controller)
    }

    /// Records playback intent without interrupting audio that is already
    /// audible. Async starters reserve before suspension, then activate only
    /// after their audio resource is ready.
    func reserve(_ controller: any ExclusivePlayback) -> Reservation {
        preparedControllers.add(controller)
        latestReservation = Reservation(generation: latestReservation.generation &+ 1)
        latestReservedController = controller
        return latestReservation
    }

    /// Destroys any active, reserved, or prepared voice playback during panic wipe so
    /// unlinked audio files or in-memory buffers cannot remain open or replayable.
    func stopAllForPanic() {
        latestReservation = Reservation(generation: latestReservation.generation &+ 1)
        let active = activeController
        let reserved = latestReservedController
        let prepared = preparedControllers.allObjects.compactMap { $0 as? any ExclusivePlayback }
        activeController = nil
        latestReservedController = nil
        preparedControllers.removeAllObjects()

        var seen = Set<ObjectIdentifier>()
        for candidate in ([active, reserved].compactMap { $0 } + prepared) {
            if seen.insert(ObjectIdentifier(candidate)).inserted {
                candidate.stopForPanic()
            }
        }
    }

    /// Immediate activation for synchronous/user-initiated playback.
    @discardableResult
    func activate(_ controller: any ExclusivePlayback) -> Reservation {
        let reservation = reserve(controller)
        _ = activate(controller, reservation: reservation)
        return reservation
    }

    /// Commits an earlier reservation only when it is still the newest
    /// playback request. This prevents an older async acquire from stealing
    /// the floor after a newer play gesture.
    @discardableResult
    func activate(_ controller: any ExclusivePlayback, reservation: Reservation) -> Bool {
        guard isCurrent(reservation, for: controller) else { return false }
        if activeController === controller {
            return true
        }
        activeController?.pauseForExclusivity()
        activeController = controller
        return true
    }

    func isCurrent(_ reservation: Reservation, for controller: any ExclusivePlayback) -> Bool {
        latestReservation == reservation && latestReservedController === controller
    }

    func deactivate(_ controller: any ExclusivePlayback) {
        if activeController === controller {
            activeController = nil
        }
        if latestReservedController === controller {
            latestReservedController = nil
        }
    }
}
