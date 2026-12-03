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
import CryptoKit
import Foundation
import UserNotifications

enum NotificationServiceProcessor {
    static let defaultBundleID = "chat.bitchat"
    static let fallbackTitle = "bitchat"
    static var fallbackBody: String {
        localized("push.fallback.new_private_message", fallback: "New private message")
    }
    static let genericPrivateThreadID = "bitchat-private"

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
    static let pendingHandoffsKey = "pushExt.pendingHandoffs"
    static let sealedMetadataKey = "pushExt.sealedMetadata"

    struct SealedExtensionMetadata: Codable, Equatable, Sendable {
        var peerNames: [String: String]
        var peerIDs: [String: String]
        var blockedPubkeys: [String]
        var mutedPubkeys: [String]

        init(
            peerNames: [String: String] = [:],
            peerIDs: [String: String] = [:],
            blockedPubkeys: [String] = [],
            mutedPubkeys: [String] = []
        ) {
            self.peerNames = peerNames
            self.peerIDs = peerIDs
            self.blockedPubkeys = blockedPubkeys
            self.mutedPubkeys = mutedPubkeys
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

    private static let sharedDefaultsLock = NSLock()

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
    /// is true so iOS's `com.apple.developer.usernotifications.filtering` entitlement
    /// drops background remote alerts for blocked/muted/already-seen/control envelopes.
    static func deliveryContent(for processedContent: UNMutableNotificationContent) -> UNNotificationContent {
        if shouldSuppressNotification(processedContent) {
            return UNNotificationContent()
        }
        return processedContent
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
        now: Date = Date()
    ) -> DecryptedPushDM? {
        let incomingUserInfo = mutable.userInfo as? [String: Any]
        let incomingEventID = incomingUserInfo?["event_id"] as? String
        let incomingGiftWrap = incomingUserInfo?["gw"] as? [String: Any]
        let isOversizedGiftWrap = (incomingUserInfo?["gw_oversized"] as? Bool) == true

        // Unconditionally sanitize gateway-supplied userInfo, banner strings, and
        // thread grouping before decryption so missing `gw`, decrypt failure,
        // timeout, or `hidePreviews == true` can never surface spoofed fields.
        sanitizeUntrustedContent(mutable)
        let sanitizedInfo = mutable.userInfo

        // Fail closed: default to hiding previews whenever preference is unsynced.
        let hidePreviews = (sharedDefaults?.object(forKey: hidePreviewsKey) as? Bool) ?? true
        let persistPrivateHistory = (sharedDefaults?.object(forKey: persistHistoryKey) as? Bool) ?? false

        guard let gw = incomingGiftWrap,
              let ephemeralPubHex = gw["p"] as? String,
              let ciphertext = gw["c"] as? String,
              let recipientPrivateKey,
              let decrypted = decryptGiftWrap(
                  ephemeralPubkeyHex: ephemeralPubHex,
                  ciphertext: ciphertext,
                  recipientPrivateKey: recipientPrivateKey,
                  now: now
              ) else {
            if incomingGiftWrap == nil && isOversizedGiftWrap {
                // When a gift wrap genuinely exceeded APNs's 4 KB limit, sender block/mute
                // status cannot be verified inline: downgrade to quiet passive delivery
                // rather than ringing loud time-sensitive alerts.
                mutable.sound = nil
                mutable.interruptionLevel = .passive
                mutable.relevanceScore = 0
            }
            return nil
        }

        let senderHex = decrypted.senderPubkeyHex.lowercased()
        let metadata = loadMetadata(from: sharedDefaults, nostrPrivateKey: recipientPrivateKey)
        let blockedPubkeys = Set(metadata.blockedPubkeys.map { $0.lowercased() })
        let mutedPubkeys = Set(metadata.mutedPubkeys.map { $0.lowercased() })
        let isBlockedSender = blockedPubkeys.contains(senderHex)
        let isMutedSender = mutedPubkeys.contains(senderHex)
        let deliveredSet = Set(sharedDefaults?.stringArray(forKey: deliveredEventIDsKey) ?? [])
        let mainAppSeenSet = Set(sharedDefaults?.stringArray(forKey: seenEventIDsKey) ?? [])
        let candidateIDs = [incomingEventID, decrypted.rumorID, decrypted.embeddedMessageID]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        let isAlreadySeen = candidateIDs.contains { deliveredSet.contains($0) || mainAppSeenSet.contains($0) }

        var updatedInfo = sanitizedInfo
        if decrypted.isSilentControl || isBlockedSender || isMutedSender || isAlreadySeen {
            mutable.title = ""
            mutable.subtitle = ""
            mutable.body = ""
            mutable.sound = nil
            mutable.badge = nil
            mutable.interruptionLevel = .passive
            mutable.relevanceScore = 0
            updatedInfo["bitchat_silent_control"] = true
            mutable.userInfo = updatedInfo
            return decrypted
        }

        let peerNames = metadata.peerNames
        let peerIDs = metadata.peerIDs
        let mappedPeerID = peerIDs[senderHex].flatMap { $0.isEmpty ? nil : $0 }

        // Only attach per-sender thread grouping when previews are enabled
        // (using the main app's canonical `dm-<peerID>` format so opening the
        // conversation clears delivered APNs banners); when previews are hidden,
        // keep a single generic thread identifier to prevent sender correlation.
        if !hidePreviews {
            if let mappedPeerID {
                mutable.threadIdentifier = "dm-\(mappedPeerID)"
            } else {
                mutable.threadIdentifier = "dm-nostr_\(senderHex.prefix(16))"
            }
        }

        if let sharedDefaults {
            let handoffID = UUID().uuidString
            let handoff = PendingAuthenticatedHandoff(
                id: handoffID,
                recipientPubkeyHex: decrypted.recipientPubkeyHex,
                senderPubkeyHex: senderHex,
                peerID: mappedPeerID,
                rumorID: decrypted.rumorID ?? incomingEventID,
                rumorTimestamp: decrypted.createdAt,
                decryptedContent: persistPrivateHistory ? decrypted.fullContent : nil,
                storedAt: Int(now.timeIntervalSince1970)
            )
            if storeAuthenticatedHandoff(
                handoff,
                in: sharedDefaults,
                nostrPrivateKey: recipientPrivateKey
            ) {
                updatedInfo["bitchat_handoff_id"] = handoffID
            }
        }
        mutable.userInfo = updatedInfo

        if !hidePreviews {
            let displayName: String
            if let known = peerNames[senderHex], !known.isEmpty {
                displayName = known
            } else {
                displayName = shortNpub(forHex: senderHex)
            }
            mutable.title = displayName
            if let preview = decrypted.previewText, !preview.isEmpty {
                mutable.body = preview
            }
        }

        if let sharedDefaults {
            sharedDefaultsLock.lock()
            defer { sharedDefaultsLock.unlock() }
            var delivered = sharedDefaults.stringArray(forKey: deliveredEventIDsKey) ?? []
            if let eventID = incomingEventID, !eventID.isEmpty, !delivered.contains(eventID) {
                delivered.append(eventID)
            }
            if let rumorID = decrypted.rumorID, !rumorID.isEmpty, !delivered.contains(rumorID) {
                delivered.append(rumorID)
            }
            if let embeddedID = decrypted.embeddedMessageID, !embeddedID.isEmpty, !delivered.contains(embeddedID) {
                delivered.append(embeddedID)
            }
            if delivered.count > maxDeliveredEventIDs {
                delivered.removeFirst(delivered.count - maxDeliveredEventIDs)
            }
            sharedDefaults.set(delivered, forKey: deliveredEventIDsKey)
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

    static func containsCashuBearerToken(_ text: String) -> Bool {
        for prefix in ["cashuA", "cashuB"] {
            var searchStart = text.startIndex
            while let range = text.range(of: prefix, range: searchStart..<text.endIndex) {
                var idx = range.upperBound
                var validCount = 0
                while idx < text.endIndex && validCount < 12 {
                    let ch = text[idx]
                    guard ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == "+" || ch == "/" || ch == "=") else {
                        break
                    }
                    validCount += 1
                    idx = text.index(after: idx)
                }
                if validCount >= 12 {
                    return true
                }
                searchStart = range.upperBound
            }
        }
        return false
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
        let ownPubHex = ownKey.xonlyPublicKey.map { String(format: "%02x", $0) }.joined()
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
              let sealContent = sealDict["content"] as? String,
              sealContent.utf8.count <= maxCiphertextBytes,
              let sealID = sealDict["id"] as? String,
              let sealSigHex = sealDict["sig"] as? String,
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
              rumorPubHex.lowercased() == sealPubHex.lowercased(),
              let rawContent = rumorDict["content"] as? String,
              let createdAt = rumorDict["created_at"] as? Int else {
            return nil
        }

        let rumorTags = rumorDict["tags"] as? [[String]] ?? []
        let senderHex = rumorPubHex.lowercased()
        guard validRumorTags(
            rumorTags,
            isLegacy: outerIsLegacy,
            recipientPubkeyHex: ownPubHex,
            senderPubkeyHex: senderHex
        ) else {
            return nil
        }

        let age = Int(now.timeIntervalSince1970) - createdAt
        guard age >= -maxRumorClockSkewSeconds else {
            return nil
        }

        let rumorID = rumorDict["id"] as? String

        if age > maxRumorLookbackSeconds + maxRumorClockSkewSeconds {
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
                fullContent: nil,
                previewText: classified.previewText,
                isSilentControl: classified.isSilentControl
            )
        }

        if rawContent.utf8.count > maxPlaintextBytes {
            // Preserve authenticated sender metadata so blocked/muted/already-seen
            // suppression still runs even when full content exceeds handoff limits.
            let truncated = String(rawContent.prefix(512))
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
            fullContent: trimmed,
            previewText: preview,
            isSilentControl: false
        )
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
        let serialized: [Any] = [0, pubkeyHex, createdAt, kind, tags, content]
        guard let jsonData = try? JSONSerialization.data(
            withJSONObject: serialized,
            options: [.withoutEscapingSlashes]
        ) else {
            return false
        }
        let digest = Data(CryptoKit.SHA256.hash(data: jsonData))
        let computedID = digest.map { String(format: "%02x", $0) }.joined()
        guard computedID == idHex.lowercased() else {
            return false
        }
        return BitSecp256k1.verifySchnorr(
            signature: signatureData,
            message: [UInt8](digest),
            xonlyPublicKey: pubkeyData
        )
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
                && tags[0][1].lowercased() == recipientPubkeyHex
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

    static func sealMetadata(
        _ metadata: SealedExtensionMetadata,
        nostrPrivateKey: Data
    ) -> Data? {
        guard nostrPrivateKey.count == 32,
              var encoded = try? JSONEncoder().encode(metadata) else {
            return nil
        }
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
        guard nostrPrivateKey.count == 32,
              let box = try? ChaChaPoly.SealedBox(combined: combined),
              var plaintext = try? ChaChaPoly.open(
                  box,
                  using: metadataSealingKey(nostrPrivateKey: nostrPrivateKey)
              ) else {
            return nil
        }
        defer { zeroize(&plaintext) }
        return try? JSONDecoder().decode(SealedExtensionMetadata.self, from: plaintext)
    }

    static func loadMetadata(
        from sharedDefaults: UserDefaults?,
        nostrPrivateKey: Data
    ) -> SealedExtensionMetadata {
        guard let sharedDefaults else { return SealedExtensionMetadata() }
        if let raw = sharedDefaults.data(forKey: sealedMetadataKey) {
            return openMetadata(raw, nostrPrivateKey: nostrPrivateKey) ?? SealedExtensionMetadata()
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

    private static func storeAuthenticatedHandoff(
        _ handoff: PendingAuthenticatedHandoff,
        in sharedDefaults: UserDefaults,
        nostrPrivateKey: Data
    ) -> Bool {
        guard nostrPrivateKey.count == 32 else { return false }
        sharedDefaultsLock.lock()
        defer { sharedDefaultsLock.unlock() }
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
    ) -> (previewText: String?, embeddedMessageID: String?, isSilentControl: Bool) {
        let encoded = String(raw.dropFirst("bitchat1:".count))
        var b64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let packet = Data(base64Encoded: b64), packet.count >= 22 else {
            return (nil, nil, true)
        }

        let version = packet[packet.startIndex]
        let headerSize: Int
        switch version {
        case 1: headerSize = 14
        case 2: headerSize = 16
        default: return (nil, nil, true)
        }
        guard packet.count >= headerSize + 8 else { return (nil, nil, true) }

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
            guard payloadOffset < packet.count else { return (nil, nil, true) }
            let hopCount = Int(packet[packet.startIndex + payloadOffset])
            payloadOffset += 1 + hopCount * 8
        }
        guard payloadLength > 0, payloadOffset + payloadLength <= packet.count else {
            return (nil, nil, true)
        }
        let payload = packet[(packet.startIndex + payloadOffset)..<(packet.startIndex + payloadOffset + payloadLength)]

        if msgType == 0x25 {
            if !isCompressed, isSilentGroupTelemetryEnvelope(payload) {
                return (nil, nil, true)
            }
            return (localized("push.preview.new_group_message", fallback: "New group message"), nil, false)
        }

        guard msgType == 0x11 else {
            return (nil, nil, true)
        }
        if isCompressed {
            return (nil, nil, false)
        }
        guard let noiseType = payload.first else { return (nil, nil, true) }
        switch noiseType {
        case 0x01:
            let tlvBytes = payload.dropFirst()
            let decoded = decodePrivateMessage(tlvBytes)
            if let text = decoded.content {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty
                    || trimmed.hasPrefix("[FAVORITED]:")
                    || trimmed.hasPrefix("[UNFAVORITED]:")
                    || trimmed.hasPrefix("verify:") {
                    return (nil, decoded.messageID, true)
                }
                return (sanitizePreviewText(trimmed), decoded.messageID, false)
            }
            return (nil, decoded.messageID, false)
        case 0x06:
            return (localized("push.preview.group_invitation", fallback: "Group invitation"), nil, false)
        case 0x20:
            return (localized("push.preview.new_media_message", fallback: "New media message"), nil, false)
        default:
            return (nil, nil, true)
        }
    }

    private static func decodePrivateMessage(_ data: Data) -> (messageID: String?, content: String?) {
        var idx = data.startIndex
        var messageID: String?
        var content: String?
        while idx < data.endIndex {
            guard data.distance(from: idx, to: data.endIndex) >= 2 else { break }
            let type = data[idx]
            let len = Int(data[data.index(after: idx)])
            let valStart = data.index(idx, offsetBy: 2)
            guard data.distance(from: valStart, to: data.endIndex) >= len else { break }
            let valEnd = data.index(valStart, offsetBy: len)
            if type == 0x00 {
                messageID = String(data: data[valStart..<valEnd], encoding: .utf8)
            } else if type == 0x01 {
                content = String(data: data[valStart..<valEnd], encoding: .utf8)
            }
            idx = valEnd
        }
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

    static func hexData(_ hex: String) -> Data? {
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
