import BitFoundation
import BitLogger
import BitSecp256k1
import CryptoKit
import Foundation
import Security

extension CashuWalletStore {
    // MARK: - Internal Swap Pipeline & Recovery

    /// Attempts to swap a set of `.pendingClaim` entries into fresh `.unspent` proofs.
    /// Returns `true` if the swap succeeded or hit a transient/non-definitive error
    /// (meaning individual fallback would not help); returns `false` on a definitive
    /// mint rejection so a multi-entry batch can be split and isolated per entry.
    func swapPendingClaimEntries(
        _ entries: [StoredCashuProof],
        mintURL: String,
        unit: String,
        generation gen: UInt64,
        quarantineOnDefinitiveRejection: Bool = false
    ) async -> Bool {
        let inputProofs = entries.map(\.proof)
        guard let total = Self.checkedSum(inputProofs.map(\.amount)) else {
            lastSyncError = "Pending proof amounts exceed maximum representable balance."
            return true
        }
        let uniqueClaimTxIDs = Set(entries.compactMap(\.claimTransactionID))
        let singleClaimTxID = (uniqueClaimTxIDs.count == 1 && entries.allSatisfy { $0.claimTransactionID != nil })
            ? uniqueClaimTxIDs.first
            : nil
        do {
            let swapped = try await swapProofsWithMint(
                mintURL: mintURL,
                unit: unit,
                inputProofs: inputProofs,
                generation: gen,
                origin: .claim,
                claimTransactionID: singleClaimTxID
            ) { fee in
                guard total > fee else {
                    throw CashuWalletError.mintSwapFailed(
                        "Pending proofs (\(total) \(unit)) do not cover mint fee (\(fee) \(unit))."
                    )
                }
                return CashuProtocol.splitAmountToDenominations(total - fee)
            }
            guard wipeGeneration == gen else { return true }
            let consumedIDs = Set(entries.map(\.id))
            proofs.removeAll { consumedIDs.contains($0.id) }
            recordClaimedInputProofs(inputProofs, mintURL: mintURL)
            proofs.append(contentsOf: swapped.map {
                StoredCashuProof(
                    mintURL: mintURL,
                    unit: unit,
                    proof: $0,
                    status: .unspent,
                    dleqVerifiedOffline: $0.dleq != nil,
                    addedAt: now(),
                    sentTokenID: nil
                )
            })
            recordSettledClaimAmounts(
                forEntries: entries,
                swappedAmount: Self.saturatingSum(swapped.map(\.amount))
            )
            reconcileOfflineClaimTransactions(
                forEntries: entries,
                mintURL: mintURL,
                unit: unit,
                succeeded: true
            )
            if !persistToDisk() {
                SecureLogger.warning("CashuWallet: failed to persist settled pending claim swap", category: .session)
            }
            return true
        } catch let error as CashuMintError where isDefinitiveRejection(error) {
            guard wipeGeneration == gen else { return true }
            lastSyncError = error.localizedDescription
            if quarantineOnDefinitiveRejection {
                // Only transition a `.pendingClaim` proof to `.spent` when NUT-07
                // `/v1/checkstate` confirms it is actually `SPENT` at the mint;
                // non-spent swap rejections (e.g. HTTP 422 short keyset IDs, fee/keyset
                // rotation races, or `.invalidMintURL`) must keep unspent ecash claimable.
                let spentIDs = await confirmedSpentEntryIDs(entries, mintURL: mintURL, generation: gen)
                guard wipeGeneration == gen else { return true }
                if !spentIDs.isEmpty {
                    let activeLockedIDs = pendingSwapInputIDs.union(inFlightClaimProofIDs)
                    var quarantinedEntries: [StoredCashuProof] = []
                    for i in proofs.indices
                        where spentIDs.contains(proofs[i].id)
                            && proofs[i].status == .pendingClaim
                            && !activeLockedIDs.contains(proofs[i].id) {
                        quarantinedEntries.append(proofs[i])
                        proofs[i].status = .spent
                    }
                    if !quarantinedEntries.isEmpty {
                        reconcileOfflineClaimTransactions(
                            forEntries: quarantinedEntries,
                            mintURL: mintURL,
                            unit: unit,
                            succeeded: false
                        )
                        if !persistToDisk() {
                            SecureLogger.warning("CashuWallet: failed to persist quarantined pending claim", category: .session)
                        }
                    }
                }
            }
            return false
        } catch {
            guard wipeGeneration == gen else { return true }
            lastSyncError = error.localizedDescription
            return true
        }
    }

    func isIntentActive(_ intent: PendingSwapIntent) -> Bool {
        if activeSwapIntentIDs.contains(intent.id) {
            return true
        }
        let activeIDs = reservedProofIDs.union(inFlightClaimProofIDs)
        return intent.inputProofs.contains {
            activeIDs.contains(StoredCashuProof.makeID(mintURL: intent.mintURL, keysetID: $0.id, secret: $0.secret))
        }
    }

    private func addSettledClaimAmount(_ amount: Int, toTxID txID: String) {
        guard amount > 0,
              let idx = transactions.firstIndex(where: { $0.id == txID && $0.state == .pendingOffline }) else {
            return
        }
        transactions[idx].settledClaimAmount = Self.saturatingAdd(transactions[idx].settledClaimAmount ?? 0, amount)
    }

    /// Notes how much of each claim has settled, for the case where the claim later fails
    /// in part and the settled part gets its own history entry. A batch with one claim
    /// records what the swap returned, net of the mint fee. A batch with several claims
    /// records face value: the fee is one rounded-up figure for the whole batch and has
    /// no exact share per claim.
    private func recordSettledClaimAmounts(forEntries entries: [StoredCashuProof], swappedAmount: Int) {
        let taggedEntries = entries.filter { $0.claimTransactionID != nil }
        guard !taggedEntries.isEmpty else { return }
        let groupedByTxID = Dictionary(grouping: taggedEntries) { $0.claimTransactionID ?? "" }
        if groupedByTxID.count == 1, taggedEntries.count == entries.count, let txID = groupedByTxID.keys.first {
            addSettledClaimAmount(swappedAmount, toTxID: txID)
            return
        }
        for (txID, txEntries) in groupedByTxID {
            let entryAmount = Self.saturatingSum(txEntries.map(\.proof.amount))
            addSettledClaimAmount(entryAmount, toTxID: txID)
        }
    }

