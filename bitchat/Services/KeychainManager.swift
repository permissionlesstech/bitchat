//
// KeychainManager.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import BitFoundation
import Foundation
import os
import Security

enum KeychainInstallLifecycleAction: Equatable {
    case markerPresent
    case bootstrapMarker
    case clearStaleKeys
    case retryLater
}

/// Process-local fail-closed gate for an unresolved install lifecycle.
///
/// A blocked caller may perform one synchronous reconciliation attempt.
/// Concurrent callers fail closed instead of reading while that cleanup is
/// in flight. Once reconciliation succeeds, access remains open.
final class KeychainInstallAccessGate: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (blocked: false, reconciliationInProgress: false))

    func block() {
        lock.withLock { state in
            state.blocked = true
        }
    }

    /// Admit a caller, running reconciliation on its behalf if the install
    /// lifecycle is blocked.
    ///
    /// `reconcile` is deliberately invoked outside the lock so a slow keychain
    /// cleanup never blocks every other caller. It must not re-enter the gate
    /// on the same thread (by calling `block()` or `allowsAccess` again):
    /// `reconcile` runs with no lock held, so a re-entrant call fails closed
    /// (returns false) instead of deadlocking, reporting access denied while
    /// the cleanup it triggered is still in flight.
    func allowsAccess(reconcile: () -> Bool) -> Bool {
        let shouldReconcile: KeychainAccessDecision = lock.withLock { state in
            if !state.blocked {
                return .allowed
            }
            if state.reconciliationInProgress {
                return .retryLater
            }
            state.reconciliationInProgress = true
            return .reconcile
        }

        switch shouldReconcile {
        case .allowed:
            return true
        case .retryLater:
            return false
        case .reconcile:
            let completed = reconcile()
            lock.withLock { state in
                if completed {
                    state.blocked = false
                }
                state.reconciliationInProgress = false
            }
            return completed
        }
    }
}

/// Internal tri-state for the reconciliation decision.
private enum KeychainAccessDecision {
    case allowed
    case retryLater
    case reconcile
}

final class KeychainManager: KeychainManagerProtocol, @unchecked Sendable {
    /// Default keychain for components that construct their own rather than
    /// having one injected. Under test this is an in-memory keychain: the
    /// xctest runner's code signature changes every build, so any read of a
    /// real login-keychain item triggers a macOS password prompt that
    /// "Always Allow" can never satisfy — and tests must never read or
    /// mutate the developer's real keychain (`SecItemCopyMatching` can also
    /// hang in test environments). Production behavior is unchanged.
    static func makeDefault() -> KeychainManagerProtocol {
        // PreviewKeychainManager lives in _PreviewHelpers, a development
        // asset excluded from archive builds — release code must not
        // reference it. Tests always run Debug, so the guard is lossless.
        #if DEBUG
        if TestEnvironment.isRunningTests { return sharedTestKeychain }
        #endif
        return shared
    }

    private static let shared = KeychainManager()

    #if DEBUG
    /// One store per process, mirroring the real keychain: separate
    /// default-constructed components under test must see each other's writes,
    /// or they would derive different Nostr identities during a test run.
    private static let sharedTestKeychain = PreviewKeychainManager()
    #endif

    // Use consistent service name for all keychain items
    private let service = BitchatApp.bundleID
    private let appGroup = "group.\(BitchatApp.bundleID)"
    #if os(iOS)
    private let installAccessGate = KeychainInstallAccessGate()
    /// Caches whether the app has a keychain-access-group entitlement matching
    /// `appGroup`. Once a SecItem call returns -34018 (errSecMissingEntitlement),
    /// subsequent reads/writes/deletes skip the doomed access-group XPC roundtrip.
    private let accessGroupLock = NSLock()
    private var accessGroupAvailable = true

    private func shouldUseAccessGroup() -> Bool {
        accessGroupLock.lock()
        defer { accessGroupLock.unlock() }
        return accessGroupAvailable
    }

    private func markAccessGroupUnavailable() {
        accessGroupLock.lock()
        accessGroupAvailable = false
        accessGroupLock.unlock()
    }
    #endif

    private func performSecItemWithAccessGroupFallback(_ body: (_ addAccessGroup: Bool) -> OSStatus) -> OSStatus {
        #if os(iOS)
        if shouldUseAccessGroup() {
            let status = body(true)
            if status != -34018 {
                return status
            }
            markAccessGroupUnavailable()
        }
        return body(false)
        #else
        return body(false)
        #endif
    }
    /// Generic-password services owned by this app that belong in
    /// `AfterFirstUnlockThisDeviceOnly`, including names used by older
    /// releases. Keep custom background-readable services here so one-time
    /// accessibility migrations and panic deletion cannot silently miss them.
    private static let additionalAccessibilityMigrationServices = [
        "chat.bitchat.nostr",
        "chat.bitchat.nostr.follows",
        "chat.bitchat.nostr.profile",
        "chat.bitchat.pushExt",
        "chat.bitchat.favorites",
        "chat.bitchat.outbox",
        "com.bitchat.passwords",
        "com.bitchat.deviceidentity",
        "com.bitchat.noise.identity",
        "chat.bitchat.passwords",
        "bitchat.keychain",
        "bitchat",
        "com.bitchat"
    ]
    /// Application-owned services that intentionally require stricter
    /// accessibility (such as `WhenUnlockedThisDeviceOnly`). Included in
    /// panic/reinstall cleanup only and excluded from accessibility migration.
    private static let cleanupOnlyAdditionalServices = [
        "chat.bitchat.sharedContent",
        "chat.bitchat.appClipHandoff"
    ]
    // AfterFirstUnlock, not WhenUnlocked: the mesh keeps running with the
    // device locked (identity-cache saves failed with -25308 throughout
    // locked-phone testing), and a wake-on-proximity relaunch via BLE state
    // restoration must be able to read the noise keys before the user
    // unlocks. ThisDeviceOnly prevents private identities and group keys from
    // migrating through device backups onto a second device.
    private static var itemAccessibility: CFString {
        kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    }

