import CryptoKit
import Foundation
import Security
import UniformTypeIdentifiers

enum SharedContentKind: String, Codable, Sendable, Equatable {
    case text
    case url
}

/// The single, bounded payload handed from the share extension to the app.
///
/// The app-group store intentionally contains at most one ChaCha20-Poly1305-sealed
/// envelope. A newer share replaces an older one, which prevents unbounded
/// shared-container growth while still surviving suspension and a later app launch.
struct SharedContentPayload: Codable, Sendable, Equatable, Identifiable {
    static let currentVersion = 1
    static let maxContentBytes = 16_000
    static let maxTitleBytes = 512
    static let maxEnvelopeBytes = 24_000
    /// Short default retention window (2 hours) for Everyday Mode handoffs.
    static let retentionSeconds: TimeInterval = 2 * 60 * 60
    /// Tighter ephemeral retention window (5 minutes) when Stealth / RAM-only mode is active.
    static let ephemeralRetentionSeconds: TimeInterval = 5 * 60
    static let allowedFutureSkewSeconds: TimeInterval = 5 * 60

    let version: Int
    let id: UUID
    let kind: SharedContentKind
    let content: String
    let title: String?
    let createdAt: Date

    init(
        version: Int = Self.currentVersion,
        id: UUID = UUID(),
        kind: SharedContentKind,
        content: String,
        title: String? = nil,
        createdAt: Date = Date()
    ) {
        self.version = version
        self.id = id
        self.kind = kind
        self.content = content
        self.title = title
        self.createdAt = createdAt
    }

    static func text(_ content: String, createdAt: Date = Date()) -> SharedContentPayload {
        SharedContentPayload(kind: .text, content: content, createdAt: createdAt)
    }

    /// Parses `raw` as a standalone `http`/`https` web URL ONLY when the entire trimmed
    /// text is a single valid web URL (never stripping surrounding multi-paragraph text).
    static func standaloneWebURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= maxContentBytes,
              !trimmed.unicodeScalars.contains(where: { $0.properties.isWhitespace }),
              !containsDisallowedControl(in: trimmed, allowsTextLayout: false),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host?.isEmpty == false,
              let url = URL(string: trimmed) else {
            return nil
        }
        return url
    }

    /// Sanitizes and UTF-8-truncates webpage titles so multi-line or oversized `<title>`
    /// strings never fail `SharedContentPayload.validate()`.
    static func sanitizeTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var cleanedScalars = String.UnicodeScalarView()
        var previousWasSpace = false
        for scalar in raw.unicodeScalars {
            if scalar == "\n" || scalar == "\r" || scalar == "\t" || scalar.properties.isWhitespace {
                if !previousWasSpace && !cleanedScalars.isEmpty {
                    cleanedScalars.append(" ")
                    previousWasSpace = true
                }
                continue
            }
            if scalar.properties.generalCategory == .control {
                continue
            }
            switch scalar.value {
            case 0x061C, 0x202A...0x202E, 0x2066...0x2069:
                continue
            default:
                cleanedScalars.append(scalar)
                previousWasSpace = false
            }
        }
        let collapsed = String(cleanedScalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.utf8.count <= maxTitleBytes {
            return collapsed
        }
        var truncated = ""
        var byteCount = 0
        for ch in collapsed {
            let chBytes = String(ch).utf8.count
            if byteCount + chBytes > maxTitleBytes {
                break
            }
            truncated.append(ch)
            byteCount += chBytes
        }
        let final = truncated.trimmingCharacters(in: .whitespacesAndNewlines)
        return final.isEmpty ? nil : final
    }

    var composerText: String { content }

    var preview: String {
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard normalized.count > 240 else { return normalized }
        return String(normalized.prefix(240)) + "…"
    }

    func validate(
        now: Date = Date(),
        maxAgeSeconds: TimeInterval = Self.retentionSeconds
    ) throws {
        guard version == Self.currentVersion else {
            throw SharedContentHandoffError.unsupportedVersion
        }

        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SharedContentHandoffError.emptyContent
        }
        guard content.utf8.count <= Self.maxContentBytes else {
            throw SharedContentHandoffError.contentTooLarge
        }
        if let title {
            guard title.utf8.count <= Self.maxTitleBytes else {
                throw SharedContentHandoffError.titleTooLarge
            }
            guard !Self.containsDisallowedControl(in: title, allowsTextLayout: false) else {
                throw SharedContentHandoffError.invalidCharacters
            }
        }

        let age = now.timeIntervalSince(createdAt)
        guard age >= -Self.allowedFutureSkewSeconds,
              age <= maxAgeSeconds else {
            throw SharedContentHandoffError.expired
        }

        switch kind {
        case .text:
            guard !Self.containsDisallowedControl(in: content, allowsTextLayout: true) else {
                throw SharedContentHandoffError.invalidCharacters
            }
        case .url:
            guard !Self.containsDisallowedControl(in: content, allowsTextLayout: false),
                  let components = URLComponents(string: content),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  components.host?.isEmpty == false else {
                throw SharedContentHandoffError.unsupportedURL
            }
        }
    }

    private static func containsDisallowedControl(
        in value: String,
        allowsTextLayout: Bool
    ) -> Bool {
        value.unicodeScalars.contains { scalar in
            if scalar.properties.generalCategory == .control {
                if allowsTextLayout, scalar == "\n" || scalar == "\r" || scalar == "\t" {
                    return false
                }
                return true
            }
            // Reject bidirectional override/embedding/isolate controls (Trojan Source),
            // while allowing ordinary format scalars like ZWJ (U+200D), ZWNJ (U+200C),
            // LRM/RLM (U+200E/U+200F), and soft hyphens (U+00AD).
            switch scalar.value {
            case 0x061C, 0x202A...0x202E, 0x2066...0x2069:
                return true
            default:
                return false
            }
        }
    }
}

