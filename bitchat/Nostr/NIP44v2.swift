//
// NIP44v2.swift
// bitchat
//
// Spec-compliant NIP-44 v2 authenticated encryption for Nostr interoperability
// (Damus, Amethyst, Primal, 0xchat, and standard NIP-17/NIP-59 clients).
//
// Reference: https://github.com/nostr-protocol/nips/blob/master/44.md
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitSecp256k1
import CryptoKit
import Foundation
import Security

enum NIP44v2 {
    enum Error: Swift.Error, Equatable {
        case invalidKeyLength
        case invalidNonceLength
        case invalidPlaintextLength
        case unsupportedVersion(UInt8)
        case invalidPayload
        case invalidMAC
        case invalidPadding
        case invalidUTF8
        case randomGenerationFailed
    }

    static let version: UInt8 = 2
    static let minPlaintextSize = 1
    static let maxPlaintextSize = 65_535
    static let minPayloadLength = 99   // 1 version + 32 nonce + 2 len + 32 min pad + 32 mac
    static let maxPayloadLength = 65_603 // 1 version + 32 nonce + 2 len + 65536 max pad + 32 mac
    static let minBase64Length = 132
    static let maxBase64Length = 87_472

    private static let salt = Data("nip44-v2".utf8)

    // MARK: - Key Schedule

