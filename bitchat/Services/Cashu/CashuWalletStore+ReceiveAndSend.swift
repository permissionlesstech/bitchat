//
// CashuWalletStore+ReceiveAndSend.swift
// bitchat
//
// Offline-first Cashu token claiming, exact-subset / NUT-03 split sending,
// pending claim sync, and NUT-07 reclaim workflows.
//
// This is free and unencumbered software released into the public domain.
//

import BitLogger
import Foundation

extension CashuWalletStore {
    // MARK: - Claim / Receive (Offline-First)

    /// Claims a V3/V4 Cashu bearer token (including multi-mint V3 tokens) into the pocket wallet.
    /// - When offline (or when `attemptOnlineSwap` is false / mint unreachable),
    ///   saves proofs immediately as `.pendingClaim` and verifies NUT-12 DLEQ offline
    ///   against cached mint keys if available.
    /// - When online, immediately executes a NUT-03 swap over Tor so the funds
    ///   are locked to fresh secrets that only this device knows.
    func claimToken(
        _ rawToken: String,
        fromPeer peerNickname: String? = nil,
        attemptOnlineSwap: Bool = true,
        allowUntrustedMint: Bool = false
    ) async throws -> CashuClaimOutcome {
        _ = reloadIfNeeded()
        guard !loadUnavailable else { throw CashuWalletError.storageUnavailable }
        let gen = wipeGeneration

        let decodedTokens: [CashuToken]
        do {
            decodedTokens = try CashuProtocol.decodeTokens(from: rawToken)
        } catch CashuProtocolError.unsupportedSpendingCondition {
            throw CashuWalletError.unsupportedSpendingCondition
        } catch {
            throw CashuWalletError.invalidToken
        }
        guard let firstToken = decodedTokens.first,
              decodedTokens.allSatisfy({ !$0.proofs.isEmpty && $0.unit.lowercased() == firstToken.unit.lowercased() }) else {
            throw CashuWalletError.invalidToken
        }

        // Deduplicate per entry (against inbound stored proofs, previously swapped inputs,
        // ambiguous in-flight/pending swap intents, and earlier proofs within the same
        // incoming token). Unlocked outbound `.pendingSend` proofs are intentionally NOT
        // pre-inserted into `knownIDs` so pasting back an unsent outbound token self-reclaims it.
        let lockedIDs = pendingSwapInputIDs.union(inFlightClaimProofIDs)
        let claimedInputSet = Set(claimedInputProofIDs)
        var knownIDs = Set<String>()
        var seenSecrets = Set<String>()
        var knownSpentUnclaimedIDs = Set<String>()
        // Claim fingerprints of the records behind `knownIDs`. A proof skipped as known is
        // one this wallet took only if its amount, unit and signature point match a record
        // too. IDs written before fingerprints were kept have none.
        var knownFingerprints = Set(claimedInputFingerprints).union(inFlightClaimFingerprints)
        knownIDs.reserveCapacity(proofs.count + claimedInputSet.count + lockedIDs.count)
        for stored in proofs {
            if stored.status == .pendingSend {
                if lockedIDs.contains(stored.id) {
                    knownIDs.insert(stored.id)
                    knownFingerprints.insert(stored.claimFingerprint)
                    seenSecrets.insert("\(stored.mintURL)|\(stored.proof.secret)")
                }
                continue
            }
            if stored.status == .spent && !claimedInputSet.contains(stored.id) {
                knownSpentUnclaimedIDs.insert(stored.id)
                continue
            }
            knownIDs.insert(stored.id)
            knownFingerprints.insert(stored.claimFingerprint)
            seenSecrets.insert("\(stored.mintURL)|\(stored.proof.secret)")
        }
        knownIDs.formUnion(claimedInputSet)
        knownIDs.formUnion(lockedIDs)
        for intent in pendingSwaps {
            for input in intent.inputProofs {
                seenSecrets.insert("\(intent.mintURL)|\(input.secret)")
                knownFingerprints.insert(StoredCashuProof.makeClaimFingerprint(
                    canonicalMintURL: intent.mintURL,
                    unit: intent.unit,
                    proof: input
                ))
            }
        }
        var entriesToClaim: [(token: CashuToken, newProofs: [CashuProof], amount: Int)] = []
        var totalClaimAmount = 0
        var sawKnownSpentUnclaimed = false
        var skippedUnmatchedKnownProof = false
        for rawDecoded in decodedTokens {
            let canonicalMint = CashuProtocol.canonicalMintURL(rawDecoded.mintURL)
            let token = CashuToken(
                mintURL: canonicalMint,
                unit: rawDecoded.unit,
                memo: rawDecoded.memo,
                proofs: rawDecoded.proofs
            )
            var newProofs: [CashuProof] = []
            for proof in token.proofs {
                let proofID = StoredCashuProof.makeID(canonicalMintURL: canonicalMint, keysetID: proof.id, secret: proof.secret)
                if knownSpentUnclaimedIDs.contains(proofID) {
                    sawKnownSpentUnclaimed = true
                    continue
                }
                let secretKey = "\(canonicalMint)|\(proof.secret)"
                let fingerprint = StoredCashuProof.makeClaimFingerprint(
                    canonicalMintURL: canonicalMint,
                    unit: token.unit,
                    proof: proof
                )
                guard knownIDs.insert(proofID).inserted,
                      seenSecrets.insert(secretKey).inserted else {
                    if !knownFingerprints.contains(fingerprint) {
                        skippedUnmatchedKnownProof = true
                    }
                    continue
                }
                knownFingerprints.insert(fingerprint)
                newProofs.append(proof)
            }
            guard !newProofs.isEmpty else { continue }
            var entryAmount = 0
            for proof in newProofs {
                guard proof.amount > 0 else { throw CashuWalletError.invalidToken }
                let (nextEntry, entryOverflow) = entryAmount.addingReportingOverflow(proof.amount)
                let (nextTotal, totalOverflow) = totalClaimAmount.addingReportingOverflow(proof.amount)
                guard !entryOverflow, !totalOverflow else { throw CashuWalletError.invalidToken }
                entryAmount = nextEntry
                totalClaimAmount = nextTotal
            }
            entriesToClaim.append((token, newProofs, entryAmount))
        }
        // The token as a whole is one this wallet took only if no proof was left out as
        // spent elsewhere or as a known secret under another amount, unit or signature.
        let everySkippedProofIsOurs = !sawKnownSpentUnclaimed && !skippedUnmatchedKnownProof
        if entriesToClaim.isEmpty {
            // A claim from before fingerprints were kept matches no record, but the history
            // still holds its exact string. A proof spent elsewhere overrules that.
            guard everySkippedProofIsOurs || (!sawKnownSpentUnclaimed && isTokenClaimed(rawToken)) else {
                throw CashuWalletError.mintSwapFailed("Token has already been spent.")
            }
            return .alreadyClaimed
        }

        // Fail closed before reserving proofs or contacting ANY mint if any entry
        // references an unrecognized/untrusted mint URL without explicit opt-in.
        if !allowUntrustedMint,
           let untrustedEntry = entriesToClaim.first(where: { !isMintTrusted($0.token.mintURL) }) {
            throw CashuWalletError.untrustedMint(untrustedEntry.token.mintURL)
        }

        // Reject immediately if any proof references a cached keyset whose unit
        // contradicts the token's claimed currency unit (blocks offline & online unit relabeling).
        for item in entriesToClaim {
            let claimedUnit = item.token.unit.lowercased()
            if let unitMap = cachedKeysetUnits[item.token.mintURL] {
                for proof in item.newProofs {
                    if let knownUnit = unitMap[proof.id], knownUnit != claimedUnit {
                        throw CashuWalletError.mintSwapFailed(
                            "Token unit (\(item.token.unit)) does not match keyset unit (\(knownUnit))."
                        )
                    }
                }
            }
        }

        // Synchronously claim all decoded proof IDs across EVERY mint entry before
        // any network `await` so a concurrent `claimToken` on a multi-mint token
        // cannot race onto later mints while an earlier mint is awaiting a swap.
        let claimReservationIDs: [String] = entriesToClaim.flatMap { item in
            item.newProofs.map { StoredCashuProof.makeID(canonicalMintURL: item.token.mintURL, keysetID: $0.id, secret: $0.secret) }
        }
        let claimReservationFingerprints: [String] = entriesToClaim.flatMap { item in
            item.newProofs.map {
                StoredCashuProof.makeClaimFingerprint(canonicalMintURL: item.token.mintURL, unit: item.token.unit, proof: $0)
            }
        }
        for pid in claimReservationIDs {
            inFlightClaimProofIDs.insert(pid)
        }
        inFlightClaimFingerprints.formUnion(claimReservationFingerprints)
        defer {
            if wipeGeneration == gen {
                for pid in claimReservationIDs {
                    inFlightClaimProofIDs.remove(pid)
                }
                inFlightClaimFingerprints.subtract(claimReservationFingerprints)
            }
        }

        var allClaimedOnline = true
        var allDLEQVerified = true
        var totalNetClaimAmount = 0
        var uniqueHosts: [String] = []
        var seenHosts = Set<String>()

        for (index, item) in entriesToClaim.enumerated() {
            guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
            let token = item.token
            let newProofs = item.newProofs
            let amount = item.amount
            let entryProofIDs = Set(newProofs.map {
                StoredCashuProof.makeID(canonicalMintURL: token.mintURL, keysetID: $0.id, secret: $0.secret)
            })
            let host = token.mintHost ?? token.mintURL
            if seenHosts.insert(host).inserted {
                uniqueHosts.append(host)
            }
            let mintKeysetsSnapshot = cachedKeysets[token.mintURL]
            let mintKeysetUnitsSnapshot = cachedKeysetUnits[token.mintURL]
            let normalizedTokenUnit = token.unit.lowercased()
            let entryDLEQVerified: Bool
            if let mintKeysetsSnapshot, let mintKeysetUnitsSnapshot {
                entryDLEQVerified = await Task.detached(priority: .userInitiated) {
                    newProofs.allSatisfy { proof in
                        guard mintKeysetUnitsSnapshot[proof.id] == normalizedTokenUnit,
                              let pubHex = mintKeysetsSnapshot[proof.id]?[proof.amount],
                              let pubData = Data(hexString: pubHex) else {
                            return false
                        }
                        return CashuProtocol.verifyDLEQ(proof: proof, mintPublicKey: pubData)
                    }
                }.value
                guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
            } else {
                entryDLEQVerified = false
            }
            allDLEQVerified = allDLEQVerified && entryDLEQVerified
            let isLastEntry = index == entriesToClaim.count - 1
            // The entry carries the token string only when the wallet took the whole token,
            // because a chip reads as claimed for a string found on a received entry.
            let txTokenString: String? = (isLastEntry && everySkippedProofIsOurs) ? rawToken : nil
            let entryTxID = UUID().uuidString
            let preExistingPendingSend = proofs.filter {
                $0.status == .pendingSend && entryProofIDs.contains($0.id)
            }
            let allWerePendingSend = preExistingPendingSend.count == newProofs.count && !preExistingPendingSend.isEmpty
            let selfReclaimSentTxIDs = Set(preExistingPendingSend.compactMap(\.sentTokenID))

            var handledEntry = false
            if attemptOnlineSwap {
                do {
                    let swapped = try await swapProofsWithMint(
                        mintURL: token.mintURL,
                        unit: token.unit,
                        inputProofs: newProofs,
                        generation: gen,
                        origin: allWerePendingSend ? .reclaim : .claim,
                        claimTransactionID: allWerePendingSend ? nil : entryTxID,
                        reclaimTransactionID: (allWerePendingSend && selfReclaimSentTxIDs.count == 1)
                            ? selfReclaimSentTxIDs.first
                            : nil
                    ) { fee in
                        guard amount > fee else {
                            throw CashuWalletError.mintSwapFailed(
                                "Token amount (\(amount) \(token.unit)) does not cover mint fee (\(fee) \(token.unit))."
                            )
                        }
                        guard Self.isSwapFeeWithinSafetyLimit(fee: fee, totalAmount: amount) else {
                            throw CashuWalletError.mintSwapFailed(
                                "Mint fee (\(fee) \(token.unit)) exceeds safety limit for \(amount) \(token.unit)."
                            )
                        }
                        return CashuProtocol.splitAmountToDenominations(amount - fee)
                    }
                    guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
                    let netReceived = Self.saturatingSum(swapped.map(\.amount))
                    totalNetClaimAmount = Self.saturatingAdd(totalNetClaimAmount, netReceived)
                    let reclaimedPendingSend = proofs.filter {
                        $0.status == .pendingSend && entryProofIDs.contains($0.id)
                    }
                    let affectedSentTxIDs = Set(reclaimedPendingSend.compactMap(\.sentTokenID))
                    if !reclaimedPendingSend.isEmpty {
                        proofs.removeAll { $0.status == .pendingSend && entryProofIDs.contains($0.id) }
                        for txID in affectedSentTxIDs {
                            let hasRemainingPendingSend = proofs.contains {
                                $0.sentTokenID == txID && $0.status == .pendingSend
                            }
                            if !hasRemainingPendingSend,
                               let txIdx = transactions.firstIndex(where: { $0.id == txID }) {
                                transactions[txIdx].state = .failed
                            }
                        }
                    }
                    let stamped = swapped.map {
                        StoredCashuProof(
                            mintURL: token.mintURL,
                            unit: token.unit,
                            proof: $0,
                            status: .unspent,
                            dleqVerifiedOffline: $0.dleq != nil,
                            addedAt: now(),
                            sentTokenID: nil
                        )
                    }
                    proofs.append(contentsOf: stamped)
                    recordClaimedInputProofs(newProofs, mintURL: token.mintURL, unit: token.unit)
                    let txDirection: CashuWalletTransaction.Direction =
                        (reclaimedPendingSend.count == newProofs.count && !reclaimedPendingSend.isEmpty)
                        ? .reclaimed
                        : .received
                    recordTransaction(
                        CashuWalletTransaction(
                            id: entryTxID,
                            direction: txDirection,
                            amount: netReceived,
                            unit: token.unit,
                            mintURL: token.mintURL,
                            memo: token.memo,
                            peerNickname: peerNickname,
                            tokenString: txTokenString,
                            timestamp: now(),
                            state: .confirmed
                        )
                    )
                    if allowUntrustedMint {
                        trustedMintURLs.insert(token.mintURL)
                    }
                    persistToDisk()
                    handledEntry = true
                } catch let error as CashuWalletError {
                    throw error
                } catch let error as CashuMintError where isDefinitiveRejection(error) {
                    throw CashuWalletError.mintSwapFailed(error.localizedDescription)
                } catch {
                    guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
                    allClaimedOnline = false
                    // If a PendingSwapIntent was already persisted before the swap request failed
                    // ambiguously (e.g. dropped response after mint may have spent inputs), keep
                    // the recovery intent rather than saving potentially spent inputs as pendingClaim.
                    let inputSecrets = Set(newProofs.map(\.secret))
                    let hasAmbiguousSwap = pendingSwaps.contains { intent in
                        intent.mintURL == token.mintURL
                            && !Set(intent.inputProofs.map(\.secret)).isDisjoint(with: inputSecrets)
                    }
                    if hasAmbiguousSwap {
                        if !allWerePendingSend {
                            recordTransaction(
                                CashuWalletTransaction(
                                    id: entryTxID,
                                    direction: .received,
                                    amount: amount,
                                    unit: token.unit,
                                    mintURL: token.mintURL,
                                    memo: token.memo,
                                    peerNickname: peerNickname,
                                    tokenString: txTokenString,
                                    timestamp: now(),
                                    state: .pendingOffline
                                )
                            )
                        }
                        if allowUntrustedMint {
                            trustedMintURLs.insert(token.mintURL)
                        }
                        persistToDisk()
                        handledEntry = true
                    } else {
                        // Offline / Tor warming up / unreachable mint before swap submission: save offline pending swap!
                        SecureLogger.info("CashuWallet: mint unreachable, saving \(amount) \(token.unit) offline pending swap", category: .session)
                    }
                }
            } else {
                allClaimedOnline = false
            }

            if !handledEntry {
                guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
                let savedProofs = proofs
                let savedTransactions = transactions
                let savedTrustedMintURLs = trustedMintURLs
                let reclaimedPendingSend = proofs.filter {
                    $0.status == .pendingSend && entryProofIDs.contains($0.id)
                }
                let affectedSentTxIDs = Set(reclaimedPendingSend.compactMap(\.sentTokenID))
                if !reclaimedPendingSend.isEmpty {
                    proofs.removeAll { $0.status == .pendingSend && entryProofIDs.contains($0.id) }
                    for txID in affectedSentTxIDs {
                        let hasRemainingPendingSend = proofs.contains {
                            $0.sentTokenID == txID && $0.status == .pendingSend
                        }
                        if !hasRemainingPendingSend,
                           let txIdx = transactions.firstIndex(where: { $0.id == txID }) {
                            transactions[txIdx].state = .failed
                        }
                    }
                }
                let pendingEntries = newProofs.map {
                    StoredCashuProof(
                        mintURL: token.mintURL,
                        unit: token.unit,
                        proof: $0,
                        status: .pendingClaim,
                        dleqVerifiedOffline: entryDLEQVerified,
                        addedAt: now(),
                        sentTokenID: nil,
                        claimTransactionID: entryTxID
                    )
                }
                proofs.append(contentsOf: pendingEntries)
                recordTransaction(
                    CashuWalletTransaction(
                        id: entryTxID,
                        direction: .received,
                        amount: amount,
                        unit: token.unit,
                        mintURL: token.mintURL,
                        memo: token.memo,
                        peerNickname: peerNickname,
                        tokenString: txTokenString,
                        timestamp: now(),
                        state: .pendingOffline
                    )
                )
                if allowUntrustedMint {
                    trustedMintURLs.insert(token.mintURL)
                }
                guard persistToDisk() else {
                    proofs = savedProofs
                    transactions = savedTransactions
                    trustedMintURLs = savedTrustedMintURLs
                    throw CashuWalletError.storageUnavailable
                }
            }
        }

        let mintHostLabel = uniqueHosts.count > 1
            ? "\(uniqueHosts[0]) +\(uniqueHosts.count - 1)"
            : (uniqueHosts.first ?? firstToken.mintURL)
        if allClaimedOnline {
            return .claimedOnline(amount: totalNetClaimAmount, unit: firstToken.unit, mintHost: mintHostLabel)
        }
        return .savedOfflinePendingSwap(
            amount: totalClaimAmount,
            unit: firstToken.unit,
            mintHost: mintHostLabel,
            dleqVerified: allDLEQVerified
        )
    }

