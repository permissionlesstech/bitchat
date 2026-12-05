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

        return try withExpandedMessageKeys(conversationKey: conversationKey, nonce: nonce) { chachaKey, chachaNonce, hmacKey in
            let hmacKeyData = hmacKey.withUnsafeBytes { Data($0) }
            return (
                chachaKey: Data(chachaKey),
                chachaNonce: Data(chachaNonce),
                hmacKey: hmacKeyData
            )
        }
    }

    /// RFC 5869 HKDF-Expand using HMAC-SHA256.
    static func hkdfExpandSHA256(prk: Data, info: Data, outputByteCount: Int) -> Data {
        guard outputByteCount > 0 else { return Data() }
        var okm = Data(count: outputByteCount)
        okm.withUnsafeMutableBytes { raw in
            info.withUnsafeBytes { infoRaw in
                expandHKDFSHA256(prk: prk, info: infoRaw, into: raw)
            }
        }
        return okm
    }

    /// Expands a 32-byte conversation key and 32-byte nonce into a wiped stack/temporary
    /// buffer so encrypt and decrypt derive per-message keys without intermediate `Data`
    /// allocations.
    private static func withExpandedMessageKeys<Result>(
        conversationKey: Data,
        nonce: UnsafeRawBufferPointer,
        _ body: (
            _ chachaKey: UnsafeRawBufferPointer,
            _ chachaNonce: UnsafeRawBufferPointer,
            _ hmacKey: SymmetricKey
        ) throws -> Result
    ) throws -> Result {
        guard conversationKey.count == 32 else { throw Error.invalidKeyLength }
        guard nonce.count == 32 else { throw Error.invalidNonceLength }

        return try withUnsafeTemporaryAllocation(byteCount: 76, alignment: 8) { raw in
            defer {
                if let base = raw.baseAddress {
                    _ = memset_s(base, 76, 0, 76)
                }
            }
            expandHKDFSHA256(prk: conversationKey, info: nonce, into: raw)
            let chachaKey = UnsafeRawBufferPointer(rebasing: raw[0..<32])
            let chachaNonce = UnsafeRawBufferPointer(rebasing: raw[32..<44])
            let hmacKey = SymmetricKey(data: UnsafeRawBufferPointer(rebasing: raw[44..<76]))
            return try body(chachaKey, chachaNonce, hmacKey)
        }
    }

    private static func withExpandedMessageKeys<Result>(
        conversationKey: Data,
        nonce: Data,
        _ body: (
            _ chachaKey: UnsafeRawBufferPointer,
            _ chachaNonce: UnsafeRawBufferPointer,
            _ hmacKey: SymmetricKey
        ) throws -> Result
    ) throws -> Result {
        try nonce.withUnsafeBytes { nonceRaw in
            try withExpandedMessageKeys(conversationKey: conversationKey, nonce: nonceRaw, body)
        }
    }

    private static func expandHKDFSHA256(
        prk: Data,
        info: UnsafeRawBufferPointer,
        into output: UnsafeMutableRawBufferPointer
    ) {
        let outputByteCount = output.count
        guard outputByteCount > 0, let outBase = output.baseAddress else { return }
        let key = SymmetricKey(data: prk)
        let hashLen = 32
        let n = (outputByteCount + hashLen - 1) / hashLen
        precondition(n <= 255)

        var previousMAC: HMAC<SHA256>.MAC?
        var offset = 0
        for counter in 1...n {
            var hmac = HMAC<SHA256>(key: key)
            if let previousMAC {
                previousMAC.withUnsafeBytes { hmac.update(data: $0) }
            }
            if !info.isEmpty {
                hmac.update(data: info)
            }
            var counterByte = UInt8(counter)
            withUnsafeBytes(of: &counterByte) { hmac.update(data: $0) }
            let mac = hmac.finalize()
            let copyLen = min(hashLen, outputByteCount - offset)
            mac.withUnsafeBytes { macRaw in
                if let macBase = macRaw.baseAddress {
                    outBase.advanced(by: offset).copyMemory(from: macBase, byteCount: copyLen)
                }
            }
            previousMAC = mac
            offset += copyLen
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

    static func pad(_ plaintext: Data) throws -> Data {
        let len = plaintext.count
        let paddedLen = try calcPaddedLength(len)
        var out = Data(count: 2 + paddedLen)
        out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            base[0] = UInt8((len >> 8) & 0xFF)
            base[1] = UInt8(len & 0xFF)
            plaintext.withUnsafeBytes { src in
                if let srcBase = src.baseAddress, len > 0 {
                    UnsafeMutableRawPointer(base.advanced(by: 2)).copyMemory(from: srcBase, byteCount: len)
                }
            }
        }
        return out
    }

    private static func unpaddedRange(in padded: Data) throws -> Range<Data.Index> {
        guard padded.count >= 2 + 32 else {
            throw Error.invalidPadding
        }
        let unpaddedLen: Int = padded.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return (Int(bytes[0]) << 8) | Int(bytes[1])
        }
        guard unpaddedLen >= minPlaintextSize, unpaddedLen <= maxPlaintextSize else {
            throw Error.invalidPadding
        }
        let expectedPaddedLen = try calcPaddedLength(unpaddedLen)
        guard padded.count == 2 + expectedPaddedLen else {
            throw Error.invalidPadding
        }
        let validZeroPad = padded.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in (2 + unpaddedLen)..<raw.count where bytes[i] != 0 {
                return false
            }
            return true
        }
        guard validZeroPad else {
            throw Error.invalidPadding
        }
        let start = padded.startIndex + 2
        return start..<(start + unpaddedLen)
    }

    static func unpad(_ padded: Data) throws -> Data {
        let range = try unpaddedRange(in: padded)
        return Data(padded[range])
    }

    // MARK: - Encrypt & Decrypt

    static func encrypt(
        plaintext: String,
        conversationKey: Data,
        nonce providedNonce: Data? = nil
    ) throws -> String {
        guard conversationKey.count == 32 else { throw Error.invalidKeyLength }
        if let providedNonce {
            guard providedNonce.count == 32 else { throw Error.invalidNonceLength }
        }

        var utf8String = plaintext
        return try utf8String.withUTF8 { utf8Buf in
            let utf8Len = utf8Buf.count
            let paddedLen = try calcPaddedLength(utf8Len)

            var nonceWords = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
            defer {
                withUnsafeMutableBytes(of: &nonceWords) { raw in
                    if let base = raw.baseAddress { _ = memset_s(base, 32, 0, 32) }
                }
            }

            if let providedNonce {
                withUnsafeMutableBytes(of: &nonceWords) { dst in
                    providedNonce.withUnsafeBytes { src in
                        if let dstBase = dst.baseAddress, let srcBase = src.baseAddress {
                            dstBase.copyMemory(from: srcBase, byteCount: 32)
                        }
                    }
                }
            } else {
                let status = withUnsafeMutableBytes(of: &nonceWords) { dst in
                    SecRandomCopyBytes(kSecRandomDefault, 32, dst.baseAddress!)
                }
                guard status == errSecSuccess else {
                    throw Error.randomGenerationFailed
                }
            }

            // Layout: version(1) || nonce(32) || padded(2 + paddedLen) || mac(32)
            let ciphertextOffset = 33
            let ciphertextLen = 2 + paddedLen
            let macOffset = ciphertextOffset + ciphertextLen
            let totalPayloadLen = macOffset + 32

            guard let payloadMem = malloc(totalPayloadLen) else {
                preconditionFailure("Allocation failed")
            }
            var payload = Data(bytesNoCopy: payloadMem, count: totalPayloadLen, deallocator: .free)
            var finishedEncryption = false
            defer {
                if !finishedEncryption {
                    wipe(&payload)
                }
            }

            payload.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                base[0] = version
                withUnsafeBytes(of: &nonceWords) { nonceSrc in
                    if let nonceBase = nonceSrc.baseAddress {
                        UnsafeMutableRawPointer(base.advanced(by: 1)).copyMemory(from: nonceBase, byteCount: 32)
                    }
                }
                base[ciphertextOffset] = UInt8((utf8Len >> 8) & 0xFF)
                base[ciphertextOffset + 1] = UInt8(utf8Len & 0xFF)
                if let utf8Base = utf8Buf.baseAddress, utf8Len > 0 {
                    UnsafeMutableRawPointer(base.advanced(by: ciphertextOffset + 2))
                        .copyMemory(from: utf8Base, byteCount: utf8Len)
                }
                let zeroPadCount = paddedLen - utf8Len
                if zeroPadCount > 0 {
                    memset(base.advanced(by: ciphertextOffset + 2 + utf8Len), 0, zeroPadCount)
                }
            }

            try withUnsafeBytes(of: &nonceWords) { nonceRaw in
                try withExpandedMessageKeys(conversationKey: conversationKey, nonce: nonceRaw) { chachaKey, chachaNonce, hmacKey in
                    payload.withUnsafeMutableBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        let ctPtr = base.advanced(by: ciphertextOffset)
                        // Encrypt padded plaintext in place to eliminate separate ciphertext/padding buffers.
                        chacha20XORBuffers(
                            input: UnsafeRawPointer(ctPtr),
                            output: ctPtr,
                            count: ciphertextLen,
                            key: chachaKey,
                            nonce: chachaNonce,
                            initialCounter: 0
                        )
                        var hmac = HMAC<SHA256>(key: hmacKey)
                        hmac.update(data: UnsafeRawBufferPointer(start: base.advanced(by: 1), count: 32))
                        hmac.update(data: UnsafeRawBufferPointer(start: ctPtr, count: ciphertextLen))
                        let mac = hmac.finalize()
                        mac.withUnsafeBytes { macRaw in
                            if let macBase = macRaw.baseAddress {
                                base.advanced(by: macOffset).copyMemory(from: macBase, byteCount: 32)
                            }
                        }
                    }
                }
            }

            finishedEncryption = true
            return payload.base64EncodedString()
        }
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
        guard let decoded = Data(base64Encoded: payload),
              decoded.count >= minPayloadLength,
              decoded.count <= maxPayloadLength else {
            throw Error.invalidPayload
        }

        let payloadVersion = decoded[decoded.startIndex]
        guard payloadVersion == version else {
            throw Error.unsupportedVersion(payloadVersion)
        }

        let nonce = decoded[(decoded.startIndex + 1)..<(decoded.startIndex + 33)]
        let ciphertext = decoded[(decoded.startIndex + 33)..<(decoded.endIndex - 32)]
        let providedMAC = decoded[(decoded.endIndex - 32)..<decoded.endIndex]

        var padded = Data()
        defer {
            wipe(&padded)
        }

        try withExpandedMessageKeys(conversationKey: conversationKey, nonce: nonce) { chachaKey, chachaNonce, hmacKey in
            var hmac = HMAC<SHA256>(key: hmacKey)
            hmac.update(data: nonce)
            hmac.update(data: ciphertext)
            let expectedMAC = hmac.finalize()
            let macMatches = expectedMAC.withUnsafeBytes { expectedRaw in
                providedMAC.withUnsafeBytes { providedRaw in
                    constantTimeEqual(expectedRaw, providedRaw)
                }
            }
            guard macMatches else {
                throw Error.invalidMAC
            }

            let total = ciphertext.count
            guard let outMem = malloc(total) else {
                preconditionFailure("Allocation failed")
            }
            padded = Data(bytesNoCopy: outMem, count: total, deallocator: .free)
            ciphertext.withUnsafeBytes { inBuf in
                padded.withUnsafeMutableBytes { outBuf in
                    guard let inBase = inBuf.baseAddress, let outBase = outBuf.baseAddress else { return }
                    chacha20XORBuffers(
                        input: inBase,
                        output: outBase,
                        count: total,
                        key: chachaKey,
                        nonce: chachaNonce,
                        initialCounter: 0
                    )
                }
            }
        }

        let range = try unpaddedRange(in: padded)
        guard let text = String(data: padded[range], encoding: .utf8) else {
            throw Error.invalidUTF8
        }
        return text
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

    private static func constantTimeEqual(_ lhs: UnsafeRawBufferPointer, _ rhs: UnsafeRawBufferPointer) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= lhs[i] ^ rhs[i]
        }
        return diff == 0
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

        guard let outMem = malloc(total) else {
            preconditionFailure("Allocation failed")
        }
        var out = Data(bytesNoCopy: outMem, count: total, deallocator: .free)
        data.withUnsafeBytes { inBuf in
            out.withUnsafeMutableBytes { outBuf in
                key.withUnsafeBytes { keyBuf in
                    nonce.withUnsafeBytes { nonceBuf in
                        guard let inBase = inBuf.baseAddress, let outBase = outBuf.baseAddress else { return }
                        chacha20XORBuffers(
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

    private static func chacha20XORBuffers(
        input inBase: UnsafeRawPointer,
        output outBase: UnsafeMutableRawPointer,
        count total: Int,
        key: UnsafeRawBufferPointer,
        nonce: UnsafeRawBufferPointer,
        initialCounter: UInt32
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

    private static func loadLEWord(_ buffer: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }
}
