import Foundation

/// Bech32 encoding for Nostr (BIP-173 compliant)
public enum Bech32 {
    private static let charsetBytes: [UInt8] = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l".utf8)
    private static let decodeTable: [Int8] = {
        var table = [Int8](repeating: -1, count: 128)
        for (i, byte) in charsetBytes.enumerated() {
            table[Int(byte)] = Int8(i)
            if byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z") {
                table[Int(byte - 32)] = Int8(i)
            }
        }
        return table
    }()

    public static func encode(hrp: String, data: Data) throws -> String {
        guard !hrp.isEmpty else { throw Bech32Error.invalidFormat }
        var hrpUTF8 = [UInt8]()
        hrpUTF8.reserveCapacity(hrp.utf8.count)
        for b in hrp.utf8 {
            guard b >= 33 && b <= 126 else { throw Bech32Error.invalidCharacter }
            hrpUTF8.append(b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") ? b + 32 : b)
        }
        let values = convert8To5(data)
        let checksum = createChecksum(hrpUTF8: hrpUTF8, values: values)
        let totalLen = hrpUTF8.count + 1 + values.count + 6

        return String(unsafeUninitializedCapacity: totalLen) { buffer in
            var idx = 0
            for b in hrpUTF8 {
                buffer[idx] = b
                idx += 1
            }
            buffer[idx] = UInt8(ascii: "1")
            idx += 1
            for v in values {
                buffer[idx] = charsetBytes[Int(v)]
                idx += 1
            }
            for c in checksum {
                buffer[idx] = charsetBytes[Int(c)]
                idx += 1
            }
            return idx
        }
    }

    public static func decode(_ bech32String: String, maxLength: Int? = 90) throws -> (hrp: String, data: Data) {
        try decode(bech32String, maxLength: maxLength, allowNonZeroPadding: false)
    }

    /// Strictly decodes a canonical 63-byte lowercase or all-uppercase `npub1...` to 32 bytes.
    public static func decodeNpub(_ npub: String) throws -> Data {
        guard npub.utf8.count == 63 else { throw Bech32Error.invalidFormat }
        let (hrp, data) = try decode(npub, maxLength: 63, allowNonZeroPadding: false)
        guard hrp == "npub", data.count == 32 else { throw Bech32Error.invalidFormat }
        return data
    }

    /// Legacy migration only (not for untrusted ingress): accepts mixed-case or non-zero-padded checksum-valid 32-byte `npub`s.
    public static func decodeLegacyNpub(_ npub: String) throws -> Data {
        guard npub.utf8.count == 63, npub.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 }) else {
            throw Bech32Error.invalidFormat
        }
        let (hrp, data) = try decode(npub.lowercased(), maxLength: 63, allowNonZeroPadding: true)
        guard hrp == "npub", data.count == 32 else { throw Bech32Error.invalidFormat }
        return data
    }

    private static func decode(
        _ bech32String: String,
        maxLength: Int?,
        allowNonZeroPadding: Bool
    ) throws -> (hrp: String, data: Data) {
        if let maxLength, bech32String.utf8.count > maxLength { throw Bech32Error.invalidFormat }
        let utf8 = Array(bech32String.utf8)
        guard let sepIdx = utf8.lastIndex(of: UInt8(ascii: "1")), sepIdx > 0 else {
            throw Bech32Error.invalidFormat
        }

        // Validate printable ASCII HRP (33...126) and track case per BIP-173
        var hasLower = false
        var hasUpper = false
        for i in 0..<sepIdx {
            let b = utf8[i]
            guard b >= 33 && b <= 126 else { throw Bech32Error.invalidCharacter }
            if b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") { hasUpper = true }
            else if b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z") { hasLower = true }
        }

        let dataStart = sepIdx + 1
        let dataCount = utf8.count - dataStart
        var values = [UInt8]()
        values.reserveCapacity(dataCount)
        for i in dataStart..<utf8.count {
            let b = utf8[i]
            guard b < 128 else { throw Bech32Error.invalidCharacter }
            let val = decodeTable[Int(b)]
            guard val >= 0 else { throw Bech32Error.invalidCharacter }
            if b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z") { hasUpper = true }
            else if b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z") { hasLower = true }
            values.append(UInt8(val))
        }

        guard !(hasLower && hasUpper) else { throw Bech32Error.invalidFormat }
        guard dataCount >= 6 else { throw Bech32Error.invalidChecksum }

        let hrpSlice = utf8[0..<sepIdx]
        let lowerHRP = hasUpper ? hrpSlice.map { $0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z") ? $0 + 32 : $0 } : nil
        let checksumValid = lowerHRP.map { verifyChecksum(hrpUTF8: $0, values: values) }
            ?? verifyChecksum(hrpUTF8: hrpSlice, values: values)
        guard checksumValid else { throw Bech32Error.invalidChecksum }

        let bytes = try convert5To8(values[0..<(values.count - 6)], allowNonZeroPadding: allowNonZeroPadding)
        let hrpString = lowerHRP.flatMap { String(bytes: $0, encoding: .ascii) }
            ?? String(bytes: hrpSlice, encoding: .ascii)
        guard let hrp = hrpString else { throw Bech32Error.invalidCharacter }
        return (hrp: hrp, data: Data(bytes))
    }

    public enum Bech32Error: Error, Sendable, Equatable {
        case invalidFormat
        case invalidCharacter
        case invalidChecksum
    }

    private static func convert8To5(_ data: Data) -> [UInt8] {
        var acc = 0
        var bits = 0
        var result = [UInt8]()
        result.reserveCapacity((data.count * 8 + 4) / 5)
        for byte in data {
            acc = (acc << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                result.append(UInt8((acc >> bits) & 31))
            }
        }
        if bits > 0 { result.append(UInt8((acc << (5 - bits)) & 31)) }
        return result
    }

    private static func convert5To8<C: Collection>(_ data: C, allowNonZeroPadding: Bool) throws -> [UInt8] where C.Element == UInt8 {
        var acc = 0
        var bits = 0
        var result = [UInt8]()
        result.reserveCapacity((data.count * 5) / 8)
        for value in data {
            acc = (acc << 5) | Int(value)
            bits += 5
            while bits >= 8 {
                bits -= 8
                result.append(UInt8((acc >> bits) & 255))
            }
        }
        if bits >= 5 || (!allowNonZeroPadding && ((acc << (8 - bits)) & 255) != 0) {
            throw Bech32Error.invalidFormat
        }
        return result
    }

    @inline(__always)
    private static func polymodStep(_ chk: inout Int, _ value: UInt8) {
        let b = chk >> 25
        chk = ((chk & 0x1ffffff) << 5) ^ Int(value)
        if (b & 1) != 0 { chk ^= 0x3b6a57b2 }
        if (b & 2) != 0 { chk ^= 0x26508e6d }
        if (b & 4) != 0 { chk ^= 0x1ea119fa }
        if (b & 8) != 0 { chk ^= 0x3d4233dd }
        if (b & 16) != 0 { chk ^= 0x2a1462b3 }
    }

    private static func hrpPolymod<C: Collection>(_ hrpUTF8: C) -> Int where C.Element == UInt8 {
        var chk = 1
        // Preserve legacy behavior: if HRP contains non-ASCII, hrpExpand returned []
        for b in hrpUTF8 where b >= 128 {
            return chk
        }
        for b in hrpUTF8 {
            polymodStep(&chk, b >> 5)
        }
        polymodStep(&chk, 0)
        for b in hrpUTF8 {
            polymodStep(&chk, b & 31)
        }
        return chk
    }

    private static func createChecksum<C: Collection>(hrpUTF8: C, values: [UInt8]) -> [UInt8] where C.Element == UInt8 {
        var chk = hrpPolymod(hrpUTF8)
        for v in values {
            polymodStep(&chk, v)
        }
        for _ in 0..<6 {
            polymodStep(&chk, 0)
        }
        let polymod = chk ^ 1
        return [
            UInt8((polymod >> 25) & 31),
            UInt8((polymod >> 20) & 31),
            UInt8((polymod >> 15) & 31),
            UInt8((polymod >> 10) & 31),
            UInt8((polymod >> 5) & 31),
            UInt8(polymod & 31)
        ]
    }

    private static func verifyChecksum<C: Collection>(hrpUTF8: C, values: [UInt8]) -> Bool where C.Element == UInt8 {
        var chk = hrpPolymod(hrpUTF8)
        for v in values {
            polymodStep(&chk, v)
        }
        return chk == 1
    }
}
