//
// CashuWalletStore+Persistence.swift
// bitchat
//
// Snapshot normalization and ChaCha20-Poly1305 encrypted disk persistence
// for CashuWalletStore.
//
// This is free and unencumbered software released into the public domain.
//

import BitLogger
import BitNostrCore
import CryptoKit
import Foundation

extension CashuWalletStore {
    // MARK: - Encrypted Persistence

    private static func statusPriority(_ status: StoredProofStatus) -> Int {
        switch status {
        case .unspent: return 3
        case .pendingSend: return 2
        case .pendingClaim: return 1
        case .spent: return 0
        }
    }

    private static func canonicalizeProofIDString(_ rawID: String) -> String {
        let parts = rawID.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return rawID }
        return StoredCashuProof.makeID(
            mintURL: String(parts[0]),
            keysetID: String(parts[1]),
            secret: String(parts[2])
        )
    }

    /// Backward-compatible normalization of persisted snapshots so legacy proofs,
    /// cached keysets/fees, and claimed-input IDs stored under trailing-slash or
    /// uppercase-host mint URL variants unify cleanly on load.
    static func normalizeLoadedSnapshot(_ raw: Snapshot) -> Snapshot {
        var dedupedProofs: [StoredCashuProof] = []
        var indexBySecretKey: [String: Int] = [:]
        for entry in raw.proofs {
            let secretKey = "\(entry.mintURL)|\(entry.proof.secret)"
            if let existingIdx = indexBySecretKey[secretKey] {
                if statusPriority(entry.status) > statusPriority(dedupedProofs[existingIdx].status) {
                    dedupedProofs[existingIdx] = entry
                }
            } else {
                indexBySecretKey[secretKey] = dedupedProofs.count
                dedupedProofs.append(entry)
            }
        }

        var normalizedKeysets: [String: [String: [Int: String]]] = [:]
        for (rawMint, ksMap) in raw.cachedKeysets {
            let canon = CashuProtocol.canonicalMintURL(rawMint)
            for (ksID, denomMap) in ksMap {
                normalizedKeysets[canon, default: [:]][ksID, default: [:]].merge(denomMap) { _, new in new }
            }
        }

        var normalizedUnits: [String: [String: String]] = [:]
        for (rawMint, unitMap) in raw.cachedKeysetUnits {
            let canon = CashuProtocol.canonicalMintURL(rawMint)
            for (ksID, rawUnit) in unitMap {
                if let normalizedUnit = rawUnit.trimmedOrNilIfEmpty?.lowercased() {
                    normalizedUnits[canon, default: [:]][ksID] = normalizedUnit
                }
            }
        }

        var normalizedFees: [String: [String: Int]] = [:]
        for (rawMint, feeMap) in raw.cachedKeysetFees {
            let canon = CashuProtocol.canonicalMintURL(rawMint)
            for (ksID, fee) in feeMap {
                normalizedFees[canon, default: [:]][ksID] = min(CashuKeysetInfo.maxInputFeePPK, max(0, fee))
            }
        }

        var seenClaimed = Set<String>()
        var normalizedClaimedIDs: [String] = []
        normalizedClaimedIDs.reserveCapacity(raw.claimedInputProofIDs.count)
        for id in raw.claimedInputProofIDs {
            let canonID = canonicalizeProofIDString(id)
            if seenClaimed.insert(canonID).inserted {
                normalizedClaimedIDs.append(canonID)
            }
        }

        var seenFingerprints = Set<String>()
        let claimedFingerprints = raw.claimedInputFingerprints.filter { seenFingerprints.insert($0).inserted }

        var seenTrustedMints = Set<String>()
        var normalizedTrustedMints: [String] = []
        normalizedTrustedMints.reserveCapacity(raw.trustedMintURLs.count)
        for rawMint in raw.trustedMintURLs {
            let canon = CashuProtocol.canonicalMintURL(rawMint)
            if !canon.isEmpty, seenTrustedMints.insert(canon).inserted {
                normalizedTrustedMints.append(canon)
            }
        }

        return Snapshot(
            version: raw.version,
            proofs: dedupedProofs,
            cachedKeysets: normalizedKeysets,
            cachedKeysetUnits: normalizedUnits,
            cachedKeysetFees: normalizedFees,
            transactions: raw.transactions,
            pendingSwaps: raw.pendingSwaps,
            claimedInputProofIDs: normalizedClaimedIDs,
            claimedInputFingerprints: claimedFingerprints,
            trustedMintURLs: normalizedTrustedMints
        )
    }

    func loadFromDisk() {
        if encryptionKey == nil {
            let readResult = keychain.getIdentityKeyWithResult(forKey: Self.keyAccount)
            switch readResult {
            case .success(var keyData) where keyData.count == 32:
                defer { CashuProtocol.zeroize(&keyData) }
                encryptionKey = SymmetricKey(data: keyData)
            case .itemNotFound:
                // Lazy key creation on first write
                encryptionKey = nil
                loadUnavailable = false
                canRetryProtectedLoad = false
                return
            case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                loadUnavailable = true
                canRetryProtectedLoad = true
                return
            default:
                loadUnavailable = true
                canRetryProtectedLoad = false
                return
            }
        }

        guard let key = encryptionKey,
              let fileURL = fileStore.fileURL else {
            loadUnavailable = false
            canRetryProtectedLoad = false
            return
        }
        let sealedData: Data
        do {
            sealedData = try readData(fileURL)
        } catch {
            if AppSupportFileStore.isMissingFileError(error) {
                loadUnavailable = false
                canRetryProtectedLoad = false
            } else {
                // Fail closed while unreadable (e.g. locked-screen `.completeFileProtection` EPERM)
                // and mark retryable so unlock notifications / foreground access reload cleanly.
                loadUnavailable = true
                canRetryProtectedLoad = true
                SecureLogger.error("CashuWalletStore: failed to read wallet snapshot: \(error)", category: .session)
            }
            return
        }
        guard !sealedData.isEmpty else {
            loadUnavailable = false
            canRetryProtectedLoad = false
            return
        }
        do {
            let rawSnapshot = try SealedEnvelopeCodec.openJSON(
                Snapshot.self,
                from: sealedData,
                using: key,
                aad: Self.walletSnapshotAAD,
                fallbackToEmptyAAD: true
            )
            let snapshot = Self.normalizeLoadedSnapshot(rawSnapshot)
            let persistMetadata = shouldPersistTransactionMetadata()
            self.proofs = snapshot.proofs
            self.cachedKeysets = snapshot.cachedKeysets
            self.cachedKeysetUnits = snapshot.cachedKeysetUnits
            self.cachedKeysetFees = snapshot.cachedKeysetFees
            self.transactions = persistMetadata ? snapshot.transactions : []
            self.pendingSwaps = snapshot.pendingSwaps
            self.claimedInputProofIDs = snapshot.claimedInputProofIDs
            self.claimedInputFingerprints = snapshot.claimedInputFingerprints
            self.trustedMintURLs = Set(snapshot.trustedMintURLs)
            self.loadUnavailable = false
            self.canRetryProtectedLoad = false
            if !persistMetadata && !snapshot.transactions.isEmpty {
                _ = persistToDisk(forceOmitTransactions: true)
            }
        } catch {
            loadUnavailable = true
            canRetryProtectedLoad = false
            SecureLogger.error("CashuWalletStore: failed to decrypt wallet snapshot: \(error)", category: .session)
        }
    }

    func ensureEncryptionKey() -> SymmetricKey? {
        if let encryptionKey { return encryptionKey }
        guard !loadUnavailable else { return nil }
        let key = SymmetricKey(size: .bits256)
        var keyData = key.withUnsafeBytes { Data($0) }
        defer { CashuProtocol.zeroize(&keyData) }
        guard keychain.saveIdentityKey(keyData, forKey: Self.keyAccount) else {
            return nil
        }
        self.encryptionKey = key
        return key
    }

    @discardableResult
    func persistToDisk(forceOmitTransactions: Bool = false) -> Bool {
        guard !loadUnavailable, let key = ensureEncryptionKey() else { return false }
        let persistedTransactions = (!forceOmitTransactions && shouldPersistTransactionMetadata()) ? transactions : []
        let snapshot = Snapshot(
            proofs: proofs,
            cachedKeysets: cachedKeysets,
            cachedKeysetUnits: cachedKeysetUnits,
            cachedKeysetFees: cachedKeysetFees,
            transactions: persistedTransactions,
            pendingSwaps: pendingSwaps,
            claimedInputProofIDs: claimedInputProofIDs,
            claimedInputFingerprints: claimedInputFingerprints,
            trustedMintURLs: trustedMintURLs.sorted()
        )
        do {
            let sealed = try SealedEnvelopeCodec.sealJSON(snapshot, using: key, aad: Self.walletSnapshotAAD)
            try fileStore.writeRaw(sealed)
            return true
        } catch {
            SecureLogger.error("CashuWalletStore: failed to persist encrypted wallet: \(error)", category: .session)
            return false
        }
    }
}