    /// Updates `.pendingOffline` transaction states strictly for the affected offline
    /// claim transactions (matching `claimTransactionID` when present, or falling back
    /// to `(mintURL, unit)` for legacy untagged entries only when no `.pendingClaim`
    /// proofs or claim swap intents remain for that mint and unit).
    func reconcileOfflineClaimTransactions(
        forEntries entries: [StoredCashuProof],
        extraTxIDs: Set<String> = [],
        includeLegacyFallback: Bool? = nil,
        mintURL rawMintURL: String,
        unit: String,
        succeeded: Bool
    ) {
        let mintURL = CashuProtocol.canonicalMintURL(rawMintURL)
        let targetState: CashuWalletTransaction.State = succeeded ? .confirmed : .failed
        let claimedSet = Set(claimedInputProofIDs)
        let taggedTxIDs = Set(entries.compactMap(\.claimTransactionID)).union(extraTxIDs)
        for txID in taggedTxIDs {
            guard !hasPendingClaimWork(forTxID: txID) else {
                continue
            }
            guard let idx = transactions.firstIndex(where: { $0.id == txID && $0.state == .pendingOffline }) else {
                continue
            }
            let hasFailedProof = proofs.contains {
                $0.claimTransactionID == txID && $0.status == .spent && !claimedSet.contains($0.id)
            }
            if succeeded && !hasFailedProof {
                transactions[idx].state = .confirmed
            } else {
                let original = transactions[idx]
                transactions[idx].state = .failed
                if let settled = original.settledClaimAmount, settled > 0 {
                    recordTransaction(
                        CashuWalletTransaction(
                            id: UUID().uuidString,
                            direction: .received,
                            amount: settled,
                            unit: original.unit,
                            mintURL: original.mintURL,
                            memo: original.memo,
                            peerNickname: original.peerNickname,
                            tokenString: nil,
                            timestamp: now(),
                            state: .confirmed
                        )
                    )
                }
            }
        }

        let hasUntaggedEntries = includeLegacyFallback ?? (entries.isEmpty || entries.contains { $0.claimTransactionID == nil })
        guard hasUntaggedEntries else { return }
        guard !hasLegacyPendingClaimWork(mintURL: mintURL, unit: unit) else { return }
        let allTaggedProofTxIDs = Set(proofs.compactMap(\.claimTransactionID))
        for i in transactions.indices
            where transactions[i].mintURL == mintURL
                && transactions[i].unit == unit
                && transactions[i].state == .pendingOffline
                && !allTaggedProofTxIDs.contains(transactions[i].id)
                && !hasPendingClaimWork(forTxID: transactions[i].id) {
            transactions[i].state = targetState
        }
    }

    private func isClaimOriginIntent(_ intent: PendingSwapIntent) -> Bool {
        if let origin = intent.origin {
            return origin == .claim
        }
        let canonicalMint = CashuProtocol.canonicalMintURL(intent.mintURL)
        let claimedSet = Set(claimedInputProofIDs)
        return intent.inputProofs.contains { p in
            let pid = StoredCashuProof.makeID(mintURL: canonicalMint, keysetID: p.id, secret: p.secret)
            guard let existing = proofs.first(where: { $0.id == pid }) else {
                return !claimedSet.contains(pid)
            }
            return existing.status == .pendingClaim
        }
    }

    private func claimTransactionIDs(for intent: PendingSwapIntent) -> Set<String> {
        var ids = Set<String>()
        if let explicit = intent.claimTransactionID {
            ids.insert(explicit)
        }
        let canonicalMint = CashuProtocol.canonicalMintURL(intent.mintURL)
        let inputIDs = Set(intent.inputProofs.map {
            StoredCashuProof.makeID(mintURL: canonicalMint, keysetID: $0.id, secret: $0.secret)
        })
        for entry in proofs where inputIDs.contains(entry.id) {
            if let claimTxID = entry.claimTransactionID {
                ids.insert(claimTxID)
            }
        }
        return ids
    }

    private func hasPendingClaimWork(forTxID txID: String) -> Bool {
        if proofs.contains(where: { $0.status == .pendingClaim && $0.claimTransactionID == txID }) {
            return true
        }
        return pendingSwaps.contains { intent in
            isClaimOriginIntent(intent) && claimTransactionIDs(for: intent).contains(txID)
        }
    }

    private func hasLegacyPendingClaimWork(mintURL: String, unit: String) -> Bool {
        let canonicalMint = CashuProtocol.canonicalMintURL(mintURL)
        if proofs.contains(where: {
            $0.mintURL == canonicalMint && $0.unit == unit && $0.status == .pendingClaim && $0.claimTransactionID == nil
        }) {
            return true
        }
        return pendingSwaps.contains { intent in
            CashuProtocol.canonicalMintURL(intent.mintURL) == canonicalMint
                && intent.unit == unit
                && isClaimOriginIntent(intent)
                && claimTransactionIDs(for: intent).isEmpty
        }
    }

    func hasPendingReclaimWork(forTxID txID: String) -> Bool {
        let txProofIDs = Set(proofs.filter { $0.sentTokenID == txID }.map(\.id))
        let activeIDs = reservedProofIDs.union(inFlightClaimProofIDs)
        if !txProofIDs.isDisjoint(with: activeIDs) {
            return true
        }
        return pendingSwaps.contains { intent in
            if intent.reclaimTransactionID == txID {
                return true
            }
            let canonicalMint = CashuProtocol.canonicalMintURL(intent.mintURL)
            return intent.inputProofs.contains { p in
                txProofIDs.contains(StoredCashuProof.makeID(mintURL: canonicalMint, keysetID: p.id, secret: p.secret))
            }
        }
    }

    /// `claimToken` records a claim's transaction only after its swap returns or throws,
    /// so a process that dies mid-swap leaves an intent whose `claimTransactionID` names
    /// no transaction. Writes the `.pendingOffline` row that claim would have recorded,
    /// so recovery settles or fails it like any other pending claim. The token's memo
    /// and sender are not on the intent and stay empty.
    private func restoreMissingClaimTransaction(for intent: PendingSwapIntent) -> Bool {
        guard intent.origin == .claim,
              let txID = intent.claimTransactionID,
              !transactions.contains(where: { $0.id == txID }) else {
            return false
        }
        let amount = intent.inputProofs.reduce(0) { $0 + $1.amount }
        guard amount > 0 else { return false }
        recordTransaction(
            CashuWalletTransaction(
                id: txID,
                direction: .received,
                amount: amount,
                unit: intent.unit,
                mintURL: intent.mintURL,
                memo: nil,
                peerNickname: nil,
                tokenString: nil,
                timestamp: intent.createdAt,
                state: .pendingOffline
            )
        )
        return true
    }

    private static func hasCompleteValidKeys(
        _ keyMap: [Int: String],
        for requiredDenominations: Set<Int>
    ) -> Bool {
        guard !requiredDenominations.isEmpty else { return !keyMap.isEmpty }
        return requiredDenominations.allSatisfy { denom in
            guard let pubHex = keyMap[denom],
                  let pubData = Data(hexString: pubHex),
                  BitSecp256k1.isValidCompressedPublicKey(pubData) else {
                return false
            }
            return true
        }
    }

    static func mergedValidKeys(
        existing: [Int: String]?,
        fetched: [Int: String]
    ) -> [Int: String]? {
        var merged = existing ?? [:]
        for (amount, pubHex) in fetched {
            if let pubData = Data(hexString: pubHex),
               BitSecp256k1.isValidCompressedPublicKey(pubData) {
                let normalized = pubHex.lowercased()
                if let prior = merged[amount], prior != normalized {
                    return nil
                }
                merged[amount] = normalized
            }
        }
        return merged
    }