    // MARK: - Send (Offline-First Exact Selection + Online NUT-03 Split)

    /// Creates a compact V4 `cashuB` bearer token from the wallet.
    /// 1. Prefers an exact subset of locally held `.unspent` proofs (100% offline!).
    /// 2. If no exact subset exists and `allowOnlineSplit` is true, swaps the
    ///    minimal covering proof set at the mint for exact send + change proofs.
    func prepareSendToken(
        amount: Int,
        unit: String = "sat",
        mintURL requestedMintURL: String? = nil,
        memo: String? = nil,
        peerNickname: String? = nil,
        allowOnlineSplit: Bool = true,
        maxEncodedUTF8Bytes: Int? = nil
    ) async throws -> String {
        _ = reloadIfNeeded()
        guard !loadUnavailable else { throw CashuWalletError.storageUnavailable }
        guard amount > 0 else { throw CashuProtocolError.invalidAmount }
        let gen = wipeGeneration

        let targetMint: String
        if let requestedMintURL {
            targetMint = CashuProtocol.canonicalMintURL(requestedMintURL)
        } else if let bestMint = selectMintForSend(amount: amount, unit: unit) {
            targetMint = bestMint
        } else {
            let totalAvailable = spendableBalance(unit: unit)
            throw CashuWalletError.insufficientBalance(available: totalAvailable, requested: amount)
        }

        let lockedIDs = pendingSwapInputIDs
        let mintProofIndices = proofs.indices.filter {
            proofs[$0].status == .unspent
                && !lockedIDs.contains(proofs[$0].id)
                && proofs[$0].unit == unit
                && proofs[$0].mintURL == targetMint
        }
        let available = Self.saturatingSum(mintProofIndices.map { proofs[$0].proof.amount })
        guard available >= amount else {
            throw CashuWalletError.insufficientBalance(available: available, requested: amount)
        }

        let txID = UUID().uuidString
        let encoded: String
        let isOfflineExactSend: Bool
        let savedProofs = proofs
        let savedTransactions = transactions

        if let exactIndices = Self.selectExactSubset(
            indices: mintProofIndices,
            amounts: { proofs[$0].proof.amount },
            target: amount
        ) {
            isOfflineExactSend = true
            let candidateProofs = exactIndices.map { proofs[$0].proof }
            let candidateToken = CashuToken(mintURL: targetMint, unit: unit, memo: memo, proofs: candidateProofs)
            // Validate wire size BEFORE mutating proof state so oversized tokens never lock funds.
            encoded = try Self.encodeTokenRespectingLimit(
                candidateToken,
                maxEncodedUTF8Bytes: maxEncodedUTF8Bytes
            )
            // Pure offline send — zero network traffic!
            for idx in exactIndices {
                proofs[idx].status = .pendingSend
                proofs[idx].sentTokenID = txID
            }
        } else {
            isOfflineExactSend = false
            // Snapshot available offline denominations synchronously BEFORE any `await`
            // so concurrent wallet mutations or panic wipes cannot invalidate indices.
            let singleAmounts = Array(Set(mintProofIndices.map { proofs[$0].proof.amount })).sorted()
            // Need mint swap to split change
            guard allowOnlineSplit else {
                throw CashuWalletError.exactOfflineChangeUnavailable(availableOfflineAmounts: singleAmounts)
            }

            // Ensure keyset fees are known for all candidate proofs so we select enough
            // inputs to cover `amount + NUT-02 input_fee_ppk`.
            var activeIndices = mintProofIndices
            let hasAllCachedFees = activeIndices.allSatisfy {
                cachedKeysetFees[targetMint]?[proofs[$0].proof.id] != nil
            }
            if !hasAllCachedFees {
                do {
                    let keysets = try await mintClient.fetchKeysets(mintURL: targetMint)
                    guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
                    var feeMap = cachedKeysetFees[targetMint] ?? [:]
                    var unitMap = cachedKeysetUnits[targetMint] ?? [:]
                    for ks in keysets {
                        feeMap[ks.id] = ks.inputFeePPK
                        if let normalizedUnit = ks.unit.trimmedOrNilIfEmpty?.lowercased() {
                            unitMap[ks.id] = normalizedUnit
                        }
                    }
                    cachedKeysetFees[targetMint] = feeMap
                    cachedKeysetUnits[targetMint] = unitMap
                } catch let error as CashuWalletError {
                    throw error
                } catch {
                    guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
                    if let mintError = error as? CashuMintError, !isDefinitiveRejection(mintError) {
                        throw CashuWalletError.exactOfflineChangeUnavailable(availableOfflineAmounts: singleAmounts)
                    }
                    throw CashuWalletError.mintSwapFailed(error.localizedDescription)
                }
                let refreshedLocked = pendingSwapInputIDs
                activeIndices = proofs.indices.filter {
                    proofs[$0].status == .unspent
                        && !refreshedLocked.contains(proofs[$0].id)
                        && proofs[$0].unit == unit
                        && proofs[$0].mintURL == targetMint
                }
            }

            let feeMap = cachedKeysetFees[targetMint] ?? [:]
            guard let cover = Self.selectMinimalCoverWithFees(
                indices: activeIndices,
                amounts: { proofs[$0].proof.amount },
                feePPK: { feeMap[proofs[$0].proof.id] ?? 0 },
                target: amount
            ) else {
                let allProofs = activeIndices.map { proofs[$0].proof }
                let totalSum = Self.saturatingSum(allProofs.map(\.amount))
                let totalFee = Self.computeInputFee(for: allProofs, feePPKByKeysetID: feeMap)
                throw CashuWalletError.insufficientBalance(
                    available: totalSum > totalFee ? totalSum - totalFee : 0,
                    requested: amount
                )
            }
            let coverIndices = cover.indices
            let inputs = coverIndices.map { proofs[$0].proof }
            guard let coverSum = Self.checkedSum(inputs.map(\.amount)) else {
                throw CashuWalletError.mintSwapFailed("Selected input proofs exceed maximum representable amount.")
            }
            guard Self.isSendFeeWithinSafetyLimit(fee: cover.fee, sendAmount: amount, inputTotal: coverSum) else {
                throw CashuWalletError.mintSwapFailed(
                    "Mint fee (\(cover.fee) \(unit)) exceeds safety limit for a \(amount) \(unit) transfer."
                )
            }
            let sendDenoms = CashuProtocol.splitAmountToDenominations(amount)

            // Pre-flight check the split token's compact size BEFORE contacting the mint.
            if let maxBytes = maxEncodedUTF8Bytes {
                let sampleKeysetID = inputs.first?.id ?? String(repeating: "0", count: 16)
                let sampleSecret = String(repeating: "0", count: 64)
                let sampleC = "02" + String(repeating: "0", count: 64)
                let dryRunToken = CashuToken(
                    mintURL: targetMint,
                    unit: unit,
                    memo: memo,
                    proofs: sendDenoms.map {
                        CashuProof(id: sampleKeysetID, amount: $0, secret: sampleSecret, C: sampleC, dleq: nil)
                    }
                )
                _ = try Self.encodeTokenRespectingLimit(dryRunToken, maxEncodedUTF8Bytes: maxBytes)
            }

            let freshProofs: [CashuProof]
            do {
                freshProofs = try await swapProofsWithMint(
                    mintURL: targetMint,
                    unit: unit,
                    inputProofs: inputs,
                    generation: gen,
                    origin: .onlineSplit
                ) { fee in
                    let (required, requiredOverflow) = amount.addingReportingOverflow(fee)
                    guard !requiredOverflow, coverSum >= required else {
                        throw CashuWalletError.insufficientBalance(
                            available: coverSum > fee ? coverSum - fee : 0,
                            requested: amount
                        )
                    }
                    guard Self.isSendFeeWithinSafetyLimit(fee: fee, sendAmount: amount, inputTotal: coverSum) else {
                        throw CashuWalletError.mintSwapFailed(
                            "Mint fee (\(fee) \(unit)) exceeds safety limit for a \(amount) \(unit) transfer."
                        )
                    }
                    let changeAmount = coverSum - required
                    let changeDenoms = changeAmount > 0 ? CashuProtocol.splitAmountToDenominations(changeAmount) : []
                    return sendDenoms + changeDenoms
                }
            } catch let error as CashuWalletError {
                throw error
            } catch {
                guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
                if let mintError = error as? CashuMintError, !isDefinitiveRejection(mintError) {
                    throw CashuWalletError.exactOfflineChangeUnavailable(availableOfflineAmounts: singleAmounts)
                }
                throw CashuWalletError.mintSwapFailed(error.localizedDescription)
            }

            guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }

            // Mark consumed input proofs spent
            let inputIDs = Set(inputs.map { StoredCashuProof.makeID(mintURL: targetMint, keysetID: $0.id, secret: $0.secret) })
            for i in proofs.indices where inputIDs.contains(proofs[i].id) {
                proofs[i].status = .spent
            }

            let outbound = Array(freshProofs.prefix(sendDenoms.count))
            let change = Array(freshProofs.dropFirst(sendDenoms.count))
            let outboundToken = CashuToken(mintURL: targetMint, unit: unit, memo: memo, proofs: outbound)
            do {
                encoded = try Self.encodeTokenRespectingLimit(
                    outboundToken,
                    maxEncodedUTF8Bytes: maxEncodedUTF8Bytes
                )
            } catch {
                // Mint swap already completed; retain all fresh proofs as spendable `.unspent` so no sats are lost.
                for p in freshProofs {
                    proofs.append(StoredCashuProof(
                        mintURL: targetMint,
                        unit: unit,
                        proof: p,
                        status: .unspent,
                        dleqVerifiedOffline: p.dleq != nil,
                        addedAt: now(),
                        sentTokenID: nil
                    ))
                }
                persistToDisk()
                throw error
            }

            for p in outbound {
                proofs.append(StoredCashuProof(
                    mintURL: targetMint,
                    unit: unit,
                    proof: p,
                    status: .pendingSend,
                    dleqVerifiedOffline: p.dleq != nil,
                    addedAt: now(),
                    sentTokenID: txID
                ))
            }
            for p in change {
                proofs.append(StoredCashuProof(
                    mintURL: targetMint,
                    unit: unit,
                    proof: p,
                    status: .unspent,
                    dleqVerifiedOffline: p.dleq != nil,
                    addedAt: now(),
                    sentTokenID: nil
                ))
            }
        }

