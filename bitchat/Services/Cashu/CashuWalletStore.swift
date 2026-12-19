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
#if os(iOS)
import UIKit
#endif

@MainActor
final class CashuWalletStore: ObservableObject {
    static let shared = CashuWalletStore()

    static let keyAccount = "cashuWalletEncryptionKey"
    static let storeSubdir = "cashu"
    static let storeFilename = "wallet.sealed"
    static let maxTransactions = 250
    /// The newest history entries. The wallet sheet always lists them, and the
    /// history cap never drops them.
    static let recentHistoryCount = 20
    static let maxClaimedInputProofIDs = 2000
    #if os(iOS)
    static let protectedDataAvailableNotificationName = UIApplication.protectedDataDidBecomeAvailableNotification
    #else
    static let protectedDataAvailableNotificationName = Notification.Name("CashuWalletStoreProtectedDataDidBecomeAvailable")
    #endif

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

        init(
            id: String,
            mintURL: String,
            unit: String,
            keysetID: String,
            inputProofs: [CashuProof],
            drafts: [PendingSwapOutputDraft],
            createdAt: Date,
            origin: SwapOrigin? = nil,
            claimTransactionID: String? = nil,
            reclaimTransactionID: String? = nil
        ) {
            self.id = id
            self.mintURL = CashuProtocol.canonicalMintURL(mintURL)
            self.unit = unit
            self.keysetID = keysetID
            self.inputProofs = inputProofs
            self.drafts = drafts
            self.createdAt = createdAt
            self.origin = origin
            self.claimTransactionID = claimTransactionID
            self.reclaimTransactionID = reclaimTransactionID
        }

