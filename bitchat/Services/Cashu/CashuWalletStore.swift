//
// CashuWalletStore.swift
// bitchat
//
// Native offline-capable Cashu ecash pocket wallet.
//
// - Stores proofs encrypted at rest (`AppSupport/cashu/wallet.sealed`) with a
//   256-bit ChaChaPoly key in the Keychain (`identity_cashuWalletEncryptionKey`).
// - Works 100% offline over Bluetooth: claims bearer tokens immediately as
//   `.pendingClaim` (verifying NUT-12 DLEQ when mint keys are cached) and
//   selects exact proof subsets for offline sending without touching a mint.
// - Automatically upgrades `.pendingClaim` proofs to fresh `.unspent` proofs
//   via NUT-03 `/v1/swap` over Tor when online, and supports NUT-07 reclaiming
//   of unclaimed outbound tokens.
// - Fails closed on locked Keychain and wipes synchronously on panic wipe.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Combine
import CryptoKit
import Foundation
import Security

@MainActor
final class CashuWalletStore: ObservableObject {
    static let shared = CashuWalletStore()

    static let keyAccount = "cashuWalletEncryptionKey"
    static let storeSubdir = "cashu"
    static let storeFilename = "wallet.sealed"
    static let maxTransactions = 250
    static let maxClaimedInputProofIDs = 2000

    struct PendingSwapOutputDraft: Codable, Equatable, Sendable {
        let amount: Int
        let keysetID: String
        let secret: String
        let blindingFactorHex: String
        let blindedMessageB_: String

        var blindedMessage: CashuBlindedMessage {
            CashuBlindedMessage(amount: amount, id: keysetID, B_: blindedMessageB_)
        }
    }

    enum SwapOrigin: String, Codable, Equatable, Sendable {
        case claim
        case onlineSplit
        case reclaim
    }

    /// Durable pre-swap journal persisted BEFORE sending `POST /v1/swap` to a mint.
    /// If the swap response is lost or the app crashes mid-flight, `recoverPendingSwaps`
    /// recovers the fresh outputs via NUT-09 `/v1/restore` or verifies inputs via NUT-07.
    struct PendingSwapIntent: Codable, Equatable, Sendable {
        let id: String
        let mintURL: String
        let unit: String
        let keysetID: String
        let inputProofs: [CashuProof]
        let drafts: [PendingSwapOutputDraft]
        let createdAt: Date
        let origin: SwapOrigin?
        let claimTransactionID: String?
        let reclaimTransactionID: String?
    }

    struct Snapshot: Codable, Equatable {
        static let currentVersion = 1
        let version: Int
        var proofs: [StoredCashuProof]
        /// mintURL -> keysetID -> amount -> 66-hex compressed pubkey
        var cachedKeysets: [String: [String: [Int: String]]]
        /// mintURL -> keysetID -> NUT-02 input_fee_ppk
        var cachedKeysetFees: [String: [String: Int]]
        var transactions: [CashuWalletTransaction]
        var pendingSwaps: [PendingSwapIntent]
        /// Original input proof IDs (`mintURL|keysetID|secret`) already swapped online
        /// so retrying a partially failed multi-mint V3 token skips completed entries.
        var claimedInputProofIDs: [String]

        init(
            version: Int = currentVersion,
            proofs: [StoredCashuProof] = [],
            cachedKeysets: [String: [String: [Int: String]]] = [:],
            cachedKeysetFees: [String: [String: Int]] = [:],
            transactions: [CashuWalletTransaction] = [],
            pendingSwaps: [PendingSwapIntent] = [],
            claimedInputProofIDs: [String] = []
        ) {
            self.version = version
            self.proofs = proofs
            self.cachedKeysets = cachedKeysets
            self.cachedKeysetFees = cachedKeysetFees
            self.transactions = transactions
            self.pendingSwaps = pendingSwaps
            self.claimedInputProofIDs = claimedInputProofIDs
        }

