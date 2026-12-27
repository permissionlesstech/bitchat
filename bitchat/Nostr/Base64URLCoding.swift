import Foundation

enum Base64URLCoding {
    private static let encodeTable: [UInt8] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    private static let decodeTable: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 256)
        for (i, byte) in encodeTable.enumerated() {
            table[Int(byte)] = UInt8(i)
        }
        // Also accept standard base64 '+' and '/' as `replacingOccurrences` previously did
        table[Int(UInt8(ascii: "+"))] = 62
        table[Int(UInt8(ascii: "/"))] = 63
        return table
    }()

    static func encode(_ data: Data) -> String {
        let count = data.count
        if count == 0 { return "" }
        let outLen = ((count &+ 2) / 3) &* 4 &- ((3 &- (count % 3)) % 3)
        return data.withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return "" }
            return encodeTable.withUnsafeBufferPointer { tableBuf in
                guard let table = tableBuf.baseAddress else { return "" }
                return String(unsafeUninitializedCapacity: outLen) { dstBuf in
                    guard let dst = dstBuf.baseAddress else { return 0 }
                    var i = 0
                    var o = 0
                    let fullTriples = count &- (count % 3)
                    while i < fullTriples {
                        let b0 = Int(src[i])
                        let b1 = Int(src[i &+ 1])
                        let b2 = Int(src[i &+ 2])
                        let triple = (b0 &<< 16) | (b1 &<< 8) | b2
                        dst[o]      = table[(triple &>> 18) & 0x3F]
                        dst[o &+ 1] = table[(triple &>> 12) & 0x3F]
                        dst[o &+ 2] = table[(triple &>> 6) & 0x3F]
                        dst[o &+ 3] = table[triple & 0x3F]
                        i &+= 3
                        o &+= 4
                    }
                    let rem = count &- fullTriples
                    if rem == 1 {
                        let b0 = Int(src[i])
                        dst[o]      = table[b0 &>> 2]
                        dst[o &+ 1] = table[(b0 & 0x03) &<< 4]
                        o &+= 2
                    } else if rem == 2 {
                        let b0 = Int(src[i])
                        let b1 = Int(src[i &+ 1])
                        dst[o]      = table[b0 &>> 2]
                        dst[o &+ 1] = table[((b0 & 0x03) &<< 4) | (b1 &>> 4)]
                        dst[o &+ 2] = table[(b1 & 0x0F) &<< 2]
                        o &+= 3
                    }
                    return o
                }
            }
        }
    }

    static func decode(_ string: String) -> Data? {
        var copy = string
        return copy.withUTF8 { raw -> Data? in
            guard let src = raw.baseAddress else { return Data() }
            var len = raw.count
            // Strip optional trailing '=' padding
            while len > 0 && src[len &- 1] == UInt8(ascii: "=") {
                len &-= 1
            }
            if len == 0 { return Data() }
            let rem = len & 3
            if rem == 1 { return nil }
            let outLen = (len &>> 2) &* 3 &+ (rem == 0 ? 0 : rem &- 1)

            var out = Data(count: outLen)
            let ok = out.withUnsafeMutableBytes { outRaw -> Bool in
                guard let dst = outRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                return decodeTable.withUnsafeBufferPointer { tableBuf -> Bool in
                    guard let table = tableBuf.baseAddress else { return false }
                    var i = 0
                    var o = 0
                    let fullQuads = len &- rem
                    while i < fullQuads {
                        let v0 = table[Int(src[i])]
                        let v1 = table[Int(src[i &+ 1])]
                        let v2 = table[Int(src[i &+ 2])]
                        let v3 = table[Int(src[i &+ 3])]
                        if (v0 | v1 | v2 | v3) & 0x80 != 0 { return false }
                        dst[o]      = (v0 &<< 2) | (v1 &>> 4)
                        dst[o &+ 1] = (v1 &<< 4) | (v2 &>> 2)
                        dst[o &+ 2] = (v2 &<< 6) | v3
                        i &+= 4
                        o &+= 3
                    }
                    if rem == 2 {
                        let v0 = table[Int(src[i])]
                        let v1 = table[Int(src[i &+ 1])]
                        if (v0 | v1) & 0x80 != 0 { return false }
                        dst[o] = (v0 &<< 2) | (v1 &>> 4)
                    } else if rem == 3 {
                        let v0 = table[Int(src[i])]
                        let v1 = table[Int(src[i &+ 1])]
                        let v2 = table[Int(src[i &+ 2])]
                        if (v0 | v1 | v2) & 0x80 != 0 { return false }
                        dst[o]      = (v0 &<< 2) | (v1 &>> 4)
                        dst[o &+ 1] = (v1 &<< 4) | (v2 &>> 2)
                    }
                    return true
                }
            }
            return ok ? out : nil
        }
    }
}
