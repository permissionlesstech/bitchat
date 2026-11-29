//
// CompressionUtil.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Darwin
import struct Foundation.Data
private import Compression

private final class ZlibScratchBuffers {
    private static let encodeKey: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key) { ptr in
            free(ptr)
        }
        return key
    }()

    private static let decodeKey: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key) { ptr in
            free(ptr)
        }
        return key
    }()

    private static let encodeSize = compression_encode_scratch_buffer_size(COMPRESSION_ZLIB)
    private static let decodeSize = compression_decode_scratch_buffer_size(COMPRESSION_ZLIB)

    static func encodeScratch() -> UnsafeMutableRawPointer? {
        if let existing = pthread_getspecific(encodeKey) {
            return existing
        }
        guard encodeSize > 0, let allocated = malloc(encodeSize) else { return nil }
        pthread_setspecific(encodeKey, allocated)
        return allocated
    }

    static func decodeScratch() -> UnsafeMutableRawPointer? {
        if let existing = pthread_getspecific(decodeKey) {
            return existing
        }
        guard decodeSize > 0, let allocated = malloc(decodeSize) else { return nil }
        pthread_setspecific(decodeKey, allocated)
        return allocated
    }
}

struct CompressionUtil {
    // Compression threshold - don't compress if data is smaller than this
    static let compressionThreshold = 100 // bytes

    // Compress data using zlib algorithm (most compatible)
    static func compress(_ data: Data) -> Data? {
        // Skip compression for small data
        let srcCount = data.count
        guard srcCount >= compressionThreshold else { return nil }

        guard let rawDest = malloc(srcCount) else { return nil }
        let destPtr = rawDest.assumingMemoryBound(to: UInt8.self)
        let scratch = ZlibScratchBuffers.encodeScratch()

        let compressedSize = data.withUnsafeBytes { sourceBuffer -> Int in
            guard let sourcePtr = sourceBuffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(
                destPtr, srcCount,
                sourcePtr, srcCount,
                scratch, COMPRESSION_ZLIB
            )
        }

        guard compressedSize > 0 && compressedSize < srcCount else {
            free(rawDest)
            return nil
        }

        // Trim without extra copy for typical BLE frames; copy only if we'd retain >4KB of slack.
        if srcCount - compressedSize > 4096 {
            let trimmed = Data(bytes: rawDest, count: compressedSize)
            free(rawDest)
            return trimmed
        }
        return Data(bytesNoCopy: rawDest, count: compressedSize, deallocator: .free)
    }

    // Decompress zlib compressed data
    static func decompress(_ compressedData: Data, originalSize: Int) -> Data? {
        guard originalSize > 0, !compressedData.isEmpty else { return nil }
        return compressedData.withUnsafeBytes { sourceBuffer -> Data? in
            guard let sourcePtr = sourceBuffer.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return decompress(sourcePtr, sourceCount: compressedData.count, originalSize: originalSize)
        }
    }

    // Zero-copy pointer entry point for BinaryProtocol.decode
    static func decompress(
        _ sourcePtr: UnsafePointer<UInt8>,
        sourceCount: Int,
        originalSize: Int
    ) -> Data? {
        guard originalSize > 0, sourceCount > 0 else { return nil }
        guard let rawDest = malloc(originalSize) else { return nil }
        let destPtr = rawDest.assumingMemoryBound(to: UInt8.self)
        let scratch = ZlibScratchBuffers.decodeScratch()

        let decompressedSize = compression_decode_buffer(
            destPtr, originalSize,
            sourcePtr, sourceCount,
            scratch, COMPRESSION_ZLIB
        )

        guard decompressedSize > 0 else {
            free(rawDest)
            return nil
        }
        return Data(bytesNoCopy: rawDest, count: decompressedSize, deallocator: .free)
    }

    // Helper to check if compression is worth it
    static func shouldCompress(_ data: Data) -> Bool {
        // Don't compress if:
        // 1. Data is too small
        // 2. Data appears to be already compressed / encrypted (high entropy)
        let count = data.count
        guard count >= compressionThreshold else { return false }

        // O(1) entropy probe over at most 256 bytes using a stack 256-bit
        // presence bitset. For uniform random / ChaCha20 ciphertext, the
        // birthday expectation of distinct byte values in `n` samples is
        // E[U(n)] = 256 * (1 - (255/256)^n): ~82.9 at n=100, ~139.0 at n=200,
        // ~162.2 at n=256. The threshold `(n * (420 - (n >> 1))) >> 9` sits
        // ~3σ below random expectation (72 at n=100, 125 at n=200, 146 at
        // n=256), rejecting >99.5% of random/encrypted/compressed payloads in
        // ~25ns while allowing compressible UTF-8/JSON/TLV payloads through.
        // For payloads >= 512B, sample starting at byte 64 so a small TLV
        // header before JPEG/M4A ciphertext doesn't mask high-entropy body.
        let sampleStart = count >= 512 ? 64 : 0
        let sampleSize = min(count - sampleStart, 256)
        let maxUnique = (sampleSize &* (420 &- (sampleSize &>> 1))) &>> 9

        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            let src = base.advanced(by: sampleStart)
            var b0: UInt64 = 0
            var b1: UInt64 = 0
            var b2: UInt64 = 0
            var b3: UInt64 = 0
            var i = 0
            while i < sampleSize {
                let v = src[i]
                let bit = UInt64(1) &<< UInt64(v & 63)
                switch v &>> 6 {
                case 0: b0 |= bit
                case 1: b1 |= bit
                case 2: b2 |= bit
                default: b3 |= bit
                }
                i &+= 1
            }
            let unique = b0.nonzeroBitCount
                &+ b1.nonzeroBitCount
                &+ b2.nonzeroBitCount
                &+ b3.nonzeroBitCount
            return unique < maxUnique
        }
    }
}
