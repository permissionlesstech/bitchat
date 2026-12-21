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

        var bytes = hkdfExpandSHA256(prk: conversationKey, info: nonce, outputByteCount: 76)
        defer {
            let count = bytes.count
            bytes.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress { _ = memset_s(base, count, 0, count) }
            }
        }
        return (
            chachaKey: Data(bytes[0..<32]),
            chachaNonce: Data(bytes[32..<44]),
            hmacKey: Data(bytes[44..<76])
        )
    }

    /// RFC 5869 HKDF-Expand using HMAC-SHA256.
    static func hkdfExpandSHA256(prk: Data, info: Data, outputByteCount: Int) -> Data {
        let key = SymmetricKey(data: prk)
        let hashLen = 32
        let n = (outputByteCount + hashLen - 1) / hashLen
        precondition(n <= 255)
        var okm = Data(capacity: n * hashLen)
        var previous = Data()
        defer {
            let prevCount = previous.count
            if prevCount > 0 {
                previous.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress { _ = memset_s(base, prevCount, 0, prevCount) }
                }
            }
        }
        for counter in 1...n {
            var hmac = HMAC<SHA256>(key: key)
            if !previous.isEmpty {
                hmac.update(data: previous)
            }
            hmac.update(data: info)
            hmac.update(data: Data([UInt8(counter)]))
            let nextBlock = Data(hmac.finalize())
            if !previous.isEmpty {
                let prevCount = previous.count
                previous.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress { _ = memset_s(base, prevCount, 0, prevCount) }
                }
            }
            previous = nextBlock
            okm.append(previous)
        }
        let result = Data(okm.prefix(outputByteCount))
        let okmCount = okm.count
        okm.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress { _ = memset_s(base, okmCount, 0, okmCount) }
        }
        return result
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
        var out = Data(capacity: 2 + paddedLen)
        out.append(UInt8((len >> 8) & 0xFF))
        out.append(UInt8(len & 0xFF))
        out.append(plaintext)
        if paddedLen > len {
            out.append(Data(count: paddedLen - len))
        }
        return out
    }

    static func unpad(_ padded: Data) throws -> Data {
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
        for i in (2 + unpaddedLen)..<padded.count where padded[i] != 0 {
            throw Error.invalidPadding
        }
        return Data(padded[2..<(2 + unpaddedLen)])
    }

    // MARK: - Encrypt & Decrypt

    static func encrypt(
        plaintext: String,
        conversationKey: Data,
        nonce providedNonce: Data? = nil
    ) throws -> String {
        let plaintextData = Data(plaintext.utf8)
        guard plaintextData.count >= minPlaintextSize,
              plaintextData.count <= maxPlaintextSize else {
            throw Error.invalidPlaintextLength
        }

        let nonce: Data
        if let providedNonce {
            guard providedNonce.count == 32 else { throw Error.invalidNonceLength }
            nonce = providedNonce
        } else {
            var randomNonce = Data(count: 32)
            let status = randomNonce.withUnsafeMutableBytes { ptr in
                SecRandomCopyBytes(kSecRandomDefault, 32, ptr.baseAddress!)
            }
            guard status == errSecSuccess else {
                throw Error.randomGenerationFailed
            }
            nonce = randomNonce
        }

        var keys = try messageKeys(conversationKey: conversationKey, nonce: nonce)
        var padded = try pad(plaintextData)
        defer {
            wipe(&keys.chachaKey)
            wipe(&keys.chachaNonce)
            wipe(&keys.hmacKey)
            wipe(&padded)
        }
        let ciphertext = chacha20XOR(data: padded, key: keys.chachaKey, nonce: keys.chachaNonce, initialCounter: 0)
        let mac = hmacAAD(key: keys.hmacKey, message: ciphertext, aad: nonce)

        var payload = Data(capacity: 1 + 32 + ciphertext.count + 32)
        payload.append(version)
        payload.append(nonce)
        payload.append(ciphertext)
        payload.append(mac)
        return payload.base64EncodedString()
    }

    static func decrypt(
        payload: String,
        conversationKey: Data
    ) throws -> String {
        let data = try decryptData(payload: payload, conversationKey: conversationKey)
        return String(decoding: data, as: UTF8.self)
    }

    /// Decrypts a NIP-44 v2 payload directly to UTF-8-validated `Data` without
    /// allocating an intermediate `String` for callers that decode JSON bytes.
    static func decryptData(
        payload: String,
        conversationKey: Data
    ) throws -> Data {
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

        let nonce = Data(decoded[1..<33])
        let ciphertext = Data(decoded[33..<(decoded.count - 32)])
        let providedMAC = Data(decoded[(decoded.count - 32)...])

        var keys = try messageKeys(conversationKey: conversationKey, nonce: nonce)
        var padded = Data()
        var unpadded = Data()
        defer {
            wipe(&keys.chachaKey)
            wipe(&keys.chachaNonce)
            wipe(&keys.hmacKey)
            wipe(&padded)
            wipe(&unpadded)
        }
        let expectedMAC = hmacAAD(key: keys.hmacKey, message: ciphertext, aad: nonce)
        guard constantTimeEqual(providedMAC, expectedMAC) else {
            throw Error.invalidMAC
        }

        padded = chacha20XOR(data: ciphertext, key: keys.chachaKey, nonce: keys.chachaNonce, initialCounter: 0)
        unpadded = try unpad(padded)
        guard isValidUTF8(unpadded) else {
            throw Error.invalidUTF8
        }
        return Data(unpadded)
    }

    /// Validates UTF-8 without allocating a `String` or bridging through `NSString`.
    static func isValidUTF8(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return true
            }
            let count = raw.count
            var i = 0
            while i < count && base[i] < 0x80 {
                i &+= 1
            }
            if i == count {
                return true
            }
            var iter = UnsafeBufferPointer(start: base.advanced(by: i), count: count &- i).makeIterator()
            var parser = Unicode.UTF8.ForwardParser()
            while true {
                switch parser.parseScalar(from: &iter) {
                case .valid:
                    continue
                case .emptyInput:
                    return true
                case .error:
                    return false
                }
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

    private static func hmacAAD(key: Data, message: Data, aad: Data) -> Data {
        var hmac = HMAC<SHA256>(key: SymmetricKey(data: key))
        hmac.update(data: aad)
        hmac.update(data: message)
        return Data(hmac.finalize())
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= a ^ b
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

        var out = Data(count: total)
        var counter = initialCounter

        data.withUnsafeBytes { inBuf in
            out.withUnsafeMutableBytes { outBuf in
                guard let inBase = inBuf.baseAddress, let outBase = outBuf.baseAddress else { return }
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
        return out
    }

    private static func loadLEWord(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { raw in
            UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
    }
}
