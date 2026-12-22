//
// PushNotificationExtensionBridge.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Combine
import CryptoKit
import Foundation
import os
import Security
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

    static func isEnabled(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> Bool {
        guard PrivacyModeSettings.currentMode(in: defaults) != .stealth else { return false }
        return defaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = TestEnvironment.appUserDefaults) {
        defaults.set(enabled && PrivacyModeSettings.currentMode(in: defaults) != .stealth, forKey: enabledKey)
    }

    static func gatewayURL(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> String {
        defaults.string(forKey: gatewayURLKey) ?? ""
    }

    static func registeredGatewayURL(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> String {
        defaults.string(forKey: registeredGatewayURLKey) ?? ""
    }

    static func setRegisteredGatewayURL(_ url: String, in defaults: UserDefaults = TestEnvironment.appUserDefaults) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: registeredGatewayURLKey)
        } else {
            defaults.set(trimmed, forKey: registeredGatewayURLKey)
        }
    }

    static func lastSyncedAt(in defaults: UserDefaults = TestEnvironment.appUserDefaults) -> Date? {
        guard defaults.object(forKey: lastSyncedAtKey) != nil else { return nil }
        let ts = defaults.double(forKey: lastSyncedAtKey)
        return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
    }

    static func setLastSyncedAt(_ date: Date?, in defaults: UserDefaults = TestEnvironment.appUserDefaults) {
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
        in defaults: UserDefaults = TestEnvironment.appUserDefaults,
        allowCustom: Bool = allowsCustomGatewayURL
    ) -> String {
        guard allowCustom else { return defaultGatewayURL }
        let saved = gatewayURL(in: defaults).trimmingCharacters(in: .whitespacesAndNewlines)
        return saved.isEmpty ? defaultGatewayURL : saved
    }

    static func setGatewayURL(_ url: String, in defaults: UserDefaults = TestEnvironment.appUserDefaults) {
        defaults.set(url.trimmingCharacters(in: .whitespacesAndNewlines), forKey: gatewayURLKey)
    }

    static func reset(in defaults: UserDefaults = TestEnvironment.appUserDefaults) {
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
    let embeddedMessageID: String?
    let isBitChatEmbedded: Bool?
    let isLegacyV2: Bool?
    let isGroupMessage: Bool?

    init(
        id: String,
        recipientPubkeyHex: String,
        senderPubkeyHex: String,
        peerID: String?,
        rumorID: String?,
        rumorTimestamp: Int?,
        decryptedContent: String?,
        storedAt: Int,
        embeddedMessageID: String? = nil,
        isBitChatEmbedded: Bool? = nil,
        isLegacyV2: Bool? = nil,
        isGroupMessage: Bool? = nil
    ) {
        self.id = id
        self.recipientPubkeyHex = recipientPubkeyHex
        self.senderPubkeyHex = senderPubkeyHex
        self.peerID = peerID
        self.rumorID = rumorID
        self.rumorTimestamp = rumorTimestamp
        self.decryptedContent = decryptedContent
        self.storedAt = storedAt
        self.embeddedMessageID = embeddedMessageID
        self.isBitChatEmbedded = isBitChatEmbedded
        self.isLegacyV2 = isLegacyV2
        self.isGroupMessage = isGroupMessage
    }

    var preferredMessageID: String? {
        if isBitChatEmbedded == true {
            return embeddedMessageID?.nilIfEmpty ?? rumorID?.nilIfEmpty
        }
        return rumorID?.nilIfEmpty
    }
}

/// Bridges minimal decryption material and display preferences between the main app
/// and `bitchatNotificationServiceExtension` via the shared App Group and shared
/// Keychain access group (`$(AppIdentifierPrefix)chat.bitchat.push`).
///
/// Only populated when opt-in push wake-ups are enabled in Everyday Mode, and wiped
/// immediately when push is disabled, Stealth Mode activates, or Panic Wipe runs.
enum PushNotificationExtensionBridge {
    static let appGroupSuiteName = BitchatApp.groupID
    #if os(iOS)
    static let keychainService = "\(BitchatApp.bundleID).pushExt"
    static let keychainAccount = "nostrPrivateKey"
    #endif

