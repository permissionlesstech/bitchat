//
// PTTAudioTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Testing
import AVFoundation
import Foundation
@testable import bitchat

struct PTTAudioTests {
    // MARK: - ADTS framing

    @Test func adtsHeaderEncodesFrameLengthAndFormat() {
        let payload = Data(repeating: 0xAB, count: 100)
        let framed = ADTSFramer.frame(payload)
        #expect(framed.count == 107)

        // Syncword + MPEG-4 + layer 00 + no CRC.
        #expect(framed[0] == 0xFF)
        #expect(framed[1] == 0xF1)
        // AAC-LC (01), sampling index 8 (16 kHz), channel config 1.
        #expect(framed[2] == 0x60)
        #expect(framed[3] == 0x40 | UInt8((107 >> 11) & 0x3))
        #expect(framed[4] == UInt8((107 >> 3) & 0xFF))
        #expect(framed[5] == UInt8((107 & 0x7) << 5) | 0x1F)
        #expect(framed[6] == 0xFC)
        #expect(Data(framed.dropFirst(7)) == payload)
    }

    @Test func adtsStreamIsReadableByCoreAudio() throws {
        // A receiver persists bursts as ADTS .aac; the file must be openable
        // by the same machinery the voice-note UI uses (AVAudioFile).
        let frames = try encodeSineFrames(seconds: 0.5)
        #expect(frames.count >= 4)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ptt-test-\(UUID().uuidString).aac")
        defer { try? FileManager.default.removeItem(at: url) }
        var stream = Data()
        for frame in frames {
            stream.append(ADTSFramer.frame(frame))
        }
        try stream.write(to: url)

        let file = try AVAudioFile(forReading: url)
        #expect(file.length > 0)
    }

    // MARK: - Codec round trip

    @Test func encoderProducesRealtimeSizedFrames() throws {
        let frames = try encodeSineFrames(seconds: 1.0)
        // 1 s of 64 ms frames ≈ 15 (allow encoder priming slack).
        #expect(frames.count >= 10)
        // ~16 kbps -> ~130 bytes/frame; all frames must fit the wire budget.
        for frame in frames {
            #expect(frame.count > 0)
            #expect(frame.count < TransportConfig.pttMaxBurstContentBytes)
        }
    }

    @Test func decoderRoundTripsEncodedAudio() throws {
        let frames = try encodeSineFrames(seconds: 0.5)
        let decoder = try #require(PTTFrameDecoder())

        var decodedSamples = 0
        var energy: Float = 0
        for frame in frames {
            guard let pcm = decoder.decode(frame) else { continue } // priming
            decodedSamples += Int(pcm.frameLength)
            if let channel = pcm.floatChannelData?[0] {
                for i in 0..<Int(pcm.frameLength) {
                    energy += abs(channel[i])
                }
            }
        }
        // Most of the audio must decode, and it must not be silence.
        #expect(decodedSamples >= 4 * Int(PTTAudioFormat.samplesPerFrame))
        #expect(energy > 1)
    }

