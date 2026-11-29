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
    private static let peerNamesKey = "pushExt.peerNames"
    private static let peerIDsKey = "pushExt.peerIDs"
    private static let deliveredEventIDsKey = "pushExt.deliveredEventIDs"
    private static let maxDeliveredEventIDs = 64

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        let mutable = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        self.bestAttemptContent = mutable

        let appGroupID = (Bundle.main.object(forInfoDictionaryKey: "AppGroupID") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "group.\(Self.defaultBundleID)"
        let sharedDefaults = UserDefaults(suiteName: appGroupID)
        let hidePreviews = sharedDefaults?.bool(forKey: Self.hidePreviewsKey) ?? false

        if let userInfo = mutable.userInfo as? [String: Any],
           let gw = userInfo["gw"] as? [String: Any],
           let ephemeralPubHex = gw["p"] as? String,
           let ciphertext = gw["c"] as? String {
            if let recipientPrivateKey = Self.loadNostrPrivateKey() {
                if let decrypted = Self.decryptGiftWrap(
                    ephemeralPubkeyHex: ephemeralPubHex,
                    ciphertext: ciphertext,
                    recipientPrivateKey: recipientPrivateKey
                ) {
                    Self.log.info("Decrypted push DM on-device (hidePreviews=\(hidePreviews))")
                    let senderHex = decrypted.senderPubkeyHex.lowercased()
                    let peerNames = sharedDefaults?.dictionary(forKey: Self.peerNamesKey) as? [String: String] ?? [:]
                    let peerIDs = sharedDefaults?.dictionary(forKey: Self.peerIDsKey) as? [String: String] ?? [:]

                    var updatedInfo = mutable.userInfo
                    updatedInfo["senderNostrPubkey"] = senderHex
                    if let rumorID = decrypted.rumorID, !rumorID.isEmpty {
                        updatedInfo["rumorID"] = rumorID
                    }
                    if let createdAt = decrypted.createdAt {
                        updatedInfo["rumorTimestamp"] = createdAt
                    }
                    if let fullContent = decrypted.fullContent, !fullContent.isEmpty {
                        updatedInfo["decryptedContent"] = fullContent
                    }
                    if let mappedPeerID = peerIDs[senderHex], !mappedPeerID.isEmpty {
                        updatedInfo["peerID"] = mappedPeerID
                        mutable.threadIdentifier = "private-\(mappedPeerID)"
                    } else {
                        mutable.threadIdentifier = "private-nostr_\(senderHex.prefix(16))"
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

                    // Record both outer gift-wrap event ID and inner rumor ID so the main app
                    // does not post a duplicate local notification when it syncs the same DM.
                    if let sharedDefaults {
                        var delivered = sharedDefaults.stringArray(forKey: Self.deliveredEventIDsKey) ?? []
                        if let eventID = userInfo["event_id"] as? String, !eventID.isEmpty, !delivered.contains(eventID) {
                            delivered.append(eventID)
                        }
                        if let rumorID = decrypted.rumorID, !rumorID.isEmpty, !delivered.contains(rumorID) {
                            delivered.append(rumorID)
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
        let senderPubkeyHex: String
        let rumorID: String?
        let createdAt: Int?
        let fullContent: String?
        let previewText: String?
    }

    static func decryptGiftWrap(
        ephemeralPubkeyHex: String,
        ciphertext: String,
        recipientPrivateKey: Data
    ) -> DecryptedPushDM? {
        guard let ephemeralPubData = hexData(ephemeralPubkeyHex), ephemeralPubData.count == 32 else {
            return nil
        }

        // Layer 1: Gift Wrap (kind 1059) -> Seal (kind 13)
        guard let sealJSON = decryptLayer(
            ciphertext: ciphertext,
            recipientPrivateKey: recipientPrivateKey,
            senderPubkeyData: ephemeralPubData
        ),
              let sealData = sealJSON.data(using: .utf8),
              let sealDict = try? JSONSerialization.jsonObject(with: sealData) as? [String: Any],
              (sealDict["kind"] as? Int) == 13,
              let sealPubHex = sealDict["pubkey"] as? String,
              let sealContent = sealDict["content"] as? String,
              let sealPubData = hexData(sealPubHex), sealPubData.count == 32 else {
            return nil
        }

        // Layer 2: Seal (kind 13) -> Rumor (kind 14)
        guard let rumorJSON = decryptLayer(
            ciphertext: sealContent,
            recipientPrivateKey: recipientPrivateKey,
            senderPubkeyData: sealPubData
        ),
              let rumorData = rumorJSON.data(using: .utf8),
              let rumorDict = try? JSONSerialization.jsonObject(with: rumorData) as? [String: Any],
              let rumorPubHex = rumorDict["pubkey"] as? String,
              rumorPubHex.lowercased() == sealPubHex.lowercased(),
              let rawContent = rumorDict["content"] as? String else {
            return nil
        }

        let rumorID = rumorDict["id"] as? String
        let createdAt = rumorDict["created_at"] as? Int
        let fullContent: String?
        let preview: String?
        if rawContent.hasPrefix("bitchat1:") {
            // Native BitChat Noise-wrapped packet; keep body generic without leaking base64.
            fullContent = nil
            preview = nil
        } else {
            let trimmed = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                fullContent = nil
                preview = nil
            } else {
                fullContent = trimmed
                if trimmed.count > 240 {
                    preview = String(trimmed.prefix(240)) + "…"
                } else {
                    preview = trimmed
                }
            }
        }

        return DecryptedPushDM(
            senderPubkeyHex: rumorPubHex.lowercased(),
            rumorID: rumorID,
            createdAt: createdAt,
            fullContent: fullContent,
            previewText: preview
        )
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
