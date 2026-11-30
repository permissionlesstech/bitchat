//
// TLVCodingTests.swift
// BitFoundationTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import BitFoundation

/// The shared TLV reader and writer behind the wire decoders. Each decoder
/// chooses what a leftover shorter than a TLV header means, so both rules
/// and the byte layout are pinned here.
struct TLVCodingTests {
    private struct Entry: Equatable {
        let type: UInt8
        let value: Data
    }

    private struct ReadResult: Equatable {
        var entries: [Entry] = []
        var malformed = false
    }

    private func readAll(
        _ data: Data,
        _ width: TLVLengthWidth,
        tolerant: Bool = false,
        startOffset: Int = 0
    ) -> ReadResult {
        var reader = TLVReader(data, lengthWidth: width, startOffset: startOffset)
        var result = ReadResult()
        while true {
            switch reader.next(allowTrailingHeaderRemainder: tolerant) {
            case .end:
                return result
            case .malformed:
                result.malformed = true
                return result
            case .entry(let type, let value):
                result.entries.append(Entry(type: type, value: Data(value)))
            }
        }
    }

    @Test func writerUsesOneAndTwoByteLengths() {
        var short = TLVWriter(lengthWidth: .oneByte)
        short.append(0x01, Data([0xAA, 0xBB]))
        short.append(0x02, byte: 0x07)
        short.append(0x03, bigEndian: UInt16(0x0102))
        #expect(short.data == Data([0x01, 0x02, 0xAA, 0xBB, 0x02, 0x01, 0x07, 0x03, 0x02, 0x01, 0x02]))

        var long = TLVWriter(lengthWidth: .twoBytes, prefix: Data([0x09]))
        long.append(0x01, Data([0xAA, 0xBB]))
        long.append(0x02, byte: 0x07)
        #expect(long.data == Data([0x09, 0x01, 0x00, 0x02, 0xAA, 0xBB, 0x02, 0x00, 0x01, 0x07]))
    }

    @Test func readerReturnsWrittenEntriesInOrder() {
        for width in [TLVLengthWidth.oneByte, .twoBytes] {
            var writer = TLVWriter(lengthWidth: width)
            writer.append(0x01, Data([0xAA]))
            writer.append(0x7F, Data())
            writer.append(0x02, Data([0xBB, 0xCC]))
            let expected = ReadResult(entries: [
                Entry(type: 0x01, value: Data([0xAA])),
                Entry(type: 0x7F, value: Data()),
                Entry(type: 0x02, value: Data([0xBB, 0xCC]))
            ])
            #expect(readAll(writer.data, width) == expected)
            #expect(readAll(writer.data, width, tolerant: true) == expected)
        }
    }

    @Test func leftoverShorterThanAHeaderIsMalformedByDefault() {
        let first = Entry(type: 0x01, value: Data([0xAA]))
        // One-byte lengths: the header is 2 bytes, so 1 spare byte is short.
        #expect(readAll(Data([0x01, 0x01, 0xAA, 0x7F]), .oneByte)
            == ReadResult(entries: [first], malformed: true))
        // Two-byte lengths: the header is 3 bytes, so 1 or 2 spare bytes are short.
        #expect(readAll(Data([0x01, 0x00, 0x01, 0xAA, 0x7F]), .twoBytes)
            == ReadResult(entries: [first], malformed: true))
        #expect(readAll(Data([0x01, 0x00, 0x01, 0xAA, 0x7F, 0x00]), .twoBytes)
            == ReadResult(entries: [first], malformed: true))
    }

    @Test func leftoverShorterThanAHeaderEndsWhenTolerated() {
        let first = Entry(type: 0x01, value: Data([0xAA]))
        #expect(readAll(Data([0x01, 0x01, 0xAA, 0x7F]), .oneByte, tolerant: true)
            == ReadResult(entries: [first]))
        #expect(readAll(Data([0x01, 0x00, 0x01, 0xAA, 0x7F]), .twoBytes, tolerant: true)
            == ReadResult(entries: [first]))
        #expect(readAll(Data([0x01, 0x00, 0x01, 0xAA, 0x7F, 0x00]), .twoBytes, tolerant: true)
            == ReadResult(entries: [first]))
    }

    @Test func truncatedValueIsMalformedInBothModes() {
        for tolerant in [false, true] {
            // Each header declares 3 value bytes, and only 1 follows.
            #expect(readAll(Data([0x01, 0x03, 0xAA]), .oneByte, tolerant: tolerant)
                == ReadResult(malformed: true))
            #expect(readAll(Data([0x01, 0x00, 0x03, 0xAA]), .twoBytes, tolerant: tolerant)
                == ReadResult(malformed: true))
        }
    }

    @Test func readerHonoursSliceStartIndexAndStartOffset() {
        let entry = Entry(type: 0x01, value: Data([0xAA]))
        let padded = Data([0xFF, 0xFF, 0x01, 0x01, 0xAA])
        // A slice keeps its parent's indices, so it starts at index 2.
        #expect(readAll(padded.dropFirst(2), .oneByte) == ReadResult(entries: [entry]))
        // startOffset skips a version byte before the first TLV.
        #expect(readAll(Data([0x01, 0x01, 0x01, 0xAA]), .oneByte, startOffset: 1)
            == ReadResult(entries: [entry]))
        // A start offset past the end reads nothing.
        #expect(readAll(Data([0x01]), .oneByte, startOffset: 5) == ReadResult())
    }

    @Test func bigEndianHelpersUseTheExactWidth() {
        var encoded = Data()
        encoded.appendBigEndian(UInt32(256))
        #expect(encoded == Data([0x00, 0x00, 0x01, 0x00]))
        #expect(Data([0x01, 0x02]).readBigEndian(UInt16.self) == 0x0102)
        #expect(Data([0x00, 0x00, 0x01, 0x00]).readBigEndian(UInt32.self) == 256)
        #expect(Data([0x01]).readBigEndian(UInt16.self) == nil)
        #expect(Data([0x01, 0x02, 0x03]).readBigEndian(UInt16.self) == nil)
    }
}
