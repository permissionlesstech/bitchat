//
// IdentityRecoveryAndLinkingTests.swift
// bitchatTests
//
// Tests for encrypted identity backup/restore (PBKDF2 + ChaChaPoly) and
// Mac ↔ iPhone short-lived PIN device linking.
//

import BitFoundation
import CryptoKit
import Foundation
import os
import Testing
@testable import bitchat

struct IdentityRecoveryAndLinkingTests {

    /// Dedicated serial `.utility`-QoS queue so Debug (`-Onone`) `scrypt`
    /// derivations (`N = 16,384` / `32,768`, 2–5s each) never block Swift
    /// Concurrency's 3-thread cooperative pool on CI runners and starve
    /// parallel `async` tests.
    private static let scryptOffloadQueue = DispatchQueue(
        label: "chat.bitchat.tests.scrypt-offload",
        qos: .utility
    )

    private static func runOffCooperativePool<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            scryptOffloadQueue.async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }

    private func makeTestPayload() throws -> IdentityBackupPayload {
        let noise = Curve25519.KeyAgreement.PrivateKey()
        let ed = Curve25519.Signing.PrivateKey()
        let nostr = try NostrIdentity.generate()
        let seed = Data((0..<32).map { UInt8($0) })
        let member = GroupMember(
            fingerprint: noise.publicKey.rawRepresentation.sha256Fingerprint(),
            signingKey: ed.publicKey.rawRepresentation,
            nickname: "jack",
            nostrPubkeyHex: nostr.publicKeyHex
        )
        let group = BitchatGroup(
            groupID: Data(repeating: 0x55, count: 16),
            name: "Family",
            epoch: 2,
            members: [member],
            creatorFingerprint: member.fingerprint,
            crewModeEnabled: true
        )
        return IdentityBackupPayload(
            nickname: "jack",
            noiseStaticPrivateKey: noise.rawRepresentation,
            ed25519SigningPrivateKey: ed.rawRepresentation,
            nostrPrivateKey: nostr.privateKey,
            nostrDeviceSeed: seed,
            favorites: [],
            groups: [BackedUpGroup(group: group, symmetricKey: Data(repeating: 0xAA, count: 32))]
        )
    }

    @Test func backupSealAndOpenRoundTripAndWrongPassphraseRejection() throws {
        let payload = try makeTestPayload()
        let sealed = try IdentityRecoveryKit.seal(
            payload: payload,
            passphrase: "correct-horse-battery-staple",
            iterations: 10_000
        )
        #expect(sealed.hasPrefix("bitchat-backup-v1:"))

        let restored = try IdentityRecoveryKit.open(
            encoded: sealed,
            passphrase: "correct-horse-battery-staple"
        )
        #expect(restored.noiseStaticPrivateKey == payload.noiseStaticPrivateKey)
        #expect(restored.ed25519SigningPrivateKey == payload.ed25519SigningPrivateKey)
        #expect(restored.nostrPrivateKey == payload.nostrPrivateKey)
        #expect(restored.groups == payload.groups)

        #expect(throws: IdentityRecoveryError.decryptionFailed) {
            _ = try IdentityRecoveryKit.open(encoded: sealed, passphrase: "wrong-passphrase-here")
        }
    }

    @Test @MainActor func fullKeychainAndGroupRestorePreservesAllThreeKeys() throws {
        let payload = try makeTestPayload()
        let keychain = PreviewKeychainManager()
        let bridge = NostrIdentityBridge(keychain: keychain)
        let groupStore = GroupStore(keychain: keychain, persistsToDisk: false)
        let favorites = FavoritesPersistenceService(keychain: keychain)
        var restoredNick: String?
        _ = try IdentityRecoveryKit.restore(
            payload: payload,
            keychain: keychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore,
            onNicknameRestored: { restoredNick = $0 }
        )

        #expect(restoredNick == "jack")
        #expect(keychain.getIdentityKey(forKey: "noiseStaticKey") == payload.noiseStaticPrivateKey)
        #expect(keychain.getIdentityKey(forKey: "ed25519SigningKey") == payload.ed25519SigningPrivateKey)
        #expect(try bridge.getCurrentNostrIdentity()?.privateKey == payload.nostrPrivateKey)
        #expect(bridge.exportDeviceSeedIfPresent() == payload.nostrDeviceSeed)
        #expect(groupStore.groups.count == 1)
        #expect(groupStore.groups.first?.crewModeEnabled == true)

        // Restoring a replacement identity returns the replaced Nostr identity so callers can unregister push.
        let replacement = try makeTestPayload()
        let replaced = try IdentityRecoveryKit.restore(
            payload: replacement,
            keychain: keychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore
        )
        #expect(replaced?.privateKey == payload.nostrPrivateKey)
    }

    @Test @MainActor func restoringAnOlderBackupKeepsTheNewerGroupEpoch() throws {
        let payload = try makeTestPayload()
        let keychain = PreviewKeychainManager()
        let bridge = NostrIdentityBridge(keychain: keychain)
        let groupStore = GroupStore(keychain: keychain, persistsToDisk: false)
        let favorites = FavoritesPersistenceService(keychain: keychain)
        _ = try IdentityRecoveryKit.restore(
            payload: payload,
            keychain: keychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore
        )

        // The group moves on after the backup was made, for example a member was removed.
        var newer = try #require(payload.groups.first?.group)
        newer.epoch = 3
        let newerKey = Data(repeating: 0xBB, count: 32)
        _ = groupStore.upsert(newer, key: newerKey)

        // Restoring the same older backup again must not move the group back to epoch 2.
        _ = try IdentityRecoveryKit.restore(
            payload: payload,
            keychain: keychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore
        )
        #expect(groupStore.group(withID: newer.groupID)?.epoch == 3)
        #expect(groupStore.key(forGroupID: newer.groupID) == newerKey)
    }

    @Test @MainActor func restoreBeforeTheLaunchLoadFinishesKeepsTheNewerGroupEpoch() throws {
        let payload = try makeTestPayload()
        let keychain = PreviewKeychainManager()
        let disk = try GroupsOnDisk()
        defer { disk.remove() }
        let (newer, newerKey) = try disk.storeNewerGroup(from: payload, keychain: keychain)

        // A cold launch: the roster read has not finished when the restore runs.
        let groupStore = GroupStore(
            keychain: keychain,
            fileURL: disk.fileURL,
            defaults: disk.defaults,
            notificationCenter: NotificationCenter(),
            loadSynchronously: false,
            readRosterAsync: { _ in }
        )
        #expect(groupStore.group(withID: newer.groupID) == nil)

        _ = try IdentityRecoveryKit.restore(
            payload: payload,
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            favorites: FavoritesPersistenceService(keychain: keychain),
            groupStore: groupStore
        )
        #expect(groupStore.group(withID: newer.groupID)?.epoch == 3)
        #expect(groupStore.key(forGroupID: newer.groupID) == newerKey)
    }

    @Test @MainActor func restoreAfterALockedLaunchKeepsTheNewerGroupEpoch() throws {
        let payload = try makeTestPayload()
        let keychain = MockKeychain()
        let disk = try GroupsOnDisk()
        defer { disk.remove() }
        let (newer, newerKey) = try disk.storeNewerGroup(from: payload, keychain: keychain)

        // The launch load fails because the device is locked; the user unlocks it later.
        keychain.simulatedReadError = .deviceLocked
        keychain.simulatedReadErrorKeys = ["groupStoreEncryptionKey"]
        let groupStore = GroupStore(
            keychain: keychain,
            fileURL: disk.fileURL,
            defaults: disk.defaults,
            notificationCenter: NotificationCenter()
        )
        #expect(groupStore.group(withID: newer.groupID) == nil)
        keychain.simulatedReadError = nil

        _ = try IdentityRecoveryKit.restore(
            payload: payload,
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            favorites: FavoritesPersistenceService(keychain: keychain),
            groupStore: groupStore
        )
        #expect(groupStore.group(withID: newer.groupID)?.epoch == 3)
        #expect(groupStore.key(forGroupID: newer.groupID) == newerKey)
    }

    @Test @MainActor func deviceLinkingPinOfferExpiryAndPanicWipe() throws {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let primaryKeychain = PreviewKeychainManager()
        let secondaryKeychain = PreviewKeychainManager()
        let primaryService = DeviceLinkingService(keychain: primaryKeychain, now: { clock })
        let secondaryService = DeviceLinkingService(keychain: secondaryKeychain, now: { clock })

        let payload = try makeTestPayload()
        let offer = try primaryService.createLinkOffer(
            payload: payload,
            sourceDeviceName: "Jack's iPhone",
            sourcePlatform: "iOS"
        )
        #expect(DeviceLinkingService.normalizePairingSecret(offer.pin).count == DeviceLinkingService.pairingSecretCharacterCount)
        #expect(!primaryService.hasLinkedDevices)
        #expect(primaryService.hasPendingLinkOffer)

        // Wrong pairing code fails
        #expect(throws: DeviceLinkError.wrongPin) {
            _ = try secondaryService.openLinkCode(
                offer.codeURL.absoluteString,
                pin: "0000-0000-0000-0000-0000-0000"
            )
        }

        // Right pairing code succeeds (case- and separator-insensitive) and returns identical Noise + Ed25519 + Nostr keys
        let (opened, source) = try secondaryService.openLinkCode(
            offer.codeURL.absoluteString,
            pin: offer.pin.lowercased().replacingOccurrences(of: "-", with: " ")
        )
        #expect(opened.noiseStaticPrivateKey == payload.noiseStaticPrivateKey)
        #expect(opened.ed25519SigningPrivateKey == payload.ed25519SigningPrivateKey)
        #expect(opened.nostrPrivateKey == payload.nostrPrivateKey)
        #expect(source.name == "Jack's iPhone")
        secondaryService.addLinkedDevice(source)
        #expect(secondaryService.hasLinkedDevices)
        #expect(primaryService.confirmLinkOffer(id: source.id))
        #expect(primaryService.hasLinkedDevices)

        // Expired offer fails after 5 minutes
        clock = clock.addingTimeInterval(DeviceLinkingService.offerLifetimeSeconds + 1)
        #expect(throws: DeviceLinkError.expired) {
            _ = try secondaryService.openLinkCode(offer.codeURL.absoluteString, pin: offer.pin)
        }

        // Panic wipe clears linked devices
        primaryService.resetForPanic()
        #expect(!primaryService.hasLinkedDevices)
    }

    @Test @MainActor func removedLinkedDeviceIsNotSilentlyRelinkedBySelfCopy() throws {
        let keychain = PreviewKeychainManager()
        let service = DeviceLinkingService(keychain: keychain, now: { Date(timeIntervalSince1970: 1_800_000_000) })

        // A self-copy from a sibling with our keys records an implicit linked device.
        #expect(service.recordImplicitLinkedDeviceIfNeeded())
        let sibling = try #require(service.linkedDevices.first)

        // After the user removes it, its next self-copy must not link it again.
        service.removeLinkedDevice(id: sibling.id)
        #expect(!service.recordImplicitLinkedDeviceIfNeeded())
        #expect(service.linkedDevices.isEmpty)

        // The block survives a relaunch; a panic wipe clears it.
        let relaunched = DeviceLinkingService(keychain: keychain, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        #expect(!relaunched.recordImplicitLinkedDeviceIfNeeded())
        relaunched.resetForPanic()
        #expect(relaunched.recordImplicitLinkedDeviceIfNeeded())
    }

    @Test @MainActor func selfCopyAfterUnlinkDoesNotConfirmAPendingOffer() throws {
        let keychain = PreviewKeychainManager()
        let service = DeviceLinkingService(keychain: keychain, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        #expect(service.recordImplicitLinkedDeviceIfNeeded())
        service.removeLinkedDevice(id: try #require(service.linkedDevices.first).id)

        // The user starts linking a new device. The next self-copy may still come from the removed one.
        let offer = try service.createLinkOffer(payload: makeTestPayload(), sourceDeviceName: "Mac", sourcePlatform: "macOS")
        #expect(!service.recordImplicitLinkedDeviceIfNeeded())
        #expect(service.linkedDevices.isEmpty)
        #expect(service.pendingOffers.map(\.id) == [offer.id])

        // The user confirms the new link in the linking sheet, which lifts the block.
        #expect(service.confirmLinkOffer(id: offer.id))
        #expect(service.linkedDevices.map(\.id) == [offer.id])
        #expect(keychain.getIdentityKey(forKey: DeviceLinkingService.implicitRelinkBlockedKey) == nil)
    }

    @Test @MainActor func unreadableUnlinkMarkerStillBlocksRelink() throws {
        let keychain = MockKeychain()
        let service = DeviceLinkingService(keychain: keychain, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        #expect(service.recordImplicitLinkedDeviceIfNeeded())
        service.removeLinkedDevice(id: try #require(service.linkedDevices.first).id)

        // After a relaunch the marker cannot be read, for example because the device is locked.
        keychain.simulatedReadError = .deviceLocked
        keychain.simulatedReadErrorKeys = [DeviceLinkingService.implicitRelinkBlockedKey]
        let relaunched = DeviceLinkingService(keychain: keychain, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        #expect(!relaunched.recordImplicitLinkedDeviceIfNeeded())
        #expect(relaunched.linkedDevices.isEmpty)
    }

    @Test @MainActor func failedUnlinkMarkerWriteStillBlocksRelink() throws {
        let keychain = SelectiveFailingKeychain(wrapped: PreviewKeychainManager())
        let service = DeviceLinkingService(keychain: keychain, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        #expect(service.recordImplicitLinkedDeviceIfNeeded())

        // The Keychain refuses the marker, for example because storage is full.
        keychain.failNextSaveKey = DeviceLinkingService.implicitRelinkBlockedKey
        service.removeLinkedDevice(id: try #require(service.linkedDevices.first).id)
        #expect(keychain.getIdentityKey(forKey: DeviceLinkingService.implicitRelinkBlockedKey) == nil)

        #expect(!service.recordImplicitLinkedDeviceIfNeeded())
        #expect(service.linkedDevices.isEmpty)
    }

    @Test @MainActor func failedRestoreRollsBackPreviousIdentityKeys() throws {
        let initial = try makeTestPayload()
        let replacement = try makeTestPayload()
        let baseKeychain = PreviewKeychainManager()
        let failingKeychain = SelectiveFailingKeychain(wrapped: baseKeychain)
        let bridge = NostrIdentityBridge(keychain: failingKeychain)
        let groupStore = GroupStore(keychain: failingKeychain, persistsToDisk: false)
        let favorites = FavoritesPersistenceService(keychain: failingKeychain)

        // Install initial identity cleanly
        try IdentityRecoveryKit.restore(
            payload: initial,
            keychain: failingKeychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore
        )

        // Inject failure on ed25519SigningKey write during replacement restore
        failingKeychain.failNextSaveKey = "ed25519SigningKey"
        #expect(throws: IdentityRecoveryError.persistenceFailed) {
            try IdentityRecoveryKit.restore(
                payload: replacement,
                keychain: failingKeychain,
                idBridge: bridge,
                favorites: favorites,
                groupStore: groupStore
            )
        }

        // Previous Noise, Ed25519, and Nostr keys must remain completely intact
        #expect(baseKeychain.getIdentityKey(forKey: "noiseStaticKey") == initial.noiseStaticPrivateKey)
        #expect(baseKeychain.getIdentityKey(forKey: "ed25519SigningKey") == initial.ed25519SigningPrivateKey)
        #expect(try bridge.getCurrentNostrIdentity()?.privateKey == initial.nostrPrivateKey)
    }

    @Test @MainActor func snapshotCurrentIdentityExportsKeysFavoritesAndGroupsOrThrowsWhenMissing() throws {
        let keychain = PreviewKeychainManager()
        let bridge = NostrIdentityBridge(keychain: keychain)
        let groupStore = GroupStore(keychain: keychain, persistsToDisk: false)
        let favorites = FavoritesPersistenceService(keychain: keychain)

        // Empty keychain must fail with .missingLocalIdentity.
        #expect(throws: IdentityRecoveryError.missingLocalIdentity) {
            _ = try IdentityRecoveryKit.snapshotCurrentIdentity(
                nickname: "jack",
                keychain: keychain,
                idBridge: bridge,
                favorites: favorites,
                groupStore: groupStore
            )
        }

        // Seed full identity + favorites + groups, then snapshot and verify round-trip.
        let payload = try makeTestPayload()
        let peerNoise = Data((10..<42).map(UInt8.init))
        let peerNostr = try NostrIdentity.generate()
        favorites.establishMutualFavorite(
            peerNoisePublicKey: peerNoise,
            peerNostrPublicKey: peerNostr.npub,
            peerNickname: "Alice"
        )
        _ = try IdentityRecoveryKit.restore(
            payload: payload,
            keychain: keychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore
        )

        let snap = try IdentityRecoveryKit.snapshotCurrentIdentity(
            nickname: "jack",
            keychain: keychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore
        )
        #expect(snap.nickname == "jack")
        #expect(snap.noiseStaticPrivateKey == payload.noiseStaticPrivateKey)
        #expect(snap.ed25519SigningPrivateKey == payload.ed25519SigningPrivateKey)
        #expect(snap.nostrPrivateKey == payload.nostrPrivateKey)
        #expect(snap.nostrDeviceSeed == payload.nostrDeviceSeed)
        #expect(snap.favorites.count == 1)
        #expect(snap.groups.count == 1)
    }

    @Test @MainActor func failedRestoreFromEmptyKeychainDeletesPartialKeysAndValidatesKeyMaterial() throws {
        let payload = try makeTestPayload()
        let baseKeychain = PreviewKeychainManager()
        let failingKeychain = SelectiveFailingKeychain(wrapped: baseKeychain)
        let bridge = NostrIdentityBridge(keychain: failingKeychain)
        let favorites = FavoritesPersistenceService(keychain: failingKeychain)

        // Fail on the 2nd key write starting from an empty keychain -> must delete the 1st key cleanly.
        failingKeychain.failNextSaveKey = "ed25519SigningKey"
        #expect(throws: IdentityRecoveryError.persistenceFailed) {
            try IdentityRecoveryKit.restore(
                payload: payload,
                keychain: failingKeychain,
                idBridge: bridge,
                favorites: favorites
            )
        }
        #expect(baseKeychain.getIdentityKey(forKey: "noiseStaticKey") == nil)
        #expect(baseKeychain.getIdentityKey(forKey: "ed25519SigningKey") == nil)

        // Malformed key lengths or all-zero secp256k1 private key must throw .corruptedKeyMaterial.
        let badPayload = IdentityBackupPayload(
            nickname: "bad",
            noiseStaticPrivateKey: Data(repeating: 0x01, count: 32),
            ed25519SigningPrivateKey: Data(repeating: 0x02, count: 32),
            nostrPrivateKey: Data(repeating: 0x00, count: 32),
            nostrDeviceSeed: nil,
            favorites: [],
            groups: []
        )
        #expect(throws: IdentityRecoveryError.corruptedKeyMaterial) {
            try IdentityRecoveryKit.validateKeyMaterial(badPayload)
        }

        // Invalid backup prefix / truncated payload -> .invalidBackupFormat.
        #expect(throws: IdentityRecoveryError.invalidBackupFormat) {
            _ = try IdentityRecoveryKit.open(encoded: "not-a-backup", passphrase: "passphrase-long")
        }
        #expect(throws: IdentityRecoveryError.invalidBackupFormat) {
            _ = try IdentityRecoveryKit.open(encoded: "bitchat-backup-v1:AAAA", passphrase: "passphrase-long")
        }
        #expect(throws: IdentityRecoveryError.invalidBackupFormat) {
            _ = try IdentityRecoveryKit.open(encoded: "bitchat-backup-v2:AAAA", passphrase: "passphrase-long")
        }
    }

    @Test func scryptMatchesOfficialRFC7914TestVectorsAndValidatesParameters() async throws {
        // RFC 7914 Section 12 Vector 1: P="", S="", N=16, r=1, p=1, dkLen=64
        let v1 = try await Self.runOffCooperativePool {
            try ScryptKDF.deriveKey(
                password: [],
                salt: [],
                costN: 16,
                blockSizeR: 1,
                parallelizationP: 1,
                derivedKeyLength: 64
            )
        }
        #expect(
            Data(v1).hexEncodedString()
                == "77d6576238657b203b19ca42c18a0497f16b4844e3074ae8dfdffa3fede21442"
                + "fcd0069ded0948f8326a753a0fc81f17e8d3e0fb2e0d3628cf35e20c38d18906"
        )

        // RFC 7914 Section 12 Vector 2: P="password", S="NaCl", N=1024, r=8, p=16, dkLen=64
        let v2 = try await Self.runOffCooperativePool {
            try ScryptKDF.deriveKey(
                password: Array("password".utf8),
                salt: Array("NaCl".utf8),
                costN: 1024,
                blockSizeR: 8,
                parallelizationP: 16,
                derivedKeyLength: 64
            )
        }
        #expect(
            Data(v2).hexEncodedString()
                == "fdbabe1c9d3472007856e7190d01e9fe7c6ad7cbc8237830e77376634b373162"
                + "2eaf30d92e22a3886ff109279d9830dac727afb94a83ee6d8360cbdfa2cc0640"
        )

        // RFC 7914 Section 12 Vector 3: P="pleaseletmein", S="SodiumChloride", N=16384, r=8, p=1, dkLen=64
        let v3 = try await Self.runOffCooperativePool {
            try ScryptKDF.deriveKey(
                password: Array("pleaseletmein".utf8),
                salt: Array("SodiumChloride".utf8),
                costN: 16_384,
                blockSizeR: 8,
                parallelizationP: 1,
                derivedKeyLength: 64
            )
        }
        #expect(
            Data(v3).hexEncodedString()
                == "7023bdcb3afd7348461c06cd81fd38ebfda8fbba904f8e3ea9b543f6545da1f2"
                + "d5432955613f0fcf62d49705242a9af9e61e85dc0d651e40dfcf017b45575887"
        )

        // Non-power-of-2 N, zero r/p/dkLen, and memory-limit DoS must fail closed.
        #expect(throws: ScryptKDF.Error.invalidParameters) {
            _ = try ScryptKDF.deriveKey(password: [], salt: [], costN: 12, blockSizeR: 1, parallelizationP: 1, derivedKeyLength: 32)
        }
        #expect(throws: ScryptKDF.Error.invalidParameters) {
            _ = try ScryptKDF.deriveKey(password: [], salt: [], costN: 1, blockSizeR: 1, parallelizationP: 1, derivedKeyLength: 32)
        }
        #expect(throws: ScryptKDF.Error.invalidParameters) {
            _ = try ScryptKDF.deriveKey(password: [], salt: [], costN: 16, blockSizeR: 0, parallelizationP: 1, derivedKeyLength: 32)
        }
        #expect(throws: ScryptKDF.Error.invalidParameters) {
            _ = try ScryptKDF.deriveKey(password: [], salt: [], costN: 16, blockSizeR: 1, parallelizationP: 0, derivedKeyLength: 32)
        }
        #expect(throws: ScryptKDF.Error.invalidParameters) {
            _ = try ScryptKDF.deriveKey(password: [], salt: [], costN: 16, blockSizeR: 1, parallelizationP: 1, derivedKeyLength: 0)
        }
        #expect(throws: ScryptKDF.Error.memoryLimitExceeded) {
            _ = try ScryptKDF.deriveKey(
                password: [],
                salt: [],
                costN: 16_384,
                blockSizeR: 8,
                parallelizationP: 1,
                derivedKeyLength: 32,
                maxMemoryBytes: 1024 * 1024
            )
        }
    }

    @Test func backupV2ScryptDefaultRoundTripAADBindingAndParameterBounds() async throws {
        let payload = try makeTestPayload()
        // Exercise the real production scrypt default (N = 32,768, r = 8, p = 1 = 32 MiB)
        // off the Swift Concurrency cooperative pool so parallel async tests never starve.
        let sealedDefault = try await Self.runOffCooperativePool {
            try IdentityRecoveryKit.seal(
                payload: payload,
                passphrase: "correct-horse-battery-staple"
            )
        }
        #expect(sealedDefault.hasPrefix(IdentityRecoveryKit.wirePrefixV2))

        let restoredDefault = try await Self.runOffCooperativePool {
            try IdentityRecoveryKit.open(
                encoded: sealedDefault,
                passphrase: "correct-horse-battery-staple"
            )
        }
        #expect(restoredDefault.noiseStaticPrivateKey == payload.noiseStaticPrivateKey)
        #expect(restoredDefault.ed25519SigningPrivateKey == payload.ed25519SigningPrivateKey)
        #expect(restoredDefault.nostrPrivateKey == payload.nostrPrivateKey)
        #expect(restoredDefault.nostrDeviceSeed == payload.nostrDeviceSeed)
        #expect(restoredDefault.groups == payload.groups)

        // Use fast valid v2 scrypt parameters (N = 1024, r = 8, p = 1) for tamper & edge-case tests.
        let fastParams = IdentityRecoveryKit.ScryptParameters(costN: 1_024, blockSizeR: 8, parallelizationP: 1)
        let sealedFast = try IdentityRecoveryKit.seal(
            payload: payload,
            passphrase: "correct-horse-battery-staple",
            scryptParameters: fastParams
        )
        #expect(throws: IdentityRecoveryError.decryptionFailed) {
            _ = try IdentityRecoveryKit.open(encoded: sealedFast, passphrase: "wrong-passphrase-here")
        }

        // Tampering with scrypt parameters (N, r, p) or salt in the header must fail AAD / KDF verification.
        let rawBodyString = String(sealedFast.dropFirst(IdentityRecoveryKit.wirePrefixV2.count))
        let body = try #require(Base64URLCoding.decode(rawBodyString))

        // Flip version byte -> invalidBackupFormat
        var badVersion = body
        badVersion[0] = 0x03
        #expect(throws: IdentityRecoveryError.invalidBackupFormat) {
            _ = try IdentityRecoveryKit.open(
                encoded: IdentityRecoveryKit.wirePrefixV2 + Base64URLCoding.encode(badVersion),
                passphrase: "correct-horse-battery-staple"
            )
        }

        // Flip kdfID byte -> invalidBackupFormat
        var badKdfID = body
        badKdfID[1] = 0x02
        #expect(throws: IdentityRecoveryError.invalidBackupFormat) {
            _ = try IdentityRecoveryKit.open(
                encoded: IdentityRecoveryKit.wirePrefixV2 + Base64URLCoding.encode(badKdfID),
                passphrase: "correct-horse-battery-staple"
            )
        }

        // Bump N from 1024 to 2048 (valid parameter, mismatched AAD & KDF) -> decryptionFailed
        var tamperedN = body
        var newN = UInt32(2_048).bigEndian
        withUnsafeBytes(of: &newN) { tamperedN.replaceSubrange(18..<22, with: $0) }
        #expect(throws: IdentityRecoveryError.decryptionFailed) {
            _ = try IdentityRecoveryKit.open(
                encoded: IdentityRecoveryKit.wirePrefixV2 + Base64URLCoding.encode(tamperedN),
                passphrase: "correct-horse-battery-staple"
            )
        }

        // Flip salt byte -> decryptionFailed
        var tamperedSalt = body
        tamperedSalt[2] ^= 0x01
        #expect(throws: IdentityRecoveryError.decryptionFailed) {
            _ = try IdentityRecoveryKit.open(
                encoded: IdentityRecoveryKit.wirePrefixV2 + Base64URLCoding.encode(tamperedSalt),
                passphrase: "correct-horse-battery-staple"
            )
        }

        // Weak or DoS-sized scrypt parameters rejected on seal.
        #expect(throws: IdentityRecoveryError.invalidBackupFormat) {
            _ = try IdentityRecoveryKit.seal(
                payload: payload,
                passphrase: "correct-horse-battery-staple",
                scryptParameters: .init(costN: 16, blockSizeR: 8, parallelizationP: 1)
            )
        }
        #expect(throws: IdentityRecoveryError.invalidBackupFormat) {
            _ = try IdentityRecoveryKit.seal(
                payload: payload,
                passphrase: "correct-horse-battery-staple",
                scryptParameters: .init(costN: 262_144, blockSizeR: 8, parallelizationP: 1)
            )
        }
        #expect(throws: IdentityRecoveryError.invalidBackupFormat) {
            _ = try IdentityRecoveryKit.seal(
                payload: payload,
                passphrase: "correct-horse-battery-staple",
                scryptParameters: .init(costN: 1_500, blockSizeR: 8, parallelizationP: 1)
            )
        }
    }

    @Test func validateKeyMaterialRejectsMalformedDeviceSeedAndGroupSymmetricKey() throws {
        let base = try makeTestPayload()

        let badSeedPayload = IdentityBackupPayload(
            nickname: base.nickname,
            noiseStaticPrivateKey: base.noiseStaticPrivateKey,
            ed25519SigningPrivateKey: base.ed25519SigningPrivateKey,
            nostrPrivateKey: base.nostrPrivateKey,
            nostrDeviceSeed: Data(repeating: 0x07, count: 16),
            favorites: [],
            groups: base.groups
        )
        #expect(throws: IdentityRecoveryError.corruptedKeyMaterial) {
            try IdentityRecoveryKit.validateKeyMaterial(badSeedPayload)
        }

        let baseGroup = try #require(base.groups.first?.group)
        let badGroupKeyPayload = IdentityBackupPayload(
            nickname: base.nickname,
            noiseStaticPrivateKey: base.noiseStaticPrivateKey,
            ed25519SigningPrivateKey: base.ed25519SigningPrivateKey,
            nostrPrivateKey: base.nostrPrivateKey,
            nostrDeviceSeed: base.nostrDeviceSeed,
            favorites: [],
            groups: [BackedUpGroup(group: baseGroup, symmetricKey: Data(repeating: 0xAA, count: 16))]
        )
        #expect(throws: IdentityRecoveryError.corruptedKeyMaterial) {
            try IdentityRecoveryKit.validateKeyMaterial(badGroupKeyPayload)
        }
    }

    private func makePayload(
        from base: IdentityBackupPayload,
        favorites: [FavoritesPersistenceService.FavoriteRelationship]
    ) -> IdentityBackupPayload {
        IdentityBackupPayload(
            version: base.version,
            createdAt: base.createdAt,
            nickname: base.nickname,
            noiseStaticPrivateKey: base.noiseStaticPrivateKey,
            ed25519SigningPrivateKey: base.ed25519SigningPrivateKey,
            nostrPrivateKey: base.nostrPrivateKey,
            nostrDeviceSeed: base.nostrDeviceSeed,
            favorites: favorites,
            groups: base.groups,
            prekeysV1: base.prekeysV1
        )
    }

    private func makeFavorite(
        _ nickname: String,
        keyStart: UInt8,
        keyLength: Int = 32,
        isFavorite: Bool = true,
        theyFavoritedUs: Bool = true
    ) -> FavoritesPersistenceService.FavoriteRelationship {
        FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: Data((0..<keyLength).map { keyStart &+ UInt8($0) }),
            peerNostrPublicKey: nil,
            peerNickname: nickname,
            isFavorite: isFavorite,
            theyFavoritedUs: theyFavoritedUs,
            favoritedAt: Date(timeIntervalSince1970: 100),
            lastUpdated: Date(timeIntervalSince1970: 100)
        )
    }

    @Test @MainActor func sameIdentityRestoreWithCorruptFavoritesReportsPartialRecovery() throws {
        let keychain = MockKeychain()
        let bridge = NostrIdentityBridge(keychain: keychain)
        let groupStore = GroupStore(keychain: keychain, persistsToDisk: false)
        let basePayload = try makeTestPayload()
        let importedFavorite = makeFavorite("Alice", keyStart: 10)
        let peerKey = importedFavorite.peerNoisePublicKey
        let payload = makePayload(from: basePayload, favorites: [importedFavorite])

        // Establish the same identity before seeding undecodable favorites data.
        _ = try IdentityRecoveryKit.restore(
            payload: basePayload,
            keychain: keychain,
            idBridge: bridge,
            favorites: FavoritesPersistenceService(keychain: keychain),
            groupStore: groupStore
        )
        let corruptData = Data("corrupt-favorites-payload".utf8)
        keychain.save(key: "chat.bitchat.favorites", data: corruptData, service: "chat.bitchat.favorites", accessible: nil)

        let favorites = FavoritesPersistenceService(keychain: keychain)
        var didReplaceIdentity: Bool?
        var favoritesBlocked = false
        _ = try IdentityRecoveryKit.restore(
            payload: payload,
            keychain: keychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore,
            onDidReplaceIdentity: { didReplaceIdentity = $0 },
            onFavoritesPersistenceBlocked: { favoritesBlocked = true }
        )

        #expect(didReplaceIdentity == false)
        #expect(favoritesBlocked)
        #expect(favorites.isMutualFavorite(peerKey))
        #expect(groupStore.groups.count == 1)
        #expect(keychain.load(key: "chat.bitchat.favorites", service: "chat.bitchat.favorites") == corruptData)

        let backupBanner = IdentitySyncSheetView.restoreOutcomeBanners(favoritesPersistenceBlocked: true, isDeviceLink: false)
        #expect(backupBanner.status == nil)
        #expect(backupBanner.warning == "Identity restored. Imported favorites haven't been saved to this device. Keep your backup.")

        let linkBanner = IdentitySyncSheetView.restoreOutcomeBanners(favoritesPersistenceBlocked: true, isDeviceLink: true)
        #expect(linkBanner.status == nil)
        #expect(linkBanner.warning == "Device linked. Imported favorites haven't been saved to this device. Keep your primary device.")

        let reloaded = FavoritesPersistenceService(keychain: keychain)
        #expect(reloaded.favorites.isEmpty)
        #expect(keychain.load(key: "chat.bitchat.favorites", service: "chat.bitchat.favorites") == corruptData)
    }

    @Test @MainActor func sameIdentityRestoreDuringLockedBootWarnsThenRecoversOnUnlock() throws {
        let keychain = MockKeychain()
        let bridge = NostrIdentityBridge(keychain: keychain)
        let groupStore = GroupStore(keychain: keychain, persistsToDisk: false)
        let basePayload = try makeTestPayload()
        let existing = makeFavorite("Existing", keyStart: 20, theyFavoritedUs: false)
        let imported = makeFavorite("Imported", keyStart: 60)
        let existingData = try JSONEncoder().encode([existing])
        let payload = makePayload(from: basePayload, favorites: [imported])

        _ = try IdentityRecoveryKit.restore(
            payload: basePayload,
            keychain: keychain,
            idBridge: bridge,
            favorites: FavoritesPersistenceService(keychain: keychain),
            groupStore: groupStore
        )
        keychain.save(key: "chat.bitchat.favorites", data: existingData, service: "chat.bitchat.favorites", accessible: nil)
        keychain.simulatedGenericReadError = .deviceLocked

        let favorites = FavoritesPersistenceService(keychain: keychain)
        // Clear the simulated lock fault after launch so restore writes identity
        // and prekey items while `favorites` remains in its pending-read state.
        keychain.simulatedGenericReadError = nil
        var favoritesBlocked = false
        _ = try IdentityRecoveryKit.restore(
            payload: payload,
            keychain: keychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore,
            onFavoritesPersistenceBlocked: { favoritesBlocked = true }
        )

        #expect(favoritesBlocked)
        #expect(favorites.isMutualFavorite(imported.peerNoisePublicKey))
        #expect(keychain.load(key: "chat.bitchat.favorites", service: "chat.bitchat.favorites") == existingData)

        favorites.retryDeferredLoad()
        #expect(favorites.favorites.count == 2)
        #expect(favorites.isFavorite(existing.peerNoisePublicKey))
        #expect(favorites.isMutualFavorite(imported.peerNoisePublicKey))

        let reloaded = FavoritesPersistenceService(keychain: keychain)
        #expect(reloaded.favorites.count == 2)
        #expect(reloaded.isFavorite(existing.peerNoisePublicKey))
        #expect(reloaded.isMutualFavorite(imported.peerNoisePublicKey))
    }

    @Test @MainActor func sameIdentityRestoreWithEmptyOrIneligibleFavoritesDoesNotWarn() throws {
        let keychain = MockKeychain()
        let bridge = NostrIdentityBridge(keychain: keychain)
        let groupStore = GroupStore(keychain: keychain, persistsToDisk: false)
        let basePayload = try makeTestPayload()
        _ = try IdentityRecoveryKit.restore(
            payload: basePayload,
            keychain: keychain,
            idBridge: bridge,
            favorites: FavoritesPersistenceService(keychain: keychain),
            groupStore: groupStore
        )
        let corruptData = Data("corrupt-favorites-payload".utf8)
        keychain.save(key: "chat.bitchat.favorites", data: corruptData, service: "chat.bitchat.favorites", accessible: nil)

        let favorites = FavoritesPersistenceService(keychain: keychain)
        let ineligible = [
            makeFavorite("ShortKey", keyStart: 0x11, keyLength: 16),
            makeFavorite("NeitherSide", keyStart: 30, isFavorite: false, theyFavoritedUs: false)
        ]

        var emptyBlocked = false
        _ = try IdentityRecoveryKit.restore(
            payload: basePayload,
            keychain: keychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore,
            onFavoritesPersistenceBlocked: { emptyBlocked = true }
        )
        #expect(!emptyBlocked)

        var ineligibleBlocked = false
        _ = try IdentityRecoveryKit.restore(
            payload: makePayload(from: basePayload, favorites: ineligible),
            keychain: keychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore,
            onFavoritesPersistenceBlocked: { ineligibleBlocked = true }
        )
        #expect(!ineligibleBlocked)
        #expect(keychain.load(key: "chat.bitchat.favorites", service: "chat.bitchat.favorites") == corruptData)

        let banner = IdentitySyncSheetView.restoreOutcomeBanners(favoritesPersistenceBlocked: false, isDeviceLink: false)
        #expect(banner.warning == nil)
        #expect(banner.status == String(localized: "identity.backup.restored", defaultValue: "Identity, contacts, and groups restored!", comment: "Confirmation after restoring an encrypted identity backup"))
    }

    @Test @MainActor func differentIdentityRestoreClearsCorruptFavoritesAndPersistsReplacement() throws {
        let keychain = MockKeychain()
        let bridge = NostrIdentityBridge(keychain: keychain)
        let groupStore = GroupStore(keychain: keychain, persistsToDisk: false)
        let identityA = try makeTestPayload()
        let replacementFavorite = makeFavorite("Bob", keyStart: 70)
        let peerKey = replacementFavorite.peerNoisePublicKey
        let identityB = makePayload(from: try makeTestPayload(), favorites: [replacementFavorite])

        _ = try IdentityRecoveryKit.restore(
            payload: identityA,
            keychain: keychain,
            idBridge: bridge,
            favorites: FavoritesPersistenceService(keychain: keychain),
            groupStore: groupStore
        )
        keychain.save(key: "chat.bitchat.favorites", data: Data("corrupt-favorites-payload".utf8), service: "chat.bitchat.favorites", accessible: nil)

        var didReplaceIdentity: Bool?
        var favoritesBlocked = false
        _ = try IdentityRecoveryKit.restore(
            payload: identityB,
            keychain: keychain,
            idBridge: bridge,
            favorites: FavoritesPersistenceService(keychain: keychain),
            groupStore: groupStore,
            onDidReplaceIdentity: { didReplaceIdentity = $0 },
            onFavoritesPersistenceBlocked: { favoritesBlocked = true }
        )

        #expect(didReplaceIdentity == true)
        #expect(!favoritesBlocked)

        let reloaded = FavoritesPersistenceService(keychain: keychain)
        #expect(reloaded.favorites.count == 1)
        #expect(reloaded.isMutualFavorite(peerKey))
        #expect(reloaded.getFavoriteStatus(for: peerKey)?.peerNickname == "Bob")
    }
}

