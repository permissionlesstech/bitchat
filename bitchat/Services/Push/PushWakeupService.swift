//
// PushWakeupService.swift
// bitchat
//
// Privacy-preserving, zero-knowledge background push wake-ups for Everyday Mode:
// - Strictly opt-in and hard-disabled in Stealth Mode (entering Stealth Mode or
//   triggering a panic wipe immediately unregisters and deletes all push tokens).
// - Stores APNs device tokens only in the Keychain (primary service, covered by
//   `deleteAllKeychainData()`).
// - Registers with a user-configured / self-hostable push relay gateway over
//   Tor-routed `TorURLSession`, sending only the APNs token, platform, and a
//   daily-rotating blinded wake tag (or kind-1059 recipient pubkey filter) —
//   never private keys, contacts, or message plaintext.
// - Handles silent APNs pushes (`content-available: 1`) and `BGAppRefreshTask`
//   by briefly waking Nostr DM relays, decrypting incoming envelopes locally,
//   posting redacted/configured local notifications, flushing encrypted history,
//   and returning to dormancy.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Combine
import CryptoKit
import Foundation
import Security
import Tor
#if os(iOS)
import UIKit
#endif

enum PushWakeupRegistrationState: Equatable, Sendable {
    case disabled
    case awaitingToken
    case registering
    case registered(gatewayHost: String, updatedAt: Date)
    case failed(String)
}

enum PushWakeupFetchOutcome: Equatable, Sendable {
    case newData
    case noData
    case failed
}

enum PushWakeupSettings {
    static let enabledKey = "bitchat.pushWakeup.enabled"
    static let gatewayURLKey = "bitchat.pushWakeup.gatewayURL"
    static let registeredGatewayURLKey = "bitchat.pushWakeup.registeredGatewayURL"
    static let lastSyncedAtKey = "bitchat.pushWakeup.lastSyncedAt"
    static let defaultGatewayURL = "https://bitchat-push.fly.dev"
    /// Refresh active registrations every 7 days so they never hit the gateway's 30-day inactivity TTL.
    static let registrationRefreshInterval: TimeInterval = 7 * 24 * 60 * 60
    /// APNs only accepts pushes signed with the app publisher's `.p8` key, so
    /// Release / App Store builds pin to Permissionless Tech's default gateway;
    /// Debug builds retain custom URL overrides for local/staging development.
    static var allowsCustomGatewayURL: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }
    #if os(iOS)
    static let bgRefreshTaskIdentifier = "chat.bitchat.refresh"
    #endif

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        guard PrivacyModeSettings.currentMode(in: defaults) != .stealth else { return false }
        return defaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled && PrivacyModeSettings.currentMode(in: defaults) != .stealth, forKey: enabledKey)
    }

    static func gatewayURL(in defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: gatewayURLKey) ?? ""
    }

    static func registeredGatewayURL(in defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: registeredGatewayURLKey) ?? ""
    }

    static func setRegisteredGatewayURL(_ url: String, in defaults: UserDefaults = .standard) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: registeredGatewayURLKey)
        } else {
            defaults.set(trimmed, forKey: registeredGatewayURLKey)
        }
    }

    static func lastSyncedAt(in defaults: UserDefaults = .standard) -> Date? {
        guard defaults.object(forKey: lastSyncedAtKey) != nil else { return nil }
        let ts = defaults.double(forKey: lastSyncedAtKey)
        return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
    }

    static func setLastSyncedAt(_ date: Date?, in defaults: UserDefaults = .standard) {
        if let date {
            defaults.set(date.timeIntervalSince1970, forKey: lastSyncedAtKey)
        } else {
            defaults.removeObject(forKey: lastSyncedAtKey)
        }
    }

    /// Returns the effective push gateway URL: pinned to Permissionless Tech's
    /// default gateway (`https://bitchat-push.fly.dev`) in Release builds, and
    /// user-overridable in Debug builds.
    static func effectiveGatewayURL(
        in defaults: UserDefaults = .standard,
        allowCustom: Bool = allowsCustomGatewayURL
    ) -> String {
        guard allowCustom else { return defaultGatewayURL }
        let saved = gatewayURL(in: defaults).trimmingCharacters(in: .whitespacesAndNewlines)
        return saved.isEmpty ? defaultGatewayURL : saved
    }

    static func setGatewayURL(_ url: String, in defaults: UserDefaults = .standard) {
        defaults.set(url.trimmingCharacters(in: .whitespacesAndNewlines), forKey: gatewayURLKey)
    }

    static func reset(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: enabledKey)
        defaults.removeObject(forKey: gatewayURLKey)
        defaults.removeObject(forKey: registeredGatewayURLKey)
        defaults.removeObject(forKey: lastSyncedAtKey)
    }
}

struct PushAuthenticatedHandoff: Codable, Equatable, Sendable {
    let id: String
    let recipientPubkeyHex: String
    let senderPubkeyHex: String
    let peerID: String?
    let rumorID: String?
    let rumorTimestamp: Int?
    let decryptedContent: String?
    let storedAt: Int
}

/// Bridges minimal decryption material and display preferences between the main app
/// and `bitchatNotificationServiceExtension` via the shared App Group and shared
/// Keychain access group (`$(AppIdentifierPrefix)chat.bitchat.push`).
///
/// Only populated when opt-in push wake-ups are enabled in Everyday Mode, and wiped
/// immediately when push is disabled, Stealth Mode activates, or Panic Wipe runs.
enum PushNotificationExtensionBridge {
    static let appGroupSuiteName = "group.\(BitchatApp.bundleID)"
    #if os(iOS)
    static let keychainService = "\(BitchatApp.bundleID).pushExt"
    static let keychainAccount = "nostrPrivateKey"
    static let keychainAccessGroupSuffix = "\(BitchatApp.bundleID).push"
    #endif

