//
// IdentityRecoveryKit.swift
// bitchat
//
// Encrypted portable identity backup & restore for BitChat 2.0+:
// wraps the Noise static X25519 private key, Ed25519 signing private key
// (preserving peer TOFU signing pins!), primary Nostr secp256k1 private key,
// geohash device seed, contacts/favorites, and private group keys under
// memory-hard scrypt (RFC 7914) + ChaCha20-Poly1305 (v2) with backward-compatible
// decryption of legacy PBKDF2-HMAC-SHA256 (v1) backups.
//
// Format v2 (default): `bitchat-backup-v2:` + Base64URL(
//   version: 1B (0x02) ||
//   kdfID: 1B (0x01 = "scrypt") ||
//   salt: 16B ||
//   N: 4B BE ||
//   r: 4B BE ||
//   p: 4B BE ||
//   ChaChaPoly.combined(nonce: 12B || ciphertext || tag: 16B)
// )
// AAD v2: "bitchat-backup-v2" || "scrypt" || salt || N_BE || r_BE || p_BE
//
// Format v1 (legacy): `bitchat-backup-v1:` + Base64URL(
//   version: 1B (0x01) ||
//   salt: 16B ||
//   iterations: 4B BE ||
//   ChaChaPoly.combined(nonce: 12B || ciphertext || tag: 16B)
// )
// AAD v1: "bitchat-backup-v1" || salt || iterationsBE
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
    /// `GroupStore.isLocallyParticipated` at backup time. Nil in backups made
    /// before this field existed; such a group restores as not participated.
    var locallyParticipated: Bool? = nil
    /// The authenticated sender of the invite, as `GroupStore` recorded it for
    /// the invite quota. Nil when none was recorded; the quota then counts the
    /// group for the creator it names.
    var inviterFingerprint: String? = nil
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
        prekeysV1: Data? = nil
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
    case backupTooLarge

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
        case .backupTooLarge:
            return "This backup would be too large to restore. Remove some contacts or groups and try again."
        }
    }
}

enum IdentityRecoveryKit {
    struct ScryptParameters: Equatable, Sendable {
        let costN: UInt32
        let blockSizeR: UInt32
        let parallelizationP: UInt32

        /// Default production parameters: N = 32,768 (2^15), r = 8, p = 1 (~32 MiB).
        static let standard = ScryptParameters(costN: 32_768, blockSizeR: 8, parallelizationP: 1)

        static let minCostN: UInt32 = 1_024
        static let maxCostN: UInt32 = 131_072
        static let minBlockSizeR: UInt32 = 8
        static let maxBlockSizeR: UInt32 = 32
        static let minParallelizationP: UInt32 = 1
        static let maxParallelizationP: UInt32 = 16
        static let maxMemoryBytes: UInt64 = 128 * 1024 * 1024
        private static let maxWorkFactor: UInt64 = 131_072 * 8 * 4

        var isValidForBackup: Bool {
            guard costN >= Self.minCostN,
                  costN <= Self.maxCostN,
                  (costN & (costN - 1)) == 0,
                  blockSizeR >= Self.minBlockSizeR,
                  blockSizeR <= Self.maxBlockSizeR,
                  parallelizationP >= Self.minParallelizationP,
                  parallelizationP <= Self.maxParallelizationP else {
                return false
            }
            let blockBytes = UInt64(blockSizeR) * 128
            let (vBytes, vOverflow) = UInt64(costN).multipliedReportingOverflow(by: blockBytes)
            let (bBytes, bOverflow) = UInt64(parallelizationP).multipliedReportingOverflow(by: blockBytes)
            let (xyBytes, xyOverflow) = blockBytes.multipliedReportingOverflow(by: 2)
            guard !vOverflow, !bOverflow, !xyOverflow else { return false }
            let (vbBytes, sumOverflow1) = vBytes.addingReportingOverflow(bBytes)
            let (totalBytes, sumOverflow2) = vbBytes.addingReportingOverflow(xyBytes)
            let work = UInt64(costN) * UInt64(blockSizeR) * UInt64(parallelizationP)
            return !sumOverflow1 && !sumOverflow2 && totalBytes <= Self.maxMemoryBytes && work <= Self.maxWorkFactor
        }
    }

    static let wirePrefixV1 = "bitchat-backup-v1:"
    static let wirePrefixV2 = "bitchat-backup-v2:"
    static let formatVersionV1: UInt8 = 0x01
    static let formatVersionV2: UInt8 = 0x02
    static let kdfIDScrypt: UInt8 = 0x01
    static let defaultIterations: UInt32 = 600_000
    static let minIterations: UInt32 = 10_000
    static let maxIterations: UInt32 = 2_000_000
    static let minPassphraseLength = 8
    static let maxEncodedBytes = 512 * 1024

    private static let kdfNameScrypt = "scrypt"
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

