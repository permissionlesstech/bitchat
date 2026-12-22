import AVFoundation
import Foundation

/// Deterministic, spec-compliant audio fixtures for media-ingest and Blossom tests.
enum TestAudioFixtures {
    /// Builds a valid minimal 16-bit mono PCM RIFF/WAVE container that passes
    /// both `MimeType.wav.matches(data:)` and `AudioContainerValidator.validate`.
    static func makeWAV(
        sampleRate: UInt32 = 16_000,
        sampleCount: Int = 160,
        frequencyScale: Double = 0.2
    ) -> Data {
        let count = max(1, sampleCount)
        let dataSize = UInt32(count * 2)
        let riffSize = 36 + dataSize
        let byteRate = sampleRate * 2

        var wav = Data(capacity: Int(44 + dataSize))
        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        withUnsafeBytes(of: riffSize.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        withUnsafeBytes(of: UInt32(16).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) } // PCM
        withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) } // mono
        withUnsafeBytes(of: sampleRate.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: byteRate.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(2).littleEndian) { wav.append(contentsOf: $0) } // blockAlign
        withUnsafeBytes(of: UInt16(16).littleEndian) { wav.append(contentsOf: $0) } // bitsPerSample
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        withUnsafeBytes(of: dataSize.littleEndian) { wav.append(contentsOf: $0) }
        for index in 0..<count {
            let sample = Int16(sin(Double(index) * frequencyScale) * 12_000)
            withUnsafeBytes(of: sample.littleEndian) { wav.append(contentsOf: $0) }
        }
        return wav
    }

    /// Encodes a genuine minimal AAC-LC `.m4a` container in memory via CoreAudio
    /// that passes `MimeType.mp4Audio.matches(data:)` and `AudioContainerValidator.validate`.
    static func makeM4A(
        sampleRate: Double = 16_000,
        frameCount: AVAudioFrameCount = 1_024,
        frequencyScale: Float = 0.15
    ) throws -> Data {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-fixture-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        guard let pcmFormat = AVAudioFormat(
            standardFormatWithSampleRate: sampleRate,
            channels: 1
        ),
        let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frameCount) else {
            throw NSError(domain: "TestAudioFixtures", code: 1)
        }
        buffer.frameLength = frameCount
        if let channel = buffer.floatChannelData?[0] {
            for i in 0..<Int(frameCount) {
                channel[i] = sin(Float(i) * frequencyScale) * 0.25
            }
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000
        ]
        do {
            let file = try AVAudioFile(
                forWriting: tempURL,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try file.write(from: buffer)
        }
        return try Data(contentsOf: tempURL)
    }
}
