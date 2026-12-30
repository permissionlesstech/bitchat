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
import CryptoKit
import Foundation
import Observation
import Security
#if os(iOS)
import UIKit
#endif

@Observable
@MainActor
final class CashuWalletStore {
    static let shared = CashuWalletStore()

    static let keyAccount = "cashuWalletEncryptionKey"
    static let storeSubdir = "cashu"
    static let storeFilename = "wallet.sealed"
    static let walletSnapshotAAD = Data("bitchat.cashu-wallet.v1".utf8)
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
        /// mintURL -> keysetID -> lowercased currency unit (e.g. "sat", "usd")
        var cachedKeysetUnits: [String: [String: String]]
        /// mintURL -> keysetID -> NUT-02 input_fee_ppk
        var cachedKeysetFees: [String: [String: Int]]
        var transactions: [CashuWalletTransaction]
        var pendingSwaps: [PendingSwapIntent]
        /// Original input proof IDs (`mintURL|keysetID|secret`) already swapped online
        /// so retrying a partially failed multi-mint V3 token skips completed entries.
        var claimedInputProofIDs: [String]
        /// Claim fingerprints (`StoredCashuProof.makeClaimFingerprint`) of the same swapped
        /// inputs. An ID alone does not say which amount or signature the wallet took, so
        /// only an entry here lets a token read as claimed. IDs written before this list
        /// existed have no entry.
        var claimedInputFingerprints: [String]
        /// Canonical mint URLs explicitly approved by the user for mint contact.
        var trustedMintURLs: [String]

        init(
            version: Int = currentVersion,
            proofs: [StoredCashuProof] = [],
            cachedKeysets: [String: [String: [Int: String]]] = [:],
            cachedKeysetUnits: [String: [String: String]] = [:],
            cachedKeysetFees: [String: [String: Int]] = [:],
            transactions: [CashuWalletTransaction] = [],
            pendingSwaps: [PendingSwapIntent] = [],
            claimedInputProofIDs: [String] = [],
            claimedInputFingerprints: [String] = [],
            trustedMintURLs: [String] = []
        ) {
            self.version = version
            self.proofs = proofs
            self.cachedKeysets = cachedKeysets
            self.cachedKeysetUnits = cachedKeysetUnits
            self.cachedKeysetFees = cachedKeysetFees
            self.transactions = transactions
            self.pendingSwaps = pendingSwaps
            self.claimedInputProofIDs = claimedInputProofIDs
            self.claimedInputFingerprints = claimedInputFingerprints
            self.trustedMintURLs = trustedMintURLs
        }