        recordTransaction(
            CashuWalletTransaction(
                id: txID,
                direction: .sent,
                amount: amount,
                unit: unit,
                mintURL: targetMint,
                memo: memo,
                peerNickname: peerNickname,
                tokenString: encoded,
                timestamp: now(),
                state: .pendingRecipient
            )
        )
        guard persistToDisk() else {
            if isOfflineExactSend {
                proofs = savedProofs
                transactions = savedTransactions
            } else {
                for i in proofs.indices where proofs[i].sentTokenID == txID {
                    proofs[i].status = .unspent
                    proofs[i].sentTokenID = nil
                }
                transactions.removeAll { $0.id == txID }
            }
            throw CashuWalletError.storageUnavailable
        }
        return encoded
    }

    /// Reverts an unsent outbound token produced by `prepareSendToken` back to
    /// `.unspent` proofs and removes its pending send record.
    /// Must only be called when the encoded token was never transmitted.
    @discardableResult
    func cancelUnsentPreparedToken(_ rawToken: String) -> Bool {
        _ = reloadIfNeeded()
        guard !loadUnavailable else { return false }
        guard let txIndex = transactions.firstIndex(where: {
            $0.direction == .sent && $0.state == .pendingRecipient && $0.tokenString == rawToken
        }) else {
            return false
        }
        let tx = transactions[txIndex]
        let matchingIndices = proofs.indices.filter {
            proofs[$0].sentTokenID == tx.id && proofs[$0].status == .pendingSend
        }
        let lockedIDs = pendingSwapInputIDs.union(inFlightClaimProofIDs)
        guard !matchingIndices.isEmpty,
              matchingIndices.allSatisfy({ !lockedIDs.contains(proofs[$0].id) }),
              !proofs.contains(where: { $0.sentTokenID == tx.id && $0.status != .pendingSend }) else {
            return false
        }
        let savedProofs = proofs
        let savedTransactions = transactions
        for idx in matchingIndices {
            proofs[idx].status = .unspent
            proofs[idx].sentTokenID = nil
        }
        transactions.remove(at: txIndex)
        guard persistToDisk() else {
            proofs = savedProofs
            transactions = savedTransactions
            return false
        }
        return true
    }

    private static func encodeTokenRespectingLimit(
        _ token: CashuToken,
        maxEncodedUTF8Bytes: Int?
    ) throws -> String {
        let fullEncoded = try CashuProtocol.encodeV4Token(token)
        guard let maxBytes = maxEncodedUTF8Bytes, fullEncoded.utf8.count > maxBytes else {
            return fullEncoded
        }
        // Strip optional NUT-12 DLEQ metadata so single-proof tokens fit inside
        // BitChat's 255-byte private-message TLV frame.
        let compactProofs = token.proofs.map {
            CashuProof(id: $0.id, amount: $0.amount, secret: $0.secret, C: $0.C, dleq: nil)
        }
        let compactToken = CashuToken(
            mintURL: token.mintURL,
            unit: token.unit,
            memo: token.memo,
            proofs: compactProofs
        )
        let compactEncoded = try CashuProtocol.encodeV4Token(compactToken)
        guard compactEncoded.utf8.count <= maxBytes else {
            throw CashuWalletError.tokenExceedsMessageLimit(
                bytes: compactEncoded.utf8.count,
                limit: maxBytes
            )
        }
        return compactEncoded
    }

    // MARK: - Sync Pending Offline Claims & Reclaim Unclaimed Sends

    /// Flushes `.pendingClaim` proofs (swapping them with their mints into fresh `.unspent`
    /// proofs) and refreshes `.pendingSend` states via NUT-07 `/v1/checkstate`.
    /// Pass `respectingRecoveryBackoff` for automatic syncs (app activation), so a
    /// failing mint is not contacted each time; a manual Sync always retries.
    func syncPendingWithMints(respectingRecoveryBackoff: Bool = false) async {
        _ = reloadIfNeeded()
        guard !isSyncing, !loadUnavailable else { return }
        let gen = wipeGeneration
        isSyncing = true
        lastSyncError = nil
        defer { isSyncing = false }

        // 0. Recover any interrupted/ambiguous swaps via NUT-09 /v1/restore + NUT-07 /v1/checkstate
        await recoverPendingSwaps(generation: gen, respectingBackoff: respectingRecoveryBackoff)
        guard wipeGeneration == gen else { return }

        // 1. Swap pending offline claims per (mintURL, unit), isolating spent or
        //    rejected proofs first so one double-spent bearer token never blocks
        //    legitimate offline claims from settling.
        let lockedIDs = pendingSwapInputIDs.union(inFlightClaimProofIDs)
        let pendingClaims = proofs.filter { $0.status == .pendingClaim && !lockedIDs.contains($0.id) }
        let groupedClaims = Dictionary(grouping: pendingClaims) { "\($0.mintURL)|\($0.unit)" }
        for (_, entries) in groupedClaims {
            guard wipeGeneration == gen, let first = entries.first else { return }

            // Pre-check states via NUT-07 so already-spent offline proofs are quarantined
            // before constructing the batch swap.
            var candidates = entries
            let secretIDPairs = entries.map { (secret: $0.proof.secret, id: $0.id) }
            let yToEntryID: [String: String] = await Task.detached(priority: .userInitiated) {
                var map: [String: String] = [:]
                map.reserveCapacity(secretIDPairs.count)
                for pair in secretIDPairs {
                    if let y = try? CashuProtocol.secretPointY(for: pair.secret) {
                        map[y.hexEncodedString().lowercased()] = pair.id
                    }
                }
                return map
            }.value
            guard wipeGeneration == gen else { return }
            if !yToEntryID.isEmpty,
               let rawStates = try? await mintClient.checkStates(mintURL: first.mintURL, ys: Array(yToEntryID.keys)) {
                guard wipeGeneration == gen else { return }
                let states = CashuMintClient.normalizeCheckStates(rawStates)
                let activeLockedClaimIDs = pendingSwapInputIDs.union(inFlightClaimProofIDs)
                var spentIDs = Set<String>()
                var pendingAtMintIDs = Set<String>()
                for (yHex, state) in states {
                    guard let pid = yToEntryID[yHex] else { continue }
                    if state == .spent {
                        spentIDs.insert(pid)
                    } else if state == .pending {
                        pendingAtMintIDs.insert(pid)
                    }
                }
                if !spentIDs.isEmpty {
                    var spentEntries: [StoredCashuProof] = []
                    for i in proofs.indices
                        where spentIDs.contains(proofs[i].id)
                            && proofs[i].status == .pendingClaim
                            && !activeLockedClaimIDs.contains(proofs[i].id) {
                        spentEntries.append(proofs[i])
                        proofs[i].status = .spent
                    }
                    if !spentEntries.isEmpty {
                        reconcileOfflineClaimTransactions(
                            forEntries: spentEntries,
                            mintURL: first.mintURL,
                            unit: first.unit,
                            succeeded: false
                        )
                        if !persistToDisk() {
                            SecureLogger.warning("CashuWallet: failed to persist spent pending claim states", category: .session)
                        }
                    }
                }
                let livePendingClaimIDs = Set(
                    proofs.filter { $0.status == .pendingClaim && !activeLockedClaimIDs.contains($0.id) }.map(\.id)
                )
                candidates = entries.filter {
                    livePendingClaimIDs.contains($0.id)
                        && !spentIDs.contains($0.id)
                        && !pendingAtMintIDs.contains($0.id)
                }
                if candidates.isEmpty {
                    continue
                }
            }

            let swappedBatch = await swapPendingClaimEntries(
                candidates,
                mintURL: first.mintURL,
                unit: first.unit,
                generation: gen,
                quarantineOnDefinitiveRejection: candidates.count == 1
            )
            guard wipeGeneration == gen else { return }
            if !swappedBatch, candidates.count > 1 {
                // Batch was definitively rejected (e.g. an invalid/forged proof signature or race spend);
                // retry entries individually so valid claims settle and bad ones are quarantined.
                for single in candidates {
                    guard wipeGeneration == gen else { return }
                    _ = await swapPendingClaimEntries([single], mintURL: first.mintURL, unit: first.unit, generation: gen, quarantineOnDefinitiveRejection: true)
                }
            }
        }

        // 2. Refresh pendingSend states via NUT-07 (skip proofs locked by an active or unresolved reclaim swap)
        let sendLockedIDs = pendingSwapInputIDs.union(inFlightClaimProofIDs)
        let pendingSends = proofs.filter { $0.status == .pendingSend && !sendLockedIDs.contains($0.id) }
        let groupedSends = Dictionary(grouping: pendingSends, by: \.mintURL)
        for (mintURL, entries) in groupedSends {
            guard wipeGeneration == gen else { return }
            let sendSecretIDPairs = entries.map { (secret: $0.proof.secret, id: $0.id) }
            let yToProofID: [String: String] = await Task.detached(priority: .userInitiated) {
                var map: [String: String] = [:]
                map.reserveCapacity(sendSecretIDPairs.count)
                for pair in sendSecretIDPairs {
                    if let y = try? CashuProtocol.secretPointY(for: pair.secret) {
                        map[y.hexEncodedString().lowercased()] = pair.id
                    }
                }
                return map
            }.value
            guard wipeGeneration == gen else { return }
            guard !yToProofID.isEmpty else { continue }
            do {
                let rawStates = try await mintClient.checkStates(mintURL: mintURL, ys: Array(yToProofID.keys))
                guard wipeGeneration == gen else { return }
                let states = CashuMintClient.normalizeCheckStates(rawStates)
                let activeLockedSendIDs = pendingSwapInputIDs.union(inFlightClaimProofIDs)
                // Build O(1) index over live `.pendingSend` proofs once per mint batch
                // instead of scanning `proofs` inside the per-spent-proof loop.
                var pendingSendIndexByID: [String: Int] = [:]
                pendingSendIndexByID.reserveCapacity(entries.count)
                for idx in proofs.indices where proofs[idx].status == .pendingSend {
                    pendingSendIndexByID[proofs[idx].id] = idx
                }
                var changed = false
                var touchedTxIDs = Set<String>()
                for (yHex, state) in states where state == .spent {
                    if let pid = yToProofID[yHex],
                       !activeLockedSendIDs.contains(pid),
                       let idx = pendingSendIndexByID[pid],
                       proofs[idx].status == .pendingSend {
                        proofs[idx].status = .spent
                        if let txID = proofs[idx].sentTokenID {
                            touchedTxIDs.insert(txID)
                        }
                        changed = true
                    }
                }
                // Only mark an outgoing transfer confirmed once ALL of its proofs
                // are spent and no unresolved reclaim swap targets it; partially
                // redeemed transfers stay `.pendingRecipient` so the user can still
                // reclaim the unredeemed remainder.
                if !touchedTxIDs.isEmpty {
                    var remainingPendingTxIDs = Set<String>()
                    for proof in proofs where proof.status == .pendingSend {
                        if let txID = proof.sentTokenID {
                            remainingPendingTxIDs.insert(txID)
                        }
                    }
                    for txID in touchedTxIDs {
                        if !remainingPendingTxIDs.contains(txID),
                           !hasPendingReclaimWork(forTxID: txID),
                           let txIdx = transactions.firstIndex(where: { $0.id == txID && $0.state == .pendingRecipient }) {
                            transactions[txIdx].state = .confirmed
                        }
                    }
                }
                if changed { persistToDisk() }
            } catch {
                guard wipeGeneration == gen else { return }
                lastSyncError = error.localizedDescription
            }
        }
    }

    /// Reclaims an unclaimed outbound send transaction by swapping its `.pendingSend` proofs back into fresh `.unspent` proofs.
    func reclaimSentTransaction(id txID: String) async throws -> Int {
        _ = reloadIfNeeded()
        guard !loadUnavailable else { throw CashuWalletError.storageUnavailable }
        let gen = wipeGeneration
        let entries = proofs.filter { $0.status == .pendingSend && $0.sentTokenID == txID }
        guard let first = entries.first else {
            throw CashuWalletError.transactionNotReclaimable
        }
        let inputs = entries.map(\.proof)
        guard let amount = Self.checkedSum(inputs.map(\.amount)) else {
            throw CashuWalletError.mintSwapFailed("Transfer amount overflow.")
        }
        let fresh = try await swapProofsWithMint(
            mintURL: first.mintURL,
            unit: first.unit,
            inputProofs: inputs,
            generation: gen,
            origin: .reclaim,
            reclaimTransactionID: txID
        ) { fee in
            guard amount > fee else {
                throw CashuWalletError.mintSwapFailed(
                    "Transfer amount (\(amount) \(first.unit)) does not cover mint fee (\(fee) \(first.unit))."
                )
            }
            guard Self.isSwapFeeWithinSafetyLimit(fee: fee, totalAmount: amount) else {
                throw CashuWalletError.mintSwapFailed(
                    "Mint fee (\(fee) \(first.unit)) exceeds safety limit for \(amount) \(first.unit)."
                )
            }
            return CashuProtocol.splitAmountToDenominations(amount - fee)
        }
        guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }

        let reclaimedAmount = Self.saturatingSum(fresh.map(\.amount))
        let oldIDs = Set(entries.map(\.id))
        proofs.removeAll { oldIDs.contains($0.id) }
        recordClaimedInputProofs(inputs, mintURL: first.mintURL, unit: first.unit)
        proofs.append(contentsOf: fresh.map {
            StoredCashuProof(
                mintURL: first.mintURL,
                unit: first.unit,
                proof: $0,
                status: .unspent,
                dleqVerifiedOffline: $0.dleq != nil,
                addedAt: now(),
                sentTokenID: nil
            )
        })
        if let txIdx = transactions.firstIndex(where: { $0.id == txID }) {
            transactions[txIdx].state = .failed
        }
        recordTransaction(
            CashuWalletTransaction(
                id: UUID().uuidString,
                direction: .reclaimed,
                amount: reclaimedAmount,
                unit: first.unit,
                mintURL: first.mintURL,
                memo: nil,
                peerNickname: nil,
                tokenString: nil,
                timestamp: now(),
                state: .confirmed
            )
        )
        persistToDisk()
        return reclaimedAmount
    }

}
