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
import CommonCrypto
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

    /// Expands `(conversationKey, nonce)` directly into a stack-resident 96-byte
    /// buffer (3 x 32-byte HMAC-SHA256 blocks) without heap allocations, passes
    /// zero-copy slices to `body`, and scrubs both key material and HMAC state.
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

        var okm = (
            UInt64(0), UInt64(0), UInt64(0), UInt64(0),
            UInt64(0), UInt64(0), UInt64(0), UInt64(0),
            UInt64(0), UInt64(0), UInt64(0), UInt64(0)
        )
        defer {
            withUnsafeMutableBytes(of: &okm) { raw in
                if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
            }
        }

        return try conversationKey.withUnsafeBytes { prkRaw in
            return try withUnsafeMutableBytes(of: &okm) { okmRaw in
                guard let outBase = okmRaw.baseAddress else { throw Error.invalidKeyLength }
                hkdfExpand(prk: prkRaw, info: nonce, output: okmRaw)
                let chachaKey = UnsafeRawBufferPointer(start: outBase, count: 32)
                let chachaNonce = UnsafeRawBufferPointer(start: outBase.advanced(by: 32), count: 12)
                let hmacKey = UnsafeRawBufferPointer(start: outBase.advanced(by: 44), count: 32)
                return try body(chachaKey, chachaNonce, hmacKey)
            }
        }
    }

    /// RFC 5869 HKDF-Expand using HMAC-SHA256.
    static func hkdfExpandSHA256(prk: Data, info: Data, outputByteCount: Int) -> Data {
        guard outputByteCount > 0 else { return Data() }
        var okm = Data(count: outputByteCount)
        prk.withUnsafeBytes { prkRaw in
            info.withUnsafeBytes { infoRaw in
                okm.withUnsafeMutableBytes { okmRaw in
                    hkdfExpand(prk: prkRaw, info: infoRaw, output: okmRaw)
                }
            }
        }
        return okm
    }

    private static func hkdfExpand(
        prk: UnsafeRawBufferPointer,
        info: UnsafeRawBufferPointer,
        output: UnsafeMutableRawBufferPointer
    ) {
        let outputByteCount = output.count
        guard outputByteCount > 0,
              let prkBase = prk.baseAddress,
              let outBase = output.baseAddress else { return }

        let hashLen = 32
        let n = (outputByteCount + hashLen - 1) / hashLen
        precondition(n <= 255)

        var previous = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        var ctx = CCHmacContext()
        defer {
            withUnsafeMutableBytes(of: &previous) { raw in
                if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
            }
            withUnsafeMutableBytes(of: &ctx) { raw in
                if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
            }
        }

        withUnsafeMutableBytes(of: &previous) { prevRaw in
            guard let prevBase = prevRaw.baseAddress else { return }
            let alg = CCHmacAlgorithm(kCCHmacAlgSHA256)
            let infoLen = info.count
            let infoBase = info.baseAddress

            for counter in 1...n {
                CCHmacInit(&ctx, alg, prkBase, prk.count)
                if counter > 1 {
                    CCHmacUpdate(&ctx, prevBase, hashLen)
                }
                if infoLen > 0, let infoBase {
                    CCHmacUpdate(&ctx, infoBase, infoLen)
                }
                var counterByte = UInt8(counter)
                CCHmacUpdate(&ctx, &counterByte, 1)
                CCHmacFinal(&ctx, prevBase)

                let offset = (counter - 1) * hashLen
                let copyCount = min(hashLen, outputByteCount - offset)
                outBase.advanced(by: offset).copyMemory(from: prevBase, byteCount: copyCount)
            }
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
        out[0] = UInt8((len >> 8) & 0xFF)
        out[1] = UInt8(len & 0xFF)
        plaintext.withUnsafeBytes { src in
            guard let srcBase = src.baseAddress, len > 0 else { return }
            out.withUnsafeMutableBytes { dst in
                dst.baseAddress?.advanced(by: 2).copyMemory(from: srcBase, byteCount: len)
            }
        }
        return out
    }

    static func unpad(_ padded: Data) throws -> Data {
        let unpaddedLen = try unpaddedLength(in: padded)
        return Data(padded[2..<(2 + unpaddedLen)])
    }

    private static func unpaddedLength(in padded: Data) throws -> Int {
        try padded.withUnsafeBytes { raw in
            try unpaddedLength(in: raw)
        }
    }

    private static func unpaddedLength(in raw: UnsafeRawBufferPointer) throws -> Int {
        guard raw.count >= 2 + 32, let base = raw.baseAddress else {
            throw Error.invalidPadding
        }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let unpaddedLen = (Int(bytes[0]) << 8) | Int(bytes[1])
        guard unpaddedLen >= minPlaintextSize, unpaddedLen <= maxPlaintextSize else {
            throw Error.invalidPadding
        }
        let expectedPaddedLen = try calcPaddedLength(unpaddedLen)
        guard raw.count == 2 + expectedPaddedLen else {
            throw Error.invalidPadding
        }
        for i in (2 + unpaddedLen)..<raw.count where bytes[i] != 0 {
            throw Error.invalidPadding
        }
        return unpaddedLen
    }

    // MARK: - Encrypt & Decrypt

    static func encrypt(
        plaintext: String,
        conversationKey: Data,
        nonce providedNonce: Data? = nil
    ) throws -> String {
        guard conversationKey.count == 32 else { throw Error.invalidKeyLength }
        if let providedNonce, providedNonce.count != 32 {
            throw Error.invalidNonceLength
        }

        var plaintextCopy = plaintext
        return try plaintextCopy.withUTF8 { utf8 -> String in
            let len = utf8.count
            guard len >= minPlaintextSize, len <= maxPlaintextSize else {
                throw Error.invalidPlaintextLength
            }
            let paddedLen = try calcPaddedLength(len)
            let ciphertextLen = 2 + paddedLen
            let totalLen = 1 + 32 + ciphertextLen + 32

            var padded = Data(count: ciphertextLen)
            defer { wipe(&padded) }
            padded.withUnsafeMutableBytes { dst in
                guard let dstBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                dstBase[0] = UInt8((len >> 8) & 0xFF)
                dstBase[1] = UInt8(len & 0xFF)
                if let srcBase = utf8.baseAddress {
                    UnsafeMutableRawPointer(dstBase.advanced(by: 2)).copyMemory(from: srcBase, byteCount: len)
                }
            }

            var payload = Data(count: totalLen)
            try payload.withUnsafeMutableBytes { outRaw in
                guard let outBase = outRaw.baseAddress else { throw Error.randomGenerationFailed }
                outBase.storeBytes(of: version, as: UInt8.self)

                let nonceMutable = outBase.advanced(by: 1)
                if let providedNonce {
                    providedNonce.withUnsafeBytes { src in
                        if let srcBase = src.baseAddress {
                            nonceMutable.copyMemory(from: srcBase, byteCount: 32)
                        }
                    }
                } else {
                    let status = SecRandomCopyBytes(kSecRandomDefault, 32, nonceMutable)
                    guard status == errSecSuccess else {
                        throw Error.randomGenerationFailed
                    }
                }

                let noncePtr = UnsafeRawBufferPointer(start: nonceMutable, count: 32)
                let ciphertextPtr = outBase.advanced(by: 33)
                let macPtr = outBase.advanced(by: 33 + ciphertextLen)

                try withMessageKeys(conversationKey: conversationKey, nonce: noncePtr) { chachaKey, chachaNonce, hmacKey in
                    padded.withUnsafeBytes { paddedRaw in
                        chacha20XOR(
                            input: paddedRaw,
                            output: ciphertextPtr,
                            key: chachaKey,
                            nonce: chachaNonce,
                            initialCounter: 0
                        )
                    }
                    hmacAAD(
                        key: hmacKey,
                        aad: noncePtr,
                        message: UnsafeRawBufferPointer(start: ciphertextPtr, count: ciphertextLen),
                        output: macPtr
                    )
                }
            }
            return payload.base64EncodedString()
        }
    }

    static func decrypt(
        payload: String,
        conversationKey: Data
    ) throws -> String {
        try decryptUnpaddedBytes(payload: payload, conversationKey: conversationKey) { unpadded in
            guard let text = String(bytes: unpadded, encoding: .utf8) else {
                throw Error.invalidUTF8
            }
            return text
        }
    }

    /// Decrypts a NIP-44 v2 payload directly into UTF-8-validated `Data`,
    /// avoiding an intermediate `String` round-trip when callers pass the
    /// plaintext bytes straight into `JSONDecoder`.
    static func decryptUTF8Data(
        payload: String,
        conversationKey: Data
    ) throws -> Data {
        try decryptUnpaddedBytes(payload: payload, conversationKey: conversationKey) { unpadded in
            guard isValidUTF8(unpadded), let base = unpadded.baseAddress else {
                throw Error.invalidUTF8
            }
            return Data(bytes: base, count: unpadded.count)
        }
    }

    private static func decryptUnpaddedBytes<T>(
        payload: String,
        conversationKey: Data,
        _ body: (UnsafeBufferPointer<UInt8>) throws -> T
    ) throws -> T {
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

        return try decoded.withUnsafeBytes { raw -> T in
            guard let base = raw.baseAddress else { throw Error.invalidPayload }
            let total = raw.count
            let ciphertextLen = total - 1 - 32 - 32
            let noncePtr = UnsafeRawBufferPointer(start: base.advanced(by: 1), count: 32)
            let ciphertextPtr = UnsafeRawBufferPointer(start: base.advanced(by: 33), count: ciphertextLen)
            let providedMACPtr = UnsafeRawBufferPointer(start: base.advanced(by: total - 32), count: 32)

            return try withMessageKeys(conversationKey: conversationKey, nonce: noncePtr) { chachaKey, chachaNonce, hmacKey in
                var expectedMAC = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
                defer {
                    withUnsafeMutableBytes(of: &expectedMAC) { macRaw in
                        if let macBase = macRaw.baseAddress { _ = memset_s(macBase, macRaw.count, 0, macRaw.count) }
                    }
                }
                let macMatches = withUnsafeMutableBytes(of: &expectedMAC) { macRaw -> Bool in
                    guard let macBase = macRaw.baseAddress else { return false }
                    hmacAAD(key: hmacKey, aad: noncePtr, message: ciphertextPtr, output: macBase)
                    return constantTimeEqual32(
                        UnsafeRawBufferPointer(start: macBase, count: 32),
                        providedMACPtr
                    )
                }
                guard macMatches else {
                    throw Error.invalidMAC
                }

                var padded = Data(count: ciphertextLen)
                defer { wipe(&padded) }
                padded.withUnsafeMutableBytes { paddedRaw in
                    guard let paddedBase = paddedRaw.baseAddress else { return }
                    chacha20XOR(
                        input: ciphertextPtr,
                        output: paddedBase,
                        key: chachaKey,
                        nonce: chachaNonce,
                        initialCounter: 0
                    )
                }

                return try padded.withUnsafeBytes { paddedRaw -> T in
                    let unpaddedLen = try unpaddedLength(in: paddedRaw)
                    guard let paddedBase = paddedRaw.baseAddress else { throw Error.invalidPadding }
                    let slice = UnsafeBufferPointer(
                        start: paddedBase.advanced(by: 2).assumingMemoryBound(to: UInt8.self),
                        count: unpaddedLen
                    )
                    return try body(slice)
                }
            }
        }
    }

    private static func isValidUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var iterator = bytes.makeIterator()
        var parser = UTF8.ForwardParser()
        while true {
            switch parser.parseScalar(from: &iterator) {
            case .valid:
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

    // MARK: - Internals: HMAC-SHA256 & RFC 8439 ChaCha20

    private static func hmacAAD(
        key: UnsafeRawBufferPointer,
        aad: UnsafeRawBufferPointer,
        message: UnsafeRawBufferPointer,
        output: UnsafeMutableRawPointer
    ) {
        var ctx = CCHmacContext()
        defer {
            withUnsafeMutableBytes(of: &ctx) { raw in
                if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
            }
        }
        CCHmacInit(&ctx, CCHmacAlgorithm(kCCHmacAlgSHA256), key.baseAddress, key.count)
        if aad.count > 0, let aadBase = aad.baseAddress {
            CCHmacUpdate(&ctx, aadBase, aad.count)
        }
        if message.count > 0, let msgBase = message.baseAddress {
            CCHmacUpdate(&ctx, msgBase, message.count)
        }
        CCHmacFinal(&ctx, output)
    }

    @inline(__always)
    private static func constantTimeEqual32(
        _ lhs: UnsafeRawBufferPointer,
        _ rhs: UnsafeRawBufferPointer
    ) -> Bool {
        guard lhs.count == 32, rhs.count == 32,
              let lBase = lhs.baseAddress?.assumingMemoryBound(to: UInt8.self),
              let rBase = rhs.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            return false
        }
        var diff: UInt8 = 0
        for i in 0..<32 {
            diff |= lBase[i] ^ rBase[i]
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

        var out = Data(count: total)
        data.withUnsafeBytes { inRaw in
            key.withUnsafeBytes { keyRaw in
                nonce.withUnsafeBytes { nonceRaw in
                    out.withUnsafeMutableBytes { outRaw in
                        guard let outBase = outRaw.baseAddress else { return }
                        chacha20XOR(
                            input: inRaw,
                            output: outBase,
                            key: keyRaw,
                            nonce: nonceRaw,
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
        output: UnsafeMutableRawPointer,
        key: UnsafeRawBufferPointer,
        nonce: UnsafeRawBufferPointer,
        initialCounter: UInt32
    ) {
        let total = input.count
        guard total > 0, let inBase = input.baseAddress else { return }
        precondition(key.count == 32 && nonce.count == 12)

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
                    output.storeBytes(of: v, toByteOffset: offset + i, as: UInt64.self)
                    i += 8
                }
                while i < blockLen {
                    let b = inBase.load(fromByteOffset: offset + i, as: UInt8.self)
                        ^ ksBase.load(fromByteOffset: i, as: UInt8.self)
                    output.storeBytes(of: b, toByteOffset: offset + i, as: UInt8.self)
                    i += 1
                }
            }

            offset += blockLen
            counter &+= 1
        }
    }

    @inline(__always)
    private static func loadLEWord(_ buf: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        UInt32(littleEndian: buf.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }
}