    private func unlockUnspentInputs(
        _ unspentInputs: [CashuProof],
        canonicalMint: String,
        intent: PendingSwapIntent,
        isClaim: Bool,
        claimedSet: Set<String>,
        indexByID: inout [String: Int]
    ) {
        let canRestoreUntracked = isClaim || intent.origin == nil
        for p in unspentInputs {
            let pid = StoredCashuProof.makeID(mintURL: canonicalMint, keysetID: p.id, secret: p.secret)
            if let idx = indexByID[pid] {
                if proofs[idx].status == .spent {
                    if proofs[idx].sentTokenID != nil {
                        proofs[idx].status = .pendingSend
                    } else if proofs[idx].claimTransactionID != nil {
                        proofs[idx].status = .pendingClaim
                    } else {
                        proofs[idx].status = .unspent
                    }
                }
            } else if canRestoreUntracked && !claimedSet.contains(pid) {
                indexByID[pid] = proofs.count
                proofs.append(StoredCashuProof(
                    mintURL: canonicalMint,
                    unit: intent.unit,
                    proof: p,
                    status: .pendingClaim,
                    dleqVerifiedOffline: false,
                    addedAt: now(),
                    sentTokenID: nil,
                    claimTransactionID: intent.claimTransactionID
                ))
            }
        }
    }

    /// After an attempt, an intent that is still pending waits 1, 2, 4… minutes (up to a
    /// day) before the next one; a resolved intent drops its backoff.
    func noteSwapRecoveryAttempt(intentID: String, generation gen: UInt64) {
        guard wipeGeneration == gen else { return }
        guard pendingSwaps.contains(where: { $0.id == intentID }) else {
            swapRecoveryBackoff[intentID] = nil
            return
        }
        let attempts = (swapRecoveryBackoff[intentID]?.attempts ?? 0) + 1
        let delay = min(Self.swapRecoveryMaxDelay, Self.swapRecoveryBaseDelay * pow(2, Double(min(attempts - 1, 20))))
        swapRecoveryBackoff[intentID] = (attempts, now().addingTimeInterval(delay))
    }