    init() {
        #if os(iOS)
        if reconcileInstallLifecycle() {
            migrateAccessibilityIfNeeded()
        } else {
            installAccessGate.block()
        }
        #endif
    }

    static func installLifecycleAction(
        containerKnowsMarker: Bool,
        cleanupPending: Bool = false,
        markerRead: KeychainReadResult
    ) -> KeychainInstallLifecycleAction {
        // Once a reinstall cleanup has started, its container-local latch
        // must win even if the keychain marker was deleted before a later
        // keychain operation failed. Otherwise the next launch could mistake
        // a partial cleanup for a fresh bootstrap and preserve stale secrets.
        if cleanupPending {
            return .clearStaleKeys
        }

        switch markerRead {
        case .success:
            return containerKnowsMarker ? .markerPresent : .clearStaleKeys
        case .itemNotFound:
            return .bootstrapMarker
        case .accessDenied, .deviceLocked, .authenticationFailed, .otherError:
            return .retryLater
        }
    }

    /// Services eligible for the one-time `AfterFirstUnlockThisDeviceOnly`
    /// accessibility migration. Excludes services like `*.sharedContent` that
    /// intentionally keep `WhenUnlockedThisDeviceOnly`.
    static func accessibilityMigrationKeychainServices(primaryService: String) -> [String] {
        var seen = Set<String>()
        return ([primaryService, "\(primaryService).pushExt"] + additionalAccessibilityMigrationServices).filter {
            seen.insert($0).inserted
        }
    }

    /// Every generic-password service owned by this app for panic and reinstall
    /// deletion, including stricter-accessibility services like `*.sharedContent`.
    static func applicationOwnedKeychainServices(primaryService: String) -> [String] {
        var seen = Set<String>()
        return (
            accessibilityMigrationKeychainServices(primaryService: primaryService)
                + ["\(primaryService).sharedContent", "\(primaryService).appClipHandoff"]
                + cleanupOnlyAdditionalServices
        ).filter {
            seen.insert($0).inserted
        }
    }

