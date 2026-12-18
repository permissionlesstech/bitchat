import Accelerate
import AVFoundation
import Foundation
import BitLogger

/// Generates and caches downsampled waveforms (and durations) for audio files so
/// UI rendering is cheap and never opens an audio file twice.
final class WaveformCache: @unchecked Sendable {
    static let shared = WaveformCache()

    /// Hard bounds on decoded waveform work so a crafted audio header cannot
    /// overflow `AVAudioFrameCount` or allocate an unbounded PCM buffer.
    static let maxWaveformDurationSeconds: TimeInterval = 600
    static let maxWaveformFrames: Int64 = 30_000_000
    private static let chunkFrameCapacity: AVAudioFrameCount = 8_192

    private struct CacheEntry {
        var waveform: [Float]
        var duration: TimeInterval
        var lastAccess: CFAbsoluteTime
    }

    private typealias Completion = @MainActor @Sendable ([Float], TimeInterval) -> Void

    /// One background compute per canonical URL. `token` identifies the
    /// current compute, so a result from a compute that a purge restarted is
    /// dropped.
    private struct InFlightCompute {
        let token: UInt64
        let url: URL
        let bins: Int
        var completions: [Completion]
    }

    private let queue = DispatchQueue(label: "com.bitchat.waveform-cache", attributes: .concurrent)
    private var cache: [URL: CacheEntry] = [:]
    private var inFlight: [URL: InFlightCompute] = [:]
    private var nextInFlightToken: UInt64 = 0
    private var wipeGeneration: UInt64 = 0
    private let maxCacheSize = 256  // ~120 KB total at 120 bins/entry
    private let computeWaveformAndDurationHandler: @Sendable (URL, Int) -> (waveform: [Float], duration: TimeInterval)?
    private let onPostComputeBarrier: (@Sendable () -> Void)?

    private static func canonicalURL(_ url: URL) -> URL {
        ImageDownsampler.canonicalFileURL(for: url)
    }

    init(
        computeHandler: (@Sendable (URL, Int) -> (waveform: [Float], duration: TimeInterval)?)? = nil,
        onPostComputeBarrier: (@Sendable () -> Void)? = nil
    ) {
        self.computeWaveformAndDurationHandler = computeHandler ?? { url, bins in
            WaveformCache.computeWaveformAndDuration(url: url, bins: bins)
        }
        self.onPostComputeBarrier = onPostComputeBarrier
    }

    func cachedWaveform(for url: URL) -> [Float]? {
        let key = Self.canonicalURL(url)
        return queue.sync {
            cache[key]?.waveform
        }
    }

    func cachedDuration(for url: URL) -> TimeInterval? {
        let key = Self.canonicalURL(url)
        return queue.sync {
            cache[key]?.duration
        }
    }

    func waveform(for url: URL, bins: Int = 120, completion: @escaping @MainActor @Sendable ([Float]) -> Void) {
        waveformAndDuration(for: url, bins: bins) { samples, _ in
            completion(samples)
        }
    }

    func waveformAndDuration(
        for url: URL,
        bins: Int = 120,
        completion: @escaping @MainActor @Sendable ([Float], TimeInterval) -> Void
    ) {
        let key = Self.canonicalURL(url)
        queue.async(flags: .barrier) { [weak self] in
            guard let self = self else { return }

            if var entry = self.cache[key] {
                entry.lastAccess = CFAbsoluteTimeGetCurrent()
                self.cache[key] = entry
                let samples = entry.waveform
                let duration = entry.duration
                DispatchQueue.main.async { completion(samples, duration) }
                return
            }

            // Coalesce concurrent requests for the same URL (e.g. fast scroll reuse).
            if self.inFlight[key] != nil {
                self.inFlight[key]?.completions.append(completion)
                return
            }
            self.startComputeLocked(key: key, url: url, bins: bins, completions: [completion])
        }
    }

