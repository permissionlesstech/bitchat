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
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let creator = makeMember(seed: 0xC1, nickname: "me")
        let group: BitchatGroup
        do {
            let store = GroupStore(keychain: keychain, fileURL: fileURL)
            group = try #require(store.createGroup(named: "hike", creator: creator))
        }

        let reloaded = GroupStore(keychain: keychain, fileURL: fileURL)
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
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let group: BitchatGroup
        do {
            let store = GroupStore(keychain: keychain, fileURL: fileURL)
            group = try #require(store.createGroup(named: "stale", creator: makeMember(seed: 0xC1)))
        }
        // Simulate a keychain wipe without the metadata file being removed.
        _ = keychain.deleteAllKeychainData()

        let reloaded = GroupStore(keychain: keychain, fileURL: fileURL)
        #expect(reloaded.groups.isEmpty)
        #expect(reloaded.group(withID: group.groupID) == nil)
    }

    @Test func loadEnforcesTheUpsertInvariants() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let creator = makeMember(seed: 0xC1, nickname: "creator")
        let other = makeMember(seed: 0xEE, nickname: "other")
        let kept: BitchatGroup
        let orphaned: BitchatGroup
        do {
            let store = GroupStore(keychain: keychain, fileURL: fileURL)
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

        let reloaded = GroupStore(keychain: keychain, fileURL: fileURL)
        #expect(reloaded.groups == [kept])
    }

    // MARK: - Panic wipe

    @Test func wipeRemovesMetadataAndKeys() throws {
        let keychain = MockKeychain()
        let fileURL = tempFileURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        let store = GroupStore(keychain: keychain, fileURL: fileURL)
        let group = try #require(store.createGroup(named: "gone", creator: makeMember(seed: 0xC1)))
        AppSupportFileStore.drainPendingWrites()
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        store.wipe()

        #expect(store.groups.isEmpty)
        #expect(store.key(forGroupID: group.groupID) == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // A fresh instance sees nothing either.
        let reloaded = GroupStore(keychain: keychain, fileURL: fileURL)
        #expect(reloaded.groups.isEmpty)
    }

    @Test func removeGroupDeletesItsKey() throws {
        let keychain = MockKeychain()
        let store = GroupStore(keychain: keychain, persistsToDisk: false)
        let group = try #require(store.createGroup(named: "bye", creator: makeMember(seed: 0xC1)))

        store.removeGroup(withID: group.groupID)
        #expect(store.groups.isEmpty)
        #expect(store.key(forGroupID: group.groupID) == nil)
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
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }

        // Persist an existing group while unlocked.
        let initial = GroupStore(keychain: keychain, fileURL: fileURL)
        let existing = try #require(initial.createGroup(named: "original", creator: makeMember(seed: 0xE1)))
        AppSupportFileStore.drainPendingWrites()

        // Relaunch while Keychain is locked: startup read becomes unavailable.
        keychain.simulatedReadError = .deviceLocked
        let relaunched = GroupStore(keychain: keychain, fileURL: fileURL)
        #expect(relaunched.groups.isEmpty)

        // Once unlocked, creating a new group retries loading the original group
        // and durably persists both instead of silently discarding writes forever.
        keychain.simulatedReadError = nil
        let added = try #require(relaunched.createGroup(named: "after-unlock", creator: makeMember(seed: 0xE2)))
        AppSupportFileStore.drainPendingWrites()

        let verified = GroupStore(keychain: keychain, fileURL: fileURL)
        #expect(Set(verified.groups.map(\.groupID)) == Set([existing.groupID, added.groupID]))
    }
}
