//
// NotificationServiceProcessor.swift
// bitchat / bitchatNotificationServiceExtension
//
// Zero-knowledge on-device push notification decryption, preview sanitization,
// alert-text hardening, and ChaCha20-Poly1305 handoff sealing shared between
// the Notification Service Extension and unit tests.
//
// This is free and unencumbered software released into the public domain.
//

import BitSecp256k1
import Compression
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif
import Foundation
import UserNotifications

enum NotificationServiceProcessor {
    static let defaultBundleID = "chat.bitchat"
    static let fallbackTitle = "bitchat"
    static var fallbackBody: String {
        localized("push.fallback.new_private_message", fallback: "New private message")
    }
    static var suppressedFallbackBody: String {
        localized("push.fallback.sync_activity", fallback: "Activity updated")
    }
    static let genericPrivateThreadID = "bitchat-private"
    static let suppressedThreadID = "bitchat-sync"

    static func localized(_ key: String, fallback: String, bundle: Bundle = .main) -> String {
        NSLocalizedString(key, tableName: nil, bundle: bundle, value: fallback, comment: "")
    }

    static let hidePreviewsKey = "pushExt.hideMessagePreviews"
    static let persistHistoryKey = "pushExt.persistPrivateHistory"
    static let peerNamesKey = "pushExt.peerNames"
    static let peerIDsKey = "pushExt.peerIDs"
    static let blockedPubkeysKey = "pushExt.blockedPubkeys"
    static let mutedPubkeysKey = "pushExt.mutedPubkeys"
    static let deliveredEventIDsKey = "pushExt.deliveredEventIDs"
    static let seenEventIDsKey = "pushExt.seenEventIDs"
    static let suppressedRequestIDsKey = "pushExt.suppressedRequestIDs"
    static let pendingHandoffsKey = "pushExt.pendingHandoffs"
    static let sealedMetadataKey = "pushExt.sealedMetadata"
    static let panicGenerationKey = "pushExt.panicGeneration"
    static let maxSuppressedRequestIDs = 64

    struct SealedExtensionMetadata: Codable, Equatable, Sendable {
        var peerNames: [String: String]
        var peerIDs: [String: String]
        var blockedPubkeys: [String]
        var mutedPubkeys: [String]
        var ephemeralPubkeys: [String]

        init(
            peerNames: [String: String] = [:],
            peerIDs: [String: String] = [:],
            blockedPubkeys: [String] = [],
            mutedPubkeys: [String] = [],
            ephemeralPubkeys: [String] = []
        ) {
            self.peerNames = peerNames
            self.peerIDs = peerIDs
            self.blockedPubkeys = blockedPubkeys
            self.mutedPubkeys = mutedPubkeys
            self.ephemeralPubkeys = ephemeralPubkeys
        }

        enum CodingKeys: String, CodingKey {
            case peerNames, peerIDs, blockedPubkeys, mutedPubkeys, ephemeralPubkeys
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            peerNames = try c.decodeIfPresent([String: String].self, forKey: .peerNames) ?? [:]
            peerIDs = try c.decodeIfPresent([String: String].self, forKey: .peerIDs) ?? [:]
            blockedPubkeys = try c.decodeIfPresent([String].self, forKey: .blockedPubkeys) ?? []
            mutedPubkeys = try c.decodeIfPresent([String].self, forKey: .mutedPubkeys) ?? []
            ephemeralPubkeys = try c.decodeIfPresent([String].self, forKey: .ephemeralPubkeys) ?? []
        }
    }

    static let maxDeliveredEventIDs = 256
    static let maxPendingHandoffs = 16
    static let handoffTTLSeconds = 24 * 60 * 60
    /// NIP-44 v2 maximum valid base64 ciphertext length is 87,472 bytes (65,535-byte plaintext).
    static let maxCiphertextBytes = 87_472
    static let maxPlaintextBytes = 16 * 1024
    static let maxRumorLookbackSeconds = 86_400
    static let maxRumorClockSkewSeconds = 900
    static let maxEventTags = 64
    static let maxEventTagValues = 16
    static let maxEventTagValueBytes = 1024

    static let strippedUntrustedUserInfoKeys: [String] = [
        "senderNostrPubkey",
        "rumorID",
        "rumorTimestamp",
        "decryptedContent",
        "peerID",
        "bitchat_handoff_id",
        "bitchat_silent_control",
        "gw_oversized"
    ]

    struct PendingAuthenticatedHandoff: Codable, Equatable {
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
    }

    struct DecryptedPushDM: Equatable {
        let recipientPubkeyHex: String
        let senderPubkeyHex: String
        let rumorID: String?
        let embeddedMessageID: String?
        let createdAt: Int?
        let fullContent: String?
        let previewText: String?
        let isSilentControl: Bool
        let isBitChatEmbedded: Bool
        let isLegacyV2: Bool
        let isGroupMessage: Bool

        init(
            recipientPubkeyHex: String,
            senderPubkeyHex: String,
            rumorID: String?,
            embeddedMessageID: String?,
            createdAt: Int?,
            fullContent: String?,
            previewText: String?,
            isSilentControl: Bool,
            isBitChatEmbedded: Bool = false,
            isLegacyV2: Bool = false,
            isGroupMessage: Bool = false
        ) {
            self.recipientPubkeyHex = recipientPubkeyHex
            self.senderPubkeyHex = senderPubkeyHex
            self.rumorID = rumorID
            self.embeddedMessageID = embeddedMessageID
            self.createdAt = createdAt
            self.fullContent = fullContent
            self.previewText = previewText
            self.isSilentControl = isSilentControl
            self.isBitChatEmbedded = isBitChatEmbedded
            self.isLegacyV2 = isLegacyV2
            self.isGroupMessage = isGroupMessage
        }
    }

    /// Resolves the App Group ID while rejecting unexpanded Xcode build-setting placeholders
    /// such as `$(APP_GROUP_ID)`.
    static func resolveAppGroupID(infoValue: String?, fallbackBundleID: String = defaultBundleID) -> String {
        if let raw = infoValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           !raw.contains("$(") {
            return raw
        }
        return "group.\(fallbackBundleID)"
    }

    /// Resolves the shared push Keychain access group (`<TeamID>.<PushKeychainGroup>`).
    /// `$(AppIdentifierPrefix)` is not expanded in `Info.plist` by Xcode, so builds pass
    /// `DevelopmentTeamID` (`$(DEVELOPMENT_TEAM)`) and `PushKeychainGroup` (`$(PUSH_KEYCHAIN_GROUP)`).
    static func resolvePushKeychainAccessGroup(
        mainBundleID: String,
        appIdentifierPrefix: String?,
        developmentTeamID: String?,
        pushKeychainGroup: String?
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
        let suffix: String
        if let rawGroup = pushKeychainGroup?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawGroup.isEmpty,
           !rawGroup.contains("$(") {
            suffix = rawGroup
        } else {
            suffix = "\(mainBundleID).push"
        }
        return "\(prefix)\(suffix)"
    }

    /// Returns whether the Notification Service Extension is entitled to
    /// `com.apple.developer.usernotifications.filtering`.
    /// Accepts either a plist Boolean (`true`/`false`) or an expanded Xcode build-setting
    /// string (`YES`/`NO`, `true`/`false`, `1`/`0`), failing closed on unexpanded `$(...)`
    /// placeholders. Without that restricted entitlement, passing an empty
    /// `UNNotificationContent()` causes iOS to reject the modification and display the
    /// original loud APNs alert.
    static func supportsNotificationFiltering(infoValue: Any?) -> Bool {
        if let boolValue = infoValue as? Bool {
            return boolValue
        }
        guard let raw = (infoValue as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.contains("$(") else {
            return false
        }
        switch raw.lowercased() {
        case "true", "yes", "1":
            return true
        default:
            return false
        }
    }

    /// Resolves the main app bundle ID from an extension's bundle identifier
    /// (e.g. `com.example.bitchat.NotificationServiceExtension` -> `com.example.bitchat`).
    static func resolveMainBundleID(extensionBundleID: String?) -> String {
        guard let extID = extensionBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !extID.isEmpty,
              !extID.contains("$(") else {
            return defaultBundleID
        }
        if let dot = extID.lastIndex(of: ".") {
            let parent = String(extID[..<dot])
            if !parent.isEmpty {
                return parent
            }
        }
        return extID
    }

    private final class ScopedLockRegistry: @unchecked Sendable {
        private let registryLock = NSLock()
        private var locks: [String: NSLock] = [:]

        func lock(forKey key: String) -> NSLock {
            registryLock.withLock {
                if let existing = locks[key] {
                    return existing
                }
                let created = NSLock()
                locks[key] = created
                return created
            }
        }
    }

    private static let sharedLockRegistry = ScopedLockRegistry()
    private static let isRunningTests: Bool = {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        return NSClassFromString("XCTestCase") != nil
            || env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || Bundle.main.bundlePath.hasSuffix(".xctest")
            || ProcessInfo.processInfo.processName.contains("swiftpm-testing-helper")
            || env["GITHUB_ACTIONS"] != nil
            || env["CI"] != nil
        #else
        return false
        #endif
    }()

    static func defaultLockFileURL(appGroupID: String) -> URL? {
        #if DEBUG
        if isRunningTests { return nil }
        #endif
        return FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent(".pushExt.lock", isDirectory: false)
    }

    private static func canonicalLockPath(for url: URL) -> String {
        let standardized = url.standardized
        guard standardized.isFileURL else { return standardized.path }
        let fm = FileManager.default
        if fm.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath().standardized.path
        }
        var current = standardized
        var trailingComponents: [String] = []
        while current.path != "/" {
            let component = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            trailingComponents.append(component)
            current = parent
            if fm.fileExists(atPath: current.path) {
                var resolved = current.resolvingSymlinksInPath()
                let reversed = Array(trailingComponents.reversed())
                for (index, trailing) in reversed.enumerated() {
                    let isLast = index == reversed.count - 1
                    resolved.appendPathComponent(
                        trailing,
                        isDirectory: isLast ? standardized.hasDirectoryPath : true
                    )
                }
                return resolved.standardized.path
            }
        }
        return standardized.resolvingSymlinksInPath().standardized.path
    }