/// A temporary group file and isolated defaults for group stores that persist.
private struct GroupsOnDisk {
    let fileURL: URL
    let defaults: UserDefaults
    private let suiteName: String

    init() throws {
        suiteName = "identity-restore-groups-\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suiteName))
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
            .appendingPathComponent("groups.json")
    }

    /// Writes the backup's group at epoch 3 with a new key, as this device holds it
    /// after the backup was made.
    @MainActor
    func storeNewerGroup(
        from payload: IdentityBackupPayload,
        keychain: KeychainManagerProtocol
    ) throws -> (group: BitchatGroup, key: Data) {
        var newer = try #require(payload.groups.first?.group)
        newer.epoch = 3
        let newerKey = Data(repeating: 0xBB, count: 32)
        let writer = GroupStore(keychain: keychain, fileURL: fileURL, defaults: defaults, notificationCenter: NotificationCenter())
        #expect(writer.upsert(newer, key: newerKey))
        AppSupportFileStore.drainPendingWrites()
        return (newer, newerKey)
    }

    func remove() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
    }
}

private final class SelectiveFailingKeychain: KeychainManagerProtocol {
    let wrapped: KeychainManagerProtocol
    private let failNextSaveKeyLock = OSAllocatedUnfairLock<String?>(initialState: nil)