        private enum CodingKeys: String, CodingKey {
            case version, proofs, cachedKeysets, cachedKeysetFees, transactions, pendingSwaps, claimedInputProofIDs
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(Int.self, forKey: .version)
            proofs = try c.decode([StoredCashuProof].self, forKey: .proofs)
            cachedKeysets = try c.decode([String: [String: [Int: String]]].self, forKey: .cachedKeysets)
            cachedKeysetFees = try c.decodeIfPresent([String: [String: Int]].self, forKey: .cachedKeysetFees) ?? [:]
            transactions = try c.decode([CashuWalletTransaction].self, forKey: .transactions)
            pendingSwaps = try c.decodeIfPresent([PendingSwapIntent].self, forKey: .pendingSwaps) ?? []
            claimedInputProofIDs = try c.decodeIfPresent([String].self, forKey: .claimedInputProofIDs) ?? []
        }
    }

    @Published var proofs: [StoredCashuProof] = [] {
        didSet { invalidateClaimLookupCache() }
    }
    @Published var transactions: [CashuWalletTransaction] = [] {
        didSet { invalidateClaimLookupCache() }
    }
    var pendingSwaps: [PendingSwapIntent] = [] {
        didSet { invalidateClaimLookupCache() }
    }
    var claimedInputProofIDs: [String] = [] {
        didSet { invalidateClaimLookupCache() }
    }
    /// Lazily rebuilt O(1) lookup indexes backing `isTokenClaimed(_:)` so
    /// SwiftUI `PaymentChipView` renders never re-decode CBOR/JSON on scroll.
    var claimLookupVersion: UInt64 = 0
    var claimIndexBuiltVersion: UInt64 = UInt64.max
    var cachedKnownProofIDs: Set<String> = []
    var cachedReceivedTokenStrings: Set<String> = []
    var tokenClaimedCache: [String: (version: UInt64, claimed: Bool)] = [:]
    static let maxTokenClaimedCacheEntries = 512

    func invalidateClaimLookupCache() {
        claimLookupVersion &+= 1
        if tokenClaimedCache.count > Self.maxTokenClaimedCacheEntries {
            tokenClaimedCache.removeAll(keepingCapacity: true)
        }
    }
    /// In-flight swap input proof IDs reserved synchronously BEFORE any network
    /// `await` so concurrent `/pay` or reclaim tasks cannot select the same proofs.
    var reservedProofIDs: Set<String> = [] {
        didSet { invalidateClaimLookupCache() }
    }
    /// In-flight claim proof IDs reserved synchronously across ALL mint entries of a
    /// `claimToken` call before any network `await` so concurrent multi-mint claims
    /// cannot race on later entries while earlier mints are mid-swap.
    var inFlightClaimProofIDs: Set<String> = [] {
        didSet { invalidateClaimLookupCache() }
    }
    /// IDs of `PendingSwapIntent` entries currently owned by a live `swapProofsWithMint`
    /// task so `recoverPendingSwaps` never races with an in-flight online swap.
    var activeSwapIntentIDs: Set<String> = []
    @Published var isSyncing: Bool = false
    @Published var lastSyncError: String?

    var cachedKeysets: [String: [String: [Int: String]]] = [:]
    var cachedKeysetFees: [String: [String: Int]] = [:]
    let keychain: KeychainManagerProtocol
    let fileStore: AppSupportFileStore
    let mintClient: CashuMintClientProtocol
    let now: () -> Date
    var encryptionKey: SymmetricKey?
    var loadUnavailable = false
    var wipeGeneration: UInt64 = 0

    init(
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        fileStore: AppSupportFileStore? = nil,
        mintClient: CashuMintClientProtocol = CashuMintClient.shared,
        now: @escaping () -> Date = Date.init
    ) {
        self.keychain = keychain
        self.fileStore = fileStore ?? AppSupportFileStore(
            subdirectory: Self.storeSubdir,
            fileName: Self.storeFilename,
            protection: .untilFirstUserAuthentication
        )
        self.mintClient = mintClient
        self.now = now
        loadFromDisk()
    }

    // MARK: - Balances & Queries

    var pendingSwapInputIDs: Set<String> {
        var ids = reservedProofIDs
        for intent in pendingSwaps {
            for proof in intent.inputProofs {
                ids.insert("\(intent.mintURL)|\(proof.id)|\(proof.secret)")
            }
        }
        return ids
    }

