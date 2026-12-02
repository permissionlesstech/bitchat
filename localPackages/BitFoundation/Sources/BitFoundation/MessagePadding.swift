//
// MessagePadding.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import struct Foundation.Data

/// Provides privacy-preserving message padding to obscure actual content length.
///
/// PKCS#7-style: every pad byte equals the pad length (1...255), which is what
/// `unpad` verifies. The bytes are not random.
///
/// Using a 256-byte bucket stride up to 2048 bytes guarantees that every frame
/// in 1...2048 bytes requires 0...255 bytes of padding, eliminating the gaps
/// where single-byte PKCS#7 previously emitted frames unpadded.
struct MessagePadding {
    // 256-byte stride keeps required padding strictly within 0...255 bytes
    // (single-byte PKCS#7 wire format, 100% compatible with existing unpad).
    static let blockSizes = [256, 512, 768, 1024, 1280, 1536, 1792, 2048]
    
    // Add PKCS#7-style padding in place without triggering COW copy
    static func padInPlace(_ data: inout Data, toSize targetSize: Int) {
        let oldCount = data.count
        guard oldCount < targetSize else { return }

        let paddingNeeded = targetSize - oldCount
        // Constrain to 255 to fit a single-byte pad length marker
        guard paddingNeeded > 0 && paddingNeeded <= 255 else { return }

        data.count = targetSize
        // PKCS#7: fill tail directly via memset-equivalent without temp Array allocation.
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            base.advanced(by: oldCount).initializeMemory(as: UInt8.self, repeating: UInt8(paddingNeeded), count: paddingNeeded)
        }
    }

    // Add PKCS#7-style padding to reach target size
    // periphery:ignore - exercised directly by BitFoundationTests
    static func pad(_ data: Data, toSize targetSize: Int) -> Data {
        var padded = data
        padInPlace(&padded, toSize: targetSize)
        return padded
    }

    /// Returns the unpadded length when valid PKCS#7 padding is present, or `nil`
    /// if the buffer does not end in valid padding (zero-copy check).
    static func unpaddedCount(for data: Data) -> Int? {
        let count = data.count
        guard count > 0 else { return nil }
        return data.withUnsafeBytes { raw -> Int? in
            guard let bytes = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let last = bytes[count &- 1]
            let paddingLength = Int(last)
            guard paddingLength > 0 && paddingLength <= count else { return nil }
            let startIdx = count &- paddingLength
            var i = startIdx
            while i < count {
                if bytes[i] != last { return nil }
                i &+= 1
            }
            return startIdx
        }
    }

    // Remove padding from data
    // periphery:ignore - exercised directly by BitFoundationTests
    static func unpad(_ data: Data) -> Data {
        guard let start = unpaddedCount(for: data) else { return data }
        return Data(data[data.startIndex..<(data.startIndex + start)])
    }
    
    // Find optimal block size for data
    static func optimalBlockSize(for dataSize: Int) -> Int {
        // Find smallest 256-byte multiple >= dataSize. Because `blockSizes`
        // uses a 256-byte stride, `blockSize - dataSize` is always in 0...255,
        // so every frame <= 2048 bytes emits at an exact bucket boundary.
        for blockSize in blockSizes {
            if dataSize <= blockSize {
                return blockSize
            }
        }
        
        // For very large messages, just use the original size
        // (will be fragmented anyway)
        return dataSize
    }

    /// Block size for the Ed25519 signing preimage: the rule from before the
    /// 256-byte stride, which iOS 1.x and Android still sign and verify with.
    static func signingBlockSize(for dataSize: Int) -> Int {
        let totalSize = dataSize + 16
        for blockSize in [256, 512, 1024, 2048] where totalSize <= blockSize {
            return blockSize
        }
        return dataSize
    }
}