    static let hidePreviewsKey = "pushExt.hideMessagePreviews"
    static let persistHistoryKey = "pushExt.persistPrivateHistory"
    static let peerNamesKey = "pushExt.peerNames"
    static let peerIDsKey = "pushExt.peerIDs"
    static let blockedPubkeysKey = "pushExt.blockedPubkeys"
    static let mutedPubkeysKey = "pushExt.mutedPubkeys"
    static let deliveredEventIDsKey = "pushExt.deliveredEventIDs"
    static let seenEventIDsKey = "pushExt.seenEventIDs"
    static let pendingHandoffsKey = "pushExt.pendingHandoffs"
    private static let handoffTTLSeconds = 24 * 60 * 60
    private static let maxSeenEventIDs = 256

    private static var sharedDefaults: UserDefaults? {
        #if DEBUG
        if TestEnvironment.isRunningTests { return nil }
        #endif
        return UserDefaults(suiteName: appGroupSuiteName)
    }

    #if os(iOS)
    private static var resolvedKeychainAccessGroup: String? {
        // Use Team ID prefix when available (matches $(AppIdentifierPrefix)chat.bitchat.push).
        if let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String, !prefix.isEmpty {
            return "\(prefix)\(keychainAccessGroupSuffix)"
        }
        return nil
    }
    #endif

    static func sync(
        nostrPrivateKey: Data,
        hideMessagePreviews: Bool = NotificationPrivacySettings.hideMessagePreviews,
        persistPrivateHistory: Bool = PrivacyModeSettings.persistPrivateHistory,
        peerNames: [String: String]? = nil,
        peerIDs: [String: String]? = nil,
        blockedPubkeys: [String]? = nil,
        mutedPubkeys: [String]? = nil,
        in defaults: UserDefaults? = nil
    ) {
        if defaults == nil {
            #if DEBUG
            if TestEnvironment.isRunningTests { return }
            #endif
            savePrivateKeyToSharedKeychain(nostrPrivateKey)
        }
        guard let store = defaults ?? sharedDefaults else { return }
        store.set(hideMessagePreviews, forKey: hidePreviewsKey)
        store.set(persistPrivateHistory, forKey: persistHistoryKey)
        if !persistPrivateHistory {
            pruneContentBearingHandoffs(in: store, nostrPrivateKey: nostrPrivateKey)
        }
        if let peerNames {
            store.set(peerNames, forKey: peerNamesKey)
        }
        if let peerIDs {
            store.set(peerIDs, forKey: peerIDsKey)
        }
        if let blockedPubkeys {
            store.set(blockedPubkeys, forKey: blockedPubkeysKey)
        }
        if let mutedPubkeys {
            store.set(mutedPubkeys, forKey: mutedPubkeysKey)
        }
    }

    private static func pruneContentBearingHandoffs(in store: UserDefaults, nostrPrivateKey: Data) {
        guard let raw = store.data(forKey: pendingHandoffsKey) else { return }
        guard nostrPrivateKey.count == 32,
              let box = try? ChaChaPoly.SealedBox(combined: raw),
              let plaintext = try? ChaChaPoly.open(
                  box,
                  using: handoffSealingKey(nostrPrivateKey: nostrPrivateKey)
              ),
              let handoffs = try? JSONDecoder().decode([PushAuthenticatedHandoff].self, from: plaintext) else {
            store.removeObject(forKey: pendingHandoffsKey)
            return
        }
        guard handoffs.contains(where: { $0.decryptedContent != nil }) else {
            // Preserve metadata-only handoffs so cold-launch notification taps still route in RAM-only mode.
            return
        }
        let metadataOnly = handoffs.filter { $0.decryptedContent == nil }
        if metadataOnly.isEmpty {
            store.removeObject(forKey: pendingHandoffsKey)
        } else if let resealed = sealAuthenticatedHandoffs(metadataOnly, nostrPrivateKey: nostrPrivateKey) {
            store.set(resealed, forKey: pendingHandoffsKey)
        } else {
            store.removeObject(forKey: pendingHandoffsKey)
        }
    }

    static func syncHideMessagePreviews(_ hide: Bool) {
        sharedDefaults?.set(hide, forKey: hidePreviewsKey)
    }

    static func syncPersistPrivateHistory(_ persist: Bool, in defaults: UserDefaults? = nil) {
        guard let store = defaults ?? sharedDefaults else { return }
        store.set(persist, forKey: persistHistoryKey)
        if !persist {
            store.removeObject(forKey: pendingHandoffsKey)
        }
    }

    static func clearAll(in defaults: UserDefaults? = nil) {
        if defaults == nil {
            #if DEBUG
            if TestEnvironment.isRunningTests { return }
            #endif
            deletePrivateKeyFromSharedKeychain()
        }
        guard let store = defaults ?? sharedDefaults else { return }
        store.removeObject(forKey: hidePreviewsKey)
        store.removeObject(forKey: persistHistoryKey)
        store.removeObject(forKey: peerNamesKey)
        store.removeObject(forKey: peerIDsKey)
        store.removeObject(forKey: blockedPubkeysKey)
        store.removeObject(forKey: mutedPubkeysKey)
        store.removeObject(forKey: deliveredEventIDsKey)
        store.removeObject(forKey: seenEventIDsKey)
        store.removeObject(forKey: pendingHandoffsKey)
    }

