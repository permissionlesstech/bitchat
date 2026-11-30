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

enum StoredProofStatus: String, Codable, Equatable, Sendable {
    /// Confirmed unspent proof owned exclusively by this wallet (freshly swapped or minted).
    case unspent
    /// Received offline; bearer proof saved locally and awaiting online NUT-03 swap to lock ownership.
    case pendingClaim
    /// Sent as a bearer token; can be reclaimed via NUT-07 + NUT-03 if recipient hasn't redeemed it.
    case pendingSend
    /// Confirmed spent or swapped away.
    case spent
}

struct StoredCashuProof: Codable, Equatable, Identifiable, Sendable {
    var id: String { "\(mintURL)|\(proof.id)|\(proof.secret)" }
    let mintURL: String
    let unit: String
    let proof: CashuProof
    var status: StoredProofStatus
    var dleqVerifiedOffline: Bool
    let addedAt: Date
    var sentTokenID: String?
}

struct CashuWalletTransaction: Codable, Equatable, Identifiable, Sendable {
    enum Direction: String, Codable, Equatable, Sendable {
        case received
        case sent
        case reclaimed
    }

    enum State: String, Codable, Equatable, Sendable {
        case confirmed
        case pendingOffline
        case pendingRecipient
        case failed
    }

    let id: String
    let direction: Direction
    let amount: Int
    let unit: String
    let mintURL: String
    let memo: String?
    let peerNickname: String?
    let tokenString: String?
    let timestamp: Date
    var state: State

    var mintHost: String {
        URL(string: mintURL)?.host?.lowercased() ?? mintURL
    }
}

enum CashuClaimOutcome: Equatable, Sendable {
    case claimedOnline(amount: Int, unit: String, mintHost: String)
    case savedOfflinePendingSwap(amount: Int, unit: String, mintHost: String, dleqVerified: Bool)
    case alreadyClaimed
}

enum CashuWalletError: Error, Equatable, LocalizedError {
    case invalidToken
    case insufficientBalance(available: Int, requested: Int)
    case exactOfflineChangeUnavailable(availableOfflineAmounts: [Int])
    case tokenExceedsMessageLimit(bytes: Int, limit: Int)
    case storageUnavailable
    case mintSwapFailed(String)
    case transactionNotReclaimable

    var errorDescription: String? {
        switch self {
        case .invalidToken:
            return "That doesn't look like a valid Cashu token."
        case .insufficientBalance(let available, let requested):
            return "Insufficient balance (\(available) available, \(requested) requested)."
        case .exactOfflineChangeUnavailable(let amounts):
            let sample = amounts.prefix(5).map(String.init).joined(separator: ", ")
            return "Offline exact change unavailable. Connect to split, or send an exact amount (\(sample))."
        case .tokenExceedsMessageLimit(let bytes, let limit):
            return "Token is too large for private chat (\(bytes)B / \(limit)B limit). Create & copy it from Pocket Wallet instead."
        case .storageUnavailable:
            return "Wallet storage is temporarily locked."
        case .mintSwapFailed(let reason):
            return "Mint swap failed: \(reason)"
        case .transactionNotReclaimable:
            return "This transfer cannot be reclaimed."
        }
    }
}

@MainActor
final class CashuWalletStore: ObservableObject {
    static let shared = CashuWalletStore()

    private static let keyAccount = "cashuWalletEncryptionKey"
    private static let storeSubdir = "cashu"
    private static let storeFilename = "wallet.sealed"
    private static let maxTransactions = 250
    private static let maxClaimedInputProofIDs = 2000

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

    @Published private(set) var proofs: [StoredCashuProof] = [] {
        didSet { invalidateClaimLookupCache() }
    }
    @Published private(set) var transactions: [CashuWalletTransaction] = [] {
        didSet { invalidateClaimLookupCache() }
    }
    private(set) var pendingSwaps: [PendingSwapIntent] = []
    private var claimedInputProofIDs: [String] = [] {
        didSet { invalidateClaimLookupCache() }
    }
    /// Lazily rebuilt O(1) lookup indexes backing `isTokenClaimed(_:)` so
    /// SwiftUI `PaymentChipView` renders never re-decode CBOR/JSON on scroll.
    private var claimLookupVersion: UInt64 = 0
    private var claimIndexBuiltVersion: UInt64 = UInt64.max
    private var cachedKnownProofIDs: Set<String> = []
    private var cachedReceivedTokenStrings: Set<String> = []
    private var tokenClaimedCache: [String: (version: UInt64, claimed: Bool)] = [:]
    private static let maxTokenClaimedCacheEntries = 512

