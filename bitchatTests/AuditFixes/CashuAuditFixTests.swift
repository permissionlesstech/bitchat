//
// CashuAuditFixTests.swift
// bitchatTests
//
// Regression tests covering all 7 Cashu wallet & protocol audit fixes:
// - H3 (#24-H2 + #26): Locked-screen background launch recovery (EPERM & errSecInteractionNotAllowed)
// - H5 (#10-H3): recoverPendingSwaps resolution when inputs are .spent or .pending
// - M1 (#14-M1 + #10-L10): CashuMintClient .onion URL validation, fetchKeys ID check & keyset completeness
// - M16 (#24-M4): CashuCBORReader .wallet mode decoding 136–256 DLEQ-proof V4 tokens
// - M17 (#24-M5): Outbound .pendingSend/.spent exclusion from isTokenClaimed & paste-back self-reclaim
// - M18 (#10-M4): CashuProtocol.encodeV4Token CBOR map header count invariants (empty memo & non-hex DLEQ)
// - M19 (#10-M5): Canonical mintURL normalization across decode, storage, dedup, send, and legacy load
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitSecp256k1
import CryptoKit
import Foundation
import Security
import Testing
@testable import bitchat

// MARK: - Test Doubles

private final class AuditTestMint: CashuMintClientProtocol, @unchecked Sendable {
    let keysetID = "00ad268c4d1f5826"
    let unit = "sat"
    private let lock = NSLock()
    private var privKeysByAmount: [Int: Data] = [:]
    private var pubKeysByAmount: [Int: String] = [:]
    private var spentSecrets: Set<String> = []
    private var pendingSecrets: Set<String> = []
    private var issuedSignaturesByB: [String: (CashuBlindedMessage, CashuBlindSignature)] = [:]
    private var omittedKeyAmounts: Set<Int> = []
    private var _swapCallCount = 0
    private var _isOffline = false
    private var _dropNextSwapResponse = false
    private var _restoreError: CashuMintError?

    var isOffline: Bool {
        get { lock.withLock { _isOffline } }
        set { lock.withLock { _isOffline = newValue } }
    }
    var dropNextSwapResponse: Bool {
        get { lock.withLock { _dropNextSwapResponse } }
        set { lock.withLock { _dropNextSwapResponse = newValue } }
    }
    var restoreError: CashuMintError? {
        get { lock.withLock { _restoreError } }
        set { lock.withLock { _restoreError = newValue } }
    }
    var swapCallCount: Int { lock.withLock { _swapCallCount } }

    init(amounts: [Int] = [1, 2, 4, 8, 16, 32, 64, 128, 256, 512]) throws {
        for amount in amounts {
            let key = try BitSecp256k1.SchnorrPrivateKey()
            let pub = try BitSecp256k1.publicKeyFromPrivateKey(key.dataRepresentation)
            privKeysByAmount[amount] = key.dataRepresentation
            pubKeysByAmount[amount] = pub.hexEncodedString()
        }
    }

    func setOmittedKeyAmounts(_ amounts: Set<Int>) {
        lock.withLock { omittedKeyAmounts = amounts }
    }

    func markSpent(secret: String) {
        lock.withLock {
            pendingSecrets.remove(secret)
            _ = spentSecrets.insert(secret)
        }
    }

    func markPending(secret: String) {
        lock.withLock {
            _ = pendingSecrets.insert(secret)
        }
    }

    func keysetPublicKeys() -> [Int: String] {
        lock.withLock { pubKeysByAmount }
    }

    func mintProof(
        amount: Int,
        secret: String? = nil,
        withDLEQ: Bool = true
    ) throws -> CashuProof {
        let resolvedSecret: String
        if let secret {
            resolvedSecret = secret
        } else {
            var bytes = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            resolvedSecret = Data(bytes).hexEncodedString()
        }
        let mintPriv = try #require(lock.withLock { privKeysByAmount[amount] })
        let mintPub = try BitSecp256k1.publicKeyFromPrivateKey(mintPriv)
        let draft = try CashuProtocol.blindMessage(amount: amount, keysetID: keysetID, secret: resolvedSecret)
        let bPrime = try #require(Data(hexString: draft.message.B_))
        let cPrime = try CashuProtocol.signBlindedMessage(B_: bPrime, mintPrivateKey: mintPriv)
        let cPoint = try CashuProtocol.unblindSignature(
            C_: cPrime,
            blindingFactor: draft.blindingFactor,
            mintPublicKey: mintPub
        )
        let dleq = withDLEQ
            ? try CashuProtocol.createDLEQProof(
                B_: bPrime,
                C_: cPrime,
                mintPrivateKey: mintPriv,
                blindingFactor: draft.blindingFactor
            )
            : nil
        return CashuProof(
            id: keysetID,
            amount: amount,
            secret: resolvedSecret,
            C: cPoint.hexEncodedString(),
            dleq: dleq
        )
    }

    func fetchKeysets(mintURL _: String) async throws -> [CashuKeysetInfo] {
        if isOffline { throw CashuMintError.torUnavailable }
        return [CashuKeysetInfo(id: keysetID, unit: unit, active: true, inputFeePPK: 0)]
    }

    func fetchKeys(mintURL _: String, keysetID requestedID: String) async throws -> [Int: String] {
        if isOffline { throw CashuMintError.torUnavailable }
        guard requestedID.lowercased() == keysetID.lowercased() else {
            throw CashuMintError.invalidResponse
        }
        return lock.withLock {
            pubKeysByAmount.filter { !omittedKeyAmounts.contains($0.key) }
        }
    }

