//
// APNSClient.swift
// PushGatewayCore
//
// Zero-dependency Apple Push Notification service (APNs) HTTP/2 client.
// Loads an Apple Developer `.p8` private key (via file path or base64 env var),
// auto-detects the 10-character Key ID from `AuthKey_<KEYID>.p8`, signs ES256
// provider JWTs via CryptoKit P256, and delivers zero-knowledge wake-up alerts
// to both sandbox (`api.sandbox.push.apple.com`) and production (`api.push.apple.com`).
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Synchronization
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(Linux)
import AsyncHTTPClient
import NIOCore
import NIOHTTP1
#endif

public struct APNSConfiguration: Sendable {
    public let keyID: String
    public let teamID: String
    public let defaultBundleID: String
    public let privateKeyPEM: String

    public init(keyID: String, teamID: String, defaultBundleID: String, privateKeyPEM: String) {
        self.keyID = keyID
        self.teamID = teamID
        self.defaultBundleID = defaultBundleID
        self.privateKeyPEM = privateKeyPEM
    }

    /// Extracts the 10-character APNs Key ID from Apple's standard `AuthKey_<KEYID>.p8` filename.
    public static func inferKeyID(fromPath path: String) -> String? {
        let filename = URL(fileURLWithPath: path).lastPathComponent
        guard filename.hasPrefix("AuthKey_"), filename.hasSuffix(".p8") else { return nil }
        let start = filename.index(filename.startIndex, offsetBy: "AuthKey_".count)
        let end = filename.index(filename.endIndex, offsetBy: -".p8".count)
        let candidate = String(filename[start..<end])
        guard candidate.count == 10, candidate.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return nil
        }
        return candidate
    }
}

public enum APNSDeliveryResult: Equatable, Sendable {
    case delivered
    case invalidToken(reason: String)
    case failed(statusCode: Int, reason: String)

    /// Returns `true` when the failure is transient (`5xx`, `429`, `408`, `400 IdleTimeout`,
    /// or `403 ExpiredProviderToken`) and safe to retry on subsequent relay arrivals or
    /// short asynchronous backoff.
    public var isTransientFailure: Bool {
        switch self {
        case .delivered, .invalidToken:
            return false
        case .failed(let statusCode, let reason):
            if statusCode == 429 || statusCode == 408 || (500...599).contains(statusCode) {
                return true
            }
            if statusCode == 400 && reason == "IdleTimeout" {
                return true
            }
            if statusCode == 403 && reason == "ExpiredProviderToken" {
                return true
            }
            return false
        }
    }
}

/// The ciphertext of a kind-1059 gift wrap, as a wake-up push carries it.
public enum GiftWrapCiphertext: Equatable, Sendable {
    /// The ciphertext itself. The push sends it inline as `gw.c` when the encoded
    /// push fits `APNSClient.maxAPNSBodyBytes`, and sets `gw_oversized` when it does not.
    case inline(String)
    /// The ciphertext is known to be larger than a push can carry, and the caller
    /// did not keep it. The push sets `gw_oversized` and has no `gw`.
    case oversized
}

public enum APNSError: Error, Equatable, Sendable, LocalizedError {
    case invalidPEMKey
    case invalidDeviceToken

    public var errorDescription: String? {
        switch self {
        case .invalidPEMKey: return "Failed to parse APNs .p8 private key PEM."
        case .invalidDeviceToken: return "Device token is not a valid hex string."
        }
    }
}

public final class APNSClient: @unchecked Sendable {
    public typealias RequestSender = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let config: APNSConfiguration
    public var defaultBundleID: String { config.defaultBundleID }
    private let signingKey: P256.Signing.PrivateKey
    private let sendRequest: RequestSender
    private let cachedJWT = Mutex<(token: String, issuedAt: Date)?>(nil)
    /// Apple allows reusing a provider JWT for up to 60 minutes; refresh at 45 minutes.
    private static let jwtLifetimeSeconds: TimeInterval = 45 * 60