    /// Offline-claimed proofs waiting for an online mint swap.
    var pendingClaimBalancesByUnit: [String: Int] {
        var totals: [String: Int] = [:]
        for entry in proofs where entry.status == .pendingClaim {
            totals[entry.unit, default: 0] += entry.proof.amount
        }
        return totals
    }

    /// Total spendable balance for a given unit (and optional mint).
    func spendableBalance(unit: String = "sat", mintURL: String? = nil) -> Int {
        let lockedIDs = pendingSwapInputIDs
        return proofs
            .filter {
                $0.status == .unspent
                    && !lockedIDs.contains($0.id)
                    && $0.unit == unit
                    && (mintURL == nil || $0.mintURL == mintURL)
            }
            .reduce(0) { $0 + $1.proof.amount }
    }

    /// Known mints currently holding unspent or pending proofs.
    var activeMintURLs: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for entry in proofs where entry.status == .unspent || entry.status == .pendingClaim {
            if seen.insert(entry.mintURL).inserted {
                ordered.append(entry.mintURL)
            }
        }
        return ordered
    }

    /// Checks whether every proof in a given bearer token string has already been claimed into this wallet.
    /// Uses O(1) version-indexed memoization so repeated SwiftUI `body` evaluations never re-decode CBOR/JSON.
    func isTokenClaimed(_ rawToken: String) -> Bool {
        if let cached = tokenClaimedCache[rawToken], cached.version == claimLookupVersion {
            return cached.claimed
        }
        if claimIndexBuiltVersion != claimLookupVersion {
            var known = Set<String>()
            let pendingIDs = pendingSwapInputIDs
            known.reserveCapacity(proofs.count + claimedInputProofIDs.count + pendingIDs.count + reservedProofIDs.count)
            for proof in proofs {
                known.insert(proof.id)
            }
            for id in claimedInputProofIDs {
                known.insert(id)
            }
            known.formUnion(pendingIDs)
            known.formUnion(reservedProofIDs)
            var received = Set<String>()
            for tx in transactions where tx.direction == .received {
                if let tokenString = tx.tokenString {
                    received.insert(tokenString)
                }
            }
            cachedKnownProofIDs = known
            cachedReceivedTokenStrings = received
            claimIndexBuiltVersion = claimLookupVersion
        }
        if tokenClaimedCache.count >= Self.maxTokenClaimedCacheEntries {
            tokenClaimedCache.removeAll(keepingCapacity: true)
        }
        // Fast O(1) check before touching CBOR/JSON decoding.
        if cachedReceivedTokenStrings.contains(rawToken) {
            tokenClaimedCache[rawToken] = (claimLookupVersion, true)
            return true
        }
        guard let decoded = try? CashuProtocol.decodeTokens(from: rawToken), !decoded.isEmpty else {
            tokenClaimedCache[rawToken] = (claimLookupVersion, false)
            return false
        }
        let knownIDs = cachedKnownProofIDs
        let allProofsStored = decoded.allSatisfy { token in
            !token.proofs.isEmpty && token.proofs.allSatisfy { proof in
                knownIDs.contains("\(token.mintURL)|\(proof.id)|\(proof.secret)")
            }
        }
        tokenClaimedCache[rawToken] = (claimLookupVersion, allProofsStored)
        return allProofsStored
    }

    /// Pre-caches a mint's keyset public keys for offline NUT-12 DLEQ verification and NUT-03 swaps.
    func cacheKeyset(mintURL: String, keysetID: String, keys: [Int: String]) {
        cachedKeysets[mintURL, default: [:]][keysetID] = keys
        persistToDisk()
    }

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
        attemptOnlineSwap: Bool = true
    ) async throws -> CashuClaimOutcome {
        guard !loadUnavailable else { throw CashuWalletError.storageUnavailable }
        let gen = wipeGeneration

        let decodedTokens: [CashuToken]
        do {
            decodedTokens = try CashuProtocol.decodeTokens(from: rawToken)
        } catch {
            throw CashuWalletError.invalidToken
        }
        guard let firstToken = decodedTokens.first,
              decodedTokens.allSatisfy({ !$0.proofs.isEmpty && $0.unit == firstToken.unit }) else {
            throw CashuWalletError.invalidToken
        }

        // Deduplicate per entry (against stored proofs, previously swapped inputs,
        // ambiguous in-flight/pending swap intents, and earlier proofs within the
        // same incoming token) and validate aggregate sum with checked arithmetic.
        var knownIDs = Set(proofs.map(\.id))
            .union(claimedInputProofIDs)
            .union(pendingSwapInputIDs)
            .union(reservedProofIDs)
            .union(inFlightClaimProofIDs)
        var seenSecrets = Set(proofs.map { "\($0.mintURL)|\($0.proof.secret)" })
        for intent in pendingSwaps {
            for input in intent.inputProofs {
                seenSecrets.insert("\(intent.mintURL)|\(input.secret)")
            }
        }
        var entriesToClaim: [(token: CashuToken, newProofs: [CashuProof], amount: Int)] = []
        var totalClaimAmount = 0
        for token in decodedTokens {
            var newProofs: [CashuProof] = []
            for proof in token.proofs {
                let proofID = "\(token.mintURL)|\(proof.id)|\(proof.secret)"
                let secretKey = "\(token.mintURL)|\(proof.secret)"
                guard knownIDs.insert(proofID).inserted,
                      seenSecrets.insert(secretKey).inserted else {
                    continue
                }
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
        if entriesToClaim.isEmpty {
            return .alreadyClaimed
        }

        // Synchronously claim all decoded proof IDs across EVERY mint entry before
        // any network `await` so a concurrent `claimToken` on a multi-mint token
        // cannot race onto later mints while an earlier mint is awaiting a swap.
        let claimReservationIDs: [String] = entriesToClaim.flatMap { item in
            item.newProofs.map { "\(item.token.mintURL)|\($0.id)|\($0.secret)" }
        }
        for pid in claimReservationIDs {
            inFlightClaimProofIDs.insert(pid)
        }
        defer {
            if wipeGeneration == gen {
                for pid in claimReservationIDs {
                    inFlightClaimProofIDs.remove(pid)
                }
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
            let host = token.mintHost ?? token.mintURL
            if seenHosts.insert(host).inserted {
                uniqueHosts.append(host)
            }
            let entryDLEQVerified = newProofs.allSatisfy { proof in
                guard let pubHex = cachedKeysets[token.mintURL]?[proof.id]?[proof.amount],
                      let pubData = Data(hexString: pubHex) else {
                    return false
                }
                return CashuProtocol.verifyDLEQ(proof: proof, mintPublicKey: pubData)
            }
            allDLEQVerified = allDLEQVerified && entryDLEQVerified
            let isLastEntry = index == entriesToClaim.count - 1
            let txTokenString: String? = isLastEntry ? rawToken : nil
            let entryTxID = UUID().uuidString

            var handledEntry = false
            if attemptOnlineSwap {
                do {
                    let swapped = try await swapProofsWithMint(
                        mintURL: token.mintURL,
                        unit: token.unit,
                        inputProofs: newProofs,
                        generation: gen,
                        origin: .claim,
                        claimTransactionID: entryTxID
                    ) { fee in
                        let netAmount = amount - fee
                        guard netAmount > 0 else {
                            throw CashuWalletError.mintSwapFailed(
                                "Token amount (\(amount) \(token.unit)) does not cover mint fee (\(fee) \(token.unit))."
                            )
                        }
                        return CashuProtocol.splitAmountToDenominations(netAmount)
                    }
                    guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
                    let netReceived = swapped.reduce(0) { $0 + $1.amount }
                    totalNetClaimAmount += netReceived
                    let stamped = swapped.map {
                        StoredCashuProof(
                            mintURL: token.mintURL,
                            unit: token.unit,
                            proof: $0,
                            status: .unspent,
                            dleqVerifiedOffline: true,
                            addedAt: now(),
                            sentTokenID: nil
                        )
                    }
                    proofs.append(contentsOf: stamped)
                    recordClaimedInputProofs(newProofs, mintURL: token.mintURL)
                    recordTransaction(
                        CashuWalletTransaction(
                            id: entryTxID,
                            direction: .received,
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
                guard persistToDisk() else {
                    proofs = savedProofs
                    transactions = savedTransactions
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
        guard !loadUnavailable else { throw CashuWalletError.storageUnavailable }
        guard amount > 0 else { throw CashuProtocolError.invalidAmount }
        let gen = wipeGeneration

        let targetMint: String
        if let requestedMintURL {
            targetMint = requestedMintURL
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
        let available = mintProofIndices.reduce(0) { $0 + proofs[$1].proof.amount }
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
                    for ks in keysets {
                        feeMap[ks.id] = ks.inputFeePPK
                    }
                    cachedKeysetFees[targetMint] = feeMap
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
                let totalSum = allProofs.reduce(0) { $0 + $1.amount }
                let totalFee = Self.computeInputFee(for: allProofs, feePPKByKeysetID: feeMap)
                throw CashuWalletError.insufficientBalance(
                    available: max(0, totalSum - totalFee),
                    requested: amount
                )
            }
            let coverIndices = cover.indices
            let inputs = coverIndices.map { proofs[$0].proof }
            let coverSum = inputs.reduce(0) { $0 + $1.amount }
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
                    let changeAmount = coverSum - amount - fee
                    guard changeAmount >= 0 else {
                        throw CashuWalletError.insufficientBalance(
                            available: max(0, coverSum - fee),
                            requested: amount
                        )
                    }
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
            let inputIDs = Set(inputs.map { "\(targetMint)|\($0.id)|\($0.secret)" })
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
                        dleqVerifiedOffline: true,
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
                    dleqVerifiedOffline: true,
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
                    dleqVerifiedOffline: true,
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
    func syncPendingWithMints() async {
        guard !isSyncing, !loadUnavailable else { return }
        let gen = wipeGeneration
        isSyncing = true
        lastSyncError = nil
        defer { isSyncing = false }

        // 0. Recover any interrupted/ambiguous swaps via NUT-09 /v1/restore + NUT-07 /v1/checkstate
        await recoverPendingSwaps(generation: gen)
        guard wipeGeneration == gen else { return }

        // 1. Swap pending offline claims per (mintURL, unit), isolating spent or
        //    rejected proofs first so one double-spent bearer token never blocks
        //    legitimate offline claims from settling.
        let lockedIDs = pendingSwapInputIDs.union(reservedProofIDs)
        let pendingClaims = proofs.filter { $0.status == .pendingClaim && !lockedIDs.contains($0.id) }
        let groupedClaims = Dictionary(grouping: pendingClaims) { "\($0.mintURL)|\($0.unit)" }
        for (_, entries) in groupedClaims {
            guard wipeGeneration == gen, let first = entries.first else { return }

            // Pre-check states via NUT-07 so already-spent offline proofs are quarantined
            // before constructing the batch swap.
            var candidates = entries
            var yToEntryID: [String: String] = [:]
            for entry in entries {
                if let y = try? CashuProtocol.secretPointY(for: entry.proof.secret) {
                    yToEntryID[y.hexEncodedString().lowercased()] = entry.id
                }
            }
            if !yToEntryID.isEmpty,
               let rawStates = try? await mintClient.checkStates(mintURL: first.mintURL, ys: Array(yToEntryID.keys)) {
                guard wipeGeneration == gen else { return }
                let states = CashuMintClient.normalizeCheckStates(rawStates)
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
                    let spentEntries = entries.filter { spentIDs.contains($0.id) }
                    for i in proofs.indices where spentIDs.contains(proofs[i].id) {
                        proofs[i].status = .spent
                    }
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
                candidates = entries.filter { !spentIDs.contains($0.id) && !pendingAtMintIDs.contains($0.id) }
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
        let sendLockedIDs = pendingSwapInputIDs.union(reservedProofIDs)
        let pendingSends = proofs.filter { $0.status == .pendingSend && !sendLockedIDs.contains($0.id) }
        let groupedSends = Dictionary(grouping: pendingSends, by: \.mintURL)
        for (mintURL, entries) in groupedSends {
            guard wipeGeneration == gen else { return }
            var yToProofID: [String: String] = [:]
            for entry in entries {
                if let y = try? CashuProtocol.secretPointY(for: entry.proof.secret) {
                    yToProofID[y.hexEncodedString().lowercased()] = entry.id
                }
            }
            guard !yToProofID.isEmpty else { continue }
            do {
                let rawStates = try await mintClient.checkStates(mintURL: mintURL, ys: Array(yToProofID.keys))
                guard wipeGeneration == gen else { return }
                let states = CashuMintClient.normalizeCheckStates(rawStates)
                let activeLockedSendIDs = pendingSwapInputIDs.union(reservedProofIDs)
                var changed = false
                var touchedTxIDs = Set<String>()
                for (yHex, state) in states where state == .spent {
                    if let pid = yToProofID[yHex],
                       !activeLockedSendIDs.contains(pid),
                       let idx = proofs.firstIndex(where: { $0.id == pid && $0.status == .pendingSend }) {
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
                for txID in touchedTxIDs {
                    let hasRemainingPending = proofs.contains {
                        $0.sentTokenID == txID && $0.status == .pendingSend
                    }
                    if !hasRemainingPending,
                       !hasPendingReclaimWork(forTxID: txID),
                       let txIdx = transactions.firstIndex(where: { $0.id == txID && $0.state == .pendingRecipient }) {
                        transactions[txIdx].state = .confirmed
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
        guard !loadUnavailable else { throw CashuWalletError.storageUnavailable }
        let gen = wipeGeneration
        let entries = proofs.filter { $0.status == .pendingSend && $0.sentTokenID == txID }
        guard let first = entries.first else {
            throw CashuWalletError.transactionNotReclaimable
        }
        let inputs = entries.map(\.proof)
        let amount = inputs.reduce(0) { $0 + $1.amount }
        let fresh = try await swapProofsWithMint(
            mintURL: first.mintURL,
            unit: first.unit,
            inputProofs: inputs,
            generation: gen,
            origin: .reclaim,
            reclaimTransactionID: txID
        ) { fee in
            let netAmount = amount - fee
            guard netAmount > 0 else {
                throw CashuWalletError.mintSwapFailed(
                    "Transfer amount (\(amount) \(first.unit)) does not cover mint fee (\(fee) \(first.unit))."
                )
            }
            return CashuProtocol.splitAmountToDenominations(netAmount)
        }
        guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }

        let reclaimedAmount = fresh.reduce(0) { $0 + $1.amount }
        let oldIDs = Set(entries.map(\.id))
        for i in proofs.indices where oldIDs.contains(proofs[i].id) {
            proofs[i].status = .spent
        }
        recordClaimedInputProofs(inputs, mintURL: first.mintURL)
        proofs.append(contentsOf: fresh.map {
            StoredCashuProof(
                mintURL: first.mintURL,
                unit: first.unit,
                proof: $0,
                status: .unspent,
                dleqVerifiedOffline: true,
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

    // MARK: - Panic Wipe

    func wipe() {
        wipeGeneration &+= 1
        proofs.removeAll(keepingCapacity: false)
        transactions.removeAll(keepingCapacity: false)
        pendingSwaps.removeAll(keepingCapacity: false)
        claimedInputProofIDs.removeAll(keepingCapacity: false)
        reservedProofIDs.removeAll(keepingCapacity: false)
        inFlightClaimProofIDs.removeAll(keepingCapacity: false)
        activeSwapIntentIDs.removeAll(keepingCapacity: false)
        cachedKeysets.removeAll(keepingCapacity: false)
        cachedKeysetFees.removeAll(keepingCapacity: false)
        cachedKnownProofIDs.removeAll(keepingCapacity: false)
        cachedReceivedTokenStrings.removeAll(keepingCapacity: false)
        tokenClaimedCache.removeAll(keepingCapacity: false)
        claimIndexBuiltVersion = UInt64.max
        encryptionKey = nil
        loadUnavailable = false
        lastSyncError = nil
        fileStore.removeIgnoringErrors()
        _ = keychain.deleteIdentityKey(forKey: Self.keyAccount)
    }

}