    func recoverPendingSwaps(generation gen: UInt64, respectingBackoff: Bool = false) async {
        let intents = pendingSwaps
        for intent in intents {
            guard wipeGeneration == gen else { return }
            guard !isIntentActive(intent) else { continue }
            if restoreMissingClaimTransaction(for: intent), !persistToDisk() {
                SecureLogger.warning("CashuWallet: failed to persist restored claim transaction", category: .session)
            }
            if respectingBackoff, let backoff = swapRecoveryBackoff[intent.id], now() < backoff.nextAttemptAt {
                continue
            }
            defer { noteSwapRecoveryAttempt(intentID: intent.id, generation: gen) }
            do {
                let canonicalMint = CashuProtocol.canonicalMintURL(intent.mintURL)

                // 1. Try NUT-09 /v1/restore before fetching keyset keys so uncommitted intents
                // on retired or unreachable keysets still fall through to NUT-07 /v1/checkstate.
                // Distinguish `restoreConfirmedEmpty` (`true` ONLY when `/v1/restore` returned HTTP 200
                // with an empty `signatures` list, meaning a NUT-09 mint authoritatively confirmed it
                // never signed our blinded outputs) from `restoreUnavailable` (HTTP 404, 501, or any
                // transient error where discarding `PendingSwapIntent` on `.spent` inputs would destroy
                // the blinded output secrets needed to recover funds once `/v1/restore` is healthy).
                let outputs = intent.drafts.map(\.blindedMessage)
                let restoredPairs: [(CashuBlindedMessage, CashuBlindSignature)]
                let restoreConfirmedEmpty: Bool
                var restoreFailure: Error?
                do {
                    restoredPairs = try await mintClient.restore(mintURL: canonicalMint, outputs: outputs)
                    restoreConfirmedEmpty = restoredPairs.isEmpty
                } catch {
                    restoredPairs = []
                    restoreConfirmedEmpty = false
                    restoreFailure = error
                }
                guard wipeGeneration == gen else { return }
                guard !isIntentActive(intent), pendingSwaps.contains(where: { $0.id == intent.id }) else {
                    continue
                }

                if !restoredPairs.isEmpty {
                    let neededAmounts = Set(intent.drafts.map(\.amount))
                    let keys: [Int: String]
                    if let cached = cachedKeysets[canonicalMint]?[intent.keysetID],
                       Self.hasCompleteValidKeys(cached, for: neededAmounts) {
                        keys = cached
                    } else {
                        let fetched = try await mintClient.fetchKeys(mintURL: canonicalMint, keysetID: intent.keysetID)
                        guard wipeGeneration == gen else { return }
                        guard let merged = Self.mergedValidKeys(
                            existing: cachedKeysets[canonicalMint]?[intent.keysetID],
                            fetched: fetched
                        ) else {
                            throw CashuMintError.invalidResponse
                        }
                        if !merged.isEmpty {
                            cachedKeysets[canonicalMint, default: [:]][intent.keysetID] = merged
                        }
                        guard Self.hasCompleteValidKeys(merged, for: neededAmounts) else {
                            throw CashuMintError.invalidResponse
                        }
                        keys = merged
                        guard !isIntentActive(intent), pendingSwaps.contains(where: { $0.id == intent.id }) else {
                            continue
                        }
                    }

                    let sigByB = Dictionary(
                        restoredPairs.map { ($0.0.B_.lowercased(), $0.1) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    let intentDrafts = intent.drafts
                    let keysSnapshot = keys
                    let recovered: [CashuProof] = await Task.detached(priority: .userInitiated) {
                        var out: [CashuProof] = []
                        out.reserveCapacity(intentDrafts.count)
                        for draft in intentDrafts {
                            guard let sig = sigByB[draft.blindedMessageB_.lowercased()],
                                  var blindingFactor = Data(hexString: draft.blindingFactorHex) else {
                                continue
                            }
                            defer { CashuProtocol.zeroize(&blindingFactor) }
                            guard let candidate = try? CashuWalletStore.unblindVerifiedProof(
                                signature: sig,
                                expectedAmount: draft.amount,
                                expectedKeysetID: draft.keysetID,
                                secret: draft.secret,
                                blindingFactor: blindingFactor,
                                keys: keysSnapshot
                            ) else {
                                continue
                            }
                            out.append(candidate)
                        }
                        return out
                    }.value
                    guard wipeGeneration == gen else { return }
                    guard !isIntentActive(intent), pendingSwaps.contains(where: { $0.id == intent.id }) else {
                        continue
                    }

                    if recovered.count == intent.drafts.count {
                        let isClaim = isClaimOriginIntent(intent)
                        let inputIDs = Set(intent.inputProofs.map {
                            StoredCashuProof.makeID(mintURL: canonicalMint, keysetID: $0.id, secret: $0.secret)
                        })
                        let matchedInputs = proofs.filter { inputIDs.contains($0.id) }
                        var settledClaimTxIDs = Set<String>()
                        var hasLegacyClaimInput = false
                        if let explicitClaimTxID = intent.claimTransactionID {
                            settledClaimTxIDs.insert(explicitClaimTxID)
                        }
                        var reclaimTxIDs = Set<String>()
                        if let explicitReclaimTxID = intent.reclaimTransactionID {
                            reclaimTxIDs.insert(explicitReclaimTxID)
                        }
                        for i in proofs.indices where inputIDs.contains(proofs[i].id) {
                            if let claimTxID = proofs[i].claimTransactionID {
                                settledClaimTxIDs.insert(claimTxID)
                            } else if proofs[i].status == .pendingClaim {
                                hasLegacyClaimInput = true
                            }
                            if let sentTxID = proofs[i].sentTokenID {
                                reclaimTxIDs.insert(sentTxID)
                            }
                            proofs[i].status = .spent
                        }
                        if intent.origin == nil && isClaim && settledClaimTxIDs.isEmpty {
                            hasLegacyClaimInput = true
                        }
                        recordClaimedInputProofs(intent.inputProofs, mintURL: canonicalMint)
                        var existingIDs = Set(proofs.map(\.id))
                        for p in recovered {
                            let pid = StoredCashuProof.makeID(mintURL: canonicalMint, keysetID: p.id, secret: p.secret)
                            if existingIDs.insert(pid).inserted {
                                proofs.append(StoredCashuProof(
                                    mintURL: canonicalMint,
                                    unit: intent.unit,
                                    proof: p,
                                    status: .unspent,
                                    dleqVerifiedOffline: p.dleq != nil,
                                    addedAt: now(),
                                    sentTokenID: nil
                                ))
                            }
                        }
                        pendingSwaps.removeAll { $0.id == intent.id }

                        for txID in reclaimTxIDs {
                            let hasRemainingPendingSend = proofs.contains {
                                $0.sentTokenID == txID && $0.status == .pendingSend
                            }
                            if !hasRemainingPendingSend,
                               let txIdx = transactions.firstIndex(where: { $0.id == txID }) {
                                transactions[txIdx].state = .failed
                            }
                        }
                        if intent.origin == .reclaim || (intent.origin == nil && !reclaimTxIDs.isEmpty && !isClaim) {
                            let recoveredAmount = Self.saturatingSum(recovered.map(\.amount))
                            if recoveredAmount > 0 {
                                recordTransaction(
                                    CashuWalletTransaction(
                                        id: UUID().uuidString,
                                        direction: .reclaimed,
                                        amount: recoveredAmount,
                                        unit: intent.unit,
                                        mintURL: canonicalMint,
                                        memo: nil,
                                        peerNickname: nil,
                                        tokenString: nil,
                                        timestamp: now(),
                                        state: .confirmed
                                    )
                                )
                            }
                        } else if isClaim || !settledClaimTxIDs.isEmpty || hasLegacyClaimInput {
                            let recoveredAmount = Self.saturatingSum(recovered.map(\.amount))
                            if let explicitClaimTxID = intent.claimTransactionID,
                               settledClaimTxIDs == [explicitClaimTxID] {
                                addSettledClaimAmount(recoveredAmount, toTxID: explicitClaimTxID)
                            } else {
                                recordSettledClaimAmounts(forEntries: matchedInputs, swappedAmount: recoveredAmount)
                            }
                            reconcileOfflineClaimTransactions(
                                forEntries: matchedInputs,
                                extraTxIDs: settledClaimTxIDs,
                                includeLegacyFallback: hasLegacyClaimInput,
                                mintURL: canonicalMint,
                                unit: intent.unit,
                                succeeded: true
                            )
                        }
                        if !persistToDisk() {
                            SecureLogger.warning("CashuWallet: failed to persist NUT-09 recovered swap", category: .session)
                        }
                    }
                    // If the mint returned partial/unverifiable signatures for our outputs, do not
                    // fall through to marking inputs spent without outputs; retry on next sync.
                    continue
                }

                // 2. `/v1/restore` returned `[]` (confirmed empty) or failed (`restoreConfirmedEmpty == false`):
                // inspect input proof states via NUT-07 `/v1/checkstate`.
                let inputSecrets = intent.inputProofs.map(\.secret)
                let (yBySecret, ys): ([String: String], [String]) = await Task.detached(priority: .userInitiated) {
                    var map: [String: String] = [:]
                    var list: [String] = []
                    map.reserveCapacity(inputSecrets.count)
                    list.reserveCapacity(inputSecrets.count)
                    for secret in inputSecrets {
                        guard let yHex = try? CashuProtocol.secretPointY(for: secret).hexEncodedString().lowercased() else {
                            continue
                        }
                        map[secret] = yHex
                        list.append(yHex)
                    }
                    return (map, list)
                }.value
                guard wipeGeneration == gen else { return }
                guard !isIntentActive(intent), pendingSwaps.contains(where: { $0.id == intent.id }) else {
                    continue
                }
                guard yBySecret.count == intent.inputProofs.count, !ys.isEmpty else {
                    if let restoreFailure {
                        lastSyncError = restoreFailure.localizedDescription
                    }
                    continue
                }
                let rawStates = try await mintClient.checkStates(mintURL: canonicalMint, ys: ys)
                guard wipeGeneration == gen else { return }
                guard !isIntentActive(intent), pendingSwaps.contains(where: { $0.id == intent.id }) else {
                    continue
                }

                let states = CashuMintClient.normalizeCheckStates(rawStates)

                // Keep the intent for retry on next sync if any input is still `.pending` (or missing).
                let hasPendingOrMissing = intent.inputProofs.contains { input in
                    guard let yHex = yBySecret[input.secret], let state = states[yHex] else {
                        return true
                    }
                    return state == .pending
                }
                if hasPendingOrMissing {
                    if let restoreFailure {
                        lastSyncError = restoreFailure.localizedDescription
                    }
                    continue
                }

                let spentInputs = intent.inputProofs.filter { input in
                    guard let yHex = yBySecret[input.secret] else { return false }
                    return states[yHex] == .spent
                }
                let unspentInputs = intent.inputProofs.filter { input in
                    guard let yHex = yBySecret[input.secret] else { return false }
                    return states[yHex] == .unspent
                }

                let isClaim = isClaimOriginIntent(intent)
                let claimedSet = Set(claimedInputProofIDs)

                if spentInputs.isEmpty {
                    // Every input is `.unspent` (and none `.pending`): the mint definitely never
                    // executed this swap (safe even when `/v1/restore` was unavailable). Unlock
                    // inputs, restore untracked claim inputs as `.pendingClaim`, and remove intent.
                    var indexByID = Dictionary(
                        uniqueKeysWithValues: proofs.enumerated().map { ($0.element.id, $0.offset) }
                    )
                    unlockUnspentInputs(
                        intent.inputProofs,
                        canonicalMint: canonicalMint,
                        intent: intent,
                        isClaim: isClaim,
                        claimedSet: claimedSet,
                        indexByID: &indexByID
                    )
                    pendingSwaps.removeAll { $0.id == intent.id }
                    persistToDisk()
                } else if !restoreConfirmedEmpty {
                    // `/v1/restore` was unavailable (e.g. HTTP 404, 501, 5xx, or transient error)
                    // while at least one input is `.spent`! Do NOT discard `PendingSwapIntent`'s
                    // recovery outputs (`drafts`, `mintURL`, `keysetID`, `spentInputs`) so a later
                    // healthy `/v1/restore` recovers the user's funds.
                    // If co-batched genuinely `.unspent` inputs were present alongside `.spent` inputs,
                    // unlock ONLY those `.unspent` inputs while retaining `spentInputs` and ALL `drafts`.
                    if let restoreFailure {
                        lastSyncError = restoreFailure.localizedDescription
                    }
                    if !unspentInputs.isEmpty,
                       let intentIdx = pendingSwaps.firstIndex(where: { $0.id == intent.id }) {
                        var indexByID = Dictionary(
                            uniqueKeysWithValues: proofs.enumerated().map { ($0.element.id, $0.offset) }
                        )
                        unlockUnspentInputs(
                            unspentInputs,
                            canonicalMint: canonicalMint,
                            intent: intent,
                            isClaim: isClaim,
                            claimedSet: claimedSet,
                            indexByID: &indexByID
                        )
                        pendingSwaps[intentIdx] = PendingSwapIntent(
                            id: intent.id,
                            mintURL: canonicalMint,
                            unit: intent.unit,
                            keysetID: intent.keysetID,
                            inputProofs: spentInputs,
                            drafts: intent.drafts,
                            createdAt: intent.createdAt,
                            origin: intent.origin,
                            claimTransactionID: intent.claimTransactionID,
                            reclaimTransactionID: intent.reclaimTransactionID
                        )
                        if !persistToDisk() {
                            SecureLogger.warning("CashuWallet: failed to persist narrowed pending swap intent", category: .session)
                        }
                    }
                } else {
                    // `restoreConfirmedEmpty == true` (`/v1/restore` returned HTTP 200 `[]`) and at least
                    // one input is `.spent` (none `.pending`): our atomic swap did not execute at the mint
                    // because `spentInputs` were spent elsewhere.
                    // First restore/unlock any co-batched genuinely `.unspent` inputs so transaction
                    // reconciliation sees remaining unspent/pending proofs accurately.
                    var indexByID = Dictionary(
                        uniqueKeysWithValues: proofs.enumerated().map { ($0.element.id, $0.offset) }
                    )
                    unlockUnspentInputs(
                        unspentInputs,
                        canonicalMint: canonicalMint,
                        intent: intent,
                        isClaim: isClaim,
                        claimedSet: claimedSet,
                        indexByID: &indexByID
                    )

                    // Mark `.spent` input proofs as `.spent` without recording externally double-spent
                    // proofs in `claimedInputProofIDs`, and collect affected pending transactions.
                    var failedClaimEntries: [StoredCashuProof] = []
                    var touchedSentTxIDs = Set<String>()
                    if let explicitReclaimTxID = intent.reclaimTransactionID {
                        touchedSentTxIDs.insert(explicitReclaimTxID)
                    }
                    for p in spentInputs {
                        let pid = StoredCashuProof.makeID(mintURL: canonicalMint, keysetID: p.id, secret: p.secret)
                        if let idx = indexByID[pid] {
                            let previous = proofs[idx]
                            proofs[idx].status = .spent
                            if previous.status == .pendingClaim {
                                failedClaimEntries.append(previous)
                            } else if (previous.status == .pendingSend || previous.status == .spent),
                                      let txID = previous.sentTokenID {
                                touchedSentTxIDs.insert(txID)
                            }
                        } else if !claimedSet.contains(pid) {
                            let spentEntry = StoredCashuProof(
                                mintURL: canonicalMint,
                                unit: intent.unit,
                                proof: p,
                                status: .spent,
                                dleqVerifiedOffline: false,
                                addedAt: now(),
                                sentTokenID: nil,
                                claimTransactionID: intent.claimTransactionID
                            )
                            indexByID[pid] = proofs.count
                            proofs.append(spentEntry)
                            if isClaim || intent.origin == nil {
                                failedClaimEntries.append(spentEntry)
                            }
                        }
                    }

                    pendingSwaps.removeAll { $0.id == intent.id }

                    if !failedClaimEntries.isEmpty || (isClaim && intent.claimTransactionID != nil) {
                        var extraClaimTxIDs = Set<String>()
                        if isClaim, let explicitClaimTxID = intent.claimTransactionID {
                            extraClaimTxIDs.insert(explicitClaimTxID)
                        }
                        let includeLegacy = failedClaimEntries.contains { $0.claimTransactionID == nil }
                            && intent.claimTransactionID == nil
                        reconcileOfflineClaimTransactions(
                            forEntries: failedClaimEntries,
                            extraTxIDs: extraClaimTxIDs,
                            includeLegacyFallback: includeLegacy,
                            mintURL: canonicalMint,
                            unit: intent.unit,
                            succeeded: false
                        )
                    }
                    for txID in touchedSentTxIDs {
                        let hasRemainingPending = proofs.contains {
                            $0.sentTokenID == txID && $0.status == .pendingSend
                        }
                        if !hasRemainingPending,
                           !hasPendingReclaimWork(forTxID: txID),
                           let txIdx = transactions.firstIndex(where: { $0.id == txID && $0.state == .pendingRecipient }) {
                            transactions[txIdx].state = .confirmed
                        }
                    }

                    if !persistToDisk() {
                        SecureLogger.warning("CashuWallet: failed to persist resolved spent swap intent", category: .session)
                    }
                }
            } catch {
                guard wipeGeneration == gen else { return }
                lastSyncError = error.localizedDescription
            }
        }
    }

    func swapProofsWithMint(
        mintURL rawMintURL: String,
        unit: String,
        inputProofs: [CashuProof],
        generation gen: UInt64,
        origin: SwapOrigin,
        claimTransactionID: String? = nil,
        reclaimTransactionID: String? = nil,
        outputAmountsForFee: (_ inputFee: Int) throws -> [Int]
    ) async throws -> [CashuProof] {
        guard wipeGeneration == gen, !loadUnavailable else {
            throw CashuWalletError.storageUnavailable
        }
        let mintURL = CashuProtocol.canonicalMintURL(rawMintURL)
        // Synchronously reserve all selected input proofs BEFORE any network `await`
        // so concurrent `/pay` or reclaim calls cannot double-spend them while we
        // fetch keysets/keys or wait on the mint.
        let reservedIDs = inputProofs.map { StoredCashuProof.makeID(mintURL: mintURL, keysetID: $0.id, secret: $0.secret) }
        guard let inputTotal = Self.checkedSum(inputProofs.map(\.amount)) else {
            throw CashuWalletError.mintSwapFailed("Input proof amounts exceed maximum representable balance.")
        }
        guard reservedIDs.allSatisfy({ !reservedProofIDs.contains($0) }) else {
            throw CashuWalletError.insufficientBalance(
                available: spendableBalance(unit: unit, mintURL: mintURL),
                requested: inputTotal
            )
        }
        for pid in reservedIDs {
            reservedProofIDs.insert(pid)
        }
        defer {
            if wipeGeneration == gen {
                for pid in reservedIDs {
                    reservedProofIDs.remove(pid)
                }
            }
        }
        // Resolve active keyset for unit, refresh NUT-02 keyset fee schedule, and ensure pubkeys
        let keysets: [CashuKeysetInfo]
        do {
            keysets = try await mintClient.fetchKeysets(mintURL: mintURL)
        } catch let error as CashuMintError where isDefinitiveRejection(error) {
            // A 400/422 from /v1/keysets is a mint metadata error, never proof that
            // our inputs are spent — do not let callers quarantine inputs on it.
            throw CashuWalletError.mintSwapFailed(error.localizedDescription)
        }
        guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
        var feeMap = cachedKeysetFees[mintURL] ?? [:]
        for ks in keysets {
            feeMap[ks.id] = ks.inputFeePPK
        }
        cachedKeysetFees[mintURL] = feeMap

        let inputFee = Self.computeInputFee(for: inputProofs, feePPKByKeysetID: feeMap)
        let outputAmounts = try outputAmountsForFee(inputFee)
        guard !outputAmounts.isEmpty,
              outputAmounts.allSatisfy({ $0 > 0 }),
              let outputTotal = Self.checkedSum(outputAmounts) else {
            throw CashuWalletError.mintSwapFailed("Swap outputs do not match inputs minus mint fee.")
        }
        let (expectedInputTotal, sumOverflow) = outputTotal.addingReportingOverflow(inputFee)
        guard !sumOverflow, expectedInputTotal == inputTotal else {
            throw CashuWalletError.mintSwapFailed("Swap outputs do not match inputs minus mint fee.")
        }

        // Never fall back to an active keyset of a different unit (e.g. usd for sat inputs),
        // and verify active keyset ID is valid hex.
        guard let activeKeyset = keysets.first(where: {
            $0.active && $0.unit == unit && !$0.id.isEmpty && $0.id.allSatisfy(\.isHexDigit)
        }) else {
            throw CashuMintError.invalidResponse
        }
        // Verify denomination key completeness (every output denomination has a valid
        // compressed secp256k1 public key) BEFORE persisting a swap intent or calling `/v1/swap`.
        let requiredDenominations = Set(outputAmounts)
        let keys: [Int: String]
        if let cached = cachedKeysets[mintURL]?[activeKeyset.id],
           Self.hasCompleteValidKeys(cached, for: requiredDenominations) {
            keys = cached
        } else {
            let fetched: [Int: String]
            do {
                fetched = try await mintClient.fetchKeys(mintURL: mintURL, keysetID: activeKeyset.id)
            } catch let error as CashuMintError where isDefinitiveRejection(error) {
                throw CashuWalletError.mintSwapFailed(error.localizedDescription)
            }
            guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
            guard let merged = Self.mergedValidKeys(
                existing: cachedKeysets[mintURL]?[activeKeyset.id],
                fetched: fetched
            ) else {
                throw CashuMintError.invalidResponse
            }
            guard Self.hasCompleteValidKeys(merged, for: requiredDenominations) else {
                throw CashuMintError.invalidResponse
            }
            cachedKeysets[mintURL, default: [:]][activeKeyset.id] = merged
            keys = merged
        }

        // Blind outputs off-main and durably persist the swap intent BEFORE submitting
        // to the mint so lost responses or mid-swap crashes remain recoverable via NUT-09/NUT-07.
        let activeKeysetID = activeKeyset.id
        var drafts: [CashuBlindedDraft] = try await Task.detached(priority: .userInitiated) {
            var built: [CashuBlindedDraft] = []
            built.reserveCapacity(outputAmounts.count)
            for amount in outputAmounts {
                built.append(try CashuProtocol.blindMessage(amount: amount, keysetID: activeKeysetID))
            }
            return built
        }.value
        defer {
            for idx in drafts.indices {
                CashuProtocol.zeroize(&drafts[idx].blindingFactor)
            }
        }

        guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
        let intentID = UUID().uuidString
        activeSwapIntentIDs.insert(intentID)
        defer {
            if wipeGeneration == gen {
                activeSwapIntentIDs.remove(intentID)
            }
        }
        let intent = PendingSwapIntent(
            id: intentID,
            mintURL: mintURL,
            unit: unit,
            keysetID: activeKeyset.id,
            inputProofs: inputProofs,
            drafts: drafts.map {
                PendingSwapOutputDraft(
                    amount: $0.message.amount,
                    keysetID: $0.message.id,
                    secret: $0.secret,
                    blindingFactorHex: $0.blindingFactor.hexEncodedString(),
                    blindedMessageB_: $0.message.B_
                )
            },
            createdAt: now(),
            origin: origin,
            claimTransactionID: claimTransactionID,
            reclaimTransactionID: reclaimTransactionID
        )
        pendingSwaps.append(intent)
        guard persistToDisk() else {
            pendingSwaps.removeAll { $0.id == intentID }
            throw CashuWalletError.storageUnavailable
        }

        let signatures: [CashuBlindSignature]
        do {
            signatures = try await mintClient.swap(
                mintURL: mintURL,
                inputs: inputProofs,
                outputs: drafts.map(\.message)
            )
        } catch let error as CashuMintError where isDefinitiveRejection(error) {
            guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
            if case .httpError(let code) = error, code == 400 || code == 422 {
                // Unstructured HTTP 400/422 (no Cashu JSON `detail`) can come from a reverse
                // proxy after the upstream mint already committed `/v1/swap`; keep the NUT-09
                // recovery intent unless `/v1/checkstate` confirms every input is still `UNSPENT`.
                let allUnspent = try await areAllInputsConfirmedUnspent(
                    inputProofs,
                    mintURL: mintURL,
                    generation: gen
                )
                guard allUnspent else {
                    throw CashuMintError.invalidResponse
                }
            }
            pendingSwaps.removeAll { $0.id == intentID }
            persistToDisk()
            throw error
        }
        guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
        guard signatures.count == drafts.count else {
            throw CashuMintError.invalidResponse
        }

        // Unblind each signature off-main with the mint's key for that denomination
        let result = try await Self.unblindDrafts(drafts, signatures: signatures, keys: keys)
        guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
        pendingSwaps.removeAll { $0.id == intentID }
        return result
    }

    nonisolated private static func unblindDrafts(
        _ drafts: [CashuBlindedDraft],
        signatures: [CashuBlindSignature],
        keys: [Int: String]
    ) async throws -> [CashuProof] {
        try await Task.detached(priority: .userInitiated) {
            var unblinded: [CashuProof] = []
            unblinded.reserveCapacity(signatures.count)
            for (draft, sig) in zip(drafts, signatures) {
                unblinded.append(try CashuWalletStore.unblindVerifiedProof(
                    signature: sig,
                    expectedAmount: draft.message.amount,
                    expectedKeysetID: draft.message.id,
                    secret: draft.secret,
                    blindingFactor: draft.blindingFactor,
                    keys: keys
                ))
            }
            return unblinded
        }.value
    }

    nonisolated private static func unblindVerifiedProof(
        signature sig: CashuBlindSignature,
        expectedAmount: Int,
        expectedKeysetID: String,
        secret: String,
        blindingFactor: Data,
        keys: [Int: String]
    ) throws -> CashuProof {
        guard sig.amount == expectedAmount,
              sig.id == expectedKeysetID,
              let pubHex = keys[sig.amount],
              let pubData = Data(hexString: pubHex),
              let cPrime = Data(hexString: sig.C_) else {
            throw CashuMintError.invalidResponse
        }
        let cPoint = try CashuProtocol.unblindSignature(
            C_: cPrime,
            blindingFactor: blindingFactor,
            mintPublicKey: pubData
        )
        // Attach blinding factor `r` onto DLEQ if mint supplied one so recipients can verify offline (NUT-12).
        let forwardDLEQ = sig.dleq.map {
            CashuDLEQ(e: $0.e, s: $0.s, r: blindingFactor.hexEncodedString())
        }
        let proof = CashuProof(
            id: sig.id,
            amount: sig.amount,
            secret: secret,
            C: cPoint.hexEncodedString(),
            dleq: forwardDLEQ
        )
        if forwardDLEQ != nil, !CashuProtocol.verifyDLEQ(proof: proof, mintPublicKey: pubData) {
            throw CashuMintError.invalidResponse
        }
        return proof
    }

    private func confirmedSpentEntryIDs(
        _ entries: [StoredCashuProof],
        mintURL: String,
        generation gen: UInt64
    ) async -> Set<String> {
        let pairs = entries.map { (secret: $0.proof.secret, id: $0.id) }
        let yToEntryIDs: [String: [String]] = await Task.detached(priority: .userInitiated) {
            var map: [String: [String]] = [:]
            map.reserveCapacity(pairs.count)
            for pair in pairs {
                if let y = try? CashuProtocol.secretPointY(for: pair.secret) {
                    map[y.hexEncodedString().lowercased(), default: []].append(pair.id)
                }
            }
            return map
        }.value
        guard wipeGeneration == gen,
              !yToEntryIDs.isEmpty,
              let rawStates = try? await mintClient.checkStates(mintURL: mintURL, ys: Array(yToEntryIDs.keys)),
              wipeGeneration == gen else {
            return []
        }
        let states = CashuMintClient.normalizeCheckStates(rawStates)
        var spentIDs = Set<String>()
        for (yHex, state) in states where state == .spent {
            for entryID in yToEntryIDs[yHex] ?? [] {
                spentIDs.insert(entryID)
            }
        }
        return spentIDs
    }

    private func areAllInputsConfirmedUnspent(
        _ inputs: [CashuProof],
        mintURL: String,
        generation gen: UInt64
    ) async throws -> Bool {
        guard !inputs.isEmpty else { return true }
        let secrets = inputs.map(\.secret)
        let ys: [String]? = await Task.detached(priority: .userInitiated) {
            var out: [String] = []
            out.reserveCapacity(secrets.count)
            for secret in secrets {
                guard let y = try? CashuProtocol.secretPointY(for: secret) else {
                    return nil
                }
                out.append(y.hexEncodedString().lowercased())
            }
            return out
        }.value
        guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
        guard let ys else { return false }
        let rawStates: [String: CashuProofState]
        do {
            rawStates = try await mintClient.checkStates(mintURL: mintURL, ys: ys)
        } catch {
            guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
            return false
        }
        guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
        let normalized = CashuMintClient.normalizeCheckStates(rawStates)
        return Set(ys).allSatisfy { normalized[$0] == .unspent }
    }

    func isDefinitiveRejection(_ error: CashuMintError) -> Bool {
        switch error {
        case .mintRejected, .invalidMintURL:
            return true
        case .httpError(let code) where code == 400 || code == 422:
            // Exclude transient proxy/Tor-exit 4xx codes (403 WAF, 404, 408 timeout,
            // 429 rate-limit, 451 geo-block) so valid pending proofs are never quarantined.
            return true
        default:
            return false
        }
    }

    func selectMintForSend(amount: Int, unit: String) -> String? {
        let lockedIDs = pendingSwapInputIDs
        let grouped = Dictionary(
            grouping: proofs.filter { $0.status == .unspent && !lockedIDs.contains($0.id) && $0.unit == unit },
            by: { CashuProtocol.canonicalMintURL($0.mintURL) }
        )
        // Prefer a mint that can satisfy the amount offline with an exact subset
        for (mintURL, entries) in grouped.sorted(by: { $0.key < $1.key }) {
            let indices = Array(entries.indices)
            if Self.selectExactSubset(indices: indices, amounts: { entries[$0].proof.amount }, target: amount) != nil {
                return mintURL
            }
        }
        // Otherwise prefer the largest balance that still covers the amount after its
        // cached input fees (unknown fees count as zero); ties go to the URL order.
        let candidates = grouped
            .map { (mintURL: $0.key, entries: $0.value, total: Self.saturatingSum($0.value.map(\.proof.amount))) }
            .filter { $0.total >= amount }
            .sorted { $0.total != $1.total ? $0.total > $1.total : $0.mintURL < $1.mintURL }
        let feeCovered = candidates.first { candidate in
            let feeMap = cachedKeysetFees[candidate.mintURL] ?? [:]
            let entries = candidate.entries
            return Self.selectMinimalCoverWithFees(
                indices: Array(entries.indices),
                amounts: { entries[$0].proof.amount },
                feePPK: { feeMap[entries[$0].proof.id] ?? 0 },
                target: amount
            ) != nil
        }
        return (feeCovered ?? candidates.first)?.mintURL
    }

    /// Greedy-first then bounded DP subset-sum selection for exact offline coin matching.
    static func selectExactSubset(
        indices: [Int],
        amounts: (Int) -> Int,
        target: Int
    ) -> [Int]? {
        // Fast path: greedy descending (provably exact when all proofs are powers of 2!)
        let sorted = indices.sorted { amounts($0) > amounts($1) }
        var remaining = target
        var greedyPick: [Int] = []
        var allPowersOfTwo = true
        for idx in sorted {
            let a = amounts(idx)
            if a <= 0 || a.nonzeroBitCount != 1 {
                allPowersOfTwo = false
            }
            if a <= remaining {
                greedyPick.append(idx)
                remaining -= a
                if remaining == 0 { return greedyPick }
            }
        }
        // For canonical power-of-2 denominations, greedy failure guarantees no exact subset exists.
        if allPowersOfTwo {
            return nil
        }
        // Fallback bounded subset search (for non-canonical denominations)
        var dp: [Int: [Int]] = [0: []]
        for idx in sorted {
            let a = amounts(idx)
            guard a <= target else { continue }
            let snapshot = dp
            for (sum, picked) in snapshot {
                let (next, overflow) = sum.addingReportingOverflow(a)
                if !overflow, next <= target, dp[next] == nil {
                    dp[next] = picked + [idx]
                    if next == target { return dp[next] }
                }
            }
            if dp.count > 2048 { break }
        }
        return nil
    }

    /// Computes the NUT-02 input fee `ceil(sum(input_fee_ppk) / 1000)` for a set of proofs.
    static func computeInputFee(
        for inputs: [CashuProof],
        feePPKByKeysetID: [String: Int]
    ) -> Int {
        var totalPPK = 0
        for proof in inputs {
            let ppk = max(0, feePPKByKeysetID[proof.id] ?? 0)
            let (sum, overflow) = totalPPK.addingReportingOverflow(ppk)
            if overflow { return Int.max / 1000 }
            totalPPK = sum
        }
        return Self.feeFromTotalPPK(totalPPK)
    }

    private static func feeFromTotalPPK(_ totalPPK: Int) -> Int {
        guard totalPPK > 0 else { return 0 }
        let (adjusted, overflow) = totalPPK.addingReportingOverflow(999)
        if overflow { return (totalPPK / 1000) + 1 }
        return adjusted / 1000
    }

    /// Picks the minimal set of proofs whose sum covers `target + NUT-02 input fee`.
    static func selectMinimalCoverWithFees(
        indices: [Int],
        amounts: (Int) -> Int,
        feePPK: (Int) -> Int,
        target: Int
    ) -> (indices: [Int], fee: Int)? {
        guard target > 0 else { return nil }
        let sortedAsc = indices.sorted { amounts($0) < amounts($1) }
        // Single proof >= target + its own input fee? Prefer the smallest one that covers it.
        for idx in sortedAsc {
            let amt = amounts(idx)
            guard amt > 0 else { continue }
            let singleFee = feeFromTotalPPK(max(0, feePPK(idx)))
            let (required, reqOverflow) = target.addingReportingOverflow(singleFee)
            if !reqOverflow, amt >= required {
                return ([idx], singleFee)
            }
        }
        // Otherwise accumulate largest proofs first in O(K) until sum >= target + fee(picked)
        var picked: [Int] = []
        picked.reserveCapacity(sortedAsc.count)
        var total = 0
        var totalPPK = 0
        for idx in sortedAsc.reversed() {
            let amt = amounts(idx)
            guard amt > 0 else { continue }
            let (nextTotal, totalOverflow) = total.addingReportingOverflow(amt)
            guard !totalOverflow else { return nil }
            let (nextPPK, ppkOverflow) = totalPPK.addingReportingOverflow(max(0, feePPK(idx)))
            guard !ppkOverflow else { return nil }
            picked.append(idx)
            total = nextTotal
            totalPPK = nextPPK
            let fee = feeFromTotalPPK(totalPPK)
            let (required, reqOverflow) = target.addingReportingOverflow(fee)
            if !reqOverflow, total >= required {
                return (picked, fee)
            }
        }
        return nil
    }

    func recordClaimedInputProofs(_ inputProofs: [CashuProof], mintURL: String) {
        let canonicalMint = CashuProtocol.canonicalMintURL(mintURL)
        var existing = Set(claimedInputProofIDs)
        for proof in inputProofs {
            let pid = StoredCashuProof.makeID(mintURL: canonicalMint, keysetID: proof.id, secret: proof.secret)
            if existing.insert(pid).inserted {
                claimedInputProofIDs.append(pid)
            }
        }
        if claimedInputProofIDs.count > Self.maxClaimedInputProofIDs {
            claimedInputProofIDs.removeFirst(claimedInputProofIDs.count - Self.maxClaimedInputProofIDs)
        }
    }

    func recordTransaction(_ tx: CashuWalletTransaction) {
        var updated = transactions
        updated.insert(tx, at: 0)
        transactions = Self.trimmedHistory(updated)
    }

    /// Drops the oldest entries over `maxTransactions`, but never a send that can
    /// still be reclaimed (its record is the only way back to those proofs) and
    /// never one of the newest `recentHistoryCount` entries. So the history can
    /// go over the cap while many sends are unclaimed.
    static func trimmedHistory(_ history: [CashuWalletTransaction]) -> [CashuWalletTransaction] {
        var excess = history.count - maxTransactions
        guard excess > 0 else { return history }
        var keptNewestLast: [CashuWalletTransaction] = []
        for (index, tx) in history.enumerated().reversed() {
            if excess > 0 && index >= recentHistoryCount && !tx.isReclaimablePendingSend {
                excess -= 1
                continue
            }
            keptNewestLast.append(tx)
        }
        return keptNewestLast.reversed()
    }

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
            cachedKeysetFees: normalizedFees,
            transactions: raw.transactions,
            pendingSwaps: raw.pendingSwaps,
            claimedInputProofIDs: normalizedClaimedIDs,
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
            let box = try ChaChaPoly.SealedBox(combined: sealedData)
            var plaintext: Data
            do {
                plaintext = try ChaChaPoly.open(box, using: key, authenticating: Self.walletSnapshotAAD)
            } catch CryptoKitError.authenticationFailure {
                // Seamless fallback for pre-AAD legacy `wallet.sealed` files sealed with empty AAD.
                plaintext = try ChaChaPoly.open(box, using: key)
            }
            defer { CashuProtocol.zeroize(&plaintext) }
            let rawSnapshot = try JSONDecoder().decode(Snapshot.self, from: plaintext)
            let snapshot = Self.normalizeLoadedSnapshot(rawSnapshot)
            let persistMetadata = shouldPersistTransactionMetadata()
            self.proofs = snapshot.proofs
            self.cachedKeysets = snapshot.cachedKeysets
            self.cachedKeysetFees = snapshot.cachedKeysetFees
            self.transactions = persistMetadata ? snapshot.transactions : []
            self.pendingSwaps = snapshot.pendingSwaps
            self.claimedInputProofIDs = snapshot.claimedInputProofIDs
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
            cachedKeysetFees: cachedKeysetFees,
            transactions: persistedTransactions,
            pendingSwaps: pendingSwaps,
            claimedInputProofIDs: claimedInputProofIDs,
            trustedMintURLs: trustedMintURLs.sorted()
        )
        do {
            var plaintext = try JSONEncoder().encode(snapshot)
            defer { CashuProtocol.zeroize(&plaintext) }
            let sealed = try ChaChaPoly.seal(plaintext, using: key, authenticating: Self.walletSnapshotAAD)
            try fileStore.writeRaw(sealed.combined)
            return true
        } catch {
            SecureLogger.error("CashuWalletStore: failed to persist encrypted wallet: \(error)", category: .session)
            return false
        }
    }
}
