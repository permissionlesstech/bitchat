//
// CashuWalletStore+ProofSelection.swift
// bitchat
//
// Mint selection, exact-subset / fee-aware cover proof selection, and
// transaction history bookkeeping for CashuWalletStore.
//
// This is free and unencumbered software released into the public domain.
//

import Foundation

extension CashuWalletStore {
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
            guard let cover = Self.selectMinimalCoverWithFees(
                indices: Array(entries.indices),
                amounts: { entries[$0].proof.amount },
                feePPK: { feeMap[entries[$0].proof.id] ?? 0 },
                target: amount
            ) else {
                return false
            }
            let coverSum = Self.saturatingSum(cover.indices.map { entries[$0].proof.amount })
            return Self.isSendFeeWithinSafetyLimit(fee: cover.fee, sendAmount: amount, inputTotal: coverSum)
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

    /// Maximum percentage of the swapped or sent amount a mint fee may consume
    /// automatically without user confirmation. Fees of 0 or 1 base unit are
    /// always permitted (when covered) to accommodate NUT-02 ceiling rounding
    /// on small proofs (e.g. 100 ppk on a 4-sat proof rounds up to 1 sat).
    static let maxAutomaticSwapFeePercent = 10

    /// Validates that a claim/reclaim swap fee does not consume an excessive
    /// fraction of `totalAmount`.
    static func isSwapFeeWithinSafetyLimit(fee: Int, totalAmount: Int) -> Bool {
        guard fee >= 0, totalAmount > 0, totalAmount > fee else { return false }
        if fee <= 1 { return true }
        return isFeeWithinPercent(fee: fee, basis: totalAmount, maxPercent: maxAutomaticSwapFeePercent)
    }

    /// Validates that an online-split send fee does not consume an excessive
    /// fraction of either the send amount or the selected input cover sum.
    static func isSendFeeWithinSafetyLimit(fee: Int, sendAmount: Int, inputTotal: Int) -> Bool {
        guard fee >= 0, sendAmount > 0, inputTotal > 0 else { return false }
        let (required, overflow) = sendAmount.addingReportingOverflow(fee)
        guard !overflow, inputTotal >= required else { return false }
        if fee <= 1 { return true }
        return isFeeWithinPercent(fee: fee, basis: sendAmount, maxPercent: maxAutomaticSwapFeePercent)
            && isFeeWithinPercent(fee: fee, basis: inputTotal, maxPercent: maxAutomaticSwapFeePercent)
    }

    private static func isFeeWithinPercent(fee: Int, basis: Int, maxPercent: Int) -> Bool {
        let (lhs, lhsOverflow) = fee.multipliedReportingOverflow(by: 100)
        let (rhs, rhsOverflow) = basis.multipliedReportingOverflow(by: maxPercent)
        if lhsOverflow || rhsOverflow {
            return (fee / maxPercent) <= (basis / 100)
        }
        return lhs <= rhs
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

    /// Adds a row for each unclaimed send that has proofs but no row, because the
    /// Reclaim button is on the row. Stealth Mode saves no rows. A new row holds only
    /// what the saved proofs hold: no memo, nickname or token string.
    static func addingMissingReclaimRows(
        to history: [CashuWalletTransaction],
        proofs: [StoredCashuProof]
    ) -> [CashuWalletTransaction] {
        let knownIDs = Set(history.map(\.id))
        let unclaimed = Dictionary(grouping: proofs.filter { $0.status == .pendingSend }, by: \.sentTokenID)
        let missing = unclaimed.compactMap { sentID, entries -> CashuWalletTransaction? in
            guard let sentID, !knownIDs.contains(sentID), let first = entries.first else { return nil }
            return CashuWalletTransaction(
                id: sentID,
                direction: .sent,
                amount: saturatingSum(entries.map(\.proof.amount)),
                unit: first.unit,
                mintURL: first.mintURL,
                memo: nil,
                peerNickname: nil,
                tokenString: nil,
                timestamp: first.addedAt,
                state: .pendingRecipient
            )
        }
        return history + missing.sorted { ($0.timestamp, $0.id) > ($1.timestamp, $1.id) }
    }

}
