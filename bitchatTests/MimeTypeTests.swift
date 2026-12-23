//
// MimeTypeTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitNostrCore
import Testing
import Foundation
@testable import bitchat

// MARK: - MimeType Mapping and Signature Tests

struct MimeTypeTests {

    // MARK: MIME → Enum Parsing + Default Extension
    @Test(arguments: [
        ("image/jpeg", MimeType.jpeg, "jpg"),
        ("image/jpg", MimeType.jpeg, "jpg"),
        ("  IMAGE/JPG  ", MimeType.jpeg, "jpg"),
        ("image/png", MimeType.png, "png"),
        ("image/gif", MimeType.gif, "gif"),
        ("image/webp", MimeType.webp, "webp"),
        ("audio/mp4", MimeType.mp4Audio, "m4a"),
        ("audio/m4a", MimeType.m4a, "m4a"),
        ("audio/x-m4a", MimeType.m4a, "m4a"),
        ("audio/aac", MimeType.aac, "m4a"),
        ("audio/mpeg", MimeType.mpeg, "mp3"),
        ("audio/mp3", MimeType.mp3, "mp3"),
        ("audio/wav", MimeType.wav, "wav"),
        ("audio/x-wav", MimeType.xWav, "wav"),
        ("audio/ogg", MimeType.ogg, "ogg"),
        ("application/pdf", MimeType.pdf, "pdf"),
        ("application/octet-stream", MimeType.octetStream, "bin"),
        ("  APPLICATION/OCTET-STREAM  ", MimeType.octetStream, "bin")
    ])
    func mimeTypeParsingAndExtensions(
        mimeString: String,
        expectedType: MimeType,
        expectedExt: String
    ) throws {
        guard let mime = MimeType(mimeString) else {
            Issue.record("Failed to parse \(mimeString)")
            return
        }

        #expect(mime == expectedType, "Expected \(expectedType) for \(mimeString)")
        #expect(mime.mimeString == expectedType.mimeString)
        #expect(mime.defaultExtension == expectedExt)
        #expect(mime.isAllowed)
    }

    @Test(arguments: [
        "text/html",
        "text/plain",
        "image/svg+xml",
        "application/javascript",
        "application/x-msdownload",
        "application/x-mach-binary",
        "video/mp4",
        "totally/fake",
        "",
        "   ",
        "text/html; charset=utf-8",
        "application/octet-stream; name=evil.exe"
    ])
    func disallowedAndUnknownMimeTypesAreRejected(mimeString: String) {
        #expect(MimeType(mimeString) == nil, "Disallowed or unknown MIME '\(mimeString)' must not resolve")
    }

    @Test func nilMimeTypeReturnsNil() {
        #expect(MimeType(nil) == nil)
    }

    // MARK: - File Signature Validation
    @Test(arguments: [
        // === Image types ===
        (MimeType.jpeg, [0xFF, 0xD8, 0xFF]),
        (MimeType.png, [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
        (MimeType.gif, [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]), // "GIF89a"
        (MimeType.webp, [0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00,
                         0x57, 0x45, 0x42, 0x50]),             // "RIFF....WEBP"

        // === Audio types ===
        (MimeType.mp4Audio, [0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70,
                             0x4D, 0x34, 0x41, 0x20, 0x00, 0x00, 0x00, 0x00,
                             0x4D, 0x34, 0x41, 0x20, 0x6D, 0x70, 0x34, 0x32]), // ISO BMFF ftypM4A
        (MimeType.m4a, [0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70,
                        0x69, 0x73, 0x6F, 0x6D, 0x00, 0x00, 0x02, 0x00,
                        0x69, 0x73, 0x6F, 0x6D]),                              // ISO BMFF ftypisom
        (MimeType.aac, [0xFF, 0xF1, 0x5C, 0x40, 0x01, 0x1F, 0xFC, 0x00]),      // ADTS AAC (frame len 8)
        (MimeType.mp3, [0x49, 0x44, 0x33]),                   // "ID3"
        (MimeType.wav, [0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00,
                         0x57, 0x41, 0x56, 0x45]),             // "RIFF....WAVE"
        (MimeType.ogg, [0x4F, 0x67, 0x67, 0x53]),             // "OggS"

        // === Application types ===
        (MimeType.pdf, [0x25, 0x50, 0x44, 0x46])              // "%PDF"
    ])
    func validSignatures(mime: MimeType, bytes: [UInt8]) throws {
        let data = Data(bytes)
        #expect(mime.matches(data: data),
                "Expected \(mime.mimeString) to match its signature")
    }

    // MARK: - Slices

    @Test func matchesReadsASliceFromItsOwnStart() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let slice = (Data([0xFF, 0xD8, 0xFF, 0x00]) + png).dropFirst(4)
        #expect(slice.startIndex == 4)
        #expect(MimeType.png.matches(data: slice))
        #expect(!MimeType.jpeg.matches(data: slice))
    }

    @Test func loRaEncoderAcceptsASlice() throws {
        let body = Data((0..<48).map { UInt8($0) })
        let slice = (Data(repeating: 0xEE, count: 7) + body).dropFirst(7)
        let frames = try #require(LoRaFrameCodec.encodeRawPayload(slice, maxAirFrameBytes: 200, packetIDOverride: 1))
        #expect(frames.map(\.payload) == [body])
    }

    @Test func nip44UnpadAcceptsASlice() throws {
        let padded = Data([0x00, 0x02]) + Data("hi".utf8) + Data(count: 30)
        let slice = (Data(repeating: 0xEE, count: 5) + padded).dropFirst(5)
        #expect(try NIP44v2.unpad(slice) == NIP44v2.unpad(padded))
    }

    // MARK: - Negative Tests
    @Test func invalidDataDoesNotMatch() throws {
        let badData = Data(repeating: 0x00, count: 16)
        for mime in MimeType.allCases where mime != .octetStream {
            #expect(!mime.matches(data: badData),
                    "Unexpectedly matched \(mime.mimeString) with zeroed data")
        }
    }

    @Test func cafContainerAndArbitraryPaddingRejectedForAudioMimes() throws {
        // Previously audio/mp4, audio/m4a, and audio/aac only checked data.count > 100,
        // letting a 268-byte CAF file pass as an M4A voice note.
        let cafPrefix = Data("caff".utf8) + Data(repeating: 0x00, count: 264)
        let arbitrary = Data(repeating: 0x41, count: 268)

        for mime in [MimeType.mp4Audio, .m4a, .aac, .mp3, .mpeg, .wav, .xWav, .ogg] {
            #expect(!mime.matches(data: cafPrefix), "CAF should not match \(mime.mimeString)")
            #expect(!mime.matches(data: arbitrary), "Arbitrary bytes should not match \(mime.mimeString)")
        }
    }

    // MARK: - Octet-stream (generic binary)
    @Test func octetStreamAlwaysMatches() throws {
        let randomData = Data([0x00, 0x11, 0x22, 0x33])
        #expect(MimeType.octetStream.matches(data: randomData),
                "application/octet-stream should always be considered valid")
    }
}