    private static func lockKey(defaults: UserDefaults?, lockFileURL: URL?) -> String {
        if let lockFileURL {
            return "file:\(canonicalLockPath(for: lockFileURL))"
        }
        if let defaults {
            return "defaults:\(UInt(bitPattern: ObjectIdentifier(defaults)))"
        }
        return "default"
    }

    enum SharedStateLockResult<T> {
        case acquired(T)
        case lockFailed
    }

    /// Serializes shared App Group push state across both in-process threads
    /// and separate OS processes (`bitchat` vs `bitchatNotificationServiceExtension`).
    /// Fails closed (returns `.lockFailed`) when a configured `lockFileURL` cannot
    /// be opened or locked with `flock`.
    static func withSharedStateLock<T>(
        defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil,
        _ body: (Int32) throws -> T
    ) rethrows -> SharedStateLockResult<T> {
        try withSharedStateLockCore(defaults: defaults, lockFileURL: lockFileURL, maxWait: nil) { lockFD in
            guard let lockFD else {
                return .lockFailed
            }
            return .acquired(try body(lockFD))
        }
    }

    /// How long a caller that must not stall waits for another process to
    /// release the lock file before it goes ahead without it.
    static let boundedLockWait: TimeInterval = 0.25
    private static let lockRetryMicroseconds: useconds_t = 5_000

    /// Variant for work that must neither stall nor be skipped: panic-wipe
    /// cleanup (`clearAll`) and privacy-tightening preference writes. It still
    /// runs under the in-process `NSLock`, with a `nil` descriptor when the
    /// lock file cannot be opened or locked, or when another process holds it
    /// for longer than `maxWait`.
    ///
    /// A body that runs without the lock file must change its marker (the
    /// panic generation or a preference) before it removes data. The
    /// extension reads both again after its own writes and takes them back
    /// when either changed, so a holder that was stalled inside its commit
    /// cannot put removed data back.
    static func withSharedStateLockAllowingFailure<T>(
        defaults: UserDefaults? = nil,
        lockFileURL: URL? = nil,
        maxWait: TimeInterval = boundedLockWait,
        _ body: (Int32?) throws -> T
    ) rethrows -> T {
        try withSharedStateLockCore(
            defaults: defaults,
            lockFileURL: lockFileURL,
            maxWait: maxWait,
            body
        )
    }

    private static func withSharedStateLockCore<T>(
        defaults: UserDefaults?,
        lockFileURL: URL?,
        maxWait: TimeInterval?,
        _ body: (Int32?) throws -> T
    ) rethrows -> T {
        let lock = sharedLockRegistry.lock(
            forKey: lockKey(defaults: defaults, lockFileURL: lockFileURL)
        )
        lock.lock()
        defer { lock.unlock() }

        guard let lockFileURL else {
            return try body(-1)
        }
        let fd = openSharedLockFile(at: lockFileURL)
        guard fd >= 0 else {
            return try body(nil)
        }
        guard lockFile(fd, maxWait: maxWait) else {
            close(fd)
            return try body(nil)
        }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        return try body(fd)
    }