        private enum CodingKeys: String, CodingKey {
            case id, mintURL, unit, keysetID, inputProofs, drafts, createdAt
            case origin, claimTransactionID, reclaimTransactionID
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            let rawMintURL = try c.decode(String.self, forKey: .mintURL)
            mintURL = CashuProtocol.canonicalMintURL(rawMintURL)
            unit = try c.decode(String.self, forKey: .unit)
            keysetID = try c.decode(String.self, forKey: .keysetID)
            inputProofs = try c.decode([CashuProof].self, forKey: .inputProofs)
            drafts = try c.decode([PendingSwapOutputDraft].self, forKey: .drafts)
            createdAt = try c.decode(Date.self, forKey: .createdAt)
            origin = try c.decodeIfPresent(SwapOrigin.self, forKey: .origin)
            claimTransactionID = try c.decodeIfPresent(String.self, forKey: .claimTransactionID)
            reclaimTransactionID = try c.decodeIfPresent(String.self, forKey: .reclaimTransactionID)
        }
    }

    struct Snapshot: Codable, Equatable {
        static let currentVersion = 1
        let version: Int
        var proofs: [StoredCashuProof]
        /// mintURL -> keysetID -> amount -> 66-hex compressed pubkey
        var cachedKeysets: [String: [String: [Int: String]]]
        /// mintURL -> keysetID -> NUT-02 input_fee_ppk
        var cachedKeysetFees: [String: [String: Int]]
        /// mintURL -> keysetID -> lowercased NUT-02 unit (binds cached keys/fees to their unit)
        var cachedKeysetUnits: [String: [String: String]]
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
            cachedKeysetUnits: [String: [String: String]] = [:],
            transactions: [CashuWalletTransaction] = [],
            pendingSwaps: [PendingSwapIntent] = [],
            claimedInputProofIDs: [String] = []
        ) {
            self.version = version
            self.proofs = proofs
            self.cachedKeysets = cachedKeysets
            self.cachedKeysetFees = cachedKeysetFees
            self.cachedKeysetUnits = cachedKeysetUnits
            self.transactions = transactions
            self.pendingSwaps = pendingSwaps
            self.claimedInputProofIDs = claimedInputProofIDs
        }

        private enum CodingKeys: String, CodingKey {
            case version, proofs, cachedKeysets, cachedKeysetFees, cachedKeysetUnits, transactions, pendingSwaps, claimedInputProofIDs
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(Int.self, forKey: .version)
            proofs = try c.decode([StoredCashuProof].self, forKey: .proofs)
            cachedKeysets = try c.decode([String: [String: [Int: String]]].self, forKey: .cachedKeysets)
            cachedKeysetFees = try c.decodeIfPresent([String: [String: Int]].self, forKey: .cachedKeysetFees) ?? [:]
            cachedKeysetUnits = try c.decodeIfPresent([String: [String: String]].self, forKey: .cachedKeysetUnits) ?? [:]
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
    /// `canonicalMintURL|secret` keys of inbound proofs so v2 short (16-hex) and
    /// full (66-hex) encodings of the same proof are recognized identically.
    var cachedKnownProofSecrets: Set<String> = []
    var cachedReceivedTokenStrings: Set<String> = []
    var cachedPendingOfflineTokenStrings: Set<String> = []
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
    /// In-flight swap input `(canonicalMintURL, secret)` keys reserved alongside
    /// `reservedProofIDs` so short NUT-02 v2 keyset IDs and their 66-hex full
    /// counterparts cannot both reserve and submit the same underlying proof.
    var reservedProofSecrets: Set<String> = [] {
        didSet { invalidateClaimLookupCache() }
    }
    /// In-flight claim proof IDs reserved synchronously across ALL mint entries of a
    /// `claimToken` call before any network `await` so concurrent multi-mint claims
    /// cannot race on later entries while earlier mints are mid-swap.
    var inFlightClaimProofIDs: Set<String> = [] {
        didSet { invalidateClaimLookupCache() }
    }
    /// In-flight claim `(canonicalMintURL, secret)` keys populated directly alongside
    /// `inFlightClaimProofIDs` without reparsing untrusted pipe-delimited proof IDs.
    var inFlightClaimProofSecrets: Set<String> = [] {
        didSet { invalidateClaimLookupCache() }
    }
    /// IDs of `PendingSwapIntent` entries currently owned by a live `swapProofsWithMint`
    /// task so `recoverPendingSwaps` never races with an in-flight online swap.
    var activeSwapIntentIDs: Set<String> = []
    @Published var isSyncing: Bool = false
    @Published var lastSyncError: String?

    struct VerifiedKeysetMetadata: Equatable {
        let unit: String
        let inputFeePPK: Int
    }

    var cachedKeysets: [String: [String: [Int: String]]] = [:]
    var cachedKeysetFees: [String: [String: Int]] = [:]
    var cachedKeysetUnits: [String: [String: String]] = [:]
    /// Cryptographically verified NUT-02 v2 metadata populated strictly from
    /// `fetchVerifiedKeyset` so unverified `/v1/keysets` rows or `cacheKeyset`
    /// can never bypass commitment verification.
    var verifiedV2KeysetMetadata: [String: [String: VerifiedKeysetMetadata]] = [:]
    let keychain: KeychainManagerProtocol
    let fileStore: AppSupportFileStore
    let mintClient: CashuMintClientProtocol
    let now: () -> Date
    let readData: (URL) throws -> Data
    var encryptionKey: SymmetricKey?
    var loadUnavailable = false
    var canRetryProtectedLoad = false
    var wipeGeneration: UInt64 = 0
    /// In-memory retry backoff per pending swap intent, so a mint that keeps failing
    /// is not contacted on every app activation or wallet open.
    var swapRecoveryBackoff: [String: (attempts: Int, nextAttemptAt: Date)] = [:]
    static let swapRecoveryBaseDelay: TimeInterval = 60
    static let swapRecoveryMaxDelay: TimeInterval = 24 * 60 * 60
    private nonisolated(unsafe) var lifecycleObservers: [NSObjectProtocol] = []

    init(
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        fileStore: AppSupportFileStore? = nil,
        mintClient: CashuMintClientProtocol = CashuMintClient.shared,
        now: @escaping () -> Date = Date.init,
        readData: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) }
    ) {
        self.keychain = keychain
        self.fileStore = fileStore ?? AppSupportFileStore(
            subdirectory: Self.storeSubdir,
            fileName: Self.storeFilename,
            protection: .untilFirstUserAuthentication
        )
        self.mintClient = mintClient
        self.now = now
        self.readData = readData
        loadFromDisk()
        registerProtectedDataObservers()
    }

    deinit {
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func registerProtectedDataObservers() {
        var names: [Notification.Name] = [Self.protectedDataAvailableNotificationName]
        #if os(iOS)
        names.append(UIApplication.willEnterForegroundNotification)
        names.append(UIApplication.didBecomeActiveNotification)
        #endif
        for name in names {
            let token = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        _ = self?.reloadIfNeeded()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        _ = self?.reloadIfNeeded()
                    }
                }
            }
            lifecycleObservers.append(token)
        }
    }

    /// Retries loading `wallet.sealed` when an earlier load failed transiently due to
    /// locked-screen file protection (`EPERM`) or locked Keychain (`errSecInteractionNotAllowed`).
    /// Returns `true` when wallet storage is unlocked and ready for normal operations.
    @discardableResult
    func reloadIfNeeded() -> Bool {
        guard loadUnavailable else { return true }
        guard canRetryProtectedLoad else { return false }
        loadFromDisk()
        return !loadUnavailable
    }

    // MARK: - Balances & Queries

    var pendingSwapInputIDs: Set<String> {
        var ids = reservedProofIDs
        for intent in pendingSwaps {
            for proof in intent.inputProofs {
                ids.insert(StoredCashuProof.makeID(mintURL: intent.mintURL, keysetID: proof.id, secret: proof.secret))
            }
        }
        return ids
    }

    var pendingSwapInputSecrets: Set<String> {
        var secrets = reservedProofSecrets
        for intent in pendingSwaps {
            let canonicalMint = CashuProtocol.canonicalMintURL(intent.mintURL)
            for proof in intent.inputProofs {
                secrets.insert(Self.proofSecretKey(canonicalMintURL: canonicalMint, secret: proof.secret))
            }
        }
        return secrets
    }

    func isProofLocked(
        _ entry: StoredCashuProof,
        lockedIDs: Set<String>,
        lockedSecrets: Set<String>
    ) -> Bool {
        lockedIDs.contains(entry.id)
            || lockedSecrets.contains(Self.proofSecretKey(canonicalMintURL: entry.mintURL, secret: entry.proof.secret))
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
        let lockedSecrets = pendingSwapInputSecrets
        let canonicalFilterMint = mintURL.map(CashuProtocol.canonicalMintURL)
        return proofs
            .filter {
                $0.status == .unspent
                    && !isProofLocked($0, lockedIDs: lockedIDs, lockedSecrets: lockedSecrets)
                    && $0.unit == unit
                    && (canonicalFilterMint == nil || $0.mintURL == canonicalFilterMint)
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

    /// Checks whether a given bearer token string has a received `.pendingOffline` transaction.
    /// Shares the O(1) versioned lookup index with `isTokenClaimed(_:)`.
    func isTokenPendingOffline(_ rawToken: String) -> Bool {
        ensureClaimLookupIndexCurrent()
        return cachedPendingOfflineTokenStrings.contains(rawToken)
    }

    private func ensureClaimLookupIndexCurrent() {
        guard claimIndexBuiltVersion != claimLookupVersion else { return }
        let claimedInputSet = Set(claimedInputProofIDs)
        let claimedInputSecrets = Set(claimedInputProofIDs.compactMap(Self.proofSecretKey(fromProofID:)))
        var outboundOrUnclaimedIDs = Set<String>()
        var outboundOrUnclaimedSecrets = Set<String>()
        var known = Set<String>()
        var knownSecrets = Set<String>()
        let pendingIDs = pendingSwapInputIDs
        known.reserveCapacity(proofs.count + claimedInputSet.count + pendingIDs.count + inFlightClaimProofIDs.count)
        knownSecrets.reserveCapacity(proofs.count + claimedInputSecrets.count + pendingIDs.count + inFlightClaimProofIDs.count)
        for stored in proofs {
            let secretKey = Self.proofSecretKey(canonicalMintURL: stored.mintURL, secret: stored.proof.secret)
            switch stored.status {
            case .unspent, .pendingClaim:
                known.insert(stored.id)
                knownSecrets.insert(secretKey)
            case .pendingSend, .spent:
                // Outbound `.pendingSend` and `.spent` proofs (unless actually claimed inbound
                // and recorded in `claimedInputProofIDs`) must not mark sender bubbles as claimed.
                if !claimedInputSet.contains(stored.id) && !claimedInputSecrets.contains(secretKey) {
                    outboundOrUnclaimedIDs.insert(stored.id)
                    outboundOrUnclaimedSecrets.insert(secretKey)
                }
            }
        }
        known.formUnion(claimedInputSet)
        knownSecrets.formUnion(claimedInputSecrets)
        for pid in pendingIDs {
            let secretKey = Self.proofSecretKey(fromProofID: pid)
            let isOutboundOnly = outboundOrUnclaimedIDs.contains(pid)
                || (secretKey.map { outboundOrUnclaimedSecrets.contains($0) } ?? false)
            if !isOutboundOnly {
                known.insert(pid)
                if let secretKey {
                    knownSecrets.insert(secretKey)
                }
            }
        }
        known.formUnion(inFlightClaimProofIDs)
        knownSecrets.formUnion(inFlightClaimProofSecrets)
        var received = Set<String>()
        var pendingOffline = Set<String>()
        for tx in transactions {
            guard let tokenString = tx.tokenString else { continue }
            if (tx.direction == .received || tx.direction == .reclaimed) && tx.state != .failed {
                received.insert(tokenString)
            }
            if tx.direction == .received && tx.state == .pendingOffline {
                pendingOffline.insert(tokenString)
            }
        }
        cachedKnownProofIDs = known
        cachedKnownProofSecrets = knownSecrets
        cachedReceivedTokenStrings = received
        cachedPendingOfflineTokenStrings = pendingOffline
        claimIndexBuiltVersion = claimLookupVersion
    }

    /// Checks whether every proof in a given bearer token string has already been claimed into this wallet.
    /// Uses O(1) version-indexed memoization so repeated SwiftUI `body` evaluations never re-decode CBOR/JSON.
    func isTokenClaimed(_ rawToken: String) -> Bool {
        if let cached = tokenClaimedCache[rawToken], cached.version == claimLookupVersion {
            return cached.claimed
        }
        ensureClaimLookupIndexCurrent()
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
        let knownSecrets = cachedKnownProofSecrets
        let allProofsStored = decoded.allSatisfy { token in
            let canonMint = CashuProtocol.canonicalMintURL(token.mintURL)
            return !token.proofs.isEmpty && token.proofs.allSatisfy { proof in
                knownIDs.contains(StoredCashuProof.makeID(canonicalMintURL: canonMint, keysetID: proof.id, secret: proof.secret))
                    || knownSecrets.contains(Self.proofSecretKey(canonicalMintURL: canonMint, secret: proof.secret))
            }
        }
        tokenClaimedCache[rawToken] = (claimLookupVersion, allProofsStored)
        return allProofsStored
    }

    /// Pre-caches a mint's keyset public keys for offline NUT-12 DLEQ verification and NUT-03 swaps.
    func cacheKeyset(mintURL: String, keysetID: String, keys: [Int: String], unit: String? = nil) {
        _ = reloadIfNeeded()
        guard !loadUnavailable else { return }
        let canonicalMint = CashuProtocol.canonicalMintURL(mintURL)
        let normalizedKeysetID = keysetID.lowercased()
        cachedKeysets[canonicalMint, default: [:]][normalizedKeysetID] = keys
        if let unit, !unit.isEmpty {
            cachedKeysetUnits[canonicalMint, default: [:]][normalizedKeysetID] = unit.lowercased()
        }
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
        _ = reloadIfNeeded()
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

        // Deduplicate per entry (against inbound stored proofs, previously swapped inputs,
        // ambiguous in-flight/pending swap intents, and earlier proofs within the same
        // incoming token). Unlocked outbound `.pendingSend` proofs are intentionally NOT
        // pre-inserted into `knownIDs` so pasting back an unsent outbound token self-reclaims it.
        let lockedIDs = pendingSwapInputIDs.union(inFlightClaimProofIDs)
        let lockedSecrets = pendingSwapInputSecrets.union(inFlightClaimProofSecrets)
        let claimedInputSet = Set(claimedInputProofIDs)
        let claimedInputSecrets = Set(claimedInputProofIDs.compactMap(Self.proofSecretKey(fromProofID:)))
        var knownIDs = Set<String>()
        var seenSecrets = Set<String>()
        var knownSpentUnclaimedIDs = Set<String>()
        var knownSpentUnclaimedSecrets = Set<String>()
        knownIDs.reserveCapacity(proofs.count + claimedInputSet.count + lockedIDs.count)
        seenSecrets.reserveCapacity(proofs.count + claimedInputSecrets.count + lockedSecrets.count)
        for stored in proofs {
            let secretKey = Self.proofSecretKey(canonicalMintURL: stored.mintURL, secret: stored.proof.secret)
            if stored.status == .pendingSend {
                if lockedIDs.contains(stored.id) || lockedSecrets.contains(secretKey) {
                    knownIDs.insert(stored.id)
                    seenSecrets.insert(secretKey)
                }
                continue
            }
            if stored.status == .spent
                && !claimedInputSet.contains(stored.id)
                && !claimedInputSecrets.contains(secretKey) {
                knownSpentUnclaimedIDs.insert(stored.id)
                knownSpentUnclaimedSecrets.insert(secretKey)
                continue
            }
            knownIDs.insert(stored.id)
            seenSecrets.insert(secretKey)
        }
        knownIDs.formUnion(claimedInputSet)
        knownIDs.formUnion(lockedIDs)
        seenSecrets.formUnion(claimedInputSecrets)
        seenSecrets.formUnion(lockedSecrets)
        for intent in pendingSwaps {
            let canonMint = CashuProtocol.canonicalMintURL(intent.mintURL)
            for input in intent.inputProofs {
                seenSecrets.insert(Self.proofSecretKey(canonicalMintURL: canonMint, secret: input.secret))
            }
        }
        var entriesToClaim: [(token: CashuToken, newProofs: [CashuProof], amount: Int)] = []
        var totalClaimAmount = 0
        var sawKnownSpentUnclaimed = false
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
                let secretKey = Self.proofSecretKey(canonicalMintURL: canonicalMint, secret: proof.secret)
                if knownSpentUnclaimedIDs.contains(proofID) || knownSpentUnclaimedSecrets.contains(secretKey) {
                    sawKnownSpentUnclaimed = true
                    continue
                }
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
            if sawKnownSpentUnclaimed {
                throw CashuWalletError.mintSwapFailed("Token has already been spent.")
            }
            return .alreadyClaimed
        }

        // Synchronously claim all decoded proof IDs across EVERY mint entry before
        // any network `await` so a concurrent `claimToken` on a multi-mint token
        // cannot race onto later mints while an earlier mint is awaiting a swap.
        let claimReservationIDs: [String] = entriesToClaim.flatMap { item in
            item.newProofs.map { StoredCashuProof.makeID(canonicalMintURL: item.token.mintURL, keysetID: $0.id, secret: $0.secret) }
        }
        let claimReservationSecrets: [String] = entriesToClaim.flatMap { item in
            item.newProofs.map { Self.proofSecretKey(canonicalMintURL: item.token.mintURL, secret: $0.secret) }
        }
        for pid in claimReservationIDs {
            inFlightClaimProofIDs.insert(pid)
        }
        for secretKey in claimReservationSecrets {
            inFlightClaimProofSecrets.insert(secretKey)
        }
        defer {
            if wipeGeneration == gen {
                for pid in claimReservationIDs {
                    inFlightClaimProofIDs.remove(pid)
                }
                for secretKey in claimReservationSecrets {
                    inFlightClaimProofSecrets.remove(secretKey)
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
            let entryProofIDs = Set(newProofs.map {
                StoredCashuProof.makeID(canonicalMintURL: token.mintURL, keysetID: $0.id, secret: $0.secret)
            })
            let entryProofSecrets = Set(newProofs.map {
                Self.proofSecretKey(canonicalMintURL: token.mintURL, secret: $0.secret)
            })
            let host = token.mintHost ?? token.mintURL
            if seenHosts.insert(host).inserted {
                uniqueHosts.append(host)
            }
            let mintKeysetsSnapshot = cachedKeysets[token.mintURL]
            let mintKeysetUnitsSnapshot = cachedKeysetUnits[token.mintURL]
            let normalizedTokenUnit = token.unit.lowercased()
            let entryDLEQVerified: Bool
            if let mintKeysetsSnapshot {
                entryDLEQVerified = await Task.detached(priority: .userInitiated) {
                    newProofs.allSatisfy { proof in
                        let resolvedID: String
                        if CashuWalletStore.isShortV2KeysetID(proof.id) {
                            // Fail closed unless the cached keyset has verified unit metadata
                            // matching the token's unit so cross-unit spoofing cannot earn DLEQ ✓.
                            guard let units = mintKeysetUnitsSnapshot else { return false }
                            let unitMatchedCandidates = mintKeysetsSnapshot.keys.filter { keyID in
                                units[keyID] == normalizedTokenUnit || units[keyID.lowercased()] == normalizedTokenUnit
                            }
                            guard case .resolved(let fullID) = CashuWalletStore.resolveShortKeysetID(
                                proof.id,
                                matching: unitMatchedCandidates
                            ) else {
                                return false
                            }
                            resolvedID = fullID
                        } else {
                            let directID = mintKeysetsSnapshot[proof.id] != nil ? proof.id : proof.id.lowercased()
                            guard mintKeysetsSnapshot[directID] != nil else { return false }
                            if let cachedUnit = mintKeysetUnitsSnapshot?[directID] ?? mintKeysetUnitsSnapshot?[directID.lowercased()],
                               cachedUnit != normalizedTokenUnit {
                                return false
                            }
                            resolvedID = directID
                        }
                        guard let pubHex = mintKeysetsSnapshot[resolvedID]?[proof.amount],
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
            let txTokenString: String? = isLastEntry ? rawToken : nil
            let entryTxID = UUID().uuidString
            let preExistingPendingSend = proofs.filter {
                $0.status == .pendingSend && (
                    entryProofIDs.contains($0.id)
                        || entryProofSecrets.contains(Self.proofSecretKey(canonicalMintURL: $0.mintURL, secret: $0.proof.secret))
                )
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
                    let reclaimedPendingSend = proofs.filter {
                        $0.status == .pendingSend && (
                            entryProofIDs.contains($0.id)
                                || entryProofSecrets.contains(Self.proofSecretKey(canonicalMintURL: $0.mintURL, secret: $0.proof.secret))
                        )
                    }
                    let affectedSentTxIDs = Set(reclaimedPendingSend.compactMap(\.sentTokenID))
                    if !reclaimedPendingSend.isEmpty {
                        let reclaimedIDs = Set(reclaimedPendingSend.map(\.id))
                        proofs.removeAll { $0.status == .pendingSend && reclaimedIDs.contains($0.id) }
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
                    recordClaimedInputProofs(newProofs, mintURL: token.mintURL)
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
                    persistToDisk()
                    handledEntry = true
                } catch let error as CashuWalletError {
                    throw error
                } catch let error as ShortKeysetIDExpansionError {
                    throw CashuWalletError.mintSwapFailed(error.localizedDescription)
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
                let reclaimedPendingSend = proofs.filter {
                    $0.status == .pendingSend && (
                        entryProofIDs.contains($0.id)
                            || entryProofSecrets.contains(Self.proofSecretKey(canonicalMintURL: $0.mintURL, secret: $0.proof.secret))
                    )
                }
                let affectedSentTxIDs = Set(reclaimedPendingSend.compactMap(\.sentTokenID))
                if !reclaimedPendingSend.isEmpty {
                    let reclaimedIDs = Set(reclaimedPendingSend.map(\.id))
                    proofs.removeAll { $0.status == .pendingSend && reclaimedIDs.contains($0.id) }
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
        let lockedSecrets = pendingSwapInputSecrets
        let mintProofIndices = proofs.indices.filter {
            proofs[$0].status == .unspent
                && !isProofLocked(proofs[$0], lockedIDs: lockedIDs, lockedSecrets: lockedSecrets)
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
            let cachedFees = cachedKeysetFees[targetMint] ?? [:]
            let cachedUnits = cachedKeysetUnits[targetMint]
            let hasAllCachedFees = activeIndices.allSatisfy {
                Self.feePPK(
                    forKeysetID: proofs[$0].proof.id,
                    in: cachedFees,
                    unit: unit,
                    keysetUnits: cachedUnits
                ) != nil
            }
            if !hasAllCachedFees {
                do {
                    let keysets = try await mintClient.fetchKeysets(mintURL: targetMint)
                    guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }
                    mergeKeysetMetadata(keysets, for: targetMint)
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
                let refreshedLockedSecrets = pendingSwapInputSecrets
                activeIndices = proofs.indices.filter {
                    proofs[$0].status == .unspent
                        && !isProofLocked(proofs[$0], lockedIDs: refreshedLocked, lockedSecrets: refreshedLockedSecrets)
                        && proofs[$0].unit == unit
                        && proofs[$0].mintURL == targetMint
                }
            }

            let feeMap = cachedKeysetFees[targetMint] ?? [:]
            let unitMap = cachedKeysetUnits[targetMint]
            guard let cover = Self.selectMinimalCoverWithFees(
                indices: activeIndices,
                amounts: { proofs[$0].proof.amount },
                feePPK: {
                    Self.feePPK(
                        forKeysetID: proofs[$0].proof.id,
                        in: feeMap,
                        unit: unit,
                        keysetUnits: unitMap
                    ) ?? 0
                },
                target: amount
            ) else {
                let allProofs = activeIndices.map { proofs[$0].proof }
                let totalSum = allProofs.reduce(0) { $0 + $1.amount }
                let totalFee = Self.computeInputFee(
                    for: allProofs,
                    feePPKByKeysetID: feeMap,
                    unit: unit,
                    keysetUnits: unitMap
                )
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
            } catch let error as ShortKeysetIDExpansionError {
                throw CashuWalletError.mintSwapFailed(error.localizedDescription)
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
        let lockedSecrets = pendingSwapInputSecrets.union(inFlightClaimProofSecrets)
        let pendingClaims = proofs.filter {
            $0.status == .pendingClaim && !isProofLocked($0, lockedIDs: lockedIDs, lockedSecrets: lockedSecrets)
        }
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
                let activeLockedClaimSecrets = pendingSwapInputSecrets.union(inFlightClaimProofSecrets)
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
                            && !isProofLocked(proofs[i], lockedIDs: activeLockedClaimIDs, lockedSecrets: activeLockedClaimSecrets) {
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
                    proofs.filter {
                        $0.status == .pendingClaim
                            && !isProofLocked($0, lockedIDs: activeLockedClaimIDs, lockedSecrets: activeLockedClaimSecrets)
                    }.map(\.id)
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
        let sendLockedSecrets = pendingSwapInputSecrets.union(inFlightClaimProofSecrets)
        let pendingSends = proofs.filter {
            $0.status == .pendingSend && !isProofLocked($0, lockedIDs: sendLockedIDs, lockedSecrets: sendLockedSecrets)
        }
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
                let activeLockedSendSecrets = pendingSwapInputSecrets.union(inFlightClaimProofSecrets)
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
                       let idx = pendingSendIndexByID[pid],
                       proofs[idx].status == .pendingSend,
                       !isProofLocked(proofs[idx], lockedIDs: activeLockedSendIDs, lockedSecrets: activeLockedSendSecrets) {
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
        // Reject reclaim synchronously if any proof (or its short/full v2 keyset alias
        // for the same mint and secret) is currently locked by an in-flight claim or swap.
        let activeLockedIDs = reservedProofIDs.union(inFlightClaimProofIDs)
        let activeLockedSecrets = reservedProofSecrets.union(inFlightClaimProofSecrets)
        guard !entries.contains(where: { isProofLocked($0, lockedIDs: activeLockedIDs, lockedSecrets: activeLockedSecrets) }) else {
            throw CashuWalletError.transactionNotReclaimable
        }
        let inputs = entries.map(\.proof)
        let amount = inputs.reduce(0) { $0 + $1.amount }
        let fresh: [CashuProof]
        do {
            fresh = try await swapProofsWithMint(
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
        } catch let error as ShortKeysetIDExpansionError {
            throw CashuWalletError.mintSwapFailed(error.localizedDescription)
        }
        guard wipeGeneration == gen else { throw CashuWalletError.storageUnavailable }

        let reclaimedAmount = fresh.reduce(0) { $0 + $1.amount }
        let oldIDs = Set(entries.map(\.id))
        proofs.removeAll { oldIDs.contains($0.id) }
        recordClaimedInputProofs(inputs, mintURL: first.mintURL)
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

    // MARK: - Panic Wipe

    func wipe() {
        wipeGeneration &+= 1
        proofs.removeAll(keepingCapacity: false)
        transactions.removeAll(keepingCapacity: false)
        pendingSwaps.removeAll(keepingCapacity: false)
        claimedInputProofIDs.removeAll(keepingCapacity: false)
        reservedProofIDs.removeAll(keepingCapacity: false)
        reservedProofSecrets.removeAll(keepingCapacity: false)
        inFlightClaimProofIDs.removeAll(keepingCapacity: false)
        inFlightClaimProofSecrets.removeAll(keepingCapacity: false)
        activeSwapIntentIDs.removeAll(keepingCapacity: false)
        swapRecoveryBackoff.removeAll(keepingCapacity: false)
        cachedKeysets.removeAll(keepingCapacity: false)
        cachedKeysetFees.removeAll(keepingCapacity: false)
        cachedKeysetUnits.removeAll(keepingCapacity: false)
        verifiedV2KeysetMetadata.removeAll(keepingCapacity: false)
        cachedKnownProofIDs.removeAll(keepingCapacity: false)
        cachedKnownProofSecrets.removeAll(keepingCapacity: false)
        cachedReceivedTokenStrings.removeAll(keepingCapacity: false)
        cachedPendingOfflineTokenStrings.removeAll(keepingCapacity: false)
        tokenClaimedCache.removeAll(keepingCapacity: false)
        claimIndexBuiltVersion = UInt64.max
        encryptionKey = nil
        loadUnavailable = false
        canRetryProtectedLoad = false
        lastSyncError = nil
        fileStore.removeIgnoringErrors()
        _ = keychain.deleteIdentityKey(forKey: Self.keyAccount)
    }

}