    /// Derives the ChaCha20-Poly1305 sealing key for `pendingHandoffs` from the
    /// user's 32-byte Nostr private key (matching `NotificationService`).
    static func handoffSealingKey(nostrPrivateKey: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: nostrPrivateKey),
            salt: Data("bitchat-push-handoff-v1".utf8),
            info: Data("pending-handoffs".utf8),
            outputByteCount: 32
        )
    }

    /// Seals an array of authenticated handoffs with ChaCha20-Poly1305 so no
    /// decrypted DM content ever lands unencrypted in App Group `UserDefaults`.
    static func sealAuthenticatedHandoffs(
        _ handoffs: [PushAuthenticatedHandoff],
        nostrPrivateKey: Data
    ) -> Data? {
        guard nostrPrivateKey.count == 32,
              let encoded = try? JSONEncoder().encode(handoffs),
              let sealed = try? ChaChaPoly.seal(
                  encoded,
                  using: handoffSealingKey(nostrPrivateKey: nostrPrivateKey)
              ) else {
            return nil
        }
        return sealed.combined
    }

    /// Consumes a one-time ChaCha20-Poly1305-sealed authenticated push handoff
    /// stored by `bitchatNotificationServiceExtension` inside the app-owned App
    /// Group container after verifying the kind-13 Seal's Schnorr signature.
    static func consumeAuthenticatedHandoff(
        id: String,
        expectedRecipientPubkeyHex: String,
        nostrPrivateKey: Data,
        now: Date = Date(),
        in defaults: UserDefaults? = nil
    ) -> PushAuthenticatedHandoff? {
        let normalizedRecipient = expectedRecipientPubkeyHex.lowercased()
        guard !id.isEmpty,
              normalizedRecipient.count == 64,
              nostrPrivateKey.count == 32,
              let store = defaults ?? sharedDefaults,
              let raw = store.data(forKey: pendingHandoffsKey) else {
            return nil
        }

        let sealingKey = handoffSealingKey(nostrPrivateKey: nostrPrivateKey)
        guard let box = try? ChaChaPoly.SealedBox(combined: raw),
              let plaintext = try? ChaChaPoly.open(box, using: sealingKey),
              var handoffs = try? JSONDecoder().decode([PushAuthenticatedHandoff].self, from: plaintext) else {
            return nil
        }

        let nowSeconds = Int(now.timeIntervalSince1970)
        let originalCount = handoffs.count
        handoffs.removeAll { entry in
            let age = nowSeconds - entry.storedAt
            return age > handoffTTLSeconds || age < -900
        }

        var matched: PushAuthenticatedHandoff?
        if let idx = handoffs.firstIndex(where: { $0.id == id }) {
            let candidate = handoffs.remove(at: idx)
            if candidate.recipientPubkeyHex.lowercased() == normalizedRecipient,
               candidate.senderPubkeyHex.count == 64 {
                matched = candidate
            }
        }

        if matched != nil || handoffs.count != originalCount {
            if handoffs.isEmpty {
                store.removeObject(forKey: pendingHandoffsKey)
            } else if let sealed = sealAuthenticatedHandoffs(handoffs, nostrPrivateKey: nostrPrivateKey) {
                store.set(sealed, forKey: pendingHandoffsKey)
            }
        }
        return matched
    }

    /// Returns `true` (and consumes all matching markers) if
    /// `bitchatNotificationServiceExtension` already decrypted and displayed a
    /// notification for any of the given IDs (outer gift-wrap ID, rumor ID, or
    /// embedded BitChat message ID).
    static func consumeDeliveredEventIDs(_ eventIDs: [String], in defaults: UserDefaults? = nil) -> Bool {
        let candidates = Set(eventIDs.filter { !$0.isEmpty })
        guard !candidates.isEmpty, let store = defaults ?? sharedDefaults else { return false }
        var ids = store.stringArray(forKey: deliveredEventIDsKey) ?? []
        let originalCount = ids.count
        ids.removeAll { candidates.contains($0) }
        guard ids.count != originalCount else { return false }
        store.set(ids, forKey: deliveredEventIDsKey)
        return true
    }

    /// Records event/message IDs already processed by the main app into the shared
    /// App Group ring buffer so `bitchatNotificationServiceExtension` suppresses
    /// duplicate alerts if a relay/gateway delivers the same DM late.
    static func recordSeenEventIDs(_ eventIDs: [String], in defaults: UserDefaults? = nil) {
        let nonEmpty = eventIDs.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        if defaults == nil {
            guard PushWakeupSettings.isEnabled() else { return }
        }
        guard let store = defaults ?? sharedDefaults else { return }
        var seen = store.stringArray(forKey: seenEventIDsKey) ?? []
        var mutated = false
        for id in nonEmpty where !seen.contains(id) {
            seen.append(id)
            mutated = true
        }
        guard mutated else { return }
        if seen.count > maxSeenEventIDs {
            seen.removeFirst(seen.count - maxSeenEventIDs)
        }
        store.set(seen, forKey: seenEventIDsKey)
    }

    private static func savePrivateKeyToSharedKeychain(_ keyData: Data) {
        guard keyData.count == 32 else { return }
        #if os(iOS)
        var matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        if let group = resolvedKeychainAccessGroup {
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
        // If explicit access group returned -34018 on an unsigned/simulator build, retry without access group.
        if status == errSecMissingEntitlement, matchQuery[kSecAttrAccessGroup as String] != nil {
            SecureLogger.warning("PushExtBridge: shared Keychain access group returned -34018, retrying default group", category: .push)
            matchQuery.removeValue(forKey: kSecAttrAccessGroup as String)
            status = SecItemUpdate(matchQuery as CFDictionary, attrs as CFDictionary)
            if status == errSecItemNotFound {
                var addQuery = matchQuery
                addQuery[kSecValueData as String] = keyData
                addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(addQuery as CFDictionary, nil)
            }
        }
        SecureLogger.info("PushExtBridge: synced Nostr key to shared Keychain (status=\(status), group=\(resolvedKeychainAccessGroup ?? "default"))", category: .push)
        #endif
    }

    private static func deletePrivateKeyFromSharedKeychain() {
        #if os(iOS)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        if let group = resolvedKeychainAccessGroup {
            query[kSecAttrAccessGroup as String] = group
            _ = SecItemDelete(query as CFDictionary)
            query.removeValue(forKey: kSecAttrAccessGroup as String)
        }
        _ = SecItemDelete(query as CFDictionary)
        #endif
    }
}

@MainActor
final class PushWakeupService: ObservableObject {
    static let shared = PushWakeupService()

    private static let apnsTokenKeychainAccount = "apnsDeviceToken"
    nonisolated private static let maxResponseBytes = 32 * 1024

    struct PanicRevocationPlan: Sendable {
        let request: URLRequest
        let torEnabled: Bool
    }

