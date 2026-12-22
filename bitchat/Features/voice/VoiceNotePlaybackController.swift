import Foundation
import AVFoundation
import BitLogger
import Observation

/// Controls playback for a single voice note and coordinates exclusive playback across the app.
@Observable
@MainActor
final class VoiceNotePlaybackController: NSObject, AVAudioPlayerDelegate {
    private(set) var isPlaying: Bool = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var progress: Double = 0

    /// Internal lifecycle visibility for deterministic acquisition tests.
    var isPlaybackStartPending: Bool { playbackSession.isPending }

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

    @ObservationIgnored private nonisolated(unsafe) var player: AVAudioPlayer?
    @ObservationIgnored private nonisolated(unsafe) var timer: Timer?
    @ObservationIgnored private var url: URL
    @ObservationIgnored private let playbackSession: VoiceNotePlaybackSession
    /// Injectable so tests don't fight over the app-wide exclusive-playback
    /// slot (a parallel test's `play()` would pause this controller mid-test).
    @ObservationIgnored private let exclusivity: VoiceNotePlaybackCoordinator

    init(
        url: URL,
        sessionCoordinator: AudioSessionCoordinator? = nil,
        exclusivity: VoiceNotePlaybackCoordinator? = nil
    ) {
        self.url = url
        self.playbackSession = VoiceNotePlaybackSession(coordinator: sessionCoordinator)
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
        let timer = self.timer
        let player = self.player
        if timer != nil || player != nil {
            MainThreadDeinit.perform(with: (timer, player)) { pair in
                pair.0?.invalidate()
                pair.1?.stop()
            }
        }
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
        guard !isPlaying, ensurePlayerReady(), let player else { return }
        exclusivity.activate(self)
        self.player = nil
        isPlaying = true
        playbackSession.start(player, onInterrupted: { [weak self] in
            self?.pause()
        }) { [weak self] prepared in
            guard let self else { return }
            guard let prepared else {
                self.cancelPlaybackStart()
                return
            }
            self.player = prepared
            prepared.delegate = self
            // A scrub while the player was off-main updates only the UI.
            if abs(prepared.currentTime - self.currentTime) > 1e-4 {
                prepared.currentTime = self.currentTime
            }
            guard prepared.play() else {
                SecureLogger.error("Voice note player refused to start " + self.url.lastPathComponent, category: .voice)
                self.cancelPlaybackStart()
                return
            }
            self.startTimer()
            self.updateProgress()
        }
    }

    func pause() {
        player?.pause()
        stopTimer()
        if player != nil { updateProgress() }
        isPlaying = false
        playbackSession.release()
    }

    func stop() {
        player?.stop()
        player?.currentTime = 0
        stopTimer()
        currentTime = 0
        progress = 0
        isPlaying = false
        playbackSession.release()
        exclusivity.deactivate(self)
    }

    func seek(to fraction: Double) {
        let clamped = max(0, min(1, fraction))
        if playbackSession.isPending {
            currentTime = clamped * duration
            progress = clamped
            return
        }
        guard ensurePlayerReady(), let player else { return }
        player.currentTime = clamped * player.duration
        updateProgress()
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
                self.playbackSession.release()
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
            self.player = player
            exclusivity.registerPrepared(self)
            duration = player.duration
            // A paused preparation gave up its player but kept its scrub position.
            if currentTime > 0 { player.currentTime = currentTime }
            updateProgress()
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

    private func cancelPlaybackStart() {
        pause()
        exclusivity.deactivate(self)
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
        playbackSession.release()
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
