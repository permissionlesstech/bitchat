//
// RamOnlyPersistencePolicyTests.swift
// bitchatTests
//
// Tests for the rule shared by the RAM-only stores.
//

import Foundation
import os
import Testing
@testable import bitchat

struct RamOnlyPersistencePolicyTests {

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "ram-only-policy-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    @Test func gateFollowsTheModeAndTheHistorySwitch() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let center = NotificationCenter()
        let policy = RamOnlyPersistencePolicy(defaults: defaults)

        #expect(policy.isPersistenceEnabled)
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: center)
        #expect(!policy.isPersistenceEnabled)
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)
        #expect(policy.isPersistenceEnabled)
        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)
        #expect(!policy.isPersistenceEnabled)
    }

    @Test func failedKeyDeleteStaysPendingUntilADeleteWorks() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var policy = RamOnlyPersistencePolicy(defaults: defaults)
        #expect(!policy.isKeyScrubPending)

        policy.recordKeyScrub(deleted: false)
        #expect(policy.isKeyScrubPending)
        #expect(!policy.finishPendingKeyScrub { false })
        #expect(policy.isKeyScrubPending)

        #expect(policy.finishPendingKeyScrub { true })
        #expect(!policy.isKeyScrubPending)
    }

    /// The delete is not tied to RAM-only mode: back in Everyday Mode the old
    /// key must go before the store seals anything again.
    @Test func pendingKeyDeleteFinishesInEverydayMode() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let center = NotificationCenter()
        var policy = RamOnlyPersistencePolicy(defaults: defaults)

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)
        policy.recordKeyScrub(deleted: false)
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: center)

        var deleteCalls = 0
        let finished = policy.finishPendingKeyScrub {
            deleteCalls += 1
            return true
        }
        #expect(finished)
        #expect(deleteCalls == 1)
        #expect(!policy.isKeyScrubPending)
    }

    @Test func nothingIsDeletedWhenNoScrubIsPending() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var policy = RamOnlyPersistencePolicy(defaults: defaults)
        policy.recordKeyScrub(deleted: true)

        var deleteCalls = 0
        let finished = policy.finishPendingKeyScrub {
            deleteCalls += 1
            return false
        }
        #expect(finished)
        #expect(deleteCalls == 0)
    }

    @Test func observersForwardNotificationsUntilReleased() {
        let center = NotificationCenter()
        let modeChanges = OSAllocatedUnfairLock(initialState: 0)
        let recoveries = OSAllocatedUnfairLock(initialState: [Notification.Name]())
        var observers: RamOnlyPersistenceObservers? = RamOnlyPersistenceObservers(notificationCenter: center)
        observers?.start(
            queue: nil,
            onModeChange: { modeChanges.withLock { $0 += 1 } },
            onKeyScrubRecovery: { name in recoveries.withLock { $0.append(name) } }
        )
        let recoveryNames = RamOnlyPersistencePolicy.keyScrubRecoveryNotifications
        #expect(recoveryNames.contains(RamOnlyPersistencePolicy.protectedDataAvailableNotification))

        center.post(name: PrivacyModeSettings.didChangeNotification, object: nil)
        for name in recoveryNames {
            center.post(name: name, object: nil)
        }
        #expect(modeChanges.withLock { $0 } == 1)
        #expect(recoveries.withLock { $0 } == recoveryNames)

        observers = nil
        center.post(name: PrivacyModeSettings.didChangeNotification, object: nil)
        for name in recoveryNames {
            center.post(name: name, object: nil)
        }
        #expect(modeChanges.withLock { $0 } == 1)
        #expect(recoveries.withLock { $0 } == recoveryNames)
    }
}
