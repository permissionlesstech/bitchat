//
// Hex.swift
// PushGatewayCore
//
// Hex text for bytes: digests, event IDs, keys and signatures.
//
// This is free and unencumbered software released into the public domain.
//

import Foundation

public enum Hex {
    /// Lowercase hex, two digits per byte, no separators.
    ///
    /// The output is compared with Nostr event IDs, sent as the derived cluster
    /// token, and stored in delivery and tombstone keys, so it must not change.
    ///
    /// The loop is the same as `hexEncodeBytes` in BitFoundation. The gateway keeps
    /// its own copy because it builds on Linux and that file imports Darwin.
    static func lowercase(_ bytes: some Sequence<UInt8>) -> String {
        let source = Array(bytes)
        if source.isEmpty { return "" }
        return String(unsafeUninitializedCapacity: source.count &* 2) { buffer in
            guard let dst = buffer.baseAddress else { return 0 }
            var out = 0
            for byte in source {
                let hi = byte &>> 4
                let lo = byte & 0x0F
                dst[out] = hi < 10 ? hi &+ 48 : hi &+ 87
                dst[out &+ 1] = lo < 10 ? lo &+ 48 : lo &+ 87
                out &+= 2
            }
            return out
        }
    }

    /// One ASCII hex digit. `nil` for anything that is not `0-9`, `a-f`, or `A-F`.
    static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte &- 48
        case 97...102: return byte &- 87
        case 65...70: return byte &- 55
        default: return nil
        }
    }

    /// Bytes of a hex string in either case. `nil` for an odd length or a non-hex character.
    public static func data(_ hex: String) -> Data? {
        let utf8 = hex.utf8
        guard utf8.count & 1 == 0 else { return nil }
        var out = Data()
        out.reserveCapacity(utf8.count / 2)
        var pending: UInt8?
        for byte in utf8 {
            guard let digit = nibble(byte) else { return nil }
            if let high = pending {
                out.append(high &<< 4 | digit)
                pending = nil
            } else {
                pending = digit
            }
        }
        return out
    }
}
