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

    struct Snapshot: Codable, Equatable {
        static let currentVersion = 1
        let version: Int
        var proofs: [StoredCashuProof]
        /// mintURL -> keysetID -> amount -> 66-hex compressed pubkey
        var cachedKeysets: [String: [String: [Int: String]]]
        var transactions: [CashuWalletTransaction]

        init(
            version: Int = currentVersion,
            proofs: [StoredCashuProof] = [],
            cachedKeysets: [String: [String: [Int: String]]] = [:],
            transactions: [CashuWalletTransaction] = []
        ) {
            self.version = version
            self.proofs = proofs
            self.cachedKeysets = cachedKeysets
            self.transactions = transactions
        }
    }

    @Published private(set) var proofs: [StoredCashuProof] = []
    @Published private(set) var transactions: [CashuWalletTransaction] = []
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var lastSyncError: String?

    private var cachedKeysets: [String: [String: [Int: String]]] = [:]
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

    /// Confirmed unspent balance grouped by unit (e.g. `["sat": 1200]`).
    var confirmedBalancesByUnit: [String: Int] {
        var totals: [String: Int] = [:]
        for entry in proofs where entry.status == .unspent {
            totals[entry.unit, default: 0] += entry.proof.amount
        }
        return totals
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
        proofs
            .filter { $0.status == .unspent && $0.unit == unit && (mintURL == nil || $0.mintURL == mintURL) }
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

    /// Checks whether a given bearer token string has already been claimed into this wallet.
    func isTokenClaimed(_ rawToken: String) -> Bool {
        guard let decoded = try? CashuProtocol.decodeTokens(from: rawToken),
              let first = decoded.first,
              let firstProof = first.proofs.first else {
            return false
        }
        let targetID = "\(first.mintURL)|\(firstProof.id)|\(firstProof.secret)"
        return proofs.contains { $0.id == targetID }
            || transactions.contains { $0.tokenString == rawToken && $0.direction == .received }
    }

    /// Pre-caches a mint's keyset public keys for offline NUT-12 DLEQ verification and NUT-03 swaps.
    func cacheKeyset(mintURL: String, keysetID: String, keys: [Int: String]) {
        cachedKeysets[mintURL, default: [:]][keysetID] = keys
        persistToDisk()
    }

    // MARK: - Claim / Receive (Offline-First)

    /// Claims a V3/V4 Cashu bearer token into the pocket wallet.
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
        guard let token = decodedTokens.first, !token.proofs.isEmpty else {
            throw CashuWalletError.invalidToken
        }

        // Deduplicate against already stored proofs
        let existingIDs = Set(proofs.map(\.id))
        let newProofs = token.proofs.filter { !existingIDs.contains("\(token.mintURL)|\($0.id)|\($0.secret)") }
        if newProofs.isEmpty {
            return .alreadyClaimed
        }

        let amount = newProofs.reduce(0) { $0 + $1.amount }
        let mintHost = token.mintHost ?? token.mintURL

        // Check offline NUT-12 DLEQ verification against cached keysets
        let allDLEQVerified = newProofs.allSatisfy { proof in
            guard let pubHex = cachedKeysets[token.mintURL]?[proof.id]?[proof.amount],
                  let pubData = Data(hexString: pubHex) else {
                return false
            }
            return CashuProtocol.verifyDLEQ(proof: proof, mintPublicKey: pubData)
        }

        if attemptOnlineSwap {
            do {
                let swapped = try await swapProofsWithMint(
                    mintURL: token.mintURL,
                    unit: token.unit,
                    inputProofs: newProofs,
                    outputAmounts: CashuProtocol.splitAmountToDenominations(amount)
                )
                guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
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
                recordTransaction(
                    CashuWalletTransaction(
                        id: UUID().uuidString,
                        direction: .received,
                        amount: amount,
                        unit: token.unit,
                        mintURL: token.mintURL,
                        memo: token.memo,
                        peerNickname: peerNickname,
                        tokenString: rawToken,
                        timestamp: now(),
                        state: .confirmed
                    )
                )
                persistToDisk()
                return .claimedOnline(amount: amount, unit: token.unit, mintHost: mintHost)
            } catch let error as CashuMintError where isDefinitiveRejection(error) {
                throw CashuWalletError.mintSwapFailed(error.localizedDescription)
            } catch {
                // Offline / Tor warming up / unreachable mint: fall through to offline pending save!
                SecureLogger.info("CashuWallet: mint unreachable, saving \(amount) \(token.unit) offline pending swap", category: .session)
            }
        }

        guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
        let pendingEntries = newProofs.map {
            StoredCashuProof(
                mintURL: token.mintURL,
                unit: token.unit,
                proof: $0,
                status: .pendingClaim,
                dleqVerifiedOffline: allDLEQVerified,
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
                tokenString: rawToken,
                timestamp: now(),
                state: .pendingOffline
            )
        )
        persistToDisk()
        return .savedOfflinePendingSwap(
            amount: amount,
            unit: token.unit,
            mintHost: mintHost,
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
        allowOnlineSplit: Bool = true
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

        let mintProofIndices = proofs.indices.filter {
            proofs[$0].status == .unspent && proofs[$0].unit == unit && proofs[$0].mintURL == targetMint
        }
        let available = mintProofIndices.reduce(0) { $0 + proofs[$1].proof.amount }
        guard available >= amount else {
            throw CashuWalletError.insufficientBalance(available: available, requested: amount)
        }

        let txID = UUID().uuidString
        let sendProofs: [CashuProof]

        if let exactIndices = Self.selectExactSubset(
            indices: mintProofIndices,
            amounts: { proofs[$0].proof.amount },
            target: amount
        ) {
            // Pure offline send — zero network traffic!
            for idx in exactIndices {
                proofs[idx].status = .pendingSend
                proofs[idx].sentTokenID = txID
            }
            sendProofs = exactIndices.map { proofs[$0].proof }
        } else {
            // Need mint swap to split change
            guard allowOnlineSplit else {
                let singleAmounts = Array(Set(mintProofIndices.map { proofs[$0].proof.amount })).sorted()
                throw CashuWalletError.exactOfflineChangeUnavailable(availableOfflineAmounts: singleAmounts)
            }
            let coverIndices = Self.selectMinimalCover(
                indices: mintProofIndices,
                amounts: { proofs[$0].proof.amount },
                target: amount
            )
            let coverSum = coverIndices.reduce(0) { $0 + proofs[$1].proof.amount }
            let changeAmount = coverSum - amount
            let sendDenoms = CashuProtocol.splitAmountToDenominations(amount)
            let changeDenoms = CashuProtocol.splitAmountToDenominations(changeAmount)
            let allOutDenoms = sendDenoms + changeDenoms
            let inputs = coverIndices.map { proofs[$0].proof }

            let freshProofs: [CashuProof]
            do {
                freshProofs = try await swapProofsWithMint(
                    mintURL: targetMint,
                    unit: unit,
                    inputProofs: inputs,
                    outputAmounts: allOutDenoms
                )
            } catch {
                let singleAmounts = Array(Set(mintProofIndices.map { proofs[$0].proof.amount })).sorted()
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
            sendProofs = outbound
        }

        let token = CashuToken(mintURL: targetMint, unit: unit, memo: memo, proofs: sendProofs)
        let encoded = try CashuProtocol.encodeV4Token(token)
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
        persistToDisk()
        return encoded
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

        // 1. Swap pending offline claims per (mintURL, unit)
        let pendingClaims = proofs.filter { $0.status == .pendingClaim }
        let groupedClaims = Dictionary(grouping: pendingClaims) { "\($0.mintURL)|\($0.unit)" }
        for (_, entries) in groupedClaims {
            guard wipeGeneration == gen, let first = entries.first else { return }
            let inputProofs = entries.map(\.proof)
            let total = inputProofs.reduce(0) { $0 + $1.amount }
            do {
                let swapped = try await swapProofsWithMint(
                    mintURL: first.mintURL,
                    unit: first.unit,
                    inputProofs: inputProofs,
                    outputAmounts: CashuProtocol.splitAmountToDenominations(total)
                )
                guard wipeGeneration == gen else { return }
                let consumedIDs = Set(entries.map(\.id))
                proofs.removeAll { consumedIDs.contains($0.id) }
                proofs.append(contentsOf: swapped.map {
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
                for i in transactions.indices where transactions[i].mintURL == first.mintURL && transactions[i].state == .pendingOffline {
                    transactions[i].state = .confirmed
                }
                persistToDisk()
            } catch {
                lastSyncError = error.localizedDescription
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
                for (yHex, state) in states where state == .spent {
                    if let pid = yToProofID[yHex],
                       let idx = proofs.firstIndex(where: { $0.id == pid }) {
                        proofs[idx].status = .spent
                        if let txID = proofs[idx].sentTokenID,
                           let txIdx = transactions.firstIndex(where: { $0.id == txID }) {
                            transactions[txIdx].state = .confirmed
                        }
                        changed = true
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
            outputAmounts: CashuProtocol.splitAmountToDenominations(amount)
        )
        guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }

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
                amount: amount,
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
        return amount
    }

    // MARK: - Panic Wipe

    func wipe() {
        wipeGeneration &+= 1
        proofs.removeAll(keepingCapacity: false)
        transactions.removeAll(keepingCapacity: false)
        cachedKeysets.removeAll(keepingCapacity: false)
        encryptionKey = nil
        loadUnavailable = false
        lastSyncError = nil
        fileStore.removeIgnoringErrors()
        _ = keychain.deleteIdentityKey(forKey: Self.keyAccount)
    }

    // MARK: - Internal Swap Pipeline

    private func swapProofsWithMint(
        mintURL: String,
        unit: String,
        inputProofs: [CashuProof],
        outputAmounts: [Int]
    ) async throws -> [CashuProof] {
        // Resolve active keyset for unit & ensure we have its pubkeys
        let keysets = try await mintClient.fetchKeysets(mintURL: mintURL)
        guard let activeKeyset = keysets.first(where: { $0.active && $0.unit == unit }) ?? keysets.first(where: { $0.active }) else {
            throw CashuMintError.invalidResponse
        }
        let keys: [Int: String]
        if let cached = cachedKeysets[mintURL]?[activeKeyset.id], !cached.isEmpty {
            keys = cached
        } else {
            keys = try await mintClient.fetchKeys(mintURL: mintURL, keysetID: activeKeyset.id)
            cachedKeysets[mintURL, default: [:]][activeKeyset.id] = keys
        }

        // Blind outputs
        var drafts: [CashuBlindedDraft] = []
        drafts.reserveCapacity(outputAmounts.count)
        for amount in outputAmounts {
            drafts.append(try CashuProtocol.blindMessage(amount: amount, keysetID: activeKeyset.id))
        }

        let signatures = try await mintClient.swap(
            mintURL: mintURL,
            inputs: inputProofs,
            outputs: drafts.map(\.message)
        )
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
        let grouped = Dictionary(
            grouping: proofs.filter { $0.status == .unspent && $0.unit == unit },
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

    /// Picks the minimal set of proofs whose sum is `>= target` (smallest overshoot first).
    static func selectMinimalCover(
        indices: [Int],
        amounts: (Int) -> Int,
        target: Int
    ) -> [Int] {
        let sortedAsc = indices.sorted { amounts($0) < amounts($1) }
        // Single proof >= target? Prefer the smallest one that covers it!
        if let single = sortedAsc.first(where: { amounts($0) >= target }) {
            return [single]
        }
        // Otherwise accumulate largest proofs first until sum >= target
        var picked: [Int] = []
        var total = 0
        for idx in sortedAsc.reversed() {
            picked.append(idx)
            total += amounts(idx)
            if total >= target { break }
        }
        return picked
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
            self.transactions = snapshot.transactions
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

    private func persistToDisk() {
        guard !loadUnavailable, let key = ensureEncryptionKey() else { return }
        let snapshot = Snapshot(
            proofs: proofs,
            cachedKeysets: cachedKeysets,
            transactions: transactions
        )
        do {
            let plaintext = try JSONEncoder().encode(snapshot)
            let sealed = try ChaChaPoly.seal(plaintext, using: key)
            try fileStore.writeRaw(sealed.combined)
        } catch {
            SecureLogger.error("CashuWalletStore: failed to persist encrypted wallet: \(error)", category: .session)
        }
    }
}
