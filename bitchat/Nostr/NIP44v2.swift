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

    /// Expands a 32-byte conversation key and 32-byte nonce into
    /// `(chachaKey: 32B, chachaNonce: 12B, hmacKey: 32B)` per RFC 5869 HKDF-Expand.
    static func messageKeys(
        conversationKey: Data,
        nonce: Data
    ) throws -> (chachaKey: Data, chachaNonce: Data, hmacKey: Data) {
        guard conversationKey.count == 32 else { throw Error.invalidKeyLength }
        guard nonce.count == 32 else { throw Error.invalidNonceLength }

        return try nonce.withUnsafeBytes { nonceRaw in
            try withMessageKeys(conversationKey: conversationKey, nonce: nonceRaw) { chachaKey, chachaNonce, hmacKey in
                (
                    chachaKey: Data(chachaKey),
                    chachaNonce: Data(chachaNonce),
                    hmacKey: Data(hmacKey)
                )
            }
        }
    }

    /// Zero-allocation stack-resident key schedule for `encrypt` and `decrypt`.
    /// Expands the 76-byte NIP-44 message key tuple inside a 96-byte stack
    /// buffer and wipes it with `memset_s` before returning.
    private static func withMessageKeys<T>(
        conversationKey: Data,
        nonce: UnsafeRawBufferPointer,
        _ body: (
            _ chachaKey: UnsafeRawBufferPointer,
            _ chachaNonce: UnsafeRawBufferPointer,
            _ hmacKey: UnsafeRawBufferPointer
        ) throws -> T
    ) throws -> T {
        guard conversationKey.count == 32 else { throw Error.invalidKeyLength }
        guard nonce.count == 32 else { throw Error.invalidNonceLength }

        var expanded = (
            UInt64(0), UInt64(0), UInt64(0), UInt64(0),
            UInt64(0), UInt64(0), UInt64(0), UInt64(0),
            UInt64(0), UInt64(0), UInt64(0), UInt64(0)
        )
        return try withUnsafeMutableBytes(of: &expanded) { raw in
            defer {
                if let base = raw.baseAddress {
                    _ = memset_s(base, 96, 0, 96)
                }
            }
            guard let base = raw.baseAddress else {
                throw Error.randomGenerationFailed
            }
            let prk = SymmetricKey(data: conversationKey)
            for counter in 1...3 {
                var hmac = HMAC<SHA256>(key: prk)
                if counter > 1 {
                    hmac.update(data: UnsafeRawBufferPointer(
                        start: base.advanced(by: (counter - 2) * 32),
                        count: 32
                    ))
                }
                hmac.update(data: nonce)
                var counterByte = UInt8(counter)
                withUnsafeBytes(of: &counterByte) { hmac.update(data: $0) }
                let mac = hmac.finalize()
                mac.withUnsafeBytes { macRaw in
                    if let src = macRaw.baseAddress {
                        memcpy(base.advanced(by: (counter - 1) * 32), src, 32)
                    }
                }
            }

            let chachaKey = UnsafeRawBufferPointer(start: base, count: 32)
            let chachaNonce = UnsafeRawBufferPointer(start: base.advanced(by: 32), count: 12)
            let hmacKey = UnsafeRawBufferPointer(start: base.advanced(by: 44), count: 32)
            return try body(chachaKey, chachaNonce, hmacKey)
        }
    }

    /// RFC 5869 HKDF-Expand using HMAC-SHA256.
    static func hkdfExpandSHA256(prk: Data, info: Data, outputByteCount: Int) -> Data {
        guard outputByteCount > 0 else { return Data() }
        let key = SymmetricKey(data: prk)
        let hashLen = 32
        let n = (outputByteCount + hashLen - 1) / hashLen
        precondition(n <= 255)

        var out = Data(count: outputByteCount)
        var prevBlock = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        withUnsafeMutableBytes(of: &prevBlock) { prevRaw in
            defer {
                if let prevBase = prevRaw.baseAddress {
                    _ = memset_s(prevBase, hashLen, 0, hashLen)
                }
            }
            guard let prevBase = prevRaw.baseAddress else { return }
            let prevBuf = UnsafeRawBufferPointer(start: prevBase, count: hashLen)

            out.withUnsafeMutableBytes { outRaw in
                guard let outBase = outRaw.baseAddress else { return }
                info.withUnsafeBytes { infoRaw in
                    var written = 0
                    for counter in 1...n {
                        var hmac = HMAC<SHA256>(key: key)
                        if counter > 1 {
                            hmac.update(data: prevBuf)
                        }
                        if !infoRaw.isEmpty {
                            hmac.update(data: infoRaw)
                        }
                        var counterByte = UInt8(counter)
                        withUnsafeBytes(of: &counterByte) { hmac.update(data: $0) }
                        let mac = hmac.finalize()
                        let toCopy = min(hashLen, outputByteCount - written)
                        mac.withUnsafeBytes { macRaw in
                            guard let src = macRaw.baseAddress else { return }
                            memcpy(outBase.advanced(by: written), src, toCopy)
                            if counter < n {
                                memcpy(prevBase, src, hashLen)
                            }
                        }
                        written += toCopy
                    }
                }
            }
        }
        return out
    }

    // MARK: - Padding (NIP-44 exact formula)

    static func calcPaddedLength(_ unpaddedLength: Int) throws -> Int {
        guard unpaddedLength >= minPlaintextSize, unpaddedLength <= maxPlaintextSize else {
            throw Error.invalidPlaintextLength
        }
        if unpaddedLength <= 32 {
            return 32
        }
        let nextPower = 1 << (Int.bitWidth - (unpaddedLength - 1).leadingZeroBitCount)
        let chunk = nextPower <= 256 ? 32 : (nextPower >> 3)
        return chunk * (((unpaddedLength - 1) / chunk) + 1)
    }

    static func pad(_ plaintext: Data) throws -> Data {
        let len = plaintext.count
        let paddedLen = try calcPaddedLength(len)
        var out = Data(count: 2 + paddedLen)
        out.withUnsafeMutableBytes { outRaw in
            guard let dst = outRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            dst[0] = UInt8((len >> 8) & 0xFF)
            dst[1] = UInt8(len & 0xFF)
            plaintext.withUnsafeBytes { srcRaw in
                if let src = srcRaw.baseAddress, len > 0 {
                    memcpy(dst.advanced(by: 2), src, len)
                }
            }
        }
        return out
    }

    static func unpad(_ padded: Data) throws -> Data {
        try padded.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let unpaddedLen = try unpaddedLength(in: bytes)
            guard let base = bytes.baseAddress else {
                throw Error.invalidPadding
            }
            return Data(bytes: base.advanced(by: 2), count: unpaddedLen)
        }
    }

    private static func unpaddedLength(in padded: UnsafeBufferPointer<UInt8>) throws -> Int {
        guard padded.count >= 2 + 32 else {
            throw Error.invalidPadding
        }
        let unpaddedLen = (Int(padded[0]) << 8) | Int(padded[1])
        guard unpaddedLen >= minPlaintextSize, unpaddedLen <= maxPlaintextSize else {
            throw Error.invalidPadding
        }
        let expectedPaddedLen = try calcPaddedLength(unpaddedLen)
        guard padded.count == 2 + expectedPaddedLen else {
            throw Error.invalidPadding
        }
        // Verify trailing padding bytes are zero.
        var i = 2 + unpaddedLen
        let count = padded.count
        while i < count {
            if padded[i] != 0 {
                throw Error.invalidPadding
            }
            i &+= 1
        }
        return unpaddedLen
    }

    // MARK: - Encrypt & Decrypt

    static func encrypt(
        plaintext: String,
        conversationKey: Data,
        nonce providedNonce: Data? = nil
    ) throws -> String {
        let len = plaintext.utf8.count
        guard len >= minPlaintextSize, len <= maxPlaintextSize else {
            throw Error.invalidPlaintextLength
        }
        if let providedNonce {
            guard providedNonce.count == 32 else { throw Error.invalidNonceLength }
        }
        guard conversationKey.count == 32 else {
            throw Error.invalidKeyLength
        }

        let paddedLen = try calcPaddedLength(len)
        let paddedSectionLen = 2 + paddedLen
        let totalLen = 1 + 32 + paddedSectionLen + 32

        // Single zero-initialized payload buffer: padding tail bytes are already 0,
        // plaintext is written once and encrypted in-place before MAC generation.
        var payload = Data(count: totalLen)
        var plaintextExposed = false
        defer {
            if plaintextExposed {
                wipe(&payload)
            }
        }

        try payload.withUnsafeMutableBytes { outRaw in
            guard let rawBase = outRaw.baseAddress else {
                throw Error.randomGenerationFailed
            }
            let base = rawBase.assumingMemoryBound(to: UInt8.self)
            base[0] = version

            if let providedNonce {
                providedNonce.withUnsafeBytes { nonceRaw in
                    if let src = nonceRaw.baseAddress {
                        memcpy(base.advanced(by: 1), src, 32)
                    }
                }
            } else {
                let status = SecRandomCopyBytes(kSecRandomDefault, 32, base.advanced(by: 1))
                guard status == errSecSuccess else {
                    throw Error.randomGenerationFailed
                }
            }

            base[33] = UInt8((len >> 8) & 0xFF)
            base[34] = UInt8(len & 0xFF)
            plaintextExposed = true
            var plaintextCopy = plaintext
            plaintextCopy.withUTF8 { utf8 in
                if let src = utf8.baseAddress, !utf8.isEmpty {
                    memcpy(base.advanced(by: 35), src, utf8.count)
                }
            }

            let nonceBuf = UnsafeRawBufferPointer(start: rawBase.advanced(by: 1), count: 32)
            let paddedMutPtr = rawBase.advanced(by: 33)

            try withMessageKeys(conversationKey: conversationKey, nonce: nonceBuf) { chachaKey, chachaNonce, hmacKey in
                chacha20XORRaw(
                    input: paddedMutPtr,
                    output: paddedMutPtr,
                    count: paddedSectionLen,
                    key: chachaKey,
                    nonce: chachaNonce,
                    initialCounter: 0
                )
                plaintextExposed = false

                let mac = computeHMAC(
                    key: hmacKey,
                    aad: nonceBuf,
                    message: UnsafeRawBufferPointer(start: paddedMutPtr, count: paddedSectionLen)
                )
                mac.withUnsafeBytes { macRaw in
                    if let src = macRaw.baseAddress {
                        memcpy(rawBase.advanced(by: 33 + paddedSectionLen), src, 32)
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

        let payloadVersion = decoded[0]
        guard payloadVersion == version else {
            throw Error.unsupportedVersion(payloadVersion)
        }

        let paddedSectionLen = decoded.count - 1 - 32 - 32
        return try decoded.withUnsafeMutableBytes { raw -> String in
            guard let rawBase = raw.baseAddress else {
                throw Error.invalidPayload
            }
            let bytes = rawBase.assumingMemoryBound(to: UInt8.self)
            let nonceBuf = UnsafeRawBufferPointer(start: rawBase.advanced(by: 1), count: 32)
            let ciphertextPtr = rawBase.advanced(by: 33)
            let ciphertextBuf = UnsafeRawBufferPointer(start: ciphertextPtr, count: paddedSectionLen)
            let providedMAC = UnsafeRawBufferPointer(start: rawBase.advanced(by: 33 + paddedSectionLen), count: 32)

            return try withMessageKeys(conversationKey: conversationKey, nonce: nonceBuf) { chachaKey, chachaNonce, hmacKey in
                let expectedMAC = computeHMAC(key: hmacKey, aad: nonceBuf, message: ciphertextBuf)
                guard constantTimeEqual32(expectedMAC, providedMAC) else {
                    throw Error.invalidMAC
                }

                defer {
                    _ = memset_s(ciphertextPtr, paddedSectionLen, 0, paddedSectionLen)
                }
                chacha20XORRaw(
                    input: ciphertextPtr,
                    output: ciphertextPtr,
                    count: paddedSectionLen,
                    key: chachaKey,
                    nonce: chachaNonce,
                    initialCounter: 0
                )

                let paddedBytes = UnsafeBufferPointer(start: bytes.advanced(by: 33), count: paddedSectionLen)
                let unpaddedLen = try unpaddedLength(in: paddedBytes)
                let plaintextSlice = UnsafeBufferPointer(start: bytes.advanced(by: 35), count: unpaddedLen)
                guard let text = String(bytes: plaintextSlice, encoding: .utf8) else {
                    throw Error.invalidUTF8
                }
                return text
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

    // MARK: - Internals: HMAC-SHA256 & RFC 8439 ChaCha20

    private static func computeHMAC(
        key: UnsafeRawBufferPointer,
        aad: UnsafeRawBufferPointer,
        message: UnsafeRawBufferPointer
    ) -> HMAC<SHA256>.MAC {
        var hmac = HMAC<SHA256>(key: SymmetricKey(data: key))
        hmac.update(data: aad)
        if !message.isEmpty {
            hmac.update(data: message)
        }
        return hmac.finalize()
    }

    private static func constantTimeEqual32(_ expected: HMAC<SHA256>.MAC, _ provided: UnsafeRawBufferPointer) -> Bool {
        guard provided.count == 32 else { return false }
        return expected.withUnsafeBytes { expectedRaw in
            guard expectedRaw.count == 32 else { return false }
            let a = expectedRaw.bindMemory(to: UInt8.self)
            let b = provided.bindMemory(to: UInt8.self)
            var diff: UInt8 = 0
            for i in 0..<32 {
                diff |= a[i] ^ b[i]
            }
            return diff == 0
        }
    }

    /// Raw RFC 8439 ChaCha20 stream cipher (32-byte key, 12-byte nonce, 32-bit LE block counter).
    /// Vectorized with 4 stack `SIMD4<UInt32>` rows — zero heap allocations per 64-byte block.
    static func chacha20XOR(
        data: Data,
        key: Data,
        nonce: Data,
        initialCounter: UInt32 = 0
    ) -> Data {
        precondition(key.count == 32 && nonce.count == 12)
        let total = data.count
        guard total > 0 else { return Data() }

        var out = Data(count: total)
        data.withUnsafeBytes { inBuf in
            out.withUnsafeMutableBytes { outBuf in
                key.withUnsafeBytes { keyBuf in
                    nonce.withUnsafeBytes { nonceBuf in
                        guard let inBase = inBuf.baseAddress,
                              let outBase = outBuf.baseAddress else { return }
                        chacha20XORRaw(
                            input: inBase,
                            output: outBase,
                            count: total,
                            key: keyBuf,
                            nonce: nonceBuf,
                            initialCounter: initialCounter
                        )
                    }
                }
            }
        }
        return out
    }

    /// Core ChaCha20 XOR operating directly on raw pointers; `input` and `output`
    /// may alias for in-place encryption/decryption.
    private static func chacha20XORRaw(
        input inBase: UnsafeRawPointer,
        output outBase: UnsafeMutableRawPointer,
        count total: Int,
        key: UnsafeRawBufferPointer,
        nonce: UnsafeRawBufferPointer,
        initialCounter: UInt32
    ) {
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
                r0[0].littleEndian, r0[1].littleEndian, r0[2].littleEndian, r0[3].littleEndian,
                r1[0].littleEndian, r1[1].littleEndian, r1[2].littleEndian, r1[3].littleEndian,
                r2[0].littleEndian, r2[1].littleEndian, r2[2].littleEndian, r2[3].littleEndian,
                r3[0].littleEndian, r3[1].littleEndian, r3[2].littleEndian, r3[3].littleEndian
            )

            let blockLen = min(64, total - offset)
            withUnsafeBytes(of: &block) { ksBuf in
                guard let ksBase = ksBuf.baseAddress else { return }
                var i = 0
                while i + 8 <= blockLen {
                    let v = inBase.loadUnaligned(fromByteOffset: offset + i, as: UInt64.self)
                        ^ ksBase.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                    outBase.storeBytes(of: v, toByteOffset: offset + i, as: UInt64.self)
                    i += 8
                }
                while i < blockLen {
                    let b = inBase.load(fromByteOffset: offset + i, as: UInt8.self)
                        ^ ksBase.load(fromByteOffset: i, as: UInt8.self)
                    outBase.storeBytes(of: b, toByteOffset: offset + i, as: UInt8.self)
                    i += 1
                }
            }

            offset += blockLen
            counter &+= 1
        }
    }

    @inline(__always)
    private static func loadLEWord(_ raw: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }
}