        private enum CodingKeys: String, CodingKey {
            case version, proofs, cachedKeysets, cachedKeysetUnits, cachedKeysetFees, transactions, pendingSwaps, claimedInputProofIDs
            case claimedInputFingerprints, trustedMintURLs
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(Int.self, forKey: .version)
            proofs = try c.decode([StoredCashuProof].self, forKey: .proofs)
            cachedKeysets = try c.decode([String: [String: [Int: String]]].self, forKey: .cachedKeysets)
            cachedKeysetUnits = try c.decodeIfPresent([String: [String: String]].self, forKey: .cachedKeysetUnits) ?? [:]
            cachedKeysetFees = try c.decodeIfPresent([String: [String: Int]].self, forKey: .cachedKeysetFees) ?? [:]
            transactions = try c.decode([CashuWalletTransaction].self, forKey: .transactions)
            pendingSwaps = try c.decodeIfPresent([PendingSwapIntent].self, forKey: .pendingSwaps) ?? []
            claimedInputProofIDs = try c.decodeIfPresent([String].self, forKey: .claimedInputProofIDs) ?? []
            claimedInputFingerprints = try c.decodeIfPresent([String].self, forKey: .claimedInputFingerprints) ?? []
            trustedMintURLs = try c.decodeIfPresent([String].self, forKey: .trustedMintURLs) ?? []
        }
    }

    var proofs: [StoredCashuProof] = [] {
        didSet { invalidateClaimLookupCache() }
    }
    var transactions: [CashuWalletTransaction] = [] {
        didSet { invalidateClaimLookupCache() }
    }
    var pendingSwaps: [PendingSwapIntent] = [] {
        didSet { invalidateClaimLookupCache() }
    }
    @ObservationIgnored var claimedInputProofIDs: [String] = [] {
        didSet { invalidateClaimLookupCache() }
    }
    @ObservationIgnored var claimedInputFingerprints: [String] = [] {
        didSet { invalidateClaimLookupCache() }
    }
    /// Lazily rebuilt O(1) lookup indexes backing `tokenClaimState(_:)` so
    /// SwiftUI `PaymentChipView` renders never re-decode CBOR/JSON on scroll.
    var claimLookupVersion: UInt64 = 0
    @ObservationIgnored var claimIndexBuiltVersion: UInt64 = UInt64.max
    @ObservationIgnored var cachedKnownProofFingerprints: Set<String> = []
    /// What the wallet credited for each token string it recorded on a received entry.
    @ObservationIgnored var cachedReceivedTokenCredits: [String: (amount: Int, unit: String)] = [:]
    @ObservationIgnored var cachedPendingOfflineTokenStrings: Set<String> = []
    @ObservationIgnored var tokenClaimStateCache: [String: (version: UInt64, state: CashuTokenClaimState)] = [:]
    static let maxTokenClaimedCacheEntries = 512

    func invalidateClaimLookupCache() {
        claimLookupVersion &+= 1
        if tokenClaimStateCache.count > Self.maxTokenClaimedCacheEntries {
            tokenClaimStateCache.removeAll(keepingCapacity: true)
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
    @ObservationIgnored var inFlightClaimProofIDs: Set<String> = [] {
        didSet { invalidateClaimLookupCache() }
    }
    /// Claim fingerprints of the same in-flight proofs.
    @ObservationIgnored var inFlightClaimFingerprints: Set<String> = [] {
        didSet { invalidateClaimLookupCache() }
    }
    /// IDs of `PendingSwapIntent` entries currently owned by a live `swapProofsWithMint`
    /// task so `recoverPendingSwaps` never races with an in-flight online swap.
    @ObservationIgnored var activeSwapIntentIDs: Set<String> = []
    var isSyncing: Bool = false
    var lastSyncError: String?

    @ObservationIgnored var cachedKeysets: [String: [String: [Int: String]]] = [:]
    @ObservationIgnored var cachedKeysetUnits: [String: [String: String]] = [:]
    @ObservationIgnored var cachedKeysetFees: [String: [String: Int]] = [:]
    /// Canonical mint URLs explicitly approved by the user for mint contact.
    @ObservationIgnored var trustedMintURLs: Set<String> = []
    @ObservationIgnored let keychain: KeychainManagerProtocol
    @ObservationIgnored let fileStore: AppSupportFileStore
    @ObservationIgnored let mintClient: CashuMintClientProtocol
    @ObservationIgnored let now: () -> Date
    @ObservationIgnored let readData: (URL) throws -> Data
    @ObservationIgnored let shouldPersistTransactionMetadata: @Sendable () -> Bool
    @ObservationIgnored var encryptionKey: SymmetricKey?
    @ObservationIgnored var loadUnavailable = false
    @ObservationIgnored var canRetryProtectedLoad = false
    @ObservationIgnored var wipeGeneration: UInt64 = 0
    /// In-memory retry backoff per pending swap intent, so a mint that keeps failing
    /// is not contacted on every app activation or wallet open.
    @ObservationIgnored var swapRecoveryBackoff: [String: (attempts: Int, nextAttemptAt: Date)] = [:]
    static let swapRecoveryBaseDelay: TimeInterval = 60
    static let swapRecoveryMaxDelay: TimeInterval = 24 * 60 * 60
    @ObservationIgnored private nonisolated(unsafe) var lifecycleObservers: [NSObjectProtocol] = []

    init(
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        fileStore: AppSupportFileStore? = nil,
        mintClient: CashuMintClientProtocol = CashuMintClient.shared,
        now: @escaping () -> Date = Date.init,
        readData: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
        shouldPersistTransactionMetadata: @escaping @Sendable () -> Bool = {
            PrivacyModeSettings.currentMode() != .stealth
        }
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
        self.shouldPersistTransactionMetadata = shouldPersistTransactionMetadata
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
        let privacyToken = NotificationCenter.default.addObserver(
            forName: PrivacyModeSettings.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self, !self.shouldPersistTransactionMetadata() else { return }
                    self.scrubPersistedTransactionMetadataForStealth()
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self, !self.shouldPersistTransactionMetadata() else { return }
                    self.scrubPersistedTransactionMetadataForStealth()
                }
            }
        }
        lifecycleObservers.append(privacyToken)
    }

    /// Clears in-memory Cashu transaction history metadata and re-seals `wallet.sealed`
    /// without `transactions` when entering Stealth Mode, while keeping bearer proofs,
    /// cached keysets/fees, trusted mints, and pending swap recovery intents intact so
    /// funds are never lost.
    func scrubPersistedTransactionMetadataForStealth() {
        _ = reloadIfNeeded()
        transactions.removeAll(keepingCapacity: false)
        guard !loadUnavailable else { return }
        guard let fileURL = fileStore.fileURL,
              FileManager.default.fileExists(atPath: fileURL.path) else {
            return
        }
        _ = persistToDisk(forceOmitTransactions: true)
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

    // MARK: - Overflow-Safe Arithmetic

    nonisolated static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        guard rhs > 0 else { return lhs }
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : sum
    }

    nonisolated static func saturatingSum<S: Sequence>(_ values: S) -> Int where S.Element == Int {
        values.reduce(0) { saturatingAdd($0, $1) }
    }

    nonisolated static func checkedSum<S: Sequence>(_ values: S) -> Int? where S.Element == Int {
        var total = 0
        for value in values {
            guard value >= 0 else { return nil }
            let (next, overflow) = total.addingReportingOverflow(value)
            guard !overflow else { return nil }
            total = next
        }
        return total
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

    /// Offline-claimed proofs waiting for an online mint swap.
    var pendingClaimBalancesByUnit: [String: Int] {
        var totals: [String: Int] = [:]
        for entry in proofs where entry.status == .pendingClaim {
            totals[entry.unit] = Self.saturatingAdd(totals[entry.unit, default: 0], entry.proof.amount)
        }
        return totals
    }

    /// Total spendable balance for a given unit (and optional mint).
    func spendableBalance(unit: String = "sat", mintURL: String? = nil) -> Int {
        let lockedIDs = pendingSwapInputIDs
        let canonicalFilterMint = mintURL.map(CashuProtocol.canonicalMintURL)
        return proofs
            .filter {
                $0.status == .unspent
                    && !lockedIDs.contains($0.id)
                    && $0.unit == unit
                    && (canonicalFilterMint == nil || $0.mintURL == canonicalFilterMint)
            }
            .reduce(0) { Self.saturatingAdd($0, $1.proof.amount) }
    }

    /// Returns `true` when `mintURL` is already known/trusted by this wallet (explicitly
    /// trusted, has cached keysets/fees, or already holds proofs or pending swaps).
    func isMintTrusted(_ mintURL: String) -> Bool {
        let canonical = CashuProtocol.canonicalMintURL(mintURL)
        guard !canonical.isEmpty else { return false }
        if trustedMintURLs.contains(canonical)
            || cachedKeysets[canonical] != nil
            || cachedKeysetFees[canonical] != nil {
            return true
        }
        if proofs.contains(where: { $0.mintURL == canonical }) {
            return true
        }
        return pendingSwaps.contains(where: { $0.mintURL == canonical })
    }

    /// Returns the distinct canonical untrusted mint URLs present in a raw Cashu token, in order.
    func untrustedMintURLs(in rawToken: String) -> [String] {
        guard let decoded = try? CashuProtocol.decodeTokens(from: rawToken) else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for token in decoded {
            let canonical = CashuProtocol.canonicalMintURL(token.mintURL)
            guard !canonical.isEmpty, !isMintTrusted(canonical), seen.insert(canonical).inserted else {
                continue
            }
            result.append(canonical)
        }
        return result
    }

    /// Explicitly trusts a mint URL so future `claimToken` calls may contact it without re-prompting.
    func trustMint(_ mintURL: String) {
        _ = reloadIfNeeded()
        guard !loadUnavailable else { return }
        let canonical = CashuProtocol.canonicalMintURL(mintURL)
        guard !canonical.isEmpty else { return }
        if trustedMintURLs.insert(canonical).inserted {
            persistToDisk()
        }
    }

    static func untrustedMintAlertMessage(for mintURLs: [String]) -> String {
        let listed = mintURLs.joined(separator: "\n")
        return "This token references an unrecognized mint:\n\(listed)\n\nContacting an untrusted mint reveals your request to that server. Continue only if you trust this mint."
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
        var outboundOrUnclaimedIDs = Set<String>()
        var known = Set(claimedInputFingerprints)
        known.reserveCapacity(proofs.count + claimedInputFingerprints.count + inFlightClaimFingerprints.count)
        for stored in proofs {
            switch stored.status {
            case .unspent, .pendingClaim:
                known.insert(stored.claimFingerprint)
            case .pendingSend, .spent:
                // Outbound `.pendingSend` and `.spent` proofs (unless actually claimed inbound
                // and recorded in `claimedInputProofIDs`) must not mark sender bubbles as claimed.
                if claimedInputSet.contains(stored.id) {
                    known.insert(stored.claimFingerprint)
                } else {
                    outboundOrUnclaimedIDs.insert(stored.id)
                }
            }
        }
        for intent in pendingSwaps {
            for input in intent.inputProofs {
                let inputID = StoredCashuProof.makeID(canonicalMintURL: intent.mintURL, keysetID: input.id, secret: input.secret)
                guard !outboundOrUnclaimedIDs.contains(inputID) else { continue }
                known.insert(StoredCashuProof.makeClaimFingerprint(
                    canonicalMintURL: intent.mintURL,
                    unit: intent.unit,
                    proof: input
                ))
            }
        }
        known.formUnion(inFlightClaimFingerprints)
        var received: [String: (amount: Int, unit: String)] = [:]
        var pendingOffline = Set<String>()
        for tx in transactions {
            guard let tokenString = tx.tokenString else { continue }
            if (tx.direction == .received || tx.direction == .reclaimed) && tx.state != .failed,
               received[tokenString] == nil {
                // Newest entry first, so a string claimed again later keeps its latest figure.
                received[tokenString] = (tx.displayAmount, tx.unit)
            }
            if tx.direction == .received && tx.state == .pendingOffline {
                pendingOffline.insert(tokenString)
            }
        }
        cachedKnownProofFingerprints = known
        cachedReceivedTokenCredits = received
        cachedPendingOfflineTokenStrings = pendingOffline
        claimIndexBuiltVersion = claimLookupVersion
    }

    /// Checks whether every proof in a given bearer token string has already been claimed into this wallet.
    func isTokenClaimed(_ rawToken: String) -> Bool {
        tokenClaimState(rawToken) != .unclaimed
    }

    /// Says whether this wallet took a token, and how much it took.
    /// Uses O(1) version-indexed memoization so repeated SwiftUI `body` evaluations never re-decode CBOR/JSON.
    func tokenClaimState(_ rawToken: String) -> CashuTokenClaimState {
        if let cached = tokenClaimStateCache[rawToken], cached.version == claimLookupVersion {
            return cached.state
        }
        ensureClaimLookupIndexCurrent()
        if tokenClaimStateCache.count >= Self.maxTokenClaimedCacheEntries {
            tokenClaimStateCache.removeAll(keepingCapacity: true)
        }
        let state = resolveTokenClaimState(rawToken)
        tokenClaimStateCache[rawToken] = (claimLookupVersion, state)
        return state
    }

    private func resolveTokenClaimState(_ rawToken: String) -> CashuTokenClaimState {
        let decoded = (try? CashuProtocol.decodeTokens(from: rawToken)) ?? []
        // What the history holds for this exact string, when it speaks for the whole token.
        // An entry carries the string of a token with several mint entries only on the last one.
        let credited = decoded.count == 1 ? cachedReceivedTokenCredits[rawToken] : nil
        // 1. Every proof is one the wallet holds or swapped: same mint, unit, keyset, secret,
        //    amount and signature point. The amount is the one in the history (net of the
        //    mint's fee), or else the sum of those proofs, where a repeated proof counts once.
        if let first = decoded.first, decoded.allSatisfy({ !$0.proofs.isEmpty && $0.unit == first.unit }) {
            let knownFingerprints = cachedKnownProofFingerprints
            var counted = Set<String>()
            var amount = 0
            var everyProofMatches = true
            for token in decoded where everyProofMatches {
                let canonicalMint = CashuProtocol.canonicalMintURL(token.mintURL)
                for proof in token.proofs {
                    let fingerprint = StoredCashuProof.makeClaimFingerprint(
                        canonicalMintURL: canonicalMint,
                        unit: token.unit,
                        proof: proof
                    )
                    guard knownFingerprints.contains(fingerprint) else {
                        everyProofMatches = false
                        break
                    }
                    if counted.insert(fingerprint).inserted {
                        amount = Self.saturatingAdd(amount, proof.amount)
                    }
                }
            }
            if everyProofMatches {
                if let credited, credited.unit == first.unit {
                    return .claimed(amount: credited.amount, unit: first.unit)
                }
                return .claimed(amount: amount, unit: first.unit)
            }
        }
        // 2. The wallet recorded this exact string when it claimed the token. This covers
        //    claims made before fingerprints were kept. Only the history's figure is given.
        if let recorded = cachedReceivedTokenCredits[rawToken] {
            return .claimed(amount: credited?.amount, unit: recorded.unit)
        }
        return .unclaimed
    }

    /// Pre-caches a mint's keyset public keys (and currency unit) for offline NUT-12 DLEQ verification and NUT-03 swaps.
    func cacheKeyset(mintURL: String, keysetID: String, keys: [Int: String], unit: String = "sat") {
        _ = reloadIfNeeded()
        guard !loadUnavailable else { return }
        let canonicalMint = CashuProtocol.canonicalMintURL(mintURL)
        cachedKeysets[canonicalMint, default: [:]][keysetID] = keys
        if let normalizedUnit = unit.trimmedOrNilIfEmpty?.lowercased() {
            cachedKeysetUnits[canonicalMint, default: [:]][keysetID] = normalizedUnit
        }
        persistToDisk()
    }


    // MARK: - Panic Wipe

    func wipe() {
        wipeGeneration &+= 1
        proofs.removeAll(keepingCapacity: false)
        transactions.removeAll(keepingCapacity: false)
        pendingSwaps.removeAll(keepingCapacity: false)
        claimedInputProofIDs.removeAll(keepingCapacity: false)
        claimedInputFingerprints.removeAll(keepingCapacity: false)
        reservedProofIDs.removeAll(keepingCapacity: false)
        inFlightClaimProofIDs.removeAll(keepingCapacity: false)
        inFlightClaimFingerprints.removeAll(keepingCapacity: false)
        activeSwapIntentIDs.removeAll(keepingCapacity: false)
        swapRecoveryBackoff.removeAll(keepingCapacity: false)
        cachedKeysets.removeAll(keepingCapacity: false)
        cachedKeysetUnits.removeAll(keepingCapacity: false)
        cachedKeysetFees.removeAll(keepingCapacity: false)
        trustedMintURLs.removeAll(keepingCapacity: false)
        cachedKnownProofFingerprints.removeAll(keepingCapacity: false)
        cachedReceivedTokenCredits.removeAll(keepingCapacity: false)
        cachedPendingOfflineTokenStrings.removeAll(keepingCapacity: false)
        tokenClaimStateCache.removeAll(keepingCapacity: false)
        claimIndexBuiltVersion = UInt64.max
        encryptionKey = nil
        loadUnavailable = false
        canRetryProtectedLoad = false
        lastSyncError = nil
        fileStore.removeIgnoringErrors()
        _ = keychain.deleteIdentityKey(forKey: Self.keyAccount)
    }

}
