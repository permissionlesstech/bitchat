//
// AppClipHandoff.swift
// bitchat
//
// Shared Nearby Mesh App Clip invite URLs and ChaCha20-Poly1305-sealed
// App Clip -> Full App identity & session handoff over the App Group container.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import CryptoKit
import Foundation
import os
import Security

/// Ultra-short Universal Link / App Clip URL for instant in-person BLE mesh
/// onboarding (`https://bitchat.free/nearby` — 27 chars, fits Apple App Clip
/// Codes, NTAG213 NFC stickers, and tiny Version 2 QR codes).
///
/// An optional `p` query parameter carries only the inviter's 16-hex short
/// peer ID (derived from SHA-256 of their Noise public key) so the Clip can
/// highlight who invited them once discovered over Bluetooth without exposing
/// any nickname or static key in HTTPS requests.
struct NearbyMeshInvite: Equatable, Sendable {
    static let universalHost = "bitchat.free"
    static let path = "/nearby"
    static let peerHintLength = 16

    let inviterPeerID: PeerID?

    init(inviterPeerID: PeerID? = nil) {
        if let peer = inviterPeerID {
            let short = peer.toShort().id.lowercased()
            if Self.isValidPeerHint(short) {
                self.inviterPeerID = PeerID(str: short)
            } else {
                self.inviterPeerID = nil
            }
        } else {
            self.inviterPeerID = nil
        }
    }

    var universalURL: URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.universalHost
        components.path = Self.path
        if let inviterPeerID {
            components.queryItems = [URLQueryItem(name: "p", value: inviterPeerID.id.lowercased())]
        }
        return components.url!
    }

    /// Minimal 27-character URL without query parameters — ideal for printed
    /// Apple App Clip Codes, venue posters, and NTAG213 NFC stickers.
    static var bareUniversalURL: URL {
        NearbyMeshInvite(inviterPeerID: nil).universalURL
    }

    var customSchemeURL: URL {
        var components = URLComponents()
        components.scheme = "bitchat"
        components.host = "nearby"
        if let inviterPeerID {
            components.queryItems = [URLQueryItem(name: "p", value: inviterPeerID.id.lowercased())]
        }
        return components.url!
    }

    var sharePayloadText: String {
        "Join me nearby on bitchat: \(universalURL.absoluteString)"
    }

    static func parse(url: URL) -> NearbyMeshInvite? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let scheme = components.scheme?.lowercased()
        let host = components.host?.lowercased()
        let path = components.path.lowercased()

        let isCustomScheme = scheme == "bitchat" && host == "nearby"
        let isUniversalLink = scheme == "https"
            && (host == Self.universalHost || host == "www.\(Self.universalHost)")
            && (path == Self.path || path == "\(Self.path)/")

        guard isCustomScheme || isUniversalLink else {
            return nil
        }

        let peerHint = extractPeerHint(from: components)
        return NearbyMeshInvite(inviterPeerID: peerHint)
    }

    private static func extractPeerHint(from components: URLComponents) -> PeerID? {
        if let raw = components.queryItems?.first(where: { $0.name == "p" })?.value?.lowercased(),
           isValidPeerHint(raw) {
            return PeerID(str: raw)
        }
        if let encodedFragment = components.percentEncodedFragment,
           !encodedFragment.isEmpty,
           let fragmentComponents = URLComponents(string: "https://invalid/?\(encodedFragment)"),
           let raw = fragmentComponents.queryItems?.first(where: { $0.name == "p" })?.value?.lowercased(),
           isValidPeerHint(raw) {
            return PeerID(str: raw)
        }
        return nil
    }

    static func isValidPeerHint(_ candidate: String) -> Bool {
        candidate.count == peerHintLength && candidate.allSatisfy {
            ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f")
        }
    }
}

// MARK: - Sealed App Clip -> Full App Handoff

enum AppClipHandoffError: Error, Equatable, Sendable {
    case unsupportedVersion
    case invalidKeyMaterial
    case expired
    case envelopeTooLarge
    case encodingFailed
}

