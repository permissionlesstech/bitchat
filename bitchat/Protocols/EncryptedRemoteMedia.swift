//
// EncryptedRemoteMedia.swift
// bitchat
//
// Client-side AES-256-GCM encryption and compact wire marker for private
// remote media (photos and voice notes) delivered over Nostr 1:1 DMs and
// hybrid encrypted groups via Blossom storage.
//
// Blossom servers only ever see opaque ciphertext (`application/octet-stream`)
// and its SHA-256 digest. The symmetric key, plaintext digest, MIME type, and
// filename travel strictly inside the end-to-end encrypted NIP-17 / GroupCrypto
// message envelope.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation

enum EncryptedRemoteMediaError: Error, LocalizedError, Equatable {
    case emptyPayload
    case payloadTooLarge
    case invalidKey
    case invalidCiphertext
    case cipherHashMismatch
    case sizeMismatch
    case plainHashMismatch

    var errorDescription: String? {
        switch self {
        case .emptyPayload:
            return "Media payload is empty."
        case .payloadTooLarge:
            return "Media payload exceeds the maximum allowed size."
        case .invalidKey:
            return "Invalid media decryption key."
        case .invalidCiphertext:
            return "Encrypted media could not be decrypted."
        case .cipherHashMismatch:
            return "Encrypted media failed integrity check."
        case .sizeMismatch:
            return "Decrypted media failed size check."
        case .plainHashMismatch:
            return "Decrypted media failed integrity check."
        }
    }
}

struct EncryptedRemoteMediaDescriptor: Codable, Equatable, Sendable {
    static let currentVersion = 1
    private static let allowedFileExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "m4a", "aac", "mp3", "ogg"
    ]

    /// Schema version.
    let v: Int
    /// Remote Blossom HTTPS URL hosting the opaque AES-256-GCM ciphertext.
    let u: String
    /// Base64URL-encoded 32-byte AES-256-GCM key.
    let k: String
    /// Lowercase hex SHA-256 digest of the uploaded ciphertext blob.
    let h: String
    /// Lowercase hex SHA-256 digest of the plaintext bytes.
    let p: String
    /// MIME type of the decrypted media (e.g. `image/jpeg`, `audio/mp4`).
    let m: String
    /// Sanitized basename for local caching (e.g. `photo.jpg`, `voice.m4a`).
    let n: String
    /// Plaintext byte length.
    let s: Int

    var isImage: Bool {
        m.lowercased().hasPrefix("image/")
    }

    var isAudio: Bool {
        m.lowercased().hasPrefix("audio/")
    }

    var safeFileExtension: String {
        let ext = URL(fileURLWithPath: n).pathExtension.lowercased()
        if Self.allowedFileExtensions.contains(ext) {
            return ext == "jpeg" ? "jpg" : ext
        }
        if isImage { return "jpg" }
        if isAudio { return "m4a" }
        return "bin"
    }
}

enum EncryptedRemoteMedia {
    static let markerPrefix = "[bitchat-media:v1:"
    static let markerSuffix = "]"
    static let maxPlaintextBytes = 2 * 1024 * 1024

    struct SealedBlob: Equatable, Sendable {
        let ciphertext: Data
        let keyData: Data
        let cipherSha256Hex: String
        let plainSha256Hex: String
    }

    /// Encrypts `plaintext` with a fresh cryptographically random 256-bit
    /// AES-GCM key and returns the combined `nonce || ciphertext || tag` blob
    /// alongside both ciphertext and plaintext SHA-256 digests.
    static func seal(plaintext: Data) throws -> SealedBlob {
        guard !plaintext.isEmpty else {
            throw EncryptedRemoteMediaError.emptyPayload
        }
        guard plaintext.count <= maxPlaintextBytes else {
            throw EncryptedRemoteMediaError.payloadTooLarge
        }
        let symmetricKey = SymmetricKey(size: .bits256)
        let keyData = symmetricKey.withUnsafeBytes { Data($0) }
        let sealedBox = try AES.GCM.seal(plaintext, using: symmetricKey)
        guard let combined = sealedBox.combined else {
            throw EncryptedRemoteMediaError.invalidCiphertext
        }
        return SealedBlob(
            ciphertext: combined,
            keyData: keyData,
            cipherSha256Hex: combined.sha256Fingerprint(),
            plainSha256Hex: plaintext.sha256Fingerprint()
        )
    }