    /// Seals an identity backup in the hardened v2 format using memory-hard
    /// RFC 7914 scrypt + ChaCha20-Poly1305.
    static func seal(
        payload: IdentityBackupPayload,
        passphrase: String,
        scryptParameters: ScryptParameters = .standard
    ) throws -> String {
        guard passphrase.count >= minPassphraseLength else {
            throw IdentityRecoveryError.passphraseTooShort
        }
        guard scryptParameters.isValidForBackup else {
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

        let key = try deriveKeyV2(passphrase: passphrase, salt: salt, parameters: scryptParameters)
        var plaintext = try JSONEncoder().encode(payload)
        defer { wipe(&plaintext) }
        let aad = buildAADV2(salt: salt, parameters: scryptParameters)
        let sealed = try ChaChaPoly.seal(plaintext, using: key, authenticating: aad)

        var costNBE = scryptParameters.costN.bigEndian
        var blockRBE = scryptParameters.blockSizeR.bigEndian
        var parallelPBE = scryptParameters.parallelizationP.bigEndian
        var body = Data(capacity: 1 + 1 + 16 + 4 + 4 + 4 + sealed.combined.count)
        body.append(formatVersionV2)
        body.append(kdfIDScrypt)
        body.append(salt)
        withUnsafeBytes(of: &costNBE) { body.append(contentsOf: $0) }
        withUnsafeBytes(of: &blockRBE) { body.append(contentsOf: $0) }
        withUnsafeBytes(of: &parallelPBE) { body.append(contentsOf: $0) }
        body.append(sealed.combined)

        return try withinImportLimit(wirePrefixV2 + Base64URLCoding.encode(body))
    }

    /// Seals an identity backup in the legacy v1 PBKDF2-HMAC-SHA256 format.
    static func seal(
        payload: IdentityBackupPayload,
        passphrase: String,
        iterations: UInt32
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
        body.append(formatVersionV1)
        body.append(salt)
        withUnsafeBytes(of: &iterBE) { body.append(contentsOf: $0) }
        body.append(sealed.combined)

        return try withinImportLimit(wirePrefixV1 + Base64URLCoding.encode(body))
    }

    /// `open` refuses anything above `maxEncodedBytes`, in this build and in
    /// every build already installed, so a larger backup could never be
    /// restored. Refuse to produce one.
    private static func withinImportLimit(_ encoded: String) throws -> String {
        guard encoded.utf8.count <= maxEncodedBytes else {
            throw IdentityRecoveryError.backupTooLarge
        }
        return encoded
    }

    static func open(
        encoded: String,
        passphrase: String
    ) throws -> IdentityBackupPayload {
        let trimmed = encoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= maxEncodedBytes else {
            throw IdentityRecoveryError.invalidBackupFormat
        }
        if trimmed.hasPrefix(wirePrefixV2) {
            return try openV2(bodyString: String(trimmed.dropFirst(wirePrefixV2.count)), passphrase: passphrase)
        }
        if trimmed.hasPrefix(wirePrefixV1) {
            return try openV1(bodyString: String(trimmed.dropFirst(wirePrefixV1.count)), passphrase: passphrase)
        }
        throw IdentityRecoveryError.invalidBackupFormat
    }

    private static func openV2(
        bodyString: String,
        passphrase: String
    ) throws -> IdentityBackupPayload {
        guard let body = Base64URLCoding.decode(bodyString),
              body.count > (1 + 1 + 16 + 4 + 4 + 4 + 12 + 16),
              body[0] == formatVersionV2,
              body[1] == kdfIDScrypt else {
            throw IdentityRecoveryError.invalidBackupFormat
        }

        let salt = Data(body[2..<18])
        let costN = readUInt32BE(body, offset: 18)
        let blockSizeR = readUInt32BE(body, offset: 22)
        let parallelizationP = readUInt32BE(body, offset: 26)
        let parameters = ScryptParameters(
            costN: costN,
            blockSizeR: blockSizeR,
            parallelizationP: parallelizationP
        )
        guard parameters.isValidForBackup else {
            throw IdentityRecoveryError.invalidBackupFormat
        }

        let combined = Data(body[30...])
        let key = try deriveKeyV2(passphrase: passphrase, salt: salt, parameters: parameters)
        let aad = buildAADV2(salt: salt, parameters: parameters)
        return try decryptAndValidatePayload(combined: combined, key: key, aad: aad)
    }

    private static func openV1(
        bodyString: String,
        passphrase: String
    ) throws -> IdentityBackupPayload {
        guard let body = Base64URLCoding.decode(bodyString),
              body.count > (1 + 16 + 4 + 12 + 16),
              body[0] == formatVersionV1 else {
            throw IdentityRecoveryError.invalidBackupFormat
        }

        let salt = Data(body[1..<17])
        let iterations = readUInt32BE(body, offset: 17)
        guard iterations >= minIterations, iterations <= maxIterations else {
            throw IdentityRecoveryError.invalidBackupFormat
        }

        let combined = Data(body[21...])
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let aad = buildAAD(salt: salt, iterations: iterations)
        return try decryptAndValidatePayload(combined: combined, key: key, aad: aad)
    }

    private static func decryptAndValidatePayload(
        combined: Data,
        key: SymmetricKey,
        aad: Data
    ) throws -> IdentityBackupPayload {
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

    private static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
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
        guard let resolvedNoiseKey = keychain.getIdentityKey(forKey: noiseStaticKeyAccount),
              resolvedNoiseKey.count == 32,
              let resolvedEd25519Key = keychain.getIdentityKey(forKey: ed25519SigningKeyAccount),
              resolvedEd25519Key.count == 32,
              let nostrIdentity = try idBridge.getCurrentNostrIdentity() else {
            throw IdentityRecoveryError.missingLocalIdentity
        }

        let backedUpGroups: [BackedUpGroup] = (groupStore?.groups ?? []).compactMap { group in
            guard let symKey = groupStore?.key(forGroupID: group.groupID),
                  symKey.count == BitchatGroup.keyLength else {
                return nil
            }
            return BackedUpGroup(
                group: group,
                symmetricKey: symKey,
                locallyParticipated: groupStore?.isLocallyParticipated(groupID: group.groupID),
                inviterFingerprint: groupStore?.inviterFingerprint(forGroupID: group.groupID)
            )
        }

        let prekeysV1 = LocalPrekeyStore(keychain: keychain).exportSerialized(mintIfNeeded: true)

        return IdentityBackupPayload(
            nickname: nickname,
            noiseStaticPrivateKey: resolvedNoiseKey,
            ed25519SigningPrivateKey: resolvedEd25519Key,
            nostrPrivateKey: nostrIdentity.privateKey,
            nostrDeviceSeed: idBridge.exportDeviceSeedIfPresent(),
            favorites: Array(favorites.favorites.values),
            groups: backedUpGroups,
            prekeysV1: prekeysV1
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
        onNicknameRestored: ((String) -> Void)? = nil,
        onDidReplaceIdentity: ((Bool) -> Void)? = nil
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
            _ = keychain.deleteIdentityKey(forKey: DeviceLinkingService.linkedDevicesKey)
            _ = keychain.deleteIdentityKey(forKey: DeviceLinkingService.implicitRelinkBlockedKey)
            if providedFavorites == nil {
                DeviceLinkingService.shared.resetForPanic()
            }
        }

        favorites.importBackupRelationships(payload.favorites)

        if let groupStore {
            groupStore.restoreFromBackupBatch(
                payload.groups.map { ($0.group, $0.symmetricKey) },
                participatedGroupIDs: Set(payload.groups.filter { $0.locallyParticipated == true }.map(\.group.groupID)),
                inviterFingerprintsByGroupID: Dictionary(
                    payload.groups.compactMap { backedUp in
                        backedUp.inviterFingerprint.map { (backedUp.group.groupID, $0) }
                    },
                    uniquingKeysWith: { first, _ in first }
                )
            )
        }

        if !payload.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onNicknameRestored?(payload.nickname)
        }
        onDidReplaceIdentity?(isReplacingDifferentIdentity)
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
        if let deviceSeed = payload.nostrDeviceSeed, deviceSeed.count != 32 {
            throw IdentityRecoveryError.corruptedKeyMaterial
        }
        for backedUpGroup in payload.groups {
            guard backedUpGroup.symmetricKey.count == BitchatGroup.keyLength else {
                throw IdentityRecoveryError.corruptedKeyMaterial
            }
        }
        if let prekeysData = payload.prekeysV1,
           !LocalPrekeyStore.isValidSerialized(prekeysData) {
            throw IdentityRecoveryError.corruptedKeyMaterial
        }
    }