enum SharedContentShareExtractor {
    nonisolated static func extractWebURL(fromLoadedItem item: (any NSSecureCoding)?) -> URL? {
        let raw: URL?
        if let url = item as? URL {
            raw = url
        } else if let nsurl = item as? NSURL {
            raw = nsurl as URL
        } else if let string = item as? String {
            raw = SharedContentPayload.standaloneWebURL(from: string)
        } else if let nsString = item as? NSString {
            raw = SharedContentPayload.standaloneWebURL(from: nsString as String)
        } else if let data = item as? Data {
            if let string = String(data: data, encoding: .utf8),
               let parsed = SharedContentPayload.standaloneWebURL(from: string) {
                raw = parsed
            } else if let nsurl = try? NSURL.object(
                withItemProviderData: data,
                typeIdentifier: UTType.url.identifier
            ) {
                raw = nsurl as URL
            } else if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String],
                      let first = plist.first {
                raw = SharedContentPayload.standaloneWebURL(from: first)
            } else {
                raw = nil
            }
        } else {
            raw = nil
        }
        guard let candidate = raw,
              let scheme = candidate.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              candidate.host?.isEmpty == false else {
            return nil
        }
        return candidate
    }

#if os(iOS)
    nonisolated static func extractPlainText(fromLoadedItem item: (any NSSecureCoding)?) -> String? {
        if let string = item as? String {
            return string
        }
        if let nsString = item as? NSString {
            return nsString as String
        }
        if let data = item as? Data {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }
#endif

    /// Iterates sequentially across all matching URL attachments so an unshareable `file://`
    /// attachment never causes early `nil` return when a valid `https://` attachment follows.
    @MainActor
    static func loadFirstWebURL(from providers: [NSItemProvider]) async -> URL? {
        let identifiers = [UTType.url.identifier, "public.url"]
        for provider in providers {
            if let identifier = identifiers.first(where: { provider.hasItemConformingToTypeIdentifier($0) }) {
                let loaded: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: identifier, options: nil) { item, _ in
                        continuation.resume(returning: extractWebURL(fromLoadedItem: item))
                    }
                }
                if let loaded {
                    return loaded
                }
            }
            if provider.canLoadObject(ofClass: NSURL.self) {
                let loaded: URL? = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: NSURL.self) { object, _ in
                        continuation.resume(returning: extractWebURL(fromLoadedItem: object as? NSURL))
                    }
                }
                if let loaded {
                    return loaded
                }
            }
        }
        return nil
    }