    struct Dependencies: Sendable {
        var isNetworkActivationAllowed: @Sendable () async -> Bool
        var isTorEnabled: @Sendable () -> Bool
        var awaitTorReady: @Sendable () async -> Bool
        var awaitTorReadyForPanic: @Sendable () async -> Bool
        var isStealthMode: @Sendable () -> Bool
        var performRequest: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
        var performPanicRevocationRequest: (@Sendable (URLRequest, Bool) async throws -> (Data, HTTPURLResponse))?
        var currentNostrIdentity: @Sendable () -> NostrIdentity?
        var requestSystemPushRegistration: @MainActor @Sendable () -> Void
        var unregisterSystemPushRegistration: @MainActor @Sendable () -> Void
        var now: @Sendable () -> Date

        init(
            isNetworkActivationAllowed: @escaping @Sendable () async -> Bool,
            isTorEnabled: @escaping @Sendable () -> Bool,
            awaitTorReady: @escaping @Sendable () async -> Bool,
            awaitTorReadyForPanic: (@Sendable () async -> Bool)? = nil,
            isStealthMode: @escaping @Sendable () -> Bool,
            performRequest: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse),
            performPanicRevocationRequest: (@Sendable (URLRequest, Bool) async throws -> (Data, HTTPURLResponse))? = nil,
            currentNostrIdentity: @escaping @Sendable () -> NostrIdentity?,
            requestSystemPushRegistration: @escaping @MainActor @Sendable () -> Void,
            unregisterSystemPushRegistration: @escaping @MainActor @Sendable () -> Void = {},
            now: @escaping @Sendable () -> Date
        ) {
            self.isNetworkActivationAllowed = isNetworkActivationAllowed
            self.isTorEnabled = isTorEnabled
            self.awaitTorReady = awaitTorReady
            self.awaitTorReadyForPanic = awaitTorReadyForPanic ?? awaitTorReady
            self.isStealthMode = isStealthMode
            self.performRequest = performRequest
            self.performPanicRevocationRequest = performPanicRevocationRequest
            self.currentNostrIdentity = currentNostrIdentity
            self.requestSystemPushRegistration = requestSystemPushRegistration
            self.unregisterSystemPushRegistration = unregisterSystemPushRegistration
            self.now = now
        }

