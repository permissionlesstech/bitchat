//
// NIP98Verifier.swift
// PushGatewayCore
//
// Spec-compliant NIP-98 HTTP Auth verifier (kind 27235 + BIP-340 Schnorr
// signature via BitSecp256k1). Proves the caller owns the Nostr pubkey they
// are registering/unregistering for APNs wake-ups.
//
// This is free and unencumbered software released into the public domain.
//

import BitSecp256k1
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

public enum NIP98Error: Error, Equatable, LocalizedError {
    case missingAuthHeader
    case invalidBase64
    case invalidEventJSON
    case wrongKind
    case expiredTimestamp
    case methodMismatch
    case urlMismatch
    case invalidSignature

    public var errorDescription: String? {
        switch self {
        case .missingAuthHeader: return "Missing NIP-98 Authorization header."
        case .invalidBase64: return "Malformed base64 in Authorization header."
        case .invalidEventJSON: return "Malformed NIP-98 event JSON."
        case .wrongKind: return "NIP-98 event must be kind 27235."
        case .expiredTimestamp: return "NIP-98 event timestamp is outside allowed window."
        case .methodMismatch: return "NIP-98 method tag does not match request."
        case .urlMismatch: return "NIP-98 u tag does not match endpoint path."
        case .invalidSignature: return "Invalid BIP-340 Schnorr signature on NIP-98 event."
        }
    }
}

public enum NIP98Verifier {
    public static let expectedKind = 27235
    public static let maxClockSkewSeconds: Int = 180

    /// Verifies `Authorization: Nostr <base64(eventJSON)>` and returns the
    /// authenticated 64-char lowercase hex pubkey.
    public static func verify(
        authorizationHeader: String?,
        expectedMethod: String,
        expectedPath: String,
        now: Date = Date()
    ) throws -> String {
        guard let header = authorizationHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
              header.hasPrefix("Nostr ") else {
            throw NIP98Error.missingAuthHeader
        }
        let encoded = String(header.dropFirst("Nostr ".count)).trimmingCharacters(in: .whitespaces)
        guard let rawData = Data(base64Encoded: encoded) else {
            throw NIP98Error.invalidBase64
        }
        guard let dict = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
              let id = dict["id"] as? String,
              let pubkey = dict["pubkey"] as? String,
              let createdAt = dict["created_at"] as? Int,
              let kind = dict["kind"] as? Int,
              let tags = dict["tags"] as? [[String]],
              let content = dict["content"] as? String,
              let sig = dict["sig"] as? String else {
            throw NIP98Error.invalidEventJSON
        }

        guard kind == expectedKind else {
            throw NIP98Error.wrongKind
        }

        let nowSec = Int(now.timeIntervalSince1970)
        guard createdAt >= nowSec - maxClockSkewSeconds,
              createdAt <= nowSec + maxClockSkewSeconds else {
            throw NIP98Error.expiredTimestamp
        }

        // Validate method tag
        let methodTag = tags.first(where: { $0.count >= 2 && $0[0] == "method" })?[1]
        guard methodTag?.uppercased() == expectedMethod.uppercased() else {
            throw NIP98Error.methodMismatch
        }

        // Validate URL path matches (tolerating reverse-proxy scheme/host rewrites behind Fly/Cloudflare/Tor)
        let uTag = tags.first(where: { $0.count >= 2 && $0[0] == "u" })?[1]
        guard let uTag,
              let parsedURL = URL(string: uTag),
              parsedURL.path == expectedPath else {
            throw NIP98Error.urlMismatch
        }

        // Compute canonical NIP-01 event ID: SHA256([0, pubkey, created_at, kind, tags, content])
        let serialized: [Any] = [0, pubkey, createdAt, kind, tags, content]
        guard let jsonBytes = try? JSONSerialization.data(withJSONObject: serialized, options: [.withoutEscapingSlashes]) else {
            throw NIP98Error.invalidEventJSON
        }
        let digest = Data(SHA256.hash(data: jsonBytes))
        let computedID = digest.map { String(format: "%02x", $0) }.joined()
        guard computedID == id.lowercased() else {
            throw NIP98Error.invalidSignature
        }

        guard let sigData = hexData(sig), sigData.count == 64,
              let pubData = hexData(pubkey), pubData.count == 32 else {
            throw NIP98Error.invalidSignature
        }

        guard BitSecp256k1.verifySchnorr(
            signature: sigData,
            message: Array(digest),
            xonlyPublicKey: pubData
        ) else {
            throw NIP98Error.invalidSignature
        }

        return pubkey.lowercased()
    }

    public static func hexData(_ hex: String) -> Data? {
        let chars = Array(hex)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let byte = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
            out.append(byte)
            i += 2
        }
        return out
    }
}