    var failNextSaveKey: String? {
        get { failNextSaveKeyLock.withLock { $0 } }
        set { failNextSaveKeyLock.withLock { $0 = newValue } }
    }

    init(wrapped: KeychainManagerProtocol) {
        self.wrapped = wrapped
    }

    private func consumeFailMatch(forKey key: String) -> Bool {
        failNextSaveKeyLock.withLock { current in
            guard current == key else { return false }
            current = nil
            return true
        }
    }

    func saveIdentityKey(_ keyData: Data, forKey key: String) -> Bool {
        if consumeFailMatch(forKey: key) {
            return false
        }
        return wrapped.saveIdentityKey(keyData, forKey: key)
    }

    func getIdentityKey(forKey key: String) -> Data? { wrapped.getIdentityKey(forKey: key) }
    func getIdentityKeyWithResult(forKey key: String) -> KeychainReadResult { wrapped.getIdentityKeyWithResult(forKey: key) }
    func saveIdentityKeyWithResult(_ keyData: Data, forKey key: String) -> KeychainSaveResult {
        if consumeFailMatch(forKey: key) {
            return .accessDenied
        }
        return wrapped.saveIdentityKeyWithResult(keyData, forKey: key)
    }
    func deleteIdentityKey(forKey key: String) -> Bool { wrapped.deleteIdentityKey(forKey: key) }
    func deleteAllKeychainData() -> Bool { wrapped.deleteAllKeychainData() }
    func secureClear(_ data: inout Data) { wrapped.secureClear(&data) }
    func verifyIdentityKeyExists() -> Bool { wrapped.verifyIdentityKeyExists() }
    func save(key: String, data: Data, service: String, accessible: CFString?) {
        wrapped.save(key: key, data: data, service: service, accessible: accessible)
    }
    func load(key: String, service: String) -> Data? { wrapped.load(key: key, service: service) }
    func loadWithResult(key: String, service: String) -> KeychainReadResult {
        wrapped.loadWithResult(key: key, service: service)
    }
    func delete(key: String, service: String) { wrapped.delete(key: key, service: service) }
    func deleteAll(service: String) { wrapped.deleteAll(service: service) }
}
