//
// NostrEventCrypto.swift
// BitNostrCore
//
// Shared streaming NIP-01 canonical JSON hashing, BIP-340 Schnorr
// verification, NIP-17 / legacy v2 layer decryption, hex utilities, and
// secret zeroization that the compiler cannot remove, shared between the
// main app and the Notification Service Extension.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitSecp256k1
import CommonCrypto
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif
import Foundation

public enum NostrEventCrypto {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    // MARK: - Memory Hygiene

    public static func zeroize(_ data: inout Data) {
        let count = data.count
        guard count > 0 else { return }
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = memset_s(base, count, 0, count)
        }
    }

    // MARK: - Hex Encoding & Validation

    /// One ASCII hex digit. `nil` for anything that is not `0-9`, `a-f`, or `A-F`.
    @inline(__always)
    public static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte &- 48
        case 97...102: return byte &- 87
        case 65...70: return byte &- 55
        default: return nil
        }
    }

    public static func hexData(_ hex: String) -> Data? {
        let utf8 = hex.utf8
        guard utf8.count & 1 == 0 else { return nil }
        var out = Data()
        out.reserveCapacity(utf8.count / 2)
        var pending: UInt8?
        for byte in utf8 {
            guard let nibble = hexNibble(byte) else { return nil }
            if let high = pending {
                out.append(high &<< 4 | nibble)
                pending = nil
            } else {
                pending = nibble
            }
        }
        return out
    }

    public static func lowercaseHex(_ bytes: some Sequence<UInt8>) -> String {
        let source = Array(bytes)
        guard !source.isEmpty else { return "" }
        return String(unsafeUninitializedCapacity: source.count * 2) { buffer in
            var idx = 0
            for byte in source {
                buffer[idx] = hexDigits[Int(byte >> 4)]
                buffer[idx + 1] = hexDigits[Int(byte & 0x0F)]
                idx += 2
            }
            return idx
        }
    }

    /// Returns true iff every byte is lowercase ASCII hex (`0-9`, `a-f`).
    /// Enforcing NIP-01 lowercase hex prevents case-variant replay bypasses
    /// against case-sensitive event-ID deduplication caches.
    @inline(__always)
    public static func isLowercaseHex(_ value: String) -> Bool {
        for byte in value.utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isLowerAlpha = byte >= 0x61 && byte <= 0x66
            if !isDigit && !isLowerAlpha {
                return false
            }
        }
        return true
    }

    @inline(__always)
    public static func isLowercaseHex(_ value: String, expectedUTF8Count: Int) -> Bool {
        guard value.utf8.count == expectedUTF8Count else { return false }
        return isLowercaseHex(value)
    }

    // MARK: - Tag Bounds

    public static func isWithinInboundTagLimits(
        _ tags: [[String]],
        maxTags: Int,
        maxTagValues: Int,
        maxTagValueBytes: Int
    ) -> Bool {
        guard tags.count <= maxTags else { return false }
        for tag in tags {
            guard tag.count <= maxTagValues,
                  tag.allSatisfy({ $0.utf8.count <= maxTagValueBytes }) else {
                return false
            }
        }
        return true
    }

    // MARK: - NIP-01 Event ID Hashing & Schnorr Verification

    /// Streams canonical NIP-01 JSON `[0,<pubkey>,<created_at>,<kind>,<tags>,<content>]`
    /// directly into `CC_SHA256_CTX` via one 512-byte buffer (zero ObjC bridging,
    /// zero intermediate `Data` allocation). Matches `JSONSerialization` with
    /// `.withoutEscapingSlashes` byte-for-byte.
    public static func computeEventIDDigest(
        pubkey: String,
        createdAt: Int,
        kind: Int,
        tags: [[String]],
        content: String,
        into digest: inout (UInt64, UInt64, UInt64, UInt64)
    ) {
        var ctx = CC_SHA256_CTX()
        CC_SHA256_Init(&ctx)

        var scratch = [UInt8](repeating: 0, count: 512)
        var scratchCount = 0

        @inline(__always)
        func flush() {
            if scratchCount > 0 {
                scratch.withUnsafeBufferPointer { buf in
                    _ = CC_SHA256_Update(&ctx, buf.baseAddress, CC_LONG(scratchCount))
                }
                scratchCount = 0
            }
        }

        @inline(__always)
        func emitByte(_ byte: UInt8) {
            if scratchCount == 512 { flush() }
            scratch[scratchCount] = byte
            scratchCount &+= 1
        }

        @inline(__always)
        func emitBytes(_ ptr: UnsafePointer<UInt8>, count: Int) {
            guard count > 0 else { return }
            if count >= 256 {
                flush()
                _ = CC_SHA256_Update(&ctx, ptr, CC_LONG(count))
                return
            }
            if scratchCount &+ count > 512 { flush() }
            scratch.withUnsafeMutableBufferPointer { buf in
                buf.baseAddress!.advanced(by: scratchCount).update(from: ptr, count: count)
            }
            scratchCount &+= count
        }

        @inline(__always)
        func emitInt(_ value: Int) {
            let num = value
            if num == 0 {
                emitByte(UInt8(ascii: "0"))
                return
            }
            var negative = false
            var mag: UInt64
            if num < 0 {
                negative = true
                mag = UInt64(bitPattern: Int64(0) &- Int64(num))
            } else {
                mag = UInt64(num)
            }
            var digits = (
                UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
                UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0)
            )
            var len = 0
            withUnsafeMutableBytes(of: &digits) { raw in
                let dst = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                while mag > 0 {
                    dst[len] = UInt8(48 &+ (mag % 10))
                    mag /= 10
                    len &+= 1
                }
                if negative { emitByte(UInt8(ascii: "-")) }
                while len > 0 {
                    len &-= 1
                    emitByte(dst[len])
                }
            }
        }

        @inline(__always)
        func emitJSONString(_ value: String) {
            emitByte(UInt8(ascii: "\""))
            var copy = value
            copy.withUTF8 { utf8 in
                guard let base = utf8.baseAddress else { return }
                let count = utf8.count
                var runStart = 0
                var i = 0
                while i < count {
                    let b = base[i]
                    if b >= 0x20 && b != UInt8(ascii: "\"") && b != UInt8(ascii: "\\") {
                        i &+= 1
                        continue
                    }
                    if i > runStart {
                        emitBytes(base.advanced(by: runStart), count: i &- runStart)
                    }
                    emitByte(UInt8(ascii: "\\"))
                    switch b {
                    case UInt8(ascii: "\""): emitByte(UInt8(ascii: "\""))
                    case UInt8(ascii: "\\"): emitByte(UInt8(ascii: "\\"))
                    case 0x08: emitByte(UInt8(ascii: "b"))
                    case 0x09: emitByte(UInt8(ascii: "t"))
                    case 0x0A: emitByte(UInt8(ascii: "n"))
                    case 0x0C: emitByte(UInt8(ascii: "f"))
                    case 0x0D: emitByte(UInt8(ascii: "r"))
                    default:
                        // \u00XX lowercase hex matching JSONSerialization / NIP-01
                        emitByte(UInt8(ascii: "u"))
                        emitByte(UInt8(ascii: "0"))
                        emitByte(UInt8(ascii: "0"))
                        let hi = b &>> 4
                        let lo = b & 0x0F
                        emitByte(hi < 10 ? hi &+ 48 : hi &+ 87)
                        emitByte(lo < 10 ? lo &+ 48 : lo &+ 87)
                    }
                    i &+= 1
                    runStart = i
                }
                if count > runStart {
                    emitBytes(base.advanced(by: runStart), count: count &- runStart)
                }
            }
            emitByte(UInt8(ascii: "\""))
        }

        // [0,<pubkey>,<created_at>,<kind>,<tags>,<content>]
        emitByte(UInt8(ascii: "["))
        emitByte(UInt8(ascii: "0"))
        emitByte(UInt8(ascii: ","))
        emitJSONString(pubkey)
        emitByte(UInt8(ascii: ","))
        emitInt(createdAt)
        emitByte(UInt8(ascii: ","))
        emitInt(kind)
        emitByte(UInt8(ascii: ","))
        emitByte(UInt8(ascii: "["))
        for (ti, tag) in tags.enumerated() {
            if ti > 0 { emitByte(UInt8(ascii: ",")) }
            emitByte(UInt8(ascii: "["))
            for (ei, elem) in tag.enumerated() {
                if ei > 0 { emitByte(UInt8(ascii: ",")) }
                emitJSONString(elem)
            }
            emitByte(UInt8(ascii: "]"))
        }
        emitByte(UInt8(ascii: "]"))
        emitByte(UInt8(ascii: ","))
        emitJSONString(content)
        emitByte(UInt8(ascii: "]"))
        flush()

        withUnsafeMutableBytes(of: &digest) { raw in
            _ = CC_SHA256_Final(raw.baseAddress?.assumingMemoryBound(to: UInt8.self), &ctx)
        }
    }

    public static func computeEventID(
        pubkey: String,
        createdAt: Int,
        kind: Int,
        tags: [[String]],
        content: String
    ) -> (idHex: String, digest: Data) {
        var digest = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        computeEventIDDigest(
            pubkey: pubkey,
            createdAt: createdAt,
            kind: kind,
            tags: tags,
            content: content,
            into: &digest
        )
        return withUnsafeBytes(of: &digest) { raw in
            let data = Data(raw)
            return (lowercaseHex(data), data)
        }
    }

    public static func verifyEventSignature(
        idHex: String,
        pubkeyHex: String,
        pubkeyData: Data,
        createdAt: Int,
        kind: Int,
        tags: [[String]],
        content: String,
        signatureData: Data
    ) -> Bool {
        guard isLowercaseHex(idHex, expectedUTF8Count: 64),
              isLowercaseHex(pubkeyHex, expectedUTF8Count: 64),
              let claimedIDBytes = hexData(idHex),
              let parsedPubkeyData = hexData(pubkeyHex),
              claimedIDBytes.count == 32,
              pubkeyData.count == 32,
              parsedPubkeyData == pubkeyData,
              signatureData.count == 64 else {
            return false
        }

        var digest = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
        computeEventIDDigest(
            pubkey: pubkeyHex,
            createdAt: createdAt,
            kind: kind,
            tags: tags,
            content: content,
            into: &digest
        )

        let idMatches = withUnsafeBytes(of: &digest) { digestRaw -> Bool in
            claimedIDBytes.withUnsafeBytes { claimedRaw -> Bool in
                guard let a = digestRaw.baseAddress, let b = claimedRaw.baseAddress else { return false }
                return memcmp(a, b, 32) == 0
            }
        }
        guard idMatches else { return false }

        return withUnsafeBytes(of: &digest) { digestRaw in
            BitSecp256k1.verifySchnorr(
                signature: signatureData,
                messageBytes: digestRaw,
                xonlyPublicKey: pubkeyData
            )
        }
    }

    // MARK: - NIP-17 / BitChat Legacy v2 Decryption

    public static func decryptNIP17Layer(
        ciphertext: String,
        recipientPrivateKey: Data,
        senderPubkeyData: Data
    ) -> String? {
        if ciphertext.hasPrefix("v2:") {
            return decryptBitChatLegacyV2(
                ciphertext: ciphertext,
                recipientPrivateKey: recipientPrivateKey,
                senderPubkeyData: senderPubkeyData
            )
        }
        guard var convKey = try? NIP44v2.conversationKey(
            privateKey: recipientPrivateKey,
            peerXOnlyPublicKey: senderPubkeyData
        ) else {
            return nil
        }
        defer { zeroize(&convKey) }
        return try? NIP44v2.decrypt(payload: ciphertext, conversationKey: convKey)
    }

    public static func decryptBitChatLegacyV2(
        ciphertext: String,
        recipientPrivateKey: Data,
        senderPubkeyData: Data
    ) -> String? {
        guard ciphertext.hasPrefix("v2:") else { return nil }
        let encoded = String(ciphertext.dropFirst(3))
        var b64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64), data.count > (24 + 16) else { return nil }

        let nonce24 = Data(data.prefix(24))
        let rest = data.dropFirst(24)
        let tag = Data(rest.suffix(16))
        let ct = Data(rest.dropLast(16))

        func attempt(prefixByte: UInt8) -> Data? {
            let compressed = Data([prefixByte]) + senderPubkeyData
            guard var shared = try? BitSecp256k1.ecdhCompressed(
                privateKey: recipientPrivateKey,
                compressedPublicKey: compressed
            ) else {
                return nil
            }
            defer { zeroize(&shared) }
            let derived = HKDF<CryptoKit.SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: shared),
                salt: Data(),
                info: Data("nip44-v2".utf8),
                outputByteCount: 32
            )
            var keyData = derived.withUnsafeBytes { Data($0) }
            defer { zeroize(&keyData) }
            return try? XChaCha20Poly1305Compat.open(
                ciphertext: ct,
                tag: tag,
                key: keyData,
                nonce24: nonce24
            )
        }

        guard let plaintext = attempt(prefixByte: 0x02) ?? attempt(prefixByte: 0x03) else {
            return nil
        }
        return String(data: plaintext, encoding: .utf8)
    }
}
