//
// IdentityRecoveryKit.swift
// bitchat
//
// Encrypted portable identity backup & restore for BitChat 2.0+:
// wraps the Noise static X25519 private key, Ed25519 signing private key
// (preserving peer TOFU signing pins!), primary Nostr secp256k1 private key,
// geohash device seed, contacts/favorites, and private group keys under
// PBKDF2-HMAC-SHA256 + ChaCha20-Poly1305.
//
// Format: `bitchat-backup-v1:` + Base64URL(
//   version: 1B (0x01) ||
//   salt: 16B ||
//   iterations: 4B BE ||
//   ChaChaPoly.combined(nonce: 12B || ciphertext || tag: 16B)
// )
// AAD: "bitchat-backup-v1" || salt || iterationsBE
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitSecp256k1
import CommonCrypto
import CryptoKit
import Foundation
import Security

struct BackedUpGroup: Codable, Equatable, Sendable {
    let group: BitchatGroup
    let symmetricKey: Data
}

struct IdentityBackupPayload: Codable, Sendable {
    static let currentVersion = 1

    let version: Int
    let createdAt: Date
    let nickname: String
    /// 32-byte Curve25519 Noise static private key.
    let noiseStaticPrivateKey: Data
    /// 32-byte Ed25519 signing private key (MUST travel alongside Noise key so
    /// peers' TOFU signing-key pins remain valid across restore and linked devices).
    let ed25519SigningPrivateKey: Data
    /// 32-byte secp256k1 primary Nostr private key.
    let nostrPrivateKey: Data
    /// Optional 32-byte geohash/bridge derivation seed.
    let nostrDeviceSeed: Data?
    /// Contacts & mutual favorite relationships.
    let favorites: [FavoritesPersistenceService.FavoriteRelationship]
    /// Encrypted private groups & their current-epoch symmetric keys.
    let groups: [BackedUpGroup]
    /// Optional serialized `LocalPrekeyStore` (`prekeysV1`) state so linked
    /// devices and restored backups share identical one-time prekeys instead of
    /// overwriting each other's bundles on peers. Nil on older v1 backups.
    let prekeysV1: Data?
    /// Optional serialized `[FavoriteControlID.CausalPeerEntry]` snapshot so a
    /// newly linked or restored sibling installation causally supersedes any
    /// favorite controls already emitted by the source installation.
    let favoriteControlCausalV1: Data?

    init(
        version: Int = currentVersion,
        createdAt: Date = Date(),
        nickname: String,
        noiseStaticPrivateKey: Data,
        ed25519SigningPrivateKey: Data,
        nostrPrivateKey: Data,
        nostrDeviceSeed: Data? = nil,
        favorites: [FavoritesPersistenceService.FavoriteRelationship] = [],
        groups: [BackedUpGroup] = [],
        prekeysV1: Data? = nil,
        favoriteControlCausalV1: Data? = nil
    ) {
        self.version = version
        self.createdAt = createdAt
        self.nickname = nickname
        self.noiseStaticPrivateKey = noiseStaticPrivateKey
        self.ed25519SigningPrivateKey = ed25519SigningPrivateKey
        self.nostrPrivateKey = nostrPrivateKey
        self.nostrDeviceSeed = nostrDeviceSeed
        self.favorites = favorites
        self.groups = groups
        self.prekeysV1 = prekeysV1
        self.favoriteControlCausalV1 = favoriteControlCausalV1
    }
}

enum IdentityRecoveryError: Error, Equatable, LocalizedError {
    case passphraseTooShort
    case missingLocalIdentity
    case invalidBackupFormat
    case decryptionFailed
    case corruptedKeyMaterial
    case persistenceFailed
    case randomGenerationFailed

    var errorDescription: String? {
        switch self {
        case .passphraseTooShort:
            return "Passphrase must be at least 8 characters."
        case .missingLocalIdentity:
            return "Local identity keys are not ready yet."
        case .invalidBackupFormat:
            return "That doesn't look like a valid bitchat backup."
        case .decryptionFailed:
            return "Incorrect passphrase or corrupted backup."
        case .corruptedKeyMaterial:
            return "Backup contains invalid cryptographic keys."
        case .persistenceFailed:
            return "Could not save restored keys to Keychain."
        case .randomGenerationFailed:
            return "Secure random generation failed."
        }
    }
}

enum IdentityRecoveryKit {
    static let wirePrefix = "bitchat-backup-v1:"
    static let formatVersion: UInt8 = 0x01
    static let defaultIterations: UInt32 = 600_000
    static let minIterations: UInt32 = 10_000
    static let maxIterations: UInt32 = 2_000_000
    static let minPassphraseLength = 8
    static let maxEncodedBytes = 512 * 1024

