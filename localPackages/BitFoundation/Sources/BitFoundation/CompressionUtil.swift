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

public enum CompressionUtil {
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

    // Zero-copy pointer entry point for BinaryProtocol.decode
    static func decompress(
        _ sourcePtr: UnsafePointer<UInt8>,
        sourceCount: Int,
        originalSize: Int
    ) -> Data? {
        guard originalSize > 0, sourceCount > 0 else { return nil }
        let (probeCapacity, overflow) = originalSize.addingReportingOverflow(1)
        guard !overflow else { return nil }
        guard let rawDest = malloc(probeCapacity) else { return nil }
        let destPtr = rawDest.assumingMemoryBound(to: UInt8.self)
        let scratch = ZlibScratchBuffers.decodeScratch()

        // Probe with +1 byte so streams that decompress past `originalSize`
        // produce `decompressedSize > originalSize` and are rejected instead of
        // silently truncated to `originalSize`.
        let decompressedSize = compression_decode_buffer(
            destPtr, probeCapacity,
            sourcePtr, sourceCount,
            scratch, COMPRESSION_ZLIB
        )

        guard decompressedSize == originalSize else {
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

        return data.withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            if count >= 512 {
                // Media and files: count the whole payload, as iOS before 2.1 and Android do. The flag
                // is signed, and those peers re-encode with this rule to verify (< 90% of 256 = 231).
                return uniqueByteCount(src, count: count, stopAt: 231) < 231
            }
            // Small payloads: probe up to 256 bytes. The limit sits ~3σ under the random-byte
            // expectation (72 at n=100, 146 at n=256), so small ciphertext skips zlib.
            let sampleSize = min(count, 256)
            let maxUnique = (sampleSize &* (420 &- (sampleSize &>> 1))) &>> 9
            return uniqueByteCount(src, count: sampleSize, stopAt: maxUnique) < maxUnique
        }
    }

    /// Distinct byte values in `src[0..<count]`, counted with a stack 256-bit bitset.
    /// Stops at a 256-byte boundary once `stopAt` is reached (the count only grows).
    private static func uniqueByteCount(_ src: UnsafePointer<UInt8>, count: Int, stopAt: Int) -> Int {
        var b0: UInt64 = 0
        var b1: UInt64 = 0
        var b2: UInt64 = 0
        var b3: UInt64 = 0
        var unique = 0
        var i = 0
        while i < count {
            let chunkEnd = min(i &+ 256, count)
            while i < chunkEnd {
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
            unique = b0.nonzeroBitCount
                &+ b1.nonzeroBitCount
                &+ b2.nonzeroBitCount
                &+ b3.nonzeroBitCount
            if unique >= stopAt { break }
        }
        return unique
    }

    /// Compresses `data` with raw DEFLATE (`COMPRESSION_ZLIB`) using thread-local
    /// scratch buffers without enforcing `compressionThreshold` or strict shrinkage.
    public static func compressRawDeflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let dstCapacity = data.count + 64
        guard let rawDest = malloc(dstCapacity) else { return nil }
        let destPtr = rawDest.assumingMemoryBound(to: UInt8.self)
        let scratch = ZlibScratchBuffers.encodeScratch()

        let compressedSize = data.withUnsafeBytes { sourceBuffer -> Int in
            guard let sourcePtr = sourceBuffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(
                destPtr, dstCapacity,
                sourcePtr, data.count,
                scratch, COMPRESSION_ZLIB
            )
        }

        guard compressedSize > 0 else {
            free(rawDest)
            return nil
        }
        let output = Data(bytes: rawDest, count: compressedSize)
        free(rawDest)
        return output
    }

    /// Decompresses a raw DEFLATE (`COMPRESSION_ZLIB`) payload using thread-local
    /// scratch buffers, succeeding only when the decoded length equals `expectedSize`
    /// within `maxOutputBytes`.
    public static func decompressRawDeflate(
        _ data: Data,
        expectedSize: Int,
        maxOutputBytes: Int
    ) -> Data? {
        guard !data.isEmpty, expectedSize > 0, expectedSize <= maxOutputBytes else {
            return nil
        }
        guard let rawDest = malloc(expectedSize) else { return nil }
        let destPtr = rawDest.assumingMemoryBound(to: UInt8.self)
        let scratch = ZlibScratchBuffers.decodeScratch()

        let decodedSize = data.withUnsafeBytes { sourceBuffer -> Int in
            guard let sourcePtr = sourceBuffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(
                destPtr, expectedSize,
                sourcePtr, data.count,
                scratch, COMPRESSION_ZLIB
            )
        }

        guard decodedSize == expectedSize else {
            free(rawDest)
            return nil
        }
        return Data(bytesNoCopy: rawDest, count: decodedSize, deallocator: .free)
    }
}
