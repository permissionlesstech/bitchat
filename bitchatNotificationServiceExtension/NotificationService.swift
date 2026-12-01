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

    private struct DeliveryState {
        var contentHandler: ((UNNotificationContent) -> Void)?
        var fallbackContent: UNMutableNotificationContent?
        var delivered = false
    }

    private let deliveryLock = OSAllocatedUnfairLock(initialState: DeliveryState())

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        // Prepare a pre-sanitized timeout fallback BEFORE any Keychain or App Group
        // IPC so `serviceExtensionTimeWillExpire()` can never expose untrusted
        // gateway alert strings, forged `userInfo`, or forged `threadIdentifier`.
        let fallback = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        NotificationServiceProcessor.sanitizeUntrustedContent(fallback)

        deliveryLock.withLock { state in
            state.contentHandler = contentHandler
            state.fallbackContent = fallback
            state.delivered = false
        }

        let mutable = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()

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
            recipientPrivateKey?.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress, raw.count > 0 {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
            recipientPrivateKey = nil
        }

        let decrypted = NotificationServiceProcessor.process(
            content: mutable,
            sharedDefaults: sharedDefaults,
            recipientPrivateKey: recipientPrivateKey
        )
        if let decrypted {
            Self.log.info("Decrypted push DM on-device (silentControl=\(decrypted.isSilentControl))")
        }

        deliverOnce(mutable)
    }

    override func serviceExtensionTimeWillExpire() {
        let pending: (((UNNotificationContent) -> Void), UNMutableNotificationContent)? = deliveryLock.withLock { state in
            guard !state.delivered,
                  let handler = state.contentHandler,
                  let fallback = state.fallbackContent else {
                return nil
            }
            state.delivered = true
            state.contentHandler = nil
            state.fallbackContent = nil
            return (handler, fallback)
        }
        if let (handler, fallback) = pending {
            handler(fallback)
        }
    }

    private func deliverOnce(_ content: UNNotificationContent) {
        let handler: ((UNNotificationContent) -> Void)? = deliveryLock.withLock { state in
            guard !state.delivered, let handler = state.contentHandler else {
                return nil
            }
            state.delivered = true
            state.contentHandler = nil
            state.fallbackContent = nil
            return handler
        }
        handler?(content)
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
