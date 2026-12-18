//
// RamOnlyPersistencePolicy.swift
// bitchat
//
// The rule shared by stores that keep private data on disk only while
// private history is persisted (Everyday Mode with local history on).
// In Stealth Mode, or with local history off, such a store stays in RAM
// and scrubs its file and its keychain keys.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// The mode gate and the pending key-delete rule of one store.
///
/// - The gate is read live. A store asks `isPersistenceEnabled` before every
///   disk load, key creation and write; a notification is only a prompt.
/// - A scrub deletes the store's keychain keys. If that delete fails (locked
///   or blocked keychain), it stays pending. The store finishes it, in any
///   mode, before it reads, creates or saves a key again, so a key that a
///   scrub meant to destroy never seals new data.
///
/// The type holds no lock. The owning store keeps it on its own actor or
/// under its own lock.
struct RamOnlyPersistencePolicy {
    private let defaults: UserDefaults

    /// True when a scrub could not delete the store's keys.
    private(set) var isKeyScrubPending = false

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// True in Everyday Mode with local history on.
    var isPersistenceEnabled: Bool {
        PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
    }

    /// Records the result of a scrub's key delete. `false` keeps it pending.
    mutating func recordKeyScrub(deleted: Bool) {
        isKeyScrubPending = !deleted
    }

    /// Tries a pending key delete again. Returns `true` when no stale key is
    /// left, which is when the store may use its keys. `deleteKeys` does not
    /// run when nothing is pending.
    @discardableResult
    mutating func finishPendingKeyScrub(_ deleteKeys: () -> Bool) -> Bool {
        guard isKeyScrubPending else { return true }
        isKeyScrubPending = !deleteKeys()
        return !isKeyScrubPending
    }

    /// Posted when the keychain becomes readable after a locked launch.
    static let protectedDataAvailableNotification = EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification

    /// Moments after which a pending key delete is worth another try.
    static var keyScrubRecoveryNotifications: [Notification.Name] {
        var names: [Notification.Name] = [protectedDataAvailableNotification]
        #if os(iOS)
        names.append(UIApplication.willEnterForegroundNotification)
        names.append(UIApplication.didBecomeActiveNotification)
        #elseif os(macOS)
        names.append(NSApplication.didBecomeActiveNotification)
        #endif
        return names
    }
}

/// The notifications a store with a `RamOnlyPersistencePolicy` listens to.
/// The observers are removed when this object is released.
final class RamOnlyPersistenceObservers {
    private let notificationCenter: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(notificationCenter: NotificationCenter) {
        self.notificationCenter = notificationCenter
    }

    /// Starts observing. Call it once, when the owning store is fully set up.
    ///
    /// - Parameters:
    ///   - queue: The queue the handlers run on. `nil` runs them on the posting thread.
    ///   - onModeChange: Runs after `PrivacyModeSettings.didChangeNotification`.
    ///   - onKeyScrubRecovery: Runs after each of `keyScrubRecoveryNotifications`, with its name.
    func start(
        queue: OperationQueue?,
        onModeChange: @escaping @Sendable () -> Void,
        onKeyScrubRecovery: @escaping @Sendable (Notification.Name) -> Void
    ) {
        tokens.append(
            notificationCenter.addObserver(
                forName: PrivacyModeSettings.didChangeNotification,
                object: nil,
                queue: queue
            ) { _ in onModeChange() }
        )
        for name in RamOnlyPersistencePolicy.keyScrubRecoveryNotifications {
            tokens.append(
                notificationCenter.addObserver(forName: name, object: nil, queue: queue) { _ in
                    onKeyScrubRecovery(name)
                }
            )
        }
    }

    deinit {
        for token in tokens {
            notificationCenter.removeObserver(token)
        }
    }
}