    static let hidePreviewsKey = "pushExt.hideMessagePreviews"
    static let persistHistoryKey = "pushExt.persistPrivateHistory"
    static let peerNamesKey = "pushExt.peerNames"
    static let peerIDsKey = "pushExt.peerIDs"
    static let blockedPubkeysKey = "pushExt.blockedPubkeys"
    static let mutedPubkeysKey = "pushExt.mutedPubkeys"
    static let deliveredEventIDsKey = "pushExt.deliveredEventIDs"
    static let seenEventIDsKey = "pushExt.seenEventIDs"
    static let suppressedRequestIDsKey = NotificationServiceProcessor.suppressedRequestIDsKey
    static let pendingHandoffsKey = "pushExt.pendingHandoffs"
    static let sealedMetadataKey = NotificationServiceProcessor.sealedMetadataKey
    private static let handoffTTLSeconds = 24 * 60 * 60
    private static let maxSeenEventIDs = 256
    private static let clearedStoreKeys: [String] = [
        hidePreviewsKey,
        persistHistoryKey,
        peerNamesKey,
        peerIDsKey,
        blockedPubkeysKey,
        mutedPubkeysKey,
        deliveredEventIDsKey,
        seenEventIDsKey,
        suppressedRequestIDsKey,
        pendingHandoffsKey,
        sealedMetadataKey,
        SharedContentStore.ephemeralPrivacyModeKey
    ]

    private static var sharedDefaults: UserDefaults? {
        #if DEBUG
        if TestEnvironment.isRunningTests { return nil }
        #endif
        return BitchatApp.sharedUserDefaults(groupID: appGroupSuiteName)
    }

    private static func resolvedLockFileURL(
        for explicitDefaults: UserDefaults?,
        explicitLockFileURL: URL?
    ) -> URL? {
        if let explicitLockFileURL {
            return explicitLockFileURL
        }
        guard explicitDefaults == nil else {
            return nil
        }
        return NotificationServiceProcessor.defaultLockFileURL(appGroupID: appGroupSuiteName)
    }

    #if os(iOS)
    static func resolvedKeychainAccessGroup(
        primaryService: String = BitchatApp.bundleID,
        appIdentifierPrefix: String?
    ) -> String? {
        KeychainManager.pushKeychainAccessGroup(
            primaryService: primaryService,
            appIdentifierPrefix: appIdentifierPrefix
        )
    }

    static func resolvedKeychainAccessGroup(
        primaryService: String = BitchatApp.bundleID,
        bundle: Bundle = .main
    ) -> String? {
        KeychainManager.pushKeychainAccessGroup(
            primaryService: primaryService,
            bundle: bundle
        )
    }
    #endif

    private static let bridgeQueue = DispatchQueue(
        label: "chat.bitchat.pushExt.bridge",
        qos: .utility
    )

    struct PendingSeenState: Sendable {
        var ids: [String] = []
        var idSet: Set<String> = []
        var flushScheduled = false
        var generation: UInt64 = 0
    }
    private static let appPendingSeenState = OSAllocatedUnfairLock(initialState: PendingSeenState())
    /// Tests bind their own state, so suites that run in parallel and wipe the
    /// default container do not share pending IDs.
    @TaskLocal static var pendingSeenStateOverride: OSAllocatedUnfairLock<PendingSeenState>?
    private static var pendingSeenState: OSAllocatedUnfairLock<PendingSeenState> {
        pendingSeenStateOverride ?? appPendingSeenState
    }

    /// Keeps the app from being suspended until the returned closure runs.
    /// Does nothing off iOS, off the main thread, and in tests.
    private static func holdBackgroundTime() -> @Sendable () -> Void {
        #if os(iOS)
        let token = beginBackgroundTaskIfOnMain()
        return { token?.end() }
        #else
        return {}
        #endif
    }

    private static func runProtectedOnBridgeQueue(
        synchronous: Bool,
        _ work: @escaping @Sendable () -> Void
    ) {
        if synchronous {
            #if os(iOS)
            let token = beginBackgroundTaskIfOnMain()
            defer { token?.end() }
            #endif
            bridgeQueue.sync(execute: work)
        } else {
            #if os(iOS)
            let token = beginBackgroundTaskIfOnMain()
            bridgeQueue.async {
                defer { token?.end() }
                work()
            }
            #else
            bridgeQueue.async(execute: work)
            #endif
        }
    }

    #if os(iOS)
    private final class BackgroundTaskToken: @unchecked Sendable {
        private let lock = NSLock()
        private var taskID: UIBackgroundTaskIdentifier = .invalid

        func set(_ id: UIBackgroundTaskIdentifier) {
            lock.withLock { taskID = id }
        }