    private func invalidateClaimLookupCache() {
        claimLookupVersion &+= 1
        if tokenClaimedCache.count > Self.maxTokenClaimedCacheEntries {
            tokenClaimedCache.removeAll(keepingCapacity: true)
        }
    }
    /// In-flight swap input proof IDs reserved synchronously BEFORE any network
    /// `await` so concurrent `/pay` or reclaim tasks cannot select the same proofs.
    private var reservedProofIDs: Set<String> = []
    /// IDs of `PendingSwapIntent` entries currently owned by a live `swapProofsWithMint`
    /// task so `recoverPendingSwaps` never races with an in-flight online swap.
    private var activeSwapIntentIDs: Set<String> = []
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var lastSyncError: String?

    private var cachedKeysets: [String: [String: [Int: String]]] = [:]
    private var cachedKeysetFees: [String: [String: Int]] = [:]
    private let keychain: KeychainManagerProtocol
    private let fileStore: AppSupportFileStore
    private let mintClient: CashuMintClientProtocol
    private let now: () -> Date
    private var encryptionKey: SymmetricKey?
    private var loadUnavailable = false
    private var wipeGeneration: UInt64 = 0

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

    private var pendingSwapInputIDs: Set<String> {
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
            known.reserveCapacity(proofs.count + claimedInputProofIDs.count)
            for proof in proofs {
                known.insert(proof.id)
            }
            for id in claimedInputProofIDs {
                known.insert(id)
            }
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
        // and earlier proofs within the same incoming token) and validate aggregate
        // sum with checked arithmetic.
        var knownIDs = Set(proofs.map(\.id)).union(claimedInputProofIDs)
        var seenSecrets = Set(proofs.map { "\($0.mintURL)|\($0.proof.secret)" })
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

            var handledEntry = false
            if attemptOnlineSwap {
                do {
                    let swapped = try await swapProofsWithMint(
                        mintURL: token.mintURL,
                        unit: token.unit,
                        inputProofs: newProofs,
                        generation: gen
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
                            id: UUID().uuidString,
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
                                id: UUID().uuidString,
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
                        sentTokenID: nil
                    )
                }
                proofs.append(contentsOf: pendingEntries)
                recordTransaction(
                    CashuWalletTransaction(
                        id: UUID().uuidString,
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
                    generation: gen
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
        let lockedIDs = pendingSwapInputIDs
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
               let states = try? await mintClient.checkStates(mintURL: first.mintURL, ys: Array(yToEntryID.keys)) {
                guard wipeGeneration == gen else { return }
                var spentIDs = Set<String>()
                var pendingAtMintIDs = Set<String>()
                for (yHex, state) in states {
                    guard let pid = yToEntryID[yHex.lowercased()] else { continue }
                    if state == .spent {
                        spentIDs.insert(pid)
                    } else if state == .pending {
                        pendingAtMintIDs.insert(pid)
                    }
                }
                if !spentIDs.isEmpty {
                    for i in proofs.indices where spentIDs.contains(proofs[i].id) {
                        proofs[i].status = .spent
                    }
                    persistToDisk()
                }
                candidates = entries.filter { !spentIDs.contains($0.id) && !pendingAtMintIDs.contains($0.id) }
                if candidates.isEmpty {
                    if !spentIDs.isEmpty {
                        for i in transactions.indices where transactions[i].mintURL == first.mintURL && transactions[i].state == .pendingOffline {
                            transactions[i].state = .failed
                        }
                        persistToDisk()
                    }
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

        // 2. Refresh pendingSend states via NUT-07
        let pendingSends = proofs.filter { $0.status == .pendingSend }
        let groupedSends = Dictionary(grouping: pendingSends, by: \.mintURL)
        for (mintURL, entries) in groupedSends {
            guard wipeGeneration == gen else { return }
            var yToProofID: [String: String] = [:]
            for entry in entries {
                if let y = try? CashuProtocol.secretPointY(for: entry.proof.secret) {
                    yToProofID[y.hexEncodedString()] = entry.id
                }
            }
            guard !yToProofID.isEmpty else { continue }
            do {
                let states = try await mintClient.checkStates(mintURL: mintURL, ys: Array(yToProofID.keys))
                guard wipeGeneration == gen else { return }
                var changed = false
                var touchedTxIDs = Set<String>()
                for (yHex, state) in states where state == .spent {
                    if let pid = yToProofID[yHex],
                       let idx = proofs.firstIndex(where: { $0.id == pid }) {
                        proofs[idx].status = .spent
                        if let txID = proofs[idx].sentTokenID {
                            touchedTxIDs.insert(txID)
                        }
                        changed = true
                    }
                }
                // Only mark an outgoing transfer confirmed once ALL of its proofs
                // are spent; partially redeemed transfers stay `.pendingRecipient`
                // so the user can still reclaim the unredeemed remainder.
                for txID in touchedTxIDs {
                    let hasRemainingPending = proofs.contains {
                        $0.sentTokenID == txID && $0.status == .pendingSend
                    }
                    if !hasRemainingPending,
                       let txIdx = transactions.firstIndex(where: { $0.id == txID }) {
                        transactions[txIdx].state = .confirmed
                    }
                }
                if changed { persistToDisk() }
            } catch {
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
            generation: gen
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
        proofs.removeAll { oldIDs.contains($0.id) }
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

    // MARK: - Internal Swap Pipeline & Recovery

    /// Attempts to swap a set of `.pendingClaim` entries into fresh `.unspent` proofs.
    /// Returns `true` if the swap succeeded or hit a transient/non-definitive error
    /// (meaning individual fallback would not help); returns `false` on a definitive
    /// mint rejection so a multi-entry batch can be split and isolated per entry.
    private func swapPendingClaimEntries(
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
            for i in transactions.indices where transactions[i].mintURL == mintURL && transactions[i].state == .pendingOffline {
                transactions[i].state = .confirmed
            }
            persistToDisk()
            return true
        } catch let error as CashuMintError where isDefinitiveRejection(error) {
            guard wipeGeneration == gen else { return true }
            lastSyncError = error.localizedDescription
            if quarantineOnDefinitiveRejection {
                let badIDs = Set(entries.map(\.id))
                for i in proofs.indices where badIDs.contains(proofs[i].id) {
                    proofs[i].status = .spent
                }
                persistToDisk()
            }
            return false
        } catch {
            guard wipeGeneration == gen else { return true }
            lastSyncError = error.localizedDescription
            return true
        }
    }

    private func isIntentActive(_ intent: PendingSwapIntent) -> Bool {
        if activeSwapIntentIDs.contains(intent.id) {
            return true
        }
        return intent.inputProofs.contains {
            reservedProofIDs.contains("\(intent.mintURL)|\($0.id)|\($0.secret)")
        }
    }

    private func recoverPendingSwaps(generation gen: UInt64) async {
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
                            recovered.append(CashuProof(
                                id: sig.id,
                                amount: sig.amount,
                                secret: draft.secret,
                                C: cPoint.hexEncodedString(),
                                dleq: forwardDLEQ
                            ))
                        }
                    }

                    if recovered.count == intent.drafts.count {
                        let inputIDs = Set(intent.inputProofs.map { "\(intent.mintURL)|\($0.id)|\($0.secret)" })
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
                        for i in transactions.indices where transactions[i].mintURL == intent.mintURL && transactions[i].state == .pendingOffline {
                            transactions[i].state = .confirmed
                        }
                        pendingSwaps.removeAll { $0.id == intent.id }
                        persistToDisk()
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

    private func swapProofsWithMint(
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
        let keysets = try await mintClient.fetchKeysets(mintURL: mintURL)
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

        guard let activeKeyset = keysets.first(where: { $0.active && $0.unit == unit }) ?? keysets.first(where: { $0.active }) else {
            throw CashuMintError.invalidResponse
        }
        let keys: [Int: String]
        if let cached = cachedKeysets[mintURL]?[activeKeyset.id], !cached.isEmpty {
            keys = cached
        } else {
            keys = try await mintClient.fetchKeys(mintURL: mintURL, keysetID: activeKeyset.id)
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
            guard let pubHex = keys[sig.amount],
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
            result.append(CashuProof(
                id: sig.id,
                amount: sig.amount,
                secret: draft.secret,
                C: cPoint.hexEncodedString(),
                dleq: forwardDLEQ
            ))
        }
        pendingSwaps.removeAll { $0.id == intentID }
        return result
    }

    private func isDefinitiveRejection(_ error: CashuMintError) -> Bool {
        switch error {
        case .mintRejected, .invalidMintURL:
            return true
        case .httpError(let code) where (400..<500).contains(code):
            return true
        default:
            return false
        }
    }

    private func selectMintForSend(amount: Int, unit: String) -> String? {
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

    private func recordClaimedInputProofs(_ inputProofs: [CashuProof], mintURL: String) {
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

    private func recordTransaction(_ tx: CashuWalletTransaction) {
        transactions.insert(tx, at: 0)
        if transactions.count > Self.maxTransactions {
            transactions.removeLast(transactions.count - Self.maxTransactions)
        }
    }

    // MARK: - Encrypted Persistence

    private func loadFromDisk() {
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
              let fileURL = fileStore.fileURL,
              let sealedData = try? Data(contentsOf: fileURL),
              !sealedData.isEmpty else {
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
            SecureLogger.error("CashuWalletStore: failed to decrypt wallet snapshot: \(error)", category: .session)
        }
    }

    private func ensureEncryptionKey() -> SymmetricKey? {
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
    private func persistToDisk() -> Bool {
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
