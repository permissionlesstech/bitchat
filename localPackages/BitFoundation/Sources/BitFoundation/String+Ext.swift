//
// String+Ext.swift
// BitFoundation
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

public extension StringProtocol {
    var trimmed: String {
        if let fast = fastTrimmedUTF8() {
            return fast
        }
        return trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedOrNilIfEmpty: String? {
        let trimmed = self.trimmed
        return trimmed.isEmpty ? nil : trimmed
    }

    var nilIfEmpty: Self? {
        isEmpty ? nil : self
    }
}

private extension StringProtocol {
    @inline(__always)
    static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        // Space (0x20), \t (0x09), \n (0x0A), \v (0x0B), \f (0x0C), \r (0x0D)
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    @inline(__always)
    static func isPrintableNonSpaceASCII(_ byte: UInt8) -> Bool {
        byte > 0x20 && byte < 0x7F
    }

    func fastTrimmedUTF8() -> String? {
        if isEmpty { return "" }
        return utf8.withContiguousStorageIfAvailable { buf -> String? in
            var start = 0
            var end = buf.count
            while start < end && Self.isASCIIWhitespace(buf[start]) {
                start &+= 1
            }
            if start == end {
                return ""
            }
            while end > start && Self.isASCIIWhitespace(buf[end &- 1]) {
                end &-= 1
            }
            // Only return via the fast path when both boundary bytes are
            // printable non-space ASCII (0x21...0x7E); non-ASCII or control
            // boundaries fall back to Foundation's CharacterSet trimming.
            guard Self.isPrintableNonSpaceASCII(buf[start]),
                  Self.isPrintableNonSpaceASCII(buf[end &- 1]) else {
                return nil
            }
            if start == 0 && end == buf.count {
                if let str = self as? String {
                    return str
                }
                return String(self)
            }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
        } ?? nil
    }
}
