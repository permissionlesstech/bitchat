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
    case payloadMismatch
    case invalidSignature

    public var errorDescription: String? {
        switch self {
        case .missingAuthHeader: return "Missing NIP-98 Authorization header."
        case .invalidBase64: return "Malformed base64 in Authorization header."
        case .invalidEventJSON: return "Malformed NIP-98 event JSON."
        case .wrongKind: return "NIP-98 event must be kind 27235."
        case .expiredTimestamp: return "NIP-98 event timestamp is outside allowed window."
        case .methodMismatch: return "NIP-98 method tag does not match request."
        case .urlMismatch: return "NIP-98 u tag does not match gateway origin or endpoint path."
        case .payloadMismatch: return "NIP-98 payload hash does not match request body."
        case .invalidSignature: return "Invalid BIP-340 Schnorr signature on NIP-98 event."
        }
    }
}

public enum NIP98Verifier {
    public struct VerifiedAuth: Equatable, Sendable {
        public let pubkey: String
        public let eventID: String

        public init(pubkey: String, eventID: String) {
            self.pubkey = pubkey
            self.eventID = eventID
        }
    }

    public static let expectedKind = 27235
    public static let maxClockSkewSeconds: Int = 180

    /// Returns `true` iff `value` has exact `expectedLength` and contains only lowercase ASCII hex digits.
    public static func isStrictLowercaseHex(_ value: String, expectedLength: Int) -> Bool {
        guard value.utf8.count == expectedLength else { return false }
        return value.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
        }
    }

    /// Verifies a canonical NIP-01 event ID (SHA-256) and BIP-340 Schnorr signature.
    public static func verifyNostrEventSignature(
        id: String,
        pubkey: String,
        createdAt: Int,
        kind: Int,
        tags: [[String]],
        content: String,
        sig: String,
        requireStrictLowercaseHex: Bool = true
    ) -> Bool {
        if requireStrictLowercaseHex {
            guard isStrictLowercaseHex(id, expectedLength: 64),
                  isStrictLowercaseHex(pubkey, expectedLength: 64),
                  isStrictLowercaseHex(sig, expectedLength: 128) else {
                return false
            }
        }
        let serialized: [Any] = [0, pubkey, createdAt, kind, tags, content]
        guard let jsonBytes = try? JSONSerialization.data(withJSONObject: serialized, options: [.withoutEscapingSlashes]) else {
            return false
        }
        let digest = Data(SHA256.hash(data: jsonBytes))
        let computedID = lowercaseHex(digest)
        guard computedID == id.lowercased() else {
            return false
        }
        guard let sigData = hexData(sig), sigData.count == 64,
              let pubData = hexData(pubkey), pubData.count == 32 else {
            return false
        }
        return BitSecp256k1.verifySchnorr(
            signature: sigData,
            message: Array(digest),
            xonlyPublicKey: pubData
        )
    }

    /// Canonical lowercase `scheme://host[:port]` origin string (eliding default 80/443 ports).
    public static func normalizedOrigin(from url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if let port = url.port {
            let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
            return isDefault ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    public static func normalizedOrigin(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        return normalizedOrigin(from: url)
    }

    private static func normalizedHostPort(from url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if let port = url.port {
            let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
            return isDefault ? host : "\(host):\(port)"
        }
        return host
    }

    private static func normalizedHostHeader(_ rawHost: String) -> String? {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix(":443") {
            return String(trimmed.dropLast(4))
        }
        if trimmed.hasSuffix(":80") {
            return String(trimmed.dropLast(3))
        }
        return trimmed
    }

    /// Verifies `Authorization: Nostr <base64(eventJSON)>` and returns the
    /// authenticated 64-char lowercase hex pubkey.
    ///
    /// - Parameters:
    ///   - allowedOrigins: Explicitly configured public gateway origins (e.g. `https://bitchat-push.fly.dev`).
    ///     When non-empty, the signed `u` tag's origin MUST match one of these origins.
    ///   - requestHost: Incoming HTTP `Host` header, used when `allowedOrigins` is empty so
    ///     auth headers signed for another gateway host are still rejected.
    ///   - requestBody: Raw HTTP request body; when non-empty, verifies the NIP-98 `payload`
    ///     SHA-256 tag (required when `requirePayloadHash` is true or whenever a `payload` tag is present).
    public static func verify(
        authorizationHeader: String?,
        expectedMethod: String,
        expectedPath: String,
        allowedOrigins: Set<String> = [],
        requestHost: String? = nil,
        requestBody: Data? = nil,
        requirePayloadHash: Bool = false,
        now: Date = Date()
    ) throws -> String {
        try verifyDetailed(
            authorizationHeader: authorizationHeader,
            expectedMethod: expectedMethod,
            expectedPath: expectedPath,
            allowedOrigins: allowedOrigins,
            requestHost: requestHost,
            requestBody: requestBody,
            requirePayloadHash: requirePayloadHash,
            now: now
        ).pubkey
    }

    public static func verifyDetailed(
        authorizationHeader: String?,
        expectedMethod: String,
        expectedPath: String,
        allowedOrigins: Set<String> = [],
        requestHost: String? = nil,
        requestBody: Data? = nil,
        requirePayloadHash: Bool = false,
        now: Date = Date()
    ) throws -> VerifiedAuth {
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

        // Validate URL path AND origin (fail closed so an auth header signed for
        // a malicious custom gateway can never be replayed against this deployment).
        let uTag = tags.first(where: { $0.count >= 2 && $0[0] == "u" })?[1]
        guard let uTag,
              let parsedURL = URL(string: uTag),
              parsedURL.path == expectedPath,
              let signedOrigin = normalizedOrigin(from: parsedURL) else {
            throw NIP98Error.urlMismatch
        }

        let normalizedAllowed = Set(allowedOrigins.compactMap { normalizedOrigin(from: $0) })
        if !normalizedAllowed.isEmpty {
            guard normalizedAllowed.contains(signedOrigin) else {
                throw NIP98Error.urlMismatch
            }
        } else if let requestHost,
                  let expectedHost = normalizedHostHeader(requestHost),
                  let signedHost = normalizedHostPort(from: parsedURL),
                  signedHost == expectedHost {
            // Host header matches signed URL host when no explicit PUBLIC_ORIGINS is configured.
        } else {
            throw NIP98Error.urlMismatch
        }

        // Validate optional/required NIP-98 payload SHA-256 hash tag to prevent body substitution.
        let payloadTag = tags.first(where: { $0.count >= 2 && $0[0] == "payload" })?[1]
        let body = requestBody ?? Data()
        if let payloadTag {
            let expectedHash = lowercaseHex(Data(SHA256.hash(data: body)))
            guard payloadTag.lowercased() == expectedHash else {
                throw NIP98Error.payloadMismatch
            }
        } else if requirePayloadHash && !body.isEmpty {
            throw NIP98Error.payloadMismatch
        }

        guard verifyNostrEventSignature(
            id: id,
            pubkey: pubkey,
            createdAt: createdAt,
            kind: kind,
            tags: tags,
            content: content,
            sig: sig,
            requireStrictLowercaseHex: false
        ) else {
            throw NIP98Error.invalidSignature
        }

        return VerifiedAuth(pubkey: pubkey.lowercased(), eventID: id.lowercased())
    }

    static func lowercaseHex(_ bytes: some Sequence<UInt8>) -> String {
        let source = Array(bytes)
        if source.isEmpty { return "" }
        return String(unsafeUninitializedCapacity: source.count &* 2) { buffer in
            guard let dst = buffer.baseAddress else { return 0 }
            var out = 0
            for byte in source {
                let hi = byte &>> 4
                let lo = byte & 0x0F
                dst[out] = hi < 10 ? hi &+ 48 : hi &+ 87
                dst[out &+ 1] = lo < 10 ? lo &+ 48 : lo &+ 87
                out &+= 2
            }
            return out
        }
    }

    /// One ASCII hex digit. `nil` for anything that is not `0-9`, `a-f`, or `A-F`.
    static func hexNibble(_ byte: UInt8) -> UInt8? {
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
}