    static func resolvedAppIdentifierPrefix(
        appIdentifierPrefix: String?,
        developmentTeamID: String?
    ) -> String? {
        if let rawPrefix = appIdentifierPrefix?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPrefix.isEmpty,
           !rawPrefix.contains("$(") {
            return rawPrefix.hasSuffix(".") ? rawPrefix : "\(rawPrefix)."
        }
        if let rawTeam = developmentTeamID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTeam.isEmpty,
           !rawTeam.contains("$("),
           rawTeam.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
            return "\(rawTeam)."
        }
        return nil
    }

    static func normalizedPushKeychainGroupSuffix(
        pushKeychainGroup: String?,
        primaryService: String
    ) -> String {
        if let rawGroup = pushKeychainGroup?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawGroup.isEmpty,
           !rawGroup.contains("$(") {
            return rawGroup
        }
        return "\(primaryService).push"
    }

    static func pushKeychainAccessGroup(
        primaryService: String,
        appIdentifierPrefix: String?
    ) -> String? {
        pushKeychainAccessGroup(
            primaryService: primaryService,
            appIdentifierPrefix: appIdentifierPrefix,
            developmentTeamID: nil,
            pushKeychainGroup: nil
        )
    }

    static func pushKeychainAccessGroup(
        primaryService: String,
        appIdentifierPrefix: String?,
        developmentTeamID: String?,
        pushKeychainGroup: String? = nil
    ) -> String? {
        guard let prefix = resolvedAppIdentifierPrefix(
            appIdentifierPrefix: appIdentifierPrefix,
            developmentTeamID: developmentTeamID
        ) else {
            return nil
        }
        let suffix = normalizedPushKeychainGroupSuffix(
            pushKeychainGroup: pushKeychainGroup,
            primaryService: primaryService
        )
        return "\(prefix)\(suffix)"
    }

    static func shareKeychainAccessGroup(
        primaryService: String,
        appIdentifierPrefix: String?,
        developmentTeamID: String? = nil,
        shareKeychainGroup: String? = nil
    ) -> String? {
        guard let prefix = resolvedAppIdentifierPrefix(
            appIdentifierPrefix: appIdentifierPrefix,
            developmentTeamID: developmentTeamID
        ) else {
            return nil
        }
        if let rawGroup = shareKeychainGroup?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawGroup.isEmpty,
           !rawGroup.contains("$(") {
            return "\(prefix)\(rawGroup)"
        }
        return "\(prefix)\(primaryService).share"
    }

    static func shareKeychainAccessGroup(
        primaryService: String,
        bundle: Bundle = .main
    ) -> String? {
        shareKeychainAccessGroup(
            primaryService: primaryService,
            appIdentifierPrefix: bundle.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
            developmentTeamID: bundle.object(forInfoDictionaryKey: "DevelopmentTeamID") as? String,
            shareKeychainGroup: bundle.object(forInfoDictionaryKey: "ShareKeychainGroup") as? String
        )
    }

    static func clipKeychainAccessGroup(
        primaryService: String,
        appIdentifierPrefix: String?,
        developmentTeamID: String? = nil,
        clipKeychainGroup: String? = nil
    ) -> String? {
        guard let prefix = resolvedAppIdentifierPrefix(
            appIdentifierPrefix: appIdentifierPrefix,
            developmentTeamID: developmentTeamID
        ) else {
            return nil
        }
        if let rawGroup = clipKeychainGroup?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawGroup.isEmpty,
           !rawGroup.contains("$(") {
            return "\(prefix)\(rawGroup)"
        }
        return "\(prefix)\(primaryService).Clip"
    }

    static func clipKeychainAccessGroup(
        primaryService: String,
        bundle: Bundle = .main
    ) -> String? {
        clipKeychainAccessGroup(
            primaryService: primaryService,
            appIdentifierPrefix: bundle.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
            developmentTeamID: bundle.object(forInfoDictionaryKey: "DevelopmentTeamID") as? String,
            clipKeychainGroup: bundle.object(forInfoDictionaryKey: "ClipKeychainGroup") as? String
        )
    }

    static func pushKeychainAccessGroup(
        primaryService: String,
        bundle: Bundle = .main
    ) -> String? {
        pushKeychainAccessGroup(
            primaryService: primaryService,
            appIdentifierPrefix: bundle.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
            developmentTeamID: bundle.object(forInfoDictionaryKey: "DevelopmentTeamID") as? String,
            pushKeychainGroup: bundle.object(forInfoDictionaryKey: "PushKeychainGroup") as? String
        )
    }

    #if os(iOS)
    /// Extracts the signed `<AppIdentifierPrefix>.` from an existing generic-password
    /// item's `kSecAttrAccessGroup` attribute when an Apple Developer account uses a
    /// legacy App ID prefix that differs from `DEVELOPMENT_TEAM`.
    static func discoverRuntimeAppIdentifierPrefix(bundleID: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else {
            return nil
        }
        let bundleSuffix = ".\(bundleID)"
        let pushSuffix = ".\(bundleID).push"
        for item in items {
            guard let group = item[kSecAttrAccessGroup as String] as? String,
                  !group.isEmpty else { continue }
            for suffix in [pushSuffix, bundleSuffix] where group.hasSuffix(suffix) {
                let prefix = String(group.dropLast(suffix.count - 1)) // includes trailing "."
                if prefix.count >= 2, !prefix.contains("$(") {
                    return prefix
                }
            }
        }
        return nil
    }
    #endif

    /// Runs every eligible service update even after one failure. Successful
    /// updates are idempotent, while returning false keeps the one-time flag
    /// unset so a later unlocked launch retries the incomplete migration.
    /// Excludes cleanup-only stricter-accessibility services (`*.sharedContent`).
    static func migrateAccessibilityForApplicationOwnedServices(
        primaryService: String,
        updateService: (String) -> OSStatus
    ) -> Bool {
        var completed = true
        for serviceName in accessibilityMigrationKeychainServices(
            primaryService: primaryService
        ) {
            let status = updateService(serviceName)
            if status != errSecSuccess && status != errSecItemNotFound {
                completed = false
            }
        }
        return completed
    }

    /// Deletes every declared service even after one failure. An empty scope
    /// is already clean, while any other status leaves the cleanup
    /// incomplete so its durable retry marker remains set.
    static func deleteApplicationOwnedKeychainServices(
        primaryService: String,
        deleteService: (String) -> OSStatus
    ) -> Bool {
        var completed = true
        for serviceName in applicationOwnedKeychainServices(
            primaryService: primaryService
        ) {
            let status = deleteService(serviceName)
            if status != errSecSuccess && status != errSecItemNotFound {
                completed = false
            }
        }
        return completed
    }

    /// The app currently has an application-group entitlement, not a
    /// keychain-access-group entitlement. Keep the historical group cleanup
    /// probe as best effort without making its expected -34018 response block
    /// panic recovery forever.
    static func completedApplicationGroupDelete(status: OSStatus) -> Bool {
        status == errSecSuccess
            || status == errSecItemNotFound
            || status == -34018
    }

    /// Bulk-deletes every declared keychain access group (historical app group,
    /// shared Push Notification Service Extension group, and shared Share
    /// Extension group) even after one failure so extension-shared secrets
    /// cannot survive uninstall/reinstall or panic wipe if enumeration misses them.
    static func deleteApplicationOwnedAccessGroups(
        appGroup: String,
        pushAccessGroup: String?,
        shareAccessGroup: String?,
        clipAccessGroup: String? = nil,
        deleteAccessGroup: (String) -> OSStatus
    ) -> Bool {
        var seen = Set<String>()
        let accessGroups = ([appGroup] + [pushAccessGroup, shareAccessGroup, clipAccessGroup].compactMap { $0 })
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        var completed = true
        for accessGroup in accessGroups {
            let status = deleteAccessGroup(accessGroup)
            if !completedApplicationGroupDelete(status: status) {
                completed = false
            }
        }
        return completed
    }

    #if os(iOS)

    private static let installMarkerAccount = "install_lifecycle_marker"
    private static let installMarkerDefaultsKey = "keychain.installLifecycleMarker.present"
    private static let installCleanupPendingDefaultsKey =
        "keychain.installLifecycleCleanup.pending"

    /// Clears any staged Share Extension envelope and its sealing key during
    /// iOS reinstall cleanup so stale handoff state cannot survive reinstall.
    /// Intentionally preserves any pending `AppClipHandoffStore` envelope so an
    /// App Clip session staged after a previous uninstall can still hand off
    /// cleanly to the reinstalled full app (explicit panic wipe clears both).
    static func clearSharedContentForReinstall(
        in defaults: UserDefaults? = nil,
        keyStore: SharedContentKeyStore? = nil
    ) {
        if defaults == nil {
            #if DEBUG
            if TestEnvironment.isRunningTests { return }
            #endif
        }
        guard let storeDefaults = defaults ?? BitchatApp.sharedUserDefaults() else { return }
        SharedContentStore(defaults: storeDefaults, keyStore: keyStore).discardAll()
    }

    /// Keychain items can survive app removal while the app container and its
    /// UserDefaults do not. The first version carrying this marker bootstraps
    /// without deleting existing users' identities. On a later reinstall, a
    /// surviving keychain marker plus a missing defaults marker proves the app
    /// container was replaced, so stale secrets are removed before use.
    @discardableResult
    private func reconcileInstallLifecycle() -> Bool {
        let defaults = UserDefaults.standard
        let containerKnowsMarker = defaults.bool(forKey: Self.installMarkerDefaultsKey)
        let cleanupPending = defaults.bool(
            forKey: Self.installCleanupPendingDefaultsKey
        )

        let markerRead = retrieveDataWithResult(forKey: Self.installMarkerAccount)
        switch Self.installLifecycleAction(
            containerKnowsMarker: containerKnowsMarker,
            cleanupPending: cleanupPending,
            markerRead: markerRead
        ) {
        case .markerPresent:
            defaults.set(true, forKey: Self.installMarkerDefaultsKey)
            return true

        case .bootstrapMarker:
            if case .success = saveDataWithResult(Data([1]), forKey: Self.installMarkerAccount) {
                defaults.set(true, forKey: Self.installMarkerDefaultsKey)
            }
            // A missing marker is the intentional bootstrap path for both a
            // fresh install and the first marker-carrying upgrade. Preserve
            // existing users' identities even if marker creation must retry
            // on a later construction.
            return true

        case .clearStaleKeys:
            // Establish a container-local retry latch before deleting the
            // surviving keychain marker. If the process exits or any keychain
            // operation fails, the next launch retries even when that marker
            // can no longer be read.
            defaults.set(true, forKey: Self.installCleanupPendingDefaultsKey)
            guard defaults.synchronize(),
                  defaults.bool(forKey: Self.installCleanupPendingDefaultsKey)
            else {
                SecureLogger.error(
                    "Could not persist reinstall keychain-cleanup intent",
                    category: .security
                )
                return false
            }

            guard deleteAllKeychainData(preservingAppClipHandoff: true) else {
                SecureLogger.error(
                    "Reinstall keychain cleanup incomplete; retry remains pending",
                    category: .security
                )
                return false
            }
            PushNotificationExtensionBridge.clearAll()
            Self.clearSharedContentForReinstall()

            defaults.set(true, forKey: Self.installMarkerDefaultsKey)
            defaults.removeObject(
                forKey: Self.installCleanupPendingDefaultsKey
            )
            guard defaults.synchronize(),
                  defaults.bool(forKey: Self.installMarkerDefaultsKey),
                  !defaults.bool(
                    forKey: Self.installCleanupPendingDefaultsKey
                  )
            else {
                // Preserve the fail-closed state in memory and make one more
                // best-effort persistence attempt before startup continues.
                defaults.set(
                    true,
                    forKey: Self.installCleanupPendingDefaultsKey
                )
                _ = defaults.synchronize()
                SecureLogger.error(
                    "Could not commit reinstall keychain-cleanup state; retry remains pending",
                    category: .security
                )
                return false
            }
            return true

        case .retryLater:
            // Do not guess that a temporarily unreadable marker is absent.
            // An established container may keep using ordinary protected-data
            // semantics: reads fail while locked and recover after unlock. A
            // container that has not committed the marker must stay blocked
            // until the marker becomes readable and this state machine can
            // distinguish bootstrap from reinstall.
            return containerKnowsMarker
        }
    }

    /// One-time upgrade of items created under WhenUnlocked. New saves get
    /// the right class on their own (saves are delete-then-add), but the
    /// long-lived identity keys are written once and would otherwise stay
    /// unreadable while the device is locked.
    private func migrateAccessibilityIfNeeded() {
        let flag = "keychain.accessibility.afterFirstUnlockThisDeviceOnly.migrated"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }

        let update: [String: Any] = [
            kSecAttrAccessible as String: Self.itemAccessibility
        ]
        let completed = Self.migrateAccessibilityForApplicationOwnedServices(
            primaryService: service
        ) { serviceName in
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName
            ]
            return SecItemUpdate(
                query as CFDictionary,
                update as CFDictionary
            )
        }
        if completed {
            // Missing services on a fresh install are terminal, but the flag is
            // set only after every application-owned service was considered.
            UserDefaults.standard.set(true, forKey: flag)
            SecureLogger.info(
                "Keychain accessibility migrated to AfterFirstUnlockThisDeviceOnly",
                category: .keychain
            )
        } else {
            // Likely errSecInteractionNotAllowed (relaunched while locked) —
            // leave the flag unset so the next launch retries.
            SecureLogger.warning(
                "Keychain accessibility migration deferred for at least one application-owned service",
                category: .keychain
            )
        }
    }
    #endif

    private func installAccessAllowed() -> Bool {
        #if os(iOS)
        return installAccessGate.allowsAccess { [self] in
            guard reconcileInstallLifecycle() else { return false }
            migrateAccessibilityIfNeeded()
            return true
        }
        #else
        return true
        #endif
    }

    // MARK: - Identity Keys
    
    func saveIdentityKey(_ keyData: Data, forKey key: String) -> Bool {
        guard installAccessAllowed() else {
            SecureLogger.logKeyOperation(.save, keyType: key, success: false)
            return false
        }
        let fullKey = "identity_\(key)"
        let result = saveData(keyData, forKey: fullKey)
        SecureLogger.logKeyOperation(.save, keyType: key, success: result)
        return result
    }
    
    func getIdentityKey(forKey key: String) -> Data? {
        guard installAccessAllowed() else { return nil }
        let fullKey = "identity_\(key)"
        return retrieveData(forKey: fullKey)
    }
    
    func deleteIdentityKey(forKey key: String) -> Bool {
        guard installAccessAllowed() else {
            SecureLogger.logKeyOperation(.delete, keyType: key, success: false)
            return false
        }
        let result = delete(forKey: "identity_\(key)")
        SecureLogger.logKeyOperation(.delete, keyType: key, success: result)
        return result
    }

    func deleteIdentityKeys(withPrefix prefix: String) -> Bool {
        guard installAccessAllowed() else { return false }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: AnyObject?
        let status = performSecItemWithAccessGroupFallback { withAccessGroup in
            var q = base
            if withAccessGroup { q[kSecAttrAccessGroup as String] = appGroup }
            return SecItemCopyMatching(q as CFDictionary, &result)
        }
        if status == errSecItemNotFound { return true }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            SecureLogger.error(NSError(domain: "Keychain", code: Int(status)),
                               context: "Unable to list identity keys for prefix deletion", category: .keychain)
            return false
        }

        var allDeleted = true
        for account in Self.identityAccounts(in: items, withPrefix: prefix) {
            allDeleted = delete(forKey: account) && allDeleted
        }
        return allDeleted
    }

    /// Account names of the identity keys in `items` whose key name starts with `prefix`.
    static func identityAccounts(in items: [[String: Any]], withPrefix prefix: String) -> [String] {
        let fullPrefix = "identity_\(prefix)"
        return items
            .compactMap { $0[kSecAttrAccount as String] as? String }
            .filter { $0.hasPrefix(fullPrefix) }
    }

    // MARK: - BCH-01-009: Methods with Proper Error Classification

    /// Get identity key with detailed result for proper error handling
    /// Distinguishes between missing keys (expected) and critical failures
    func getIdentityKeyWithResult(forKey key: String) -> KeychainReadResult {
        guard installAccessAllowed() else { return .accessDenied }
        let fullKey = "identity_\(key)"
        return retrieveDataWithResult(forKey: fullKey)
    }

    /// Save identity key with detailed result and retry logic for transient errors
    func saveIdentityKeyWithResult(_ keyData: Data, forKey key: String) -> KeychainSaveResult {
        guard installAccessAllowed() else { return .accessDenied }
        let fullKey = "identity_\(key)"
        return saveDataWithResult(keyData, forKey: fullKey)
    }

    private func upsertItem(
        matchQuery: [String: Any],
        attributesToUpdate: [String: Any],
        addAttributes: [String: Any],
        useAccessGroupFallback: Bool
    ) -> OSStatus {
        func run(_ op: (Bool) -> OSStatus) -> OSStatus {
            useAccessGroupFallback ? performSecItemWithAccessGroupFallback(op) : op(false)
        }
        func update(addAccessGroup: Bool) -> OSStatus {
            var q = matchQuery
            if addAccessGroup { q[kSecAttrAccessGroup as String] = appGroup }
            return SecItemUpdate(q as CFDictionary, attributesToUpdate as CFDictionary)
        }
        func add(addAccessGroup: Bool) -> OSStatus {
            var q = addAttributes
            if addAccessGroup { q[kSecAttrAccessGroup as String] = appGroup }
            return SecItemAdd(q as CFDictionary, nil)
        }

        // Prefer atomic SecItemUpdate (1 XPC) over delete+add (2-4 XPCs), falling
        // back to SecItemAdd only when the item does not yet exist.
        var status = run(update(addAccessGroup:))
        if status == errSecItemNotFound {
            status = run(add(addAccessGroup:))
            if status == errSecDuplicateItem {
                status = run(update(addAccessGroup:))
            }
        }
        return status
    }

    private func upsertDefaultServiceItem(_ data: Data, forKey key: String) -> OSStatus {
        let matchBase: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: service
        ]
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: Self.itemAccessibility,
            kSecAttrLabel as String: "bitchat-\(key)"
        ]
        var addBase = matchBase
        addBase[kSecValueData as String] = data
        addBase[kSecAttrAccessible as String] = Self.itemAccessibility
        addBase[kSecAttrLabel as String] = "bitchat-\(key)"
        #if os(macOS)
        addBase[kSecAttrSynchronizable as String] = false
        #endif
        return upsertItem(
            matchQuery: matchBase,
            attributesToUpdate: attributesToUpdate,
            addAttributes: addBase,
            useAccessGroupFallback: true
        )
    }

    /// Internal method to save data with detailed result and retry for transient errors
    private func saveDataWithResult(_ data: Data, forKey key: String, retryCount: Int = 2) -> KeychainSaveResult {
        let status = upsertDefaultServiceItem(data, forKey: key)

        // Classify the result
        let result = classifySaveStatus(status)

        // Log all outcomes consistently
        switch result {
        case .success:
            SecureLogger.debug("Keychain save succeeded for key: \(key)", category: .keychain)
        case .duplicateItem:
            SecureLogger.warning("Keychain save found duplicate for key: \(key)", category: .keychain)
        case .accessDenied:
            SecureLogger.error(NSError(domain: "Keychain", code: Int(status)),
                               context: "Keychain access denied for key: \(key)", category: .keychain)
        case .deviceLocked:
            SecureLogger.warning("Device locked during keychain save for key: \(key)", category: .keychain)
        case .storageFull:
            SecureLogger.error(NSError(domain: "Keychain", code: Int(status)),
                               context: "Keychain storage full for key: \(key)", category: .keychain)
        case .otherError(let code):
            SecureLogger.error(NSError(domain: "Keychain", code: Int(code)),
                               context: "Keychain save failed for key: \(key)", category: .keychain)
        }

        // Retry transient errors with exponential backoff off the main thread
        // (never stall UI rendering with blocking usleep on @MainActor).
        if result.isRecoverableError && retryCount > 0 {
            if !Thread.isMainThread {
                let delayMs = UInt32((3 - retryCount) * 100) // 100ms, 200ms backoff
                usleep(delayMs * 1000)
            }
            SecureLogger.debug("Retrying keychain save for key: \(key), attempts remaining: \(retryCount)", category: .keychain)
            return saveDataWithResult(data, forKey: key, retryCount: retryCount - 1)
        }

        return result
    }

    /// Internal method to retrieve data with detailed result
    private func retrieveDataWithResult(forKey key: String) -> KeychainReadResult {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = performSecItemWithAccessGroupFallback { withAccessGroup in
            var q = base
            if withAccessGroup { q[kSecAttrAccessGroup as String] = appGroup }
            return SecItemCopyMatching(q as CFDictionary, &result)
        }

        // Classify the result
        let readResult = classifyReadStatus(status, data: result as? Data)

        // Log all outcomes consistently
        switch readResult {
        case .success:
            SecureLogger.debug("Keychain read succeeded for key: \(key)", category: .keychain)
        case .itemNotFound:
            // Expected case - no logging needed for missing keys
            break
        case .accessDenied:
            SecureLogger.error(NSError(domain: "Keychain", code: Int(status)),
                               context: "Keychain access denied for key: \(key)", category: .keychain)
        case .deviceLocked:
            SecureLogger.warning("Device locked during keychain read for key: \(key)", category: .keychain)
        case .authenticationFailed:
            SecureLogger.warning("Authentication failed for keychain read of key: \(key)", category: .keychain)
        case .otherError(let code):
            SecureLogger.error(NSError(domain: "Keychain", code: Int(code)),
                               context: "Keychain read failed for key: \(key)", category: .keychain)
        }

        return readResult
    }

    /// Classify keychain read status into meaningful categories
    private func classifyReadStatus(_ status: OSStatus, data: Data?) -> KeychainReadResult {
        switch status {
        case errSecSuccess:
            if let data = data {
                return .success(data)
            }
            return .otherError(status)
        case errSecItemNotFound:
            return .itemNotFound
        case errSecInteractionNotAllowed:
            // Device is locked or in a state that doesn't allow keychain access
            return .deviceLocked
        case errSecAuthFailed:
            return .authenticationFailed
        case -34018: // errSecMissingEntitlement
            return .accessDenied
        case errSecNotAvailable:
            return .accessDenied
        default:
            return .otherError(status)
        }
    }

    /// Classify keychain save status into meaningful categories
    private func classifySaveStatus(_ status: OSStatus) -> KeychainSaveResult {
        switch status {
        case errSecSuccess:
            return .success
        case errSecDuplicateItem:
            return .duplicateItem
        case errSecInteractionNotAllowed:
            return .deviceLocked
        case -34018: // errSecMissingEntitlement
            return .accessDenied
        case errSecNotAvailable:
            return .accessDenied
        case errSecDiskFull:
            return .storageFull
        default:
            return .otherError(status)
        }
    }

    // MARK: - Generic Operations
    
    private func saveData(_ data: Data, forKey key: String) -> Bool {
        let status = upsertDefaultServiceItem(data, forKey: key)
        if status == errSecSuccess { return true }
        if status == -34018 {
            SecureLogger.error(NSError(domain: "Keychain", code: -34018), context: "Missing keychain entitlement", category: .keychain)
        } else if status != errSecDuplicateItem {
            SecureLogger.error(NSError(domain: "Keychain", code: Int(status)), context: "Error saving to keychain", category: .keychain)
        }
        return false
    }
    
    private func retrieveData(forKey key: String) -> Data? {
        guard case .success(let data) = retrieveDataWithResult(forKey: key) else {
            return nil
        }
        return data
    }
    
    private func delete(forKey key: String) -> Bool {
        // Base delete query
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: service
        ]

        let status = performSecItemWithAccessGroupFallback { withAccessGroup in
            var q = base
            if withAccessGroup { q[kSecAttrAccessGroup as String] = appGroup }
            return SecItemDelete(q as CFDictionary)
        }
        return status == errSecSuccess || status == errSecItemNotFound
    }
    
    // MARK: - Cleanup

    // Delete ALL keychain data for panic mode
    func deleteAllKeychainData() -> Bool {
        deleteAllKeychainData(preservingAppClipHandoff: false)
    }

    private func deleteAllKeychainData(preservingAppClipHandoff: Bool) -> Bool {
        SecureLogger.warning("Panic mode - deleting all keychain data", category: .security)

        let appClipHandoffServices: Set<String> = [
            "\(service).appClipHandoff",
            "chat.bitchat.appClipHandoff"
        ]
        var ownedServices = Set(
            Self.applicationOwnedKeychainServices(
                primaryService: service
            )
        )
        if preservingAppClipHandoff {
            ownedServices.subtract(appClipHandoffServices)
        }
        let pushAccessGroup = Self.pushKeychainAccessGroup(primaryService: service)
        let shareAccessGroup = Self.shareKeychainAccessGroup(primaryService: service)
        let clipAccessGroup = preservingAppClipHandoff ? nil : Self.clipKeychainAccessGroup(primaryService: service)
        var enumerationCompleted = true
        let searchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true
        ]
        var result: AnyObject?
        let searchStatus = SecItemCopyMatching(
            searchQuery as CFDictionary,
            &result
        )
        switch searchStatus {
        case errSecSuccess:
            guard let items = result as? [[String: Any]] else {
                enumerationCompleted = false
                SecureLogger.error(
                    "Unable to decode application-owned keychain inventory",
                    category: .security
                )
                break
            }

            // Preserve the access-group sweep for custom services that are
            // not yet in the declared legacy-service list.
            for item in items {
                let account =
                    item[kSecAttrAccount as String] as? String ?? ""
                let itemService =
                    item[kSecAttrService as String] as? String ?? ""
                let accessGroup =
                    item[kSecAttrAccessGroup as String] as? String
                guard accessGroup == appGroup
                        || (pushAccessGroup != nil && accessGroup == pushAccessGroup)
                        || (shareAccessGroup != nil && accessGroup == shareAccessGroup)
                        || (clipAccessGroup != nil && accessGroup == clipAccessGroup)
                        || ownedServices.contains(itemService)
                else {
                    continue
                }

                var deleteQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword
                ]
                if !account.isEmpty {
                    deleteQuery[kSecAttrAccount as String] = account
                }
                if !itemService.isEmpty {
                    deleteQuery[kSecAttrService as String] = itemService
                }
                if let accessGroup,
                   !accessGroup.isEmpty,
                   accessGroup != "test" {
                    deleteQuery[kSecAttrAccessGroup as String] = accessGroup
                }

                let status = SecItemDelete(deleteQuery as CFDictionary)
                if status != errSecSuccess && status != errSecItemNotFound {
                    enumerationCompleted = false
                    SecureLogger.error(
                        NSError(domain: "Keychain", code: Int(status)),
                        context: "Unable to delete enumerated application-owned keychain item",
                        category: .keychain
                    )
                }
            }

        case errSecItemNotFound:
            break

        default:
            enumerationCompleted = false
            SecureLogger.error(
                NSError(domain: "Keychain", code: Int(searchStatus)),
                context: "Unable to enumerate application-owned keychain items",
                category: .keychain
            )
        }

        // Bulk deletion by every application-owned service is authoritative
        // and idempotent. It also verifies that every known service scope is
        // empty even when the inventory pass found no items.
        let servicesCompleted =
            Self.deleteApplicationOwnedKeychainServices(
                primaryService: service
            ) { serviceName in
                if preservingAppClipHandoff && appClipHandoffServices.contains(serviceName) {
                    return errSecSuccess
                }
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: serviceName
                ]
                let status = SecItemDelete(query as CFDictionary)
                if status != errSecSuccess && status != errSecItemNotFound {
                    SecureLogger.error(
                        NSError(domain: "Keychain", code: Int(status)),
                        context: "Unable to delete application-owned keychain service \(serviceName)",
                        category: .keychain
                    )
                }
                return status
            }

        // Bulk-delete the historical app-group scope plus the shared Push
        // Notification Service Extension (`*.push`) and Share Extension
        // (`*.share`) keychain access groups so mirrored/staged extension keys
        // can never survive uninstall/reinstall or panic wipe even if
        // enumeration misses them.
        let groupCompleted = Self.deleteApplicationOwnedAccessGroups(
            appGroup: appGroup,
            pushAccessGroup: pushAccessGroup,
            shareAccessGroup: shareAccessGroup,
            clipAccessGroup: clipAccessGroup
        ) { accessGroup in
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccessGroup as String: accessGroup
            ]
            let status = SecItemDelete(query as CFDictionary)
            if !Self.completedApplicationGroupDelete(status: status) {
                SecureLogger.error(
                    NSError(domain: "Keychain", code: Int(status)),
                    context: "Unable to delete keychain access-group items for \(accessGroup)",
                    category: .keychain
                )
            }
            return status
        }

        var markerCompleted = true
        #if os(iOS)
        // The non-secret marker is intentionally recreated after a panic so a
        // later uninstall/reinstall can still be distinguished from an in-place
        // upgrade. Do not commit the container-side marker here: reinstall
        // reconciliation may still need to retry an incomplete cleanup.
        if case .success = saveDataWithResult(
            Data([1]),
            forKey: Self.installMarkerAccount
        ) {
            markerCompleted = true
        } else {
            markerCompleted = false
            SecureLogger.error(
                "Unable to restore install-lifecycle keychain marker",
                category: .security
            )
        }
        #endif

        let completed =
            enumerationCompleted
            && servicesCompleted
            && groupCompleted
            && markerCompleted
        if completed {
            SecureLogger.warning(
                "Panic mode keychain cleanup completed",
                category: .keychain
            )
        } else {
            SecureLogger.error(
                "Panic mode keychain cleanup incomplete",
                category: .security
            )
        }
        return completed
    }
    
    // MARK: - Security Utilities
    
    /// Securely clear sensitive data from memory
    func secureClear(_ data: inout Data) {
        _ = data.withUnsafeMutableBytes { bytes in
            // Use volatile memset to prevent compiler optimization
            memset_s(bytes.baseAddress, bytes.count, 0, bytes.count)
        }
        data = Data() // Clear the data object
    }
    
    // MARK: - Debug

    func verifyIdentityKeyExists() -> Bool {
        guard installAccessAllowed() else { return false }
        let key = "identity_noiseStaticKey"
        return retrieveData(forKey: key) != nil
    }

    // MARK: - Generic Data Storage (consolidated from KeychainHelper)

    /// Save data with a custom service name
    func save(key: String, data: Data, service customService: String, accessible: CFString?) {
        guard installAccessAllowed() else { return }
        let accessibility = accessible ?? Self.itemAccessibility
        let primaryKeyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: customService,
            kSecAttrAccount as String: key
        ]
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessibility
        ]
        var addQuery = primaryKeyQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = accessibility
        addQuery[kSecAttrSynchronizable as String] = false

        let status = upsertItem(
            matchQuery: primaryKeyQuery,
            attributesToUpdate: attributesToUpdate,
            addAttributes: addQuery,
            useAccessGroupFallback: false
        )
        if status != errSecSuccess {
            SecureLogger.error(
                NSError(domain: "Keychain", code: Int(status)),
                context: "Unable to save custom-service keychain item",
                category: .keychain
            )
        }
    }

    /// Load data from a custom service
    func load(key: String, service customService: String) -> Data? {
        guard case .success(let data) = loadWithResult(key: key, service: customService) else {
            return nil
        }
        return data
    }

    /// Load custom-service data without collapsing `itemNotFound` and
    /// protected-data/keychain failures into the same nil result.
    func loadWithResult(key: String, service customService: String) -> KeychainReadResult {
        guard installAccessAllowed() else { return .accessDenied }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: customService,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return classifyReadStatus(status, data: result as? Data)
    }

    /// Delete data from a custom service
    func delete(key: String, service customService: String) {
        guard installAccessAllowed() else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: customService,
            kSecAttrAccount as String: key
        ]

        SecItemDelete(query as CFDictionary)
    }

    /// Delete every item stored under a custom service
    func deleteAll(service customService: String) {
        guard installAccessAllowed() else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: customService
        ]
        SecItemDelete(query as CFDictionary)
    }
}
