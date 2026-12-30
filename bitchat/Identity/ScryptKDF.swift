//
// ScryptKDF.swift
// bitchat
//
// Spec-compliant pure-Swift RFC 7914 scrypt key derivation function
// (CommonCrypto PBKDF2-HMAC-SHA256 + in-place Salsa20/8 core) with explicit
// `memset_s` zeroization of all intermediate scratch buffers (`B`, `V`, `XY`).
//
// Zero external dependencies.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CommonCrypto
import Foundation

enum ScryptKDF {
    enum Error: Swift.Error, Equatable {
        case invalidParameters
        case memoryLimitExceeded
        case derivationFailed
    }

    /// Hard ceiling on total scrypt scratch memory (`V + B + XY`) to guard
    /// against OOM DoS from untrusted backup headers (256 MiB).
    static let hardMemoryLimitBytes: UInt64 = 256 * 1024 * 1024

    /// Derives `derivedKeyLength` bytes using RFC 7914 scrypt(`P`, `S`, `N`, `r`, `p`, `dkLen`).
    static func deriveKey(
        password: [UInt8],
        salt: [UInt8],
        costN: UInt32,
        blockSizeR: UInt32,
        parallelizationP: UInt32,
        derivedKeyLength: Int,
        maxMemoryBytes: UInt64 = hardMemoryLimitBytes
    ) throws -> [UInt8] {
        // RFC 7914 Section 6 parameter validation:
        // - N > 1 and N is a power of 2
        // - r >= 1, p >= 1
        // - r * p < 2^30 (equivalent to p <= (2^32 - 1) * 32 / (128 * r))
        // - dkLen >= 1
        guard costN > 1,
              (costN & (costN - 1)) == 0,
              blockSizeR >= 1,
              parallelizationP >= 1,
              derivedKeyLength >= 1 else {
            throw Error.invalidParameters
        }

        let n64 = UInt64(costN)
        let r64 = UInt64(blockSizeR)
        let p64 = UInt64(parallelizationP)
        guard r64 * p64 < (UInt64(1) << 30) else {
            throw Error.invalidParameters
        }

        let blockBytes64 = 128 * r64
        let (vBytes64, vOverflow) = n64.multipliedReportingOverflow(by: blockBytes64)
        let (bBytes64, bOverflow) = p64.multipliedReportingOverflow(by: blockBytes64)
        let (xyBytes64, xyOverflow) = blockBytes64.multipliedReportingOverflow(by: 2)
        guard !vOverflow, !bOverflow, !xyOverflow else {
            throw Error.memoryLimitExceeded
        }
        let (vbBytes64, sumOverflow1) = vBytes64.addingReportingOverflow(bBytes64)
        let (totalBytes64, sumOverflow2) = vbBytes64.addingReportingOverflow(xyBytes64)
        let effectiveLimit = min(maxMemoryBytes, hardMemoryLimitBytes)
        guard !sumOverflow1,
              !sumOverflow2,
              totalBytes64 <= effectiveLimit,
              vBytes64 <= UInt64(Int.max),
              bBytes64 <= UInt64(Int.max) else {
            throw Error.memoryLimitExceeded
        }

        let r = Int(blockSizeR)
        let n = Int(costN)
        let p = Int(parallelizationP)
        let blockBytes = 128 * r
        let blockWords = 32 * r
        let bByteCount = p * blockBytes

        // Step 1: B = PBKDF2-HMAC-SHA256(P, S, c = 1, dkLen = p * 128 * r)
        let bBuffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: bByteCount)
        bBuffer.initialize(repeating: 0)
        defer {
            wipeRaw(bBuffer.baseAddress, byteCount: bByteCount)
            bBuffer.deallocate()
        }

        try salt.withUnsafeBufferPointer { saltBuf in
            try pbkdf2HMACSHA256(
                password: password,
                saltPointer: saltBuf.baseAddress,
                saltCount: salt.count,
                output: bBuffer
            )
        }

        // Allocate V (N * 32r UInt32) and XY (64r + 16 scratch UInt32) once and reuse across lanes.
        let vWordCount = n * blockWords
        let xyWordCount = 2 * blockWords + 16
        let vBuffer = UnsafeMutableBufferPointer<UInt32>.allocate(capacity: vWordCount)
        vBuffer.initialize(repeating: 0)
        let xyBuffer = UnsafeMutableBufferPointer<UInt32>.allocate(capacity: xyWordCount)
        xyBuffer.initialize(repeating: 0)
        defer {
            wipeRaw(vBuffer.baseAddress, byteCount: vWordCount * MemoryLayout<UInt32>.stride)
            vBuffer.deallocate()
            wipeRaw(xyBuffer.baseAddress, byteCount: xyWordCount * MemoryLayout<UInt32>.stride)
            xyBuffer.deallocate()
        }

