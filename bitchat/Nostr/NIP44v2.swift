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
        let sharedX = try BitSecp256k1.ecdhXOnly(
            privateKey: privateKey,
            xonlyPublicKey: peerXOnlyPublicKey
        )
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
        guard nonce.count == 32 else { throw Error.invalidNonceLength }
        return try nonce.withUnsafeBytes { nonceRaw in
            guard let noncePtr = nonceRaw.baseAddress else { throw Error.invalidNonceLength }
            return try withExpandedMessageKeys(conversationKey: conversationKey, noncePtr: noncePtr) { chachaKeyPtr, chachaNoncePtr, hmacKeyPtr in
                (
                    chachaKey: Data(bytes: chachaKeyPtr, count: 32),
                    chachaNonce: Data(bytes: chachaNoncePtr, count: 12),
                    hmacKey: Data(bytes: hmacKeyPtr, count: 32)
                )
            }
        }
    }

    /// Stack-resident HKDF-Expand for NIP-44 `get_message_keys` (76 bytes = 3 HMAC-SHA256 blocks).
    /// Zero heap allocations across all three HMAC rounds and key slices.
    private static func withExpandedMessageKeys<R>(
        conversationKey: Data,
        noncePtr: UnsafeRawPointer,
        body: (_ chachaKey: UnsafePointer<UInt8>, _ chachaNonce: UnsafePointer<UInt8>, _ hmacKey: UnsafePointer<UInt8>) throws -> R
    ) throws -> R {
        guard conversationKey.count == 32 else { throw Error.invalidKeyLength }
        return try conversationKey.withUnsafeBytes { prkRaw in
            guard let prkPtr = prkRaw.baseAddress else { throw Error.invalidKeyLength }
            // 3 HMAC-SHA256 blocks = 96 bytes on stack; first 76 bytes hold
            // chachaKey (0..<32), chachaNonce (32..<44), and hmacKey (44..<76).
            var okm = (
                UInt64(0), UInt64(0), UInt64(0), UInt64(0),
                UInt64(0), UInt64(0), UInt64(0), UInt64(0),
                UInt64(0), UInt64(0), UInt64(0), UInt64(0)
            )
            return try withUnsafeMutableBytes(of: &okm) { okmRaw in
                let base = okmRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                var ctx = CCHmacContext()
                var counter: UInt8 = 1

                // Block 1: HMAC(prk, nonce || 0x01)
                CCHmacInit(&ctx, CCHmacAlgorithm(kCCHmacAlgSHA256), prkPtr, 32)
                CCHmacUpdate(&ctx, noncePtr, 32)
                CCHmacUpdate(&ctx, &counter, 1)
                CCHmacFinal(&ctx, base)

                // Block 2: HMAC(prk, T1 || nonce || 0x02)
                counter = 2
                CCHmacInit(&ctx, CCHmacAlgorithm(kCCHmacAlgSHA256), prkPtr, 32)
                CCHmacUpdate(&ctx, base, 32)
                CCHmacUpdate(&ctx, noncePtr, 32)
                CCHmacUpdate(&ctx, &counter, 1)
                CCHmacFinal(&ctx, base.advanced(by: 32))

                // Block 3: HMAC(prk, T2 || nonce || 0x03)
                counter = 3
                CCHmacInit(&ctx, CCHmacAlgorithm(kCCHmacAlgSHA256), prkPtr, 32)
                CCHmacUpdate(&ctx, base.advanced(by: 32), 32)
                CCHmacUpdate(&ctx, noncePtr, 32)
                CCHmacUpdate(&ctx, &counter, 1)
                CCHmacFinal(&ctx, base.advanced(by: 64))

                return try body(base, base.advanced(by: 32), base.advanced(by: 44))
            }
        }
    }

    /// RFC 5869 HKDF-Expand using HMAC-SHA256.
    static func hkdfExpandSHA256(prk: Data, info: Data, outputByteCount: Int) -> Data {
        guard outputByteCount > 0 else { return Data() }
        let hashLen = 32
        let n = (outputByteCount + hashLen - 1) / hashLen
        precondition(n <= 255)
        var okm = Data(count: n * hashLen)
        prk.withUnsafeBytes { prkRaw in
            info.withUnsafeBytes { infoRaw in
                okm.withUnsafeMutableBytes { okmRaw in
                    guard let prkPtr = prkRaw.baseAddress,
                          let outBase = okmRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return
                    }
                    let infoPtr = infoRaw.baseAddress
                    let infoLen = infoRaw.count
                    var ctx = CCHmacContext()
                    for counter in 1...n {
                        let blockOffset = (counter - 1) * hashLen
                        CCHmacInit(&ctx, CCHmacAlgorithm(kCCHmacAlgSHA256), prkPtr, prkRaw.count)
                        if counter > 1 {
                            CCHmacUpdate(&ctx, outBase.advanced(by: blockOffset - hashLen), hashLen)
                        }
                        if infoLen > 0, let infoPtr {
                            CCHmacUpdate(&ctx, infoPtr, infoLen)
                        }
                        var c = UInt8(counter)
                        CCHmacUpdate(&ctx, &c, 1)
                        CCHmacFinal(&ctx, outBase.advanced(by: blockOffset))
                    }
                }
            }
        }
        if okm.count > outputByteCount {
            okm.count = outputByteCount
        }
        return okm
    }

    // MARK: - Padding (NIP-44 exact formula)

    static func calcPaddedLength(_ unpaddedLength: Int) throws -> Int {
        guard unpaddedLength >= minPlaintextSize, unpaddedLength <= maxPlaintextSize else {
            throw Error.invalidPlaintextLength
        }
        if unpaddedLength <= 32 {
            return 32
        }
        let v = unpaddedLength - 1
        let nextPower = 1 << (Int.bitWidth - v.leadingZeroBitCount)
        let chunk = nextPower <= 256 ? 32 : nextPower / 8
        return chunk * ((v / chunk) + 1)
    }

    static func pad(_ plaintext: Data) throws -> Data {
        let len = plaintext.count
        let paddedLen = try calcPaddedLength(len)
        var out = Data(count: 2 + paddedLen)
        out.withUnsafeMutableBytes { outRaw in
            guard let dst = outRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            dst[0] = UInt8((len >> 8) & 0xFF)
            dst[1] = UInt8(len & 0xFF)
            plaintext.withUnsafeBytes { ptRaw in
                if let src = ptRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    dst.advanced(by: 2).update(from: src, count: len)
                }
            }
        }
        return out
    }

    static func unpad(_ padded: Data) throws -> Data {
        guard padded.count >= 2 + 32 else {
            throw Error.invalidPadding
        }
        return try padded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                throw Error.invalidPadding
            }
            let unpaddedLen = try validatedUnpaddedLength(in: base, totalCount: raw.count)
            return Data(bytes: base.advanced(by: 2), count: unpaddedLen)
        }
    }

    private static func validatedUnpaddedLength(in base: UnsafePointer<UInt8>, totalCount: Int) throws -> Int {
        guard totalCount >= 2 + 32 else {
            throw Error.invalidPadding
        }
        let unpaddedLen = (Int(base[0]) << 8) | Int(base[1])
        guard unpaddedLen >= minPlaintextSize, unpaddedLen <= maxPlaintextSize else {
            throw Error.invalidPadding
        }
        let expectedPaddedLen = try calcPaddedLength(unpaddedLen)
        guard totalCount == 2 + expectedPaddedLen else {
            throw Error.invalidPadding
        }
        // Verify trailing padding bytes are zero.
        for i in (2 + unpaddedLen)..<totalCount where base[i] != 0 {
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
        // Contiguous UTF-8 encrypts in place. `withUTF8` is mutating and
        // copies, so it is only the fallback when storage is not contiguous.
        if let encrypted = try plaintext.utf8.withContiguousStorageIfAvailable({ buffer in
            try encryptBytes(
                baseAddress: buffer.baseAddress,
                count: buffer.count,
                conversationKey: conversationKey,
                nonce: providedNonce
            )
        }) {
            return encrypted
        }
        var copy = plaintext
        return try copy.withUTF8 { utf8 in
            try encryptBytes(
                baseAddress: utf8.baseAddress,
                count: utf8.count,
                conversationKey: conversationKey,
                nonce: providedNonce
            )
        }
    }

    static func encrypt(
        plaintextData: Data,
        conversationKey: Data,
        nonce providedNonce: Data? = nil
    ) throws -> String {
        try plaintextData.withUnsafeBytes { raw in
            try encryptBytes(
                baseAddress: raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                count: raw.count,
                conversationKey: conversationKey,
                nonce: providedNonce
            )
        }
    }

    private static func encryptBytes(
        baseAddress ptBase: UnsafePointer<UInt8>?,
        count len: Int,
        conversationKey: Data,
        nonce providedNonce: Data?
    ) throws -> String {
        guard len >= minPlaintextSize, len <= maxPlaintextSize else {
            throw Error.invalidPlaintextLength
        }
        guard conversationKey.count == 32 else {
            throw Error.invalidKeyLength
        }
        if let providedNonce, providedNonce.count != 32 {
            throw Error.invalidNonceLength
        }

        let paddedLen = try calcPaddedLength(len)
        let ciphertextLen = 2 + paddedLen
        let totalLen = 1 + 32 + ciphertextLen + 32

        guard let rawMem = malloc(totalLen) else {
            throw Error.randomGenerationFailed
        }
        // Transfer ownership to `Data` immediately so any throw releases `rawMem`.
        var payload = Data(bytesNoCopy: rawMem, count: totalLen, deallocator: .free)
        try payload.withUnsafeMutableBytes { outRaw in
            let base = outRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            base[0] = version

            let nonceDst = base.advanced(by: 1)
            if let providedNonce {
                providedNonce.withUnsafeBytes { nonceRaw in
                    nonceDst.update(from: nonceRaw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: 32)
                }
            } else {
                let status = SecRandomCopyBytes(kSecRandomDefault, 32, nonceDst)
                guard status == errSecSuccess else {
                    throw Error.randomGenerationFailed
                }
            }

            let ctBase = base.advanced(by: 33)
            ctBase[0] = UInt8((len >> 8) & 0xFF)
            ctBase[1] = UInt8(len & 0xFF)
            if let ptBase {
                ctBase.advanced(by: 2).update(from: ptBase, count: len)
            }
            if paddedLen > len {
                ctBase.advanced(by: 2 + len).initialize(repeating: 0, count: paddedLen - len)
            }

            try withExpandedMessageKeys(conversationKey: conversationKey, noncePtr: nonceDst) { chachaKey, chachaNonce, hmacKey in
                chacha20XORRaw(
                    input: ctBase,
                    output: ctBase,
                    count: ciphertextLen,
                    key: chachaKey,
                    nonce: chachaNonce,
                    initialCounter: 0
                )
                // `nonce` (32B) and `ciphertext` (`ciphertextLen`) are contiguous starting at `nonceDst`.
                CCHmac(
                    CCHmacAlgorithm(kCCHmacAlgSHA256),
                    hmacKey,
                    32,
                    nonceDst,
                    32 + ciphertextLen,
                    base.advanced(by: 33 + ciphertextLen)
                )
            }
        }
        return payload.base64EncodedString()
    }

    static func decrypt(
        payload: String,
        conversationKey: Data
    ) throws -> String {
        try decryptCore(payload: payload, conversationKey: conversationKey) { bytes in
            guard let text = String(bytes: bytes, encoding: .utf8) else {
                throw Error.invalidUTF8
            }
            return text
        }
    }

    /// Decrypts a NIP-44 v2 payload directly to validated UTF-8 bytes without
    /// allocating an intermediate `String` and copying back to `Data`.
    static func decryptUTF8Data(
        payload: String,
        conversationKey: Data
    ) throws -> Data {
        try decryptCore(payload: payload, conversationKey: conversationKey) { bytes in
            guard isValidUTF8(bytes) else {
                throw Error.invalidUTF8
            }
            return Data(bytes)
        }
    }

    private static func decryptCore<R>(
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

        let payloadVersion = decoded[decoded.startIndex]
        guard payloadVersion == version else {
            throw Error.unsupportedVersion(payloadVersion)
        }

        let totalCount = decoded.count
        let ciphertextLen = totalCount - 1 - 32 - 32

        return try decoded.withUnsafeMutableBytes { raw in
            let base = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let noncePtr = base.advanced(by: 1)
            let ctBase = base.advanced(by: 33)
            let providedMACPtr = base.advanced(by: 33 + ciphertextLen)

            return try withExpandedMessageKeys(conversationKey: conversationKey, noncePtr: noncePtr) { chachaKey, chachaNonce, hmacKey in
                var expectedMAC = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
                let macMatches = withUnsafeMutableBytes(of: &expectedMAC) { macRaw -> Bool in
                    let macPtr = macRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    CCHmac(
                        CCHmacAlgorithm(kCCHmacAlgSHA256),
                        hmacKey,
                        32,
                        noncePtr,
                        32 + ciphertextLen,
                        macPtr
                    )
                    return constantTimeEqual32(providedMACPtr, macPtr)
                }
                guard macMatches else {
                    throw Error.invalidMAC
                }

                chacha20XORRaw(
                    input: ctBase,
                    output: ctBase,
                    count: ciphertextLen,
                    key: chachaKey,
                    nonce: chachaNonce,
                    initialCounter: 0
                )

                let unpaddedLen = try validatedUnpaddedLength(in: ctBase, totalCount: ciphertextLen)
                return try transform(UnsafeBufferPointer(start: ctBase.advanced(by: 2), count: unpaddedLen))
            }
        }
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

    // MARK: - Internals: HMAC-SHA256, UTF-8 Validation & RFC 8439 ChaCha20

    private static func constantTimeEqual32(_ lhs: UnsafePointer<UInt8>, _ rhs: UnsafePointer<UInt8>) -> Bool {
        let lRaw = UnsafeRawPointer(lhs)
        let rRaw = UnsafeRawPointer(rhs)
        var diff: UInt64 = 0
        diff |= lRaw.loadUnaligned(fromByteOffset: 0, as: UInt64.self) ^ rRaw.loadUnaligned(fromByteOffset: 0, as: UInt64.self)
        diff |= lRaw.loadUnaligned(fromByteOffset: 8, as: UInt64.self) ^ rRaw.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
        diff |= lRaw.loadUnaligned(fromByteOffset: 16, as: UInt64.self) ^ rRaw.loadUnaligned(fromByteOffset: 16, as: UInt64.self)
        diff |= lRaw.loadUnaligned(fromByteOffset: 24, as: UInt64.self) ^ rRaw.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
        return diff == 0
    }

    static func isValidUTF8(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return isValidUTF8(bytes)
        }
    }

    static func isValidUTF8(_ buffer: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let base = buffer.baseAddress else { return true }
        let count = buffer.count
        var offset = 0
        let raw = UnsafeRawPointer(base)
        while offset &+ 8 <= count {
            if (raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self) & 0x8080_8080_8080_8080) != 0 {
                break
            }
            offset &+= 8
        }
        while offset < count && base[offset] < 0x80 {
            offset &+= 1
        }
        if offset == count { return true }

        var iterator = UnsafeBufferPointer(start: base.advanced(by: offset), count: count &- offset).makeIterator()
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
                              let outBase = outBuf.baseAddress,
                              let keyPtr = keyBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let noncePtr = nonceBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                            return
                        }
                        chacha20XORRaw(
                            input: inBase,
                            output: outBase,
                            count: total,
                            key: keyPtr,
                            nonce: noncePtr,
                            initialCounter: initialCounter
                        )
                    }
                }
            }
        }
        return out
    }

    /// Pointer-level ChaCha20 XOR; `input` and `output` may alias for in-place encryption/decryption.
    private static func chacha20XORRaw(
        input inBase: UnsafeRawPointer,
        output outBase: UnsafeMutableRawPointer,
        count total: Int,
        key: UnsafePointer<UInt8>,
        nonce: UnsafePointer<UInt8>,
        initialCounter: UInt32
    ) {
        guard total > 0 else { return }

        let keyRaw = UnsafeRawPointer(key)
        let nonceRaw = UnsafeRawPointer(nonce)
        let init0 = SIMD4<UInt32>(0x61707865, 0x3320646e, 0x79622d32, 0x6b206574)
        let init1 = SIMD4<UInt32>(
            UInt32(littleEndian: keyRaw.loadUnaligned(fromByteOffset: 0, as: UInt32.self)),
            UInt32(littleEndian: keyRaw.loadUnaligned(fromByteOffset: 4, as: UInt32.self)),
            UInt32(littleEndian: keyRaw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
            UInt32(littleEndian: keyRaw.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
        )
        let init2 = SIMD4<UInt32>(
            UInt32(littleEndian: keyRaw.loadUnaligned(fromByteOffset: 16, as: UInt32.self)),
            UInt32(littleEndian: keyRaw.loadUnaligned(fromByteOffset: 20, as: UInt32.self)),
            UInt32(littleEndian: keyRaw.loadUnaligned(fromByteOffset: 24, as: UInt32.self)),
            UInt32(littleEndian: keyRaw.loadUnaligned(fromByteOffset: 28, as: UInt32.self))
        )
        let n0 = UInt32(littleEndian: nonceRaw.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
        let n1 = UInt32(littleEndian: nonceRaw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        let n2 = UInt32(littleEndian: nonceRaw.loadUnaligned(fromByteOffset: 8, as: UInt32.self))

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
}