    func swap(
        mintURL _: String,
        inputs: [CashuProof],
        outputs: [CashuBlindedMessage]
    ) async throws -> [CashuBlindSignature] {
        if isOffline { throw CashuMintError.torUnavailable }
        lock.withLock { _swapCallCount += 1 }
        let inputTotal = inputs.reduce(0) { $0 + $1.amount }
        let outputTotal = outputs.reduce(0) { $0 + $1.amount }
        guard inputTotal == outputTotal else {
            throw CashuMintError.mintRejected("Inputs do not match outputs")
        }
        try lock.withLock {
            for input in inputs {
                if spentSecrets.contains(input.secret) {
                    throw CashuMintError.mintRejected("Token already spent")
                }
                let priv = try #require(privKeysByAmount[input.amount])
                let cData = try #require(Data(hexString: input.C))
                guard try CashuProtocol.verifyProofWithMintKey(secret: input.secret, C: cData, mintPrivateKey: priv) else {
                    throw CashuMintError.mintRejected("Invalid signature")
                }
            }
            for input in inputs {
                spentSecrets.insert(input.secret)
            }
        }
        let sigs: [CashuBlindSignature] = try outputs.map { out in
            let priv = try #require(lock.withLock { privKeysByAmount[out.amount] })
            let bPrime = try #require(Data(hexString: out.B_))
            let cPrime = try CashuProtocol.signBlindedMessage(B_: bPrime, mintPrivateKey: priv)
            let dleq = try CashuProtocol.createDLEQProof(B_: bPrime, C_: cPrime, mintPrivateKey: priv)
            let sig = CashuBlindSignature(amount: out.amount, id: keysetID, C_: cPrime.hexEncodedString(), dleq: dleq)
            lock.withLock {
                issuedSignaturesByB[out.B_.lowercased()] = (out, sig)
            }
            return sig
        }
        let shouldDrop = lock.withLock { () -> Bool in
            let drop = _dropNextSwapResponse
            _dropNextSwapResponse = false
            return drop
        }
        if shouldDrop {
            throw CashuMintError.httpError(502)
        }
        return sigs
    }

    func checkStates(mintURL _: String, ys: [String]) async throws -> [String: CashuProofState] {
        if isOffline { throw CashuMintError.torUnavailable }
        let (spent, pending) = lock.withLock { (spentSecrets, pendingSecrets) }
        var spentYs = Set<String>()
        var pendingYs = Set<String>()
        for secret in spent {
            if let y = try? CashuProtocol.secretPointY(for: secret) {
                spentYs.insert(y.hexEncodedString().lowercased())
            }
        }
        for secret in pending {
            if let y = try? CashuProtocol.secretPointY(for: secret) {
                pendingYs.insert(y.hexEncodedString().lowercased())
            }
        }
        var states: [String: CashuProofState] = [:]
        for y in ys {
            let lower = y.lowercased()
            if spentYs.contains(lower) {
                states[lower] = .spent
            } else if pendingYs.contains(lower) {
                states[lower] = .pending
            } else {
                states[lower] = .unspent
            }
        }
        return states
    }

    func restore(
        mintURL _: String,
        outputs: [CashuBlindedMessage]
    ) async throws -> [(CashuBlindedMessage, CashuBlindSignature)] {
        if isOffline { throw CashuMintError.torUnavailable }
        if let err = restoreError {
            throw err
        }
        return lock.withLock {
            outputs.compactMap { issuedSignaturesByB[$0.B_.lowercased()] }
        }
    }
}

private final class LockableKeychainMock: KeychainManagerProtocol, @unchecked Sendable {
    private let backing = PreviewKeychainManager()
    private let lock = NSLock()
    private var _isDeviceLocked = false

    var isDeviceLocked: Bool {
        get { lock.withLock { _isDeviceLocked } }
        set { lock.withLock { _isDeviceLocked = newValue } }
    }

    func saveIdentityKey(_ keyData: Data, forKey key: String) -> Bool {
        guard !isDeviceLocked else { return false }
        return backing.saveIdentityKey(keyData, forKey: key)
    }

    func getIdentityKey(forKey key: String) -> Data? {
        guard !isDeviceLocked else { return nil }
        return backing.getIdentityKey(forKey: key)
    }

    func deleteIdentityKey(forKey key: String) -> Bool {
        backing.deleteIdentityKey(forKey: key)
    }

    func deleteIdentityKeys(withPrefix prefix: String) -> Bool {
        guard !isDeviceLocked else { return false }
        return backing.deleteIdentityKeys(withPrefix: prefix)
    }

    func deleteAllKeychainData() -> Bool {
        backing.deleteAllKeychainData()
    }

    func secureClear(_ data: inout Data) {
        backing.secureClear(&data)
    }

    func verifyIdentityKeyExists() -> Bool {
        guard !isDeviceLocked else { return false }
        return backing.verifyIdentityKeyExists()
    }

    func getIdentityKeyWithResult(forKey key: String) -> KeychainReadResult {
        if isDeviceLocked {
            return .deviceLocked
        }
        return backing.getIdentityKeyWithResult(forKey: key)
    }

    func saveIdentityKeyWithResult(_ keyData: Data, forKey key: String) -> KeychainSaveResult {
        if isDeviceLocked {
            return .deviceLocked
        }
        return backing.saveIdentityKeyWithResult(keyData, forKey: key)
    }

    func save(key: String, data: Data, service: String, accessible: CFString?) {
        guard !isDeviceLocked else { return }
        backing.save(key: key, data: data, service: service, accessible: accessible)
    }

    func load(key: String, service: String) -> Data? {
        guard !isDeviceLocked else { return nil }
        return backing.load(key: key, service: service)
    }

    func loadWithResult(key: String, service: String) -> KeychainReadResult {
        if isDeviceLocked {
            return .deviceLocked
        }
        return backing.loadWithResult(key: key, service: service)
    }

    func delete(key: String, service: String) {
        backing.delete(key: key, service: service)
    }

    func deleteAll(service: String) {
        backing.deleteAll(service: service)
    }
}

private final class ProtectedFileGate: @unchecked Sendable {
    private let lock = NSLock()
    private var _isLocked: Bool

    init(isLocked: Bool) {
        self._isLocked = isLocked
    }

    var isLocked: Bool {
        get { lock.withLock { _isLocked } }
        set { lock.withLock { _isLocked = newValue } }
    }

    func read(_ url: URL) throws -> Data {
        if isLocked {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        }
        return try Data(contentsOf: url)
    }
}

// MARK: - Audit Fix Regression Suite

@Suite("Cashu Audit Fixes")
struct CashuAuditFixTests {