    /// Takes the exclusive `flock`. With `maxWait == nil` it blocks until the
    /// holder releases. Otherwise it polls without blocking and gives up once
    /// `maxWait` has passed, so a stalled holder cannot hold the caller up.
    private static func lockFile(_ fd: Int32, maxWait: TimeInterval?) -> Bool {
        guard let maxWait else {
            while flock(fd, LOCK_EX) != 0 {
                if errno == EINTR {
                    continue
                }
                return false
            }
            return true
        }
        let waitNanoseconds = UInt64(max(0, maxWait) * 1_000_000_000)
        let deadline = DispatchTime.now().uptimeNanoseconds &+ waitNanoseconds
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR {
                continue
            }
            guard code == EWOULDBLOCK, DispatchTime.now().uptimeNanoseconds < deadline else {
                return false
            }
            usleep(lockRetryMicroseconds)
        }
        return true
    }

    private static func openSharedLockFile(at url: URL) -> Int32 {
        let path = url.path
        var exclusiveFD = open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        if exclusiveFD < 0 && errno == ENOENT {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            exclusiveFD = open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        }
        if exclusiveFD >= 0 {
            #if os(iOS)
            // Keep the lock file accessible when the extension wakes while locked.
            _ = try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: path
            )
            #endif
            return exclusiveFD
        }
        return open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    }

    private static func readLockFileGeneration(fd: Int32) -> UInt64 {
        guard fd >= 0 else { return 0 }
        var raw: UInt64 = 0
        let bytesRead = withUnsafeMutableBytes(of: &raw) { buf in
            pread(fd, buf.baseAddress, buf.count, 0)
        }
        guard bytesRead == MemoryLayout<UInt64>.size else { return 0 }
        return UInt64(littleEndian: raw)
    }

    private static func writeLockFileGeneration(_ generation: UInt64, fd: Int32) {
        guard fd >= 0 else { return }
        var le = generation.littleEndian
        _ = withUnsafeBytes(of: &le) { buf in
            pwrite(fd, buf.baseAddress, buf.count, 0)
        }
    }

    static func readPanicGenerationLocked(from sharedDefaults: UserDefaults?, lockFileFD: Int32) -> UInt64 {
        let defaultsGen = (sharedDefaults?.object(forKey: panicGenerationKey) as? NSNumber)?.uint64Value ?? 0
        let fileGen = readLockFileGeneration(fd: lockFileFD)
        return max(defaultsGen, fileGen)
    }

    @discardableResult
    static func advancePanicGenerationLocked(in sharedDefaults: UserDefaults?, lockFileFD: Int32) -> UInt64 {
        let current = readPanicGenerationLocked(from: sharedDefaults, lockFileFD: lockFileFD)
        var next = current &+ 1
        if next == 0 { next = 1 }
        writeLockFileGeneration(next, fd: lockFileFD)
        sharedDefaults?.set(NSNumber(value: next), forKey: panicGenerationKey)
        return next
    }

    static func currentPanicGeneration(
        in sharedDefaults: UserDefaults?,
        lockFileURL: URL? = nil
    ) -> UInt64 {
        let result = withSharedStateLock(defaults: sharedDefaults, lockFileURL: lockFileURL) { lockFD in
            _ = sharedDefaults?.synchronize()
            return readPanicGenerationLocked(from: sharedDefaults, lockFileFD: lockFD)
        }
        switch result {
        case .acquired(let generation):
            return generation
        case .lockFailed:
            return 0
        }
    }

    /// Strips untrusted gateway userInfo keys and resets alert text and thread grouping
    /// to safe generic fallbacks so rogue gateways cannot spoof banners or threads.
    static func sanitizeUntrustedContent(_ mutable: UNMutableNotificationContent) {
        var sanitizedInfo = mutable.userInfo
        for key in strippedUntrustedUserInfoKeys {
            sanitizedInfo.removeValue(forKey: key)
        }
        mutable.userInfo = sanitizedInfo
        mutable.title = fallbackTitle
        mutable.subtitle = ""
        mutable.body = fallbackBody
        mutable.threadIdentifier = genericPrivateThreadID
    }

    static func shouldSuppressNotification(_ content: UNNotificationContent) -> Bool {
        (content.userInfo["bitchat_silent_control"] as? Bool) == true
    }

    /// Returns a genuinely empty `UNNotificationContent()` when `shouldSuppressNotification`
    /// is true and the extension holds `com.apple.developer.usernotifications.filtering`.
    /// When the restricted filtering entitlement is unavailable, returns a non-empty
    /// passive/silent replacement so iOS does not reject the empty content and fall back
    /// to displaying the original loud `time-sensitive` APNs alert.
    static func deliveryContent(
        for processedContent: UNMutableNotificationContent,
        supportsNotificationFiltering: Bool = true
    ) -> UNNotificationContent {
        if shouldSuppressNotification(processedContent) {
            if supportsNotificationFiltering {
                return UNNotificationContent()
            }
            let quiet = UNMutableNotificationContent()
            quiet.title = fallbackTitle
            quiet.subtitle = ""
            quiet.body = suppressedFallbackBody
            quiet.sound = nil
            quiet.badge = nil
            quiet.interruptionLevel = .passive
            quiet.relevanceScore = 0
            quiet.threadIdentifier = suppressedThreadID
            quiet.userInfo = ["bitchat_silent_control": true]
            return quiet
        }
        return processedContent
    }

    /// Thread-safe per-request completion registry for `UNNotificationServiceExtension`.
    /// Apple may reuse one `NotificationService` instance across overlapping push
    /// deliveries, so handlers and pre-sanitized timeout fallbacks must be tracked per
    /// `UNNotificationRequest.identifier` rather than in a single shared slot.
    final class DeliveryRegistry: @unchecked Sendable {
        private struct Entry {
            let fallbackContent: UNNotificationContent
            let contentHandler: (UNNotificationContent) -> Void
        }

        private let lock = NSLock()
        private var pendingByRequestID: [String: Entry] = [:]

        init() {}

        func register(
            requestID: String,
            fallbackContent: UNNotificationContent,
            contentHandler: @escaping (UNNotificationContent) -> Void
        ) {
            let displaced: Entry? = lock.withLock {
                pendingByRequestID.updateValue(
                    Entry(fallbackContent: fallbackContent, contentHandler: contentHandler),
                    forKey: requestID
                )
            }
            if let displaced {
                displaced.contentHandler(displaced.fallbackContent)
            }
        }

        func deliverOnce(requestID: String, content: UNNotificationContent) {
            let entry: Entry? = lock.withLock {
                pendingByRequestID.removeValue(forKey: requestID)
            }
            entry?.contentHandler(content)
        }

        func expireAll() {
            let drained: [Entry] = lock.withLock {
                let entries = Array(pendingByRequestID.values)
                pendingByRequestID.removeAll()
                return entries
            }
            for entry in drained {
                entry.contentHandler(entry.fallbackContent)
            }
        }
    }

    /// Atomically pops previously delivered suppressed notification identifiers (so the
    /// extension can remove stale quiet cards from Notification Center) and records
    /// `currentRequestID` when the current push is a non-filtered suppressed control.
    static func takeAndRecordSuppressedRequestIDs(
        currentRequestID: String,
        isCurrentSuppressed: Bool,
        in sharedDefaults: UserDefaults?,
        expectedPanicGeneration: UInt64? = nil,
        lockFileURL: URL? = nil
    ) -> [String] {
        guard let sharedDefaults else { return [] }
        let trimmedID = currentRequestID.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = withSharedStateLock(
            defaults: sharedDefaults,
            lockFileURL: lockFileURL
        ) { lockFD -> [String] in
            _ = sharedDefaults.synchronize()
            // Do not re-write `suppressedRequestIDsKey` after a panic wipe fenced this run.
            if let expectedPanicGeneration,
               readPanicGenerationLocked(from: sharedDefaults, lockFileFD: lockFD) != expectedPanicGeneration {
                return []
            }
            let existing = sharedDefaults.stringArray(forKey: suppressedRequestIDsKey) ?? []
            let stale = existing.filter { !$0.isEmpty && $0 != trimmedID }
            if isCurrentSuppressed && !trimmedID.isEmpty {
                var next = [trimmedID]
                if next.count > maxSuppressedRequestIDs {
                    next = Array(next.suffix(maxSuppressedRequestIDs))
                }
                sharedDefaults.set(next, forKey: suppressedRequestIDsKey)
            } else if !existing.isEmpty {
                sharedDefaults.removeObject(forKey: suppressedRequestIDsKey)
            }
            _ = sharedDefaults.synchronize()
            return stale
        }
        switch result {
        case .acquired(let stale):
            return stale
        case .lockFailed:
            return []
        }
    }

    /// Drains all tracked suppressed notification request identifiers so the main app
    /// can clear any lingering passive sync cards from Notification Center.
    static func drainSuppressedRequestIDs(
        in sharedDefaults: UserDefaults?,
        lockFileURL: URL? = nil
    ) -> [String] {
        guard let sharedDefaults else { return [] }
        let result = withSharedStateLock(
            defaults: sharedDefaults,
            lockFileURL: lockFileURL
        ) { _ -> [String] in
            _ = sharedDefaults.synchronize()
            let existing = (sharedDefaults.stringArray(forKey: suppressedRequestIDsKey) ?? [])
                .filter { !$0.isEmpty }
            if !existing.isEmpty {
                sharedDefaults.removeObject(forKey: suppressedRequestIDsKey)
                _ = sharedDefaults.synchronize()
            }
            return existing
        }
        switch result {
        case .acquired(let ids):
            return ids
        case .lockFailed:
            return []
        }
    }

    private enum Phase1ReadOutcome {
        case fenced
        /// The cross-process lock could not be taken. Nothing is known about
        /// the panic generation, so no shared state may be written.
        case lockUnavailable
        case ready(
            baselineGeneration: UInt64,
            metadata: SealedExtensionMetadata,
            rawSealedMetadata: Data?,
            deliveredSet: Set<String>,
            seenSet: Set<String>
        )
    }

    private enum Phase3CommitOutcome {
        case fenced
        case lockUnavailable
        case suppressed
        case committed(
            hidePreviews: Bool,
            metadata: SealedExtensionMetadata,
            handoffID: String?
        )
    }

    private static func applySuppressedContent(
        to mutable: UNMutableNotificationContent,
        baseInfo: [AnyHashable: Any]
    ) {
        var updatedInfo = baseInfo
        mutable.title = ""
        mutable.subtitle = ""
        mutable.body = ""
        mutable.sound = nil
        mutable.badge = nil
        mutable.interruptionLevel = .passive
        mutable.relevanceScore = 0
        updatedInfo["bitchat_silent_control"] = true
        mutable.userInfo = updatedInfo
    }

    /// When a notification cannot be authenticated inline (e.g. `gw_oversized`
    /// exceeded APNs's 4 KB limit, missing `gw`, or extension timeout fallback),
    /// downgrade to quiet passive delivery rather than ringing loud
    /// Focus/DND-bypassing `.timeSensitive` alerts.
    static func applyQuietUnverifiedDelivery(to mutable: UNMutableNotificationContent) {
        mutable.sound = nil
        mutable.interruptionLevel = .passive
        mutable.relevanceScore = 0
    }

    private static func shouldSuppressDelivery(
        senderHex: String,
        candidateIDs: [String],
        metadata: SealedExtensionMetadata,
        deliveredSet: Set<String>,
        seenSet: Set<String>
    ) -> Bool {
        let blockedPubkeys = Set(metadata.blockedPubkeys.map { $0.lowercased() })
        let mutedPubkeys = Set(metadata.mutedPubkeys.map { $0.lowercased() })
        if blockedPubkeys.contains(senderHex) || mutedPubkeys.contains(senderHex) {
            return true
        }
        return candidateIDs.contains { deliveredSet.contains($0) || seenSet.contains($0) }
    }

    /// Processes an incoming APNs notification content in-place.
    /// Always strips untrusted internal userInfo keys and overwrites remote alert
    /// title/body with safe generic defaults first so a rogue gateway can never
    /// inject phishing banners on decrypt failure, missing `gw`, or hidden previews.
    @discardableResult
    static func process(
        content mutable: UNMutableNotificationContent,
        sharedDefaults: UserDefaults?,
        recipientPrivateKey: Data?,
        now: Date = Date(),
        initialPanicGeneration: UInt64? = nil,
        lockFileURL: URL? = nil,
        beforeCommit: (() -> Void)? = nil,
        beforeCommitWrite: (() -> Void)? = nil
    ) -> DecryptedPushDM? {
        let incomingUserInfo = mutable.userInfo as? [String: Any]
        let incomingEventID = incomingUserInfo?["event_id"] as? String
        let incomingGiftWrap = incomingUserInfo?["gw"] as? [String: Any]

        // Unconditionally sanitize gateway-supplied userInfo, banner strings, and
        // thread grouping before decryption so missing `gw`, decrypt failure,
        // timeout, or `hidePreviews == true` can never surface spoofed fields.
        sanitizeUntrustedContent(mutable)
        let sanitizedInfo = mutable.userInfo

        // Read baseline panic generation and filter state under the
        // cross-process lock before performing CPU decryption outside the lock.
        let baselineGeneration: UInt64
        let initialMetadata: SealedExtensionMetadata
        let initialRawSealedMetadata: Data?
        let initialDeliveredSet: Set<String>
        let initialSeenSet: Set<String>
        let cachedMetadataKey = recipientPrivateKey.flatMap {
            $0.count == 32 ? metadataSealingKey(nostrPrivateKey: $0) : nil
        }
        if let sharedDefaults {
            let phase1Result: SharedStateLockResult<Phase1ReadOutcome> = withSharedStateLock(
                defaults: sharedDefaults,
                lockFileURL: lockFileURL
            ) { lockFD in
                _ = sharedDefaults.synchronize()
                let currentGen = readPanicGenerationLocked(from: sharedDefaults, lockFileFD: lockFD)
                if let expectedGen = initialPanicGeneration, currentGen != expectedGen {
                    return .fenced
                }
                let baseline = initialPanicGeneration ?? currentGen
                let rawSealed = sharedDefaults.data(forKey: sealedMetadataKey)
                let metadata: SealedExtensionMetadata
                if let cachedMetadataKey {
                    metadata = loadMetadata(from: sharedDefaults, preloadedRawSealed: rawSealed, metadataKey: cachedMetadataKey)
                } else {
                    metadata = SealedExtensionMetadata()
                }
                let delivered = Set(sharedDefaults.stringArray(forKey: deliveredEventIDsKey) ?? [])
                let seen = Set(sharedDefaults.stringArray(forKey: seenEventIDsKey) ?? [])
                return .ready(
                    baselineGeneration: baseline,
                    metadata: metadata,
                    rawSealedMetadata: rawSealed,
                    deliveredSet: delivered,
                    seenSet: seen
                )
            }
            let phase1: Phase1ReadOutcome
            switch phase1Result {
            case .acquired(let outcome):
                phase1 = outcome
            case .lockFailed:
                phase1 = .lockUnavailable
            }
            switch phase1 {
            case .fenced:
                applySuppressedContent(to: mutable, baseInfo: sanitizedInfo)
                return nil
            case .lockUnavailable:
                // A lock failure is not a wipe. The lock file is unreadable
                // after a reboot until first unlock, for example. Write and
                // attach nothing, keep the sanitized generic alert, and
                // downgrade off `.timeSensitive` since sender/blocklist state
                // cannot be verified.
                applyQuietUnverifiedDelivery(to: mutable)
                return nil
            case .ready(let baseline, let metadata, let rawSealed, let deliveredSet, let seenSet):
                baselineGeneration = baseline
                initialMetadata = metadata
                initialRawSealedMetadata = rawSealed
                initialDeliveredSet = deliveredSet
                initialSeenSet = seenSet
            }
        } else {
            baselineGeneration = initialPanicGeneration ?? 0
            initialMetadata = SealedExtensionMetadata()
            initialRawSealedMetadata = nil
            initialDeliveredSet = []
            initialSeenSet = []
        }

        // Decrypt and verify NIP-17 / BitChat envelope without holding
        // the cross-process lock.
        guard let recipientPrivateKey else {
            // No active shared push key (after panic wipe, Stealth Mode activation, or
            // disabling Push Wakeups): fail closed to quiet suppressed delivery rather
            // than ringing a loud `.timeSensitive` alert on a wiped/Stealth lock screen.
            applySuppressedContent(to: mutable, baseInfo: sanitizedInfo)
            return nil
        }
        guard let gw = incomingGiftWrap,
              let ephemeralPubHex = gw["p"] as? String,
              let ciphertext = gw["c"] as? String,
              let decrypted = decryptGiftWrap(
                  ephemeralPubkeyHex: ephemeralPubHex,
                  ciphertext: ciphertext,
                  recipientPrivateKey: recipientPrivateKey,
                  now: now
              ) else {
            if incomingGiftWrap != nil {
                // An inline `gw` payload was delivered but failed cryptographic
                // decryption/authentication (forged, malformed, wrong recipient,
                // or garbage ciphertext). Suppress it completely so blocked,
                // muted, or unknown senders cannot spam loud `.timeSensitive`
                // alerts by publishing undecryptable kind-1059 events.
                applySuppressedContent(to: mutable, baseInfo: sanitizedInfo)
            } else {
                // Oversized (`gw_oversized`) or non-`gw` wakeup without inline
                // cryptographic sender verification: keep generic alert text
                // while downgrading off `.timeSensitive` and removing sound.
                applyQuietUnverifiedDelivery(to: mutable)
            }
            return nil
        }

        let senderHex = decrypted.senderPubkeyHex.lowercased()
        let candidateIDs = [incomingEventID, decrypted.rumorID, decrypted.embeddedMessageID]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        if decrypted.isSilentControl || shouldSuppressDelivery(
            senderHex: senderHex,
            candidateIDs: candidateIDs,
            metadata: initialMetadata,
            deliveredSet: initialDeliveredSet,
            seenSet: initialSeenSet
        ) {
            applySuppressedContent(to: mutable, baseInfo: sanitizedInfo)
            return decrypted
        }

        beforeCommit?()

        // Re-validate the monotonic panic generation and live preferences
        // under the cross-process lock before writing handoffs or delivered IDs.
        let hidePreviews: Bool
        let commitMetadata: SealedExtensionMetadata
        let handoffIDToAttach: String?
        if let sharedDefaults {
            let phase3Result: SharedStateLockResult<Phase3CommitOutcome> = withSharedStateLock(
                defaults: sharedDefaults,
                lockFileURL: lockFileURL
            ) { lockFD in
                _ = sharedDefaults.synchronize()
                let commitGen = readPanicGenerationLocked(from: sharedDefaults, lockFileFD: lockFD)
                guard commitGen == baselineGeneration else {
                    return .fenced
                }
                // Fail closed: default to hiding previews / non-persistent history whenever unsynced.
                let liveHidePreviews = (sharedDefaults.object(forKey: hidePreviewsKey) as? Bool) ?? true
                let livePersistHistory = (sharedDefaults.object(forKey: persistHistoryKey) as? Bool) ?? false
                // Reuse the Phase-1 decoded metadata when the sealed ciphertext blob
                // is byte-for-byte unchanged under the commit lock (same ChaChaPoly
                // nonce + ciphertext + Poly1305 tag); re-open if updated or unsealed.
                let commitRawSealed = sharedDefaults.data(forKey: sealedMetadataKey)
                let liveMetadata: SealedExtensionMetadata
                if let commitRawSealed,
                   let initialRawSealedMetadata,
                   commitRawSealed == initialRawSealedMetadata {
                    liveMetadata = initialMetadata
                } else if let cachedMetadataKey {
                    liveMetadata = loadMetadata(
                        from: sharedDefaults,
                        preloadedRawSealed: commitRawSealed,
                        metadataKey: cachedMetadataKey
                    )
                } else {
                    liveMetadata = loadMetadata(from: sharedDefaults, nostrPrivateKey: recipientPrivateKey)
                }
                var delivered = sharedDefaults.stringArray(forKey: deliveredEventIDsKey) ?? []
                let liveSeen = sharedDefaults.stringArray(forKey: seenEventIDsKey) ?? []

                if shouldSuppressDelivery(
                    senderHex: senderHex,
                    candidateIDs: candidateIDs,
                    metadata: liveMetadata,
                    deliveredSet: Set(delivered),
                    seenSet: Set(liveSeen)
                ) {
                    return .suppressed
                }

                let isEphemeralSender = liveMetadata.ephemeralPubkeys.contains {
                    $0.lowercased() == senderHex
                }
                beforeCommitWrite?()
                let mappedPeerID = liveMetadata.peerIDs[senderHex].flatMap { $0.isEmpty ? nil : $0 }
                let resolvedRumorID = decrypted.rumorID.flatMap { $0.isEmpty ? nil : $0 }
                let handoffID = UUID().uuidString
                let handoff = PendingAuthenticatedHandoff(
                    id: handoffID,
                    recipientPubkeyHex: decrypted.recipientPubkeyHex,
                    senderPubkeyHex: senderHex,
                    peerID: mappedPeerID,
                    rumorID: resolvedRumorID,
                    rumorTimestamp: decrypted.createdAt,
                    decryptedContent: (livePersistHistory && !isEphemeralSender) ? decrypted.fullContent : nil,
                    storedAt: Int(now.timeIntervalSince1970),
                    embeddedMessageID: decrypted.embeddedMessageID,
                    isBitChatEmbedded: decrypted.isBitChatEmbedded ? true : nil,
                    isLegacyV2: decrypted.isBitChatEmbedded ? decrypted.isLegacyV2 : nil,
                    isGroupMessage: decrypted.isGroupMessage ? true : nil
                )
                let storedHandoff = storeAuthenticatedHandoffLocked(
                    handoff,
                    in: sharedDefaults,
                    nostrPrivateKey: recipientPrivateKey
                )

                for id in candidateIDs where !delivered.contains(id) {
                    delivered.append(id)
                }
                if delivered.count > maxDeliveredEventIDs {
                    delivered.removeFirst(delivered.count - maxDeliveredEventIDs)
                }
                sharedDefaults.set(delivered, forKey: deliveredEventIDsKey)
                _ = sharedDefaults.synchronize()

                // Read the markers once more after writing. A wipe or a
                // privacy-tightening write goes ahead without the lock file when
                // this process holds it for too long (see
                // `withSharedStateLockAllowingFailure`). Each of them changes its
                // marker first and removes data second, so a change seen here
                // means the writes above may have landed after that removal.
                let verifiedGen = readPanicGenerationLocked(from: sharedDefaults, lockFileFD: lockFD)
                guard verifiedGen == baselineGeneration else {
                    sharedDefaults.removeObject(forKey: pendingHandoffsKey)
                    sharedDefaults.removeObject(forKey: deliveredEventIDsKey)
                    _ = sharedDefaults.synchronize()
                    return .fenced
                }
                var committedHandoffID = storedHandoff ? handoffID : nil
                let persistAfterWrite = (sharedDefaults.object(forKey: persistHistoryKey) as? Bool) ?? false
                if livePersistHistory && !persistAfterWrite {
                    sharedDefaults.removeObject(forKey: pendingHandoffsKey)
                    _ = sharedDefaults.synchronize()
                    committedHandoffID = nil
                }
                let hideAfterWrite = (sharedDefaults.object(forKey: hidePreviewsKey) as? Bool) ?? true

                return .committed(
                    hidePreviews: liveHidePreviews || isEphemeralSender || hideAfterWrite,
                    metadata: liveMetadata,
                    handoffID: committedHandoffID
                )
            }

            let phase3: Phase3CommitOutcome
            switch phase3Result {
            case .acquired(let outcome):
                phase3 = outcome
            case .lockFailed:
                phase3 = .lockUnavailable
            }

            switch phase3 {
            case .fenced:
                applySuppressedContent(to: mutable, baseInfo: sanitizedInfo)
                return nil
            case .lockUnavailable:
                // Nothing was committed, so nothing decrypted may be shown or
                // handed off. Keep the sanitized generic alert quietly.
                applyQuietUnverifiedDelivery(to: mutable)
                return nil
            case .suppressed:
                applySuppressedContent(to: mutable, baseInfo: sanitizedInfo)
                return decrypted
            case .committed(let liveHidePreviews, let liveMetadata, let handoffID):
                hidePreviews = liveHidePreviews
                commitMetadata = liveMetadata
                handoffIDToAttach = handoffID
            }
        } else {
            hidePreviews = true
            commitMetadata = initialMetadata
            handoffIDToAttach = nil
        }

        var updatedInfo = sanitizedInfo
        if let handoffIDToAttach {
            updatedInfo["bitchat_handoff_id"] = handoffIDToAttach
        }
        mutable.userInfo = updatedInfo

        // Only attach per-sender thread grouping and preview copy when previews
        // are enabled (using the main app's canonical `dm-<peerID>` format so
        // opening the conversation clears delivered APNs banners); when previews
        // are hidden, keep a single generic thread identifier to prevent correlation.
        if !hidePreviews {
            let mappedPeerID = commitMetadata.peerIDs[senderHex].flatMap { $0.isEmpty ? nil : $0 }
            if let mappedPeerID {
                mutable.threadIdentifier = "dm-\(mappedPeerID)"
            } else {
                mutable.threadIdentifier = "dm-nostr_\(senderHex.prefix(16))"
            }

            let displayName: String
            if let known = commitMetadata.peerNames[senderHex], !known.isEmpty {
                displayName = known
            } else {
                displayName = shortNpub(forHex: senderHex)
            }
            mutable.title = displayName
            if let preview = decrypted.previewText, !preview.isEmpty {
                mutable.body = preview
            }
        }

        return decrypted
    }

    // MARK: - Preview Sanitization

    /// Sanitizes message content for lock-screen notification previews so encrypted
    /// remote media keys/URLs (`[bitchat-media:v1:...]`), media prefixes, and Cashu
    /// bearer ecash tokens (`cashuA`/`cashuB`) are never rendered verbatim.
    static func sanitizePreviewText(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leading reply metadata block (`[reply:<id>|<sender>|<snippet>]\n...`) if present,
        // matching the closing `]` of the header line rather than any `]` inside the quoted snippet.
        if text.hasPrefix("[reply:") {
            if let newlineIdx = text.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
                let headerLine = text[..<newlineIdx].trimmingCharacters(in: .whitespaces)
                if headerLine.hasSuffix("]") {
                    let after = text[text.index(after: newlineIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !after.isEmpty {
                        text = after
                    }
                }
            } else if let closeIdx = text.lastIndex(of: "]") {
                let after = text[text.index(after: closeIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !after.isEmpty {
                    text = after
                }
            }
        }
        // Strip BitChat wire quoted-reply prefix (`> @sender: snippet\nbody`) if present.
        if text.hasPrefix("> @"), let newlineIdx = text.firstIndex(of: "\n") {
            let after = text[text.index(after: newlineIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !after.isEmpty {
                text = after
            }
        }

        if text.contains("[bitchat-media:") {
            return localized("push.preview.encrypted_media", fallback: "Encrypted media")
        }
        if text.hasPrefix("[voice]") {
            return localized("push.preview.voice_message", fallback: "Voice message")
        }
        if text.hasPrefix("[image]") {
            return localized("push.preview.photo", fallback: "Photo")
        }
        if text.hasPrefix("[file]") {
            return localized("push.preview.file", fallback: "File")
        }
        if containsCashuBearerToken(text) {
            return localized("push.preview.cashu_ecash", fallback: "Cashu ecash")
        }

        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.count > 240 ? String(collapsed.prefix(240)) + "…" : collapsed
    }

    /// Fast UTF-8 prefilter so plain-text search can skip token scanning when a string
    /// contains neither `cashuA`/`cashuB`, a `cashu:` URI scheme, nor percent-encoded `c`.
    static func mightContainCashuBearerToken(_ text: String) -> Bool {
        text.utf8.withContiguousStorageIfAvailable(scanCashuHint)
            ?? Array(text.utf8).withUnsafeBufferPointer(scanCashuHint)
    }

    private static func scanCashuHint(_ utf8: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = utf8.count
        guard count >= 12 else { return false }
        var i = 0
        while i < count {
            let b0 = utf8[i]
            if b0 == UInt8(ascii: "%"), i + 2 < count,
               utf8[i + 1] == UInt8(ascii: "6") || utf8[i + 1] == UInt8(ascii: "4"),
               utf8[i + 2] == UInt8(ascii: "3") {
                return true
            }
            if i + 5 < count,
               (b0 | 0x20) == UInt8(ascii: "c"),
               (utf8[i + 1] | 0x20) == UInt8(ascii: "a"),
               (utf8[i + 2] | 0x20) == UInt8(ascii: "s"),
               (utf8[i + 3] | 0x20) == UInt8(ascii: "h"),
               (utf8[i + 4] | 0x20) == UInt8(ascii: "u") {
                let next = utf8[i + 5]
                if (b0 == UInt8(ascii: "c")
                    && utf8[i + 1] == UInt8(ascii: "a")
                    && utf8[i + 2] == UInt8(ascii: "s")
                    && utf8[i + 3] == UInt8(ascii: "h")
                    && utf8[i + 4] == UInt8(ascii: "u")
                    && (next == UInt8(ascii: "A") || next == UInt8(ascii: "B")))
                    || next == UInt8(ascii: ":") {
                    return true
                }
            }
            i += 1
        }
        return false
    }

    private static let leadingTokenPunctuation = Set("\"'([{<>*_~`“‘«—–")
    private static let trailingTokenPunctuation = Set("\"'.,;:!?)]}>*~`”’»")
    private static let maxCashuPercentDecodeBytes = 160_000

    static func containsCashuBearerToken(_ text: String) -> Bool {
        guard mightContainCashuBearerToken(text) else { return false }
        for rawSlice in text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            let word = trimWrapperPunctuation(rawSlice)
            guard word.utf8.count >= 12 else { continue }
            if hasCaseInsensitiveASCIIPrefix(word, "http://") || hasCaseInsensitiveASCIIPrefix(word, "https://") {
                // Skip HTTP(S) authority and path segments (e.g. `github.com/cashuBTC/nuts/...`),
                // inspecting only query/fragment values where web-wallet redeem links place tokens.
                guard let qfIndex = word.firstIndex(where: { $0 == "?" || $0 == "#" }) else {
                    continue
                }
                let suffix = word[word.index(after: qfIndex)...]
                for part in suffix.split(whereSeparator: { $0 == "?" || $0 == "#" || $0 == "&" || $0 == "=" }) {
                    let candidate = decodePercentIfBounded(trimWrapperPunctuation(part))
                    if hasBareCashuToken(in: candidate[...]) {
                        return true
                    }
                }
                continue
            }
            if hasCaseInsensitiveASCIIPrefix(word, "cashu://") {
                let stripped = word.dropFirst(8)
                let decoded = trimWrapperPunctuation(decodePercentIfBounded(stripped)[...])
                if startsWithCashuPayload(decoded) {
                    return true
                }
                continue
            }
            if hasCaseInsensitiveASCIIPrefix(word, "cashu:") {
                let stripped = word.dropFirst(6)
                let decoded = trimWrapperPunctuation(decodePercentIfBounded(stripped)[...])
                if startsWithCashuPayload(decoded) {
                    return true
                }
                continue
            }
            if hasBareCashuToken(in: word) {
                return true
            }
        }
        return false
    }

    private static func trimWrapperPunctuation(_ slice: Substring) -> Substring {
        var start = slice.startIndex
        var end = slice.endIndex
        while start < end, leadingTokenPunctuation.contains(slice[start]) {
            start = slice.index(after: start)
        }
        while end > start {
            let prev = slice.index(before: end)
            guard trailingTokenPunctuation.contains(slice[prev]) else { break }
            end = prev
        }
        return slice[start..<end]
    }

    private static func hasCaseInsensitiveASCIIPrefix(_ slice: Substring, _ lowerPrefix: StaticString) -> Bool {
        let prefixCount = lowerPrefix.utf8CodeUnitCount
        guard slice.utf8.count >= prefixCount else { return false }
        return lowerPrefix.withUTF8Buffer { pBuf in
            var idx = slice.utf8.startIndex
            for i in 0..<prefixCount {
                let b = slice.utf8[idx]
                let lower = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                if lower != pBuf[i] { return false }
                idx = slice.utf8.index(after: idx)
            }
            return true
        }
    }

    private static func decodePercentIfBounded(_ slice: Substring) -> String {
        guard slice.utf8.count <= maxCashuPercentDecodeBytes,
              slice.utf8.contains(UInt8(ascii: "%")),
              let decoded = String(slice).removingPercentEncoding else {
            return String(slice)
        }
        return decoded
    }

    private static func hasBareCashuToken(in slice: Substring) -> Bool {
        for prefix in ["cashuA", "cashuB"] {
            var searchStart = slice.startIndex
            while let range = slice.range(of: prefix, range: searchStart..<slice.endIndex) {
                let atValidBoundary: Bool
                if range.lowerBound == slice.startIndex {
                    atValidBoundary = true
                } else {
                    let prev = slice[slice.index(before: range.lowerBound)]
                    // Markdown, typographic quotes and Unicode dashes can
                    // wrap a token; URL/path separators and token characters
                    // do not start a bare token.
                    atValidBoundary = prev == "`" || prev == "=" ||
                        (prev.isPunctuation && !"/\\_.-".contains(prev))
                }
                if atValidBoundary, startsWithCashuPayload(slice[range.lowerBound...]) {
                    return true
                }
                searchStart = range.upperBound
            }
        }
        return false
    }

    private static func startsWithCashuPayload(_ slice: Substring) -> Bool {
        let isV3: Bool
        if slice.hasPrefix("cashuA") {
            isV3 = true
        } else if slice.hasPrefix("cashuB") {
            isV3 = false
        } else {
            return false
        }
        let body = slice.dropFirst(6)
        // Standard-Base64 V3 JSON tokens (`{"...` -> `ey...` / `ew...`) may contain `/`;
        // V4 CBOR (`cashuB`) is Base64URL and path-like `/` segments (`cashuBTC/nuts/...`) are never tokens.
        let allowSlash = isV3 && (body.hasPrefix("ey") || body.hasPrefix("ew"))
        var idx = body.startIndex
        var validCount = 0
        while idx < body.endIndex && validCount < 12 {
            let ch = body[idx]
            let isAllowed = ch.isASCII && (
                ch.isLetter
                    || ch.isNumber
                    || ch == "-"
                    || ch == "_"
                    || ch == "+"
                    || ch == "="
                    || ch == "."
                    || (allowSlash && ch == "/")
            )
            guard isAllowed else { break }
            validCount += 1
            idx = body.index(after: idx)
        }
        return validCount >= 12
    }

    /// Lowercase hex without `String(format:)` per byte. Gift-wrap decrypt
    /// and event-id checks do this for every push.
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

    // MARK: - NIP-17 / NIP-44 v2 Decryption

    static func decryptGiftWrap(
        ephemeralPubkeyHex: String,
        ciphertext: String,
        recipientPrivateKey: Data,
        now: Date = Date()
    ) -> DecryptedPushDM? {
        guard ciphertext.utf8.count <= maxCiphertextBytes,
              let ephemeralPubData = hexData(ephemeralPubkeyHex), ephemeralPubData.count == 32,
              let ownKey = try? BitSecp256k1.SchnorrPrivateKey(dataRepresentation: recipientPrivateKey) else {
            return nil
        }
        let ownPubHex = Self.lowercaseHex(ownKey.xonlyPublicKey)
        let outerIsLegacy = ciphertext.hasPrefix("v2:")

        // Layer 1: Gift Wrap (kind 1059) -> Seal (kind 13)
        guard let sealJSON = decryptLayer(
            ciphertext: ciphertext,
            recipientPrivateKey: recipientPrivateKey,
            senderPubkeyData: ephemeralPubData
        ),
              sealJSON.utf8.count <= maxCiphertextBytes,
              let sealData = sealJSON.data(using: .utf8),
              let sealDict = try? JSONSerialization.jsonObject(with: sealData) as? [String: Any],
              (sealDict["kind"] as? Int) == 13,
              let sealTags = sealDict["tags"] as? [[String]],
              sealTags.isEmpty,
              let sealPubHex = sealDict["pubkey"] as? String,
              let sealCreatedAt = sealDict["created_at"] as? Int,
              sealCreatedAt >= 0,
              let sealContent = sealDict["content"] as? String,
              sealContent.utf8.count <= maxCiphertextBytes,
              let sealID = sealDict["id"] as? String,
              let sealSigHex = sealDict["sig"] as? String,
              isLowercaseHex(sealID, expectedUTF8Count: 64),
              isLowercaseHex(sealPubHex, expectedUTF8Count: 64),
              isLowercaseHex(sealSigHex, expectedUTF8Count: 128),
              let sealPubData = hexData(sealPubHex), sealPubData.count == 32,
              let sealSigData = hexData(sealSigHex), sealSigData.count == 64,
              verifyNostrEventSignature(
                  idHex: sealID,
                  pubkeyHex: sealPubHex,
                  pubkeyData: sealPubData,
                  createdAt: sealCreatedAt,
                  kind: 13,
                  tags: sealTags,
                  content: sealContent,
                  signatureData: sealSigData
              ),
              sealContent.hasPrefix("v2:") == outerIsLegacy else {
            return nil
        }

        // Layer 2: Seal (kind 13) -> Rumor (kind 14)
        guard let rumorJSON = decryptLayer(
            ciphertext: sealContent,
            recipientPrivateKey: recipientPrivateKey,
            senderPubkeyData: sealPubData
        ),
              rumorJSON.utf8.count <= maxCiphertextBytes,
              let rumorData = rumorJSON.data(using: .utf8),
              let rumorDict = try? JSONSerialization.jsonObject(with: rumorData) as? [String: Any],
              (rumorDict["kind"] as? Int) == 14,
              (rumorDict["sig"] == nil || rumorDict["sig"] is NSNull),
              let rumorPubHex = rumorDict["pubkey"] as? String,
              rumorPubHex == sealPubHex,
              let rumorTags = rumorDict["tags"] as? [[String]],
              isWithinInboundTagLimits(rumorTags),
              let rawContent = rumorDict["content"] as? String,
              let createdAt = rumorDict["created_at"] as? Int else {
            return nil
        }

        let senderHex = rumorPubHex
        guard validRumorTags(
            rumorTags,
            isLegacy: outerIsLegacy,
            recipientPubkeyHex: ownPubHex,
            senderPubkeyHex: senderHex
        ) else {
            return nil
        }

        guard createdAt >= 0 else {
            return nil
        }
        let age = now.timeIntervalSince1970 - TimeInterval(createdAt)
        guard age >= -TimeInterval(maxRumorClockSkewSeconds) else {
            return nil
        }

        guard let rumorID = computeNostrEventID(
            pubkeyHex: senderHex,
            createdAt: createdAt,
            kind: 14,
            tags: rumorTags,
            content: rawContent
        )?.idHex else {
            return nil
        }
        if let rawID = rumorDict["id"], !(rawID is NSNull) {
            guard let claimedID = rawID as? String,
                  claimedID.isEmpty || claimedID == rumorID else {
                return nil
            }
        }

        if age > TimeInterval(maxRumorLookbackSeconds + maxRumorClockSkewSeconds) {
            return DecryptedPushDM(
                recipientPubkeyHex: ownPubHex,
                senderPubkeyHex: senderHex,
                rumorID: rumorID,
                embeddedMessageID: nil,
                createdAt: createdAt,
                fullContent: nil,
                previewText: nil,
                isSilentControl: true
            )
        }

        if ownPubHex == senderHex {
            return DecryptedPushDM(
                recipientPubkeyHex: ownPubHex,
                senderPubkeyHex: senderHex,
                rumorID: rumorID,
                embeddedMessageID: nil,
                createdAt: createdAt,
                fullContent: nil,
                previewText: nil,
                isSilentControl: true
            )
        }

        if rawContent.hasPrefix("bitchat1:") {
            let classified = classifyEmbeddedBitChat(rawContent)
            return DecryptedPushDM(
                recipientPubkeyHex: ownPubHex,
                senderPubkeyHex: senderHex,
                rumorID: rumorID,
                embeddedMessageID: classified.embeddedMessageID,
                createdAt: createdAt,
                fullContent: classified.fullContent,
                previewText: classified.previewText,
                isSilentControl: classified.isSilentControl,
                isBitChatEmbedded: true,
                isLegacyV2: outerIsLegacy,
                isGroupMessage: classified.isGroupMessage
            )
        }

        if rawContent.utf8.count > maxPlaintextBytes {
            // Preserve authenticated sender metadata so blocked/muted/already-seen
            // suppression still runs even when full content exceeds handoff limits.
            // Slice well past a quoted reply header + 240-char preview window so a
            // Cashu token near the preview boundary cannot be truncated mid-prefix.
            let truncated = String(rawContent.prefix(2048))
            let preview = sanitizePreviewText(truncated)
            return DecryptedPushDM(
                recipientPubkeyHex: ownPubHex,
                senderPubkeyHex: senderHex,
                rumorID: rumorID,
                embeddedMessageID: nil,
                createdAt: createdAt,
                fullContent: nil,
                previewText: preview.isEmpty ? nil : preview,
                isSilentControl: false
            )
        }
        let trimmed = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.hasPrefix("verify:") {
            return DecryptedPushDM(
                recipientPubkeyHex: ownPubHex,
                senderPubkeyHex: senderHex,
                rumorID: rumorID,
                embeddedMessageID: nil,
                createdAt: createdAt,
                fullContent: nil,
                previewText: nil,
                isSilentControl: true
            )
        }

        let preview = sanitizePreviewText(trimmed)
        return DecryptedPushDM(
            recipientPubkeyHex: ownPubHex,
            senderPubkeyHex: senderHex,
            rumorID: rumorID,
            embeddedMessageID: nil,
            createdAt: createdAt,
            fullContent: rawContent,
            previewText: preview,
            isSilentControl: false
        )
    }

    private static func computeNostrEventID(
        pubkeyHex: String,
        createdAt: Int,
        kind: Int,
        tags: [[String]],
        content: String
    ) -> (idHex: String, digest: Data)? {
        let serialized: [Any] = [0, pubkeyHex, createdAt, kind, tags, content]
        guard let jsonData = try? JSONSerialization.data(
            withJSONObject: serialized,
            options: [.withoutEscapingSlashes]
        ) else {
            return nil
        }
        let digest = Data(CryptoKit.SHA256.hash(data: jsonData))
        return (Self.lowercaseHex(digest), digest)
    }

    private static func verifyNostrEventSignature(
        idHex: String,
        pubkeyHex: String,
        pubkeyData: Data,
        createdAt: Int,
        kind: Int,
        tags: [[String]],
        content: String,
        signatureData: Data
    ) -> Bool {
        guard isLowercaseHex(idHex, expectedUTF8Count: 64),
              let computed = computeNostrEventID(
            pubkeyHex: pubkeyHex,
            createdAt: createdAt,
            kind: kind,
            tags: tags,
            content: content
        ),
              computed.idHex == idHex else {
            return false
        }
        return BitSecp256k1.verifySchnorr(
            signature: signatureData,
            message: [UInt8](computed.digest),
            xonlyPublicKey: pubkeyData
        )
    }

    @inline(__always)
    private static func isLowercaseHex(_ value: String, expectedUTF8Count: Int) -> Bool {
        let utf8 = value.utf8
        guard utf8.count == expectedUTF8Count else { return false }
        for byte in utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isLowerAlpha = byte >= 0x61 && byte <= 0x66
            if !isDigit && !isLowerAlpha {
                return false
            }
        }
        return true
    }

    private static func isWithinInboundTagLimits(_ tags: [[String]]) -> Bool {
        guard tags.count <= maxEventTags else { return false }
        for tag in tags {
            guard tag.count <= maxEventTagValues,
                  tag.allSatisfy({ $0.utf8.count <= maxEventTagValueBytes }) else {
                return false
            }
        }
        return true
    }

    private static func validRumorTags(
        _ tags: [[String]],
        isLegacy: Bool,
        recipientPubkeyHex: String,
        senderPubkeyHex: String
    ) -> Bool {
        if tags.isEmpty { return true }
        if isLegacy {
            return tags.count == 1
                && tags[0].count == 2
                && tags[0][0] == "p"
                && tags[0][1] == recipientPubkeyHex
        }
        let pTags = tags.filter { $0.first == "p" }
        guard !pTags.isEmpty else { return false }
        let addressesRecipient = pTags.contains { tag in
            tag.count >= 2 && tag[1].lowercased() == recipientPubkeyHex
        }
        let isSelfCopy = senderPubkeyHex == recipientPubkeyHex && pTags.contains { tag in
            tag.count >= 2 && tag[1].count == 64
        }
        return addressesRecipient || isSelfCopy
    }

    private static func handoffSealingKey(nostrPrivateKey: Data) -> SymmetricKey {
        HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: nostrPrivateKey),
            salt: Data("bitchat-push-handoff-v1".utf8),
            info: Data("pending-handoffs".utf8),
            outputByteCount: 32
        )
    }

    static func metadataSealingKey(nostrPrivateKey: Data) -> SymmetricKey {
        HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: nostrPrivateKey),
            salt: Data("bitchat-push-metadata-v1".utf8),
            info: Data("contact-blocklist-metadata".utf8),
            outputByteCount: 32
        )
    }

    private static let binaryMetadataMagic: [UInt8] = [0x42, 0x43, 0x4D, 0x31] // "BCM1"

    private static func encodeBinaryMetadata(_ metadata: SealedExtensionMetadata) -> Data {
        var out = Data()
        let estimated = 32
            + metadata.peerNames.count * 84
            + metadata.peerIDs.count * 136
            + (metadata.blockedPubkeys.count + metadata.mutedPubkeys.count + metadata.ephemeralPubkeys.count) * 68
        out.reserveCapacity(estimated)
        out.append(contentsOf: binaryMetadataMagic)

        func appendUInt32(_ value: UInt32) {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
        }
        func appendString(_ string: String) {
            let utf8 = string.utf8
            appendUInt32(UInt32(utf8.count))
            out.append(contentsOf: utf8)
        }
        func appendMap(_ map: [String: String]) {
            appendUInt32(UInt32(map.count))
            for (k, v) in map {
                appendString(k)
                appendString(v)
            }
        }
        func appendList(_ list: [String]) {
            appendUInt32(UInt32(list.count))
            for item in list {
                appendString(item)
            }
        }

        appendMap(metadata.peerNames)
        appendMap(metadata.peerIDs)
        appendList(metadata.blockedPubkeys)
        appendList(metadata.mutedPubkeys)
        appendList(metadata.ephemeralPubkeys)
        return out
    }

    private static func decodeBinaryMetadata(_ data: Data) -> SealedExtensionMetadata? {
        guard data.count >= 24 else { return nil }
        return data.withUnsafeBytes { raw -> SealedExtensionMetadata? in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes[0] == binaryMetadataMagic[0],
                  bytes[1] == binaryMetadataMagic[1],
                  bytes[2] == binaryMetadataMagic[2],
                  bytes[3] == binaryMetadataMagic[3] else {
                return nil
            }
            var offset = 4
            let total = bytes.count

            func readUInt32() -> Int? {
                guard offset + 4 <= total else { return nil }
                let value = (UInt32(bytes[offset]) << 24)
                    | (UInt32(bytes[offset + 1]) << 16)
                    | (UInt32(bytes[offset + 2]) << 8)
                    | UInt32(bytes[offset + 3])
                offset += 4
                return Int(value)
            }
            func readString() -> String? {
                guard let len = readUInt32(), len >= 0, offset + len <= total else { return nil }
                let slice = UnsafeBufferPointer(rebasing: bytes[offset..<(offset + len)])
                offset += len
                return String(bytes: slice, encoding: .utf8)
            }
            func readMap() -> [String: String]? {
                guard let count = readUInt32(), count <= 100_000 else { return nil }
                var map: [String: String] = [:]
                map.reserveCapacity(count)
                for _ in 0..<count {
                    guard let k = readString(), let v = readString() else { return nil }
                    map[k] = v
                }
                return map
            }
            func readList() -> [String]? {
                guard let count = readUInt32(), count <= 100_000 else { return nil }
                var list: [String] = []
                list.reserveCapacity(count)
                for _ in 0..<count {
                    guard let s = readString() else { return nil }
                    list.append(s)
                }
                return list
            }

            guard let peerNames = readMap(),
                  let peerIDs = readMap(),
                  let blockedPubkeys = readList(),
                  let mutedPubkeys = readList(),
                  let ephemeralPubkeys = readList(),
                  offset == total else {
                return nil
            }
            return SealedExtensionMetadata(
                peerNames: peerNames,
                peerIDs: peerIDs,
                blockedPubkeys: blockedPubkeys,
                mutedPubkeys: mutedPubkeys,
                ephemeralPubkeys: ephemeralPubkeys
            )
        }
    }

    static func sealMetadata(
        _ metadata: SealedExtensionMetadata,
        nostrPrivateKey: Data
    ) -> Data? {
        guard nostrPrivateKey.count == 32 else { return nil }
        var encoded = encodeBinaryMetadata(metadata)
        defer { zeroize(&encoded) }
        guard let sealed = try? ChaChaPoly.seal(
            encoded,
            using: metadataSealingKey(nostrPrivateKey: nostrPrivateKey)
        ) else {
            return nil
        }
        return sealed.combined
    }

    static func openMetadata(
        _ combined: Data,
        nostrPrivateKey: Data
    ) -> SealedExtensionMetadata? {
        guard nostrPrivateKey.count == 32 else { return nil }
        return openMetadata(combined, metadataKey: metadataSealingKey(nostrPrivateKey: nostrPrivateKey))
    }

    private static func openMetadata(
        _ combined: Data,
        metadataKey: SymmetricKey
    ) -> SealedExtensionMetadata? {
        guard let box = try? ChaChaPoly.SealedBox(combined: combined),
              var plaintext = try? ChaChaPoly.open(
                  box,
                  using: metadataKey
              ) else {
            return nil
        }
        defer { zeroize(&plaintext) }
        if let decoded = decodeBinaryMetadata(plaintext) {
            return decoded
        }
        return try? JSONDecoder().decode(SealedExtensionMetadata.self, from: plaintext)
    }

    static func loadMetadata(
        from sharedDefaults: UserDefaults?,
        nostrPrivateKey: Data
    ) -> SealedExtensionMetadata {
        guard let sharedDefaults, nostrPrivateKey.count == 32 else { return SealedExtensionMetadata() }
        let raw = sharedDefaults.data(forKey: sealedMetadataKey)
        return loadMetadata(
            from: sharedDefaults,
            preloadedRawSealed: raw,
            metadataKey: metadataSealingKey(nostrPrivateKey: nostrPrivateKey)
        )
    }

    private static func loadMetadata(
        from sharedDefaults: UserDefaults,
        preloadedRawSealed: Data?,
        metadataKey: SymmetricKey
    ) -> SealedExtensionMetadata {
        if let raw = preloadedRawSealed {
            return openMetadata(raw, metadataKey: metadataKey) ?? SealedExtensionMetadata()
        }
        // Backwards-compatible fallback for pre-migration installs before the first
        // main-app sync seals and removes the legacy plaintext keys.
        return SealedExtensionMetadata(
            peerNames: sharedDefaults.dictionary(forKey: peerNamesKey) as? [String: String] ?? [:],
            peerIDs: sharedDefaults.dictionary(forKey: peerIDsKey) as? [String: String] ?? [:],
            blockedPubkeys: sharedDefaults.stringArray(forKey: blockedPubkeysKey) ?? [],
            mutedPubkeys: sharedDefaults.stringArray(forKey: mutedPubkeysKey) ?? []
        )
    }

    private static func storeAuthenticatedHandoffLocked(
        _ handoff: PendingAuthenticatedHandoff,
        in sharedDefaults: UserDefaults,
        nostrPrivateKey: Data
    ) -> Bool {
        guard nostrPrivateKey.count == 32 else { return false }
        let sealingKey = handoffSealingKey(nostrPrivateKey: nostrPrivateKey)
        var handoffs: [PendingAuthenticatedHandoff] = []
        if let raw = sharedDefaults.data(forKey: pendingHandoffsKey),
           let box = try? ChaChaPoly.SealedBox(combined: raw),
           var plaintext = try? ChaChaPoly.open(box, using: sealingKey) {
            defer { zeroize(&plaintext) }
            if let decoded = try? JSONDecoder().decode([PendingAuthenticatedHandoff].self, from: plaintext) {
                handoffs = decoded
            }
        }
        let nowSeconds = handoff.storedAt
        handoffs.removeAll { entry in
            let age = nowSeconds - entry.storedAt
            return age > handoffTTLSeconds || age < -maxRumorClockSkewSeconds
        }
        handoffs.append(handoff)
        if handoffs.count > maxPendingHandoffs {
            handoffs.removeFirst(handoffs.count - maxPendingHandoffs)
        }
        guard var encoded = try? JSONEncoder().encode(handoffs) else {
            return false
        }
        defer { zeroize(&encoded) }
        guard let sealed = try? ChaChaPoly.seal(encoded, using: sealingKey) else {
            return false
        }
        sharedDefaults.set(sealed.combined, forKey: pendingHandoffsKey)
        return true
    }

    private static func classifyEmbeddedBitChat(
        _ raw: String
    ) -> (
        fullContent: String?,
        previewText: String?,
        embeddedMessageID: String?,
        isGroupMessage: Bool,
        isSilentControl: Bool
    ) {
        let encoded = String(raw.dropFirst("bitchat1:".count))
        var b64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let packet = Data(base64Encoded: b64), packet.count >= 22 else {
            return (nil, nil, nil, false, true)
        }

        let version = packet[packet.startIndex]
        let headerSize: Int
        switch version {
        case 1: headerSize = 14
        case 2: headerSize = 16
        default: return (nil, nil, nil, false, true)
        }
        guard packet.count >= headerSize + 8 else { return (nil, nil, nil, false, true) }

        let msgType = packet[packet.startIndex + 1]
        let flags = packet[packet.startIndex + 11]
        let hasRecipient = (flags & 0x01) != 0
        let isCompressed = (flags & 0x04) != 0
        let hasRoute = version == 2 && (flags & 0x08) != 0

        let payloadLength: Int
        if version == 1 {
            payloadLength = (Int(packet[packet.startIndex + 12]) << 8) | Int(packet[packet.startIndex + 13])
        } else {
            payloadLength = (Int(packet[packet.startIndex + 12]) << 24)
                | (Int(packet[packet.startIndex + 13]) << 16)
                | (Int(packet[packet.startIndex + 14]) << 8)
                | Int(packet[packet.startIndex + 15])
        }

        var payloadOffset = headerSize + 8 + (hasRecipient ? 8 : 0)
        if hasRoute {
            guard payloadOffset < packet.count else { return (nil, nil, nil, false, true) }
            let hopCount = Int(packet[packet.startIndex + payloadOffset])
            payloadOffset += 1 + hopCount * 8
        }
        guard payloadLength > 0, payloadOffset + payloadLength <= packet.count else {
            return (nil, nil, nil, false, true)
        }
        let payload = packet[(packet.startIndex + payloadOffset)..<(packet.startIndex + payloadOffset + payloadLength)]

        if msgType == 0x25 {
            if !isCompressed, isSilentGroupTelemetryEnvelope(payload) {
                return (nil, nil, nil, true, true)
            }
            return (nil, localized("push.preview.new_group_message", fallback: "New group message"), nil, true, false)
        }

        guard msgType == 0x11 else {
            return (nil, nil, nil, false, true)
        }
        let decodedPayload: Data
        if isCompressed {
            guard let inflated = decompressEmbeddedPayload(payload, version: version) else {
                return (nil, nil, nil, false, false)
            }
            decodedPayload = inflated
        } else {
            decodedPayload = Data(payload)
        }
        guard let noiseType = decodedPayload.first else { return (nil, nil, nil, false, true) }
        switch noiseType {
        case 0x01:
            let tlvBytes = Data(decodedPayload.dropFirst())
            let decoded = decodePrivateMessage(tlvBytes)
            if let text = decoded.content {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty
                    || isFavoriteControlContent(trimmed)
                    || trimmed.hasPrefix("verify:") {
                    return (nil, nil, decoded.messageID, false, true)
                }
                let handoffContent = text.utf8.count <= maxPlaintextBytes ? text : nil
                return (handoffContent, sanitizePreviewText(trimmed), decoded.messageID, false, false)
            }
            return (nil, nil, decoded.messageID, false, false)
        case 0x06:
            return (nil, localized("push.preview.group_invitation", fallback: "Group invitation"), nil, true, false)
        case 0x20:
            return (nil, localized("push.preview.new_media_message", fallback: "New media message"), nil, false, false)
        default:
            return (nil, nil, nil, false, true)
        }
    }

    /// Shared with the DM receiver: a marker followed by prose is chat text,
    /// not a favorite update. Only a colon can introduce a control payload.
    static func isFavoriteControlContent(_ trimmed: String) -> Bool {
        trimmed == "[FAVORITED]"
            || trimmed.hasPrefix("[FAVORITED]:")
            || trimmed == "[UNFAVORITED]"
            || trimmed.hasPrefix("[UNFAVORITED]:")
    }

    static func decompressEmbeddedPayload(_ payload: Data.SubSequence, version: UInt8) -> Data? {
        let lengthFieldBytes: Int
        switch version {
        case 1: lengthFieldBytes = 2
        case 2: lengthFieldBytes = 4
        default: return nil
        }
        guard payload.count > lengthFieldBytes else { return nil }
        let start = payload.startIndex
        let originalSize: Int
        if version == 2 {
            originalSize = (Int(payload[start]) << 24)
                | (Int(payload[payload.index(start, offsetBy: 1)]) << 16)
                | (Int(payload[payload.index(start, offsetBy: 2)]) << 8)
                | Int(payload[payload.index(start, offsetBy: 3)])
        } else {
            originalSize = (Int(payload[start]) << 8) | Int(payload[payload.index(after: start)])
        }
        let maxDecompressedBytes = maxPlaintextBytes + 512
        let compressedData = Data(payload[payload.index(start, offsetBy: lengthFieldBytes)...])
        let (maxAllowed, ratioOverflow) = compressedData.count.multipliedReportingOverflow(by: 32)
        guard originalSize > 0,
              originalSize <= maxDecompressedBytes,
              !compressedData.isEmpty,
              ratioOverflow || originalSize <= maxAllowed else {
            return nil
        }
        // Allocate one extra sentinel byte so streams expanding past `originalSize`
        // return `originalSize + 1` instead of silently truncating.
        var output = Data(count: originalSize + 1)
        let decodedSize = output.withUnsafeMutableBytes { dstRaw -> Int in
            guard let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compressedData.withUnsafeBytes { srcRaw -> Int in
                guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstPtr, originalSize + 1,
                    srcPtr, compressedData.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard decodedSize == originalSize else { return nil }
        output.count = originalSize
        return output
    }

    private static func decodePrivateMessage(_ data: Data) -> (messageID: String?, content: String?) {
        var idx = data.startIndex
        var messageID: String?
        var content: String?
        while idx < data.endIndex {
            guard data.distance(from: idx, to: data.endIndex) >= 2 else { break }
            let type = data[idx]
            let len: Int
            let valStart: Data.Index
            switch type {
            case 0x00, 0x01:
                len = Int(data[data.index(after: idx)])
                valStart = data.index(idx, offsetBy: 2)
            case 0x02:
                guard data.distance(from: idx, to: data.endIndex) >= 3 else { return (nil, nil) }
                let hi = Int(data[data.index(after: idx)])
                let lo = Int(data[data.index(idx, offsetBy: 2)])
                len = (hi << 8) | lo
                guard len <= maxPlaintextBytes else { return (nil, nil) }
                valStart = data.index(idx, offsetBy: 3)
            default:
                return (nil, nil)
            }
            guard data.distance(from: valStart, to: data.endIndex) >= len else { return (nil, nil) }
            let valEnd = data.index(valStart, offsetBy: len)
            if type == 0x00 {
                guard messageID == nil,
                      let decoded = String(data: data[valStart..<valEnd], encoding: .utf8),
                      !decoded.isEmpty else { return (nil, nil) }
                messageID = decoded
            } else if type == 0x01 || type == 0x02 {
                guard content == nil,
                      let decoded = String(data: data[valStart..<valEnd], encoding: .utf8) else { return (nil, nil) }
                content = decoded
            }
            idx = valEnd
        }
        guard let messageID, let content else { return (nil, nil) }
        return (messageID, content)
    }

    private static func isSilentGroupTelemetryEnvelope(_ data: Data) -> Bool {
        var idx = data.startIndex
        while idx < data.endIndex {
            guard data.distance(from: idx, to: data.endIndex) >= 3 else { return false }
            let type = data[idx]
            let len = (Int(data[data.index(idx, offsetBy: 1)]) << 8) | Int(data[data.index(idx, offsetBy: 2)])
            let valStart = data.index(idx, offsetBy: 3)
            guard data.distance(from: valStart, to: data.endIndex) >= len else { return false }
            let valEnd = data.index(valStart, offsetBy: len)
            if type == 0x05, len == 1, data[valStart] == 0x01 {
                return true
            }
            idx = valEnd
        }
        return false
    }

    private static func decryptLayer(
        ciphertext: String,
        recipientPrivateKey: Data,
        senderPubkeyData: Data
    ) -> String? {
        if ciphertext.hasPrefix("v2:") {
            return decryptBitChatLegacyV2(
                ciphertext: ciphertext,
                recipientPrivateKey: recipientPrivateKey,
                senderPubkeyData: senderPubkeyData
            )
        }
        guard var convKey = try? NIP44v2.conversationKey(
            privateKey: recipientPrivateKey,
            peerXOnlyPublicKey: senderPubkeyData
        ) else {
            return nil
        }
        defer { zeroize(&convKey) }
        return try? NIP44v2.decrypt(payload: ciphertext, conversationKey: convKey)
    }

    private static func decryptBitChatLegacyV2(
        ciphertext: String,
        recipientPrivateKey: Data,
        senderPubkeyData: Data
    ) -> String? {
        let encoded = String(ciphertext.dropFirst(3))
        var b64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64), data.count > (24 + 16) else { return nil }

        let nonce24 = Data(data.prefix(24))
        let rest = data.dropFirst(24)
        let tag = Data(rest.suffix(16))
        let ct = Data(rest.dropLast(16))

        func attempt(prefixByte: UInt8) -> Data? {
            let compressed = Data([prefixByte]) + senderPubkeyData
            guard var shared = try? BitSecp256k1.ecdhCompressed(
                privateKey: recipientPrivateKey,
                compressedPublicKey: compressed
            ) else {
                return nil
            }
            defer { zeroize(&shared) }
            let derived = HKDF<CryptoKit.SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: shared),
                salt: Data(),
                info: Data("nip44-v2".utf8),
                outputByteCount: 32
            )
            var keyData = derived.withUnsafeBytes { Data($0) }
            defer { zeroize(&keyData) }
            return try? XChaCha20Poly1305Compat.open(
                ciphertext: ct,
                tag: tag,
                key: keyData,
                nonce24: nonce24
            )
        }

        guard let plaintext = attempt(prefixByte: 0x02) ?? attempt(prefixByte: 0x03) else {
            return nil
        }
        return String(data: plaintext, encoding: .utf8)
    }

    private static func zeroize(_ data: inout Data) {
        let count = data.count
        guard count > 0 else { return }
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = memset_s(base, count, 0, count)
        }
    }

    static func shortNpub(forHex hex: String) -> String {
        if let data = hexData(hex),
           let npub = try? Bech32.encode(hrp: "npub", data: data),
           npub.count > 16 {
            return "\(npub.prefix(10))…\(npub.suffix(6))"
        }
        return String(hex.prefix(12))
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

    static func hexData(_ hex: String) -> Data? {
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
