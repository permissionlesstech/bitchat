//
// Data+Hex.swift
// BitFoundation
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Darwin
import struct Foundation.Data

public extension Data {
    /// Lowercase hex, two digits per byte, no separators.
    ///
    /// Table lookup instead of `String(format:)` per byte: Nostr public keys
    /// are re-encoded on hot paths (geochat roster rebuilds touch one per
    /// participant), and the formatted version cost ~14 µs per 32-byte key.
    func hexEncodedString() -> String {
        let byteCount = self.count
        if byteCount == 0 {
            return ""
        }
        return withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return ""
            }
            return Self.hexEncodeBytes(src, count: byteCount)
        }
    }

    internal static func hexEncodeBytes(_ src: UnsafePointer<UInt8>, count byteCount: Int) -> String {
        String(unsafeUninitializedCapacity: byteCount &* 2) { buffer in
            guard let dst = buffer.baseAddress else { return 0 }
            var outIdx = 0
            var i = 0
            while i < byteCount {
                let byte = src[i]
                let hi = byte &>> 4
                let lo = byte & 0x0F
                dst[outIdx] = hi < 10 ? hi &+ 48 : hi &+ 87
                dst[outIdx &+ 1] = lo < 10 ? lo &+ 48 : lo &+ 87
                outIdx &+= 2
                i &+= 1
            }
            return outIdx
        }
    }

    /// ASCII byte -> nibble value (0...15), or 0xFF for non-hex characters.
    private static let hexNibbleTable: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for c in UInt8(ascii: "0")...UInt8(ascii: "9") { table[Int(c)] = c - UInt8(ascii: "0") }
        for c in UInt8(ascii: "a")...UInt8(ascii: "f") { table[Int(c)] = c - UInt8(ascii: "a") + 10 }
        for c in UInt8(ascii: "A")...UInt8(ascii: "F") { table[Int(c)] = c - UInt8(ascii: "A") + 10 }
        return table
    }()

    /// Initialize Data from a hex string.
    /// - Parameter hexString: A hex string, optionally prefixed with "0x" or "0X".
    ///   Whitespace is trimmed. Must have even length after prefix removal.
    /// - Returns: nil if the string has odd length or contains invalid hex characters.
    init?(hexString: String) {
        if let fast = Self.decodeHexFast(hexString) {
            self = fast
            return
        }
        // Only bridge to Foundation trimming when non-ASCII whitespace may exist at edges.
        let utf8 = hexString.utf8
        if let first = utf8.first, let last = utf8.last, first < 0x80 && last < 0x80 {
            return nil
        }
        guard let decoded = Self.decodeHexFast(hexString.trimmed) else {
            return nil
        }
        self = decoded
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        // Space (0x20), \t (0x09), \n (0x0A), \v (0x0B), \f (0x0C), \r (0x0D)
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    private static func decodeHexFast(_ string: String) -> Data? {
        var copy = string
        return copy.withUTF8 { raw -> Data? in
            guard let base = raw.baseAddress else { return Data() }
            var start = 0
            var end = raw.count
            while start < end && isASCIIWhitespace(base[start]) {
                start &+= 1
            }
            while end > start && isASCIIWhitespace(base[end &- 1]) {
                end &-= 1
            }
            var charCount = end &- start
            if charCount >= 2 && base[start] == UInt8(ascii: "0") {
                let second = base[start &+ 1]
                if second == UInt8(ascii: "x") || second == UInt8(ascii: "X") {
                    start &+= 2
                    charCount &-= 2
                }
            }
            guard (charCount & 1) == 0 else { return nil }
            if charCount == 0 { return Data() }

            let byteCount = charCount &>> 1
            guard let outMem = malloc(byteCount) else { return nil }
            let outBase = outMem.assumingMemoryBound(to: UInt8.self)
            let ok = hexNibbleTable.withUnsafeBufferPointer { tableBuf -> Bool in
                guard let table = tableBuf.baseAddress else { return false }
                var srcIdx = start
                var outIdx = 0
                while outIdx < byteCount {
                    let hi = table[Int(base[srcIdx])]
                    let lo = table[Int(base[srcIdx &+ 1])]
                    if (hi | lo) == 0xFF { return false }
                    outBase[outIdx] = (hi &<< 4) | lo
                    srcIdx &+= 2
                    outIdx &+= 1
                }
                return true
            }
            if ok {
                return Data(bytesNoCopy: outMem, count: byteCount, deallocator: .free)
            }
            free(outMem)
            return nil
        }
    }
}
