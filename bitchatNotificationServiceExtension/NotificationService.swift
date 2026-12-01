//
// NotificationService.swift
// bitchatNotificationServiceExtension
//
// Zero-knowledge on-device push notification decryptor.
// Delegates decryption, preview redaction, alert sanitization, and
// ChaCha20-Poly1305 handoff sealing to `NotificationServiceProcessor` so the
// exact production logic is covered by automated unit tests.
//
// This is free and unencumbered software released into the public domain.
//

import Foundation
import os
import Security
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    private static let log = Logger(subsystem: "chat.bitchat.NotificationServiceExtension", category: "PushExt")
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        self.contentHandler = contentHandler
        let mutable = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        self.bestAttemptContent = mutable

        let mainBundleID = NotificationServiceProcessor.resolveMainBundleID(
            extensionBundleID: Bundle.main.bundleIdentifier
        )
        let appGroupID = NotificationServiceProcessor.resolveAppGroupID(
            infoValue: Bundle.main.object(forInfoDictionaryKey: "AppGroupID") as? String,
            fallbackBundleID: mainBundleID
        )
        let sharedDefaults = UserDefaults(suiteName: appGroupID)
        var recipientPrivateKey = Self.loadNostrPrivateKey(mainBundleID: mainBundleID)
        defer {
            if var key = recipientPrivateKey {
                let count = key.count
                key.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress {
                        _ = memset_s(base, count, 0, count)
                    }
                }
                recipientPrivateKey = nil
            }
        }

        let decrypted = NotificationServiceProcessor.process(
            content: mutable,
            sharedDefaults: sharedDefaults,
            recipientPrivateKey: recipientPrivateKey
        )
        if let decrypted {
            Self.log.info("Decrypted push DM on-device (silentControl=\(decrypted.isSilentControl))")
        }

        contentHandler(mutable)
    }

    override func serviceExtensionTimeWillExpire() {
        if let contentHandler, let bestAttemptContent {
            // Ensure timeout fallback never exposes untrusted gateway alert text.
            if bestAttemptContent.title.isEmpty && bestAttemptContent.body.isEmpty {
                bestAttemptContent.title = NotificationServiceProcessor.fallbackTitle
                bestAttemptContent.body = NotificationServiceProcessor.fallbackBody
            }
            contentHandler(bestAttemptContent)
        }
    }

    // MARK: - Keychain

    private static func loadNostrPrivateKey(mainBundleID: String) -> Data? {
        let candidateBundleIDs = Array(NSOrderedSet(array: [mainBundleID, NotificationServiceProcessor.defaultBundleID]))
            .compactMap { $0 as? String }
        let prefix = (Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String)
            .flatMap { $0.isEmpty ? nil : $0 }

        for bundleID in candidateBundleIDs {
            let service = "\(bundleID).pushExt"
            let account = "nostrPrivateKey"
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            if let prefix {
                query[kSecAttrAccessGroup as String] = "\(prefix)\(bundleID).push"
            }

            var result: AnyObject?
            var status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecMissingEntitlement || status == errSecItemNotFound, query[kSecAttrAccessGroup as String] != nil {
                query.removeValue(forKey: kSecAttrAccessGroup as String)
                status = SecItemCopyMatching(query as CFDictionary, &result)
            }
            if status == errSecSuccess, let data = result as? Data, data.count == 32 {
                return data
            }
        }
        return nil
    }
}
