import BitFoundation
import BitLogger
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
        let total = inputProofs.reduce(0) { $0 + $1.amount }
        do {
            let swapped = try await swapProofsWithMint(
                mintURL: mintURL,
                unit: unit,
                inputProofs: inputProofs,
                generation: gen
            ) { fee in
                let netAmount = total - fee
                guard netAmount > 0 else {
                    throw CashuWalletError.mintSwapFailed(
                        "Pending proofs (\(total) \(unit)) do not cover mint fee (\(fee) \(unit))."
                    )
                }
                return CashuProtocol.splitAmountToDenominations(netAmount)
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
                    dleqVerifiedOffline: true,
                    addedAt: now(),
                    sentTokenID: nil
                )
            })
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
                let badIDs = Set(entries.map(\.id))
                for i in proofs.indices where badIDs.contains(proofs[i].id) {
                    proofs[i].status = .spent
                }
                reconcileOfflineClaimTransactions(
                    forEntries: entries,
                    mintURL: mintURL,
                    unit: unit,
                    succeeded: false
                )
                if !persistToDisk() {
                    SecureLogger.warning("CashuWallet: failed to persist quarantined pending claim", category: .session)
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
        return intent.inputProofs.contains {
            reservedProofIDs.contains("\(intent.mintURL)|\($0.id)|\($0.secret)")
        }
    }

    /// Updates `.pendingOffline` transaction states strictly for the affected offline
    /// claim transactions (matching `claimTransactionID` when present, or falling back
    /// to `(mintURL, unit)` for legacy untagged entries only when no `.pendingClaim`
    /// proofs remain for that mint and unit).
    func reconcileOfflineClaimTransactions(
        forEntries entries: [StoredCashuProof],
        mintURL: String,
        unit: String,
        succeeded: Bool
    ) {
        let taggedTxIDs = Set(entries.compactMap(\.claimTransactionID))
        for txID in taggedTxIDs {
            let hasRemainingPending = proofs.contains {
                $0.claimTransactionID == txID && $0.status == .pendingClaim
            }
            guard !hasRemainingPending,
                  let idx = transactions.firstIndex(where: { $0.id == txID && $0.state == .pendingOffline }) else {
                continue
            }
            transactions[idx].state = succeeded ? .confirmed : .failed
        }

        let hasUntaggedEntries = entries.isEmpty || entries.contains { $0.claimTransactionID == nil }
        guard hasUntaggedEntries else { return }
        let allTaggedProofTxIDs = Set(proofs.compactMap(\.claimTransactionID))
        let hasRemainingUntaggedPending = proofs.contains {
            $0.mintURL == mintURL && $0.unit == unit && $0.status == .pendingClaim && $0.claimTransactionID == nil
        }
        guard !hasRemainingUntaggedPending else { return }
        for i in transactions.indices
            where transactions[i].mintURL == mintURL
                && transactions[i].unit == unit
                && transactions[i].state == .pendingOffline
                && !allTaggedProofTxIDs.contains(transactions[i].id) {
            transactions[i].state = succeeded ? .confirmed : .failed
        }
    }

    func recoverPendingSwaps(generation gen: UInt64) async {
        let intents = pendingSwaps
        for intent in intents {
            guard wipeGeneration == gen else { return }
            guard !isIntentActive(intent) else { continue }
            do {
                let keys: [Int: String]
                if let cached = cachedKeysets[intent.mintURL]?[intent.keysetID], !cached.isEmpty {
                    keys = cached
                } else {
                    keys = try await mintClient.fetchKeys(mintURL: intent.mintURL, keysetID: intent.keysetID)
                    guard wipeGeneration == gen else { return }
                    cachedKeysets[intent.mintURL, default: [:]][intent.keysetID] = keys
                }
                guard !isIntentActive(intent), pendingSwaps.contains(where: { $0.id == intent.id }) else {
                    continue
                }

                // 1. Try NUT-09 /v1/restore to recover signatures if the mint already executed the swap.
                let outputs = intent.drafts.map(\.blindedMessage)
                let restoredPairs = (try? await mintClient.restore(mintURL: intent.mintURL, outputs: outputs)) ?? []
                guard wipeGeneration == gen else { return }
                guard !isIntentActive(intent), pendingSwaps.contains(where: { $0.id == intent.id }) else {
                    continue
                }

                if !restoredPairs.isEmpty {
                    let sigByB = Dictionary(
                        restoredPairs.map { ($0.0.B_.lowercased(), $0.1) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    var recovered: [CashuProof] = []
                    for draft in intent.drafts {
                        guard let sig = sigByB[draft.blindedMessageB_.lowercased()],
                              sig.amount == draft.amount,
                              sig.id == draft.keysetID,
                              let blindingFactor = Data(hexString: draft.blindingFactorHex),
                              let pubHex = keys[sig.amount],
                              let pubData = Data(hexString: pubHex),
                              let cPrime = Data(hexString: sig.C_) else {
                            continue
                        }
                        if let cPoint = try? CashuProtocol.unblindSignature(
                            C_: cPrime,
                            blindingFactor: blindingFactor,
                            mintPublicKey: pubData
                        ) {
                            let forwardDLEQ = sig.dleq.map {
                                CashuDLEQ(e: $0.e, s: $0.s, r: draft.blindingFactorHex)
                            }
                            let candidate = CashuProof(
                                id: sig.id,
                                amount: sig.amount,
                                secret: draft.secret,
                                C: cPoint.hexEncodedString(),
                                dleq: forwardDLEQ
                            )
                            if forwardDLEQ != nil, !CashuProtocol.verifyDLEQ(proof: candidate, mintPublicKey: pubData) {
                                continue
                            }
                            recovered.append(candidate)
                        }
                    }

                    if recovered.count == intent.drafts.count {
                        let inputIDs = Set(intent.inputProofs.map { "\(intent.mintURL)|\($0.id)|\($0.secret)" })
                        let matchedInputs = proofs.filter { inputIDs.contains($0.id) }
                        let reclaimedSentTxIDs = Set(matchedInputs.compactMap(\.sentTokenID))
                        for i in proofs.indices where inputIDs.contains(proofs[i].id) {
                            proofs[i].status = .spent
                        }
                        recordClaimedInputProofs(intent.inputProofs, mintURL: intent.mintURL)
                        let existingIDs = Set(proofs.map(\.id))
                        for p in recovered {
                            let pid = "\(intent.mintURL)|\(p.id)|\(p.secret)"
                            if !existingIDs.contains(pid) {
                                proofs.append(StoredCashuProof(
                                    mintURL: intent.mintURL,
                                    unit: intent.unit,
                                    proof: p,
                                    status: .unspent,
                                    dleqVerifiedOffline: true,
                                    addedAt: now(),
                                    sentTokenID: nil
                                ))
                            }
                        }
                        if !reclaimedSentTxIDs.isEmpty {
                            let recoveredAmount = recovered.reduce(0) { $0 + $1.amount }
                            for txID in reclaimedSentTxIDs {
                                let hasRemainingPendingSend = proofs.contains {
                                    $0.sentTokenID == txID && $0.status == .pendingSend
                                }
                                if !hasRemainingPendingSend,
                                   let txIdx = transactions.firstIndex(where: { $0.id == txID }) {
                                    transactions[txIdx].state = .failed
                                }
                            }
                            recordTransaction(
                                CashuWalletTransaction(
                                    id: UUID().uuidString,
                                    direction: .reclaimed,
                                    amount: recoveredAmount,
                                    unit: intent.unit,
                                    mintURL: intent.mintURL,
                                    memo: nil,
                                    peerNickname: nil,
                                    tokenString: nil,
                                    timestamp: now(),
                                    state: .confirmed
                                )
                            )
                        } else {
                            reconcileOfflineClaimTransactions(
                                forEntries: matchedInputs,
                                mintURL: intent.mintURL,
                                unit: intent.unit,
                                succeeded: true
                            )
                        }
                        pendingSwaps.removeAll { $0.id == intent.id }
                        if !persistToDisk() {
                            SecureLogger.warning("CashuWallet: failed to persist NUT-09 recovered swap", category: .session)
                        }
                        continue
                    }
                }

                // 2. Otherwise inspect input proof states via NUT-07 /v1/checkstate.
                let ys = intent.inputProofs.compactMap { try? CashuProtocol.secretPointY(for: $0.secret).hexEncodedString() }
                guard !ys.isEmpty else { continue }
                let states = try await mintClient.checkStates(mintURL: intent.mintURL, ys: ys)
                guard wipeGeneration == gen else { return }
                guard !isIntentActive(intent), pendingSwaps.contains(where: { $0.id == intent.id }) else {
                    continue
                }

                let allUnspent = ys.allSatisfy { states[$0.lowercased()] == .unspent }
                if allUnspent {
                    // Mint definitely never executed this swap; restore inputs as pendingClaim if not already tracked.
                    let existingIDs = Set(proofs.map(\.id))
                    for p in intent.inputProofs {
                        let pid = "\(intent.mintURL)|\(p.id)|\(p.secret)"
                        if !existingIDs.contains(pid) {
                            proofs.append(StoredCashuProof(
                                mintURL: intent.mintURL,
                                unit: intent.unit,
                                proof: p,
                                status: .pendingClaim,
                                dleqVerifiedOffline: false,
                                addedAt: now(),
                                sentTokenID: nil
                            ))
                        }
                    }
                    pendingSwaps.removeAll { $0.id == intent.id }
                    persistToDisk()
                }
            } catch {
                lastSyncError = error.localizedDescription
            }
        }
    }

    func swapProofsWithMint(
        mintURL: String,
        unit: String,
        inputProofs: [CashuProof],
        generation gen: UInt64,
        outputAmountsForFee: (_ inputFee: Int) throws -> [Int]
    ) async throws -> [CashuProof] {
        guard wipeGeneration == gen, !loadUnavailable else {
            throw CashuWalletError.storageUnavailable
        }
        // Synchronously reserve all selected input proofs BEFORE any network `await`
        // so concurrent `/pay` or reclaim calls cannot double-spend them while we
        // fetch keysets/keys or wait on the mint.
        let reservedIDs = inputProofs.map { "\(mintURL)|\($0.id)|\($0.secret)" }
        let inputTotal = inputProofs.reduce(0) { $0 + $1.amount }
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
              outputAmounts.reduce(0, +) + inputFee == inputTotal else {
            throw CashuWalletError.mintSwapFailed("Swap outputs do not match inputs minus mint fee.")
        }

        // Never fall back to an active keyset of a different unit (e.g. usd for sat inputs).
        guard let activeKeyset = keysets.first(where: { $0.active && $0.unit == unit }) else {
            throw CashuMintError.invalidResponse
        }
        let keys: [Int: String]
        if let cached = cachedKeysets[mintURL]?[activeKeyset.id], !cached.isEmpty {
            keys = cached
        } else {
            do {
                keys = try await mintClient.fetchKeys(mintURL: mintURL, keysetID: activeKeyset.id)
            } catch let error as CashuMintError where isDefinitiveRejection(error) {
                throw CashuWalletError.mintSwapFailed(error.localizedDescription)
            }
            guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
            cachedKeysets[mintURL, default: [:]][activeKeyset.id] = keys
        }

        // Blind outputs and durably persist the swap intent BEFORE submitting to the mint
        // so lost responses or mid-swap crashes remain recoverable via NUT-09/NUT-07.
        var drafts: [CashuBlindedDraft] = []
        drafts.reserveCapacity(outputAmounts.count)
        for amount in outputAmounts {
            drafts.append(try CashuProtocol.blindMessage(amount: amount, keysetID: activeKeyset.id))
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
            createdAt: now()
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
            pendingSwaps.removeAll { $0.id == intentID }
            persistToDisk()
            throw error
        }
        guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
        guard signatures.count == drafts.count else {
            throw CashuMintError.invalidResponse
        }

        // Unblind each signature with the mint's key for that denomination
        var result: [CashuProof] = []
        result.reserveCapacity(signatures.count)
        for (draft, sig) in zip(drafts, signatures) {
            guard sig.amount == draft.message.amount,
                  sig.id == draft.message.id,
                  let pubHex = keys[sig.amount],
                  let pubData = Data(hexString: pubHex),
                  let cPrime = Data(hexString: sig.C_) else {
                throw CashuMintError.invalidResponse
            }
            let cPoint = try CashuProtocol.unblindSignature(
                C_: cPrime,
                blindingFactor: draft.blindingFactor,
                mintPublicKey: pubData
            )
            // Attach blinding factor `r` onto DLEQ if mint supplied one so recipients can verify offline (NUT-12)!
            let forwardDLEQ = sig.dleq.map {
                CashuDLEQ(e: $0.e, s: $0.s, r: draft.blindingFactor.hexEncodedString())
            }
            let proof = CashuProof(
                id: sig.id,
                amount: sig.amount,
                secret: draft.secret,
                C: cPoint.hexEncodedString(),
                dleq: forwardDLEQ
            )
            if forwardDLEQ != nil, !CashuProtocol.verifyDLEQ(proof: proof, mintPublicKey: pubData) {
                throw CashuMintError.invalidResponse
            }
            result.append(proof)
        }
        pendingSwaps.removeAll { $0.id == intentID }
        return result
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
            by: \.mintURL
        )
        // Prefer a mint that can satisfy the amount offline with an exact subset
        for (mintURL, entries) in grouped.sorted(by: { $0.key < $1.key }) {
            let indices = Array(entries.indices)
            if Self.selectExactSubset(indices: indices, amounts: { entries[$0].proof.amount }, target: amount) != nil {
                return mintURL
            }
        }
        // Otherwise pick the mint with the highest sufficient balance
        return grouped
            .map { ($0.key, $0.value.reduce(0) { $0 + $1.proof.amount }) }
            .filter { $0.1 >= amount }
            .sorted { $0.1 > $1.1 }
            .first?.0
    }

    /// Greedy-first then bounded DP subset-sum selection for exact offline coin matching.
    static func selectExactSubset(
        indices: [Int],
        amounts: (Int) -> Int,
        target: Int
    ) -> [Int]? {
        // Fast path: greedy descending (always exact for canonical power-of-2 Cashu proofs!)
        let sorted = indices.sorted { amounts($0) > amounts($1) }
        var remaining = target
        var greedyPick: [Int] = []
        for idx in sorted {
            let a = amounts(idx)
            if a <= remaining {
                greedyPick.append(idx)
                remaining -= a
                if remaining == 0 { return greedyPick }
            }
        }
        // Fallback bounded subset search (for non-canonical denominations)
        var dp: [Int: [Int]] = [0: []]
        for idx in sorted {
            let a = amounts(idx)
            guard a <= target else { continue }
            let snapshot = dp
            for (sum, picked) in snapshot {
                let next = sum + a
                if next <= target, dp[next] == nil {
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
        func feeFor(_ picked: [Int]) -> Int {
            var totalPPK = 0
            for idx in picked {
                let ppk = max(0, feePPK(idx))
                let (sum, overflow) = totalPPK.addingReportingOverflow(ppk)
                if overflow { return Int.max / 1000 }
                totalPPK = sum
            }
            guard totalPPK > 0 else { return 0 }
            let (adjusted, overflow) = totalPPK.addingReportingOverflow(999)
            if overflow { return (totalPPK / 1000) + 1 }
            return adjusted / 1000
        }

        let sortedAsc = indices.sorted { amounts($0) < amounts($1) }
        // Single proof >= target + its own input fee? Prefer the smallest one that covers it.
        if let single = sortedAsc.first(where: { amounts($0) >= target + feeFor([$0]) }) {
            return ([single], feeFor([single]))
        }
        // Otherwise accumulate largest proofs first until sum >= target + fee(picked)
        var picked: [Int] = []
        var total = 0
        for idx in sortedAsc.reversed() {
            picked.append(idx)
            total += amounts(idx)
            let fee = feeFor(picked)
            if total >= target + fee {
                return (picked, fee)
            }
        }
        return nil
    }

    func recordClaimedInputProofs(_ inputProofs: [CashuProof], mintURL: String) {
        var existing = Set(claimedInputProofIDs)
        for proof in inputProofs {
            let pid = "\(mintURL)|\(proof.id)|\(proof.secret)"
            if existing.insert(pid).inserted {
                claimedInputProofIDs.append(pid)
            }
        }
        if claimedInputProofIDs.count > Self.maxClaimedInputProofIDs {
            claimedInputProofIDs.removeFirst(claimedInputProofIDs.count - Self.maxClaimedInputProofIDs)
        }
    }

    func recordTransaction(_ tx: CashuWalletTransaction) {
        transactions.insert(tx, at: 0)
        if transactions.count > Self.maxTransactions {
            transactions.removeLast(transactions.count - Self.maxTransactions)
        }
    }

    // MARK: - Encrypted Persistence

    func loadFromDisk() {
        let readResult = keychain.getIdentityKeyWithResult(forKey: Self.keyAccount)
        switch readResult {
        case .success(let keyData) where keyData.count == 32:
            encryptionKey = SymmetricKey(data: keyData)
        case .itemNotFound:
            // Lazy key creation on first write
            encryptionKey = nil
            return
        default:
            loadUnavailable = true
            return
        }

        guard let key = encryptionKey,
              let fileURL = fileStore.fileURL else {
            return
        }
        let sealedData: Data
        do {
            sealedData = try Data(contentsOf: fileURL)
        } catch {
            if !AppSupportFileStore.isMissingFileError(error) {
                // Fail closed so transient read failures (e.g. pre-first-unlock) never
                // allow subsequent writes to overwrite an unreadable wallet file.
                loadUnavailable = true
                SecureLogger.error("CashuWalletStore: failed to read wallet snapshot: \(error)", category: .session)
            }
            return
        }
        guard !sealedData.isEmpty else {
            return
        }
        do {
            let box = try ChaChaPoly.SealedBox(combined: sealedData)
            let plaintext = try ChaChaPoly.open(box, using: key)
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: plaintext)
            self.proofs = snapshot.proofs
            self.cachedKeysets = snapshot.cachedKeysets
            self.cachedKeysetFees = snapshot.cachedKeysetFees
            self.transactions = snapshot.transactions
            self.pendingSwaps = snapshot.pendingSwaps
            self.claimedInputProofIDs = snapshot.claimedInputProofIDs
        } catch {
            loadUnavailable = true
            SecureLogger.error("CashuWalletStore: failed to decrypt wallet snapshot: \(error)", category: .session)
        }
    }

    func ensureEncryptionKey() -> SymmetricKey? {
        if let encryptionKey { return encryptionKey }
        guard !loadUnavailable else { return nil }
        let key = SymmetricKey(size: .bits256)
        let keyData = key.withUnsafeBytes { Data($0) }
        guard keychain.saveIdentityKey(keyData, forKey: Self.keyAccount) else {
            return nil
        }
        self.encryptionKey = key
        return key
    }

    @discardableResult
    func persistToDisk() -> Bool {
        guard !loadUnavailable, let key = ensureEncryptionKey() else { return false }
        let snapshot = Snapshot(
            proofs: proofs,
            cachedKeysets: cachedKeysets,
            cachedKeysetFees: cachedKeysetFees,
            transactions: transactions,
            pendingSwaps: pendingSwaps,
            claimedInputProofIDs: claimedInputProofIDs
        )
        do {
            let plaintext = try JSONEncoder().encode(snapshot)
            let sealed = try ChaChaPoly.seal(plaintext, using: key)
            try fileStore.writeRaw(sealed.combined)
            return true
        } catch {
            SecureLogger.error("CashuWalletStore: failed to persist encrypted wallet: \(error)", category: .session)
            return false
        }
    }
}