    private static let noiseStaticKeyAccount = "noiseStaticKey"
    private static let ed25519SigningKeyAccount = "ed25519SigningKey"

    private static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 {
                _ = memset_s(base, raw.count, 0, raw.count)
            }
        }
        data = Data()
    }

    // MARK: - Seal & Open

    static func seal(
        payload: IdentityBackupPayload,
        passphrase: String,
        iterations: UInt32 = defaultIterations
    ) throws -> String {
        guard passphrase.count >= minPassphraseLength else {
            throw IdentityRecoveryError.passphraseTooShort
        }
        guard iterations >= minIterations, iterations <= maxIterations else {
            throw IdentityRecoveryError.invalidBackupFormat
        }
        try validateKeyMaterial(payload)

        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, 16, ptr.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw IdentityRecoveryError.randomGenerationFailed
        }

        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        var plaintext = try JSONEncoder().encode(payload)
        defer { wipe(&plaintext) }
        let aad = buildAAD(salt: salt, iterations: iterations)
        let sealed = try ChaChaPoly.seal(plaintext, using: key, authenticating: aad)

        var iterBE = iterations.bigEndian
        var body = Data(capacity: 1 + 16 + 4 + sealed.combined.count)
        body.append(formatVersion)
        body.append(salt)
        withUnsafeBytes(of: &iterBE) { body.append(contentsOf: $0) }
        body.append(sealed.combined)

        return wirePrefix + Base64URLCoding.encode(body)
    }

    static func open(
        encoded: String,
        passphrase: String
    ) throws -> IdentityBackupPayload {
        let trimmed = encoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= maxEncodedBytes,
              trimmed.hasPrefix(wirePrefix) else {
            throw IdentityRecoveryError.invalidBackupFormat
        }
        let bodyString = String(trimmed.dropFirst(wirePrefix.count))
        guard let body = Base64URLCoding.decode(bodyString),
              body.count > (1 + 16 + 4 + 12 + 16),
              body[0] == formatVersion else {
            throw IdentityRecoveryError.invalidBackupFormat
        }

        let salt = Data(body[1..<17])
        let iterations: UInt32 =
            (UInt32(body[17]) << 24)
            | (UInt32(body[18]) << 16)
            | (UInt32(body[19]) << 8)
            | UInt32(body[20])
        guard iterations >= minIterations, iterations <= maxIterations else {
            throw IdentityRecoveryError.invalidBackupFormat
        }

        let combined = Data(body[21...])
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let aad = buildAAD(salt: salt, iterations: iterations)
        var plaintext: Data
        do {
            let box = try ChaChaPoly.SealedBox(combined: combined)
            plaintext = try ChaChaPoly.open(box, using: key, authenticating: aad)
        } catch {
            throw IdentityRecoveryError.decryptionFailed
        }
        defer { wipe(&plaintext) }

        let payload: IdentityBackupPayload
        do {
            payload = try JSONDecoder().decode(IdentityBackupPayload.self, from: plaintext)
        } catch {
            throw IdentityRecoveryError.corruptedKeyMaterial
        }
        try validateKeyMaterial(payload)
        return payload
    }

    // MARK: - Live Export & Atomic Restore

    @MainActor
    static func snapshotCurrentIdentity(
        nickname: String,
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        idBridge: NostrIdentityBridge = .shared,
        favorites providedFavorites: FavoritesPersistenceService? = nil,
        groupStore: GroupStore? = nil
    ) throws -> IdentityBackupPayload {
        let favorites = providedFavorites ?? .shared
        guard let noiseKey = keychain.getIdentityKey(forKey: noiseStaticKeyAccount),
              noiseKey.count == 32,
              let ed25519Key = keychain.getIdentityKey(forKey: ed25519SigningKeyAccount),
              ed25519Key.count == 32,
              let nostrIdentity = try idBridge.getCurrentNostrIdentity() else {
            throw IdentityRecoveryError.missingLocalIdentity
        }

        let backedUpGroups: [BackedUpGroup] = (groupStore?.groups ?? []).compactMap { group in
            guard let symKey = groupStore?.key(forGroupID: group.groupID), symKey.count == BitchatGroup.keyLength else {
                return nil
            }
            return BackedUpGroup(group: group, symmetricKey: symKey)
        }

        let prekeysV1 = LocalPrekeyStore(keychain: keychain).exportSerialized(mintIfNeeded: true)
        let noiseFingerprint = (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: noiseKey))?
            .publicKey.rawRepresentation.sha256Fingerprint()
        let favoriteControlCausalV1 = FavoriteControlID.live.exportCausalSnapshot(
            keychain: keychain,
            senderNostrPubkeyHex: nostrIdentity.publicKeyHex,
            senderNoiseFingerprint: noiseFingerprint
        )

        return IdentityBackupPayload(
            nickname: nickname,
            noiseStaticPrivateKey: noiseKey,
            ed25519SigningPrivateKey: ed25519Key,
            nostrPrivateKey: nostrIdentity.privateKey,
            nostrDeviceSeed: idBridge.exportDeviceSeedIfPresent(),
            favorites: Array(favorites.favorites.values),
            groups: backedUpGroups,
            prekeysV1: prekeysV1,
            favoriteControlCausalV1: favoriteControlCausalV1
        )
    }

    @discardableResult
    @MainActor
    static func restore(
        payload: IdentityBackupPayload,
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        idBridge: NostrIdentityBridge = .shared,
        favorites providedFavorites: FavoritesPersistenceService? = nil,
        groupStore: GroupStore? = nil,
        onNicknameRestored: ((String) -> Void)? = nil
    ) throws -> NostrIdentity? {
        let favorites = providedFavorites ?? .shared
        try validateKeyMaterial(payload)
        let nostrIdentity = try NostrIdentity(privateKeyData: payload.nostrPrivateKey)

        // Snapshot previous identity keys so a mid-restore keychain failure rolls back
        // cleanly instead of leaving mixed Noise / Ed25519 / Nostr / prekey keys on next launch.
        let previousNoiseKey = keychain.getIdentityKey(forKey: noiseStaticKeyAccount)
        let previousEd25519Key = keychain.getIdentityKey(forKey: ed25519SigningKeyAccount)
        let hadExistingIdentity = previousNoiseKey != nil || previousEd25519Key != nil
        let previousNostrIdentity: NostrIdentity? = hadExistingIdentity ? (try? idBridge.getCurrentNostrIdentity()) : nil
        let previousDeviceSeed = idBridge.exportDeviceSeedIfPresent()
        let previousPrekeys = keychain.getIdentityKey(forKey: LocalPrekeyStore.keychainKey)
        let isReplacingDifferentIdentity =
            (previousNoiseKey != nil && previousNoiseKey != payload.noiseStaticPrivateKey)
            || (previousEd25519Key != nil && previousEd25519Key != payload.ed25519SigningPrivateKey)
            || (previousNostrIdentity != nil && previousNostrIdentity?.privateKey != payload.nostrPrivateKey)

        func rollbackIdentityKeys() {
            if let previousNoiseKey {
                _ = keychain.saveIdentityKey(previousNoiseKey, forKey: noiseStaticKeyAccount)
            } else {
                _ = keychain.deleteIdentityKey(forKey: noiseStaticKeyAccount)
            }
            if let previousEd25519Key {
                _ = keychain.saveIdentityKey(previousEd25519Key, forKey: ed25519SigningKeyAccount)
            } else {
                _ = keychain.deleteIdentityKey(forKey: ed25519SigningKeyAccount)
            }
            if let previousNostrIdentity {
                _ = try? idBridge.importNostrIdentity(previousNostrIdentity, deviceSeed: previousDeviceSeed)
            } else {
                idBridge.clearAllAssociations()
            }
            if let previousPrekeys {
                _ = keychain.saveIdentityKey(previousPrekeys, forKey: LocalPrekeyStore.keychainKey)
            } else {
                _ = keychain.deleteIdentityKey(forKey: LocalPrekeyStore.keychainKey)
            }
        }

        guard keychain.saveIdentityKey(payload.noiseStaticPrivateKey, forKey: noiseStaticKeyAccount) else {
            throw IdentityRecoveryError.persistenceFailed
        }
        guard keychain.saveIdentityKey(payload.ed25519SigningPrivateKey, forKey: ed25519SigningKeyAccount) else {
            rollbackIdentityKeys()
            throw IdentityRecoveryError.persistenceFailed
        }
        do {
            guard try idBridge.importNostrIdentity(nostrIdentity, deviceSeed: payload.nostrDeviceSeed) else {
                rollbackIdentityKeys()
                throw IdentityRecoveryError.persistenceFailed
            }
        } catch {
            rollbackIdentityKeys()
            throw IdentityRecoveryError.persistenceFailed
        }

        let prekeyStore = LocalPrekeyStore(keychain: keychain)
        let prekeysPersisted: Bool
        if let prekeysData = payload.prekeysV1 {
            prekeysPersisted = prekeyStore.importSerialized(prekeysData)
        } else {
            // Restoring an older v1 backup without `prekeysV1`: wipe any stale
            // device-local prekeys from the prior identity and mint a fresh
            // batch with a strictly monotonic `generatedAt`.
            let backupCreatedAtMs = UInt64(max(0, payload.createdAt.timeIntervalSince1970 * 1000))
            prekeysPersisted = prekeyStore.resetAndRegenerate(minimumGeneratedAt: backupCreatedAtMs)
        }
        guard prekeysPersisted else {
            rollbackIdentityKeys()
            throw IdentityRecoveryError.persistenceFailed
        }

        // Purge stale contacts, groups, and linked-device records belonging to a
        // different pre-restore identity so pre-restore state cannot leak across
        // personas. (When seeding into an empty keychain or re-importing the same
        // identity, preserve existing records.)
        if isReplacingDifferentIdentity {
            favorites.clearAllFavorites()
            groupStore?.wipe()
            FavoriteControlID.live.reset(keychain: keychain)
            keychain.delete(
                key: "chat.bitchat.favorites.inboundControls.v1",
                service: FavoriteControlID.Generator.keychainService
            )
            _ = keychain.deleteIdentityKey(forKey: DeviceLinkingService.linkedDevicesKey)
            _ = keychain.deleteIdentityKey(forKey: DeviceLinkingService.implicitRelinkBlockedKey)
            if providedFavorites == nil {
                DeviceLinkingService.shared.resetForPanic()
            }
        }
        let restoredNoiseFingerprint = (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: payload.noiseStaticPrivateKey))?
            .publicKey.rawRepresentation.sha256Fingerprint()
        FavoriteControlID.live.importCausalSnapshot(
            payload.favoriteControlCausalV1,
            keychain: keychain,
            senderNostrPubkeyHex: nostrIdentity.publicKeyHex,
            senderNoiseFingerprint: restoredNoiseFingerprint
        )

        for fav in payload.favorites {
            if fav.isFavorite && fav.theyFavoritedUs {
                favorites.establishMutualFavorite(
                    peerNoisePublicKey: fav.peerNoisePublicKey,
                    peerNostrPublicKey: fav.peerNostrPublicKey,
                    peerNickname: fav.peerNickname
                )
            } else if fav.isFavorite {
                favorites.addFavorite(
                    peerNoisePublicKey: fav.peerNoisePublicKey,
                    peerNostrPublicKey: fav.peerNostrPublicKey,
                    peerNickname: fav.peerNickname
                )
            } else if fav.theyFavoritedUs {
                favorites.updatePeerFavoritedUs(
                    peerNoisePublicKey: fav.peerNoisePublicKey,
                    favorited: true,
                    peerNickname: fav.peerNickname,
                    peerNostrPublicKey: fav.peerNostrPublicKey
                )
            }
        }

        if let groupStore {
            for item in payload.groups {
                _ = groupStore.restoreFromBackup(item.group, key: item.symmetricKey)
            }
        }

        if !payload.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onNicknameRestored?(payload.nickname)
        }
        return previousNostrIdentity
    }

    // MARK: - Validation & KDF

    static func validateKeyMaterial(_ payload: IdentityBackupPayload) throws {
        guard payload.noiseStaticPrivateKey.count == 32,
              payload.ed25519SigningPrivateKey.count == 32,
              payload.nostrPrivateKey.count == 32,
              (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: payload.noiseStaticPrivateKey)) != nil,
              (try? Curve25519.Signing.PrivateKey(rawRepresentation: payload.ed25519SigningPrivateKey)) != nil,
              BitSecp256k1.isValidPrivateKey(payload.nostrPrivateKey) else {
            throw IdentityRecoveryError.corruptedKeyMaterial
        }
        if let prekeysData = payload.prekeysV1,
           !LocalPrekeyStore.isValidSerialized(prekeysData) {
            throw IdentityRecoveryError.corruptedKeyMaterial
        }
        if let controlCausalData = payload.favoriteControlCausalV1,
           !FavoriteControlID.isValidCausalSnapshot(controlCausalData) {
            throw IdentityRecoveryError.corruptedKeyMaterial
        }
    }

    private static func buildAAD(salt: Data, iterations: UInt32) -> Data {
        var iterBE = iterations.bigEndian
        var aad = Data("bitchat-backup-v1".utf8)
        aad.append(salt)
        withUnsafeBytes(of: &iterBE) { aad.append(contentsOf: $0) }
        return aad
    }

    private static func deriveKey(passphrase: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        var passwordBytes = Array(passphrase.utf8)
        let saltBytes = Array(salt)
        var derived = [UInt8](repeating: 0, count: 32)
        defer {
            if !passwordBytes.isEmpty {
                passwordBytes.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
                }
            }
            derived.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
            }
        }
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            passwordBytes,
            passwordBytes.count,
            saltBytes,
            saltBytes.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
            iterations,
            &derived,
            derived.count
        )
        guard status == kCCSuccess else {
            throw IdentityRecoveryError.decryptionFailed
        }
        return SymmetricKey(data: derived)
    }
}