    /// Verifies ciphertext SHA-256, decrypts with AES-256-GCM, and verifies
    /// plaintext byte count and SHA-256 before returning the decrypted bytes.
    static func open(
        ciphertext: Data,
        descriptor: EncryptedRemoteMediaDescriptor
    ) throws -> Data {
        guard !ciphertext.isEmpty else {
            throw EncryptedRemoteMediaError.invalidCiphertext
        }
        guard descriptor.s > 0 else {
            throw EncryptedRemoteMediaError.sizeMismatch
        }
        guard descriptor.s <= maxPlaintextBytes else {
            throw EncryptedRemoteMediaError.payloadTooLarge
        }
        guard ciphertext.sha256Fingerprint() == descriptor.h.lowercased() else {
            throw EncryptedRemoteMediaError.cipherHashMismatch
        }
        guard var keyData = Base64URLCoding.decode(descriptor.k), keyData.count == 32 else {
            throw EncryptedRemoteMediaError.invalidKey
        }
        defer {
            keyData.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
            }
        }
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: ciphertext)
            plaintext = try AES.GCM.open(box, using: SymmetricKey(data: keyData))
        } catch {
            throw EncryptedRemoteMediaError.invalidCiphertext
        }
        guard plaintext.count == descriptor.s else {
            throw EncryptedRemoteMediaError.sizeMismatch
        }
        guard plaintext.sha256Fingerprint() == descriptor.p.lowercased() else {
            throw EncryptedRemoteMediaError.plainHashMismatch
        }
        return plaintext
    }

    /// Encodes a descriptor into the compact wire marker carried inside
    /// encrypted 1:1 DM or group messages.
    static func encodeMarker(_ descriptor: EncryptedRemoteMediaDescriptor) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = try encoder.encode(descriptor)
        return "\(markerPrefix)\(Base64URLCoding.encode(json))\(markerSuffix)"
    }

    private static let markerPrefixUTF8 = Array(markerPrefix.utf8)

    /// Parses a standalone `[bitchat-media:v1:<base64url-json>]` marker.
    static func parseMarker(from content: String) -> EncryptedRemoteMediaDescriptor? {
        // Fast zero-allocation UTF-8 precheck: rejects 99.9%+ of plain chat
        // messages before bridging to Foundation `trimmingCharacters(in:)`.
        let utf8 = content.utf8
        let minByteCount = markerPrefixUTF8.count + 2 // prefix + >=1 payload byte + ']'
        guard utf8.count >= minByteCount else { return nil }

        var start = utf8.startIndex
        let end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                utf8.formIndex(after: &start)
            } else {
                break
            }
        }
        guard start < end else { return nil }
        let firstByte = utf8[start]

        let trimmed: String
        if firstByte == 0x5B { // '['
            // Verify prefix bytes directly before scanning tail.
            var cursor = start
            for expected in markerPrefixUTF8 {
                guard cursor < end, utf8[cursor] == expected else { return nil }
                utf8.formIndex(after: &cursor)
            }
            var tail = end
            while tail > cursor {
                let prev = utf8.index(before: tail)
                let b = utf8[prev]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    tail = prev
                } else {
                    break
                }
            }
            guard tail > cursor else { return nil }
            let lastByte = utf8[utf8.index(before: tail)]
            if lastByte == 0x5D { // ']'
                let payloadEnd = utf8.index(before: tail)
                guard payloadEnd > cursor,
                      let payload = String(bytes: utf8[cursor..<payloadEnd], encoding: .utf8) else {
                    return nil
                }
                return decodeValidatedDescriptor(fromPayload: payload)
            }
            // Rare non-ASCII trailing whitespace fallback.
            guard lastByte == 0x85 || lastByte == 0xA0 || lastByte >= 0x80 else { return nil }
            trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if firstByte == 0xC2 || firstByte == 0xE1 || firstByte == 0xE2 || firstByte == 0xE3 {
            // Rare leading Unicode whitespace fallback.
            trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            return nil
        }

        guard trimmed.hasPrefix(markerPrefix), trimmed.hasSuffix(markerSuffix) else {
            return nil
        }
        let payload = String(trimmed.dropFirst(markerPrefix.count).dropLast(markerSuffix.count))
        return decodeValidatedDescriptor(fromPayload: payload)
    }

    private static func decodeValidatedDescriptor(fromPayload payload: String) -> EncryptedRemoteMediaDescriptor? {
        guard !payload.isEmpty,
              let data = Base64URLCoding.decode(payload),
              let descriptor = try? JSONDecoder().decode(EncryptedRemoteMediaDescriptor.self, from: data),
              descriptor.v == EncryptedRemoteMediaDescriptor.currentVersion,
              NostrProtocol.validatedRemoteHTTPSURL(descriptor.u) != nil,
              var keyData = Base64URLCoding.decode(descriptor.k) else {
            return nil
        }
        defer {
            keyData.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
            }
        }
        guard keyData.count == 32,
              isValidSHA256Hex(descriptor.h),
              isValidSHA256Hex(descriptor.p),
              descriptor.s > 0,
              descriptor.s <= maxPlaintextBytes else {
            return nil
        }
        return descriptor
    }

    private static func isValidSHA256Hex(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// Remote encrypted media markers may only render inside private 1:1 DMs
    /// and encrypted groups — never in public BLE mesh or public Places
    /// timelines (`isGeoChat`).
    static func allowsRendering(message: BitchatMessage, privatePeer: PeerID?) -> Bool {
        guard message.isPrivate, let peer = privatePeer, !peer.isGeoChat else {
            return false
        }
        return true
    }

    /// Automatic network fetch without an explicit tap is restricted to
    /// Everyday Mode messages sent by the current user or arriving from a
    /// trusted contact / authorized group (`isTrustedPeer == true`).
    /// Unsolicited stranger DMs (`isGeoDM`, unverified BLE/Nostr strangers,
    /// and unsolicited group invites) as well as Stealth Mode always require
    /// an explicit tap to load (`PRIVACY_POLICY.md`).
    static func allowsAutomaticFetch(
        message: BitchatMessage,
        privatePeer: PeerID?,
        isSentByCurrentUser: Bool = false,
        isTrustedPeer: Bool = false,
        isStealthMode: Bool = PrivacyModeSettings.mode == .stealth
    ) -> Bool {
        guard allowsRendering(message: message, privatePeer: privatePeer),
              let peer = privatePeer else {
            return false
        }
        if isStealthMode {
            return false
        }
        if peer.isGeoDM {
            return isSentByCurrentUser
        }
        return isSentByCurrentUser || isTrustedPeer
    }
}
