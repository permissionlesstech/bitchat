//
// PushSeenEventIDHandshakeTests.swift
// bitchatTests
//
// Tests for the seen-ID handshake between the main app and the Notification
// Service Extension on the coalesced path, which the app takes on the default
// container. The app records an event as seen and then decides whether to
// post its own alert; the extension reads the same store to drop its alert.
//

import Foundation
import os
import Testing
import UserNotifications
@testable import bitchat

struct PushSeenEventIDHandshakeTests {

    /// Trailing writes that the bridge asked to run later.
    private final class ScheduledFlushes {
        private var flushes: [@Sendable () -> Void] = []

        var count: Int { flushes.count }

        func add(_ flush: @escaping @Sendable () -> Void) {
            flushes.append(flush)
        }

        func runAll() {
            let due = flushes
            flushes.removeAll()
            due.forEach { $0() }
        }
    }

    /// An explicit store and lock file that stand in for the App Group.
    private struct Container {
        let defaults: UserDefaults
        let lockFileURL: URL
        let flushes = ScheduledFlushes()

        var seen: [String]? {
            defaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey)
        }

        func record(_ ids: [String]) {
            PushNotificationExtensionBridge.recordSeenEventIDs(
                ids,
                in: defaults,
                lockFileURL: lockFileURL,
                scheduleFlush: { flushes.add($0) }
            )
        }
    }

    /// Runs `body` with its own store, lock file and pending state, so a
    /// suite that wipes the default container in parallel cannot interfere.
    private func withContainer(_ body: (Container) throws -> Void) throws {
        // The default-container `sync` and `clearAll` calls below must stop
        // before they reach the real Keychain and App Group.
        try #require(TestEnvironment.isRunningTests)

        let suiteName = "push-seen-handshake-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let lockDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-seen-handshake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        let pending = OSAllocatedUnfairLock(
            initialState: PushNotificationExtensionBridge.PendingSeenState()
        )
        try PushNotificationExtensionBridge.$pendingSeenStateOverride.withValue(pending) {
            try body(Container(
                defaults: defaults,
                lockFileURL: lockDir.appendingPathComponent(".pushExt.lock")
            ))
        }
    }

    @Test func firstRecordIsInTheSharedStoreBeforeTheCallerDecidesToNotify() throws {
        try withContainer { container in
            container.record(["rumor-1", "gift-wrap-1"])

            // No trailing write has run yet.
            #expect(container.seen == ["rumor-1", "gift-wrap-1"])
            #expect(container.flushes.count == 1)
        }
    }

    @Test func pushHandledRightAfterTheAppRecordedTheEventIsSuppressed() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()

        try withContainer { container in
            PushNotificationExtensionBridge.sync(
                nostrPrivateKey: recipient.privateKey,
                hideMessagePreviews: false,
                persistPrivateHistory: true,
                in: container.defaults,
                lockFileURL: container.lockFileURL
            )

            func processPush(for wrap: NostrEvent) -> UNMutableNotificationContent {
                let content = UNMutableNotificationContent()
                content.userInfo = ["event_id": wrap.id, "gw": ["p": wrap.pubkey, "c": wrap.content]]
                _ = NotificationServiceProcessor.process(
                    content: content,
                    sharedDefaults: container.defaults,
                    recipientPrivateKey: recipient.privateKey,
                    lockFileURL: container.lockFileURL
                )
                return content
            }

            // The app gets the event from a relay and records it. The push for
            // the same event reaches the extension before any trailing write.
            let seenByApp = try NostrProtocol.createNIP17PrivateMessage(
                content: "the app shows this one",
                recipientPubkey: recipient.publicKeyHex,
                senderIdentity: sender
            )
            container.record([seenByApp.id])
            #expect(NotificationServiceProcessor.shouldSuppressNotification(processPush(for: seenByApp)))

            // Control: an event the app did not record still alerts.
            let notSeenByApp = try NostrProtocol.createNIP17PrivateMessage(
                content: "only the push delivers this one",
                recipientPubkey: recipient.publicKeyHex,
                senderIdentity: sender
            )
            #expect(!NotificationServiceProcessor.shouldSuppressNotification(processPush(for: notSeenByApp)))
        }
    }

    @Test func recordsInsideTheWindowShareOneTrailingWrite() throws {
        try withContainer { container in
            container.record(["evt-a"])
            container.record(["evt-b"])
            container.record(["evt-c", "evt-b"])

            #expect(container.seen == ["evt-a"])
            #expect(container.flushes.count == 1)

            container.flushes.runAll()
            #expect(container.seen == ["evt-a", "evt-b", "evt-c"])

            // The window is over, so the next record is written at once again.
            container.record(["evt-d"])
            #expect(container.seen == ["evt-a", "evt-b", "evt-c", "evt-d"])
            #expect(container.flushes.count == 1)
        }
    }

    @Test func bridgeSyncKeepsPendingSeenIDs() throws {
        try withContainer { container in
            container.record(["evt-a"])
            container.record(["evt-b"])

            // A routine sync of the default container, as on a block or mute change.
            PushNotificationExtensionBridge.sync(nostrPrivateKey: Data(repeating: 7, count: 32))

            container.flushes.runAll()
            #expect(container.seen == ["evt-a", "evt-b"])
        }
    }

    @Test func panicWipeStillDropsPendingSeenIDs() throws {
        try withContainer { container in
            container.record(["evt-a"])
            container.record(["evt-b"])

            // Under tests this resets the pending state and stops. The explicit
            // store stands in for the App Group, so "evt-a" stays in it.
            PushNotificationExtensionBridge.clearAll()

            container.flushes.runAll()
            #expect(container.seen == ["evt-a"])

            // A record after the wipe starts a new window and is written at once.
            container.record(["evt-c"])
            container.flushes.runAll()
            #expect(container.seen == ["evt-a", "evt-c"])
        }
    }
}