struct AppClipHandoffPeer: Codable, Equatable, Sendable {
    let noisePublicKey: Data
    let signingPublicKey: Data
    let nickname: String
    let nostrNpub: String?
    let isVerified: Bool

    var noiseFingerprint: String {
        noisePublicKey.sha256Fingerprint()
    }
}

struct AppClipHandoffMessage: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let senderNickname: String
    let senderPeerIDHex: String
    /// `nil` for public `#mesh` chat; 16-hex short peer ID for a 1:1 BLE DM.
    let recipientPeerIDHex: String?
    let content: String
    let timestamp: Date
    let isFromSelf: Bool
    let isDelivered: Bool

    init(
        id: String,
        senderNickname: String,
        senderPeerIDHex: String,
        recipientPeerIDHex: String?,
        content: String,
        timestamp: Date,
        isFromSelf: Bool,
        isDelivered: Bool = false
    ) {
        self.id = id
        self.senderNickname = senderNickname
        self.senderPeerIDHex = senderPeerIDHex
        self.recipientPeerIDHex = recipientPeerIDHex
        self.content = content
        self.timestamp = timestamp
        self.isFromSelf = isFromSelf
        self.isDelivered = isDelivered
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        senderNickname = try container.decode(String.self, forKey: .senderNickname)
        senderPeerIDHex = try container.decode(String.self, forKey: .senderPeerIDHex)
        recipientPeerIDHex = try container.decodeIfPresent(String.self, forKey: .recipientPeerIDHex)
        content = try container.decode(String.self, forKey: .content)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        isFromSelf = try container.decode(Bool.self, forKey: .isFromSelf)
        isDelivered = try container.decodeIfPresent(Bool.self, forKey: .isDelivered) ?? false
    }
}

struct AppClipHandoffPayload: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let retentionSeconds: TimeInterval = 7 * 24 * 60 * 60
    static let allowedFutureSkewSeconds: TimeInterval = 5 * 60
    static let maxPeers = 64
    static let maxMessages = 200
    static let maxMessageContentBytes = 4_096
    static let maxNicknameLength = 32
    static let maxEnvelopeBytes = 196_608

    let version: Int
    let createdAt: Date
    let nickname: String
    let noiseStaticPrivateKey: Data
    let ed25519SigningPrivateKey: Data
    let nostrPrivateKey: Data?
    let peers: [AppClipHandoffPeer]
    let messages: [AppClipHandoffMessage]
    let lastActivePeerIDHex: String?

    init(
        version: Int = Self.currentVersion,
        createdAt: Date = Date(),
        nickname: String,
        noiseStaticPrivateKey: Data,
        ed25519SigningPrivateKey: Data,
        nostrPrivateKey: Data? = nil,
        peers: [AppClipHandoffPeer] = [],
        messages: [AppClipHandoffMessage] = [],
        lastActivePeerIDHex: String? = nil
    ) {
        self.version = version
        self.createdAt = createdAt
        self.nickname = String(nickname.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxNicknameLength))
        self.noiseStaticPrivateKey = noiseStaticPrivateKey
        self.ed25519SigningPrivateKey = ed25519SigningPrivateKey
        self.nostrPrivateKey = nostrPrivateKey
        self.peers = peers
            .filter { $0.noisePublicKey.count == 32 && $0.signingPublicKey.count == 32 }
            .prefix(Self.maxPeers)
            .map { peer in
                AppClipHandoffPeer(
                    noisePublicKey: peer.noisePublicKey,
                    signingPublicKey: peer.signingPublicKey,
                    nickname: String(peer.nickname.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxNicknameLength)),
                    nostrNpub: peer.nostrNpub,
                    isVerified: peer.isVerified
                )
            }
        self.messages = messages
            .filter { !$0.id.isEmpty }
            .suffix(Self.maxMessages)
            .map { message in
                let boundedContent = Self.truncatedUTF8(
                    message.content,
                    maxBytes: Self.maxMessageContentBytes
                )
                return AppClipHandoffMessage(
                    id: message.id,
                    senderNickname: String(message.senderNickname.prefix(Self.maxNicknameLength)),
                    senderPeerIDHex: message.senderPeerIDHex,
                    recipientPeerIDHex: message.recipientPeerIDHex,
                    content: boundedContent,
                    timestamp: message.timestamp,
                    isFromSelf: message.isFromSelf,
                    isDelivered: message.isDelivered
                )
            }
        self.lastActivePeerIDHex = lastActivePeerIDHex
    }

    /// Truncates `string` on extended grapheme cluster boundaries so its UTF-8
    /// encoding never exceeds `maxBytes`.
    static func truncatedUTF8(_ string: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if string.utf8.count <= maxBytes { return string }
        var result = ""
        result.reserveCapacity(maxBytes)
        var byteCount = 0
        for character in string {
            let charBytes = character.utf8.count
            if byteCount + charBytes > maxBytes {
                break
            }
            result.append(character)
            byteCount += charBytes
        }
        return result
    }

    func validate(
        now: Date = Date(),
        maxAgeSeconds: TimeInterval = Self.retentionSeconds
    ) throws {
        guard version == Self.currentVersion else {
            throw AppClipHandoffError.unsupportedVersion
        }
        guard noiseStaticPrivateKey.count == 32,
              ed25519SigningPrivateKey.count == 32,
              (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: noiseStaticPrivateKey)) != nil,
              (try? Curve25519.Signing.PrivateKey(rawRepresentation: ed25519SigningPrivateKey)) != nil else {
            throw AppClipHandoffError.invalidKeyMaterial
        }
        if let nostrPrivateKey, nostrPrivateKey.count != 32 {
            throw AppClipHandoffError.invalidKeyMaterial
        }
        let age = now.timeIntervalSince(createdAt)
        guard age >= -Self.allowedFutureSkewSeconds, age <= maxAgeSeconds else {
            throw AppClipHandoffError.expired
        }
        for peer in peers {
            guard peer.noisePublicKey.count == 32, peer.signingPublicKey.count == 32 else {
                throw AppClipHandoffError.invalidKeyMaterial
            }
        }
        for message in messages {
            guard !message.id.isEmpty,
                  message.content.utf8.count <= Self.maxMessageContentBytes else {
                throw AppClipHandoffError.encodingFailed
            }
        }
    }
}

