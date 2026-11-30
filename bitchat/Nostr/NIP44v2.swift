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
        guard conversationKey.count == 32 else { throw Error.invalidKeyLength }
        guard nonce.count == 32 else { throw Error.invalidNonceLength }

        let bytes = hkdfExpandSHA256(prk: conversationKey, info: nonce, outputByteCount: 76)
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
        for counter in 1...n {
            var hmac = HMAC<SHA256>(key: key)
            if !previous.isEmpty {
                hmac.update(data: previous)
            }
            hmac.update(data: info)
            hmac.update(data: Data([UInt8(counter)]))
            previous = Data(hmac.finalize())
            okm.append(previous)
        }
        return Data(okm.prefix(outputByteCount))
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

        let keys = try messageKeys(conversationKey: conversationKey, nonce: nonce)
        let padded = try pad(plaintextData)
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

        let keys = try messageKeys(conversationKey: conversationKey, nonce: nonce)
        let expectedMAC = hmacAAD(key: keys.hmacKey, message: ciphertext, aad: nonce)
        guard constantTimeEqual(providedMAC, expectedMAC) else {
            throw Error.invalidMAC
        }

        let padded = chacha20XOR(data: ciphertext, key: keys.chachaKey, nonce: keys.chachaNonce, initialCounter: 0)
        let unpadded = try unpad(padded)
        guard let text = String(data: unpadded, encoding: .utf8) else {
            throw Error.invalidUTF8
        }
        return text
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
    static func chacha20XOR(
        data: Data,
        key: Data,
        nonce: Data,
        initialCounter: UInt32 = 0
    ) -> Data {
        precondition(key.count == 32 && nonce.count == 12)
        var out = Data(count: data.count)
        let k0 = loadLEWord(key, at: 0)
        let k1 = loadLEWord(key, at: 4)
        let k2 = loadLEWord(key, at: 8)
        let k3 = loadLEWord(key, at: 12)
        let k4 = loadLEWord(key, at: 16)
        let k5 = loadLEWord(key, at: 20)
        let k6 = loadLEWord(key, at: 24)
        let k7 = loadLEWord(key, at: 28)
        let n0 = loadLEWord(nonce, at: 0)
        let n1 = loadLEWord(nonce, at: 4)
        let n2 = loadLEWord(nonce, at: 8)

        var counter = initialCounter
        var keystream = [UInt8](repeating: 0, count: 64)

        data.withUnsafeBytes { inBuf in
            out.withUnsafeMutableBytes { outBuf in
                let inBytes = inBuf.bindMemory(to: UInt8.self)
                let outBytes = outBuf.bindMemory(to: UInt8.self)
                var offset = 0
                let total = data.count

                while offset < total {
                    let initial: [UInt32] = [
                        0x61707865, 0x3320646e, 0x79622d32, 0x6b206574,
                        k0, k1, k2, k3, k4, k5, k6, k7,
                        counter, n0, n1, n2
                    ]
                    var state = initial
                    for _ in 0..<10 {
                        quarterRound(&state, 0, 4, 8, 12)
                        quarterRound(&state, 1, 5, 9, 13)
                        quarterRound(&state, 2, 6, 10, 14)
                        quarterRound(&state, 3, 7, 11, 15)
                        quarterRound(&state, 0, 5, 10, 15)
                        quarterRound(&state, 1, 6, 11, 12)
                        quarterRound(&state, 2, 7, 8, 13)
                        quarterRound(&state, 3, 4, 9, 14)
                    }
                    for i in 0..<16 {
                        let word = state[i] &+ initial[i]
                        let base = i * 4
                        keystream[base] = UInt8(word & 0xFF)
                        keystream[base + 1] = UInt8((word >> 8) & 0xFF)
                        keystream[base + 2] = UInt8((word >> 16) & 0xFF)
                        keystream[base + 3] = UInt8((word >> 24) & 0xFF)
                    }

                    let blockLen = min(64, total - offset)
                    for i in 0..<blockLen {
                        outBytes[offset + i] = inBytes[offset + i] ^ keystream[i]
                    }
                    offset += blockLen
                    counter &+= 1
                }
            }
        }
        return out
    }

    private static func quarterRound(_ s: inout [UInt32], _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
        s[a] = s[a] &+ s[b]; s[d] ^= s[a]; s[d] = (s[d] << 16) | (s[d] >> 16)
        s[c] = s[c] &+ s[d]; s[b] ^= s[c]; s[b] = (s[b] << 12) | (s[b] >> 20)
        s[a] = s[a] &+ s[b]; s[d] ^= s[a]; s[d] = (s[d] << 8)  | (s[d] >> 24)
        s[c] = s[c] &+ s[d]; s[b] ^= s[c]; s[b] = (s[b] << 7)  | (s[b] >> 25)
    }

    private static func loadLEWord(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