    /// Starts a background compute for `key`. Call only from a barrier block on `queue`.
    private func startComputeLocked(key: URL, url: URL, bins: Int, completions: [Completion]) {
        nextInFlightToken &+= 1
        let token = nextInFlightToken
        let generation = wipeGeneration
        inFlight[key] = InFlightCompute(token: token, url: url, bins: bins, completions: completions)
        let handler = computeWaveformAndDurationHandler

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let computed = handler(url, bins)

            self.queue.async(flags: .barrier) { [weak self] in
                guard let self = self else { return }
                defer { self.onPostComputeBarrier?() }
                guard self.wipeGeneration == generation,
                      self.inFlight[key]?.token == token else {
                    return
                }
                let waiters = self.inFlight.removeValue(forKey: key)?.completions ?? []
                guard let computed else {
                    DispatchQueue.main.async {
                        for waiter in waiters { waiter([], 0) }
                    }
                    return
                }

                if self.cache.count >= self.maxCacheSize,
                   let oldest = self.cache.min(by: { $0.value.lastAccess < $1.value.lastAccess }) {
                    self.cache.removeValue(forKey: oldest.key)
                }

                self.cache[key] = CacheEntry(
                    waveform: computed.waveform,
                    duration: computed.duration,
                    lastAccess: CFAbsoluteTimeGetCurrent()
                )
                DispatchQueue.main.async {
                    for waiter in waiters { waiter(computed.waveform, computed.duration) }
                }
            }
        }
    }

    /// Drops the cached waveform for `url`. A purge means the file changed or
    /// is gone, so requests that are still waiting are answered from a fresh
    /// compute of the file as it is now. For a deleted file that compute fails
    /// and they get `([], 0)`. `resetForPanic()` answers them empty at once.
    func purge(url: URL) {
        let key = Self.canonicalURL(url)
        queue.sync(flags: .barrier) {
            cache.removeValue(forKey: key)
            guard let pending = inFlight[key] else { return }
            startComputeLocked(key: key, url: pending.url, bins: pending.bins, completions: pending.completions)
        }
    }

    func resetForPanic() {
        queue.sync(flags: .barrier) {
            wipeGeneration &+= 1
            cache.removeAll(keepingCapacity: false)
            let waiters = inFlight.values.flatMap(\.completions)
            inFlight.removeAll(keepingCapacity: false)
            if !waiters.isEmpty {
                DispatchQueue.main.async {
                    for waiter in waiters { waiter([], 0) }
                }
            }
        }
    }

    static func computeWaveform(url: URL, bins: Int) -> [Float]? {
        computeWaveformAndDuration(url: url, bins: bins)?.waveform
    }

    static func computeWaveformAndDuration(
        url: URL,
        bins: Int
    ) -> (waveform: [Float], duration: TimeInterval)? {
        guard bins > 0 else { return nil }
        // Use autoreleasepool to manage memory from audio buffer allocations
        return autoreleasepool {
            do {
                let audioFile = try AVAudioFile(forReading: url)
                let format = audioFile.processingFormat
                let channelCount = Int(format.channelCount)
                let sampleRate = format.sampleRate
                guard channelCount > 0, sampleRate.isFinite, sampleRate > 0 else {
                    return nil
                }

                let rawLength = audioFile.length
                let duration = Double(rawLength) / sampleRate
                guard rawLength > 0,
                      rawLength <= maxWaveformFrames,
                      duration <= maxWaveformDurationSeconds,
                      let totalFrames = AVAudioFrameCount(exactly: rawLength) else {
                    SecureLogger.warning(
                        "Waveform rejected audio with out-of-range length (\(rawLength) frames at \(sampleRate) Hz) for \(url.lastPathComponent)",
                        category: .security
                    )
                    return nil
                }

                let bufferCapacity = min(totalFrames, chunkFrameCapacity)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: bufferCapacity) else {
                    return nil
                }

                let totalFrameCount = Int(totalFrames)
                let samplesPerBin = max(1, totalFrameCount / bins)
                var binSums = Array(repeating: Double(0), count: bins)
                var binCounts = Array(repeating: 0, count: bins)
                var frameCursor = 0
                let invChannels = 1.0 / Double(channelCount)

                while frameCursor < totalFrameCount {
                    let remaining = totalFrameCount - frameCursor
                    let framesToRead = min(chunkFrameCapacity, AVAudioFrameCount(remaining))
                    buffer.frameLength = 0
                    try audioFile.read(into: buffer, frameCount: framesToRead)

                    let readFrames = Int(buffer.frameLength)
                    guard readFrames > 0, let channelData = buffer.floatChannelData else {
                        break
                    }

                    // Process contiguous slices per bin using Accelerate vDSP_meamgv
                    // (SIMD mean magnitude) instead of scalar per-sample fabsf loops.
                    var localOffset = 0
                    while localOffset < readFrames {
                        let globalFrame = frameCursor + localOffset
                        let bin = min(bins - 1, globalFrame / samplesPerBin)
                        let sliceLen: Int
                        if bin == bins - 1 {
                            sliceLen = readFrames - localOffset
                        } else {
                            let nextBinStart = (bin + 1) * samplesPerBin
                            sliceLen = min(readFrames - localOffset, nextBinStart - globalFrame)
                        }
                        var channelMeanSum: Double = 0
                        for channel in 0..<channelCount {
                            var meanMag: Float = 0
                            vDSP_meamgv(
                                channelData[channel].advanced(by: localOffset),
                                1,
                                &meanMag,
                                vDSP_Length(sliceLen)
                            )
                            channelMeanSum += Double(meanMag)
                        }
                        binSums[bin] += channelMeanSum * invChannels * Double(sliceLen)
                        binCounts[bin] += sliceLen
                        localOffset += sliceLen
                    }

                    frameCursor += readFrames
                }

                guard frameCursor > 0 else { return nil }

                var magnitudes: [Float] = Array(repeating: 0, count: bins)
                for bin in 0..<bins where binCounts[bin] > 0 {
                    magnitudes[bin] = Float(binSums[bin] / Double(binCounts[bin]))
                }

                if let maxMagnitude = magnitudes.max(), maxMagnitude > 0 {
                    let invMax = 1.0 / maxMagnitude
                    for i in 0..<bins {
                        magnitudes[i] = min(magnitudes[i] * invMax, 1.0)
                    }
                }
                return (magnitudes, duration)
            } catch {
                SecureLogger.error("Waveform extraction failed for \(url.lastPathComponent): \(error)", category: .voice)
                return nil
            }
        }
    }
}
