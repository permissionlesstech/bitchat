//
// NotificationService.swift
// bitchatNotificationServiceExtension
//
// Zero-knowledge on-device push notification decryptor.
// Receives an opaque NIP-17 kind-1059 gift-wrap payload from APNs (`gw: {p, c}`),
// decrypts the two NIP-44 v2 layers locally using the user's Nostr private key
// from the shared Keychain access group, and updates the notification banner
// in-place before iOS displays it — with zero network calls and zero plaintext
// ever exposed to Apple or the push gateway.
//
// This is free and unencumbered software released into the public domain.
//

import BitSecp256k1
import CryptoKit
import Foundation
import os
import Security
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    private static let log = Logger(subsystem: "chat.bitchat.NotificationServiceExtension", category: "PushExt")
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?

    private static let defaultBundleID = "chat.bitchat"
    private static let hidePreviewsKey = "pushExt.hideMessagePreviews"
    private static let persistHistoryKey = "pushExt.persistPrivateHistory"
    private static let peerNamesKey = "pushExt.peerNames"
    private static let peerIDsKey = "pushExt.peerIDs"
    private static let blockedPubkeysKey = "pushExt.blockedPubkeys"
    private static let mutedPubkeysKey = "pushExt.mutedPubkeys"
    private static let deliveredEventIDsKey = "pushExt.deliveredEventIDs"
    private static let seenEventIDsKey = "pushExt.seenEventIDs"
    private static let pendingHandoffsKey = "pushExt.pendingHandoffs"
    private static let maxDeliveredEventIDs = 256
    private static let maxPendingHandoffs = 16
    private static let handoffTTLSeconds = 24 * 60 * 60
    private static let maxCiphertextBytes = 64 * 1024
    private static let maxPlaintextBytes = 16 * 1024
    private static let maxRumorLookbackSeconds = 86_400
    private static let maxRumorClockSkewSeconds = 900
    private static let strippedUntrustedUserInfoKeys: [String] = [
        "senderNostrPubkey",
        "rumorID",
        "rumorTimestamp",
        "decryptedContent",
        "peerID",
        "bitchat_handoff_id",
        "bitchat_silent_control"
    ]

    private struct PendingAuthenticatedHandoff: Codable {
        let id: String
        let recipientPubkeyHex: String
        let senderPubkeyHex: String
        let peerID: String?
        let rumorID: String?
        let rumorTimestamp: Int?
        let decryptedContent: String?
        let storedAt: Int
    }

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        let mutable = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()

        // Snapshot remote APNs fields before stripping any attacker-supplied
        // internal handoff keys so even timeout/error paths never forward them.
        let incomingUserInfo = mutable.userInfo as? [String: Any]
        let incomingEventID = incomingUserInfo?["event_id"] as? String
        let incomingGiftWrap = incomingUserInfo?["gw"] as? [String: Any]
        var sanitizedInfo = mutable.userInfo
        for key in Self.strippedUntrustedUserInfoKeys {
            sanitizedInfo.removeValue(forKey: key)
        }
        mutable.userInfo = sanitizedInfo
        self.bestAttemptContent = mutable

        let appGroupID = (Bundle.main.object(forInfoDictionaryKey: "AppGroupID") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "group.\(Self.defaultBundleID)"
        let sharedDefaults = UserDefaults(suiteName: appGroupID)
        // Fail closed: default to hiding message previews whenever the preference
        // has not been explicitly synced or the App Group store is unavailable.
        let hidePreviews = (sharedDefaults?.object(forKey: Self.hidePreviewsKey) as? Bool) ?? true
        let persistPrivateHistory = (sharedDefaults?.object(forKey: Self.persistHistoryKey) as? Bool) ?? false

        if let gw = incomingGiftWrap,
           let ephemeralPubHex = gw["p"] as? String,
           let ciphertext = gw["c"] as? String {
            if let recipientPrivateKey = Self.loadNostrPrivateKey() {
                if let decrypted = Self.decryptGiftWrap(
                    ephemeralPubkeyHex: ephemeralPubHex,
                    ciphertext: ciphertext,
                    recipientPrivateKey: recipientPrivateKey
                ) {
                    let senderHex = decrypted.senderPubkeyHex.lowercased()
                    let blockedPubkeys = Set(
                        (sharedDefaults?.stringArray(forKey: Self.blockedPubkeysKey) ?? []).map { $0.lowercased() }
                    )
                    let mutedPubkeys = Set(
                        (sharedDefaults?.stringArray(forKey: Self.mutedPubkeysKey) ?? []).map { $0.lowercased() }
                    )
                    let isBlockedSender = blockedPubkeys.contains(senderHex)
                    let isMutedSender = mutedPubkeys.contains(senderHex)
                    let deliveredSet = Set(sharedDefaults?.stringArray(forKey: Self.deliveredEventIDsKey) ?? [])
                    let mainAppSeenSet = Set(sharedDefaults?.stringArray(forKey: Self.seenEventIDsKey) ?? [])
                    let candidateIDs = [incomingEventID, decrypted.rumorID, decrypted.embeddedMessageID]
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }
                    let isAlreadySeen = candidateIDs.contains { deliveredSet.contains($0) || mainAppSeenSet.contains($0) }
                    Self.log.info("Decrypted push DM on-device (hidePreviews=\(hidePreviews), silentControl=\(decrypted.isSilentControl), blocked=\(isBlockedSender), muted=\(isMutedSender), alreadySeen=\(isAlreadySeen))")
                    var updatedInfo = sanitizedInfo
                    if decrypted.isSilentControl || isBlockedSender || isMutedSender || isAlreadySeen {
                        // Control traffic, stale/already-seen DMs, blocked senders, and muted
                        // conversations must never surface as audible "New private message" alerts.
                        mutable.title = ""
                        mutable.subtitle = ""
                        mutable.body = ""
                        mutable.sound = nil
                        mutable.badge = nil
                        mutable.interruptionLevel = .passive
                        mutable.relevanceScore = 0
                        updatedInfo["bitchat_silent_control"] = true
                        mutable.userInfo = updatedInfo
                        contentHandler(mutable)
                        return
                    }

                    let peerNames = sharedDefaults?.dictionary(forKey: Self.peerNamesKey) as? [String: String] ?? [:]
                    let peerIDs = sharedDefaults?.dictionary(forKey: Self.peerIDsKey) as? [String: String] ?? [:]

                    let mappedPeerID = peerIDs[senderHex].flatMap { $0.isEmpty ? nil : $0 }
                    if let mappedPeerID {
                        mutable.threadIdentifier = "private-\(mappedPeerID)"
                    } else {
                        mutable.threadIdentifier = "private-nostr_\(senderHex.prefix(16))"
                    }

                    // Store authenticated handoff sealed with ChaCha20-Poly1305 under a key
                    // derived from the shared Keychain Nostr private key so plaintext never
                    // lands unencrypted in App Group preferences. When local private history
                    // is disabled (RAM-only mode), omit message content from the handoff.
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
                            storedAt: Int(Date().timeIntervalSince1970)
                        )
                        if Self.storeAuthenticatedHandoff(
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
                            displayName = Self.shortNpub(forHex: senderHex)
                        }
                        mutable.title = displayName
                        if let preview = decrypted.previewText, !preview.isEmpty {
                            mutable.body = preview
                        }
                    }

                    // Record outer gift-wrap ID, inner rumor ID, and embedded BitChat message ID
                    // so the main app does not post a duplicate local notification on sync.
                    if let sharedDefaults {
                        var delivered = sharedDefaults.stringArray(forKey: Self.deliveredEventIDsKey) ?? []
                        if let eventID = incomingEventID, !eventID.isEmpty, !delivered.contains(eventID) {
                            delivered.append(eventID)
                        }
                        if let rumorID = decrypted.rumorID, !rumorID.isEmpty, !delivered.contains(rumorID) {
                            delivered.append(rumorID)
                        }
                        if let embeddedID = decrypted.embeddedMessageID, !embeddedID.isEmpty, !delivered.contains(embeddedID) {
                            delivered.append(embeddedID)
                        }
                        if delivered.count > Self.maxDeliveredEventIDs {
                            delivered.removeFirst(delivered.count - Self.maxDeliveredEventIDs)
                        }
                        sharedDefaults.set(delivered, forKey: Self.deliveredEventIDsKey)
                    }
                } else {
                    Self.log.warning("Failed to decrypt push gift wrap payload")
                }
            } else {
                Self.log.warning("Shared Nostr key unavailable in Keychain for push extension")
            }
        } else {
            Self.log.info("Push payload has no inline encrypted gw field")
        }

        contentHandler(mutable)
    }

    override func serviceExtensionTimeWillExpire() {
        if let contentHandler, let bestAttemptContent {
            contentHandler(bestAttemptContent)
        }
    }

    // MARK: - NIP-17 / NIP-44 v2 Decryption

    struct DecryptedPushDM {
        let recipientPubkeyHex: String
        let senderPubkeyHex: String
        let rumorID: String?
        let embeddedMessageID: String?
        let createdAt: Int?
        let fullContent: String?
        let previewText: String?
        let isSilentControl: Bool
    }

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

        // Stale authentic DMs older than the lookback window must be silenced rather
        // than returning `nil` (which would fall back to the default APNs alert banner).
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

        // Multi-device NIP-17 self-copy addressed to our own pubkey is never a new-message alert.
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

        guard rawContent.utf8.count <= maxPlaintextBytes else {
            return nil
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

        let preview = trimmed.count > 240 ? String(trimmed.prefix(240)) + "…" : trimmed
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

    private static func storeAuthenticatedHandoff(
        _ handoff: PendingAuthenticatedHandoff,
        in sharedDefaults: UserDefaults,
        nostrPrivateKey: Data
    ) -> Bool {
        guard nostrPrivateKey.count == 32 else { return false }
        let sealingKey = handoffSealingKey(nostrPrivateKey: nostrPrivateKey)
        var handoffs: [PendingAuthenticatedHandoff] = []
        if let raw = sharedDefaults.data(forKey: pendingHandoffsKey),
           let box = try? ChaChaPoly.SealedBox(combined: raw),
           let plaintext = try? ChaChaPoly.open(box, using: sealingKey),
           let decoded = try? JSONDecoder().decode([PendingAuthenticatedHandoff].self, from: plaintext) {
            handoffs = decoded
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
        guard let encoded = try? JSONEncoder().encode(handoffs),
              let sealed = try? ChaChaPoly.seal(encoded, using: sealingKey) else {
            return false
        }
        sharedDefaults.set(sealed.combined, forKey: pendingHandoffsKey)
        return true
    }

    /// Classifies an embedded `bitchat1:` binary packet to distinguish user-visible
    /// messages from background control traffic (delivery/read receipts, key updates,
    /// verification challenges, route exchanges, and silent Crew location beacons).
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

        let payloadLength: Int
        if version == 1 {
            payloadLength = (Int(packet[packet.startIndex + 12]) << 8) | Int(packet[packet.startIndex + 13])
        } else {
            payloadLength = (Int(packet[packet.startIndex + 12]) << 24)
                | (Int(packet[packet.startIndex + 13]) << 16)
                | (Int(packet[packet.startIndex + 14]) << 8)
                | Int(packet[packet.startIndex + 15])
        }

        let payloadStart = headerSize + 8 + (hasRecipient ? 8 : 0)
        guard payloadLength > 0, payloadStart + payloadLength <= packet.count else {
            return (nil, nil, true)
        }
        let payload = packet[payloadStart..<(payloadStart + payloadLength)]

        // MessageType.groupMessage = 0x25
        if msgType == 0x25 {
            if !isCompressed, isSilentGroupTelemetryEnvelope(payload) {
                return (nil, nil, true)
            }
            return ("New group message", nil, false)
        }

        // MessageType.noiseEncrypted = 0x11
        guard msgType == 0x11 else {
            return (nil, nil, true)
        }
        if isCompressed {
            // Control packets (acks, receipts, route exchanges) are small and never compressed.
            return (nil, nil, false)
        }
        guard let noiseType = payload.first else { return (nil, nil, true) }
        switch noiseType {
        case 0x01: // NoisePayloadType.privateMessage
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
                let preview = trimmed.count > 240 ? String(trimmed.prefix(240)) + "…" : trimmed
                return (preview, decoded.messageID, false)
            }
            return (nil, decoded.messageID, false)
        case 0x06: // NoisePayloadType.groupInvite
            return ("Group invitation", nil, false)
        case 0x20: // NoisePayloadType.privateFile
            return ("New media message", nil, false)
        default:
            // readReceipt (0x02), delivered (0x03), groupKeyUpdate (0x07),
            // verifyChallenge/Response (0x10/0x11), authenticatedPeerState (0x21),
            // nostrRouteExchange (0x22), voiceFrame (0x08) -> silent control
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
        guard let convKey = try? NIP44v2.conversationKey(
            privateKey: recipientPrivateKey,
            peerXOnlyPublicKey: senderPubkeyData
        ) else {
            return nil
        }
        return try? NIP44v2.decrypt(payload: ciphertext, conversationKey: convKey)
    }

    /// Supports BitChat's legacy `v2:<base64url(nonce24 || ciphertext || tag)>`
    /// XChaCha20-Poly1305 envelope (matching `NostrProtocol.decrypt` byte-for-byte).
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
            guard let shared = try? BitSecp256k1.ecdhCompressed(
                privateKey: recipientPrivateKey,
                compressedPublicKey: compressed
            ) else {
                return nil
            }
            let derived = HKDF<CryptoKit.SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: shared),
                salt: Data(),
                info: Data("nip44-v2".utf8),
                outputByteCount: 32
            )
            let keyData = derived.withUnsafeBytes { Data($0) }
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

    // MARK: - Keychain & Helpers

    private static func loadNostrPrivateKey() -> Data? {
        let service = "\(defaultBundleID).pushExt"
        let account = "nostrPrivateKey"
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        if let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String, !prefix.isEmpty {
            query[kSecAttrAccessGroup as String] = "\(prefix)\(defaultBundleID).push"
        }

        var result: AnyObject?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecMissingEntitlement || status == errSecItemNotFound, query[kSecAttrAccessGroup as String] != nil {
            query.removeValue(forKey: kSecAttrAccessGroup as String)
            status = SecItemCopyMatching(query as CFDictionary, &result)
        }
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
            return nil
        }
        return data
    }

    private static func shortNpub(forHex hex: String) -> String {
        if let data = hexData(hex),
           let npub = try? Bech32.encode(hrp: "npub", data: data),
           npub.count > 16 {
            return "\(npub.prefix(10))…\(npub.suffix(6))"
        }
        return String(hex.prefix(12))
    }

    private static func hexData(_ hex: String) -> Data? {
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