        guard let bBase = bBuffer.baseAddress,
              let vBase = vBuffer.baseAddress,
              let xyBase = xyBuffer.baseAddress else {
            throw Error.derivationFailed
        }

        // Step 2: For i = 0 ..< p: B[i] = scryptROMix(r, B[i], N)
        for lane in 0..<p {
            scryptROMix(
                blockBytes: bBase.advanced(by: lane * blockBytes),
                r: r,
                n: n,
                v: vBase,
                xy: xyBase
            )
        }

        // Step 3: DK = PBKDF2-HMAC-SHA256(P, B, c = 1, dkLen = derivedKeyLength)
        var derived = [UInt8](repeating: 0, count: derivedKeyLength)
        try derived.withUnsafeMutableBufferPointer { dkBuf in
            try pbkdf2HMACSHA256(
                password: password,
                saltPointer: bBase,
                saltCount: bByteCount,
                output: dkBuf
            )
        }
        return derived
    }

    // MARK: - RFC 7914 Primitives

    private static func pbkdf2HMACSHA256(
        password: [UInt8],
        saltPointer: UnsafePointer<UInt8>?,
        saltCount: Int,
        output: UnsafeMutableBufferPointer<UInt8>
    ) throws {
        guard let outBase = output.baseAddress, output.count > 0 else {
            throw Error.derivationFailed
        }
        let emptyPasswordByte: Int8 = 0
        let emptySaltByte: UInt8 = 0
        let status: Int32 = withUnsafePointer(to: emptyPasswordByte) { fallbackPassPtr in
            withUnsafePointer(to: emptySaltByte) { fallbackSaltPtr in
                password.withUnsafeBytes { passRaw in
                    let passPtr = passRaw.bindMemory(to: Int8.self).baseAddress ?? fallbackPassPtr
                    let safeSaltPtr = saltPointer ?? fallbackSaltPtr
                    return CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passPtr,
                        password.count,
                        safeSaltPtr,
                        saltCount,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        1,
                        outBase,
                        output.count
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw Error.derivationFailed
        }
    }

    private static func scryptROMix(
        blockBytes: UnsafeMutablePointer<UInt8>,
        r: Int,
        n: Int,
        v: UnsafeMutablePointer<UInt32>,
        xy: UnsafeMutablePointer<UInt32>
    ) {
        let blockWords = 32 * r
        var x = xy
        var y = xy.advanced(by: blockWords)
        let scratch16 = xy.advanced(by: 2 * blockWords)

        // Decode B into little-endian 32-bit words X.
        for w in 0..<blockWords {
            let off = w &* 4
            x[w] = UInt32(blockBytes[off])
                | (UInt32(blockBytes[off &+ 1]) << 8)
                | (UInt32(blockBytes[off &+ 2]) << 16)
                | (UInt32(blockBytes[off &+ 3]) << 24)
        }

        // First loop: V[i] = X; X = scryptBlockMix(X)
        for i in 0..<n {
            v.advanced(by: i &* blockWords).update(from: x, count: blockWords)
            scryptBlockMix(input: x, output: y, scratch16: scratch16, r: r)
            swap(&x, &y)
        }

        // Second loop: j = Integerify(X) mod N; X = scryptBlockMix(X xor V[j])
        let integerifyOffset = (2 &* r &- 1) &* 16
        let mask = UInt32(n &- 1)
        for _ in 0..<n {
            let j = Int(x[integerifyOffset] & mask)
            let vj = v.advanced(by: j &* blockWords)
            for k in 0..<blockWords {
                x[k] ^= vj[k]
            }
            scryptBlockMix(input: x, output: y, scratch16: scratch16, r: r)
            swap(&x, &y)
        }

        // Encode X back to little-endian bytes in B.
        for w in 0..<blockWords {
            let val = x[w]
            let off = w &* 4
            blockBytes[off] = UInt8(truncatingIfNeeded: val)
            blockBytes[off &+ 1] = UInt8(truncatingIfNeeded: val >> 8)
            blockBytes[off &+ 2] = UInt8(truncatingIfNeeded: val >> 16)
            blockBytes[off &+ 3] = UInt8(truncatingIfNeeded: val >> 24)
        }
    }

    private static func scryptBlockMix(
        input: UnsafePointer<UInt32>,
        output: UnsafeMutablePointer<UInt32>,
        scratch16: UnsafeMutablePointer<UInt32>,
        r: Int
    ) {
        let twoR = 2 &* r
        scratch16.update(from: input.advanced(by: (twoR &- 1) &* 16), count: 16)

        for i in 0..<twoR {
            let bi = input.advanced(by: i &* 16)
            for k in 0..<16 {
                scratch16[k] ^= bi[k]
            }
            salsa20_8(scratch16)
            let destBlock = (i & 1) == 0 ? (i >> 1) : (r &+ (i >> 1))
            output.advanced(by: destBlock &* 16).update(from: scratch16, count: 16)
        }
    }

    @inline(__always)
    private static func rotl(_ value: UInt32, _ shift: UInt32) -> UInt32 {
        (value << shift) | (value >> (32 &- shift))
    }

    private static func salsa20_8(_ b: UnsafeMutablePointer<UInt32>) {
        let o0 = b[0]
        let o1 = b[1]
        let o2 = b[2]
        let o3 = b[3]
        let o4 = b[4]
        let o5 = b[5]
        let o6 = b[6]
        let o7 = b[7]
        let o8 = b[8]
        let o9 = b[9]
        let o10 = b[10]
        let o11 = b[11]
        let o12 = b[12]
        let o13 = b[13]
        let o14 = b[14]
        let o15 = b[15]

        var x0 = o0
        var x1 = o1
        var x2 = o2
        var x3 = o3
        var x4 = o4
        var x5 = o5
        var x6 = o6
        var x7 = o7
        var x8 = o8
        var x9 = o9
        var x10 = o10
        var x11 = o11
        var x12 = o12
        var x13 = o13
        var x14 = o14
        var x15 = o15

        for _ in 0..<4 {
            // Column round
            x4 ^= rotl(x0 &+ x12, 7)
            x8 ^= rotl(x4 &+ x0, 9)
            x12 ^= rotl(x8 &+ x4, 13)
            x0 ^= rotl(x12 &+ x8, 18)

            x9 ^= rotl(x5 &+ x1, 7)
            x13 ^= rotl(x9 &+ x5, 9)
            x1 ^= rotl(x13 &+ x9, 13)
            x5 ^= rotl(x1 &+ x13, 18)

            x14 ^= rotl(x10 &+ x6, 7)
            x2 ^= rotl(x14 &+ x10, 9)
            x6 ^= rotl(x2 &+ x14, 13)
            x10 ^= rotl(x6 &+ x2, 18)

            x3 ^= rotl(x15 &+ x11, 7)
            x7 ^= rotl(x3 &+ x15, 9)
            x11 ^= rotl(x7 &+ x3, 13)
            x15 ^= rotl(x11 &+ x7, 18)

            // Row round
            x1 ^= rotl(x0 &+ x3, 7)
            x2 ^= rotl(x1 &+ x0, 9)
            x3 ^= rotl(x2 &+ x1, 13)
            x0 ^= rotl(x3 &+ x2, 18)

            x6 ^= rotl(x5 &+ x4, 7)
            x7 ^= rotl(x6 &+ x5, 9)
            x4 ^= rotl(x7 &+ x6, 13)
            x5 ^= rotl(x4 &+ x7, 18)

            x11 ^= rotl(x10 &+ x9, 7)
            x8 ^= rotl(x11 &+ x10, 9)
            x9 ^= rotl(x8 &+ x11, 13)
            x10 ^= rotl(x9 &+ x8, 18)

            x12 ^= rotl(x15 &+ x14, 7)
            x13 ^= rotl(x12 &+ x15, 9)
            x14 ^= rotl(x13 &+ x12, 13)
            x15 ^= rotl(x14 &+ x13, 18)
        }

        b[0] = o0 &+ x0
        b[1] = o1 &+ x1
        b[2] = o2 &+ x2
        b[3] = o3 &+ x3
        b[4] = o4 &+ x4
        b[5] = o5 &+ x5
        b[6] = o6 &+ x6
        b[7] = o7 &+ x7
        b[8] = o8 &+ x8
        b[9] = o9 &+ x9
        b[10] = o10 &+ x10
        b[11] = o11 &+ x11
        b[12] = o12 &+ x12
        b[13] = o13 &+ x13
        b[14] = o14 &+ x14
        b[15] = o15 &+ x15
    }

    private static func wipeRaw(_ base: UnsafeMutableRawPointer?, byteCount: Int) {
        guard let base, byteCount > 0 else { return }
        _ = memset_s(base, byteCount, 0, byteCount)
    }
}