#if os(iOS)
    @MainActor
    static func loadFirstPlainText(from providers: [NSItemProvider]) async -> String? {
        let identifier = UTType.plainText.identifier
        for provider in providers where provider.hasItemConformingToTypeIdentifier(identifier) {
            let loaded: String? = await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: identifier, options: nil) { item, _ in
                    continuation.resume(returning: extractPlainText(fromLoadedItem: item))
                }
            }
            if let loaded, !loaded.isEmpty {
                return loaded
            }
        }
        return nil
    }
#endif
}

enum SharedContentHandoffError: Error, Equatable {
    case unsupportedVersion
    case emptyContent
    case contentTooLarge
    case titleTooLarge
    case invalidCharacters
    case expired
    case unsupportedURL
    case envelopeTooLarge
    case encodingFailed
}

protocol SharedContentKeyStore: Sendable {
    func loadKey() -> SymmetricKey?
    @discardableResult
    func saveKey(_ key: SymmetricKey) -> Bool
    func deleteKey()
}

final class InMemorySharedContentKeyStore: SharedContentKeyStore, @unchecked Sendable {
    private final class ScopedKeyRegistry: @unchecked Sendable {
        static let shared = ScopedKeyRegistry()
        private let lock = NSLock()
        private var keysByScope: [String: Data] = [:]

        func load(for scope: String) -> SymmetricKey? {
            lock.withLock {
                guard let data = keysByScope[scope], data.count == 32 else { return nil }
                return SymmetricKey(data: data)
            }
        }

        func save(_ raw: Data, for scope: String) {
            lock.withLock {
                if var old = keysByScope[scope] {
                    SharedContentStore.zeroizeData(&old)
                }
                keysByScope[scope] = raw
            }
        }

        func delete(for scope: String) {
            lock.withLock {
                if var existing = keysByScope.removeValue(forKey: scope) {
                    SharedContentStore.zeroizeData(&existing)
                }
            }
        }
    }

    private let scope: String

    init(scope: String = UUID().uuidString) {
        self.scope = scope
    }

    func loadKey() -> SymmetricKey? {
        ScopedKeyRegistry.shared.load(for: scope)
    }

    @discardableResult
    func saveKey(_ key: SymmetricKey) -> Bool {
        let raw = key.withUnsafeBytes { Data($0) }
        guard raw.count == 32 else { return false }
        ScopedKeyRegistry.shared.save(raw, for: scope)
        return true
    }

    func deleteKey() {
        ScopedKeyRegistry.shared.delete(for: scope)
    }
}

/// Shared Keychain key store used across the main app and `bitchatShareExtension`.
/// The key lives in its own Keychain group (`SHARE_KEYCHAIN_GROUP`), so the share
/// extension holds no other group. Debug test runners without entitlements use
/// an in-memory key.
final class SystemSharedContentKeyStore: SharedContentKeyStore, @unchecked Sendable {
    typealias KeychainWrite = (_ match: [String: Any], _ attributes: [String: Any]) -> OSStatus

    private static let defaultMainBundleID = "chat.bitchat"
    private static let accountName = "envelopeSealingKeyV2"

    private let fallback: InMemorySharedContentKeyStore
    private let forceInMemory: Bool
    private let writeItem: KeychainWrite