    private static func buildAADV2(salt: Data, parameters: ScryptParameters) -> Data {
        var costNBE = parameters.costN.bigEndian
        var blockRBE = parameters.blockSizeR.bigEndian
        var parallelPBE = parameters.parallelizationP.bigEndian
        var aad = Data("bitchat-backup-v2".utf8)
        aad.append(contentsOf: kdfNameScrypt.utf8)
        aad.append(salt)
        withUnsafeBytes(of: &costNBE) { aad.append(contentsOf: $0) }
        withUnsafeBytes(of: &blockRBE) { aad.append(contentsOf: $0) }
        withUnsafeBytes(of: &parallelPBE) { aad.append(contentsOf: $0) }
        return aad
    }

    private static func deriveKeyV2(
        passphrase: String,
        salt: Data,
        parameters: ScryptParameters
    ) throws -> SymmetricKey {
        var passwordBytes = Array(passphrase.utf8)
        let saltBytes = Array(salt)
        var derived: [UInt8] = []
        defer {
            if !passwordBytes.isEmpty {
                passwordBytes.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
                }
            }
            if !derived.isEmpty {
                derived.withUnsafeMutableBytes { raw in
                    if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
                }
            }
        }
        do {
            derived = try ScryptKDF.deriveKey(
                password: passwordBytes,
                salt: saltBytes,
                costN: parameters.costN,
                blockSizeR: parameters.blockSizeR,
                parallelizationP: parameters.parallelizationP,
                derivedKeyLength: 32,
                maxMemoryBytes: ScryptParameters.maxMemoryBytes
            )
        } catch {
            throw IdentityRecoveryError.decryptionFailed
        }
        return SymmetricKey(data: derived)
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