        func end() {
            let id = lock.withLock { () -> UIBackgroundTaskIdentifier in
                let current = taskID
                taskID = .invalid
                return current
            }
            guard id != .invalid else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    UIApplication.shared.endBackgroundTask(id)
                }
            }
        }
    }

    /// Acquires a UIKit background task when invoked on the main thread (never
    /// calling `DispatchQueue.main.sync` from background queues, which could deadlock).
    private static func beginBackgroundTaskIfOnMain() -> BackgroundTaskToken? {
        guard !TestEnvironment.isRunningTests, Thread.isMainThread else { return nil }
        let token = BackgroundTaskToken()
        let id = MainActor.assumeIsolated {
            UIApplication.shared.beginBackgroundTask(withName: "PushExtensionBridge") {
                token.end()
            }
        }
        guard id != .invalid else { return nil }
        token.set(id)
        return token
    }
    #endif

    private struct SendableDefaultsBox: @unchecked Sendable {
        let defaults: UserDefaults?
    }

    static func sync(
        nostrPrivateKey: Data,
        hideMessagePreviews: Bool = NotificationPrivacySettings.hideMessagePreviews,
        persistPrivateHistory: Bool = PrivacyModeSettings.persistPrivateHistory,
        peerNames: [String: String]? = nil,
        peerIDs: [String: String]? = nil,
        blockedPubkeys: [String]? = nil,
        mutedPubkeys: [String]? = nil,
        ephemeralPubkeys: [String]? = nil,
        in defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil
    ) {
        let isDefaultContainer = defaults == nil
        if isDefaultContainer {
            // Pending seen IDs stay: a sync is not a wipe. Only `clearAll` drops them.
            #if DEBUG
            if TestEnvironment.isRunningTests { return }
            #endif
        }
        let resolvedLockURL = resolvedLockFileURL(for: defaults, explicitLockFileURL: lockFileURL)
        let storeBox = SendableDefaultsBox(defaults: defaults ?? sharedDefaults)
        let performSync: @Sendable () -> Void = {
            // Perform Keychain IPC outside the App Group file lock to keep the
            // cross-process lock window minimal and avoid stalling NSE or `@MainActor`.
            if isDefaultContainer {
                savePrivateKeyToSharedKeychain(nostrPrivateKey)
            }
            guard let store = storeBox.defaults else { return }
            _ = NotificationServiceProcessor.withSharedStateLock(
                defaults: store,
                lockFileURL: resolvedLockURL
            ) { _ in
                _ = store.synchronize()
                store.set(hideMessagePreviews, forKey: hidePreviewsKey)
                store.set(persistPrivateHistory, forKey: persistHistoryKey)
                if !persistPrivateHistory {
                    pruneContentBearingHandoffs(in: store, nostrPrivateKey: nostrPrivateKey)
                    SharedContentStore(defaults: store).setEphemeralPrivacyMode(true)
                } else {
                    store.set(false, forKey: SharedContentStore.ephemeralPrivacyModeKey)
                }
                let hasLegacyPlaintext = store.object(forKey: peerNamesKey) != nil
                    || store.object(forKey: peerIDsKey) != nil
                    || store.object(forKey: blockedPubkeysKey) != nil
                    || store.object(forKey: mutedPubkeysKey) != nil
                if peerNames != nil || peerIDs != nil || blockedPubkeys != nil || mutedPubkeys != nil || ephemeralPubkeys != nil || hasLegacyPlaintext {
                    var metadata = NotificationServiceProcessor.loadMetadata(
                        from: store,
                        nostrPrivateKey: nostrPrivateKey
                    )
                    if let peerNames {
                        metadata.peerNames = peerNames
                    }
                    if let peerIDs {
                        metadata.peerIDs = peerIDs
                    }
                    if let blockedPubkeys {
                        metadata.blockedPubkeys = blockedPubkeys
                    }
                    if let mutedPubkeys {
                        metadata.mutedPubkeys = mutedPubkeys
                    }
                    if let ephemeralPubkeys {
                        metadata.ephemeralPubkeys = ephemeralPubkeys
                    }
                    if let sealed = NotificationServiceProcessor.sealMetadata(metadata, nostrPrivateKey: nostrPrivateKey) {
                        store.set(sealed, forKey: sealedMetadataKey)
                    }
                    // Always remove legacy plaintext social-graph keys so no unencrypted
                    // contact names, peer IDs, or block/mute lists remain in App Group defaults.
                    store.removeObject(forKey: peerNamesKey)
                    store.removeObject(forKey: peerIDsKey)
                    store.removeObject(forKey: blockedPubkeysKey)
                    store.removeObject(forKey: mutedPubkeysKey)
                }
                _ = store.synchronize()
            }
        }
        if isDefaultContainer {
            runProtectedOnBridgeQueue(synchronous: false, performSync)
        } else {
            performSync()
        }
    }

    private static func zeroize(_ data: inout Data) {
        let count = data.count
        guard count > 0 else { return }
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = memset_s(base, count, 0, count)
        }
    }

    private static func pruneContentBearingHandoffs(in store: UserDefaults, nostrPrivateKey: Data) {
        guard let raw = store.data(forKey: pendingHandoffsKey) else { return }
        guard nostrPrivateKey.count == 32,
              let box = try? ChaChaPoly.SealedBox(combined: raw),
              var plaintext = try? ChaChaPoly.open(
                  box,
                  using: handoffSealingKey(nostrPrivateKey: nostrPrivateKey)
              ) else {
            store.removeObject(forKey: pendingHandoffsKey)
            return
        }
        defer { zeroize(&plaintext) }
        guard let handoffs = try? JSONDecoder().decode([PushAuthenticatedHandoff].self, from: plaintext) else {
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

    static func syncHideMessagePreviews(
        _ hide: Bool,
        in defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil
    ) {
        let isDefaultContainer = defaults == nil
        #if DEBUG
        if isDefaultContainer && TestEnvironment.isUITesting { return }
        #endif
        guard let resolvedStore = defaults ?? sharedDefaults else { return }
        let storeBox = SendableDefaultsBox(defaults: resolvedStore)
        let resolvedLockURL = resolvedLockFileURL(for: defaults, explicitLockFileURL: lockFileURL)
        let work: @Sendable () -> Void = {
            guard let store = storeBox.defaults else { return }
            withPreferenceWriteLock(tightening: hide, store: store, lockFileURL: resolvedLockURL) {
                _ = store.synchronize()
                store.set(hide, forKey: hidePreviewsKey)
                _ = store.synchronize()
            }
        }
        if isDefaultContainer {
            runProtectedOnBridgeQueue(synchronous: false, work)
        } else {
            work()
        }
    }

    /// Runs a preference write under the shared lock. A write that tightens
    /// privacy is never skipped: when the lock file cannot be taken it still
    /// runs under the in-process lock, like `clearAll`. A loosening write
    /// fails closed.
    private static func withPreferenceWriteLock(
        tightening: Bool,
        store: UserDefaults,
        lockFileURL: URL?,
        _ body: () -> Void
    ) {
        if tightening {
            NotificationServiceProcessor.withSharedStateLockAllowingFailure(
                defaults: store,
                lockFileURL: lockFileURL
            ) { _ in body() }
        } else {
            _ = NotificationServiceProcessor.withSharedStateLock(
                defaults: store,
                lockFileURL: lockFileURL
            ) { _ in body() }
        }
    }

    static func syncPersistPrivateHistory(
        _ persist: Bool,
        in defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil
    ) {
        let isDefaultContainer = defaults == nil
        #if DEBUG
        if isDefaultContainer && TestEnvironment.isUITesting { return }
        #endif
        guard let resolvedStore = defaults ?? sharedDefaults else { return }
        let storeBox = SendableDefaultsBox(defaults: resolvedStore)
        let resolvedLockURL = resolvedLockFileURL(for: defaults, explicitLockFileURL: lockFileURL)
        let work: @Sendable () -> Void = {
            guard let store = storeBox.defaults else { return }
            withPreferenceWriteLock(tightening: !persist, store: store, lockFileURL: resolvedLockURL) {
                _ = store.synchronize()
                // Preference first, removal second: an extension commit that is in
                // flight re-reads the preference after its own writes.
                store.set(persist, forKey: persistHistoryKey)
                SharedContentStore(defaults: store).setEphemeralPrivacyMode(!persist)
                if !persist {
                    store.removeObject(forKey: pendingHandoffsKey)
                }
                _ = store.synchronize()
            }
        }
        if isDefaultContainer {
            runProtectedOnBridgeQueue(synchronous: false, work)
        } else {
            work()
        }
    }

    static func clearAll(
        in defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil,
        preserveEphemeralPrivacyMode: Bool? = nil,
        lockWaitLimit: TimeInterval = NotificationServiceProcessor.boundedLockWait
    ) {
        let isDefaultContainer = defaults == nil
        if isDefaultContainer {
            pendingSeenState.withLock { state in
                state.ids.removeAll(keepingCapacity: false)
                state.idSet.removeAll(keepingCapacity: false)
                state.flushScheduled = false
                state.generation &+= 1
            }
            #if DEBUG
            if TestEnvironment.isRunningTests { return }
            #endif
        }
        let resolvedStore = defaults ?? sharedDefaults
        if resolvedStore == nil && !isDefaultContainer { return }
        let storeBox = SendableDefaultsBox(defaults: resolvedStore)
        let resolvedLockURL = resolvedLockFileURL(for: defaults, explicitLockFileURL: lockFileURL)
        let shouldSetEphemeralAfterClear = preserveEphemeralPrivacyMode
            ?? (isDefaultContainer && !PrivacyModeSettings.shouldPersistPrivateHistory())
        let work: @Sendable () -> Void = {
            let store = storeBox.defaults
            // Panic wipe must remain fail-safe even if the lock file cannot be opened
            // or locked, or another process holds it past `lockWaitLimit`: still
            // advance UserDefaults panic generation and wipe state.
            NotificationServiceProcessor.withSharedStateLockAllowingFailure(
                defaults: store,
                lockFileURL: resolvedLockURL,
                maxWait: lockWaitLimit
            ) { lockFD in
                _ = store?.synchronize()
                // Generation first, removal second: an extension commit that is in
                // flight re-reads the generation after its own writes.
                _ = NotificationServiceProcessor.advancePanicGenerationLocked(
                    in: store,
                    lockFileFD: lockFD ?? -1
                )
                if isDefaultContainer {
                    deletePrivateKeyFromSharedKeychain()
                }
                if let store {
                    for key in clearedStoreKeys {
                        store.removeObject(forKey: key)
                    }
                    if shouldSetEphemeralAfterClear {
                        SharedContentStore(defaults: store).setEphemeralPrivacyMode(true)
                    }
                    _ = store.synchronize()
                }
            }
        }
        if isDefaultContainer {
            runProtectedOnBridgeQueue(synchronous: true, work)
        } else {
            work()
        }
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
              var encoded = try? JSONEncoder().encode(handoffs) else {
            return nil
        }
        defer { zeroize(&encoded) }
        guard let sealed = try? ChaChaPoly.seal(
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
        in defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil
    ) -> PushAuthenticatedHandoff? {
        let normalizedRecipient = expectedRecipientPubkeyHex.lowercased()
        guard !id.isEmpty,
              normalizedRecipient.count == 64,
              nostrPrivateKey.count == 32 else {
            return nil
        }

        let store = defaults ?? sharedDefaults
        guard let store else { return nil }
        let resolvedLockURL = resolvedLockFileURL(for: defaults, explicitLockFileURL: lockFileURL)
        let result = NotificationServiceProcessor.withSharedStateLock(
            defaults: store,
            lockFileURL: resolvedLockURL
        ) { _ -> PushAuthenticatedHandoff? in
            _ = store.synchronize()
            guard let raw = store.data(forKey: pendingHandoffsKey) else {
                return nil
            }

            let sealingKey = handoffSealingKey(nostrPrivateKey: nostrPrivateKey)
            guard let box = try? ChaChaPoly.SealedBox(combined: raw),
                  var plaintext = try? ChaChaPoly.open(box, using: sealingKey) else {
                return nil
            }
            defer { zeroize(&plaintext) }
            guard var handoffs = try? JSONDecoder().decode([PushAuthenticatedHandoff].self, from: plaintext) else {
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
                _ = store.synchronize()
            }
            return matched
        }
        guard case .acquired(let matched) = result else {
            return nil
        }
        return matched
    }

    /// Drains `decryptedContent` from all non-expired authenticated push handoffs
    /// stored for `expectedRecipientPubkeyHex` so opening the app or tapping one
    /// notification immediately surfaces every push-decrypted DM without waiting
    /// for Tor/Nostr relays to reconnect. Each drained entry is re-sealed as a
    /// metadata-only route (`decryptedContent == nil`) so tapping a still-delivered
    /// notification in Notification Center continues to open the sender's chat
    /// even across app restarts until consumed or expired.
    static func drainAuthenticatedHandoffContents(
        expectedRecipientPubkeyHex: String,
        nostrPrivateKey: Data,
        now: Date = Date(),
        in defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil
    ) -> [PushAuthenticatedHandoff] {
        let normalizedRecipient = expectedRecipientPubkeyHex.lowercased()
        guard normalizedRecipient.count == 64,
              nostrPrivateKey.count == 32 else {
            return []
        }

        let store = defaults ?? sharedDefaults
        guard let store else { return [] }
        let resolvedLockURL = resolvedLockFileURL(for: defaults, explicitLockFileURL: lockFileURL)
        let result = NotificationServiceProcessor.withSharedStateLock(
            defaults: store,
            lockFileURL: resolvedLockURL
        ) { _ -> [PushAuthenticatedHandoff] in
            _ = store.synchronize()
            guard let raw = store.data(forKey: pendingHandoffsKey) else {
                return []
            }

            let sealingKey = handoffSealingKey(nostrPrivateKey: nostrPrivateKey)
            guard let box = try? ChaChaPoly.SealedBox(combined: raw),
                  var plaintext = try? ChaChaPoly.open(box, using: sealingKey) else {
                return []
            }
            defer { zeroize(&plaintext) }
            guard var handoffs = try? JSONDecoder().decode([PushAuthenticatedHandoff].self, from: plaintext) else {
                return []
            }

            let nowSeconds = Int(now.timeIntervalSince1970)
            let originalCount = handoffs.count
            handoffs.removeAll { entry in
                let age = nowSeconds - entry.storedAt
                return age > handoffTTLSeconds || age < -900
            }

            var drained: [PushAuthenticatedHandoff] = []
            var updated: [PushAuthenticatedHandoff] = []
            updated.reserveCapacity(handoffs.count)
            for entry in handoffs {
                if entry.recipientPubkeyHex.lowercased() == normalizedRecipient,
                   entry.senderPubkeyHex.count == 64,
                   entry.decryptedContent != nil {
                    drained.append(entry)
                    updated.append(PushAuthenticatedHandoff(
                        id: entry.id,
                        recipientPubkeyHex: entry.recipientPubkeyHex,
                        senderPubkeyHex: entry.senderPubkeyHex,
                        peerID: entry.peerID,
                        rumorID: entry.rumorID,
                        rumorTimestamp: entry.rumorTimestamp,
                        decryptedContent: nil,
                        storedAt: entry.storedAt,
                        embeddedMessageID: entry.embeddedMessageID,
                        isBitChatEmbedded: entry.isBitChatEmbedded,
                        isLegacyV2: entry.isLegacyV2,
                        isGroupMessage: entry.isGroupMessage
                    ))
                } else {
                    updated.append(entry)
                }
            }

            if !drained.isEmpty || updated.count != originalCount {
                if updated.isEmpty {
                    store.removeObject(forKey: pendingHandoffsKey)
                } else if let sealed = sealAuthenticatedHandoffs(updated, nostrPrivateKey: nostrPrivateKey) {
                    store.set(sealed, forKey: pendingHandoffsKey)
                }
                _ = store.synchronize()
            }
            return drained
        }
        guard case .acquired(let drained) = result else {
            return []
        }
        return drained
    }

    /// Returns `true` (and consumes all matching markers) if
    /// `bitchatNotificationServiceExtension` already decrypted and displayed a
    /// notification for any of the given IDs (outer gift-wrap ID, rumor ID, or
    /// embedded BitChat message ID).
    static func consumeDeliveredEventIDs(
        _ eventIDs: [String],
        in defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil
    ) -> Bool {
        let candidates = Set(eventIDs.filter { !$0.isEmpty })
        guard !candidates.isEmpty else { return false }
        let isDefaultContainer = defaults == nil
        if isDefaultContainer {
            // Skip cross-process `flock()` + `CFPreferencesSynchronize()` when
            // push wakeups are disabled (or Stealth Mode is active).
            guard PushWakeupSettings.isEnabled() else { return false }
        }
        let store = defaults ?? sharedDefaults
        guard let store else { return false }
        let resolvedLockURL = resolvedLockFileURL(for: defaults, explicitLockFileURL: lockFileURL)
        let result = NotificationServiceProcessor.withSharedStateLock(
            defaults: store,
            lockFileURL: resolvedLockURL
        ) { _ in
            _ = store.synchronize()
            var ids = store.stringArray(forKey: deliveredEventIDsKey) ?? []
            let originalCount = ids.count
            ids.removeAll { candidates.contains($0) }
            guard ids.count != originalCount else { return false }
            store.set(ids, forKey: deliveredEventIDsKey)
            _ = store.synchronize()
            return true
        }
        guard case .acquired(let consumed) = result else {
            return false
        }
        return consumed
    }

    /// Records event/message IDs already processed by the main app into the shared
    /// App Group ring buffer so `bitchatNotificationServiceExtension` suppresses
    /// duplicate alerts if a relay/gateway delivers the same DM late.
    ///
    /// On the default container the first record of a quiet period is written
    /// before this returns, because the caller decides right after it whether
    /// to post its own alert. Records that follow within 150 ms, as in a relay
    /// replay burst, wait for one trailing write.
    ///
    /// `scheduleFlush` is for tests: it takes the same path on an explicit
    /// store and hands the trailing write to the test.
    static func recordSeenEventIDs(
        _ eventIDs: [String],
        in defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil,
        scheduleFlush: ((@escaping @Sendable () -> Void) -> Void)? = nil
    ) {
        let nonEmpty = eventIDs.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        let isDefaultContainer = defaults == nil
        if isDefaultContainer || scheduleFlush != nil {
            guard !isDefaultContainer || PushWakeupSettings.isEnabled() else { return }
            guard let resolvedStore = defaults ?? sharedDefaults else { return }
            let storeBox = SendableDefaultsBox(defaults: resolvedStore)
            let resolvedLockURL = resolvedLockFileURL(for: defaults, explicitLockFileURL: lockFileURL)
            let pending = pendingSeenState
            let scheduleInfo: (shouldSchedule: Bool, generation: UInt64) = pending.withLock { state in
                // The first record of a quiet period opens the window and is not buffered.
                guard state.flushScheduled else {
                    state.flushScheduled = true
                    return (true, state.generation)
                }
                for id in nonEmpty where state.idSet.insert(id).inserted {
                    state.ids.append(id)
                }
                if state.ids.count > maxSeenEventIDs {
                    let overflow = state.ids.count - maxSeenEventIDs
                    let dropped = state.ids.prefix(overflow)
                    state.ids.removeFirst(overflow)
                    for id in dropped {
                        state.idSet.remove(id)
                    }
                }
                return (false, state.generation)
            }
            guard scheduleInfo.shouldSchedule else { return }
            writeSeenEventIDsLocked(nonEmpty, to: resolvedStore, lockFileURL: resolvedLockURL, checkPushEnabled: isDefaultContainer)
            let expectedGeneration = scheduleInfo.generation
            // A suspended app would hold the pending IDs back until it runs again.
            let releaseBackgroundTime = holdBackgroundTime()
            let flush: @Sendable () -> Void = {
                defer { releaseBackgroundTime() }
                let batch: [String] = pending.withLock { state in
                    state.flushScheduled = false
                    guard state.generation == expectedGeneration else { return [] }
                    let drained = state.ids
                    state.ids.removeAll(keepingCapacity: true)
                    state.idSet.removeAll(keepingCapacity: true)
                    return drained
                }
                guard !batch.isEmpty,
                      !isDefaultContainer || PushWakeupSettings.isEnabled(),
                      let store = storeBox.defaults else { return }
                Self.writeSeenEventIDsLocked(batch, to: store, lockFileURL: resolvedLockURL, checkPushEnabled: isDefaultContainer)
            }
            if let scheduleFlush {
                scheduleFlush(flush)
            } else {
                bridgeQueue.asyncAfter(deadline: .now() + .milliseconds(150), execute: flush)
            }
            return
        }
        guard let resolvedStore = defaults else { return }
        let resolvedLockURL = resolvedLockFileURL(for: defaults, explicitLockFileURL: lockFileURL)
        writeSeenEventIDsLocked(nonEmpty, to: resolvedStore, lockFileURL: resolvedLockURL, checkPushEnabled: false)
    }

    private static func writeSeenEventIDsLocked(
        _ batch: [String],
        to store: UserDefaults,
        lockFileURL: URL?,
        checkPushEnabled: Bool
    ) {
        _ = NotificationServiceProcessor.withSharedStateLock(
            defaults: store,
            lockFileURL: lockFileURL
        ) { _ in
            if checkPushEnabled {
                guard PushWakeupSettings.isEnabled() else { return }
            }
            _ = store.synchronize()
            var seen = store.stringArray(forKey: seenEventIDsKey) ?? []
            var seenSet = Set(seen)
            var mutated = false
            for id in batch where seenSet.insert(id).inserted {
                seen.append(id)
                mutated = true
            }
            guard mutated else { return }
            if seen.count > maxSeenEventIDs {
                seen.removeFirst(seen.count - maxSeenEventIDs)
            }
            store.set(seen, forKey: seenEventIDsKey)
            _ = store.synchronize()
        }
    }

    /// Drains suppressed silent-control notification request IDs recorded by the NSE
    /// when `com.apple.developer.usernotifications.filtering` is unavailable.
    static func drainSuppressedRequestIDs(
        in defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil
    ) -> [String] {
        let store = defaults ?? sharedDefaults
        guard let store else { return [] }
        let resolvedLockURL = resolvedLockFileURL(for: defaults, explicitLockFileURL: lockFileURL)
        return NotificationServiceProcessor.drainSuppressedRequestIDs(
            in: store,
            lockFileURL: resolvedLockURL
        )
    }

    private static func savePrivateKeyToSharedKeychain(_ keyData: Data) {
        guard keyData.count == 32 else { return }
        #if os(iOS)
        func upsert(in accessGroup: String?) -> OSStatus {
            var matchQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: keychainService,
                kSecAttrAccount as String: keychainAccount
            ]
            if let accessGroup {
                matchQuery[kSecAttrAccessGroup as String] = accessGroup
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
            return status
        }

        let configuredGroup = resolvedKeychainAccessGroup()
        var effectiveGroup = configuredGroup
        var status = upsert(in: effectiveGroup)

        // If `DEVELOPMENT_TEAM` differed from a legacy AppIdentifierPrefix (or was unset),
        // discover the exact signed prefix from the app's own Keychain items and retry
        // writing into the shared `.push` access group.
        if (effectiveGroup == nil || status == errSecMissingEntitlement),
           let discoveredPrefix = KeychainManager.discoverRuntimeAppIdentifierPrefix(bundleID: BitchatApp.bundleID) {
            let suffix = KeychainManager.normalizedPushKeychainGroupSuffix(
                pushKeychainGroup: Bundle.main.object(forInfoDictionaryKey: "PushKeychainGroup") as? String,
                primaryService: BitchatApp.bundleID
            )
            let discoveredGroup = "\(discoveredPrefix)\(suffix)"
            if discoveredGroup != effectiveGroup {
                let retryStatus = upsert(in: discoveredGroup)
                if retryStatus == errSecSuccess {
                    effectiveGroup = discoveredGroup
                    status = retryStatus
                }
            }
        }

        // If explicit access group returned -34018 on an unsigned/simulator build, retry default group.
        if status == errSecMissingEntitlement, effectiveGroup != nil {
            SecureLogger.warning("PushExtBridge: shared Keychain access group returned -34018, retrying default group", category: .push)
            effectiveGroup = nil
            status = upsert(in: nil)
        }

        // Clean up any legacy copy previously stranded in the main app's private access group
        // once the key is safely stored in the shared `.push` access group.
        if status == errSecSuccess,
           let sharedGroup = effectiveGroup,
           let dotIndex = sharedGroup.firstIndex(of: ".") {
            let prefix = String(sharedGroup[...dotIndex])
            let privateGroup = "\(prefix)\(BitchatApp.bundleID)"
            if privateGroup != sharedGroup {
                let staleQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: keychainService,
                    kSecAttrAccount as String: keychainAccount,
                    kSecAttrAccessGroup as String: privateGroup
                ]
                _ = SecItemDelete(staleQuery as CFDictionary)
            }
        }
        SecureLogger.info("PushExtBridge: synced Nostr key to shared Keychain (status=\(status), group=\(effectiveGroup ?? "default"))", category: .push)
        #endif
    }

    private static func deletePrivateKeyFromSharedKeychain() {
        #if os(iOS)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        if let group = resolvedKeychainAccessGroup() {
            query[kSecAttrAccessGroup as String] = group
            _ = SecItemDelete(query as CFDictionary)
            query.removeValue(forKey: kSecAttrAccessGroup as String)
        }
        if let discoveredPrefix = KeychainManager.discoverRuntimeAppIdentifierPrefix(bundleID: BitchatApp.bundleID) {
            let suffix = KeychainManager.normalizedPushKeychainGroupSuffix(
                pushKeychainGroup: Bundle.main.object(forInfoDictionaryKey: "PushKeychainGroup") as? String,
                primaryService: BitchatApp.bundleID
            )
            query[kSecAttrAccessGroup as String] = "\(discoveredPrefix)\(suffix)"
            _ = SecItemDelete(query as CFDictionary)
            query.removeValue(forKey: kSecAttrAccessGroup as String)
        }
        _ = SecItemDelete(query as CFDictionary)
        #endif
    }
}
