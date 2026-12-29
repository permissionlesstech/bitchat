//
// SealedEnvelopeCodec.swift
// BitNostrCore
//
// Shared ChaCha20-Poly1305 envelope sealing/opening helpers supporting raw
// combined envelopes, optional magic headers, optional AAD authentication,
// legacy empty-AAD read fallback, and plaintext zeroization.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CryptoKit
import Foundation

public enum SealedEnvelopeCodec {
    /// Seals raw plaintext bytes with ChaCha20-Poly1305, optionally prepending
    /// `magic` and binding `aad`.
    public static func seal(
        _ plaintext: Data,
        using key: SymmetricKey,
        magic: Data? = nil,
        aad: Data? = nil
    ) throws -> Data {
        let sealed: ChaChaPoly.SealedBox
        if let aad {
            sealed = try ChaChaPoly.seal(plaintext, using: key, authenticating: aad)
        } else {
            sealed = try ChaChaPoly.seal(plaintext, using: key)
        }
        let combined = sealed.combined
        guard let magic, !magic.isEmpty else {
            return combined
        }
        var out = Data(capacity: magic.count + combined.count)
        out.append(magic)
        out.append(combined)
        return out
    }

    /// Encodes `value` as JSON, seals it with ChaCha20-Poly1305, and wipes the
    /// intermediate plaintext JSON buffer before returning.
    public static func sealJSON<T: Encodable>(
        _ value: T,
        using key: SymmetricKey,
        magic: Data? = nil,
        aad: Data? = nil,
        encoder: JSONEncoder = JSONEncoder()
    ) throws -> Data {
        var plaintext = try encoder.encode(value)
        defer { NostrEventCrypto.zeroize(&plaintext) }
        return try seal(plaintext, using: key, magic: magic, aad: aad)
    }

    /// Opens a ChaCha20-Poly1305-sealed envelope, validating an optional `magic`
    /// prefix and optional `aad`. When `fallbackToEmptyAAD` is `true` and `aad`
    /// is provided, authentication failures retry with empty AAD to preserve
    /// seamless reads of pre-AAD legacy files.
    public static func open(
        _ data: Data,
        using key: SymmetricKey,
        magic: Data? = nil,
        aad: Data? = nil,
        fallbackToEmptyAAD: Bool = false
    ) throws -> Data {
        let boxBytes: Data.SubSequence
        if let magic, !magic.isEmpty {
            guard data.starts(with: magic) else {
                throw CocoaError(.coderReadCorrupt)
            }
            boxBytes = data.dropFirst(magic.count)
        } else {
            boxBytes = data[...]
        }
        let box = try ChaChaPoly.SealedBox(combined: boxBytes)
        if let aad {
            do {
                return try ChaChaPoly.open(box, using: key, authenticating: aad)
            } catch CryptoKitError.authenticationFailure where fallbackToEmptyAAD {
                return try ChaChaPoly.open(box, using: key)
            }
        }
        return try ChaChaPoly.open(box, using: key)
    }

    /// Opens a ChaCha20-Poly1305-sealed JSON envelope, decodes `type`, and wipes
    /// the decrypted plaintext JSON buffer before returning.
    public static func openJSON<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        using key: SymmetricKey,
        magic: Data? = nil,
        aad: Data? = nil,
        fallbackToEmptyAAD: Bool = false,
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> T {
        var plaintext = try open(
            data,
            using: key,
            magic: magic,
            aad: aad,
            fallbackToEmptyAAD: fallbackToEmptyAAD
        )
        defer { NostrEventCrypto.zeroize(&plaintext) }
        return try decoder.decode(type, from: plaintext)
    }
}