    private func makeFileStore(in tempDir: URL) -> AppSupportFileStore {
        AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
    }

    // MARK: - 1. [H3 — #24-H2 + #26] Locked-Screen Background Launch Recovery

    @Test("H3: Locked-screen EPERM background launch fails closed while locked and reloads cleanly on unlock notification")
    @MainActor
    func lockedFileProtectionEPERMRecoversOnUnlockNotification() async throws {
        let mint = try AuditTestMint()
        let keychain = LockableKeychainMock()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-h3-eperm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = makeFileStore(in: tempDir)
        let walletURL = try #require(fileStore.fileURL)

        // Seed encrypted wallet on disk with 64 sat.
        let initialStore = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
        let seedToken = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 64)]
        ))
        _ = try await initialStore.claimToken(seedToken, attemptOnlineSwap: true)
        #expect(initialStore.spendableBalance(unit: "sat") == 64)
        let originalSealedBytes = try Data(contentsOf: walletURL)

        // Simulate locked-screen background BLE/push launch hitting `.completeFileProtection` EPERM.
        let fileGate = ProtectedFileGate(isLocked: true)
        let lockedLaunchStore = CashuWalletStore(
            keychain: keychain,
            fileStore: fileStore,
            mintClient: mint,
            readData: { try fileGate.read($0) }
        )
        #expect(lockedLaunchStore.loadUnavailable)
        #expect(lockedLaunchStore.spendableBalance(unit: "sat") == 0)

        // Writes while still locked MUST fail closed without overwriting `wallet.sealed`.
        lockedLaunchStore.cacheKeyset(mintURL: "https://mint.example.com", keysetID: mint.keysetID, keys: mint.keysetPublicKeys())
        #expect(try Data(contentsOf: walletURL) == originalSealedBytes)
        await #expect(throws: CashuWalletError.storageUnavailable) {
            _ = try await lockedLaunchStore.prepareSendToken(amount: 64, unit: "sat", allowOnlineSplit: false)
        }

        // Device unlocks -> protected-data notification fires -> store reloads `wallet.sealed` without force-quit!
        fileGate.isLocked = false
        NotificationCenter.default.post(name: CashuWalletStore.protectedDataAvailableNotificationName, object: nil)

        #expect(!lockedLaunchStore.loadUnavailable)
        #expect(lockedLaunchStore.spendableBalance(unit: "sat") == 64)

        let sent = try await lockedLaunchStore.prepareSendToken(amount: 64, unit: "sat", allowOnlineSplit: false)
        #expect(sent.hasPrefix("cashuB"))
        #expect(lockedLaunchStore.spendableBalance(unit: "sat") == 0)
    }

    @Test("H3: Locked Keychain (errSecInteractionNotAllowed) recovers on foreground sync or wallet access without notification")
    @MainActor
    func lockedKeychainRecoversOnForegroundAccessAndNewWalletInit() async throws {
        let mint = try AuditTestMint()
        let keychain = LockableKeychainMock()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-h3-keychain-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = makeFileStore(in: tempDir)

        // 1. Existing wallet launched with locked Keychain, then resumed via foreground syncPendingWithMints()
        let writer = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
        _ = try await writer.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: "https://mint.example.com",
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 32)]
            )),
            attemptOnlineSwap: true
        )
        #expect(writer.spendableBalance(unit: "sat") == 32)

        keychain.isDeviceLocked = true
        let coldBootStore = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
        #expect(coldBootStore.loadUnavailable)

        // Unlock without posting notification (simulating process suspended while unlocking, then foregrounded).
        keychain.isDeviceLocked = false
        await coldBootStore.syncPendingWithMints()
        #expect(!coldBootStore.loadUnavailable)
        #expect(coldBootStore.spendableBalance(unit: "sat") == 32)

        // 2. Brand-new user wallet (itemNotFound after unlock) also unlatches cleanly on first claimToken.
        let freshKeychain = LockableKeychainMock()
        freshKeychain.isDeviceLocked = true
        let freshDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-h3-fresh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: freshDir) }
        let freshStore = CashuWalletStore(keychain: freshKeychain, fileStore: makeFileStore(in: freshDir), mintClient: mint)
        #expect(freshStore.loadUnavailable)

        freshKeychain.isDeviceLocked = false
        let outcome = try await freshStore.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: "https://mint.example.com",
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 16)]
            )),
            attemptOnlineSwap: true
        )
        #expect(outcome == .claimedOnline(amount: 16, unit: "sat", mintHost: "mint.example.com"))
        #expect(!freshStore.loadUnavailable)
        #expect(freshStore.spendableBalance(unit: "sat") == 16)
    }

    // MARK: - 2. [H5 — #10-H3] recoverPendingSwaps Resolution on .spent & .pending Inputs

    @Test("H5: recoverPendingSwaps marks .spent inputs, reconciles transactions, unlocks co-batched .unspent, and retains .pending")
    @MainActor
    func recoverPendingSwapsResolvesSpentAndPendingInputsCleanly() async throws {
        let mint = try AuditTestMint()
        let keychain = LockableKeychainMock()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-h5-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore(keychain: keychain, fileStore: makeFileStore(in: tempDir), mintClient: mint)

        let mintURL = "https://mint.example.com"
        // Fund wallet with a legitimate 32-sat `.unspent` proof.
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 32)]
            )),
            attemptOnlineSwap: true
        )
        let unspentStored = try #require(store.proofs.first(where: { $0.status == .unspent && $0.proof.amount == 32 }))

        // Also claim an offline 16-sat proof that will turn out to be spent elsewhere.
        let spentClaimProof = try mint.mintProof(amount: 16)
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: "double-spent-claim",
                proofs: [spentClaimProof]
            )),
            attemptOnlineSwap: false
        )
        let draft48 = try CashuProtocol.blindMessage(amount: 32, keysetID: mint.keysetID)
        let draft16 = try CashuProtocol.blindMessage(amount: 16, keysetID: mint.keysetID)
        let mixedIntent = CashuWalletStore.PendingSwapIntent(
            id: "intent-mixed-spent-unspent",
            mintURL: mintURL,
            unit: "sat",
            keysetID: mint.keysetID,
            inputProofs: [spentClaimProof, unspentStored.proof],
            drafts: [
                .init(
                    amount: 32,
                    keysetID: mint.keysetID,
                    secret: draft48.secret,
                    blindingFactorHex: draft48.blindingFactor.hexEncodedString(),
                    blindedMessageB_: draft48.message.B_
                ),
                .init(
                    amount: 16,
                    keysetID: mint.keysetID,
                    secret: draft16.secret,
                    blindingFactorHex: draft16.blindingFactor.hexEncodedString(),
                    blindedMessageB_: draft16.message.B_
                )
            ],
            createdAt: Date()
        )
        store.pendingSwaps = [mixedIntent]

        // Co-batched 32-sat proof is initially locked by the zombie intent!
        #expect(store.spendableBalance(unit: "sat") == 0)

        // 1. While an input is `.pending` at the mint, `recoverPendingSwaps` MUST keep the intent for retry.
        mint.markPending(secret: spentClaimProof.secret)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)

        // 2. Once mint reports `spentClaimProof` as `.spent` (and `/v1/restore` returns `[]`):
        //    - `spentClaimProof` becomes `.spent` and its `.pendingOffline` tx becomes `.failed`
        //    - co-batched `unspentStored` (32 sat) is unlocked and immediately spendable
        //    - `mixedIntent` is removed from `pendingSwaps`!
        mint.markSpent(secret: spentClaimProof.secret)
        await store.syncPendingWithMints()

        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 32)
        #expect(store.proofs.contains { $0.proof.secret == spentClaimProof.secret && $0.status == .spent })
        let failedClaimTx = try #require(store.transactions.first(where: { $0.memo == "double-spent-claim" }))
        #expect(failedClaimTx.state == .failed)

        // 3. Also verify interrupted outbound reclaim intent where recipient spent the `.pendingSend` proof:
        //    reconciles `.pendingRecipient` -> `.confirmed` and removes the intent!
        let sentToken = try await store.prepareSendToken(amount: 32, unit: "sat", allowOnlineSplit: false)
        let sentProof = try #require(try CashuProtocol.decodeTokens(from: sentToken).first?.proofs.first)
        let sentTxID = try #require(store.transactions.first(where: { $0.direction == .sent })?.id)
        let reclaimDraft = try CashuProtocol.blindMessage(amount: 32, keysetID: mint.keysetID)
        store.pendingSwaps = [
            CashuWalletStore.PendingSwapIntent(
                id: "intent-reclaim-race",
                mintURL: mintURL,
                unit: "sat",
                keysetID: mint.keysetID,
                inputProofs: [sentProof],
                drafts: [
                    .init(
                        amount: 32,
                        keysetID: mint.keysetID,
                        secret: reclaimDraft.secret,
                        blindingFactorHex: reclaimDraft.blindingFactor.hexEncodedString(),
                        blindedMessageB_: reclaimDraft.message.B_
                    )
                ],
                createdAt: Date()
            )
        ]
        mint.markSpent(secret: sentProof.secret)

        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.proofs.contains { $0.proof.secret == sentProof.secret && $0.status == .spent })
        let confirmedSentTx = try #require(store.transactions.first(where: { $0.id == sentTxID }))
        #expect(confirmedSentTx.state == .confirmed)
    }

    // MARK: - 3. [M1 — #14-M1 + #10-L10] CashuMintClient .onion URL & Keyset Validation

    @Test("M1: validatedMintBaseURL enforces length, credential, and label checks on .onion URLs, and swap verifies keyset completeness")
    @MainActor
    func mintURLOnionValidationAndPreSwapKeyCompleteness() async throws {
        // Malformed, credentialed, query/fragment, and oversized `.onion` URLs MUST be rejected even when allowOnion == true.
        let oversizedOnion = "http://" + String(repeating: "a", count: 1020) + ".onion"
        for invalid in [
            "http://.onion",
            "https://.onion",
            "http://..onion",
            "http://.abc123.onion",
            "http://abc..def.onion",
            "http://-abc123.onion",
            "http://abc123-.onion",
            "http://user:pass@example1234567.onion",
            "http://user@example1234567.onion",
            "http://@example1234567.onion",
            "http://example1234567.onion?foo=bar",
            "http://example1234567.onion#frag",
            oversizedOnion
        ] {
            #expect(CashuMintClient.validatedMintBaseURL(invalid, allowOnion: true) == nil, "Expected nil for \(invalid)")
        }

        // Valid `.onion` URLs pass ONLY when allowOnion == true, lowercasing scheme/host and stripping trailing slashes.
        let validOnion = CashuMintClient.validatedMintBaseURL("  HTTP://Sub.Example1234567.ONION///  ", allowOnion: true)
        #expect(validOnion?.absoluteString == "http://sub.example1234567.onion")
        #expect(CashuMintClient.validatedMintBaseURL("http://sub.example1234567.onion", allowOnion: false) == nil)

        // Pre-swap denomination key completeness (#10-L10):
        // If a partial keyset is cached AND the mint's `/v1/keys/{id}` omits a required output denomination (e.g. `2`),
        // `swapProofsWithMint` MUST abort BEFORE persisting `PendingSwapIntent` or calling `POST /v1/swap`!
        let mint = try AuditTestMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-m1-keys-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore(keychain: LockableKeychainMock(), fileStore: makeFileStore(in: tempDir), mintClient: mint)

        let mintURL = "https://mint.example.com"
        let fullKeys = mint.keysetPublicKeys()
        // Fund wallet with an 8-sat `.unspent` proof first.
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 8)]
            )),
            attemptOnlineSwap: true
        )
        #expect(store.spendableBalance(unit: "sat") == 8)
        let swapsBefore = mint.swapCallCount

        // Cache an incomplete keyset (missing `2` and `1` needed to split 8 -> 3 + 5 = [1, 2, 1, 4])
        // and configure mint to also omit denomination `2`.
        store.cacheKeyset(mintURL: mintURL, keysetID: mint.keysetID, keys: [8: fullKeys[8]!])
        mint.setOmittedKeyAmounts([2])

        await #expect(throws: Error.self) {
            _ = try await store.prepareSendToken(amount: 3, unit: "sat", allowOnlineSplit: true)
        }
        // `POST /v1/swap` MUST NOT have been called, no zombie intent persisted, and all 8 sat remain spendable!
        #expect(mint.swapCallCount == swapsBefore)
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 8)
    }

    // MARK: - 4. [M16 — #24-M4] CashuCBORReader .wallet Mode 136–256 DLEQ Proofs

    @Test("M16: CashuCBORReader .wallet mode cleanly decodes 140-proof and max 256-proof V4 tokens with full NUT-12 DLEQ")
    @MainActor
    func walletModeDecodes256DLEQProofV4Tokens() async throws {
        let mint = try AuditTestMint(amounts: [1])
        let baseProof = try mint.mintProof(amount: 1, withDLEQ: true)
        let dleq = try #require(baseProof.dleq)
        #expect(dleq.r != nil)

        for count in [140, CashuProtocol.maxProofsPerToken] {
            let proofs = (0..<count).map { idx -> CashuProof in
                let hexIdx = String(format: "%064x", idx + 1)
                return CashuProof(id: baseProof.id, amount: 1, secret: hexIdx, C: baseProof.C, dleq: dleq)
            }
            let token = CashuToken(
                mintURL: "https://mint.example.com",
                unit: "sat",
                memo: "batch-\(count)",
                proofs: proofs
            )
            let encoded = try CashuProtocol.encodeV4Token(token)
            let summary = CashuTokenDecoder.decode(encoded, strict: true)
            #expect(summary?.amount == count)

            let decoded = try CashuProtocol.decodeTokens(from: encoded)
            #expect(decoded.count == 1)
            #expect(decoded[0].proofs.count == count)
            #expect(decoded[0].totalAmount == count)
            #expect(decoded[0].proofs.allSatisfy { $0.dleq == dleq })
        }

        // End-to-end offline wallet send & recipient claim with 140 DLEQ proofs (> old 2,048 item cap):
        var realProofs: [CashuProof] = []
        realProofs.reserveCapacity(140)
        for _ in 0..<140 {
            realProofs.append(try mint.mintProof(amount: 1, withDLEQ: true))
        }
        let senderDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-m16-sender-\(UUID().uuidString)")
        let recipientDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-m16-recip-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: senderDir)
            try? FileManager.default.removeItem(at: recipientDir)
        }
        let sender = CashuWalletStore(keychain: LockableKeychainMock(), fileStore: makeFileStore(in: senderDir), mintClient: mint)
        let recipient = CashuWalletStore(keychain: LockableKeychainMock(), fileStore: makeFileStore(in: recipientDir), mintClient: mint)
        recipient.cacheKeyset(mintURL: "https://mint.example.com", keysetID: mint.keysetID, keys: mint.keysetPublicKeys())

        for p in realProofs {
            sender.proofs.append(StoredCashuProof(
                mintURL: "https://mint.example.com",
                unit: "sat",
                proof: p,
                status: .unspent,
                dleqVerifiedOffline: true,
                addedAt: Date(),
                sentTokenID: nil
            ))
        }
        let exported140 = try await sender.prepareSendToken(amount: 140, unit: "sat", allowOnlineSplit: false)
        let claimOutcome = try await recipient.claimToken(exported140, attemptOnlineSwap: false)
        #expect(claimOutcome == .savedOfflinePendingSwap(amount: 140, unit: "sat", mintHost: "mint.example.com", dleqVerified: true))
    }

    // MARK: - 5. [M17 — #24-M5] Outbound .pendingSend / .spent Claim Status & Paste-Back Self-Reclaim

    @Test("M17: Outbound .pendingSend and .spent tokens are not marked claimed, and pasting back own .pendingSend self-reclaims")
    @MainActor
    func outboundPendingSendNotMarkedClaimedAndPasteBackReclaims() async throws {
        let mint = try AuditTestMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-m17-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore(keychain: LockableKeychainMock(), fileStore: makeFileStore(in: tempDir), mintClient: mint)

        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: "https://mint.example.com",
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 32), try mint.mintProof(amount: 16)]
            )),
            attemptOnlineSwap: true
        )
        #expect(store.spendableBalance(unit: "sat") == 48)

        // 1. Create an outbound 32-sat token: sender's own chip MUST NOT report `isTokenClaimed == true`!
        let unsentToken = try await store.prepareSendToken(amount: 32, unit: "sat", allowOnlineSplit: false)
        #expect(store.spendableBalance(unit: "sat") == 16)
        #expect(!store.isTokenClaimed(unsentToken))

        // 2. User decides not to send `unsentToken` and pastes it back into `claimToken`:
        //    MUST self-reclaim cleanly instead of returning `.alreadyClaimed`!
        let selfReclaimOutcome = try await store.claimToken(unsentToken, attemptOnlineSwap: true)
        #expect(selfReclaimOutcome == .claimedOnline(amount: 32, unit: "sat", mintHost: "mint.example.com"))
        #expect(store.spendableBalance(unit: "sat") == 48)
        #expect(store.proofs.filter { $0.status == .pendingSend }.isEmpty)
        #expect(store.isTokenClaimed(unsentToken))

        // Pasting the already-reclaimed token a second time returns `.alreadyClaimed`.
        let secondPaste = try await store.claimToken(unsentToken, attemptOnlineSwap: true)
        #expect(secondPaste == .alreadyClaimed)

        // 3. Outbound token redeemed by recipient (`.spent` outbound) MUST ALSO keep `isTokenClaimed == false`
        //    and throw `.mintSwapFailed` (never `.alreadyClaimed`) if pasted back!
        let redeemedOutbound = try await store.prepareSendToken(amount: 16, unit: "sat", allowOnlineSplit: false)
        #expect(!store.isTokenClaimed(redeemedOutbound))
        let outboundProof = try #require(try CashuProtocol.decodeTokens(from: redeemedOutbound).first?.proofs.first)
        mint.markSpent(secret: outboundProof.secret)
        await store.syncPendingWithMints()

        #expect(!store.isTokenClaimed(redeemedOutbound))
        await #expect(throws: CashuWalletError.self) {
            _ = try await store.claimToken(redeemedOutbound, attemptOnlineSwap: false)
        }
    }

    // MARK: - 6. [M18 — #10-M4] encodeV4Token CBOR Map Header Count Invariants

    @Test("M18: encodeV4Token emits matching CBOR map counts when memo is empty or DLEQ scalars are non-hex")
    func encodeV4TokenHandlesEmptyMemoAndMalformedDLEQ() throws {
        let mint = try AuditTestMint()
        let base = try mint.mintProof(amount: 8, withDLEQ: true)
        let validDLEQ = try #require(base.dleq)

        let nonHexBoth = CashuProof(
            id: base.id,
            amount: 8,
            secret: "s-non-hex-both",
            C: base.C,
            dleq: CashuDLEQ(e: "not-hex", s: "zzzz", r: "also-not-hex")
        )
        let nonHexR = CashuProof(
            id: base.id,
            amount: 8,
            secret: "s-non-hex-r",
            C: base.C,
            dleq: CashuDLEQ(e: validDLEQ.e, s: validDLEQ.s, r: "invalid-r-hex")
        )
        let emptyR = CashuProof(
            id: base.id,
            amount: 8,
            secret: "s-empty-r",
            C: base.C,
            dleq: CashuDLEQ(e: validDLEQ.e, s: validDLEQ.s, r: "")
        )

        let token = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: "",
            proofs: [nonHexBoth, nonHexR, emptyR]
        )
        let encoded = try CashuProtocol.encodeV4Token(token)

        let summary = try #require(CashuTokenDecoder.decode(encoded, strict: true))
        #expect(summary.amount == 24)
        #expect(summary.memo == nil)

        let decoded = try #require(try CashuProtocol.decodeTokens(from: encoded).first)
        #expect(decoded.memo == nil)
        #expect(decoded.proofs.count == 3)
        #expect(decoded.proofs[0].dleq == nil)
        #expect(decoded.proofs[1].dleq == CashuDLEQ(e: validDLEQ.e, s: validDLEQ.s, r: nil))
        #expect(decoded.proofs[2].dleq == CashuDLEQ(e: validDLEQ.e, s: validDLEQ.s, r: nil))
    }

    // MARK: - 7. [M19 — #10-M5] Canonical Mint URL Across Decode, Dedup, Balance Grouping & Load

    @Test("M19: canonicalMintURL prevents offline duplicate claims, unifies balances for sends, and normalizes legacy snapshots")
    @MainActor
    func canonicalMintURLUnifiesVariantsAcrossClaimSendAndPersistence() async throws {
        #expect(CashuProtocol.canonicalMintURL("  HTTPS://Mint.Example.COM:443///  ") == "https://mint.example.com")
        #expect(CashuProtocol.canonicalMintURL("HTTPS://Mint.Example.COM/Bitcoin/v1//") == "https://mint.example.com/Bitcoin/v1")

        let mint = try AuditTestMint()
        let keychain = LockableKeychainMock()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-m19-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = makeFileStore(in: tempDir)
        let store = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)

        // 1. Offline deduplication across raw V3 URL variants ("https://mint.example.com" vs "HTTPS://Mint.Example.COM///")
        let sharedOfflineProof = try mint.mintProof(amount: 16, secret: "shared-offline-secret")
        func rawV3(mintSpelling: String, proof: CashuProof) throws -> String {
            let root: [String: Any] = [
                "unit": "sat",
                "token": [[
                    "mint": mintSpelling,
                    "proofs": [[
                        "id": proof.id,
                        "amount": proof.amount,
                        "secret": proof.secret,
                        "C": proof.C
                    ]]
                ]]
            ]
            let data = try JSONSerialization.data(withJSONObject: root)
            let b64 = data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "cashuA" + b64
        }

        let variantA = try rawV3(mintSpelling: "https://mint.example.com", proof: sharedOfflineProof)
        let variantB = try rawV3(mintSpelling: "  HTTPS://Mint.Example.COM/// ", proof: sharedOfflineProof)

        let firstOffline = try await store.claimToken(variantA, attemptOnlineSwap: false)
        #expect(firstOffline == .savedOfflinePendingSwap(amount: 16, unit: "sat", mintHost: "mint.example.com", dleqVerified: false))
        let dupOffline = try await store.claimToken(variantB, attemptOnlineSwap: false)
        #expect(dupOffline == .alreadyClaimed)
        #expect(store.pendingClaimBalancesByUnit["sat"] == 16)
        #expect(store.isTokenClaimed(variantB))

        await store.syncPendingWithMints()
        #expect(store.spendableBalance(unit: "sat") == 16)

        // 2. Claim a second proof under a trailing-slash/uppercase spelling and verify both pool together for a 48-sat offline send!
        let secondToken = try rawV3(mintSpelling: "HTTPS://MINT.EXAMPLE.COM/", proof: try mint.mintProof(amount: 32))
        _ = try await store.claimToken(secondToken, attemptOnlineSwap: true)
        #expect(store.spendableBalance(unit: "sat") == 48)
        #expect(store.spendableBalance(unit: "sat", mintURL: "HTTPS://Mint.Example.COM/") == 48)
        #expect(store.activeMintURLs == ["https://mint.example.com"])

        let combinedSend = try await store.prepareSendToken(amount: 48, unit: "sat", allowOnlineSplit: false)
        let decodedCombined = try #require(try CashuProtocol.decodeTokens(from: combinedSend).first)
        #expect(decodedCombined.totalAmount == 48)
        #expect(decodedCombined.mintURL == "https://mint.example.com")

        // 3. Backward-compatible migration of legacy persisted `wallet.sealed` containing uncanonicalized URLs!
        let legacyDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-m19-legacy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: legacyDir) }
        let legacyKeychain = LockableKeychainMock()
        let symKey = SymmetricKey(size: .bits256)
        _ = legacyKeychain.saveIdentityKey(symKey.withUnsafeBytes { Data($0) }, forKey: CashuWalletStore.keyAccount)
        let legacyFileStore = makeFileStore(in: legacyDir)

        let pA = try mint.mintProof(amount: 8, secret: "legacy-a")
        let pB = try mint.mintProof(amount: 4, secret: "legacy-b")
        let legacyJSON: [String: Any] = [
            "version": 1,
            "proofs": [
                [
                    "mintURL": "https://Mint.Example.COM/",
                    "unit": "sat",
                    "proof": ["id": pA.id, "amount": pA.amount, "secret": pA.secret, "C": pA.C],
                    "status": "unspent",
                    "dleqVerifiedOffline": true,
                    "addedAt": 1_000_000
                ],
                [
                    "mintURL": "https://mint.example.com",
                    "unit": "sat",
                    "proof": ["id": pB.id, "amount": pB.amount, "secret": pB.secret, "C": pB.C],
                    "status": "unspent",
                    "dleqVerifiedOffline": true,
                    "addedAt": 1_000_001
                ]
            ],
            "cachedKeysets": [
                "https://Mint.Example.COM/": [mint.keysetID: ["8": mint.keysetPublicKeys()[8]!]]
            ],
            "cachedKeysetFees": [
                "https://Mint.Example.COM/": [mint.keysetID: 100]
            ],
            "transactions": [],
            "pendingSwaps": [],
            "claimedInputProofIDs": ["HTTPS://Mint.Example.COM/|\(pA.id)|old-claimed-secret"]
        ]
        let plaintext = try JSONSerialization.data(withJSONObject: legacyJSON)
        let sealed = try ChaChaPoly.seal(plaintext, using: symKey)
        try legacyFileStore.writeRaw(sealed.combined)

        let migratedStore = CashuWalletStore(keychain: legacyKeychain, fileStore: legacyFileStore, mintClient: mint)
        #expect(migratedStore.spendableBalance(unit: "sat") == 12)
        #expect(migratedStore.spendableBalance(unit: "sat", mintURL: "https://mint.example.com") == 12)
        #expect(migratedStore.cachedKeysets["https://mint.example.com"]?[mint.keysetID]?[8] != nil)
        #expect(migratedStore.cachedKeysetFees["https://mint.example.com"]?[mint.keysetID] == 100)
        #expect(migratedStore.claimedInputProofIDs == ["https://mint.example.com|\(pA.id)|old-claimed-secret"])

        let migratedSend = try await migratedStore.prepareSendToken(amount: 12, unit: "sat", allowOnlineSplit: false)
        #expect(try CashuProtocol.decodeTokens(from: migratedSend).first?.totalAmount == 12)
    }

    // MARK: - 8. [CODEX #1 — RELEASE BLOCKER] PendingSwapIntent Retention on /v1/restore HTTP 404/501

    @Test("CODEX #1: recoverPendingSwaps retains recovery outputs across /v1/restore 404 & 501 + disk restart when inputs are .spent, then recovers full 8-unit balance")
    @MainActor
    func recoverPendingSwapsRetainsIntentOnRestore404And501UntilHealthyRestoreRecoversFunds() async throws {
        let mintURL = "https://mint.example.com"

        // Exercise both HTTP 404 and HTTP 501 across full 8-unit split swaps AND inbound claim swaps.
        for transientCode in [404, 501] {
            let mint = try AuditTestMint()
            let keychain = LockableKeychainMock()
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-codex1-split-\(transientCode)-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let fileStore = makeFileStore(in: tempDir)
            let store = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)

            // 1. Fund wallet with an 8-sat `.unspent` proof.
            _ = try await store.claimToken(
                try CashuProtocol.encodeV4Token(CashuToken(
                    mintURL: mintURL,
                    unit: "sat",
                    memo: nil,
                    proofs: [try mint.mintProof(amount: 8)]
                )),
                attemptOnlineSwap: true
            )
            #expect(store.spendableBalance(unit: "sat") == 8)

            // 2. Mint completes an 8-unit online split swap (8 -> 3 + 5 = [1, 2, 1, 4]) and drops the reply.
            mint.dropNextSwapResponse = true
            await #expect(throws: CashuWalletError.self) {
                _ = try await store.prepareSendToken(amount: 3, unit: "sat", allowOnlineSplit: true)
            }
            #expect(store.pendingSwaps.count == 1)
            let expectedDraftCount = try #require(store.pendingSwaps.first?.drafts.count)
            #expect(expectedDraftCount == 4)

            // 3. `/v1/restore` temporarily returns HTTP 404 / 501 while `/v1/checkstate` reports inputs `.spent`.
            //    `syncPendingWithMints()` MUST retain `PendingSwapIntent` and its blinded output secrets!
            mint.restoreError = .httpError(transientCode)
            await store.syncPendingWithMints()
            #expect(store.pendingSwaps.count == 1)
            #expect(store.pendingSwaps.first?.drafts.count == expectedDraftCount)

            // 4. Restart wallet from disk while `/v1/restore` still fails -> intent survives on disk!
            let restartedWhileBroken = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
            #expect(restartedWhileBroken.pendingSwaps.count == 1)
            await restartedWhileBroken.syncPendingWithMints()
            #expect(restartedWhileBroken.pendingSwaps.count == 1)

            // 5. Restart wallet from disk again, restore healthy `/v1/restore`, and call `syncPendingWithMints()`.
            //    Full 8-unit balance MUST be recovered, and the intent is removed ONLY after recovery!
            mint.restoreError = nil
            let recoveredStore = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
            #expect(recoveredStore.pendingSwaps.count == 1)
            await recoveredStore.syncPendingWithMints()

            #expect(recoveredStore.spendableBalance(unit: "sat") == 8)
            #expect(recoveredStore.pendingSwaps.isEmpty)

            // Persisted recovered state survives subsequent cold restarts cleanly.
            let verifiedReload = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
            #expect(verifiedReload.spendableBalance(unit: "sat") == 8)
            #expect(verifiedReload.pendingSwaps.isEmpty)
        }

        // Also verify inbound 8-unit `claimToken` swap with dropped reply + 404 -> 501 -> disk restart -> healthy restore:
        do {
            let mint = try AuditTestMint()
            let keychain = LockableKeychainMock()
            let claimDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-codex1-claim-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: claimDir) }
            let fileStore = makeFileStore(in: claimDir)
            let store = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)

            let inboundToken = try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: "codex1-inbound-8",
                proofs: [try mint.mintProof(amount: 8)]
            ))
            mint.dropNextSwapResponse = true
            let claimOutcome = try await store.claimToken(inboundToken, attemptOnlineSwap: true)
            if case .savedOfflinePendingSwap(let amount, _, _, _) = claimOutcome {
                #expect(amount == 8)
            } else {
                Issue.record("Expected savedOfflinePendingSwap when swap response dropped")
            }
            #expect(store.pendingSwaps.count == 1)

            mint.restoreError = .httpError(404)
            await store.syncPendingWithMints()
            #expect(store.pendingSwaps.count == 1)

            let restarted501 = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
            mint.restoreError = .httpError(501)
            await restarted501.syncPendingWithMints()
            #expect(restarted501.pendingSwaps.count == 1)

            mint.restoreError = nil
            let restartedHealthy = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
            await restartedHealthy.syncPendingWithMints()
            #expect(restartedHealthy.spendableBalance(unit: "sat") == 8)
            #expect(restartedHealthy.pendingSwaps.isEmpty)
            let rxTx = try #require(restartedHealthy.transactions.first(where: { $0.memo == "codex1-inbound-8" }))
            #expect(rxTx.state == .confirmed)
        }
    }

    @Test("CODEX #1: co-batched .unspent proofs unlock under /v1/restore 404/501 without discarding outputs, allUnspent unlocks, and HTTP 200 [] cleans up double-spent inputs")
    @MainActor
    func recoverPendingSwapsCoBatchedUnlockAllUnspentAndConfirmedEmptyBehavior() async throws {
        let mintURL = "https://mint.example.com"
        let mint = try AuditTestMint()
        let keychain = LockableKeychainMock()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-codex1-mixed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = makeFileStore(in: tempDir)
        let store = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)

        // Seed 32-sat `.unspent` proof in wallet.
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 32)]
            )),
            attemptOnlineSwap: true
        )
        let unspent32 = try #require(store.proofs.first(where: { $0.status == .unspent && $0.proof.amount == 32 }))

        // 1. `allUnspent` while `/v1/restore` returns 404: swap definitely never executed -> safe to unlock & remove intent!
        let neverSwappedDraft = try CashuProtocol.blindMessage(amount: 32, keysetID: mint.keysetID)
        store.pendingSwaps = [
            CashuWalletStore.PendingSwapIntent(
                id: "intent-all-unspent-404",
                mintURL: mintURL,
                unit: "sat",
                keysetID: mint.keysetID,
                inputProofs: [unspent32.proof],
                drafts: [
                    .init(
                        amount: 32,
                        keysetID: mint.keysetID,
                        secret: neverSwappedDraft.secret,
                        blindingFactorHex: neverSwappedDraft.blindingFactor.hexEncodedString(),
                        blindedMessageB_: neverSwappedDraft.message.B_
                    )
                ],
                createdAt: Date()
            )
        ]
        #expect(store.spendableBalance(unit: "sat") == 0)
        mint.restoreError = .httpError(404)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 32)

        // 2. Co-batched `.spent` (8 sat) + genuinely `.unspent` (32 sat) while `/v1/restore` returns 501:
        //    - 32-sat co-batched `.unspent` proof unlocks immediately (`spendableBalance == 32`)
        //    - `PendingSwapIntent` retains the `.spent` 8-sat input AND ALL output `drafts`!
        let spent8 = try mint.mintProof(amount: 8)
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: "double-spent-8",
                proofs: [spent8]
            )),
            attemptOnlineSwap: false
        )
        mint.markSpent(secret: spent8.secret)
        let outDraft32 = try CashuProtocol.blindMessage(amount: 32, keysetID: mint.keysetID)
        let outDraft8 = try CashuProtocol.blindMessage(amount: 8, keysetID: mint.keysetID)
        store.pendingSwaps = [
            CashuWalletStore.PendingSwapIntent(
                id: "intent-cobatched-501",
                mintURL: mintURL,
                unit: "sat",
                keysetID: mint.keysetID,
                inputProofs: [spent8, unspent32.proof],
                drafts: [
                    .init(
                        amount: 32,
                        keysetID: mint.keysetID,
                        secret: outDraft32.secret,
                        blindingFactorHex: outDraft32.blindingFactor.hexEncodedString(),
                        blindedMessageB_: outDraft32.message.B_
                    ),
                    .init(
                        amount: 8,
                        keysetID: mint.keysetID,
                        secret: outDraft8.secret,
                        blindingFactorHex: outDraft8.blindingFactor.hexEncodedString(),
                        blindedMessageB_: outDraft8.message.B_
                    )
                ],
                createdAt: Date()
            )
        ]
        #expect(store.spendableBalance(unit: "sat") == 0)

        mint.restoreError = .httpError(501)
        await store.syncPendingWithMints()

        // Co-batched 32-sat `.unspent` proof is unlocked, while `spent8` and ALL 2 output drafts stay retained!
        #expect(store.spendableBalance(unit: "sat") == 32)
        #expect(store.pendingSwaps.count == 1)
        let narrowed = try #require(store.pendingSwaps.first)
        #expect(narrowed.inputProofs.map(\.secret) == [spent8.secret])
        #expect(narrowed.drafts.count == 2)

        // 3. Once `/v1/restore` returns HTTP 200 `[]` (`restoreConfirmedEmpty == true`),
        //    the truly double-spent 8-sat input is marked `.spent`, its offline claim tx `.failed`,
        //    and the intent is cleanly removed!
        mint.restoreError = nil
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 32)
        #expect(store.proofs.contains { $0.proof.secret == spent8.secret && $0.status == .spent })
        let failedTx = try #require(store.transactions.first(where: { $0.memo == "double-spent-8" }))
        #expect(failedTx.state == .failed)
    }
}
