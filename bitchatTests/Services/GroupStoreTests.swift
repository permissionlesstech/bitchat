//
// GroupStoreTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CryptoKit
import Foundation
import os
import Testing
import BitFoundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
@testable import bitchat

@MainActor
struct GroupStoreTests {

    private func makeMember(seed: UInt8, nickname: String = "peer") -> GroupMember {
        GroupMember(
            fingerprint: Data(repeating: seed, count: 32).hexEncodedString(),
            signingKey: Data(repeating: seed &+ 1, count: 32),
            nickname: nickname
        )
    }

    private func tempFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("group-store-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("groups.json")
    }

    private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String, notificationCenter: NotificationCenter) {
        let suiteName = "group-store-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName, NotificationCenter())
    }

    // MARK: - Create / read

    @Test func createGroupStoresMetadataAndKey() throws {
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let creator = makeMember(seed: 0xC1, nickname: "me")

        let group = try #require(store.createGroup(named: "ops", creator: creator))
        #expect(group.groupID.count == BitchatGroup.groupIDLength)
        #expect(group.epoch == 1)
        #expect(group.members == [creator])
        #expect(group.creatorFingerprint == creator.fingerprint)

        #expect(store.group(withID: group.groupID) == group)
        #expect(store.group(for: group.peerID) == group)
        let key = try #require(store.key(forGroupID: group.groupID))
        #expect(key.count == BitchatGroup.keyLength)
        #expect(group.peerID.isGroup)
        #expect(group.peerID.groupIDData == group.groupID)
    }

    // MARK: - Roster cap

    @Test func rosterCapIsEnforced() throws {
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let creator = makeMember(seed: 0xC1)
        let group = try #require(store.createGroup(named: "big", creator: creator))

        // Filling to the cap works…
        let others = (1..<BitchatGroup.maxMembers).map { makeMember(seed: UInt8($0)) }
        #expect(store.updateRoster(groupID: group.groupID, members: [creator] + others) != nil)
        #expect(store.group(withID: group.groupID)?.members.count == BitchatGroup.maxMembers)

        // …one more is rejected.
        let overflow = [creator] + others + [makeMember(seed: 0x99)]
        #expect(store.updateRoster(groupID: group.groupID, members: overflow) == nil)
        #expect(store.group(withID: group.groupID)?.members.count == BitchatGroup.maxMembers)

        // Direct upsert past the cap is rejected too.
        var oversized = group
        oversized.members = overflow
        #expect(!store.upsert(oversized, key: Data(repeating: 1, count: 32)))
    }

    @Test func rosterMustRetainCreator() throws {
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let creator = makeMember(seed: 0xC1)
        let other = makeMember(seed: 0xA1)
        let group = try #require(store.createGroup(named: "crew", creator: creator))

        #expect(store.updateRoster(groupID: group.groupID, members: [other]) == nil)
        #expect(store.group(withID: group.groupID)?.members == [creator])
    }

    // MARK: - Creator pinning

    @Test func upsertRefusesToChangeTheCreatorOfAnExistingGroup() throws {
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let creator = makeMember(seed: 0xC1, nickname: "creator")
        let me = makeMember(seed: 0x0E, nickname: "me")
        let attacker = makeMember(seed: 0xEE, nickname: "creator")
        let group = try #require(store.createGroup(named: "trip", creator: creator))
        #expect(store.updateRoster(groupID: group.groupID, members: [creator, me]) != nil)
        let stored = try #require(store.group(withID: group.groupID))
        let realKey = try #require(store.key(forGroupID: group.groupID))

        // Same groupID at a higher epoch with the attacker as creator…
        let hijack = BitchatGroup(
            groupID: group.groupID,
            name: group.name,
            epoch: .max,
            members: [attacker, me],
            creatorFingerprint: attacker.fingerprint
        )
        #expect(!store.upsert(hijack, key: Data(repeating: 0xAB, count: 32)))

        // …or the creator's fingerprint re-pinned to the attacker's signing key.
        let repinned = GroupMember(fingerprint: creator.fingerprint, signingKey: attacker.signingKey, nickname: creator.nickname)
        var repin = stored
        repin.epoch = .max
        repin.members = [repinned, me]
        #expect(!store.upsert(repin, key: Data(repeating: 0xAB, count: 32)))

        #expect(store.group(withID: group.groupID) == stored)
        #expect(store.key(forGroupID: group.groupID) == realKey)

        // The boundary: the same creator still moves the group forward.
        var rotated = stored
        rotated.epoch = stored.epoch + 1
        let newKey = Data(repeating: 0x5A, count: 32)
        #expect(store.upsert(rotated, key: newKey))
        #expect(store.group(withID: group.groupID)?.epoch == stored.epoch + 1)
        #expect(store.key(forGroupID: group.groupID) == newKey)
    }

    @Test func updateRosterRefusesToRepinTheCreatorSigningKey() throws {
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let creator = makeMember(seed: 0xC1, nickname: "creator")
        let me = makeMember(seed: 0x0E, nickname: "me")
        let group = try #require(store.createGroup(named: "trip", creator: creator))

        let repinned = GroupMember(fingerprint: creator.fingerprint, signingKey: Data(repeating: 0xEF, count: 32), nickname: creator.nickname)
        #expect(store.updateRoster(groupID: group.groupID, members: [repinned, me]) == nil)
        #expect(store.group(withID: group.groupID) == group)
    }

    // MARK: - Rotation

    @Test func rotateKeyBumpsEpochAndReplacesKey() throws {
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let creator = makeMember(seed: 0xC1)
        let removed = makeMember(seed: 0xA1)
        let group = try #require(store.createGroup(named: "crew", creator: creator))
        #expect(store.updateRoster(groupID: group.groupID, members: [creator, removed]) != nil)
        let oldKey = try #require(store.key(forGroupID: group.groupID))

        let rotation = try #require(store.rotateKey(groupID: group.groupID, members: [creator]))
        #expect(rotation.group.epoch == 2)
        #expect(rotation.group.members == [creator])
        #expect(rotation.key != oldKey)
        #expect(store.key(forGroupID: group.groupID) == rotation.key)
        #expect(store.group(withID: group.groupID)?.epoch == 2)
    }

    // MARK: - Persistence

    @Test func persistsAcrossInstances() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let creator = makeMember(seed: 0xC1, nickname: "me")
        let group: BitchatGroup
        do {
            let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
            group = try #require(store.createGroup(named: "hike", creator: creator))
        }

        let reloaded = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(reloaded.groups == [group])
        #expect(reloaded.key(forGroupID: group.groupID) != nil)
    }

    @Test func cachedKeyReadsDoNotRequeryKeychain() throws {
        let keychain = MockKeychain()
        let store = GroupStore(keychain: keychain, persistsToDisk: false)
        let group = try #require(store.createGroup(named: "cached", creator: makeMember(seed: 0xC1)))
        let readsAfterCreate = keychain.getIdentityKeyCallCount

        for _ in 0..<10 {
            #expect(store.key(forGroupID: group.groupID) != nil)
        }
        #expect(keychain.getIdentityKeyCallCount == readsAfterCreate)
    }

    @Test func groupsWithoutKeysAreDroppedOnLoad() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let group: BitchatGroup
        do {
            let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
            group = try #require(store.createGroup(named: "stale", creator: makeMember(seed: 0xC1)))
        }
        // Simulate a keychain wipe without the metadata file being removed.
        _ = keychain.deleteAllKeychainData()

        let reloaded = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(reloaded.groups.isEmpty)
        #expect(reloaded.group(withID: group.groupID) == nil)
    }

    @Test func loadEnforcesTheUpsertInvariants() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let creator = makeMember(seed: 0xC1, nickname: "creator")
        let other = makeMember(seed: 0xEE, nickname: "other")
        let kept: BitchatGroup
        let orphaned: BitchatGroup
        do {
            let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
            kept = try #require(store.createGroup(named: "kept", creator: creator))
            orphaned = try #require(store.createGroup(named: "orphaned", creator: creator))
        }
        AppSupportFileStore.drainPendingWrites()
        // Loading bypasses `upsert`: a second entry handing `kept` to another
        // creator, and an entry whose creator is missing from its roster.
        let rehomed = BitchatGroup(
            groupID: kept.groupID,
            name: kept.name,
            epoch: kept.epoch + 1,
            members: [other],
            creatorFingerprint: other.fingerprint
        )
        let creatorless = BitchatGroup(
            groupID: orphaned.groupID,
            name: orphaned.name,
            epoch: orphaned.epoch,
            members: orphaned.members,
            creatorFingerprint: other.fingerprint
        )
        try JSONEncoder().encode([kept, rehomed, creatorless]).write(to: fileURL)

        let reloaded = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(reloaded.groups == [kept])
    }

    // MARK: - Panic wipe

    @Test func wipeRemovesMetadataAndKeys() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let group = try #require(store.createGroup(named: "gone", creator: makeMember(seed: 0xC1)))
        AppSupportFileStore.drainPendingWrites()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        store.wipe()

        #expect(store.groups.isEmpty)
        #expect(store.key(forGroupID: group.groupID) == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // A fresh instance sees nothing either.
        let reloaded = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(reloaded.groups.isEmpty)
    }

    @Test func wipeDeletesUnloadedKeysWhileInitialLoadPending() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let initial = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let first = try #require(initial.createGroup(named: "pending-one", creator: makeMember(seed: 0xC3)))
        let second = try #require(initial.createGroup(named: "pending-two", creator: makeMember(seed: 0xC4)))
        #expect(keychain.saveIdentityKey(Data([0x01]), forKey: "noiseStaticKey"))
        AppSupportFileStore.drainPendingWrites()

        var pendingRead: GroupStore.RosterReadCompletion?
        let store = GroupStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: false,
            readRosterAsync: { pendingRead = $0 }
        )
        try #require(pendingRead != nil)
        #expect(!store.isInitialLoadSettled)
        #expect(store.groups.isEmpty)

        store.wipe()
        pendingRead?(.success(nil))

        #expect(store.isInitialLoadSettled)
        #expect(store.hasCompleteRosterState)
        #expect(store.groups.isEmpty)
        for group in [first, second] {
            #expect(keychain.getIdentityKey(forKey: "groupKey-\(group.groupID.hexEncodedString())") == nil)
        }
        #expect(keychain.getIdentityKey(forKey: "groupStoreEncryptionKey") == nil)
        #expect(keychain.getIdentityKey(forKey: "noiseStaticKey") == Data([0x01]))
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func wipeDeletesUnloadedKeysWhileLoadUnavailable() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let initial = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let locked = try #require(initial.createGroup(named: "unavailable", creator: makeMember(seed: 0xC5)))
        #expect(keychain.saveIdentityKey(Data([0x01]), forKey: "noiseStaticKey"))
        AppSupportFileStore.drainPendingWrites()

        keychain.simulatedReadError = .deviceLocked
        keychain.simulatedReadErrorKeys = ["groupStoreEncryptionKey"]
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(!store.hasCompleteRosterState)
        #expect(store.groups.isEmpty)

        keychain.simulatedReadError = nil
        keychain.simulatedReadErrorKeys = nil
        store.wipe()

        #expect(store.hasCompleteRosterState)
        #expect(store.groups.isEmpty)
        #expect(keychain.getIdentityKey(forKey: "groupKey-\(locked.groupID.hexEncodedString())") == nil)
        #expect(keychain.getIdentityKey(forKey: "groupStoreEncryptionKey") == nil)
        #expect(keychain.getIdentityKey(forKey: "noiseStaticKey") == Data([0x01]))
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    /// A RAM-only launch knows no group IDs (they were only in the deleted
    /// file), so it deletes every group key by name. Other keys stay.
    @Test func ramOnlyLaunchDeletesKeysOfGroupsFromAnEarlierLaunch() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        let everyday = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let first = try #require(everyday.createGroup(named: "one", creator: makeMember(seed: 0xC1)))
        let second = try #require(everyday.createGroup(named: "two", creator: makeMember(seed: 0xC2)))
        #expect(keychain.saveIdentityKey(Data([0x01]), forKey: "noiseStaticKey"))
        AppSupportFileStore.drainPendingWrites()

        defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        defaults.set(false, forKey: PrivacyModeSettings.persistHistoryKey)
        _ = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())

        for group in [first, second] {
            #expect(keychain.getIdentityKey(forKey: "groupKey-\(group.groupID.hexEncodedString())") == nil)
        }
        #expect(keychain.getIdentityKey(forKey: "noiseStaticKey") == Data([0x01]))
    }

    /// A switch to RAM-only while the roster could not load (the store key is
    /// locked, so no group is in memory) still deletes the group keys.
    @Test func switchToRamOnlyDeletesKeysOfGroupsThatDidNotLoad() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        let writer = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())
        let group = try #require(writer.createGroup(named: "locked", creator: makeMember(seed: 0xC1)))
        AppSupportFileStore.drainPendingWrites()
        let groupKeyName = "groupKey-\(group.groupID.hexEncodedString())"

        keychain.simulatedReadError = .deviceLocked
        keychain.simulatedReadErrorKeys = ["groupStoreEncryptionKey"]
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(store.groups.isEmpty)
        #expect(keychain.getIdentityKey(forKey: groupKeyName) != nil)

        defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        defaults.set(false, forKey: PrivacyModeSettings.persistHistoryKey)
        notificationCenter.post(name: PrivacyModeSettings.didChangeNotification, object: nil)

        let deleted = await TestHelpers.waitUntil { keychain.getIdentityKey(forKey: groupKeyName) == nil }
        #expect(deleted)
    }

    /// A RAM-only launch with a locked keychain cannot delete the old keys.
    /// The next save deletes them.
    @Test func ramOnlyLaunchRetriesFailedKeyScrubOnNextSave() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        let everyday = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let old = try #require(everyday.createGroup(named: "old", creator: makeMember(seed: 0xC1)))
        AppSupportFileStore.drainPendingWrites()
        let oldKeyName = "groupKey-\(old.groupID.hexEncodedString())"

        defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        defaults.set(false, forKey: PrivacyModeSettings.persistHistoryKey)
        keychain.simulatedIdentityDeleteFailure = true
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())
        #expect(keychain.getIdentityKey(forKey: oldKeyName) != nil)

        keychain.simulatedIdentityDeleteFailure = false
        _ = try #require(store.createGroup(named: "new", creator: makeMember(seed: 0xC2)))

        #expect(keychain.getIdentityKey(forKey: oldKeyName) == nil)
        #expect(keychain.getIdentityKey(forKey: "groupStoreEncryptionKey") == nil)
    }

    /// A switch to RAM-only with a locked keychain cannot delete the keys.
    /// The scrub runs again when protected data becomes available.
    @Test func switchToRamOnlyRetriesFailedKeyScrubWhenProtectedDataReturns() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let group = try #require(store.createGroup(named: "live", creator: makeMember(seed: 0xC1)))
        AppSupportFileStore.drainPendingWrites()
        let groupKeyName = "groupKey-\(group.groupID.hexEncodedString())"

        keychain.simulatedIdentityDeleteFailure = true
        defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        defaults.set(false, forKey: PrivacyModeSettings.persistHistoryKey)
        notificationCenter.post(name: PrivacyModeSettings.didChangeNotification, object: nil)
        // The switch deletes the file after its key scrub, so this shows the scrub ran.
        let fileDeleted = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return !FileManager.default.fileExists(atPath: fileURL.path)
        }
        #expect(fileDeleted)
        #expect(keychain.getIdentityKey(forKey: groupKeyName) != nil)

        keychain.simulatedIdentityDeleteFailure = false
        notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)

        let deleted = await TestHelpers.waitUntil { keychain.getIdentityKey(forKey: groupKeyName) == nil }
        #expect(deleted)
        #expect(store.groups.map(\.groupID) == [group.groupID])
    }

    /// After a return to Everyday Mode, a pending scrub must not delete the
    /// keys that the store saves again.
    @Test func pendingKeyScrubDoesNotRunInEverydayMode() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        defaults.set(false, forKey: PrivacyModeSettings.persistHistoryKey)
        keychain.simulatedIdentityDeleteFailure = true
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        keychain.simulatedIdentityDeleteFailure = false

        defaults.set(PrivacyMode.everyday.rawValue, forKey: PrivacyModeSettings.modeKey)
        defaults.set(true, forKey: PrivacyModeSettings.persistHistoryKey)
        let group = try #require(store.createGroup(named: "kept", creator: makeMember(seed: 0xC1)))

        #expect(keychain.getIdentityKey(forKey: "groupKey-\(group.groupID.hexEncodedString())") != nil)
    }

    @Test func returnToEverydayModeFlushesPendingScrubOfPreStealthKeysWithoutLosingLiveGroups() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let initial = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())
        let old = try #require(initial.createGroup(named: "pre-stealth", creator: makeMember(seed: 0xC1)))
        AppSupportFileStore.drainPendingWrites()
        let oldKeyName = "groupKey-\(old.groupID.hexEncodedString())"

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        keychain.simulatedIdentityDeleteFailure = true
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let ramLive = try #require(store.createGroup(named: "ram-live", creator: makeMember(seed: 0xC2)))
        let ramLiveKeyName = "groupKey-\(ramLive.groupID.hexEncodedString())"
        #expect(keychain.getIdentityKey(forKey: oldKeyName) != nil)
        #expect(keychain.getIdentityKey(forKey: ramLiveKeyName) == nil)

        keychain.simulatedIdentityDeleteFailure = false
        PrivacyModeSettings.setMode(.everyday, in: defaults, notificationCenter: notificationCenter)

        let scrubbedAndResaved = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return keychain.getIdentityKey(forKey: oldKeyName) == nil
                && keychain.getIdentityKey(forKey: ramLiveKeyName) != nil
        }
        #expect(scrubbedAndResaved)

        let newEveryday = try #require(store.createGroup(named: "new-everyday", creator: makeMember(seed: 0xC3)))
        AppSupportFileStore.drainPendingWrites()
        #expect(keychain.getIdentityKey(forKey: "groupKey-\(newEveryday.groupID.hexEncodedString())") != nil)

        let reloaded = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())
        #expect(reloaded.groups.map(\.groupID) == [ramLive.groupID, newEveryday.groupID])
    }

    @Test func appActivationRetriesFailedKeyScrubWithoutProtectedDataNotification() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let everyday = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())
        let old = try #require(everyday.createGroup(named: "old", creator: makeMember(seed: 0xC1)))
        AppSupportFileStore.drainPendingWrites()
        let oldKeyName = "groupKey-\(old.groupID.hexEncodedString())"

        PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
        keychain.simulatedIdentityDeleteFailure = true
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(keychain.getIdentityKey(forKey: oldKeyName) != nil)

        keychain.simulatedIdentityDeleteFailure = false
        #if os(iOS)
        let activeNotification = UIApplication.didBecomeActiveNotification
        #elseif os(macOS)
        let activeNotification = NSApplication.didBecomeActiveNotification
        #endif
        notificationCenter.post(name: activeNotification, object: nil)

        let deleted = await TestHelpers.waitUntil {
            keychain.getIdentityKey(forKey: oldKeyName) == nil
                && keychain.getIdentityKey(forKey: "groupStoreEncryptionKey") == nil
        }
        #expect(deleted)
        #expect(store.groups.isEmpty)
    }

    /// Identity restore runs `wipe()`, then `restoreFromBackup`. If the wipe's
    /// key scrub failed, the restored group stays in RAM until the retry saves it.
    @Test func restoreAfterFailedWipeScrubKeepsGroupUntilRetry() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let old = try #require(store.createGroup(named: "old", creator: makeMember(seed: 0xC1)))
        AppSupportFileStore.drainPendingWrites()
        let oldKeyName = "groupKey-\(old.groupID.hexEncodedString())"
        let backup = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let restored = try #require(backup.createGroup(named: "restored", creator: makeMember(seed: 0xC2)))
        let restoredKey = try #require(backup.key(forGroupID: restored.groupID))
        let restoredKeyName = "groupKey-\(restored.groupID.hexEncodedString())"

        keychain.simulatedIdentityDeleteFailure = true
        store.wipe()
        store.restoreFromBackupBatch([(group: restored, key: restoredKey)])
        #expect(store.groups.map(\.groupID) == [restored.groupID])
        #expect(keychain.getIdentityKey(forKey: oldKeyName) != nil)
        #expect(keychain.getIdentityKey(forKey: restoredKeyName) == nil)

        keychain.simulatedIdentityDeleteFailure = false
        notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        let saved = await TestHelpers.waitUntil {
            AppSupportFileStore.drainPendingWrites()
            return keychain.getIdentityKey(forKey: oldKeyName) == nil
                && keychain.getIdentityKey(forKey: restoredKeyName) != nil
        }
        #expect(saved)
        let reloaded = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())
        #expect(reloaded.groups.map(\.groupID) == [restored.groupID])
    }

    @Test func removeGroupDeletesItsKey() throws {
        let keychain = MockKeychain()
        let store = GroupStore(keychain: keychain, persistsToDisk: false)
        let group = try #require(store.createGroup(named: "bye", creator: makeMember(seed: 0xC1)))

        store.removeGroup(withID: group.groupID)
        #expect(store.groups.isEmpty)
        #expect(store.key(forGroupID: group.groupID) == nil)
    }

    @Test func delayedInviteAtColdLaunchCannotRestoreRemovedMembership() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, center) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        let original = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: center)
        var group = try #require(original.createGroup(named: "trail", creator: makeMember(seed: 42)))
        let key = try #require(original.key(forGroupID: group.groupID))
        original.removeGroup(withID: group.groupID, throughEpoch: group.epoch + 1)
        AppSupportFileStore.drainPendingWrites()

        let restored = GroupStore(
            keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: center, loadSynchronously: false
        )
        let ready = await restored.waitForInboundState()
        #expect(ready)
        #expect(!restored.upsert(group, key: key))
        #expect(restored.key(forGroupID: group.groupID) == nil)
        group.epoch += 2
        #expect(restored.upsert(group, key: key))
    }

    @Test func removalBeforeInviteSurvivesRestartAndBindsOnlyItsCreator() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, center) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        let creator = makeMember(seed: 42)
        let otherCreator = makeMember(seed: 43)
        let groupID = Data(repeating: 0x07, count: BitchatGroup.groupIDLength)
        let key = Data(repeating: 0x77, count: BitchatGroup.keyLength)
        func group(by creator: GroupMember, epoch: UInt32) -> BitchatGroup {
            BitchatGroup(
                groupID: groupID, name: "trail", epoch: epoch,
                members: [creator], creatorFingerprint: creator.fingerprint
            )
        }

        let original = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: center)
        original.rememberRemovalBeforeInvite(groupID: groupID, creator: creator, epoch: 5)
        AppSupportFileStore.drainPendingWrites()

        let restored = GroupStore(
            keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: center, loadSynchronously: false
        )
        let ready = await restored.waitForInboundState()
        #expect(ready)
        #expect(restored.isRemoved(groupID: groupID, throughEpoch: 5, creator: creator))
        #expect(!restored.isRemoved(groupID: groupID, throughEpoch: 6, creator: creator))
        // Another creator, or a caller with no creator, is not bound by it.
        #expect(!restored.isRemoved(groupID: groupID, throughEpoch: 5, creator: otherCreator))
        #expect(!restored.isRemoved(groupID: groupID, throughEpoch: 5))

        #expect(!restored.upsert(group(by: creator, epoch: 5), key: key))
        #expect(restored.group(withID: groupID) == nil)
        // A genuine higher epoch is accepted and spends the floor.
        #expect(restored.upsert(group(by: creator, epoch: 6), key: key))
        #expect(!restored.isRemoved(groupID: groupID, throughEpoch: 5, creator: creator))

        // The floor for one creator does not block an invite from another.
        let fresh = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        fresh.rememberRemovalBeforeInvite(groupID: groupID, creator: creator, epoch: 5)
        #expect(fresh.upsert(group(by: otherCreator, epoch: 1), key: key))
        // The other creator's group is now held, so a late floor is ignored.
        fresh.rememberRemovalBeforeInvite(groupID: groupID, creator: otherCreator, epoch: 9)
        #expect(!fresh.isRemoved(groupID: groupID, throughEpoch: 9, creator: otherCreator))
    }

    @Test func legacyReaderOnlySeesRemovalsFromHeldGroups() throws {
        struct LegacyEnvelope: Decodable {
            struct Floor: Decodable { let groupID: Data; let epoch: UInt32 }
            let removedMemberships: [Floor]
        }
        let keychain = MockKeychain()
        let file = tempFileURL()
        let (defaults, suite, center) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
        let store = GroupStore(keychain: keychain, fileURL: file, defaults: defaults, notificationCenter: center)
        let creator = makeMember(seed: 42)
        let held = try #require(store.createGroup(named: "held", creator: creator))
        store.removeGroup(withID: held.groupID, throughEpoch: 2)
        let scopedID = Data(repeating: 7, count: BitchatGroup.groupIDLength)
        store.rememberRemovalBeforeInvite(groupID: scopedID, creator: creator, epoch: 5)
        AppSupportFileStore.drainPendingWrites()

        // Read a real sealed snapshot using the parent's two-field record definition.
        let magic = Data("BCGS1\0".utf8)
        let sealed = try Data(contentsOf: file)
        let key = try #require(keychain.getIdentityKey(forKey: "groupStoreEncryptionKey"))
        let box = try ChaChaPoly.SealedBox(combined: sealed.dropFirst(magic.count))
        let plain = try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: magic)
        let legacy = try JSONDecoder().decode(LegacyEnvelope.self, from: plain)
        #expect(legacy.removedMemberships.map(\.groupID) == [held.groupID])
        #expect(legacy.removedMemberships.first?.epoch == 2)
        let restored = GroupStore(keychain: keychain, fileURL: file, defaults: defaults, notificationCenter: center)
        #expect(restored.isRemoved(groupID: held.groupID, throughEpoch: 2))
        #expect(restored.isRemoved(groupID: scopedID, throughEpoch: 5, creator: creator))
        #expect(!restored.isRemoved(groupID: scopedID, throughEpoch: 5))
    }

    @Test func scopedRemovalWritesCoalesceAndFlushTheLatestState() throws {
        let keychain = MockKeychain()
        let file = tempFileURL()
        let (defaults, suite, center) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
        func openStore() -> GroupStore {
            GroupStore(keychain: keychain, fileURL: file, defaults: defaults, notificationCenter: center)
        }
        let windows = OSAllocatedUnfairLock(initialState: [GroupStore.ScopedSaveCompletion]())
        let store = GroupStore(
            keychain: keychain, fileURL: file, defaults: defaults, notificationCenter: center,
            scheduleScopedSaveWindowEnd: { completion in windows.withLock { $0.append(completion) } }
        )
        let creator = makeMember(seed: 42)
        let id = Data(repeating: 7, count: BitchatGroup.groupIDLength)
        store.rememberRemovalBeforeInvite(groupID: id, creator: creator, epoch: 1)
        AppSupportFileStore.drainPendingWrites()
        let first = try Data(contentsOf: file)
        for epoch: UInt32 in 2...5 { store.rememberRemovalBeforeInvite(groupID: id, creator: creator, epoch: epoch) }
        #expect(store.isRemoved(groupID: id, throughEpoch: 5, creator: creator))
        AppSupportFileStore.drainPendingWrites()
        #expect(try Data(contentsOf: file) == first) // no intermediate seals or writes
        let scheduled = windows.withLock { current in
            defer { current.removeAll() }
            return current
        }
        try #require(scheduled.count == 1)
        scheduled[0]()
        AppSupportFileStore.drainPendingWrites()
        #expect(try Data(contentsOf: file) != first)
        #expect(openStore().isRemoved(groupID: id, throughEpoch: 5, creator: creator))

        store.rememberRemovalBeforeInvite(groupID: id, creator: creator, epoch: 6)
        store.rememberRemovalBeforeInvite(groupID: id, creator: creator, epoch: 7)
        store.flushPendingRemovalPersistence()
        #expect(openStore().isRemoved(groupID: id, throughEpoch: 7, creator: creator))
    }

    @Test(arguments: [false, true])
    func pendingRemovalDoesNotRecreateFileAfterWipeOrStealth(enterStealth: Bool) async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, center) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        let creator = makeMember(seed: 42)
        let groupID = Data(repeating: 0x07, count: BitchatGroup.groupIDLength)

        let windows = OSAllocatedUnfairLock(initialState: [GroupStore.ScopedSaveCompletion]())
        let store = GroupStore(
            keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: center,
            scheduleScopedSaveWindowEnd: { completion in windows.withLock { $0.append(completion) } }
        )
        store.rememberRemovalBeforeInvite(groupID: groupID, creator: creator, epoch: 5)
        AppSupportFileStore.drainPendingWrites()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        store.rememberRemovalBeforeInvite(groupID: groupID, creator: creator, epoch: 6)
        if enterStealth {
            PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: center)
        } else {
            store.wipe()
        }
        store.flushPendingRemovalPersistence()
        if enterStealth {
            // Wait for the notification's actor hop, then end the cancelled save window.
            let scrubbed = await TestHelpers.waitUntil { !FileManager.default.fileExists(atPath: fileURL.path) }
            try #require(scrubbed)
        }
        let scheduled = windows.withLock { $0 }
        try #require(scheduled.count == 1)
        scheduled[0]()
        AppSupportFileStore.drainPendingWrites()
        #expect(store.isRemoved(groupID: groupID, throughEpoch: 6, creator: creator) == enterStealth)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        let reloaded = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: center)
        #expect(!reloaded.isRemoved(groupID: groupID, throughEpoch: 5, creator: creator))
    }

    @Test func creatorScopedRemovalsAreBoundedAndKeepHeldGroupRemovals() throws {
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let held = try #require(store.createGroup(named: "held", creator: makeMember(seed: 0xC1)))
        store.removeGroup(withID: held.groupID, throughEpoch: held.epoch + 1)
        #expect(store.isRemoved(groupID: held.groupID, throughEpoch: held.epoch + 1))

        // A flood of floors for other group IDs evicts only creator-scoped floors.
        let creator = makeMember(seed: 42)
        func floorGroupID(_ index: Int) -> Data {
            Data(repeating: UInt8(index), count: BitchatGroup.groupIDLength)
        }
        let flood = BitchatGroup.maxGroups + 8
        for index in 1...flood {
            store.rememberRemovalBeforeInvite(groupID: floorGroupID(index), creator: creator, epoch: 3)
        }
        #expect(!store.isRemoved(groupID: floorGroupID(1), throughEpoch: 3, creator: creator))
        #expect(store.isRemoved(groupID: floorGroupID(flood), throughEpoch: 3, creator: creator))
        #expect(store.isRemoved(groupID: held.groupID, throughEpoch: held.epoch + 1))
    }

    @Test func upsertRejectsEmptyAndOversizedGroupNames() {
        let keychain = MockKeychain()
        let store = GroupStore(keychain: keychain, persistsToDisk: false)
        let creator = makeMember(seed: 0xD1)
        let key = Data(repeating: 0x77, count: BitchatGroup.keyLength)

        let emptyName = BitchatGroup(
            groupID: Data(repeating: 0x01, count: BitchatGroup.groupIDLength),
            name: "   ",
            epoch: 1,
            members: [creator],
            creatorFingerprint: creator.fingerprint
        )
        #expect(!store.upsert(emptyName, key: key))

        let hugeName = BitchatGroup(
            groupID: Data(repeating: 0x02, count: BitchatGroup.groupIDLength),
            name: String(repeating: "a", count: BitchatGroup.maxNameLength + 1),
            epoch: 1,
            members: [creator],
            creatorFingerprint: creator.fingerprint
        )
        #expect(!store.upsert(hugeName, key: key))

        // Whitespace-padded or combining-mark-bloated names pass `.count` but
        // must still be rejected by the UTF-8 byte ceiling.
        let paddedName = BitchatGroup(
            groupID: Data(repeating: 0x03, count: BitchatGroup.groupIDLength),
            name: "x" + String(repeating: " ", count: BitchatGroup.maxNameUTF8Bytes + 1),
            epoch: 1,
            members: [creator],
            creatorFingerprint: creator.fingerprint
        )
        #expect(!store.upsert(paddedName, key: key))

        let combiningMarkName = BitchatGroup(
            groupID: Data(repeating: 0x04, count: BitchatGroup.groupIDLength),
            name: "e" + String(repeating: "\u{0301}", count: BitchatGroup.maxNameUTF8Bytes),
            epoch: 1,
            members: [creator],
            creatorFingerprint: creator.fingerprint
        )
        #expect(!store.upsert(combiningMarkName, key: key))
        #expect(store.groups.isEmpty)
    }

    @Test func upsertEnforcesMaxGroupsCapWithoutLeakingKeychainEntry() throws {
        let keychain = MockKeychain()
        let store = GroupStore(keychain: keychain, persistsToDisk: false)
        let creator = makeMember(seed: 0xD2)
        let key = Data(repeating: 0x88, count: BitchatGroup.keyLength)

        for i in 0..<BitchatGroup.maxGroups {
            var id = Data(repeating: 0x00, count: BitchatGroup.groupIDLength)
            id[0] = UInt8(i & 0xFF)
            id[1] = UInt8((i >> 8) & 0xFF)
            let group = BitchatGroup(
                groupID: id,
                name: "group-\(i)",
                epoch: 1,
                members: [creator],
                creatorFingerprint: creator.fingerprint
            )
            #expect(store.upsert(group, key: key))
        }
        #expect(store.groups.count == BitchatGroup.maxGroups)

        let overflowID = Data(repeating: 0xFF, count: BitchatGroup.groupIDLength)
        let overflowGroup = BitchatGroup(
            groupID: overflowID,
            name: "overflow",
            epoch: 1,
            members: [creator],
            creatorFingerprint: creator.fingerprint
        )
        #expect(!store.upsert(overflowGroup, key: key))
        #expect(store.groups.count == BitchatGroup.maxGroups)
        #expect(store.key(forGroupID: overflowID) == nil)
    }

    @Test(arguments: [true, false])
    func unsolicitedInviteQuotaCountsByInviterAcrossInstances(loadSynchronously: Bool) async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let me = makeMember(seed: 0x0E, nickname: "me")
        let friend = makeMember(seed: 0xC1, nickname: "friend")
        let stranger = makeMember(seed: 0xEE, nickname: "stranger")
        let key = Data(repeating: 0x77, count: BitchatGroup.keyLength)
        // Every group names `friend` as creator and lists `stranger` as co-admin.
        func group(_ index: UInt8) -> BitchatGroup {
            BitchatGroup(
                groupID: Data(repeating: index, count: BitchatGroup.groupIDLength),
                name: "group-\(index)",
                epoch: 1,
                members: [friend, stranger, me],
                creatorFingerprint: friend.fingerprint,
                adminFingerprints: [friend.fingerprint, stranger.fingerprint]
            )
        }

        let initial = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        for index in 0..<BitchatGroup.maxUnsolicitedGroupsPerCreator {
            #expect(initial.upsert(group(UInt8(0x20 + index)), key: key, isUnsolicitedInvite: true, inviterFingerprint: stranger.fingerprint))
        }
        #expect(!initial.upsert(group(0x10), key: key, isUnsolicitedInvite: true, inviterFingerprint: stranger.fingerprint))
        AppSupportFileStore.drainPendingWrites()

        // The sender of each invite is kept, so a relaunch does not move the
        // stranger's groups onto the quota of the creator they name.
        let reloaded = GroupStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: loadSynchronously
        )
        #expect(await TestHelpers.waitUntil({ reloaded.hasCompleteRosterState }, timeout: TestConstants.longTimeout))
        #expect(reloaded.groups.count == BitchatGroup.maxUnsolicitedGroupsPerCreator)
        #expect(!reloaded.upsert(group(0x11), key: key, isUnsolicitedInvite: true, inviterFingerprint: stranger.fingerprint))
        #expect(reloaded.upsert(group(0x12), key: key, isUnsolicitedInvite: true, inviterFingerprint: friend.fingerprint))
    }

    @Test func localConsentNeedsLocalUseOrATrustedInviter() throws {
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let me = makeMember(seed: 0x0E, nickname: "me")
        let sender = makeMember(seed: 0xEE, nickname: "sender")
        let key = Data(repeating: 0x77, count: BitchatGroup.keyLength)
        func group(_ index: UInt8) -> BitchatGroup {
            BitchatGroup(
                groupID: Data(repeating: index, count: BitchatGroup.groupIDLength),
                name: "group-\(index)",
                epoch: 1,
                members: [me, sender],
                creatorFingerprint: me.fingerprint,
                adminFingerprints: [me.fingerprint, sender.fingerprint]
            )
        }

        let created = try #require(store.createGroup(named: "own", creator: me))
        #expect(store.hasLocalConsent(groupID: created.groupID) { _ in false })

        // The rule asks about the sender, also when the invite names me as creator.
        let invited = group(0x21)
        #expect(store.upsert(invited, key: key, isUnsolicitedInvite: true, inviterFingerprint: sender.fingerprint))
        #expect(store.hasLocalConsent(groupID: invited.groupID) { $0 == sender.fingerprint })
        #expect(!store.hasLocalConsent(groupID: invited.groupID) { $0 != sender.fingerprint })
        store.markLocallyParticipated(groupID: invited.groupID)
        #expect(store.hasLocalConsent(groupID: invited.groupID) { _ in false })

        // A group without a recorded sender needs local use first.
        let unknownSender = group(0x22)
        #expect(store.upsert(unknownSender, key: key))
        #expect(!store.hasLocalConsent(groupID: unknownSender.groupID) { _ in true })
        store.markLocallyParticipated(groupID: unknownSender.groupID)
        #expect(store.hasLocalConsent(groupID: unknownSender.groupID) { _ in false })
    }

    @Test func retriesUnavailableLoadOnMutationAfterKeychainUnlocks() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        // Persist an existing group while unlocked.
        let initial = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let existing = try #require(initial.createGroup(named: "original", creator: makeMember(seed: 0xE1)))
        AppSupportFileStore.drainPendingWrites()

        // Relaunch while Keychain is locked: startup read becomes unavailable.
        keychain.simulatedReadError = .deviceLocked
        let relaunched = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(relaunched.groups.isEmpty)

        // Once unlocked, creating a new group retries loading the original group
        // and durably persists both instead of silently discarding writes forever.
        keychain.simulatedReadError = nil
        let added = try #require(relaunched.createGroup(named: "after-unlock", creator: makeMember(seed: 0xE2)))
        AppSupportFileStore.drainPendingWrites()

        let verified = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(Set(verified.groups.map(\.groupID)) == Set([existing.groupID, added.groupID]))
    }

    @Test func syncLoadHandlesMissingFileAndFailsClosedOnUnreadableDirectory() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let groupDir = fileURL.deletingLastPathComponent()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: groupDir.path)
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: groupDir)
        }

        // Genuine missing file (`ENOENT`) settles as empty and ready.
        let missingStore = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(missingStore.hasCompleteRosterState)
        #expect(missingStore.groups.isEmpty)

        let existing = try #require(missingStore.createGroup(named: "original", creator: makeMember(seed: 0xE3)))
        AppSupportFileStore.drainPendingWrites()
        try #require(FileManager.default.fileExists(atPath: fileURL.path))

        // Make the directory unreadable (`EACCES`) so `stat()`/`open()` fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: groupDir.path)
        try #require((try? Data(contentsOf: fileURL)) == nil)

        // Synchronous launch and mutation retries stay fail-closed.
        let relaunched = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(!relaunched.hasCompleteRosterState)
        #expect(relaunched.groups.isEmpty)

        let addedWhileLocked = try #require(relaunched.createGroup(named: "while-unreadable", creator: makeMember(seed: 0xE4)))
        AppSupportFileStore.drainPendingWrites()
        #expect(!relaunched.hasCompleteRosterState)

        // Async launch failure + synchronous `removeGroup` retry also stays fail-closed.
        let asyncStore = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter, loadSynchronously: false)
        let settled = await TestHelpers.waitUntil { asyncStore.isInitialLoadSettled }
        try #require(settled)
        #expect(!asyncStore.hasCompleteRosterState)
        asyncStore.removeGroup(withID: Data(repeating: 0xEE, count: BitchatGroup.groupIDLength))
        AppSupportFileStore.drainPendingWrites()
        #expect(!asyncStore.hasCompleteRosterState)

        // Restoring access allows recovery without losing the pre-existing group.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: groupDir.path)
        let addedAfterUnlock = try #require(relaunched.createGroup(named: "after-unlock", creator: makeMember(seed: 0xE5)))
        AppSupportFileStore.drainPendingWrites()

        #expect(relaunched.hasCompleteRosterState)
        let verified = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(Set(verified.groups.map(\.groupID)) == Set([existing.groupID, addedWhileLocked.groupID, addedAfterUnlock.groupID]))
    }

    // MARK: - Async Cold Launch Hydration

    @Test func asyncLoadRestoresGroupsAndCachesKeys() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let creator = makeMember(seed: 0x11, nickname: "me")
        let initial = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let saved = try #require(initial.createGroup(named: "async-group", creator: creator))
        let savedKey = try #require(initial.key(forGroupID: saved.groupID))
        AppSupportFileStore.drainPendingWrites()

        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter, loadSynchronously: false)
        #expect(!store.hasCompleteRosterState)

        let settled = await TestHelpers.waitUntil({ store.hasCompleteRosterState }, timeout: TestConstants.longTimeout)
        #expect(settled)
        #expect(store.groups == [saved])

        // Keys must already be cached in memory from the off-main preload.
        let readsBefore = keychain.getIdentityKeyCallCount
        #expect(store.key(forGroupID: saved.groupID) == savedKey)
        #expect(keychain.getIdentityKeyCallCount == readsBefore)
    }

    @Test func asyncLoadMergesConcurrentUpsertAndPersistsAfterSettle() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let initial = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let diskGroup = try #require(initial.createGroup(named: "disk", creator: makeMember(seed: 0x21)))
        AppSupportFileStore.drainPendingWrites()

        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter, loadSynchronously: false)
        // Mutate immediately while async load is pending — triggers `needsPersistAfterLoad`.
        let liveGroup = try #require(store.createGroup(named: "live", creator: makeMember(seed: 0x22)))

        let settled = await TestHelpers.waitUntil(
            { store.hasCompleteRosterState && store.groups.count == 2 },
            timeout: TestConstants.longTimeout
        )
        #expect(settled)
        #expect(Set(store.groups.map(\.groupID)) == Set([diskGroup.groupID, liveGroup.groupID]))

        AppSupportFileStore.drainPendingWrites()
        let reloaded = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(Set(reloaded.groups.map(\.groupID)) == Set([diskGroup.groupID, liveGroup.groupID]))
    }

    @Test func asyncLoadDoesNotResurrectGroupRemovedWhilePending() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let initial = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let doomed = try #require(initial.createGroup(named: "doomed", creator: makeMember(seed: 0x31)))
        let survivor = try #require(initial.createGroup(named: "survivor", creator: makeMember(seed: 0x32)))
        AppSupportFileStore.drainPendingWrites()

        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter, loadSynchronously: false)
        store.removeGroup(withID: doomed.groupID)

        let settled = await TestHelpers.waitUntil({ store.hasCompleteRosterState }, timeout: TestConstants.longTimeout)
        #expect(settled)
        #expect(store.groups.map(\.groupID) == [survivor.groupID])
        #expect(store.key(forGroupID: doomed.groupID) == nil)
    }

    @Test func asyncLoadIsInvalidatedByPanicWipeBeforeCompletion() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let initial = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let preWipe = try #require(initial.createGroup(named: "pre-wipe", creator: makeMember(seed: 0x41)))
        AppSupportFileStore.drainPendingWrites()
        let savedBytes = try Data(contentsOf: fileURL)
        let savedStoreKey = try #require(keychain.getIdentityKey(forKey: "groupStoreEncryptionKey"))
        let savedGroupKey = try #require(keychain.getIdentityKey(forKey: "groupKey-\(preWipe.groupID.hexEncodedString())"))

        var pendingRead: GroupStore.RosterReadCompletion?
        let store = GroupStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: false,
            readRosterAsync: { pendingRead = $0 }
        )
        let readCaptured = try #require(pendingRead)
        store.wipe()

        // Deliver the pre-wipe disk payload after wipe() with intact keys so only
        // lifecycleGeneration fencing prevents resurrecting the wiped group.
        _ = keychain.saveIdentityKey(savedStoreKey, forKey: "groupStoreEncryptionKey")
        _ = keychain.saveIdentityKey(savedGroupKey, forKey: "groupKey-\(preWipe.groupID.hexEncodedString())")
        readCaptured(.success(savedBytes))
        await Task { @MainActor in }.value
        await Task { @MainActor in }.value
        #expect(store.hasCompleteRosterState)
        #expect(store.groups.isEmpty)
    }

    @Test func asyncLoadMarksUnavailableOnLockedKeychainAndPreservesDiskState() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let initial = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let saved = try #require(initial.createGroup(named: "locked", creator: makeMember(seed: 0x51)))
        AppSupportFileStore.drainPendingWrites()

        keychain.simulatedReadError = .deviceLocked
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter, loadSynchronously: false)

        let locked = await store.waitForInboundState()
        #expect(!locked)
        #expect(!store.hasCompleteRosterState)
        #expect(store.groups.isEmpty)

        // Retry the same background load after unlock.
        keychain.simulatedReadError = nil
        let unlocked = await store.waitForInboundState()
        #expect(unlocked)
        #expect(store.groups.map(\.groupID) == [saved.groupID])
        let verified = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(verified.groups.map(\.groupID) == [saved.groupID])
    }

    @Test func synchronousLoadDuringPendingAsyncRetrySettlesWaiters() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }

        let initial = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let saved = try #require(initial.createGroup(named: "sync-settle", creator: makeMember(seed: 0x62)))
        AppSupportFileStore.drainPendingWrites()

        keychain.simulatedReadError = .deviceLocked
        var pendingRead: GroupStore.RosterReadCompletion?
        let store = GroupStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            readRosterAsync: { pendingRead = $0 }
        )
        defer { store.wipe() }
        try #require(!store.hasCompleteRosterState)

        keychain.simulatedReadError = nil
        var waiterResult: Bool?
        Task { @MainActor in
            waiterResult = await store.waitForInboundState()
        }
        // The waiter requests the retry and registers its continuation in the
        // same main-actor turn. Hold its disk callback until after the assertion.
        let retryStarted = await TestHelpers.waitUntil { pendingRead != nil }
        try #require(retryStarted)
        try #require(waiterResult == nil)
        let extra = BitchatGroup(
            groupID: Data(repeating: 0x63, count: BitchatGroup.groupIDLength),
            name: "added",
            epoch: 1,
            members: [makeMember(seed: 0x64)],
            creatorFingerprint: makeMember(seed: 0x64).fingerprint
        )
        try #require(store.upsert(extra, key: Data(repeating: 0x65, count: BitchatGroup.keyLength)))
        let resumed = await TestHelpers.waitUntil { waiterResult != nil }
        try #require(resumed, "The synchronous roster reload must resume the suspended inbound waiter")
        #expect(waiterResult == true)
        #expect(Set(store.groups.map(\.groupID)) == Set([saved.groupID, extra.groupID]))
    }

    @Test func asyncLoadHandlesMissingFileAndCorruptJSON() async throws {
        let keychain = MockKeychain()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let missingURL = tempFileURL()
        let emptyStore = GroupStore(keychain: keychain, fileURL: missingURL, defaults: defaults, notificationCenter: notificationCenter, loadSynchronously: false)
        let emptySettled = await TestHelpers.waitUntil({ emptyStore.hasCompleteRosterState }, timeout: TestConstants.longTimeout)
        #expect(emptySettled)
        #expect(emptyStore.groups.isEmpty)

        let corruptURL = tempFileURL()
        defer { try? FileManager.default.removeItem(at: corruptURL.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: corruptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not valid json".utf8).write(to: corruptURL)

        let corruptStore = GroupStore(keychain: keychain, fileURL: corruptURL, defaults: defaults, notificationCenter: notificationCenter, loadSynchronously: false)
        let loaded = await corruptStore.waitForInboundState()
        #expect(!loaded)
        #expect(corruptStore.isInitialLoadSettled)
        #expect(!corruptStore.hasCompleteRosterState)
        #expect(corruptStore.groups.isEmpty)
    }

    // MARK: - Nostr Pubkey Updates & Admin/Crew Rotation

    @Test func updateMemberNostrPubkeysNormalizesValidatesAndRespectsOverwriteFlag() throws {
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let creator = makeMember(seed: 0x61, nickname: "creator")
        let peer = makeMember(seed: 0x62, nickname: "peer")
        let group = try #require(store.createGroup(named: "hybrid", creator: creator))
        #expect(!store.hasActiveMultiMemberGroup)
        #expect(store.updateRoster(groupID: group.groupID, members: [creator, peer]) != nil)
        #expect(store.hasActiveMultiMemberGroup)

        // Malformed hex is ignored.
        #expect(!store.updateMemberNostrPubkeys(groupID: group.groupID, updates: [peer.fingerprint: "not-hex"]))

        let keyA = String(repeating: "A", count: 64)
        let keyB = String(repeating: "b", count: 64)
        #expect(store.updateMemberNostrPubkeys(groupID: group.groupID, updates: [peer.fingerprint: "  \(keyA) \n"]))
        #expect(store.group(withID: group.groupID)?.members.last?.nostrPubkeyHex == keyA.lowercased())

        // Without overwriteExisting, existing key is preserved.
        #expect(!store.updateMemberNostrPubkeys(groupID: group.groupID, updates: [peer.fingerprint: keyB], overwriteExisting: false))
        #expect(store.group(withID: group.groupID)?.members.last?.nostrPubkeyHex == keyA.lowercased())

        // With overwriteExisting, existing key updates.
        #expect(store.updateMemberNostrPubkeys(groupID: group.groupID, updates: [peer.fingerprint: keyB], overwriteExisting: true))
        #expect(store.group(withID: group.groupID)?.members.last?.nostrPubkeyHex == keyB)
    }

    @Test func rotateKeyPrunesRemovedAdminsFallsBackToCreatorAndUpdatesCrewMode() throws {
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let creator = makeMember(seed: 0x71, nickname: "creator")
        let coAdmin = makeMember(seed: 0x72, nickname: "coAdmin")
        let member = makeMember(seed: 0x73, nickname: "member")
        let group = try #require(store.createGroup(named: "ops-crew", creator: creator))
        #expect(store.updateRoster(groupID: group.groupID, members: [creator, coAdmin, member]) != nil)

        // Promote coAdmin and enable crew mode.
        let r1 = try #require(store.rotateKey(
            groupID: group.groupID,
            members: [creator, coAdmin, member],
            adminFingerprints: [coAdmin.fingerprint],
            crewModeEnabled: true
        ))
        #expect(r1.group.adminFingerprints == [creator.fingerprint, coAdmin.fingerprint])
        #expect(r1.group.crewModeEnabled)

        // Removing the sole admin falls back to creatorFingerprint.
        let r2 = try #require(store.rotateKey(
            groupID: group.groupID,
            members: [creator, member],
            crewModeEnabled: false
        ))
        #expect(r2.group.adminFingerprints == [creator.fingerprint])
        #expect(!r2.group.crewModeEnabled)
    }
}
