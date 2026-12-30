import Observation
import SwiftUI
import AVFoundation

/// Loads voice-note waveforms and durations with a monotonic `loadGeneration`
/// fence (mirroring `BlockRevealImageView`) so rapid URL reuse cannot apply
/// stale async `WaveformCache` results to a newer voice note.
@Observable
@MainActor
final class VoiceNoteWaveformLoader {
    private(set) var waveform: [Float] = []
    @ObservationIgnored private var loadGeneration: Int = 0
    @ObservationIgnored private let cache: WaveformCache

    init(cache: WaveformCache = .shared) {
        self.cache = cache
    }

    /// Synchronously applies a cached waveform if available and returns `true`.
    /// When uncached, still bumps `loadGeneration` so callers can detect if a
    /// newer URL took over during an async scroll-settle deferral.
    @discardableResult
    func beginInitialLoad(for url: URL, playback: VoiceNotePlaybackController) -> (appliedCached: Bool, generation: Int) {
        loadGeneration &+= 1
        let generation = loadGeneration
        if let cached = cache.cachedWaveform(for: url) {
            waveform = cached
            if let cachedDuration = cache.cachedDuration(for: url) {
                playback.setDurationIfUnloaded(cachedDuration)
            }
            return (true, generation)
        }
        return (false, generation)
    }

    /// Completes a deferred initial load only if `expectedGeneration` is still current.
    func completeDeferredLoad(
        for url: URL,
        expectedGeneration: Int,
        playback: VoiceNotePlaybackController
    ) async {
        guard loadGeneration == expectedGeneration else { return }
        if let cached = cache.cachedWaveform(for: url) {
            waveform = cached
            if let cachedDuration = cache.cachedDuration(for: url) {
                playback.setDurationIfUnloaded(cachedDuration)
            }
            return
        }
        let cache = self.cache
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            cache.waveformAndDuration(for: url) { [weak self, weak playback] bins, duration in
                defer { continuation.resume() }
                guard let self, self.loadGeneration == expectedGeneration else { return }
                self.waveform = bins
                if let playback {
                    if duration > 0 {
                        playback.setDurationIfUnloaded(duration)
                    } else {
                        playback.loadDuration()
                    }
                }
            }
        }
    }

    /// Starts loading a replacement URL (e.g. from `.onChange(of: url)`),
    /// invalidating any earlier in-flight waveform callbacks.
    func loadReplacement(
        for url: URL,
        playback: VoiceNotePlaybackController
    ) {
        loadGeneration &+= 1
        let expectedGeneration = loadGeneration
        if let cached = cache.cachedWaveform(for: url) {
            waveform = cached
            if let cachedDuration = cache.cachedDuration(for: url) {
                playback.setDurationIfUnloaded(cachedDuration)
            }
            return
        }
        waveform = []
        cache.waveformAndDuration(for: url) { [weak self, weak playback] bins, duration in
            guard let self, self.loadGeneration == expectedGeneration else { return }
            self.waveform = bins
            if let playback {
                if duration > 0 {
                    playback.setDurationIfUnloaded(duration)
                } else {
                    playback.loadDuration()
                }
            }
        }
    }
}

struct VoiceNoteView: View {
    private let url: URL
    private let isSending: Bool
    private let sendProgress: Double?
    private let isLive: Bool
    private let onCancel: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @ThemedPalette private var palette
    @State private var playback: VoiceNotePlaybackController
    @State private var waveformLoader: VoiceNoteWaveformLoader

    init(
        url: URL,
        isSending: Bool,
        sendProgress: Double?,
        isLive: Bool = false,
        onCancel: (() -> Void)?,
        waveformCache: WaveformCache = .shared
    ) {
        self.url = url
        self.isSending = isSending
        self.sendProgress = sendProgress
        self.isLive = isLive
        self.onCancel = onCancel
        _playback = State(initialValue: VoiceNotePlaybackController(url: url))
        _waveformLoader = State(initialValue: VoiceNoteWaveformLoader(cache: waveformCache))
    }

    private var samples: [Float] {
        if waveformLoader.waveform.isEmpty {
            return Array(repeating: 0.25, count: 64)
        }
        return waveformLoader.waveform
    }

    private var backgroundColor: Color {
        // Palette-based and slightly translucent so the card doesn't sit as
        // an opaque white/black box over the glass gradient.
        palette.background.opacity(colorScheme == .dark ? 0.6 : 0.7)
    }

    private var borderColor: Color {
        colorScheme == .dark ? palette.accent.opacity(0.3) : palette.accent.opacity(0.2)
    }

    private var playbackLabel: String {
        guard playback.duration.isFinite else { return "--:--" }
        let seconds = playback.isPlaying ? playback.remainingSeconds : playback.roundedDuration
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: playback.togglePlayback) {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .foregroundColor(palette.accentForeground)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(palette.accent))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                playback.isPlaying
                ? String(localized: "media.voice.accessibility.pause", comment: "Accessibility label for pausing voice note playback")
                : String(localized: "media.voice.accessibility.play", comment: "Accessibility label for playing a voice note")
            )
            .accessibilityValue(playbackLabel)
            .accessibilityIdentifier("bitchat.voice_note.play_toggle")

            WaveformView(
                samples: samples,
                playbackProgress: playback.progress,
                sendProgress: sendProgress,
                onSeek: { fraction in
                    playback.seek(to: fraction)
                },
                isInteractive: playback.isPlaying
            )

            if isLive {
                LiveVoiceBadge()
            } else {
                Text(playbackLabel)
                    .bitchatFont(size: 13)
                    .foregroundColor(palette.secondary)
            }

            if let onCancel = onCancel, isSending {
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.bitchatSystem(size: 12, weight: .bold))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.red.opacity(0.9)))
                        .foregroundColor(.white)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    String(localized: "media.accessibility.cancel_send", comment: "Accessibility label for the cancel button on an in-flight media send")
                )
                .accessibilityIdentifier("bitchat.voice_note.cancel_send")
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(backgroundColor)
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.3 : 0.1), radius: 6, x: 0, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(borderColor, lineWidth: 1)
        )
        .task {
            let initial = waveformLoader.beginInitialLoad(for: url, playback: playback)
            if initial.appliedCached {
                return
            }
            // Defer cold decode briefly to let scroll settle after view appears
            try? await Task.sleep(nanoseconds: 100_000_000) // 0.1s
            guard !Task.isCancelled else { return }
            await waveformLoader.completeDeferredLoad(
                for: url,
                expectedGeneration: initial.generation,
                playback: playback
            )
        }
        .onChange(of: url) { _, newValue in
            playback.replaceURL(newValue)
            waveformLoader.loadReplacement(for: newValue, playback: playback)
        }
        .onDisappear {
            playback.stop()
        }
    }
}
