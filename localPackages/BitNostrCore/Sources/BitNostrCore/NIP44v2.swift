//
// NIP44v2.swift
// BitNostrCore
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

public enum NIP44v2 {
    public enum Error: Swift.Error, Equatable, Sendable {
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

    public static let version: UInt8 = 2
    public static let minPlaintextSize = 1
    public static let maxPlaintextSize = 65_535
    public static let minPayloadLength = 99   // 1 version + 32 nonce + 2 len + 32 min pad + 32 mac
    public static let maxPayloadLength = 65_603 // 1 version + 32 nonce + 2 len + 65536 max pad + 32 mac
    public static let minBase64Length = 132
    public static let maxBase64Length = 87_472

    private static let salt = Data("nip44-v2".utf8)

    // MARK: - Key Schedule

    /// Derives the 32-byte NIP-44 v2 conversation key using secp256k1 ECDH (x-only)
    /// and `HKDF-Extract(salt: "nip44-v2", ikm: sharedX)`.
    public static func conversationKey(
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
        defer { NostrEventCrypto.zeroize(&sharedX) }
        let prk = HKDF<SHA256>.extract(
            inputKeyMaterial: SymmetricKey(data: sharedX),
            salt: salt
        )
        return prk.withUnsafeBytes { Data($0) }
    }

    /// RFC 5869 HKDF-Expand using HMAC-SHA256.
    // periphery:ignore - public NIP44v2 API exercised by BitNostrCoreTests
    public static func hkdfExpandSHA256(prk: Data, info: Data, outputByteCount: Int) -> Data {
        precondition(outputByteCount >= 0)
        guard outputByteCount > 0 else { return Data() }
        var result = Data(count: outputByteCount)
        prk.withUnsafeBytes { prkRaw in
            info.withUnsafeBytes { infoRaw in
                result.withUnsafeMutableBytes { outRaw in
                    hkdfExpandSHA256(prk: prkRaw, info: infoRaw, into: outRaw)
                }
            }
        }
        return result
    }

    private static func hkdfExpandSHA256(
        prk: UnsafeRawBufferPointer,
        info: UnsafeRawBufferPointer,
        into out: UnsafeMutableRawBufferPointer
    ) {
        let outputByteCount = out.count
        guard outputByteCount > 0, let outBase = out.baseAddress else { return }
        let hashLen = 32
        let n = (outputByteCount + hashLen - 1) / hashLen
        precondition(n <= 255)

        let key = SymmetricKey(data: prk)
        var previous: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
        defer {
            withUnsafeMutableBytes(of: &previous) { raw in
                if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
            }
        }

        var offset = 0
        for counter in 1...n {
            var hmac = HMAC<SHA256>(key: key)
            if counter > 1 {
                withUnsafeBytes(of: &previous) { hmac.update(data: $0) }
            }
            if !info.isEmpty {
                hmac.update(data: info)
            }
            var counterByte = UInt8(counter)
            withUnsafeBytes(of: &counterByte) { hmac.update(data: $0) }
            let mac = hmac.finalize()
            let copyCount = min(hashLen, outputByteCount - offset)
            mac.withUnsafeBytes { macRaw in
                guard let macBase = macRaw.baseAddress else { return }
                outBase.advanced(by: offset).copyMemory(from: macBase, byteCount: copyCount)
                if counter < n {
                    withUnsafeMutableBytes(of: &previous) { prevRaw in
                        prevRaw.baseAddress?.copyMemory(from: macBase, byteCount: hashLen)
                    }
                }
            }
            offset &+= copyCount
        }
    }

