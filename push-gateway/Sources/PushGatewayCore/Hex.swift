import Foundation

/// Hex for NIP-98 and digest ids.
///
/// The previous decoder built a `String` for every byte and parsed it with
/// `UInt8(_:radix:)`. The previous encoder called `String(format:)` per byte.
/// Both are correct and both allocate once per byte. A nibble table does the
/// same lowercase encoding and the same rejection of odd or non-hex input.
enum Hex {
    private static let decodeTable: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for byte in UInt8(ascii: "0")...UInt8(ascii: "9") {
            table[Int(byte)] = byte - UInt8(ascii: "0")
        }
        for byte in UInt8(ascii: "a")...UInt8(ascii: "f") {
            table[Int(byte)] = byte - UInt8(ascii: "a") + 10
        }
        for byte in UInt8(ascii: "A")...UInt8(ascii: "F") {
            table[Int(byte)] = byte - UInt8(ascii: "A") + 10
        }
        return table
    }()

    static func encode(_ data: Data) -> String {
        if data.isEmpty { return "" }
        return data.withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return "" }
            return String(unsafeUninitializedCapacity: data.count * 2) { buffer in
                guard let dst = buffer.baseAddress else { return 0 }
                for index in 0..<data.count {
                    let byte = src[index]
                    let hi = Int(byte >> 4)
                    let lo = Int(byte & 0x0F)
                    dst[index * 2] = UInt8(hi < 10 ? hi + 48 : hi + 87)
                    dst[index * 2 + 1] = UInt8(lo < 10 ? lo + 48 : lo + 87)
                }
                return data.count * 2
            }
        }
    }

    static func decode(_ hex: String) -> Data? {
        let bytes = Array(hex.utf8)
        guard bytes.count % 2 == 0 else { return nil }
        if bytes.isEmpty { return Data() }
        var out = Data(count: bytes.count / 2)
        let ok = out.withUnsafeMutableBytes { raw -> Bool in
            guard let dst = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            for index in 0..<(bytes.count / 2) {
                let hi = decodeTable[Int(bytes[index * 2])]
                let lo = decodeTable[Int(bytes[index * 2 + 1])]
                if (hi | lo) == 0xFF { return false }
                dst[index] = (hi << 4) | lo
            }
            return true
        }
        return ok ? out : nil
    }
}