    init(
        scopeID: String,
        forceInMemory: Bool? = nil,
        writeItem: @escaping KeychainWrite = SystemSharedContentKeyStore.updateOrAddItem
    ) {
        self.fallback = InMemorySharedContentKeyStore(scope: scopeID)
        self.writeItem = writeItem
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        let isTestProcess = env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
            || Bundle.main.bundlePath.hasSuffix(".xctest")
            || ProcessInfo.processInfo.processName.contains("swiftpm-testing-helper")
        self.forceInMemory = forceInMemory ?? isTestProcess
        #else
        self.forceInMemory = forceInMemory ?? false
        #endif
    }

    static func updateOrAddItem(match: [String: Any], attributes: [String: Any]) -> OSStatus {
        let status = SecItemUpdate(match as CFDictionary, attributes as CFDictionary)
        guard status == errSecItemNotFound else { return status }
        let addQuery = match.merging(attributes) { _, new in new }
        return SecItemAdd(addQuery as CFDictionary, nil)
    }

    private static func resolveMainBundleID() -> String {
        guard let raw = Bundle.main.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.contains("$(") else {
            return defaultMainBundleID
        }
        if raw.hasSuffix(".ShareExtension"), let dot = raw.lastIndex(of: ".") {
            let parent = String(raw[..<dot])
            if !parent.isEmpty { return parent }
        }
        return raw
    }