    /// Derives the 32-byte NIP-44 v2 conversation key using secp256k1 ECDH (x-only)
    /// and `HKDF-Extract(salt: "nip44-v2", ikm: sharedX)`.
    static func conversationKey(
        privateKey: Data,
        peerXOnlyPublicKey: Data
    ) throws -> Data {
        guard privateKey.count == 32, peerXOnlyPublicKey.count == 32 else {
            throw Error.invalidKeyLength
        }
        var sharedX = try BitSecp256k1.ecdhXOnly(
            privateKey: privateKey,
            xonlyPublicKey: peerXOnlyPublicKey
        )
        defer {
            let count = sharedX.count
            sharedX.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress { _ = memset_s(base, count, 0, count) }
            }
        }
        let prk = HKDF<SHA256>.extract(
            inputKeyMaterial: SymmetricKey(data: sharedX),
            salt: salt
        )
        return prk.withUnsafeBytes { Data($0) }
    }

    /// Expands a 32-byte conversation key and 32-byte nonce via RFC 5869 HKDF-Expand
    /// into `(chachaKey: 32B, chachaNonce: 12B, hmacKey: 32B)` without allocating intermediate
    /// key-schedule buffers.
    private static func withMessageKeys<Info: DataProtocol, R>(
        conversationKey: Data,
        nonce: Info,
        _ body: (
            _ chachaKey: UnsafeRawBufferPointer,
            _ chachaNonce: UnsafeRawBufferPointer,
            _ hmacKey: UnsafeRawBufferPointer
        ) throws -> R
    ) throws -> R {
        guard conversationKey.count == 32 else { throw Error.invalidKeyLength }
        guard nonce.count == 32 else { throw Error.invalidNonceLength }

        let expanded = HKDF<SHA256>.expand(
            pseudoRandomKey: SymmetricKey(data: conversationKey),
            info: nonce,
            outputByteCount: 76
        )
        return try expanded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count == 76 else {
                throw Error.invalidPayload
            }
            return try body(
                UnsafeRawBufferPointer(start: base, count: 32),
                UnsafeRawBufferPointer(start: base + 32, count: 12),
                UnsafeRawBufferPointer(start: base + 44, count: 32)
            )
        }
    }

    // MARK: - Padding (NIP-44 exact formula)

    static func calcPaddedLength(_ unpaddedLength: Int) throws -> Int {
        guard unpaddedLength >= minPlaintextSize, unpaddedLength <= maxPlaintextSize else {
            throw Error.invalidPlaintextLength
        }
        if unpaddedLength <= 32 {
            return 32
        }
        let nextPower = 1 << (Int(floor(log2(Double(unpaddedLength - 1)))) + 1)
        let chunk = nextPower <= 256 ? 32 : nextPower / 8
        return chunk * (((unpaddedLength - 1) / chunk) + 1)
    }

    // MARK: - Encrypt & Decrypt

    static func encrypt(
        plaintext: String,
        conversationKey: Data,
        nonce providedNonce: Data? = nil
    ) throws -> String {
        guard conversationKey.count == 32 else {
            throw Error.invalidKeyLength
        }
        if let providedNonce, providedNonce.count != 32 {
            throw Error.invalidNonceLength
        }

        let plaintextLen = plaintext.utf8.count
        let paddedLen = try calcPaddedLength(plaintextLen)
        let ciphertextLen = 2 + paddedLen
        let macOffset = 33 + ciphertextLen
        let totalLen = macOffset + 32

        // Stage version, nonce, length-prefixed padded plaintext, ciphertext, and MAC
        // in one zero-initialized wire buffer (`Data(count:)` zeros padding bytes).
        var payload = Data(count: totalLen)
        defer { wipe(&payload) }

        var nonceTuple = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        if let providedNonce {
            providedNonce.withUnsafeBytes { raw in
                guard let src = raw.baseAddress else { return }
                withUnsafeMutableBytes(of: &nonceTuple) { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(start: src, count: 32))
                }
            }
        } else {
            let status = withUnsafeMutableBytes(of: &nonceTuple) { raw in
                SecRandomCopyBytes(kSecRandomDefault, 32, raw.baseAddress!)
            }
            guard status == errSecSuccess else {
                throw Error.randomGenerationFailed
            }
        }

        payload.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            base[0] = version
            withUnsafeBytes(of: &nonceTuple) { nonceRaw in
                if let nonceSrc = nonceRaw.baseAddress {
                    UnsafeMutableRawPointer(base + 1).copyMemory(from: nonceSrc, byteCount: 32)
                }
            }
            base[33] = UInt8((plaintextLen >> 8) & 0xFF)
            base[34] = UInt8(plaintextLen & 0xFF)

            let ptDst = base + 35
            let copied = plaintext.utf8.withContiguousStorageIfAvailable { utf8 -> Bool in
                if let src = utf8.baseAddress, utf8.count == plaintextLen {
                    ptDst.update(from: src, count: plaintextLen)
                    return true
                }
                return false
            } ?? false
            if !copied {
                var idx = 0
                for byte in plaintext.utf8 {
                    ptDst[idx] = byte
                    idx &+= 1
                }
            }
        }

        try withUnsafeBytes(of: &nonceTuple) { nonceBuf in
            try withMessageKeys(conversationKey: conversationKey, nonce: nonceBuf) { chachaKey, chachaNonce, hmacKey in
                payload.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    chacha20XORInPlace(
                        bytes: base + 33,
                        count: ciphertextLen,
                        key: chachaKey,
                        nonce: chachaNonce,
                        initialCounter: 0
                    )
                }

                var hmac = HMAC<SHA256>(key: SymmetricKey(data: hmacKey))
                hmac.update(data: nonceBuf)
                payload.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        hmac.update(data: UnsafeRawBufferPointer(start: base + 33, count: ciphertextLen))
                    }
                }
                let mac = hmac.finalize()
                payload.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    mac.withUnsafeBytes { macRaw in
                        if let macSrc = macRaw.baseAddress {
                            (base + macOffset).copyMemory(from: macSrc, byteCount: 32)
                        }
                    }
                }
            }
        }

        return payload.base64EncodedString()
    }

    static func decrypt(
        payload: String,
        conversationKey: Data
    ) throws -> String {
        try decryptUnpaddedUTF8(payload: payload, conversationKey: conversationKey) { buf in
            guard let text = String(bytes: buf, encoding: .utf8) else {
                throw Error.invalidUTF8
            }
            return text
        }
    }

    /// Decrypts a NIP-44 v2 payload directly into validated UTF-8 bytes without
    /// allocating an intermediate `String` (used when decoding JSON inner events).
    static func decryptUTF8Data(
        payload: String,
        conversationKey: Data
    ) throws -> Data {
        try decryptUnpaddedUTF8(payload: payload, conversationKey: conversationKey) { buf in
            guard isValidUTF8(buf) else {
                throw Error.invalidUTF8
            }
            return Data(buf)
        }
    }

    private static func decryptUnpaddedUTF8<R>(
        payload: String,
        conversationKey: Data,
        transform: (UnsafeBufferPointer<UInt8>) throws -> R
    ) throws -> R {
        guard !payload.isEmpty, payload.utf8.first != UInt8(ascii: "#") else {
            throw Error.invalidPayload
        }
        guard payload.utf8.count >= minBase64Length,
              payload.utf8.count <= maxBase64Length else {
            throw Error.invalidPayload
        }
        guard var decoded = Data(base64Encoded: payload),
              decoded.count >= minPayloadLength,
              decoded.count <= maxPayloadLength else {
            throw Error.invalidPayload
        }
        defer { wipe(&decoded) }

        let payloadVersion = decoded[0]
        guard payloadVersion == version else {
            throw Error.unsupportedVersion(payloadVersion)
        }

        let ciphertextEnd = decoded.count - 32
        let ciphertextLen = ciphertextEnd - 33

        var nonceTuple = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        decoded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            withUnsafeMutableBytes(of: &nonceTuple) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: base + 1, count: 32))
            }
        }

        try withUnsafeBytes(of: &nonceTuple) { nonceBuf in
            try withMessageKeys(conversationKey: conversationKey, nonce: nonceBuf) { chachaKey, chachaNonce, hmacKey in
                var hmac = HMAC<SHA256>(key: SymmetricKey(data: hmacKey))
                hmac.update(data: nonceBuf)
                decoded.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        hmac.update(data: UnsafeRawBufferPointer(start: base + 33, count: ciphertextLen))
                    }
                }
                let expectedMAC = hmac.finalize()
                let macMatches = expectedMAC.withUnsafeBytes { expectedRaw in
                    decoded.withUnsafeBytes { decodedRaw in
                        guard let expectedBase = expectedRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let decodedBase = decodedRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                            return false
                        }
                        return constantTimeEqual(expectedBase, decodedBase + ciphertextEnd, count: 32)
                    }
                }
                guard macMatches else {
                    throw Error.invalidMAC
                }

                decoded.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    chacha20XORInPlace(
                        bytes: base + 33,
                        count: ciphertextLen,
                        key: chachaKey,
                        nonce: chachaNonce,
                        initialCounter: 0
                    )
                }
            }
        }

        let unpaddedLen = (Int(decoded[33]) << 8) | Int(decoded[34])
        guard unpaddedLen >= minPlaintextSize, unpaddedLen <= maxPlaintextSize else {
            throw Error.invalidPadding
        }
        let expectedPaddedLen = try calcPaddedLength(unpaddedLen)
        guard ciphertextLen == 2 + expectedPaddedLen else {
            throw Error.invalidPadding
        }

        let plaintextStart = 35
        let plaintextEnd = plaintextStart + unpaddedLen
        return try decoded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                throw Error.invalidPadding
            }
            for i in plaintextEnd..<ciphertextEnd where base[i] != 0 {
                throw Error.invalidPadding
            }
            return try transform(UnsafeBufferPointer(start: base + plaintextStart, count: unpaddedLen))
        }
    }

    static func isValidUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var decoder = UTF8()
        var iterator = bytes.makeIterator()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue:
                continue
            case .emptyInput:
                return true
            case .error:
                return false
            }
        }
    }

    private static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 {
                _ = memset_s(base, raw.count, 0, raw.count)
            }
        }
        data = Data()
    }

    /// Cheap syntactic probe: returns true when `ciphertext` looks like a standard
    /// NIP-44 v2 Base64 payload (starts with version byte 0x02 → Base64 prefix 'A' + [g-v] or valid base64 decoding to 0x02)
    /// and NOT a legacy BitChat `v2:` payload.
    static func isLikelyNIP44v2Payload(_ ciphertext: String) -> Bool {
        guard !ciphertext.hasPrefix("v2:"),
              !ciphertext.hasPrefix("#"),
              ciphertext.utf8.count >= minBase64Length,
              ciphertext.utf8.count <= maxBase64Length else {
            return false
        }
        // First byte 0x02 -> top 6 bits are 000000 ('A'), next 2 bits are 10 (indices 32..47: 'g'..'v')
        var iter = ciphertext.utf8.makeIterator()
        guard let first = iter.next(), let second = iter.next() else { return false }
        return first == UInt8(ascii: "A") && (second >= UInt8(ascii: "g") && second <= UInt8(ascii: "v"))
    }

    // MARK: - Internals: Constant-time MAC compare & RFC 8439 ChaCha20

    private static func constantTimeEqual(
        _ lhs: UnsafePointer<UInt8>,
        _ rhs: UnsafePointer<UInt8>,
        count: Int
    ) -> Bool {
        var diff: UInt8 = 0
        var i = 0
        while i < count {
            diff |= lhs[i] ^ rhs[i]
            i &+= 1
        }
        return diff == 0
    }

    /// Raw RFC 8439 ChaCha20 stream cipher XORed in place (32-byte key, 12-byte nonce, 32-bit LE block counter).
    /// Vectorized with 4 stack `SIMD4<UInt32>` rows — zero heap allocations per 64-byte block.
    private static func chacha20XORInPlace(
        bytes: UnsafeMutablePointer<UInt8>,
        count total: Int,
        key: UnsafeRawBufferPointer,
        nonce: UnsafeRawBufferPointer,
        initialCounter: UInt32 = 0
    ) {
        precondition(key.count == 32 && nonce.count == 12)
        guard total > 0 else { return }

        let init0 = SIMD4<UInt32>(0x61707865, 0x3320646e, 0x79622d32, 0x6b206574)
        let init1 = SIMD4<UInt32>(
            loadLEWord(key, at: 0),
            loadLEWord(key, at: 4),
            loadLEWord(key, at: 8),
            loadLEWord(key, at: 12)
        )
        let init2 = SIMD4<UInt32>(
            loadLEWord(key, at: 16),
            loadLEWord(key, at: 20),
            loadLEWord(key, at: 24),
            loadLEWord(key, at: 28)
        )
        let n0 = loadLEWord(nonce, at: 0)
        let n1 = loadLEWord(nonce, at: 4)
        let n2 = loadLEWord(nonce, at: 8)

        let rawPtr = UnsafeMutableRawPointer(bytes)
        var counter = initialCounter
        var offset = 0

        while offset < total {
            let init3 = SIMD4<UInt32>(counter, n0, n1, n2)
            var r0 = init0
            var r1 = init1
            var r2 = init2
            var r3 = init3

            for _ in 0..<10 {
                // Column round
                r0 &+= r1; r3 ^= r0; r3 = (r3 &<< 16) | (r3 &>> 16)
                r2 &+= r3; r1 ^= r2; r1 = (r1 &<< 12) | (r1 &>> 20)
                r0 &+= r1; r3 ^= r0; r3 = (r3 &<< 8)  | (r3 &>> 24)
                r2 &+= r3; r1 ^= r2; r1 = (r1 &<< 7)  | (r1 &>> 25)

                // Align diagonals
                r1 = SIMD4<UInt32>(r1[1], r1[2], r1[3], r1[0])
                r2 = SIMD4<UInt32>(r2[2], r2[3], r2[0], r2[1])
                r3 = SIMD4<UInt32>(r3[3], r3[0], r3[1], r3[2])

                // Diagonal round
                r0 &+= r1; r3 ^= r0; r3 = (r3 &<< 16) | (r3 &>> 16)
                r2 &+= r3; r1 ^= r2; r1 = (r1 &<< 12) | (r1 &>> 20)
                r0 &+= r1; r3 ^= r0; r3 = (r3 &<< 8)  | (r3 &>> 24)
                r2 &+= r3; r1 ^= r2; r1 = (r1 &<< 7)  | (r1 &>> 25)

                // Restore column alignment
                r1 = SIMD4<UInt32>(r1[3], r1[0], r1[1], r1[2])
                r2 = SIMD4<UInt32>(r2[2], r2[3], r2[0], r2[1])
                r3 = SIMD4<UInt32>(r3[1], r3[2], r3[3], r3[0])
            }

            r0 &+= init0
            r1 &+= init1
            r2 &+= init2
            r3 &+= init3

            var block = (
                (UInt64(r0[0]) | (UInt64(r0[1]) << 32)).littleEndian,
                (UInt64(r0[2]) | (UInt64(r0[3]) << 32)).littleEndian,
                (UInt64(r1[0]) | (UInt64(r1[1]) << 32)).littleEndian,
                (UInt64(r1[2]) | (UInt64(r1[3]) << 32)).littleEndian,
                (UInt64(r2[0]) | (UInt64(r2[1]) << 32)).littleEndian,
                (UInt64(r2[2]) | (UInt64(r2[3]) << 32)).littleEndian,
                (UInt64(r3[0]) | (UInt64(r3[1]) << 32)).littleEndian,
                (UInt64(r3[2]) | (UInt64(r3[3]) << 32)).littleEndian
            )

            let blockLen = min(64, total - offset)
            withUnsafeMutableBytes(of: &block) { ksBuf in
                guard let ksBase = ksBuf.baseAddress else { return }
                let ksBytes = ksBase.assumingMemoryBound(to: UInt8.self)
                var i = 0
                while i + 8 <= blockLen {
                    let xored = rawPtr.loadUnaligned(fromByteOffset: offset + i, as: UInt64.self)
                        ^ ksBase.load(fromByteOffset: i, as: UInt64.self)
                    ksBase.storeBytes(of: xored, toByteOffset: i, as: UInt64.self)
                    i += 8
                }
                while i < blockLen {
                    ksBytes[i] ^= bytes[offset + i]
                    i += 1
                }
                rawPtr.advanced(by: offset).copyMemory(from: ksBase, byteCount: blockLen)
            }

            offset += blockLen
            counter &+= 1
        }
    }

    @inline(__always)
    private static func loadLEWord(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }
}
