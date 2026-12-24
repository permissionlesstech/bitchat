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
        /// Hex IDs of muted groups.
        var mutedGroupIDs: [String]
        /// Groups this device left or was removed from, by hex ID, with the
        /// key epoch through which their messages are dropped.
        var leftGroupEpochs: [String: UInt32]

        init(
            peerNames: [String: String] = [:],
            peerIDs: [String: String] = [:],
            blockedPubkeys: [String] = [],
            mutedPubkeys: [String] = [],
            ephemeralPubkeys: [String] = [],
            mutedGroupIDs: [String] = [],
            leftGroupEpochs: [String: UInt32] = [:]
        ) {
            self.peerNames = peerNames
            self.peerIDs = peerIDs
            self.blockedPubkeys = blockedPubkeys
            self.mutedPubkeys = mutedPubkeys
            self.ephemeralPubkeys = ephemeralPubkeys
            self.mutedGroupIDs = mutedGroupIDs
            self.leftGroupEpochs = leftGroupEpochs
        }

        enum CodingKeys: String, CodingKey {
            case peerNames, peerIDs, blockedPubkeys, mutedPubkeys, ephemeralPubkeys, mutedGroupIDs, leftGroupEpochs
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            peerNames = try c.decodeIfPresent([String: String].self, forKey: .peerNames) ?? [:]
            peerIDs = try c.decodeIfPresent([String: String].self, forKey: .peerIDs) ?? [:]
            blockedPubkeys = try c.decodeIfPresent([String].self, forKey: .blockedPubkeys) ?? []
            mutedPubkeys = try c.decodeIfPresent([String].self, forKey: .mutedPubkeys) ?? []
            ephemeralPubkeys = try c.decodeIfPresent([String].self, forKey: .ephemeralPubkeys) ?? []
            mutedGroupIDs = try c.decodeIfPresent([String].self, forKey: .mutedGroupIDs) ?? []
            leftGroupEpochs = try c.decodeIfPresent([String: UInt32].self, forKey: .leftGroupEpochs) ?? [:]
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

    /// The unencrypted group ID (hex) and key epoch of a group chat message.
    /// The epoch is nil when the app's decoder would reject it.
    struct GroupMessageRef: Equatable {
        let groupID: String
        let epoch: UInt32?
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
        /// Set for a group chat message. Nil for invites, which must still
        /// alert after the user left the group.
        let groupMessage: GroupMessageRef?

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
            isGroupMessage: Bool = false,
            groupMessage: GroupMessageRef? = nil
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
            self.groupMessage = groupMessage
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
        groupMessage: GroupMessageRef?,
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
        if let groupMessage {
            if metadata.mutedGroupIDs.contains(groupMessage.groupID) {
                return true
            }
            // Mirrors `GroupStore.isRemoved`: a later epoch can belong to a
            // new invite, so it alerts.
            if let leftEpoch = metadata.leftGroupEpochs[groupMessage.groupID],
               groupMessage.epoch.map({ $0 <= leftEpoch }) ?? true {
                return true
            }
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
            groupMessage: decrypted.groupMessage,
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
                    groupMessage: decrypted.groupMessage,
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

}