    /// Expands `conversationKey` and `nonce` into a stack-resident 76-byte
    /// buffer `(chachaKey: 32B, chachaNonce: 12B, hmacKey: 32B)` and zeroizes
    /// the stack buffer before returning, avoiding intermediate heap copies.
    private static func withMessageKeys<T>(
        conversationKey: Data,
        nonce: UnsafeRawBufferPointer,
        body: (
            _ chachaKey: UnsafeRawBufferPointer,
            _ chachaNonce: UnsafeRawBufferPointer,
            _ hmacKey: UnsafeRawBufferPointer
        ) throws -> T
    ) throws -> T {
        guard conversationKey.count == 32 else { throw Error.invalidKeyLength }
        guard nonce.count == 32 else { throw Error.invalidNonceLength }

        var expanded: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        )
        defer {
            withUnsafeMutableBytes(of: &expanded) { raw in
                if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
            }
        }

        conversationKey.withUnsafeBytes { keyRaw in
            withUnsafeMutableBytes(of: &expanded) { expMut in
                guard let expBase = expMut.baseAddress else { return }
                let out = UnsafeMutableRawBufferPointer(start: expBase, count: 76)
                hkdfExpandSHA256(prk: keyRaw, info: nonce, into: out)
            }
        }

        return try withUnsafeBytes(of: &expanded) { expRaw in
            guard let base = expRaw.baseAddress else { throw Error.invalidPayload }
            return try body(
                UnsafeRawBufferPointer(start: base, count: 32),
                UnsafeRawBufferPointer(start: base.advanced(by: 32), count: 12),
                UnsafeRawBufferPointer(start: base.advanced(by: 44), count: 32)
            )
        }
    }