    public init(
        config: APNSConfiguration,
        sendRequest: RequestSender? = nil
    ) throws {
        self.config = config
        do {
            self.signingKey = try P256.Signing.PrivateKey(pemRepresentation: config.privateKeyPEM)
        } catch {
            throw APNSError.invalidPEMKey
        }
        if let sendRequest {
            self.sendRequest = sendRequest
        } else {
            #if os(Linux)
            let httpClient = HTTPClient.shared
            self.sendRequest = { request in
                guard let url = request.url else {
                    throw URLError(.badURL)
                }
                var ahcRequest = HTTPClientRequest(url: url.absoluteString)
                ahcRequest.method = HTTPMethod(rawValue: request.httpMethod ?? "POST")
                for (name, value) in request.allHTTPHeaderFields ?? [:] {
                    ahcRequest.headers.add(name: name, value: value)
                }
                if let bodyData = request.httpBody {
                    ahcRequest.body = .bytes(ByteBuffer(bytes: bodyData))
                }
                let ahcResponse = try await httpClient.execute(ahcRequest, timeout: .seconds(15))
                let collected = try await ahcResponse.body.collect(upTo: 64 * 1024)
                let data = Data(collected.readableBytesView)
                guard let http = HTTPURLResponse(
                    url: url,
                    statusCode: Int(ahcResponse.status.code),
                    httpVersion: "HTTP/2",
                    headerFields: nil
                ) else {
                    throw URLError(.badServerResponse)
                }
                return (data, http)
            }
            #else
            let sessionConfig = URLSessionConfiguration.ephemeral
            sessionConfig.timeoutIntervalForRequest = 15
            sessionConfig.httpMaximumConnectionsPerHost = 4
            sessionConfig.urlCache = nil
            sessionConfig.httpCookieAcceptPolicy = .never
            sessionConfig.httpShouldSetCookies = false
            sessionConfig.httpCookieStorage = nil
            let session = URLSession(configuration: sessionConfig)
            self.sendRequest = { request in
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }
                return (data, http)
            }
            #endif
        }
    }

    /// Generates (or returns a cached) ES256 provider authentication JWT for APNs.
    /// Holds `cachedJWT` mutex across signing to prevent concurrent signing races or stale overwrites.
    public func providerJWT(now: Date = Date()) throws -> String {
        try cachedJWT.withLock { cachedJWT in
            if let cached = cachedJWT {
                let age = now.timeIntervalSince(cached.issuedAt)
                if age >= 0 && age < Self.jwtLifetimeSeconds {
                    return cached.token
                }
            }

            let headerData = try JSONSerialization.data(
                withJSONObject: ["alg": "ES256", "kid": config.keyID],
                options: [.sortedKeys]
            )
            let iat = Int(now.timeIntervalSince1970)
            let claimsData = try JSONSerialization.data(
                withJSONObject: ["iss": config.teamID, "iat": iat],
                options: [.sortedKeys]
            )
            let signingInput = "\(Self.base64URL(headerData)).\(Self.base64URL(claimsData))"
            let signature = try signingKey.signature(for: Data(signingInput.utf8))
            // ES256 JWT uses raw 64-byte IEEE P1363 (r || s) representation — matches `signature.rawRepresentation`.
            let jwt = "\(signingInput).\(Self.base64URL(signature.rawRepresentation))"

            cachedJWT = (jwt, now)
            return jwt
        }
    }

    public func invalidateCachedJWT() {
        cachedJWT.withLock {
            $0 = nil
        }
    }

    /// Invalidates the cached JWT only if it still matches `failedJWT`, preventing
    /// a concurrent stale `403` from clearing a freshly re-signed provider token.
    public func invalidateCachedJWT(ifMatching failedJWT: String) {
        cachedJWT.withLock { cachedJWT in
            if cachedJWT?.token == failedJWT {
                cachedJWT = nil
            }
        }
    }

    /// Validates a bundle identifier suitable for the `apns-topic` header (no control/whitespace chars).
    public static func isValidBundleID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128 else { return false }
        return value.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) // 0-9
                || (b >= 0x41 && b <= 0x5A) // A-Z
                || (b >= 0x61 && b <= 0x7A) // a-z
                || b == 0x2E // .
                || b == 0x2D // -
        }
    }

    public static let maxAPNSBodyBytes = 4_000
    /// Match the iOS Notification Service Extension's 24-hour rumor lookback window so
    /// APNs holds alerts while a recipient is offline/in-flight instead of discarding
    /// them immediately (`apns-expiration: 0`).
    public static let defaultExpirationSeconds: TimeInterval = 24 * 60 * 60

    /// Sends a zero-knowledge wake-up push to APNs.
    /// Never includes message plaintext or sender identity.
    /// Optionally forwards the already-encrypted opaque kind-1059 gift-wrap fields
    /// (`ephemeralPubkey` + `ciphertext`, up to APNs's 4 KiB envelope limit)
    /// so iOS's `UNNotificationServiceExtension` can decrypt locally on-device.
    public func sendWakeup(
        deviceToken: String,
        bundleID: String?,
        sandbox: Bool,
        silentOnly: Bool,
        eventID: String,
        giftWrapPubkey: String? = nil,
        giftWrapCiphertext: GiftWrapCiphertext? = nil,
        now: Date = Date()
    ) async throws -> APNSDeliveryResult {
        let cleanToken = deviceToken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanToken.isEmpty, cleanToken.allSatisfy(\.isHexDigit) else {
            throw APNSError.invalidDeviceToken
        }

        let host = sandbox ? "api.sandbox.push.apple.com" : "api.push.apple.com"
        guard let url = URL(string: "https://\(host)/3/device/\(cleanToken)") else {
            throw APNSError.invalidDeviceToken
        }

        let topic: String
        if let candidate = bundleID, Self.isValidBundleID(candidate) {
            topic = candidate
        } else {
            topic = config.defaultBundleID
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(topic, forHTTPHeaderField: "apns-topic")
        request.setValue(silentOnly ? "background" : "alert", forHTTPHeaderField: "apns-push-type")
        request.setValue(silentOnly ? "5" : "10", forHTTPHeaderField: "apns-priority")
        let expirationEpoch = max(0, Int(now.addingTimeInterval(Self.defaultExpirationSeconds).timeIntervalSince1970))
        request.setValue(String(expirationEpoch), forHTTPHeaderField: "apns-expiration")
        if let collapseID = Self.collapseID(forEventID: eventID) {
            request.setValue(collapseID, forHTTPHeaderField: "apns-collapse-id")
        }

        var aps: [String: Any]
        if silentOnly {
            aps = ["content-available": 1]
        } else {
            aps = [
                "alert": [
                    "title": "bitchat",
                    "body": "New private message"
                ],
                "sound": "default",
                "mutable-content": 1,
                "interruption-level": "time-sensitive"
            ]
        }

        var payload: [String: Any] = [
            "aps": aps,
            "bitchat_wakeup": true,
            "event_id": eventID
        ]

        var hasCandidateGiftWrap = false
        if let gwPub = giftWrapPubkey, gwPub.count == 64 {
            switch giftWrapCiphertext {
            case .inline(let gwCipher) where !gwCipher.isEmpty:
                hasCandidateGiftWrap = true
                // Fast pre-check: UTF-8 strings never shrink in JSON, so >4,000 raw UTF-8 bytes
                // cannot fit inside APNs's 4 KiB envelope; anything <=4,000 bytes is serialized
                // and verified against the exact post-JSON-escaping `maxAPNSBodyBytes` limit.
                if gwCipher.utf8.count <= Self.maxAPNSBodyBytes {
                    payload["gw"] = [
                        "p": gwPub.lowercased(),
                        "c": gwCipher
                    ]
                }
            case .oversized:
                hasCandidateGiftWrap = true
            case .inline, .none:
                break
            }
        }

        func markGiftWrapOversizedPayload() {
            payload.removeValue(forKey: "gw")
            payload["gw_oversized"] = true
            if !silentOnly {
                aps.removeValue(forKey: "interruption-level")
                aps["content-available"] = 1
                payload["aps"] = aps
            }
        }

        if hasCandidateGiftWrap && payload["gw"] == nil {
            markGiftWrapOversizedPayload()
        }

        var encodedBody = try JSONSerialization.data(withJSONObject: payload)
        // Guard against JSON escaping (e.g. control bytes) or envelope overhead expanding
        // the final APNs payload past Apple's 4,096-byte limit: strip inline `gw` and mark
        // `gw_oversized` (without `time-sensitive` interruption) so delivery still succeeds safely.
        if encodedBody.count > Self.maxAPNSBodyBytes, payload["gw"] != nil {
            markGiftWrapOversizedPayload()
            encodedBody = try JSONSerialization.data(withJSONObject: payload)
        }
        request.httpBody = encodedBody

        var lastStatusCode = 500
        var lastReason = "Unknown"

        for attempt in 0..<2 {
            let jwtTime = attempt == 0 ? now : max(now.addingTimeInterval(1), Date())
            let jwt = try providerJWT(now: jwtTime)
            request.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")

            let (data, response) = try await sendRequest(request)
            if response.statusCode == 200 {
                return .delivered
            }

            let reason: String
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let r = json["reason"] as? String {
                reason = r
            } else {
                reason = HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
            }

            if response.statusCode == 403 || response.statusCode == 429 || (500...599).contains(response.statusCode) {
                PushGatewayIO.writeStderr("APNSClient warning: HTTP \(response.statusCode) reason=\(reason) sandbox=\(sandbox)")
            }

            if response.statusCode == 403 && reason == "ExpiredProviderToken" {
                invalidateCachedJWT(ifMatching: jwt)
                lastStatusCode = response.statusCode
                lastReason = reason
                if attempt == 0 {
                    continue
                }
                return .failed(statusCode: response.statusCode, reason: reason)
            }
            if response.statusCode == 410 || reason == "BadDeviceToken" || reason == "Unregistered" || reason == "DeviceTokenNotForTopic" {
                return .invalidToken(reason: reason)
            }
            return .failed(statusCode: response.statusCode, reason: reason)
        }

        return .failed(statusCode: lastStatusCode, reason: lastReason)
    }

    /// Returns an APNs-safe `apns-collapse-id` (max 64 UTF-8 bytes) for a Nostr event ID,
    /// so brief multi-region ownership overlaps during topology changes collapse cleanly on APNs.
    public static func collapseID(forEventID eventID: String) -> String? {
        let trimmed = eventID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "test-push" else { return nil }
        if trimmed.utf8.count <= 64 {
            return trimmed
        }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return NIP98Verifier.lowercaseHex(digest)
    }

    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