    @Test func encoderAndDecoderReuseScratchBuffersAcrossChunks() throws {
        let encoder = try #require(PTTFrameEncoder())
        let decoder = try #require(PTTFrameDecoder())
        let format = try #require(PTTAudioFormat.pcmFormat)
        let chunkFrames = AVAudioFrameCount(0.2 * PTTAudioFormat.sampleRate)

        var totalDecodedSamples = 0
        for chunk in 0..<4 {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames))
            buffer.frameLength = chunkFrames
            let channel = try #require(buffer.floatChannelData?[0])
            let baseIndex = chunk * Int(chunkFrames)
            for i in 0..<Int(chunkFrames) {
                channel[i] = sinf(2 * .pi * 440 * Float(baseIndex + i) / Float(PTTAudioFormat.sampleRate)) * 0.5
            }
            for frame in encoder.encode(buffer) {
                if let pcm = decoder.decode(frame) {
                    totalDecodedSamples += Int(pcm.frameLength)
                }
            }
        }
        #expect(totalDecodedSamples >= 8 * Int(PTTAudioFormat.samplesPerFrame))
    }

    @Test func resamplerConsumesEachMicrophoneChunkOnce() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let resampler = try #require(PTTInputResampler(inputFormat: format))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        input.frameLength = input.frameCapacity
        let channel = try #require(input.floatChannelData?[0])
        var totalFrames = 0
        for amplitude: Float in [0.5, -0.5] {
            channel.update(repeating: amplitude, count: Int(input.frameLength))
            let output = try #require(resampler.resample(input))
            totalFrames += Int(output.frameLength)
            let samples = try #require(output.floatChannelData?[0])
            #expect(abs(samples[Int(output.frameLength) / 2] - amplitude) < 0.01)
        }
        // Priming can shift samples between calls. Two 100 ms chunks at 16 kHz
        // yield at most 3,200 frames, even with extra output buffer capacity.
        #expect(totalFrames > 1_600)
        #expect(totalFrames <= 3_200)
    }

    // MARK: - Capture PCM copy

    @Test func copyPCMBufferProducesIndependentCopy() throws {
        let format = try #require(PTTAudioFormat.pcmFormat)
        let frames: AVAudioFrameCount = 64
        let source = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        source.frameLength = frames
        let srcChannel = try #require(source.floatChannelData?[0])
        for i in 0..<Int(frames) {
            srcChannel[i] = Float(i) * 0.01
        }

        let copy = try #require(PTTCaptureEngine.copyPCMBuffer(source))
        #expect(copy.frameLength == frames)
        let dstChannel = try #require(copy.floatChannelData?[0])
        for i in 0..<Int(frames) {
            #expect(dstChannel[i] == Float(i) * 0.01)
            // Mutate source after copy to prove storage is independent.
            srcChannel[i] = -999
        }
        for i in 0..<Int(frames) {
            #expect(dstChannel[i] == Float(i) * 0.01)
        }
    }

    private final class OversizedByteCountPCMBuffer: AVAudioPCMBuffer {
        private let backingSamples: UnsafeMutablePointer<Float>
        private let customBufferList: UnsafeMutablePointer<AudioBufferList>

        init?(pcmFormat format: AVAudioFormat, frameCapacity: AVAudioFrameCount, reportedByteSize: UInt32) {
            let sampleCount = max(Int(frameCapacity), Int(reportedByteSize) / MemoryLayout<Float>.size + 1)
            let samples = UnsafeMutablePointer<Float>.allocate(capacity: sampleCount)
            samples.initialize(repeating: 0, count: sampleCount)
            let list = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
            list.initialize(to: AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: format.channelCount,
                    mDataByteSize: reportedByteSize,
                    mData: UnsafeMutableRawPointer(samples)
                )
            ))
            self.backingSamples = samples
            self.customBufferList = list
            super.init(pcmFormat: format, frameCapacity: frameCapacity)
        }

        deinit {
            customBufferList.deinitialize(count: 1)
            customBufferList.deallocate()
            backingSamples.deallocate()
        }

        override var mutableAudioBufferList: UnsafeMutablePointer<AudioBufferList> {
            customBufferList
        }
    }

    @Test func copyPCMBufferRejectsOversizedSourceByteCount() throws {
        let format = try #require(PTTAudioFormat.pcmFormat)
        let frameLength: AVAudioFrameCount = 16
        let expectedBytes = UInt32(Int(frameLength) * MemoryLayout<Float>.size)
        let source = try #require(OversizedByteCountPCMBuffer(
            pcmFormat: format,
            frameCapacity: 64,
            reportedByteSize: expectedBytes * 2
        ))
        source.frameLength = frameLength

        #expect(PTTCaptureEngine.copyPCMBuffer(source) == nil)
    }

    #if os(iOS)
    private final class RecordingPTTFileManager: FileManager {
        private let lock = NSLock()
        private var attributesByPath: [String: [FileAttributeKey: Any]] = [:]

        override func setAttributes(
            _ attributes: [FileAttributeKey: Any],
            ofItemAtPath path: String
        ) throws {
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            lock.withLock {
                attributesByPath[standardized] = attributes
            }
            try super.setAttributes(attributes, ofItemAtPath: path)
        }

        func recordedAttributes(for url: URL) -> [FileAttributeKey: Any]? {
            lock.withLock {
                attributesByPath[url.standardizedFileURL.path]
            }
        }
    }
    #endif

    @Test func makeCaptureOutputFileExcludesFromBackupAndAppliesProtection() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ptt-output-protection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let outputURL = directory.appendingPathComponent("voice_test.m4a", isDirectory: false)
        let format = try #require(PTTAudioFormat.pcmFormat)
        #if os(iOS)
        let fileManager = RecordingPTTFileManager()
        #else
        let fileManager = FileManager.default
        #endif

        _ = try PTTCaptureEngine.makeCaptureOutputFile(
            at: outputURL,
            pcmFormat: format,
            fileManager: fileManager
        )

        #expect(FileManager.default.fileExists(atPath: outputURL.path))
        let excluded = try outputURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        #expect(excluded == true)
        #if os(iOS)
        let protection = fileManager.recordedAttributes(for: outputURL)?[.protectionKey] as? FileProtectionType
        #expect(protection == .completeUntilFirstUserAuthentication)
        #endif
    }

    @Test func inputTapBlockRunsSafelyOffMainThread() throws {
        // CoreAudio invokes AVAudioInputNode.installTap on its real-time audio
        // render thread. Under Swift 6, the tap block must be nonisolated so
        // invoking it off the main thread never trips _dispatch_assert_queue_fail.
        let engine = PTTCaptureEngine()
        let tapBlock = engine.makeInputTapBlock(generation: 1)
        let format = try #require(PTTAudioFormat.pcmFormat)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64))
        buffer.frameLength = 64
        let timestamp = AVAudioTime(sampleTime: 0, atRate: PTTAudioFormat.sampleRate)
        nonisolated(unsafe) let boxedTap = tapBlock
        nonisolated(unsafe) let boxedBuffer = buffer
        nonisolated(unsafe) let boxedTime = timestamp

        let completed = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            boxedTap(boxedBuffer, boxedTime)
            completed.signal()
        }
        #expect(completed.wait(timeout: .now() + 5) == .success)
    }

    // MARK: - Helpers

    private func encodeSineFrames(seconds: Double) throws -> [Data] {
        let encoder = try #require(PTTFrameEncoder())
        let format = try #require(PTTAudioFormat.pcmFormat)
        let totalFrames = AVAudioFrameCount(seconds * PTTAudioFormat.sampleRate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames))
        buffer.frameLength = totalFrames
        let channel = try #require(buffer.floatChannelData?[0])
        for i in 0..<Int(totalFrames) {
            channel[i] = sinf(2 * .pi * 440 * Float(i) / Float(PTTAudioFormat.sampleRate)) * 0.5
        }
        return encoder.encode(buffer)
    }
}