    /// Expands a 32-byte conversation key and 32-byte nonce into
    /// `(chachaKey: 32B, chachaNonce: 12B, hmacKey: 32B)` per RFC 5869 HKDF-Expand.
    // periphery:ignore - public NIP44v2 API exercised by BitNostrCoreTests
    public static func messageKeys(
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

    // MARK: - Padding (NIP-44 exact formula)

    public static func calcPaddedLength(_ unpaddedLength: Int) throws -> Int {
        guard unpaddedLength >= minPlaintextSize, unpaddedLength <= maxPlaintextSize else {
            throw Error.invalidPlaintextLength
        }
        if unpaddedLength <= 32 {
            return 32
        }
        let nextPower = 1 << (Int.bitWidth - (unpaddedLength - 1).leadingZeroBitCount)
        let chunk = nextPower <= 256 ? 32 : nextPower / 8
        return chunk * (((unpaddedLength - 1) / chunk) + 1)
    }

    // periphery:ignore - public NIP44v2 API exercised by BitNostrCoreTests
    public static func pad(_ plaintext: Data) throws -> Data {
        let len = plaintext.count
        let paddedLen = try calcPaddedLength(len)
        var out = Data(count: 2 + paddedLen)
        out.withUnsafeMutableBytes { outMut in
            guard let dst = outMut.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            dst[0] = UInt8((len >> 8) & 0xFF)
            dst[1] = UInt8(len & 0xFF)
            plaintext.withUnsafeBytes { ptRaw in
                if let src = ptRaw.baseAddress, len > 0 {
                    UnsafeMutableRawPointer(dst.advanced(by: 2)).copyMemory(from: src, byteCount: len)
                }
            }
        }
        return out
    }

    private static func validateUnpaddedLength(in padded: UnsafeRawBufferPointer) throws -> Int {
        guard padded.count >= 2 + 32, let base = padded.baseAddress else {
            throw Error.invalidPadding
        }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let unpaddedLen = (Int(bytes[0]) << 8) | Int(bytes[1])
        guard unpaddedLen >= minPlaintextSize, unpaddedLen <= maxPlaintextSize else {
            throw Error.invalidPadding
        }
        let expectedPaddedLen = try calcPaddedLength(unpaddedLen)
        guard padded.count == 2 + expectedPaddedLen else {
            throw Error.invalidPadding
        }
        // Verify trailing padding bytes are zero.
        for i in (2 + unpaddedLen)..<padded.count where bytes[i] != 0 {
            throw Error.invalidPadding
        }
        return unpaddedLen
    }

    // periphery:ignore - public NIP44v2 API exercised by BitNostrCoreTests
    public static func unpad(_ padded: Data) throws -> Data {
        let unpaddedLen = try padded.withUnsafeBytes { try validateUnpaddedLength(in: $0) }
        return Data(padded[2..<(2 + unpaddedLen)])
    }

    // MARK: - Encrypt & Decrypt

    public static func encrypt(
        plaintext: String,
        conversationKey: Data,
        nonce providedNonce: Data? = nil
    ) throws -> String {
        let utf8Count = plaintext.utf8.count
        guard utf8Count >= minPlaintextSize,
              utf8Count <= maxPlaintextSize else {
            throw Error.invalidPlaintextLength
        }
        if let providedNonce {
            guard providedNonce.count == 32 else { throw Error.invalidNonceLength }
        }
        guard conversationKey.count == 32 else {
            throw Error.invalidKeyLength
        }

        let paddedLen = try calcPaddedLength(utf8Count)
        let paddedCount = 2 + paddedLen
        var payload = Data(count: 1 + 32 + paddedCount + 32)
        try payload.withUnsafeMutableBytes { payloadMut in
            guard let pBase = payloadMut.baseAddress else { throw Error.invalidPayload }
            pBase.storeBytes(of: version, as: UInt8.self)
            let noncePtr = pBase.advanced(by: 1)
            if let providedNonce {
                providedNonce.withUnsafeBytes { nRaw in
                    if let nBase = nRaw.baseAddress {
                        noncePtr.copyMemory(from: nBase, byteCount: 32)
                    }
                }
            } else {
                let status = SecRandomCopyBytes(kSecRandomDefault, 32, noncePtr)
                guard status == errSecSuccess else {
                    throw Error.randomGenerationFailed
                }
            }

            let ctPtr = pBase.advanced(by: 1 + 32)
            let ctBytes = ctPtr.assumingMemoryBound(to: UInt8.self)
            var plaintextCopy = plaintext
            plaintextCopy.withUTF8 { utf8Raw in
                let len = utf8Raw.count
                ctBytes[0] = UInt8((len >> 8) & 0xFF)
                ctBytes[1] = UInt8(len & 0xFF)
                if let src = utf8Raw.baseAddress, len > 0 {
                    ctPtr.advanced(by: 2).copyMemory(from: src, byteCount: len)
                }
            }

            let nonceBuf = UnsafeRawBufferPointer(start: noncePtr, count: 32)
            let ctRead = UnsafeRawBufferPointer(start: ctPtr, count: paddedCount)
            let ctMut = UnsafeMutableRawBufferPointer(start: ctPtr, count: paddedCount)
            let macPtr = ctPtr.advanced(by: paddedCount)

            try withMessageKeys(conversationKey: conversationKey, nonce: nonceBuf) { chachaKey, chachaNonce, hmacKey in
                // Encrypt padded plaintext in place to avoid allocating a separate scratch buffer.
                chacha20XOR(
                    input: ctRead,
                    output: ctMut,
                    key: chachaKey,
                    nonce: chachaNonce,
                    initialCounter: 0
                )
                var hmac = HMAC<SHA256>(key: SymmetricKey(data: hmacKey))
                hmac.update(data: nonceBuf)
                hmac.update(data: ctRead)
                let mac = hmac.finalize()
                mac.withUnsafeBytes { macRaw in
                    if let macBase = macRaw.baseAddress {
                        macPtr.copyMemory(from: macBase, byteCount: 32)
                    }
                }
            }
        }

        return payload.base64EncodedString()
    }

    public static func decrypt(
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
        guard let decoded = Data(base64Encoded: payload),
              decoded.count >= minPayloadLength,
              decoded.count <= maxPayloadLength else {
            throw Error.invalidPayload
        }

        let payloadVersion = decoded[0]
        guard payloadVersion == version else {
            throw Error.unsupportedVersion(payloadVersion)
        }
        guard conversationKey.count == 32 else {
            throw Error.invalidKeyLength
        }

        let ciphertextLen = decoded.count - 1 - 32 - 32
        var padded = Data(count: ciphertextLen)
        defer { wipe(&padded) }

        try decoded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw Error.invalidPayload }
            let nonceBuf = UnsafeRawBufferPointer(start: base.advanced(by: 1), count: 32)
            let ctBuf = UnsafeRawBufferPointer(start: base.advanced(by: 33), count: ciphertextLen)
            let providedMACBuf = UnsafeRawBufferPointer(start: base.advanced(by: 33 + ciphertextLen), count: 32)

            try withMessageKeys(conversationKey: conversationKey, nonce: nonceBuf) { chachaKey, chachaNonce, hmacKey in
                var hmac = HMAC<SHA256>(key: SymmetricKey(data: hmacKey))
                hmac.update(data: nonceBuf)
                hmac.update(data: ctBuf)
                let expectedMAC = hmac.finalize()
                let macMatches = expectedMAC.withUnsafeBytes { expectedRaw in
                    constantTimeEqual(providedMACBuf, expectedRaw)
                }
                guard macMatches else {
                    throw Error.invalidMAC
                }

                padded.withUnsafeMutableBytes { padMut in
                    chacha20XOR(
                        input: ctBuf,
                        output: padMut,
                        key: chachaKey,
                        nonce: chachaNonce,
                        initialCounter: 0
                    )
                }
            }
        }