    /// `<TeamID>.<SHARE_KEYCHAIN_GROUP>`, from the `DevelopmentTeamID` and
    /// `ShareKeychainGroup` Info.plist keys, or `<main bundle ID>.share` when
    /// the group key is missing. The push group is not used here: it holds the
    /// account Nostr key.
    static func resolvedAccessGroup(
        mainBundleID: String,
        appIdentifierPrefix: String? = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
        developmentTeamID: String? = Bundle.main.object(forInfoDictionaryKey: "DevelopmentTeamID") as? String,
        shareKeychainGroup: String? = Bundle.main.object(forInfoDictionaryKey: "ShareKeychainGroup") as? String
    ) -> String? {
        let prefix: String? = {
            if let raw = appIdentifierPrefix?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty,
               !raw.contains("$(") {
                return raw.hasSuffix(".") ? raw : "\(raw)."
            }
            if let team = developmentTeamID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !team.isEmpty,
               !team.contains("$("),
               team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                return "\(team)."
            }
            return nil
        }()
        guard let prefix else { return nil }
        return "\(prefix)\(shareGroupName(mainBundleID: mainBundleID, shareKeychainGroup: shareKeychainGroup))"
    }

    /// The share group without its prefix: `SHARE_KEYCHAIN_GROUP`, or
    /// `<main bundle ID>.share` when the Info.plist key is missing.
    static func shareGroupName(
        mainBundleID: String,
        shareKeychainGroup: String? = Bundle.main.object(forInfoDictionaryKey: "ShareKeychainGroup") as? String
    ) -> String {
        if let rawGroup = shareKeychainGroup?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawGroup.isEmpty,
           !rawGroup.contains("$(") {
            return rawGroup
        }
        return "\(mainBundleID).share"
    }

    /// Picks the group to read the key from when the expected group has none.
    /// The share group comes first, with any signed prefix: a key that an
    /// older extension wrote to the push group can belong to an older share.
    static func preferredKeyGroup(among groups: [String], shareGroupName: String) -> String? {
        groups.first { $0 == shareGroupName || $0.hasSuffix(".\(shareGroupName)") } ?? groups.first
    }

    /// The access groups of all stored keys for `service`, as the Keychain
    /// reports them (with the real signed prefix).
    private static func storedKeyGroups(service: String) -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountName,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else {
            return []
        }
        return items.compactMap { $0[kSecAttrAccessGroup as String] as? String }
    }

    func loadKey() -> SymmetricKey? {
        if forceInMemory {
            return fallback.loadKey()
        }
        let mainID = Self.resolveMainBundleID()
        let candidates = Array(Set([mainID, Self.defaultMainBundleID])).sorted()
        for bundleID in candidates {
            let service = "\(bundleID).sharedContent"
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: Self.accountName,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            if let group = Self.resolvedAccessGroup(mainBundleID: bundleID) {
                query[kSecAttrAccessGroup as String] = group
            }
            var result: AnyObject?
            var status = SecItemCopyMatching(query as CFDictionary, &result)
            // The expected group fails when the signed prefix is not
            // `DEVELOPMENT_TEAM`, or when an older extension wrote the key to
            // the push group. Read from a group that holds a key, the share
            // group first, so a stale push-group key never hides a newer one.
            if (status == errSecMissingEntitlement || status == errSecItemNotFound),
               query[kSecAttrAccessGroup as String] != nil {
                query.removeValue(forKey: kSecAttrAccessGroup as String)
                if let storedGroup = Self.preferredKeyGroup(
                    among: Self.storedKeyGroups(service: service),
                    shareGroupName: Self.shareGroupName(mainBundleID: bundleID)
                ) {
                    query[kSecAttrAccessGroup as String] = storedGroup
                }
                status = SecItemCopyMatching(query as CFDictionary, &result)
            }
            if status == errSecSuccess, let data = result as? Data, data.count == 32 {
                return SymmetricKey(data: data)
            }
            if status == errSecMissingEntitlement {
                return nil
            }
        }
        return nil
    }

    @discardableResult
    func saveKey(_ key: SymmetricKey) -> Bool {
        if forceInMemory {
            return fallback.saveKey(key)
        }
        var keyData = key.withUnsafeBytes { Data($0) }
        defer { SharedContentStore.zeroizeData(&keyData) }
        guard keyData.count == 32 else { return false }

        let mainID = Self.resolveMainBundleID()
        let service = "\(mainID).sharedContent"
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
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = writeItem(matchQuery, attrs)
        if status == errSecMissingEntitlement, matchQuery[kSecAttrAccessGroup as String] != nil {
            matchQuery.removeValue(forKey: kSecAttrAccessGroup as String)
            status = writeItem(matchQuery, attrs)
        }
        // A key kept only in this process's memory cannot be read by the app,
        // which would then drop the share without a message. Failing here
        // lets the extension show the save error instead.
        return status == errSecSuccess
    }

    func deleteKey() {
        fallback.deleteKey()
        guard !forceInMemory else { return }
        let mainID = Self.resolveMainBundleID()
        for bundleID in Set([mainID, Self.defaultMainBundleID]) {
            let service = "\(bundleID).sharedContent"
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

/// Durable, single-item ChaCha20-Poly1305-sealed app-group storage used by both the extension and app.
final class SharedContentStore {
    static let storageKey = "sharedContentEnvelopeV1"
    static let ephemeralPrivacyModeKey = "sharedContent.ephemeralPrivacyMode"
    private static let pushPersistHistoryKey = "pushExt.persistPrivateHistory"
    private static let envelopeAAD = Data("bitchat-shared-content-v2".utf8)

    private static let legacyKeys = [
        "sharedContent",
        "sharedContentType",
        "sharedContentDate"
    ]

    private let defaults: UserDefaults
    private let keyStore: SharedContentKeyStore
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(defaults: UserDefaults, keyStore: SharedContentKeyStore? = nil) {
        self.defaults = defaults
        let scopeID = "defaults:\(UInt(bitPattern: ObjectIdentifier(defaults)))"
        self.keyStore = keyStore ?? SystemSharedContentKeyStore(scopeID: scopeID)
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
    }

    var isEphemeralPrivacyModeActive: Bool {
        if defaults.bool(forKey: Self.ephemeralPrivacyModeKey) {
            return true
        }
        if let persistHistory = defaults.object(forKey: Self.pushPersistHistoryKey) as? Bool,
           !persistHistory {
            return true
        }
        return false
    }

    var effectiveRetentionSeconds: TimeInterval {
        isEphemeralPrivacyModeActive
            ? SharedContentPayload.ephemeralRetentionSeconds
            : SharedContentPayload.retentionSeconds
    }

    /// Mirrors Stealth / RAM-only history settings into the App Group container;
    /// immediately shreds any previously staged share when ephemeral mode activates.
    func setEphemeralPrivacyMode(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.ephemeralPrivacyModeKey)
        if enabled {
            discardAll()
        }
    }

    /// Replaces any older pending share with a validated, ChaCha20-Poly1305-sealed envelope.
    func stage(_ payload: SharedContentPayload, now: Date = Date()) throws {
        try payload.validate(now: now, maxAgeSeconds: effectiveRetentionSeconds)
        guard var plaintext = try? encoder.encode(payload) else {
            throw SharedContentHandoffError.encodingFailed
        }
        defer { Self.zeroizeData(&plaintext) }

        let key = SymmetricKey(size: .bits256)
        guard let sealed = try? ChaChaPoly.seal(
            plaintext,
            using: key,
            authenticating: Self.envelopeAAD
        ) else {
            throw SharedContentHandoffError.encodingFailed
        }
        let combined = sealed.combined
        guard combined.count <= SharedContentPayload.maxEnvelopeBytes else {
            throw SharedContentHandoffError.envelopeTooLarge
        }
        guard keyStore.saveKey(key) else {
            throw SharedContentHandoffError.encodingFailed
        }

        defaults.set(combined, forKey: Self.storageKey)
        clearLegacyKeys()
    }

    /// Reads the pending share without consuming it. Invalid, unauthenticated,
    /// and expired data (plus its sealing key) is removed immediately.
    func pending(now: Date = Date()) -> SharedContentPayload? {
        clearLegacyKeys()

        guard let combined = defaults.data(forKey: Self.storageKey) else { return nil }
        guard let payload = openStoredPayload(combined) else {
            purgeStoredEnvelopeAndKey()
            return nil
        }

        do {
            try payload.validate(now: now, maxAgeSeconds: effectiveRetentionSeconds)
            return payload
        } catch {
            purgeStoredEnvelopeAndKey()
            return nil
        }
    }

    /// Consumes only the envelope the user actually reviewed and deletes both
    /// the ciphertext and its Keychain sealing key.
    func consume(id: UUID, now: Date = Date()) -> SharedContentPayload? {
        guard let payload = pending(now: now), payload.id == id else { return nil }
        purgeStoredEnvelopeAndKey()
        return payload
    }

    /// Explicit cancellation has the same identity guard as consumption so it
    /// can never discard a newer share that arrived while a prompt was open.
    func discard(id: UUID) {
        guard let combined = defaults.data(forKey: Self.storageKey) else { return }
        guard let payload = openStoredPayload(combined) else {
            purgeStoredEnvelopeAndKey()
            return
        }
        guard payload.id == id else { return }
        purgeStoredEnvelopeAndKey()
    }

    func discardAll() {
        purgeStoredEnvelopeAndKey()
        clearLegacyKeys()
    }

    private func openStoredPayload(_ combined: Data) -> SharedContentPayload? {
        guard combined.count <= SharedContentPayload.maxEnvelopeBytes,
              let key = keyStore.loadKey(),
              let box = try? ChaChaPoly.SealedBox(combined: combined),
              var plaintext = try? ChaChaPoly.open(
                  box,
                  using: key,
                  authenticating: Self.envelopeAAD
              ) else {
            return nil
        }
        defer { Self.zeroizeData(&plaintext) }
        return try? decoder.decode(SharedContentPayload.self, from: plaintext)
    }

    private func purgeStoredEnvelopeAndKey() {
        defaults.removeObject(forKey: Self.storageKey)
        keyStore.deleteKey()
    }

    private func clearLegacyKeys() {
        for key in Self.legacyKeys {
            defaults.removeObject(forKey: key)
        }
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
