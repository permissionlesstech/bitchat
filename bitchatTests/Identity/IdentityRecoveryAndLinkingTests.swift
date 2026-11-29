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
import Testing
@testable import bitchat

struct IdentityRecoveryAndLinkingTests {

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
        var bleReloaded = false

        try IdentityRecoveryKit.restore(
            payload: payload,
            keychain: keychain,
            idBridge: bridge,
            favorites: favorites,
            groupStore: groupStore,
            onNicknameRestored: { restoredNick = $0 },
            onReloadBLEIdentity: { bleReloaded = true }
        )

        #expect(restoredNick == "jack")
        #expect(bleReloaded == true)
        #expect(keychain.getIdentityKey(forKey: "noiseStaticKey") == payload.noiseStaticPrivateKey)
        #expect(keychain.getIdentityKey(forKey: "ed25519SigningKey") == payload.ed25519SigningPrivateKey)
        #expect(try bridge.getCurrentNostrIdentity()?.privateKey == payload.nostrPrivateKey)
        #expect(bridge.exportDeviceSeedIfPresent() == payload.nostrDeviceSeed)
        #expect(groupStore.groups.count == 1)
        #expect(groupStore.groups.first?.crewModeEnabled == true)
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
        #expect(primaryService.hasLinkedDevices)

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

        // Expired offer fails after 5 minutes
        clock = clock.addingTimeInterval(DeviceLinkingService.offerLifetimeSeconds + 1)
        #expect(throws: DeviceLinkError.expired) {
            _ = try secondaryService.openLinkCode(offer.codeURL.absoluteString, pin: offer.pin)
        }

        // Panic wipe clears linked devices
        primaryService.resetForPanic()
        #expect(!primaryService.hasLinkedDevices)
    }
}