        let unpaddedLen = try padded.withUnsafeBytes { try validateUnpaddedLength(in: $0) }
        let text: String? = padded.withUnsafeBytes { padRaw in
            guard let base = padRaw.baseAddress else { return nil }
            let slice = UnsafeRawBufferPointer(start: base.advanced(by: 2), count: unpaddedLen)
            return String(bytes: slice, encoding: .utf8)
        }
        guard let text else {
            throw Error.invalidUTF8
        }
        return text
    }

    private static func wipe(_ data: inout Data) {
        NostrEventCrypto.zeroize(&data)
        data = Data()
    }

    /// Cheap syntactic probe: returns true when `ciphertext` looks like a standard
    /// NIP-44 v2 Base64 payload (starts with version byte 0x02 → Base64 prefix 'A' + [g-v] or valid base64 decoding to 0x02)
    /// and NOT a legacy BitChat `v2:` payload.
    public static func isLikelyNIP44v2Payload(_ ciphertext: String) -> Bool {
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

    private static func constantTimeEqual(_ lhs: UnsafeRawBufferPointer, _ rhs: UnsafeRawBufferPointer) -> Bool {
        guard lhs.count == rhs.count else { return false }
        guard let lhsBase = lhs.baseAddress?.assumingMemoryBound(to: UInt8.self),
              let rhsBase = rhs.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            return lhs.isEmpty
        }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= lhsBase[i] ^ rhsBase[i]
        }
        return diff == 0
    }

    /// Raw RFC 8439 ChaCha20 stream cipher (32-byte key, 12-byte nonce, 32-bit LE block counter).
    /// Vectorized with 4 stack `SIMD4<UInt32>` rows — zero heap allocations per 64-byte block.
    // periphery:ignore - public NIP44v2 API exercised by BitNostrCoreTests
    public static func chacha20XOR(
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
                        chacha20XOR(
                            input: inBuf,
                            output: outBuf,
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

    private static func chacha20XOR(
        input: UnsafeRawBufferPointer,
        output: UnsafeMutableRawBufferPointer,
        key: UnsafeRawBufferPointer,
        nonce: UnsafeRawBufferPointer,
        initialCounter: UInt32
    ) {
        precondition(key.count == 32 && nonce.count == 12 && input.count == output.count)
        let total = input.count
        guard total > 0, let inBase = input.baseAddress, let outBase = output.baseAddress else { return }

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

    private static func loadLEWord(_ data: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        UInt32(littleEndian: data.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }
}
