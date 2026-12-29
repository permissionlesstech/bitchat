import CryptoKit
import Foundation

/// Minimal XChaCha20-Poly1305 compatibility wrapper using CryptoKit's ChaChaPoly.
/// Implements HChaCha20 to derive a subkey and reduces the 24-byte nonce to a 12-byte nonce
/// as per XChaCha20 construction.
public enum XChaCha20Poly1305Compat {

    /// Errors that can occur during XChaCha20-Poly1305 operations
    public enum Error: Swift.Error, Sendable {
        case invalidKeyLength(expected: Int, got: Int)
        case invalidNonceLength(expected: Int, got: Int)
    }

    public struct SealBox: Sendable {
        public let ciphertext: Data
        public let tag: Data

        public init(ciphertext: Data, tag: Data) {
            self.ciphertext = ciphertext
            self.tag = tag
        }
    }

    public static func seal(plaintext: Data, key: Data, nonce24: Data, aad: Data? = nil) throws -> SealBox {
        guard key.count == 32 else {
            throw Error.invalidKeyLength(expected: 32, got: key.count)
        }
        guard nonce24.count == 24 else {
            throw Error.invalidNonceLength(expected: 24, got: nonce24.count)
        }

        let chachaKey = makeSubkey(key: key, nonce24: nonce24)
        let nonce = try make12ByteNonce(from24: nonce24)
        let sealed = try ChaChaPoly.seal(plaintext, using: chachaKey, nonce: nonce, authenticating: aad ?? Data())
        return SealBox(ciphertext: sealed.ciphertext, tag: sealed.tag)
    }

    public static func open(ciphertext: Data, tag: Data, key: Data, nonce24: Data, aad: Data? = nil) throws -> Data {
        guard key.count == 32 else {
            throw Error.invalidKeyLength(expected: 32, got: key.count)
        }
        guard nonce24.count == 24 else {
            throw Error.invalidNonceLength(expected: 24, got: nonce24.count)
        }

        let chachaKey = makeSubkey(key: key, nonce24: nonce24)
        let nonce = try make12ByteNonce(from24: nonce24)
        let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        return try ChaChaPoly.open(box, using: chachaKey, authenticating: aad ?? Data())
    }

    // MARK: - Internals

    /// Stack-resident 12-byte nonce (`0x00000000 || nonce24[16..<24]`) with zero heap allocations.
    private static func make12ByteNonce(from24 nonce24: Data) throws -> ChaChaPoly.Nonce {
        var words: (UInt32, UInt32, UInt32) = (0, 0, 0)
        nonce24.withUnsafeBytes { raw in
            words.1 = raw.loadUnaligned(fromByteOffset: 16, as: UInt32.self)
            words.2 = raw.loadUnaligned(fromByteOffset: 20, as: UInt32.self)
        }
        return try withUnsafeBytes(of: &words) { raw in
            try ChaChaPoly.Nonce(data: raw)
        }
    }

    /// SIMD4-vectorized HChaCha20 subkey derivation directly on stack registers (zero heap allocations).
    private static func makeSubkey(key: Data, nonce24: Data) -> SymmetricKey {
        var r0 = SIMD4<UInt32>(0x61707865, 0x3320646e, 0x79622d32, 0x6b206574)
        var r1 = SIMD4<UInt32>.zero
        var r2 = SIMD4<UInt32>.zero
        var r3 = SIMD4<UInt32>.zero

        key.withUnsafeBytes { raw in
            r1 = SIMD4<UInt32>(
                raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian,
                raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian,
                raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian,
                raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian
            )
            r2 = SIMD4<UInt32>(
                raw.loadUnaligned(fromByteOffset: 16, as: UInt32.self).littleEndian,
                raw.loadUnaligned(fromByteOffset: 20, as: UInt32.self).littleEndian,
                raw.loadUnaligned(fromByteOffset: 24, as: UInt32.self).littleEndian,
                raw.loadUnaligned(fromByteOffset: 28, as: UInt32.self).littleEndian
            )
        }
        nonce24.withUnsafeBytes { raw in
            r3 = SIMD4<UInt32>(
                raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian,
                raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian,
                raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian,
                raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian
            )
        }

        @inline(__always)
        func round(_ a: inout SIMD4<UInt32>, _ b: inout SIMD4<UInt32>, _ c: inout SIMD4<UInt32>, _ d: inout SIMD4<UInt32>) {
            a &+= b; d ^= a; d = (d &<< 16) | (d &>> 16)
            c &+= d; b ^= c; b = (b &<< 12) | (b &>> 20)
            a &+= b; d ^= a; d = (d &<< 8)  | (d &>> 24)
            c &+= d; b ^= c; b = (b &<< 7)  | (b &>> 25)
        }

        // 20 rounds (10 double rounds)
        for _ in 0..<10 {
            // Column round
            round(&r0, &r1, &r2, &r3)
            // Diagonalize rows
            r1 = SIMD4<UInt32>(r1[1], r1[2], r1[3], r1[0])
            r2 = SIMD4<UInt32>(r2[2], r2[3], r2[0], r2[1])
            r3 = SIMD4<UInt32>(r3[3], r3[0], r3[1], r3[2])
            // Diagonal round
            round(&r0, &r1, &r2, &r3)
            // Un-diagonalize rows
            r1 = SIMD4<UInt32>(r1[3], r1[0], r1[1], r1[2])
            r2 = SIMD4<UInt32>(r2[2], r2[3], r2[0], r2[1])
            r3 = SIMD4<UInt32>(r3[1], r3[2], r3[3], r3[0])
        }

        var outWords: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32) = (
            r0[0].littleEndian, r0[1].littleEndian, r0[2].littleEndian, r0[3].littleEndian,
            r3[0].littleEndian, r3[1].littleEndian, r3[2].littleEndian, r3[3].littleEndian
        )
        defer {
            withUnsafeMutableBytes(of: &outWords) { raw in
                if let base = raw.baseAddress {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
        }
        return withUnsafeBytes(of: &outWords) { raw in
            SymmetricKey(data: raw)
        }
    }
}
