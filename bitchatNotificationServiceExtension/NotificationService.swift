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
@preconcurrency import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    #if DEBUG
    private static let log = Logger(subsystem: "chat.bitchat.NotificationServiceExtension", category: "PushExt")
    #endif

    private struct DeliveryState {
        var contentHandler: ((UNNotificationContent) -> Void)?
        var fallbackContent: UNMutableNotificationContent?
        var delivered = false
    }

    private let deliveryLock = NSLock()
    private var deliveryState = DeliveryState()

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        // Prepare a pre-sanitized timeout fallback BEFORE any Keychain or App Group
        // IPC so `serviceExtensionTimeWillExpire()` can never expose untrusted
        // gateway alert strings, forged `userInfo`, or forged `threadIdentifier`.
        let fallback = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        NotificationServiceProcessor.sanitizeUntrustedContent(fallback)

        deliveryLock.lock()
        deliveryState.contentHandler = contentHandler
        deliveryState.fallbackContent = fallback
        deliveryState.delivered = false
        deliveryLock.unlock()

        let mutable = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()

        let mainBundleID = NotificationServiceProcessor.resolveMainBundleID(
            extensionBundleID: Bundle.main.bundleIdentifier
        )
        let appGroupID = NotificationServiceProcessor.resolveAppGroupID(
            infoValue: Bundle.main.object(forInfoDictionaryKey: "AppGroupID") as? String,
            fallbackBundleID: mainBundleID
        )
        let sharedDefaults = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil
            ? UserDefaults(suiteName: appGroupID)
            : nil
        let lockFileURL = NotificationServiceProcessor.defaultLockFileURL(appGroupID: appGroupID)
        let initialPanicGeneration = NotificationServiceProcessor.currentPanicGeneration(
            in: sharedDefaults,
            lockFileURL: lockFileURL
        )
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
            recipientPrivateKey: recipientPrivateKey,
            initialPanicGeneration: initialPanicGeneration,
            lockFileURL: lockFileURL
        )
        #if DEBUG
        if let decrypted {
            Self.log.info("Decrypted push DM on-device (silentControl=\(decrypted.isSilentControl))")
        }
        #else
        _ = decrypted
        #endif

        let supportsFiltering = NotificationServiceProcessor.supportsNotificationFiltering(
            infoValue: Bundle.main.object(forInfoDictionaryKey: "NotificationFilteringEntitled")
        )
        let isSuppressed = NotificationServiceProcessor.shouldSuppressNotification(mutable)
        let staleSuppressedIDs = NotificationServiceProcessor.takeAndRecordSuppressedRequestIDs(
            currentRequestID: request.identifier,
            isCurrentSuppressed: isSuppressed && !supportsFiltering,
            in: sharedDefaults,
            lockFileURL: lockFileURL
        )
        if !staleSuppressedIDs.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: staleSuppressedIDs)
        }

        deliverOnce(
            NotificationServiceProcessor.deliveryContent(
                for: mutable,
                supportsNotificationFiltering: supportsFiltering
            )
        )
    }

    override func serviceExtensionTimeWillExpire() {
        deliveryLock.lock()
        let pending: (((UNNotificationContent) -> Void), UNMutableNotificationContent)?
        if !deliveryState.delivered,
           let handler = deliveryState.contentHandler,
           let fallback = deliveryState.fallbackContent {
            deliveryState.delivered = true
            deliveryState.contentHandler = nil
            deliveryState.fallbackContent = nil
            pending = (handler, fallback)
        } else {
            pending = nil
        }
        deliveryLock.unlock()
        if let (handler, fallback) = pending {
            handler(fallback)
        }
    }

    private func deliverOnce(_ content: UNNotificationContent) {
        deliveryLock.lock()
        let handler: ((UNNotificationContent) -> Void)?
        if !deliveryState.delivered, let current = deliveryState.contentHandler {
            deliveryState.delivered = true
            deliveryState.contentHandler = nil
            deliveryState.fallbackContent = nil
            handler = current
        } else {
            handler = nil
        }
        deliveryLock.unlock()
        handler?(content)
    }

    // MARK: - Keychain

    private static func loadNostrPrivateKey(mainBundleID: String) -> Data? {
        let candidateBundleIDs = Array(NSOrderedSet(array: [mainBundleID, NotificationServiceProcessor.defaultBundleID]))
            .compactMap { $0 as? String }
        let appIdentifierPrefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String
        let developmentTeamID = Bundle.main.object(forInfoDictionaryKey: "DevelopmentTeamID") as? String
        let pushKeychainGroup = Bundle.main.object(forInfoDictionaryKey: "PushKeychainGroup") as? String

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
            if let accessGroup = NotificationServiceProcessor.resolvePushKeychainAccessGroup(
                mainBundleID: bundleID,
                appIdentifierPrefix: appIdentifierPrefix,
                developmentTeamID: developmentTeamID,
                pushKeychainGroup: pushKeychainGroup
            ) {
                query[kSecAttrAccessGroup as String] = accessGroup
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