enum AppClipHandoffKeyReadResult {
    case found(SymmetricKey)
    case notFound
    case temporarilyUnavailable
}

protocol AppClipHandoffKeyStore: AnyObject {
    func loadKeyWithResult() -> AppClipHandoffKeyReadResult
    @discardableResult func saveKey(_ key: SymmetricKey) -> Bool
    func deleteKey()
}

final class InMemoryAppClipHandoffKeyStore: AppClipHandoffKeyStore, Sendable {
    private static let storage = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])
    private let scope: String

    init(scope: String = "default") {
        self.scope = scope
    }

    func loadKeyWithResult() -> AppClipHandoffKeyReadResult {
        let data = Self.storage.withLock { $0[scope] }
        guard let data, data.count == 32 else { return .notFound }
        return .found(SymmetricKey(data: data))
    }

    @discardableResult
    func saveKey(_ key: SymmetricKey) -> Bool {
        let data = key.withUnsafeBytes { Data($0) }
        guard data.count == 32 else { return false }
        Self.storage.withLock { $0[scope] = data }
        return true
    }

    func deleteKey() {
        Self.storage.withLock { dict in
            if var existing = dict.removeValue(forKey: scope) {
                AppClipHandoffStore.zeroizeData(&existing)
            }
        }
    }
}

/// Keychain-backed 256-bit sealing key shared exclusively between `chat.bitchat`
/// and `chat.bitchat.Clip` via `$(AppIdentifierPrefix)chat.bitchat.clip`.
/// Never writes to the full app's primary Keychain service or lifecycle marker.
final class SystemAppClipHandoffKeyStore: AppClipHandoffKeyStore {
    private static let defaultMainBundleID = "chat.bitchat"
    private static let accountName = "appClipHandoffKey"

    private let fallback: InMemoryAppClipHandoffKeyStore
    private let forceInMemory: Bool

