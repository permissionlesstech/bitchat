//
// IdentityBackupSizeLimitTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import CryptoKit
import Foundation
import Testing
@testable import bitchat

/// Import refuses a backup above a fixed size, in this build and in every
/// build already installed. Export must therefore never produce one.
@Suite("Identity backup: what export produces, import accepts")
struct IdentityBackupSizeLimitTests {
    private static let passphrase = "correct-horse-battery-staple"
    /// The cheapest parameters that a backup may carry, to keep the test fast.
    private static let fastScrypt = IdentityRecoveryKit.ScryptParameters(
        costN: 1_024,
        blockSizeR: 8,
        parallelizationP: 1
    )

    private func payload(favoriteCount: Int) throws -> IdentityBackupPayload {
        let nostr = try NostrIdentity.generate()
        let now = Date()
        let favorites = (0..<favoriteCount).map { index in
            var noiseKey = Data(repeating: 0x5A, count: 32)
            noiseKey[0] = UInt8(index & 0xFF)
            noiseKey[1] = UInt8((index >> 8) & 0xFF)
            return FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: nostr.npub,
                peerNickname: "anon",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: now,
                lastUpdated: now
            )
        }
        return IdentityBackupPayload(
            nickname: "user",
            noiseStaticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
            ed25519SigningPrivateKey: Curve25519.Signing.PrivateKey().rawRepresentation,
            nostrPrivateKey: nostr.privateKey,
            nostrDeviceSeed: Data((0..<32).map { UInt8($0) }),
            favorites: favorites,
            groups: []
        )
    }

    @Test("An export that import would refuse is not produced")
    func exportThatImportWouldRefuseIsNotProduced() throws {
        let oversized = try payload(favoriteCount: 1_600)

        #expect(throws: IdentityRecoveryError.backupTooLarge) {
            try IdentityRecoveryKit.seal(
                payload: oversized,
                passphrase: Self.passphrase,
                scryptParameters: Self.fastScrypt
            )
        }
        #expect(throws: IdentityRecoveryError.backupTooLarge) {
            try IdentityRecoveryKit.seal(
                payload: oversized,
                passphrase: Self.passphrase,
                iterations: IdentityRecoveryKit.minIterations
            )
        }
    }

    @Test("An export within the limit is produced and opens")
    func exportWithinTheLimitOpens() throws {
        let large = try payload(favoriteCount: 1_000)

        let backup = try IdentityRecoveryKit.seal(
            payload: large,
            passphrase: Self.passphrase,
            scryptParameters: Self.fastScrypt
        )

        #expect(backup.utf8.count <= IdentityRecoveryKit.maxEncodedBytes)
        let restored = try IdentityRecoveryKit.open(encoded: backup, passphrase: Self.passphrase)
        #expect(restored.favorites.count == 1_000)
    }
}