        static let live = Dependencies(
            isNetworkActivationAllowed: {
                await MainActor.run { NetworkActivationService.shared.activationAllowed }
            },
            isTorEnabled: {
                NetworkActivationService.persistedTorPreference()
            },
            awaitTorReady: {
                await TorManager.shared.awaitReady()
            },
            awaitTorReadyForPanic: {
                // Bounded check: if Tor is already ready, proceed immediately; if a
                // fresh post-panic Tor bootstrap is actively starting, allow up to 15s
                // so the pre-signed revocation transmits over a clean Tor circuit; if
                // Tor is stopped/not starting, return false immediately without pinning RAM.
                let isReadyOrStarting = await MainActor.run {
                    TorManager.shared.isReadyOrStarting
                }
                guard isReadyOrStarting else { return false }
                return await TorManager.shared.awaitReady(timeout: 15.0)
            },
            isStealthMode: {
                PrivacyModeSettings.mode == .stealth
            },
            performRequest: { request in
                let session = TorURLSession.shared.session(for: .push)
                return try await BoundedHTTPDataReader.fetchResponse(
                    request: request,
                    using: session,
                    maximumBytes: PushWakeupService.maxResponseBytes
                )
            },
            performPanicRevocationRequest: { request, torEnabled in
                let session: URLSession
                let shouldInvalidate: Bool
                if torEnabled {
                    // Strictly fail-closed over Tor; never fall back to clearnet.
                    session = TorURLSession.shared.session(for: .push)
                    shouldInvalidate = false
                } else {
                    // `NetworkActivationService.stopForPanic()` synchronously switches
                    // `TorURLSession.shared` back to Tor-only mode before `resetForPanic`
                    // runs, so use an ephemeral direct session when Tor was explicitly off.
                    let cfg = URLSessionConfiguration.ephemeral
                    cfg.timeoutIntervalForRequest = 15
                    session = URLSession(configuration: cfg)
                    shouldInvalidate = true
                }
                defer {
                    if shouldInvalidate {
                        session.finishTasksAndInvalidate()
                    }
                }
                return try await BoundedHTTPDataReader.fetchResponse(
                    request: request,
                    using: session,
                    maximumBytes: PushWakeupService.maxResponseBytes
                )
            },
            currentNostrIdentity: {
                try? NostrIdentityBridge.shared.getCurrentNostrIdentity()
            },
            requestSystemPushRegistration: {
                #if os(iOS)
                UIApplication.shared.registerForRemoteNotifications()
                #endif
            },
            unregisterSystemPushRegistration: {
                #if os(iOS)
                UIApplication.shared.unregisterForRemoteNotifications()
                #endif
            },
            now: { Date() }
        )
    }

    @Published private(set) var state: PushWakeupRegistrationState = .disabled
    @Published private(set) var hasDeviceToken: Bool = false
    @Published private(set) var lastWakeupAt: Date?

    private let keychain: KeychainManagerProtocol
    private let defaults: UserDefaults
    private let dependencies: Dependencies
    private var wipeGeneration: UInt64 = 0
    private var blockedUsersObserver: NSObjectProtocol?
    private var mutedChatsObserver: NSObjectProtocol?
    private var blockedNostrPubkeysProvider: (() -> Set<String>)?
    private var isFingerprintBlockedProvider: ((String) -> Bool)?
    private var nostrKeyMappingProvider: (@MainActor () -> [PeerID: String])?

    init(
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        defaults: UserDefaults = .standard,
        dependencies: Dependencies = .live
    ) {
        self.keychain = keychain
        self.defaults = defaults
        self.dependencies = dependencies
        self.hasDeviceToken = loadStoredDeviceTokenHex() != nil
        if !PushWakeupSettings.isEnabled(in: defaults) {
            self.state = .disabled
        } else {
            syncExtensionBridgeIfAvailable()
            if !hasDeviceToken {
                self.state = .awaitingToken
            }
        }
        if !TestEnvironment.isRunningTests {
            blockedUsersObserver = NotificationCenter.default.addObserver(
                forName: SecureIdentityStateManager.blockedUsersDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncExtensionBridgeIfAvailable()
                }
            }
            mutedChatsObserver = NotificationCenter.default.addObserver(
                forName: InboxMutedChats.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncExtensionBridgeIfAvailable()
                }
            }
        }
    }

    deinit {
        if let blockedUsersObserver {
            NotificationCenter.default.removeObserver(blockedUsersObserver)
        }
        if let mutedChatsObserver {
            NotificationCenter.default.removeObserver(mutedChatsObserver)
        }
    }

    // MARK: - Blinded Rotating Wake Tag

    /// Computes a daily-rotating blinded tag from the user's Nostr private key:
    /// `HMAC-SHA256(key: nostrPrivateKey, data: "bitchat-push-wake-v1:" || utcDay)`.
    /// Unlinkable across UTC days and unforgeable without the private key.
    nonisolated static func blindedWakeTag(
        nostrPrivateKey: Data,
        date: Date = Date()
    ) -> String {
        let dayBucket = Int(floor(date.timeIntervalSince1970 / 86_400))
        let msg = Data("bitchat-push-wake-v1:\(dayBucket)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: nostrPrivateKey))
        return Data(mac).hexEncodedString()
    }

    /// Creates a NIP-98 HTTP auth header (`Nostr <base64(signed kind 27235 event)>`)
    /// proving ownership of the Nostr pubkey and binding the request URL, method,
    /// and (when non-empty) SHA-256 payload hash.
    nonisolated static func makeNIP98AuthHeader(
        url: URL,
        method: String,
        body: Data? = nil,
        identity: NostrIdentity,
        now: Date = Date()
    ) throws -> String {
        var tags: [[String]] = [
            ["u", url.absoluteString],
            ["method", method.uppercased()]
        ]
        if let body, !body.isEmpty {
            let hashHex = Data(SHA256.hash(data: body)).hexEncodedString()
            tags.append(["payload", hashHex])
        }
        let event = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: now,
            kind: .httpAuth,
            tags: tags,
            content: ""
        )
        let signed = try event.sign(with: identity.schnorrSigningKey())
        let json = try signed.jsonString()
        return "Nostr " + Data(json.utf8).base64EncodedString()
    }

    // MARK: - APNs Token Lifecycle

    func updateDeviceToken(_ tokenData: Data) {
        guard !dependencies.isStealthMode() else { return }
        let hex = tokenData.hexEncodedString()
        guard !hex.isEmpty else { return }
        if keychain.saveIdentityKey(Data(hex.utf8), forKey: Self.apnsTokenKeychainAccount) {
            hasDeviceToken = true
            if PushWakeupSettings.isEnabled(in: defaults) {
                Task { await syncRegistrationWithGateway() }
            }
        }
    }

    #if os(iOS)
    func handleRegistrationFailure(_ error: Error) {
        state = .failed(error.localizedDescription)
    }
    #endif

    func configure(enabled: Bool, gatewayURL: String = PushWakeupSettings.defaultGatewayURL) async {
        let trimmed = gatewayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedURL: String
        if PushWakeupSettings.allowsCustomGatewayURL {
            resolvedURL = trimmed.isEmpty ? PushWakeupSettings.defaultGatewayURL : trimmed
        } else {
            resolvedURL = PushWakeupSettings.defaultGatewayURL
        }
        let normalizedNew = Self.normalizedGatewayURL(resolvedURL)
        let previousRegistered = PushWakeupSettings.registeredGatewayURL(in: defaults)
        let previousConfigured = PushWakeupSettings.gatewayURL(in: defaults)
        let unregisterTarget = !previousRegistered.isEmpty ? previousRegistered : previousConfigured

        if !enabled || dependencies.isStealthMode() {
            wipeGeneration &+= 1
            PushWakeupSettings.setEnabled(false, in: defaults)
            PushWakeupSettings.setLastSyncedAt(nil, in: defaults)
            PushNotificationExtensionBridge.clearAll()
            dependencies.unregisterSystemPushRegistration()
            if !unregisterTarget.isEmpty {
                await unregisterFromGateway(gatewayURL: unregisterTarget)
            }
            PushWakeupSettings.setRegisteredGatewayURL("", in: defaults)
            PushWakeupSettings.setGatewayURL(resolvedURL, in: defaults)
            state = .disabled
            return
        }

        // If switching away from an already-registered gateway, unregister the old
        // gateway first so it stops sending notifications and cannot duplicate alerts.
        if !previousRegistered.isEmpty,
           Self.normalizedGatewayURL(previousRegistered).lowercased() != normalizedNew.lowercased() {
            wipeGeneration &+= 1
            await unregisterFromGateway(gatewayURL: previousRegistered)
            PushWakeupSettings.setRegisteredGatewayURL("", in: defaults)
            PushWakeupSettings.setLastSyncedAt(nil, in: defaults)
        }

        PushWakeupSettings.setGatewayURL(resolvedURL, in: defaults)
        PushWakeupSettings.setEnabled(true, in: defaults)
        syncExtensionBridgeIfAvailable()
        // Always re-request OS-level APNs registration when enabling push so a
        // prior disable/unregister resumes remote delivery even if a cached token exists.
        dependencies.requestSystemPushRegistration()
        if loadStoredDeviceTokenHex() == nil {
            state = .awaitingToken
        } else {
            await syncRegistrationWithGateway()
        }
    }

    func handleStealthModeActivated() async {
        wipeGeneration &+= 1
        PushWakeupSettings.setEnabled(false, in: defaults)
        PushWakeupSettings.setLastSyncedAt(nil, in: defaults)
        PushNotificationExtensionBridge.clearAll()
        dependencies.unregisterSystemPushRegistration()
        let registered = PushWakeupSettings.registeredGatewayURL(in: defaults)
        let configured = PushWakeupSettings.gatewayURL(in: defaults)
        let target = !registered.isEmpty ? registered : configured
        if !target.isEmpty {
            await unregisterFromGateway(gatewayURL: target)
        }
        PushWakeupSettings.setRegisteredGatewayURL("", in: defaults)
        _ = keychain.deleteIdentityKey(forKey: Self.apnsTokenKeychainAccount)
        hasDeviceToken = false
        state = .disabled
    }

    func handleIdentityReplaced(previousIdentity: NostrIdentity?) async {
        wipeGeneration &+= 1
        let gen = wipeGeneration
        let currentIdentity = dependencies.currentNostrIdentity()
        let previousRegistered = PushWakeupSettings.registeredGatewayURL(in: defaults)
        let hadPushRegistration = !previousRegistered.isEmpty || PushWakeupSettings.isEnabled(in: defaults)
        let unregisterTarget = !previousRegistered.isEmpty
            ? previousRegistered
            : PushWakeupSettings.effectiveGatewayURL(in: defaults)

        if let previousIdentity,
           previousIdentity.publicKeyHex != currentIdentity?.publicKeyHex,
           hadPushRegistration,
           !unregisterTarget.isEmpty {
            await unregisterFromGateway(
                gatewayURL: unregisterTarget,
                identity: previousIdentity
            )
            if wipeGeneration == gen {
                PushWakeupSettings.setRegisteredGatewayURL("", in: defaults)
                PushWakeupSettings.setLastSyncedAt(nil, in: defaults)
            }
        }

        guard wipeGeneration == gen else { return }
        syncExtensionBridgeIfAvailable()
        if PushWakeupSettings.isEnabled(in: defaults) {
            await syncRegistrationWithGateway()
        }
    }

    /// Builds a pre-signed `/v1/unregister` HTTP request BEFORE panic wipe deletes
    /// the Nostr identity and APNs token from Keychain, holding no private key material.
    func preparePanicRevocation() -> PanicRevocationPlan? {
        let registered = PushWakeupSettings.registeredGatewayURL(in: defaults)
        guard !registered.isEmpty || PushWakeupSettings.isEnabled(in: defaults) else {
            return nil
        }
        guard let tokenHex = loadStoredDeviceTokenHex(),
              let identity = dependencies.currentNostrIdentity() else {
            return nil
        }
        let candidate = !registered.isEmpty ? registered : PushWakeupSettings.effectiveGatewayURL(in: defaults)
        let rawGateway = Self.normalizedGatewayURL(candidate)
        let torEnabled = dependencies.isTorEnabled()
        guard let baseURL = CashuMintClient.validatedMintBaseURL(rawGateway, allowOnion: torEnabled) else {
            return nil
        }
        struct UnregisterBody: Encodable {
            let token: String
            let pubkey: String
        }
        let endpointString = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/unregister"
        guard let endpointURL = URL(string: endpointString),
              let bodyData = try? JSONEncoder().encode(UnregisterBody(token: tokenHex, pubkey: identity.publicKeyHex)),
              let auth = try? Self.makeNIP98AuthHeader(
                  url: endpointURL,
                  method: "POST",
                  body: bodyData,
                  identity: identity,
                  now: dependencies.now()
              ) else {
            return nil
        }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.httpBody = bodyData
        return PanicRevocationPlan(request: request, torEnabled: torEnabled)
    }

    /// Synchronously clears all local push settings, NSE bridge state, stored APNs
    /// device token, and OS push registration without performing any network work.
    func wipeLocalStateForPanic() {
        wipeGeneration &+= 1
        PushWakeupSettings.reset(in: defaults)
        PushNotificationExtensionBridge.clearAll()
        _ = keychain.deleteIdentityKey(forKey: Self.apnsTokenKeychainAccount)
        hasDeviceToken = false
        lastWakeupAt = nil
        state = .disabled
        // Immediately shut down APNs delivery at the OS level regardless of network state.
        dependencies.unregisterSystemPushRegistration()
    }

    /// Best-effort asynchronous gateway revocation using a pre-signed request so
    /// local panic wipe never blocks on network availability. Call AFTER
    /// `panicNetworkLifecycle.restart()` when Tor is enabled so a freshly-restarted
    /// Tor instance can deliver the revocation over a clean circuit.
    func dispatchPanicRevocation(_ plan: PanicRevocationPlan?) {
        guard let plan else { return }
        let deps = dependencies
        Task.detached(priority: .utility) {
            if plan.torEnabled {
                guard await deps.awaitTorReadyForPanic() else { return }
            }
            if let performPanic = deps.performPanicRevocationRequest {
                _ = try? await performPanic(plan.request, plan.torEnabled)
            } else {
                _ = try? await deps.performRequest(plan.request)
            }
        }
    }

    func resetForPanic(revocation explicitRevocation: PanicRevocationPlan? = nil) {
        let plan = explicitRevocation ?? preparePanicRevocation()
        wipeLocalStateForPanic()
        dispatchPanicRevocation(plan)
    }

    func configureExtensionSyncProviders(
        blockedNostrPubkeys: @escaping () -> Set<String>,
        isFingerprintBlocked: @escaping (String) -> Bool,
        nostrKeyMapping: @escaping @MainActor () -> [PeerID: String]
    ) {
        self.blockedNostrPubkeysProvider = blockedNostrPubkeys
        self.isFingerprintBlockedProvider = isFingerprintBlocked
        self.nostrKeyMappingProvider = nostrKeyMapping
        syncExtensionBridgeIfAvailable()
    }

    /// Mirrors the current Nostr private key, display-name map, blocklist, and
    /// conversation mute settings to the shared Keychain / App Group so
    /// `bitchatNotificationServiceExtension` can decrypt and filter push alerts on-device.
    func syncExtensionBridgeIfAvailable() {
        guard !dependencies.isStealthMode(),
              PushWakeupSettings.isEnabled(in: defaults),
              let identity = dependencies.currentNostrIdentity() else {
            return
        }
        var names: [String: String] = [:]
        var peerIDs: [String: String] = [:]
        var blockedPubkeys = Set(
            (blockedNostrPubkeysProvider?() ?? LocalWebOfTrustService.shared.blockedNostrPubkeys())
                .map { $0.lowercased() }
        )
        let mutedKeys = InboxMutedChats.mutedKeys(in: defaults)
        var mutedPubkeys = Set<String>()

        for fav in FavoritesPersistenceService.shared.favorites.values {
            guard let rawNostr = fav.peerNostrPublicKey, !rawNostr.isEmpty else { continue }
            let hex: String?
            if rawNostr.hasPrefix("npub1"),
               let (hrp, data) = try? Bech32.decode(rawNostr),
               hrp == "npub", data.count == 32 {
                hex = data.hexEncodedString().lowercased()
            } else if rawNostr.count == 64 {
                hex = rawNostr.lowercased()
            } else {
                hex = nil
            }
            if let hex {
                let fp = fav.peerNoisePublicKey.sha256Fingerprint()
                let fullID = PeerID(hexData: fav.peerNoisePublicKey).id
                let shortID = PeerID(publicKey: fav.peerNoisePublicKey).id
                if !fav.peerNickname.isEmpty {
                    names[hex] = fav.peerNickname
                }
                peerIDs[hex] = fullID
                if isFingerprintBlockedProvider?(fp) == true {
                    blockedPubkeys.insert(hex)
                }
                if mutedKeys.contains(fp) || mutedKeys.contains(fullID) || mutedKeys.contains(shortID) {
                    mutedPubkeys.insert(hex)
                }
            }
        }
        if let mapped = nostrKeyMappingProvider?() {
            for (peerID, pubkey) in mapped {
                let normalized = pubkey.lowercased()
                guard normalized.count == 64 else { continue }
                if mutedKeys.contains(peerID.id) {
                    mutedPubkeys.insert(normalized)
                }
            }
        }
        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: identity.privateKey,
            hideMessagePreviews: NotificationPrivacySettings.hideMessagePreviews,
            persistPrivateHistory: PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults),
            peerNames: names,
            peerIDs: peerIDs,
            blockedPubkeys: Array(blockedPubkeys),
            mutedPubkeys: Array(mutedPubkeys)
        )
    }

    // MARK: - Gateway Registration (Over Tor)

    static func normalizedGatewayURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return PushWakeupSettings.defaultGatewayURL }
        if trimmed.contains("://") {
            return trimmed
        }
        return "https://\(trimmed)"
    }

    private func isRegistrationStillValid(generation: UInt64) -> Bool {
        wipeGeneration == generation
            && !dependencies.isStealthMode()
            && PushWakeupSettings.isEnabled(in: defaults)
    }

    /// Refreshes the gateway registration when push is enabled and either no sync
    /// has succeeded yet or `registrationRefreshInterval` (7 days) has elapsed,
    /// keeping active devices inside the gateway's 30-day inactivity TTL.
    func refreshRegistrationIfNeeded() async {
        guard !dependencies.isStealthMode(),
              PushWakeupSettings.isEnabled(in: defaults) else {
            return
        }
        if state == .registering {
            return
        }
        let now = dependencies.now()
        let expectedGateway = Self.normalizedGatewayURL(PushWakeupSettings.effectiveGatewayURL(in: defaults))
        let registeredGateway = PushWakeupSettings.registeredGatewayURL(in: defaults)
        let gatewayMatches = !registeredGateway.isEmpty
            && Self.normalizedGatewayURL(registeredGateway).lowercased() == expectedGateway.lowercased()
        if gatewayMatches,
           let lastSynced = PushWakeupSettings.lastSyncedAt(in: defaults),
           now.timeIntervalSince(lastSynced) < PushWakeupSettings.registrationRefreshInterval {
            return
        }
        await syncRegistrationWithGateway()
    }

    func syncRegistrationWithGateway() async {
        let gen = wipeGeneration
        guard !dependencies.isStealthMode(),
              PushWakeupSettings.isEnabled(in: defaults) else {
            state = .disabled
            return
        }
        guard let tokenHex = loadStoredDeviceTokenHex() else {
            SecureLogger.info("PushWakeup: awaiting APNs device token from iOS", category: .push)
            state = .awaitingToken
            dependencies.requestSystemPushRegistration()
            return
        }
        let rawGateway = Self.normalizedGatewayURL(PushWakeupSettings.effectiveGatewayURL(in: defaults))
        let torEnabled = dependencies.isTorEnabled()
        guard let baseURL = CashuMintClient.validatedMintBaseURL(rawGateway, allowOnion: torEnabled) else {
            SecureLogger.warning("PushWakeup: invalid gateway URL", category: .push)
            state = .failed("Configure a valid HTTPS push gateway URL.")
            return
        }
        let networkAllowed = await dependencies.isNetworkActivationAllowed()
        guard isRegistrationStillValid(generation: gen) else { return }
        guard networkAllowed else {
            SecureLogger.warning("PushWakeup: network activation is disabled", category: .push)
            state = .failed("Network activation is disabled.")
            return
        }
        if torEnabled {
            let ready = await dependencies.awaitTorReady()
            guard isRegistrationStillValid(generation: gen) else { return }
            guard ready else {
                SecureLogger.warning("PushWakeup: Tor not ready for push registration", category: .push)
                state = .failed("Waiting for Tor to connect.")
                return
            }
        }
        guard isRegistrationStillValid(generation: gen) else { return }
        guard let identity = dependencies.currentNostrIdentity() else {
            SecureLogger.warning("PushWakeup: missing Nostr identity", category: .push)
            state = .failed("Nostr identity unavailable.")
            return
        }

        syncExtensionBridgeIfAvailable()
        state = .registering
        let endpointString = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/register"
        guard let endpointURL = URL(string: endpointString) else {
            state = .failed("Invalid push gateway endpoint.")
            return
        }

        let currentTime = dependencies.now()
        let wakeTag = Self.blindedWakeTag(nostrPrivateKey: identity.privateKey, date: currentTime)

        struct RegisterBody: Encodable {
            let platform: String
            let token: String
            let pubkey: String
            let wake_tag: String
            let bundle_id: String
            let sandbox: Bool
            let silent_only: Bool
        }

        #if DEBUG
        let isSandbox = true
        #else
        let isSandbox = false
        #endif

        let hostLabel = baseURL.host ?? rawGateway
        SecureLogger.info("PushWakeup: registering with \(hostLabel) (tor=\(torEnabled), sandbox=\(isSandbox))", category: .push)

        let maxAttempts = torEnabled ? 3 : 1
        var lastErrorDescription = "Registration failed."

        for attempt in 1...maxAttempts {
            guard isRegistrationStillValid(generation: gen) else { return }
            do {
                let attemptTime = dependencies.now()
                let bodyData = try JSONEncoder().encode(RegisterBody(
                    platform: DeviceLinkingService.currentPlatformName.lowercased(),
                    token: tokenHex,
                    pubkey: identity.publicKeyHex,
                    wake_tag: wakeTag,
                    bundle_id: BitchatApp.bundleID,
                    sandbox: isSandbox,
                    silent_only: false
                ))
                var request = URLRequest(url: endpointURL)
                request.httpMethod = "POST"
                request.timeoutInterval = 20
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let auth = try Self.makeNIP98AuthHeader(
                    url: endpointURL,
                    method: "POST",
                    body: bodyData,
                    identity: identity,
                    now: attemptTime
                )
                request.setValue(auth, forHTTPHeaderField: "Authorization")
                request.httpBody = bodyData

                let (respData, response) = try await dependencies.performRequest(request)
                guard isRegistrationStillValid(generation: gen) else { return }
                if (200..<300).contains(response.statusCode) {
                    SecureLogger.info("PushWakeup: registered on \(hostLabel)", category: .push)
                    PushWakeupSettings.setRegisteredGatewayURL(rawGateway, in: defaults)
                    PushWakeupSettings.setLastSyncedAt(attemptTime, in: defaults)
                    state = .registered(gatewayHost: hostLabel, updatedAt: attemptTime)
                    return
                } else {
                    let detail = String(data: respData, encoding: .utf8) ?? ""
                    SecureLogger.warning("PushWakeup: gateway HTTP \(response.statusCode) \(detail)", category: .push)
                    state = .failed("Gateway returned HTTP \(response.statusCode)")
                    return
                }
            } catch {
                guard isRegistrationStillValid(generation: gen) else { return }
                lastErrorDescription = error.localizedDescription
                SecureLogger.warning("PushWakeup: registration attempt \(attempt)/\(maxAttempts) failed: \(lastErrorDescription)", category: .push)
                if attempt < maxAttempts {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard isRegistrationStillValid(generation: gen) else { return }
                }
            }
        }
        guard isRegistrationStillValid(generation: gen) else { return }
        state = .failed(lastErrorDescription)
    }

    func unregisterFromGateway(
        gatewayURL explicitGatewayURL: String? = nil,
        identity explicitIdentity: NostrIdentity? = nil
    ) async {
        guard let tokenHex = loadStoredDeviceTokenHex(),
              let identity = explicitIdentity ?? dependencies.currentNostrIdentity() else {
            return
        }
        let candidate = explicitGatewayURL ?? {
            let registered = PushWakeupSettings.registeredGatewayURL(in: defaults)
            return registered.isEmpty ? PushWakeupSettings.gatewayURL(in: defaults) : registered
        }()
        let rawGateway = Self.normalizedGatewayURL(candidate)
        let torEnabled = dependencies.isTorEnabled()
        guard let baseURL = CashuMintClient.validatedMintBaseURL(rawGateway, allowOnion: torEnabled),
              await dependencies.isNetworkActivationAllowed() else {
            return
        }
        if torEnabled {
            guard await dependencies.awaitTorReady() else { return }
        }
        let endpointString = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/unregister"
        guard let endpointURL = URL(string: endpointString) else { return }

        struct UnregisterBody: Encodable {
            let token: String
            let pubkey: String
        }
        guard let bodyData = try? JSONEncoder().encode(UnregisterBody(token: tokenHex, pubkey: identity.publicKeyHex)) else {
            return
        }
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let auth = try? Self.makeNIP98AuthHeader(
            url: endpointURL,
            method: "POST",
            body: bodyData,
            identity: identity,
            now: dependencies.now()
        ) {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = bodyData
        _ = try? await dependencies.performRequest(request)
    }

    // MARK: - Background Silent Push & BGAppRefresh Fetch Orchestration

    /// Runs a bounded background sync pass (triggered by a silent APNs wakeup or
    /// `BGAppRefreshTask`): wakes relays, allows inbound kind-1059 DMs to decrypt
    /// and post local notifications, flushes history, and disconnects cleanly.
    func performBackgroundWakeFetch(
        budgetSeconds: TimeInterval = 18.0,
        fetchAction: @escaping @MainActor () async -> Int
    ) async -> PushWakeupFetchOutcome {
        let gen = wipeGeneration
        guard !dependencies.isStealthMode(),
              PushWakeupSettings.isEnabled(in: defaults),
              await dependencies.isNetworkActivationAllowed() else {
            return .noData
        }
        let receivedCount = await withTaskGroup(of: Int?.self) { group in
            group.addTask { @MainActor in
                if self.dependencies.isTorEnabled() {
                    let ready = await self.dependencies.awaitTorReady()
                    guard ready, !Task.isCancelled, self.wipeGeneration == gen else { return nil }
                }
                guard self.wipeGeneration == gen else { return nil }
                return await fetchAction()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(1.0, budgetSeconds) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        guard let receivedCount else { return .failed }
        guard wipeGeneration == gen else { return .noData }
        lastWakeupAt = dependencies.now()
        return receivedCount > 0 ? .newData : .noData
    }

    private func loadStoredDeviceTokenHex() -> String? {
        guard let data = keychain.getIdentityKey(forKey: Self.apnsTokenKeychainAccount),
              let hex = String(data: data, encoding: .utf8),
              !hex.isEmpty else {
            return nil
        }
        return hex
    }
}
