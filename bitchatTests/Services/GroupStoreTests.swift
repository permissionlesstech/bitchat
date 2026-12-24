//
// GroupStoreTests.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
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

    // MARK: - Retired keys

    /// A store that keeps history (Everyday Mode), independent of the test host's defaults.
    private func persistingStore(keychain: MockKeychain) -> (GroupStore, cleanUp: () -> Void) {
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        let store = GroupStore(keychain: keychain, persistsToDisk: false, defaults: defaults, notificationCenter: notificationCenter)
        return (store, { defaults.removePersistentDomain(forName: suiteName) })
    }

    @Test func newerEpochRetiresTheOldKeyForOneOutboxLifetime() throws {
        let keychain = MockKeychain()
        let (store, cleanUp) = persistingStore(keychain: keychain)
        defer { cleanUp() }
        let creator = makeMember(seed: 0xC1)
        let group = try #require(store.createGroup(named: "crew", creator: creator))
        let firstKey = try #require(store.key(forGroupID: group.groupID))
        let rotated = try #require(store.rotateKey(groupID: group.groupID, members: [creator]))
        let now = Date()

        #expect(store.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: now) == firstKey)
        #expect(store.retiredKey(forGroupID: group.groupID, epoch: rotated.group.epoch, at: now) == nil)
        // Kept in the keychain like the current key, so it survives a restart.
        let (restarted, cleanUpRestarted) = persistingStore(keychain: keychain)
        defer { cleanUpRestarted() }
        #expect(restarted.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: now) == firstKey)
        let expired = now.addingTimeInterval(GroupOutboxStore.messageTTLSeconds + 60)
        #expect(restarted.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: expired) == nil)
    }

    @Test func sameEpochKeyReplacementRetiresNothing() throws {
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let creator = makeMember(seed: 0xC1)
        let group = try #require(store.createGroup(named: "crew", creator: creator))

        #expect(store.upsert(group, key: Data(repeating: 0x77, count: 32)))

        #expect(store.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: Date()) == nil)
    }

    @Test func retiredKeysAreCappedAtOnePerPossibleMember() throws {
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false)
        let creator = makeMember(seed: 0xC1)
        let group = try #require(store.createGroup(named: "crew", creator: creator))
        let rotations = BitchatGroup.maxMembers + 2
        for _ in 0..<rotations {
            #expect(store.rotateKey(groupID: group.groupID, members: [creator]) != nil)
        }
        let now = Date()

        // Epochs 1...(maxMembers + 2) were retired; the two oldest are dropped.
        #expect(store.retiredKey(forGroupID: group.groupID, epoch: 2, at: now) == nil)
        #expect(store.retiredKey(forGroupID: group.groupID, epoch: 3, at: now) != nil)
        #expect(store.retiredKey(forGroupID: group.groupID, epoch: UInt32(rotations), at: now) != nil)
    }

    @Test func removalAndWipeDeleteRetiredKeys() throws {
        let keychain = MockKeychain()
        let (store, cleanUp) = persistingStore(keychain: keychain)
        defer { cleanUp() }
        let creator = makeMember(seed: 0xC1)
        let left = try #require(store.createGroup(named: "left", creator: creator))
        let wiped = try #require(store.createGroup(named: "wiped", creator: creator))
        for group in [left, wiped] {
            #expect(store.rotateKey(groupID: group.groupID, members: [creator]) != nil)
        }
        let now = Date()
        func storedRetiredKey(_ group: BitchatGroup) -> Data? {
            let (restarted, cleanUpRestarted) = persistingStore(keychain: keychain)
            defer { cleanUpRestarted() }
            return restarted.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: now)
        }

        store.removeGroup(withID: left.groupID)
        #expect(storedRetiredKey(left) == nil)
        #expect(storedRetiredKey(wiped) != nil)

        store.wipe()
        #expect(storedRetiredKey(wiped) == nil)
    }

    @Test func stealthDeletesStoredRetiredKeysAndEverydayStoresThemAgain() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        // A disk-backed store, so it follows privacy-mode changes.
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let creator = makeMember(seed: 0xC1)
        let group = try #require(store.createGroup(named: "crew", creator: creator))
        let firstKey = try #require(store.key(forGroupID: group.groupID))
        #expect(store.rotateKey(groupID: group.groupID, members: [creator]) != nil)
        let now = Date()
        func storedRetiredKey() -> Data? {
            let (restarted, cleanUpRestarted) = persistingStore(keychain: keychain)
            defer { cleanUpRestarted() }
            return restarted.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: now)
        }
        #expect(storedRetiredKey() == firstKey)

        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: notificationCenter)
        #expect(await TestHelpers.waitUntil { storedRetiredKey() == nil })
        // The live session can still open copies sealed before the rotation.
        #expect(store.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: now) == firstKey)

        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: notificationCenter)
        #expect(await TestHelpers.waitUntil { storedRetiredKey() == firstKey })
    }

    @Test func unreadableRetiredKeysAreNotOverwritten() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let creator = makeMember(seed: 0xC1)
        let group = try #require(store.createGroup(named: "crew", creator: creator))
        let firstKey = try #require(store.key(forGroupID: group.groupID))
        let secondKey = try #require(store.rotateKey(groupID: group.groupID, members: [creator])).key
        AppSupportFileStore.drainPendingWrites()

        // After a relaunch the retired-key item cannot be read for a moment.
        keychain.simulatedReadErrorKeys = ["groupRetiredKeys-\(group.groupID.hexEncodedString())"]
        keychain.simulatedReadError = .deviceLocked
        let relaunched = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        #expect(relaunched.rotateKey(groupID: group.groupID, members: [creator]) != nil)
        #expect(relaunched.retiredKey(forGroupID: group.groupID, epoch: group.epoch + 1, at: Date()) == secondKey)
        keychain.simulatedReadError = nil
        #expect(relaunched.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: Date()) == firstKey)

        let (later, cleanUpLater) = persistingStore(keychain: keychain)
        defer { cleanUpLater() }
        #expect(later.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: Date()) == firstKey)
        #expect(later.retiredKey(forGroupID: group.groupID, epoch: group.epoch + 1, at: Date()) == secondKey)
    }

    @Test func failedRetiredKeyWriteIsRetriedWithoutAnotherRotation() async throws {
        let keychain = MockKeychain()
        let (store, cleanUp) = persistingStore(keychain: keychain)
        defer { cleanUp() }
        let creator = makeMember(seed: 0xC2)
        let group = try #require(store.createGroup(named: "crew", creator: creator))
        let oldKey = try #require(store.key(forGroupID: group.groupID))
        let item = "groupRetiredKeys-\(group.groupID.hexEncodedString())"
        keychain.blockedIdentitySaveKeys = [item]
        #expect(store.rotateKey(groupID: group.groupID, members: [creator]) != nil)
        #expect(keychain.getIdentityKey(forKey: item) == nil)
        #expect(store.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: Date()) == oldKey)
        keychain.blockedIdentitySaveKeys = []
        #expect(await TestHelpers.waitUntil { keychain.getIdentityKey(forKey: item) != nil })
        let (restarted, cleanUpRestarted) = persistingStore(keychain: keychain)
        defer { cleanUpRestarted() }
        #expect(restarted.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: Date()) == oldKey)
    }

    @Test(arguments: [true, false])
    func expiredRetiredKeysAreDeletedWhenTheRosterLoads(loadSynchronously: Bool) async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let creator = makeMember(seed: 0xC1)
        let group = try #require(store.createGroup(named: "quiet", creator: creator))
        #expect(store.rotateKey(groupID: group.groupID, members: [creator]) != nil)
        AppSupportFileStore.drainPendingWrites()
        let item = "groupRetiredKeys-\(group.groupID.hexEncodedString())"
        #expect(keychain.getIdentityKey(forKey: item) != nil)

        // A day later: no old copy arrived and the group did not rotate again.
        let later = Date().addingTimeInterval(GroupOutboxStore.messageTTLSeconds + 60)
        let relaunched = GroupStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: loadSynchronously,
            now: { later }
        )

        #expect(await TestHelpers.waitUntil { keychain.getIdentityKey(forKey: item) == nil })
        #expect(relaunched.group(withID: group.groupID) != nil)
    }

    @Test func asyncLoadReadsRetiredKeysOffTheMainThread() async throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        let store = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let creator = makeMember(seed: 0xC1)
        let rotated = try #require(store.createGroup(named: "rotated", creator: creator))
        let quiet = try #require(store.createGroup(named: "quiet", creator: creator))
        #expect(store.rotateKey(groupID: rotated.groupID, members: [creator]) != nil)
        AppSupportFileStore.drainPendingWrites()
        let items = Set([rotated, quiet].map { "groupRetiredKeys-\($0.groupID.hexEncodedString())" })
        let readsBeforeRelaunch = keychain.mainThreadReadKeys.count

        let relaunched = GroupStore(
            keychain: keychain,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: notificationCenter,
            loadSynchronously: false
        )
        #expect(await relaunched.waitForInboundState())
        #expect(relaunched.retiredKey(forGroupID: rotated.groupID, epoch: rotated.epoch, at: Date()) != nil)

        #expect(items.isDisjoint(with: keychain.mainThreadReadKeys.dropFirst(readsBeforeRelaunch)))
    }

    @Test func expiredRetiredKeysAreDeletedWhileTheAppRuns() async throws {
        let keychain = MockKeychain()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var clock = Date()
        let store = GroupStore(
            keychain: keychain,
            persistsToDisk: false,
            defaults: defaults,
            notificationCenter: notificationCenter,
            now: { clock },
            retiredKeyPurgeInterval: 0.02
        )
        let creator = makeMember(seed: 0xC1)
        let group = try #require(store.createGroup(named: "quiet", creator: creator))
        #expect(store.rotateKey(groupID: group.groupID, members: [creator]) != nil)
        let item = "groupRetiredKeys-\(group.groupID.hexEncodedString())"
        #expect(keychain.getIdentityKey(forKey: item) != nil)

        clock = clock.addingTimeInterval(GroupOutboxStore.messageTTLSeconds + 60)

        #expect(await TestHelpers.waitUntil { keychain.getIdentityKey(forKey: item) == nil })
        withExtendedLifetime(store) {}
    }

    /// A RAM-only launch knows no group IDs, so it deletes retired keys by name too.
    @Test func ramOnlyLaunchDeletesRetiredKeysOfGroupsFromAnEarlierLaunch() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        let everyday = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: notificationCenter)
        let creator = makeMember(seed: 0xC1)
        let group = try #require(everyday.createGroup(named: "crew", creator: creator))
        #expect(everyday.rotateKey(groupID: group.groupID, members: [creator]) != nil)
        AppSupportFileStore.drainPendingWrites()
        let item = "groupRetiredKeys-\(group.groupID.hexEncodedString())"
        #expect(keychain.getIdentityKey(forKey: item) != nil)

        defaults.set(PrivacyMode.stealth.rawValue, forKey: PrivacyModeSettings.modeKey)
        defaults.set(false, forKey: PrivacyModeSettings.persistHistoryKey)
        _ = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())

        #expect(keychain.getIdentityKey(forKey: item) == nil)
    }

    @Test func retiredKeysStayInMemoryWhenHistoryIsNotPersisted() throws {
        let keychain = MockKeychain()
        let (defaults, suiteName, notificationCenter) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: notificationCenter)
        let store = GroupStore(keychain: keychain, persistsToDisk: false, defaults: defaults, notificationCenter: notificationCenter)
        let creator = makeMember(seed: 0xC1)
        let group = try #require(store.createGroup(named: "stealth", creator: creator))
        let firstKey = try #require(store.key(forGroupID: group.groupID))
        #expect(store.rotateKey(groupID: group.groupID, members: [creator]) != nil)
        let now = Date()

        #expect(store.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: now) == firstKey)
        // Nothing reached the keychain: a store that does keep history finds nothing.
        let (restarted, cleanUpRestarted) = persistingStore(keychain: keychain)
        defer { cleanUpRestarted() }
        #expect(restarted.retiredKey(forGroupID: group.groupID, epoch: group.epoch, at: now) == nil)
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