    init(scopeID: String) {
        self.fallback = InMemoryAppClipHandoffKeyStore(scope: scopeID)
        let env = ProcessInfo.processInfo.environment
        let isTestProcess = env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
            || Bundle.main.bundlePath.hasSuffix(".xctest")
            || ProcessInfo.processInfo.processName.contains("swiftpm-testing-helper")
        self.forceInMemory = isTestProcess
    }

    static func resolveMainBundleID(bundle: Bundle = .main) -> String {
        guard let raw = bundle.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.contains("$(") else {
            return defaultMainBundleID
        }
        for suffix in [".Clip", ".ShareExtension", ".NotificationServiceExtension"] where raw.hasSuffix(suffix) {
            let parent = String(raw.dropLast(suffix.count))
            if !parent.isEmpty { return parent }
        }
        return raw
    }

    static func isRunningInsideAppClip(bundle: Bundle = .main) -> Bool {
        guard let raw = bundle.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return raw.hasSuffix(".Clip")
    }

    static func resolvedAccessGroup(mainBundleID: String, bundle: Bundle = .main) -> String? {
        // App Clips cannot declare `keychain-access-groups`; they write into
        // their own default access group (`<TeamID>.<mainBundleID>.Clip`), and
        // the full app declares `$(AppIdentifierPrefix)$(CLIP_KEYCHAIN_GROUP)`
        // in its `keychain-access-groups` + `associated-appclip-app-identifiers`
        // to read and delete that item on upgrade.
        guard !isRunningInsideAppClip(bundle: bundle) else {
            return nil
        }
        let prefix: String? = {
            if let raw = (bundle.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty,
               !raw.contains("$(") {
                return raw.hasSuffix(".") ? raw : "\(raw)."
            }
            if let team = (bundle.object(forInfoDictionaryKey: "DevelopmentTeamID") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !team.isEmpty,
               !team.contains("$("),
               team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                return "\(team)."
            }
            return nil
        }()
        guard let prefix else { return nil }
        if let rawGroup = (bundle.object(forInfoDictionaryKey: "ClipKeychainGroup") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawGroup.isEmpty,
           !rawGroup.contains("$(") {
            return "\(prefix)\(rawGroup)"
        }
        return "\(prefix)\(mainBundleID).Clip"
    }

    func loadKeyWithResult() -> AppClipHandoffKeyReadResult {
        if forceInMemory {
            return fallback.loadKeyWithResult()
        }
        let mainID = Self.resolveMainBundleID()
        var sawTransientFailure = false
        for bundleID in Array(Set([mainID, Self.defaultMainBundleID])).sorted() {
            let service = "\(bundleID).appClipHandoff"
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: Self.accountName,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            let accessGroup = Self.resolvedAccessGroup(mainBundleID: bundleID)
            if let accessGroup {
                query[kSecAttrAccessGroup as String] = accessGroup
            }
            var result: AnyObject?
            var status = SecItemCopyMatching(query as CFDictionary, &result)
            if (status == errSecMissingEntitlement || status == errSecItemNotFound),
               query[kSecAttrAccessGroup as String] != nil {
                SecureLogger.warning(
                    "AppClipHandoff key read in group \(accessGroup ?? "nil") returned OSStatus \(status); retrying default group",
                    category: .security
                )
                query.removeValue(forKey: kSecAttrAccessGroup as String)
                status = SecItemCopyMatching(query as CFDictionary, &result)
            }
            if status == errSecSuccess, let data = result as? Data, data.count == 32 {
                return .found(SymmetricKey(data: data))
            }
            if status == errSecMissingEntitlement {
                return fallback.loadKeyWithResult()
            }
            if status != errSecItemNotFound {
                sawTransientFailure = true
                SecureLogger.warning(
                    "AppClipHandoff key read temporarily unavailable (service=\(service), OSStatus=\(status))",
                    category: .security
                )
            }
        }
        if case .found(let key) = fallback.loadKeyWithResult() {
            return .found(key)
        }
        return sawTransientFailure ? .temporarilyUnavailable : .notFound
    }

    @discardableResult
    func saveKey(_ key: SymmetricKey) -> Bool {
        if forceInMemory {
            return fallback.saveKey(key)
        }
        var keyData = key.withUnsafeBytes { Data($0) }
        defer { AppClipHandoffStore.zeroizeData(&keyData) }
        guard keyData.count == 32 else { return false }

        let mainID = Self.resolveMainBundleID()
        let service = "\(mainID).appClipHandoff"
        var matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.accountName
        ]
        if let group = Self.resolvedAccessGroup(mainBundleID: mainID) {
            matchQuery[kSecAttrAccessGroup as String] = group
        }
        let attrs: [String: Any] = [
            kSecValueData as String: keyData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(matchQuery as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = matchQuery
            addQuery[kSecValueData as String] = keyData
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        if status == errSecMissingEntitlement, matchQuery[kSecAttrAccessGroup as String] != nil {
            matchQuery.removeValue(forKey: kSecAttrAccessGroup as String)
            status = SecItemUpdate(matchQuery as CFDictionary, attrs as CFDictionary)
            if status == errSecItemNotFound {
                var addQuery = matchQuery
                addQuery[kSecValueData as String] = keyData
                addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(addQuery as CFDictionary, nil)
            }
        }
        if status == errSecSuccess {
            fallback.deleteKey()
            return true
        }
        return fallback.saveKey(key)
    }

    func deleteKey() {
        fallback.deleteKey()
        guard !forceInMemory else { return }
        let mainID = Self.resolveMainBundleID()
        for bundleID in Set([mainID, Self.defaultMainBundleID]) {
            let service = "\(bundleID).appClipHandoff"
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: Self.accountName
            ]
            if let group = Self.resolvedAccessGroup(mainBundleID: bundleID) {
                query[kSecAttrAccessGroup as String] = group
                _ = SecItemDelete(query as CFDictionary)
                query.removeValue(forKey: kSecAttrAccessGroup as String)
            }
            _ = SecItemDelete(query as CFDictionary)
        }
    }
}

/// Sealed App Group handoff store transferring the App Clip's cryptographic
/// identity, nickname, verified peers, and BLE session messages to the full app
/// on first upgrade launch.
final class AppClipHandoffStore {
    static let storageKey = "appClipHandoffEnvelopeV1"
    private static let envelopeAAD = Data("bitchat-appclip-handoff-v1".utf8)

    private let defaults: UserDefaults
    private let keyStore: AppClipHandoffKeyStore
    private let decoder: JSONDecoder

    init(defaults: UserDefaults, keyStore: AppClipHandoffKeyStore? = nil) {
        self.defaults = defaults
        let scopeID = "clip-defaults:\(UInt(bitPattern: ObjectIdentifier(defaults)))"
        self.keyStore = keyStore ?? SystemAppClipHandoffKeyStore(scopeID: scopeID)
        self.decoder = JSONDecoder()
    }

    static func resolvedAppGroupID(bundle: Bundle = .main) -> String {
        if let configured = (bundle.infoDictionary?["AppGroupID"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !configured.isEmpty,
           !configured.contains("$(") {
            return configured
        }
        let mainID = SystemAppClipHandoffKeyStore.resolveMainBundleID(bundle: bundle)
        return "group.\(mainID)"
    }

    static func sharedUserDefaults(bundle: Bundle = .main) -> UserDefaults? {
        let groupID = resolvedAppGroupID(bundle: bundle)
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) != nil else {
            return nil
        }
        return UserDefaults(suiteName: groupID)
    }

    static func makeShared() -> AppClipHandoffStore? {
        guard let defaults = sharedUserDefaults() else { return nil }
        return AppClipHandoffStore(defaults: defaults)
    }

    func stage(_ payload: AppClipHandoffPayload, now: Date = Date()) throws {
        try payload.validate(now: now)
        guard var plaintext = try? JSONEncoder().encode(payload) else {
            throw AppClipHandoffError.encodingFailed
        }
        defer { Self.zeroizeData(&plaintext) }

        let key = SymmetricKey(size: .bits256)
        guard let sealed = try? ChaChaPoly.seal(
            plaintext,
            using: key,
            authenticating: Self.envelopeAAD
        ) else {
            throw AppClipHandoffError.encodingFailed
        }
        let combined = sealed.combined
        guard combined.count <= AppClipHandoffPayload.maxEnvelopeBytes else {
            throw AppClipHandoffError.envelopeTooLarge
        }
        guard keyStore.saveKey(key) else {
            throw AppClipHandoffError.encodingFailed
        }
        defaults.set(combined, forKey: Self.storageKey)
        defaults.synchronize()
    }

    /// Stages `payload`, progressively evicting the oldest messages if the
    /// encoded envelope exceeds `maxEnvelopeBytes` so identity keys, peers,
    /// and the most recent conversation always survive upgrade.
    func stageTrimmingMessagesIfNeeded(
        _ payload: AppClipHandoffPayload,
        now: Date = Date()
    ) throws {
        var remainingMessages = payload.messages
        while true {
            let candidate = AppClipHandoffPayload(
                version: payload.version,
                createdAt: payload.createdAt,
                nickname: payload.nickname,
                noiseStaticPrivateKey: payload.noiseStaticPrivateKey,
                ed25519SigningPrivateKey: payload.ed25519SigningPrivateKey,
                nostrPrivateKey: payload.nostrPrivateKey,
                peers: payload.peers,
                messages: remainingMessages,
                lastActivePeerIDHex: payload.lastActivePeerIDHex
            )
            do {
                try stage(candidate, now: now)
                return
            } catch AppClipHandoffError.envelopeTooLarge where !remainingMessages.isEmpty {
                let dropCount = max(1, remainingMessages.count / 2)
                remainingMessages = Array(remainingMessages.dropFirst(dropCount))
            }
        }
    }

    private enum OpenEnvelopeResult {
        case opened(AppClipHandoffPayload)
        case temporarilyUnavailable
        case invalidOrMissingKey
    }

    func pending(now: Date = Date()) -> AppClipHandoffPayload? {
        guard let combined = defaults.data(forKey: Self.storageKey) else { return nil }
        let payload: AppClipHandoffPayload
        switch openStoredPayload(combined) {
        case .opened(let decoded):
            payload = decoded
        case .temporarilyUnavailable:
            SecureLogger.info("AppClipHandoff key temporarily unavailable; retaining envelope for retry", category: .security)
            return nil
        case .invalidOrMissingKey:
            SecureLogger.warning("AppClipHandoff envelope found (\(combined.count) B) but could not be opened; discarding", category: .security)
            discardAll()
            return nil
        }
        do {
            try payload.validate(now: now)
            return payload
        } catch {
            SecureLogger.warning("AppClipHandoff payload validation failed (\(error)); discarding", category: .security)
            discardAll()
            return nil
        }
    }

    func discardAll() {
        defaults.removeObject(forKey: Self.storageKey)
        keyStore.deleteKey()
    }

    private func openStoredPayload(_ combined: Data) -> OpenEnvelopeResult {
        guard combined.count <= AppClipHandoffPayload.maxEnvelopeBytes else {
            return .invalidOrMissingKey
        }
        let key: SymmetricKey
        switch keyStore.loadKeyWithResult() {
        case .found(let loaded):
            key = loaded
        case .temporarilyUnavailable:
            return .temporarilyUnavailable
        case .notFound:
            return .invalidOrMissingKey
        }
        guard let box = try? ChaChaPoly.SealedBox(combined: combined),
              var plaintext = try? ChaChaPoly.open(
                  box,
                  using: key,
                  authenticating: Self.envelopeAAD
              ) else {
            return .invalidOrMissingKey
        }
        defer { Self.zeroizeData(&plaintext) }
        guard let decoded = try? decoder.decode(AppClipHandoffPayload.self, from: plaintext) else {
            return .invalidOrMissingKey
        }
        return .opened(decoded)
    }

    fileprivate static func zeroizeData(_ data: inout Data) {
        let count = data.count
        guard count > 0 else { return }
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = memset_s(base, count, 0, count)
        }
    }
}
