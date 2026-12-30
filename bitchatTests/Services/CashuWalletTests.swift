//
// CashuWalletTests.swift
// bitchatTests
//
// Tests for NUT-00 BDHKE, NUT-12 offline DLEQ, V3/V4 token encoding/decoding,
// offline-first receive/send, online NUT-03 swap/split, reclaim, and panic wipe.
//

import BitFoundation
import BitSecp256k1
import CryptoKit
import Foundation
import Testing
@testable import bitchat

/// Deterministic in-memory Cashu mint for unit-testing full BDHKE / NUT-03 / NUT-07 flows without network.
private final class MockCashuMint: CashuMintClientProtocol, @unchecked Sendable {
    let keysetID: String
    let unit: String
    var extraKeysets: [CashuKeysetInfo] = []
    var requireExactKeysetIDInSwap = false
    var isOffline = false
    var inputFeePPK = 0
    var dropNextSwapResponse = false
    var dropNextSwapResponseError: CashuMintError?
    var omitSignatureDLEQ = false
    var swapErrorByInputSecret: [String: CashuMintError] = [:]
    var rejectSwapOnceForMintURL: String?
    var swapOverrideError: CashuMintError?
    var fetchKeysOverrideError: CashuMintError?
    var fetchVerifiedKeysetOverrideError: CashuMintError?
    var fetchVerifiedKeysetErrorByID: [String: CashuMintError] = [:]
    var verifiedMetadataUnitOverride: String?
    var verifiedMetadataFeeOverride: Int?
    var restoreOverrideError: CashuMintError?
    var checkStatesOverrideError: CashuMintError?
    var forceCheckStatesUnspent = false
    var omittedFetchKeyAmounts: Set<Int> = []
    var onFetchKeysets: (@Sendable () async -> Void)?
    var onSwapAfterSigning: (@Sendable () async throws -> Void)?
    var onCheckStates: (@Sendable () async -> Void)?
    private var _fetchKeysCallCount = 0
    private var _checkStatesCallCount = 0
    private var _swapCallCount = 0
    private var _lastSwapInputKeysetIDs: [String] = []
    var fetchKeysCallCount: Int { lock.withLock { _fetchKeysCallCount } }
    var checkStatesCallCount: Int { lock.withLock { _checkStatesCallCount } }
    var swapCallCount: Int { lock.withLock { _swapCallCount } }
    var lastSwapInputKeysetIDs: [String] { lock.withLock { _lastSwapInputKeysetIDs } }
    var hasPendingDropError: Bool { lock.withLock { dropNextSwapResponseError != nil } }
    private var _restoreCallCount = 0
    var restoreCallCount: Int { lock.withLock { _restoreCallCount } }
    private let lock = NSLock()
    private var privKeysByAmount: [Int: Data] = [:]
    private var pubKeysByAmount: [Int: String] = [:]
    private var spentSecrets: Set<String> = []
    private var mixedCaseConflictingCheckStates: [String: (CashuProofState, CashuProofState)] = [:]
    private var pendingSecrets: Set<String> = []
    private var issuedSignaturesByB: [String: (CashuBlindedMessage, CashuBlindSignature)] = [:]

    init(
        keysetID: String = "00ad268c4d1f5826",
        unit: String = "sat",
        amounts: [Int] = [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024]
    ) throws {
        self.keysetID = keysetID
        self.unit = unit
        for amount in amounts {
            let key = try BitSecp256k1.SchnorrPrivateKey()
            let pub = try BitSecp256k1.publicKeyFromPrivateKey(key.dataRepresentation)
            privKeysByAmount[amount] = key.dataRepresentation
            pubKeysByAmount[amount] = pub.hexEncodedString()
        }
    }

    func publicKeyData(for amount: Int) throws -> Data {
        let hex = try #require(pubKeysByAmount[amount])
        return try #require(Data(hexString: hex))
    }

    func keysetPublicKeys() -> [Int: String] {
        pubKeysByAmount
    }

    func markSpentElsewhere(secret: String) {
        lock.withLock {
            pendingSecrets.remove(secret)
            _ = spentSecrets.insert(secret)
        }
    }

    func setMixedCaseConflictingCheckState(secret: String, states: (CashuProofState, CashuProofState)?) {
        lock.withLock {
            mixedCaseConflictingCheckStates[secret] = states
        }
    }

    func setPendingAtMint(secret: String, isPending: Bool) {
        lock.withLock {
            if isPending {
                _ = pendingSecrets.insert(secret)
            } else {
                pendingSecrets.remove(secret)
            }
        }
    }

    func mintProof(amount: Int, secret: String = UUID().uuidString, withDLEQ: Bool = true) throws -> CashuProof {
        let mintPriv = try #require(privKeysByAmount[amount])
        let mintPub = try BitSecp256k1.publicKeyFromPrivateKey(mintPriv)
        let draft = try CashuProtocol.blindMessage(amount: amount, keysetID: keysetID, secret: secret)
        let bPrime = try #require(Data(hexString: draft.message.B_))
        let cPrime = try CashuProtocol.signBlindedMessage(B_: bPrime, mintPrivateKey: mintPriv)
        let cPoint = try CashuProtocol.unblindSignature(C_: cPrime, blindingFactor: draft.blindingFactor, mintPublicKey: mintPub)
        let dleq = withDLEQ
            ? try CashuProtocol.createDLEQProof(B_: bPrime, C_: cPrime, mintPrivateKey: mintPriv, blindingFactor: draft.blindingFactor)
            : nil
        return CashuProof(id: keysetID, amount: amount, secret: secret, C: cPoint.hexEncodedString(), dleq: dleq)
    }

    func fetchKeysets(mintURL _: String) async throws -> [CashuKeysetInfo] {
        let hook = lock.withLock { onFetchKeysets }
        if let hook {
            await hook()
        }
        if isOffline { throw CashuMintError.torUnavailable }
        return [CashuKeysetInfo(id: keysetID, unit: unit, active: true, inputFeePPK: inputFeePPK)] + extraKeysets
    }

    func fetchKeys(mintURL _: String, keysetID _: String) async throws -> [Int: String] {
        let (overrideError, omitted) = lock.withLock { () -> (CashuMintError?, Set<Int>) in
            _fetchKeysCallCount += 1
            return (fetchKeysOverrideError, omittedFetchKeyAmounts)
        }
        if isOffline { throw CashuMintError.torUnavailable }
        if let overrideError { throw overrideError }
        return pubKeysByAmount.filter { !omitted.contains($0.key) }
    }

    func fetchVerifiedKeyset(mintURL: String, keysetID: String) async throws -> CashuVerifiedKeysetMetadata {
        if isOffline { throw CashuMintError.torUnavailable }
        let (overrideErr, perIDErr, unitOverride, feeOverride) = lock.withLock {
            (
                fetchVerifiedKeysetOverrideError,
                fetchVerifiedKeysetErrorByID[keysetID.lowercased()],
                verifiedMetadataUnitOverride,
                verifiedMetadataFeeOverride
            )
        }
        if let perIDErr { throw perIDErr }
        if let overrideErr { throw overrideErr }
        let keys = try await fetchKeys(mintURL: mintURL, keysetID: keysetID)
        return CashuVerifiedKeysetMetadata(
            id: keysetID.lowercased(),
            unit: unitOverride ?? unit,
            inputFeePPK: feeOverride ?? inputFeePPK,
            finalExpiry: nil,
            keys: keys
        )
    }

    func swap(mintURL: String, inputs: [CashuProof], outputs: [CashuBlindedMessage]) async throws -> [CashuBlindSignature] {
        try Task.checkCancellation()
        lock.withLock {
            _swapCallCount += 1
            _lastSwapInputKeysetIDs = inputs.map(\.id)
        }
        if isOffline { throw CashuMintError.torUnavailable }
        if requireExactKeysetIDInSwap, inputs.contains(where: { $0.id != keysetID }) {
            throw CashuMintError.httpError(422)
        }
        if let override = lock.withLock({ swapOverrideError }) {
            throw override
        }
        if let perSecretError = lock.withLock({ inputs.compactMap { swapErrorByInputSecret[$0.secret] }.first }) {
            throw perSecretError
        }
        let shouldRejectOnce = lock.withLock { () -> Bool in
            if rejectSwapOnceForMintURL == mintURL {
                rejectSwapOnceForMintURL = nil
                return true
            }
            return false
        }
        if shouldRejectOnce {
            throw CashuMintError.mintRejected("Mint rejected inputs")
        }
        let inputTotal = inputs.reduce(0) { $0 + $1.amount }
        let outputTotal = outputs.reduce(0) { $0 + $1.amount }
        var feeByID: [String: Int] = [keysetID: inputFeePPK]
        for extra in extraKeysets {
            feeByID[extra.id] = extra.inputFeePPK
        }
        let totalPPK = inputs.reduce(0) { $0 + (feeByID[$1.id] ?? inputFeePPK) }
        let expectedFee = totalPPK == 0 ? 0 : (totalPPK + 999) / 1000
        guard inputTotal - expectedFee == outputTotal else {
            throw CashuMintError.mintRejected("Inputs minus fees do not equal outputs")
        }
        try lock.withLock {
            for input in inputs {
                if spentSecrets.contains(input.secret) {
                    throw CashuMintError.mintRejected("Token already spent")
                }
                let priv = try #require(privKeysByAmount[input.amount])
                let cData = try #require(Data(hexString: input.C))
                guard try CashuProtocol.verifyProofWithMintKey(secret: input.secret, C: cData, mintPrivateKey: priv) else {
                    throw CashuMintError.mintRejected("Invalid proof signature")
                }
            }
            for input in inputs {
                spentSecrets.insert(input.secret)
            }
        }
        let sigs: [CashuBlindSignature] = try outputs.map { out in
            let priv = try #require(privKeysByAmount[out.amount])
            let bPrime = try #require(Data(hexString: out.B_))
            let cPrime = try CashuProtocol.signBlindedMessage(B_: bPrime, mintPrivateKey: priv)
            let omitDLEQ = lock.withLock { omitSignatureDLEQ }
            let dleq = omitDLEQ
                ? nil
                : try CashuProtocol.createDLEQProof(B_: bPrime, C_: cPrime, mintPrivateKey: priv)
            let sig = CashuBlindSignature(amount: out.amount, id: keysetID, C_: cPrime.hexEncodedString(), dleq: dleq)
            lock.withLock {
                issuedSignaturesByB[out.B_.lowercased()] = (out, sig)
            }
            return sig
        }
        let afterSignHook = lock.withLock { onSwapAfterSigning }
        if let afterSignHook {
            try await afterSignHook()
        }
        try Task.checkCancellation()
        let droppedError = lock.withLock { () -> CashuMintError? in
            if let custom = dropNextSwapResponseError {
                dropNextSwapResponseError = nil
                return custom
            }
            if dropNextSwapResponse {
                dropNextSwapResponse = false
                return .httpError(502)
            }
            return nil
        }
        if let droppedError {
            throw droppedError
        }
        return sigs
    }

    func checkStates(mintURL _: String, ys: [String]) async throws -> [String: CashuProofState] {
        let hook = lock.withLock { onCheckStates }
        if let hook {
            await hook()
        }
        let (overrideError, forceUnspent, spent, pending, mixedConflicting) = lock.withLock {
            () -> (CashuMintError?, Bool, Set<String>, Set<String>, [String: (CashuProofState, CashuProofState)]) in
            _checkStatesCallCount += 1
            return (checkStatesOverrideError, forceCheckStatesUnspent, spentSecrets, pendingSecrets, mixedCaseConflictingCheckStates)
        }
        if isOffline { throw CashuMintError.torUnavailable }
        if let overrideError { throw overrideError }
        var spentYs = Set<String>()
        for secret in spent {
            if let y = try? CashuProtocol.secretPointY(for: secret) {
                spentYs.insert(y.hexEncodedString().lowercased())
            }
        }
        var pendingYs = Set<String>()
        for secret in pending {
            if let y = try? CashuProtocol.secretPointY(for: secret) {
                pendingYs.insert(y.hexEncodedString().lowercased())
            }
        }
        var mixedConflictingByY: [String: (CashuProofState, CashuProofState)] = [:]
        for (secret, pair) in mixedConflicting {
            if let y = try? CashuProtocol.secretPointY(for: secret) {
                mixedConflictingByY[y.hexEncodedString().lowercased()] = pair
            }
        }
        var result: [String: CashuProofState] = [:]
        for y in ys {
            let key = y.lowercased()
            if let pair = mixedConflictingByY[key] {
                result[key] = pair.0
                result[key.uppercased()] = pair.1
                continue
            }
            if !forceUnspent && spentYs.contains(key) {
                result[key] = .spent
            } else if !forceUnspent && pendingYs.contains(key) {
                result[key] = .pending
            } else {
                result[key] = .unspent
            }
        }
        return result
    }

    func restore(
        mintURL _: String,
        outputs: [CashuBlindedMessage]
    ) async throws -> [(CashuBlindedMessage, CashuBlindSignature)] {
        lock.withLock { _restoreCallCount += 1 }
        if isOffline { throw CashuMintError.torUnavailable }
        if let overrideError = lock.withLock({ restoreOverrideError }) {
            throw overrideError
        }
        return lock.withLock {
            outputs.compactMap { issuedSignaturesByB[$0.B_.lowercased()] }
        }
    }
}

struct CashuWalletTests {

    @Test func bdhkeAndOfflineDLEQVerification() throws {
        let mint = try MockCashuMint()
        let proof = try mint.mintProof(amount: 64, withDLEQ: true)
        let mintPub = try mint.publicKeyData(for: 64)

        #expect(CashuProtocol.verifyDLEQ(proof: proof, mintPublicKey: mintPub))

        // Wrong denomination pubkey must fail offline DLEQ verification
        let wrongPub = try mint.publicKeyData(for: 32)
        #expect(!CashuProtocol.verifyDLEQ(proof: proof, mintPublicKey: wrongPub))
    }

    @Test func nut12DLEQVerifiesUncompressedPointHashAndRejectsCompressedHash() throws {
        // Independent NUT-12 vector built directly from the spec:
        // e = SHA256(hex(uncompressed(R1)) || hex(uncompressed(R2)) || hex(uncompressed(K)) || hex(uncompressed(C')))
        let k = Data(repeating: 0x00, count: 31) + Data([0x07]) // mint private scalar k = 7
        let p = Data(repeating: 0x00, count: 31) + Data([0x05]) // nonce scalar p = 5
        let r = Data(repeating: 0x00, count: 31) + Data([0x03]) // blinding factor r = 3
        let secret = "nut12-uncompressed-vector"

        let K = try BitSecp256k1.publicKeyFromPrivateKey(k)
        let Y = try CashuProtocol.secretPointY(for: secret)
        let rG = try BitSecp256k1.publicKeyFromPrivateKey(r)
        let bPrime = try BitSecp256k1.publicKeyCombine([Y, rG])
        let cPrime = try BitSecp256k1.publicKeyTweakMul(bPrime, scalar: k)
        let C = try CashuProtocol.unblindSignature(C_: cPrime, blindingFactor: r, mintPublicKey: K)

        let r1 = try BitSecp256k1.publicKeyFromPrivateKey(p)
        let r2 = try BitSecp256k1.publicKeyTweakMul(bPrime, scalar: p)

        let uR1 = try BitSecp256k1.publicKeyUncompressed(r1)
        let uR2 = try BitSecp256k1.publicKeyUncompressed(r2)
        let uK = try BitSecp256k1.publicKeyUncompressed(K)
        let uCPrime = try BitSecp256k1.publicKeyUncompressed(cPrime)
        #expect(uR1.count == 65 && uR1.first == 0x04)

        let uncompressedInput = uR1.hexEncodedString()
            + uR2.hexEncodedString()
            + uK.hexEncodedString()
            + uCPrime.hexEncodedString()
        let eUncompressed = Data(SHA256.hash(data: Data(uncompressedInput.utf8)))
        let sUncompressed = try BitSecp256k1.privateKeyTweakAdd(
            p,
            tweak: try BitSecp256k1.privateKeyTweakMul(k, tweak: eUncompressed)
        )
        let validProof = CashuProof(
            id: "00ad268c4d1f5826",
            amount: 1,
            secret: secret,
            C: C.hexEncodedString(),
            dleq: CashuDLEQ(
                e: eUncompressed.hexEncodedString(),
                s: sUncompressed.hexEncodedString(),
                r: r.hexEncodedString()
            )
        )
        #expect(CashuProtocol.verifyDLEQ(proof: validProof, mintPublicKey: K))

        // A non-conforming proof hashed with compressed 33-byte points MUST be rejected
        let compressedInput = r1.hexEncodedString()
            + r2.hexEncodedString()
            + K.hexEncodedString()
            + cPrime.hexEncodedString()
        let eCompressed = Data(SHA256.hash(data: Data(compressedInput.utf8)))
        let sCompressed = try BitSecp256k1.privateKeyTweakAdd(
            p,
            tweak: try BitSecp256k1.privateKeyTweakMul(k, tweak: eCompressed)
        )
        let invalidCompressedProof = CashuProof(
            id: "00ad268c4d1f5826",
            amount: 1,
            secret: secret,
            C: C.hexEncodedString(),
            dleq: CashuDLEQ(
                e: eCompressed.hexEncodedString(),
                s: sCompressed.hexEncodedString(),
                r: r.hexEncodedString()
            )
        )
        #expect(!CashuProtocol.verifyDLEQ(proof: invalidCompressedProof, mintPublicKey: K))
    }

    @Test func swapRequestStripsDLEQMaterialFromInputs() throws {
        let mint = try MockCashuMint()
        let proofWithDLEQ = try mint.mintProof(amount: 64, withDLEQ: true)
        #expect(proofWithDLEQ.dleq != nil)
        let draft = try CashuProtocol.blindMessage(amount: 64, keysetID: mint.keysetID)

        let body = try CashuMintClient.encodeSwapRequestBody(
            inputs: [proofWithDLEQ],
            outputs: [draft.message]
        )
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let encodedInputs = try #require(json["inputs"] as? [[String: Any]])
        #expect(encodedInputs.count == 1)
        #expect(encodedInputs[0]["dleq"] == nil)
        #expect(encodedInputs[0]["secret"] as? String == proofWithDLEQ.secret)
        #expect(encodedInputs[0]["C"] as? String == proofWithDLEQ.C)
    }

    @Test func v4AndV3TokenEncodeDecodeRoundTrip() throws {
        let mint = try MockCashuMint()
        let p1 = try mint.mintProof(amount: 16, withDLEQ: true)
        let p2 = try mint.mintProof(amount: 32, withDLEQ: true)
        let original = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: "coffee on the plane",
            proofs: [p1, p2]
        )

        let v4 = try CashuProtocol.encodeV4Token(original)
        #expect(v4.hasPrefix("cashuB"))
        let decodedV4 = try CashuProtocol.decodeTokens(from: v4)
        #expect(decodedV4 == [original])
        // Also verify display decoder parses our V4 output!
        let info = CashuTokenDecoder.decode(v4, strict: true)
        #expect(info?.amount == 48)
        #expect(info?.mintHost == "mint.example.com")
        #expect(info?.memo == "coffee on the plane")

        let v3 = try CashuProtocol.encodeV3Token(original)
        #expect(v3.hasPrefix("cashuA"))
        let decodedV3 = try CashuProtocol.decodeTokens(from: v3)
        #expect(decodedV3 == [original])
    }

    @Test @MainActor func offlineClaimThenOnlineSyncAndOfflineSend() async throws {
        let mint = try MockCashuMint()
        mint.isOffline = true
        let mintURL = "https://mint.example.com"
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-test-\(UUID().uuidString)")
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Pre-cache keyset so offline NUT-12 DLEQ verification succeeds with zero internet
        store.cacheKeyset(mintURL: mintURL, keysetID: mint.keysetID, keys: mint.keysetPublicKeys())

        let incoming = CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: "camp split",
            proofs: [try mint.mintProof(amount: 64), try mint.mintProof(amount: 32)]
        )
        let encodedIn = try CashuProtocol.encodeV4Token(incoming)

        // 1. Claim completely offline
        let offlineResult = try await store.claimToken(encodedIn, fromPeer: "Maya", attemptOnlineSwap: true)
        #expect(offlineResult == .savedOfflinePendingSwap(amount: 96, unit: "sat", mintHost: "mint.example.com", dleqVerified: true))
        #expect(store.pendingClaimBalancesByUnit["sat"] == 96)
        #expect(store.spendableBalance(unit: "sat") == 0)

        // 2. Come back online -> syncPendingWithMints swaps to confirmed unspent proofs
        mint.isOffline = false
        await store.syncPendingWithMints()
        #expect(store.pendingClaimBalancesByUnit["sat"] == nil)
        #expect(store.spendableBalance(unit: "sat") == 96)

        // 3. Go offline again -> exact subset send (32 sat) works with ZERO network!
        mint.isOffline = true
        let sentToken = try await store.prepareSendToken(amount: 32, unit: "sat", memo: "water", allowOnlineSplit: false)
        #expect(sentToken.hasPrefix("cashuB"))
        #expect(store.spendableBalance(unit: "sat") == 64)

        // 4. Online split send (10 sat from 64 sat proof -> 10 sent + 54 change)
        mint.isOffline = false
        let splitToken = try await store.prepareSendToken(amount: 10, unit: "sat", memo: "tip", allowOnlineSplit: true)
        let decodedSplit = try #require(CashuProtocol.decodeTokens(from: splitToken).first)
        #expect(decodedSplit.totalAmount == 10)
        #expect(store.spendableBalance(unit: "sat") == 54)

        // 5. Reclaim the earlier unclaimed 32 sat send
        let sentTx = try #require(store.transactions.first { $0.amount == 32 && $0.direction == .sent })
        let reclaimed = try await store.reclaimSentTransaction(id: sentTx.id)
        #expect(reclaimed == 32)
        #expect(store.spendableBalance(unit: "sat") == 86)

        // 6. Panic wipe removes all proofs, transactions, and sealed file
        store.wipe()
        #expect(store.spendableBalance(unit: "sat") == 0)
        #expect(store.transactions.isEmpty)
        #expect(store.proofs.isEmpty)
    }

    @Test @MainActor func swapResponseDropRecoversFundsViaNUT09Restore() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-restore-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keychain = PreviewKeychainManager()
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: keychain, fileStore: fileStore, mintClient: mint)

        let incoming = CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: "crash test",
            proofs: [try mint.mintProof(amount: 64), try mint.mintProof(amount: 32)]
        )
        let encoded = try CashuProtocol.encodeV4Token(incoming)

        // Simulate mint executing swap (spending inputs) and response getting lost (502 / disconnect)
        mint.dropNextSwapResponse = true
        let result = try await store.claimToken(encoded, fromPeer: "Alice", attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(result == .savedOfflinePendingSwap(amount: 96, unit: "sat", mintHost: "mint.example.com", dleqVerified: false))
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 0)

        // Simulate app restart by loading a brand-new store from the persisted encrypted wallet file
        let restartedStore = CashuWalletStore.makeForTesting(keychain: keychain, fileStore: fileStore, mintClient: mint)
        #expect(restartedStore.pendingSwaps.count == 1)

        // Sync recovers the full 96 sat via NUT-09 /v1/restore without losing funds
        await restartedStore.syncPendingWithMints()
        #expect(restartedStore.pendingSwaps.isEmpty)
        #expect(restartedStore.spendableBalance(unit: "sat") == 96)
    }

    @Test @MainActor func automaticSyncBacksOffFromAFailingMintButManualSyncRetries() async throws {
        let mint = try MockCashuMint()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-backoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint,
            now: { clock }
        )

        // A swap whose response is lost leaves a pending intent for recovery.
        let incoming = CashuToken(mintURL: "https://mint.example.com", unit: "sat", memo: nil, proofs: [try mint.mintProof(amount: 64)])
        mint.dropNextSwapResponse = true
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(incoming), attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(store.pendingSwaps.count == 1)

        // The mint keeps failing, so the intent stays pending.
        mint.restoreOverrideError = .httpError(500)
        await store.syncPendingWithMints(respectingRecoveryBackoff: true)
        let afterFirst = mint.restoreCallCount
        #expect(store.pendingSwaps.count == 1)

        // An app activation right after does not contact the mint again.
        await store.syncPendingWithMints(respectingRecoveryBackoff: true)
        #expect(mint.restoreCallCount == afterFirst)

        // After the backoff it tries again, and a manual sync always retries.
        clock = clock.addingTimeInterval(CashuWalletStore.swapRecoveryBaseDelay + 1)
        await store.syncPendingWithMints(respectingRecoveryBackoff: true)
        #expect(mint.restoreCallCount == afterFirst + 1)
        await store.syncPendingWithMints()
        #expect(mint.restoreCallCount == afterFirst + 2)
    }

    @Test @MainActor func overflowingV3TokenAmountIsRejectedWithoutTrapping() async throws {
        let mint = try MockCashuMint()
        let p = try mint.mintProof(amount: 1)
        let root: [String: Any] = [
            "token": [[
                "mint": "https://mint.example.com",
                "proofs": [
                    ["id": p.id, "amount": Int.max, "secret": "s1", "C": p.C],
                    ["id": p.id, "amount": 1, "secret": "s2", "C": p.C]
                ]
            ]],
            "unit": "sat"
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: root)
        let b64 = jsonData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let crafted = "cashuA" + b64

        #expect(throws: CashuProtocolError.invalidToken) {
            _ = try CashuProtocol.decodeTokens(from: crafted)
        }
    }

    @Test @MainActor func multiMintV3TokenClaimsAllEntries() async throws {
        let mint = try MockCashuMint()
        let p1 = try mint.mintProof(amount: 16, secret: "mint-a-secret")
        let p2 = try mint.mintProof(amount: 32, secret: "mint-b-secret")
        let root: [String: Any] = [
            "token": [
                [
                    "mint": "https://mint-a.example.com",
                    "proofs": [["id": p1.id, "amount": p1.amount, "secret": p1.secret, "C": p1.C]]
                ],
                [
                    "mint": "https://mint-b.example.com",
                    "proofs": [["id": p2.id, "amount": p2.amount, "secret": p2.secret, "C": p2.C]]
                ]
            ],
            "unit": "sat"
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: root)
        let b64 = jsonData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let v3Multi = "cashuA" + b64

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-multi-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )

        let outcome = try await store.claimToken(v3Multi, fromPeer: "Bob", attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(outcome == .claimedOnline(amount: 48, unit: "sat", mintHost: "mint-a.example.com +1"))
        #expect(store.spendableBalance(unit: "sat") == 48)
        #expect(store.spendableBalance(unit: "sat", mintURL: "https://mint-a.example.com") == 16)
        #expect(store.spendableBalance(unit: "sat", mintURL: "https://mint-b.example.com") == 32)
        #expect(store.isTokenClaimed(v3Multi))
    }

    @Test @MainActor func prepareSendTokenRollsBackWhenPersistenceFails() async throws {
        let mint = try MockCashuMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-unwritable-\(UUID().uuidString)")
        let blockedFileURL = tempDir.appendingPathComponent("wallet.sealed")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: blockedFileURL,
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )

        let incoming = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 32)]
        )
        let encodedIn = try CashuProtocol.encodeV4Token(incoming)
        _ = try await store.claimToken(encodedIn, attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(store.spendableBalance(unit: "sat") == 32)

        // Replace the wallet file with a directory so atomic writeRaw fails
        try FileManager.default.removeItem(at: blockedFileURL)
        try FileManager.default.createDirectory(at: blockedFileURL, withIntermediateDirectories: true)

        await #expect(throws: CashuWalletError.storageUnavailable) {
            _ = try await store.prepareSendToken(amount: 32, unit: "sat", allowOnlineSplit: false)
        }
        // Proof must stay unspent after rollback (never exposed as a duplicate bearer token)
        #expect(store.spendableBalance(unit: "sat") == 32)
    }

    @Test func maliciousCBOROversizedLengthThrowsWithoutTrapping() throws {
        // Exact crafted CBOR bytes: { "m": bstr(UInt64.max) } -> a1616d5bffffffffffffffff
        let rawBytes = try #require(Data(hexString: "a1616d5bffffffffffffffff"))
        let b64 = rawBytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let crafted = "cashuB" + b64

        #expect(throws: CashuProtocolError.invalidToken) {
            _ = try CashuProtocol.decodeTokens(from: crafted)
        }
    }

    @Test @MainActor func multiMintV3TokenRetriesRemainingEntriesAfterPartialRejection() async throws {
        let mint = try MockCashuMint()
        let p1 = try mint.mintProof(amount: 16, secret: "retry-mint-a")
        let p2 = try mint.mintProof(amount: 32, secret: "retry-mint-b")
        let root: [String: Any] = [
            "token": [
                [
                    "mint": "https://mint-a.example.com",
                    "proofs": [["id": p1.id, "amount": p1.amount, "secret": p1.secret, "C": p1.C]]
                ],
                [
                    "mint": "https://mint-b.example.com",
                    "proofs": [["id": p2.id, "amount": p2.amount, "secret": p2.secret, "C": p2.C]]
                ]
            ],
            "unit": "sat"
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: root)
        let b64 = jsonData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let v3Multi = "cashuA" + b64

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-partial-retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )

        // First attempt: mint A swaps cleanly, mint B rejects with HTTP 429
        mint.rejectSwapOnceForMintURL = "https://mint-b.example.com"
        do {
            _ = try await store.claimToken(v3Multi, attemptOnlineSwap: true, allowUntrustedMint: true)
            Issue.record("Expected HTTP 429 failure on mint B")
        } catch {
            // Expected partial failure after mint A succeeded
        }
        #expect(store.spendableBalance(unit: "sat", mintURL: "https://mint-a.example.com") == 16)
        #expect(!store.isTokenClaimed(v3Multi))

        // Retry skips already-claimed mint A (without re-submitting spent inputs) and finishes mint B!
        let retryOutcome = try await store.claimToken(v3Multi, attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(retryOutcome == .claimedOnline(amount: 32, unit: "sat", mintHost: "mint-b.example.com"))
        #expect(store.spendableBalance(unit: "sat") == 48)
        #expect(store.isTokenClaimed(v3Multi))
    }

    @Test @MainActor func concurrentPayCannotDoubleSpendProofWhileOnlineSplitAwaitsKeysets() async throws {
        let mint = try MockCashuMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-concurrent-pay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )

        // Fund wallet with a single 8-sat proof
        let incoming = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 8)]
        )
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(incoming), attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(store.spendableBalance(unit: "sat") == 8)

        // Pause the first online split right inside fetchKeysets
        let gate = CashuAsyncGate()
        mint.onFetchKeysets = {
            await gate.wait()
        }

        let firstPay = Task { @MainActor in
            try await store.prepareSendToken(amount: 3, unit: "sat", allowOnlineSplit: true)
        }
        await gate.waitUntilWaiting()

        // While `/pay 3` is awaiting keysets, `/pay 8` MUST NOT see or export the reserved 8-sat proof!
        #expect(store.spendableBalance(unit: "sat") == 0)
        await #expect(throws: CashuWalletError.insufficientBalance(available: 0, requested: 8)) {
            _ = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        }

        // Release fetchKeysets -> `/pay 3` completes cleanly with 5 sat change
        await gate.open()
        let splitToken = try await firstPay.value
        #expect(splitToken.hasPrefix("cashuB"))
        #expect(store.spendableBalance(unit: "sat") == 5)
    }

    @Test @MainActor func syncPendingWithMintsSkipsLiveOnlineSendSwap() async throws {
        let mint = try MockCashuMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-live-recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )

        // Fund wallet with a single 8-sat proof
        let incoming = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 8)]
        )
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(incoming), attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(store.spendableBalance(unit: "sat") == 8)

        // Pause the online split right AFTER the mint has signed outputs (so /v1/restore would find them)
        let gate = CashuAsyncGate()
        mint.onSwapAfterSigning = {
            await gate.wait()
        }

        let sendTask = Task { @MainActor in
            try await store.prepareSendToken(amount: 3, unit: "sat", allowOnlineSplit: true)
        }
        await gate.waitUntilWaiting()

        // Concurrent wallet sync (e.g. app foregrounding) MUST skip the live intent!
        await store.syncPendingWithMints()

        await gate.open()
        let exported = try await sendTask.value
        let exportedToken = try #require(try CashuProtocol.decodeTokens(from: exported).first)
        let exportedSecrets = Set(exportedToken.proofs.map(\.secret))

        // Only the 5-sat change may be unspent; none of the exported 3-sat proofs may exist as `.unspent`
        #expect(store.spendableBalance(unit: "sat") == 5)
        let unspentSecrets = Set(store.proofs.filter { $0.status == .unspent }.map(\.proof.secret))
        #expect(unspentSecrets.isDisjoint(with: exportedSecrets))
        let pendingSendSum = store.proofs.filter { $0.status == .pendingSend }.reduce(0) { $0 + $1.proof.amount }
        #expect(pendingSendSum == 3)
    }

    @Test @MainActor func claimTokenDeduplicatesRepeatedProofWithinSameToken() async throws {
        let mint = try MockCashuMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-dup-proof-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )
        store.cacheKeyset(mintURL: "https://mint.example.com", keysetID: mint.keysetID, keys: mint.keysetPublicKeys())

        // Token repeats the same 8-sat proof twice
        let repeatedProof = try mint.mintProof(amount: 8, secret: "dup-secret-8", withDLEQ: true)
        let duplicatedToken = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [repeatedProof, repeatedProof]
        )
        let encodedDup = try CashuProtocol.encodeV4Token(duplicatedToken)

        let offlineOutcome = try await store.claimToken(encodedDup, attemptOnlineSwap: false)
        #expect(offlineOutcome == .savedOfflinePendingSwap(amount: 8, unit: "sat", mintHost: "mint.example.com", dleqVerified: true))
        #expect(store.pendingClaimBalancesByUnit["sat"] == 8)

        // Claim another legitimate 4-sat proof offline, then sync online — batch swap MUST succeed!
        let legitToken = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 4, secret: "legit-secret-4", withDLEQ: true)]
        )
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(legitToken), attemptOnlineSwap: false)
        #expect(store.pendingClaimBalancesByUnit["sat"] == 12)

        await store.syncPendingWithMints()
        #expect(store.lastSyncError == nil)
        #expect(store.spendableBalance(unit: "sat") == 12)
        #expect(store.pendingClaimBalancesByUnit["sat"] == nil)
    }

    @Test @MainActor func prepareSendTokenCompactsDLEQToFitPrivateMessageLimitAndRejectsOversizedBeforeCommitting() async throws {
        let mint = try MockCashuMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-wire-limit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )

        // 1. Single 8-sat proof with DLEQ exceeds 255 bytes with DLEQ, but fits when DLEQ is stripped for private chat.
        let eightSat = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 8, withDLEQ: true)]
        )
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(eightSat), attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(store.spendableBalance(unit: "sat") == 8)

        // Online split for 3 sat produces 2 proofs (1 + 2), which exceeds 255 bytes even without DLEQ —
        // MUST reject BEFORE touching the mint or locking the 8-sat proof!
        do {
            _ = try await store.prepareSendToken(
                amount: 3,
                unit: "sat",
                allowOnlineSplit: true,
                maxEncodedUTF8Bytes: PrivateMessagePacket.maxContentUTF8Bytes
            )
            Issue.record("Expected tokenExceedsMessageLimit for 2-proof online split")
        } catch let error as CashuWalletError {
            if case .tokenExceedsMessageLimit(_, let limit) = error {
                #expect(limit == PrivateMessagePacket.maxContentUTF8Bytes)
            } else {
                Issue.record("Unexpected CashuWalletError: \(error)")
            }
        }
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.proofs.filter { $0.status == .pendingSend }.isEmpty)

        // Single-proof 8-sat send compacts by stripping optional DLEQ to fit within 255 bytes!
        let compactToken = try await store.prepareSendToken(
            amount: 8,
            unit: "sat",
            allowOnlineSplit: false,
            maxEncodedUTF8Bytes: PrivateMessagePacket.maxContentUTF8Bytes
        )
        #expect(PrivateMessagePacket.contentFitsOnWire(compactToken))
        let decodedCompact = try #require(try CashuProtocol.decodeTokens(from: compactToken).first)
        #expect(decodedCompact.totalAmount == 8)
        #expect(decodedCompact.proofs.allSatisfy { $0.dleq == nil })

        // 2. Offline exact send with 2 proofs (1 + 2 = 3 sat) exceeds 255 bytes — MUST fail BEFORE marking proofs pendingSend!
        let multiProof = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 1), try mint.mintProof(amount: 2)]
        )
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(multiProof), attemptOnlineSwap: true)
        #expect(store.spendableBalance(unit: "sat") == 3)
        let txCountBefore = store.transactions.count

        do {
            _ = try await store.prepareSendToken(
                amount: 3,
                unit: "sat",
                allowOnlineSplit: false,
                maxEncodedUTF8Bytes: PrivateMessagePacket.maxContentUTF8Bytes
            )
            Issue.record("Expected tokenExceedsMessageLimit for 2-proof offline exact send")
        } catch let error as CashuWalletError {
            if case .tokenExceedsMessageLimit(_, let limit) = error {
                #expect(limit == PrivateMessagePacket.maxContentUTF8Bytes)
            } else {
                Issue.record("Unexpected CashuWalletError: \(error)")
            }
        }
        #expect(store.spendableBalance(unit: "sat") == 3)
        #expect(store.transactions.count == txCountBefore)
    }

    @Test @MainActor func panicWipeDuringFailedOnlineSplitThrowsStorageUnavailableWithoutCrashing() async throws {
        let mint = try MockCashuMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-wipe-split-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )

        let eightSat = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 8)]
        )
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(eightSat), attemptOnlineSwap: true, allowUntrustedMint: true)

        // Suspend fetchKeysets, wipe wallet while suspended, then make the mint throw a network error
        let gate = CashuAsyncGate()
        mint.onFetchKeysets = {
            await gate.wait()
        }

        let sendTask = Task { @MainActor in
            try await store.prepareSendToken(amount: 3, unit: "sat", allowOnlineSplit: true)
        }
        await gate.waitUntilWaiting()

        store.wipe()
        mint.isOffline = true
        await gate.open()

        await #expect(throws: CashuWalletError.storageUnavailable) {
            _ = try await sendTask.value
        }
    }

    @Test @MainActor func nonzeroInputFeePPKWorksAcrossClaimSendSplitOfflineSyncAndReclaim() async throws {
        // Verify NUT-02 JSON decoding of input_fee_ppk (present and omitted)
        let withFeeJSON = Data(#"{"id":"00ad268c4d1f5826","unit":"sat","active":true,"input_fee_ppk":100}"#.utf8)
        let withoutFeeJSON = Data(#"{"id":"00ad268c4d1f5826","unit":"sat","active":true}"#.utf8)
        #expect(try JSONDecoder().decode(CashuKeysetInfo.self, from: withFeeJSON).inputFeePPK == 100)
        #expect(try JSONDecoder().decode(CashuKeysetInfo.self, from: withoutFeeJSON).inputFeePPK == 0)

        let mint = try MockCashuMint()
        mint.inputFeePPK = 100 // 1 sat fee for 1..10 inputs
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-nut02-fees-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )

        // 1. Online claim of 16 sat -> 1 sat fee -> 15 sat net balance
        let incoming16 = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 16)]
        )
        let claimOutcome = try await store.claimToken(try CashuProtocol.encodeV4Token(incoming16), attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(claimOutcome == .claimedOnline(amount: 15, unit: "sat", mintHost: "mint.example.com"))
        #expect(store.spendableBalance(unit: "sat") == 15)

        // 2. Online split send from single 32-sat proof: sending 10 sat costs 1 sat fee -> 21 sat change!
        let incoming32 = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 32)]
        )
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(incoming32), attemptOnlineSwap: true)
        // Balance is now 15 + 31 = 46 sat; send 20 sat (will need split or exact; test split from fresh store)
        let splitDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-nut02-split-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: splitDir) }
        let splitStore = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: splitDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )
        // Give splitStore a single 16-sat proof via a 0-fee minting step, then turn on 100 ppk fee
        mint.inputFeePPK = 0
        _ = try await splitStore.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: "https://mint.example.com",
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 16)]
            )),
            attemptOnlineSwap: true,
            allowUntrustedMint: true
        )
        #expect(splitStore.spendableBalance(unit: "sat") == 16)
        mint.inputFeePPK = 100

        // Split 16-sat proof to send 10 sat with 1 sat fee -> 5 sat change
        let sentToken = try await splitStore.prepareSendToken(amount: 10, unit: "sat", allowOnlineSplit: true)
        let decodedSent = try #require(try CashuProtocol.decodeTokens(from: sentToken).first)
        #expect(decodedSent.totalAmount == 10)
        #expect(splitStore.spendableBalance(unit: "sat") == 5)

        // 3. Reclaim that 10-sat outbound transfer -> 1 sat fee -> +9 sat back (total 14 sat)
        let sentTxID = try #require(splitStore.transactions.first(where: { $0.direction == .sent })?.id)
        let reclaimed = try await splitStore.reclaimSentTransaction(id: sentTxID)
        #expect(reclaimed == 9)
        #expect(splitStore.spendableBalance(unit: "sat") == 14)

        // 4. Offline claim of 8 sat + online syncPendingWithMints -> 1 sat fee -> +7 sat (total 21 sat)
        _ = try await splitStore.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: "https://mint.example.com",
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 8)]
            )),
            attemptOnlineSwap: false
        )
        await splitStore.syncPendingWithMints()
        #expect(splitStore.lastSyncError == nil)
        #expect(splitStore.pendingClaimBalancesByUnit["sat"] == nil)
        #expect(splitStore.spendableBalance(unit: "sat") == 21)
    }

    @Test @MainActor func offlineClaimRollsBackAndThrowsWhenPersistenceFails() async throws {
        let mint = try MockCashuMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-offline-unwritable-\(UUID().uuidString)")
        let blockedFileURL = tempDir.appendingPathComponent("wallet.sealed")
        try FileManager.default.createDirectory(at: blockedFileURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: blockedFileURL,
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )

        let incoming = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 16)]
        )
        let encoded = try CashuProtocol.encodeV4Token(incoming)

        await #expect(throws: CashuWalletError.storageUnavailable) {
            _ = try await store.claimToken(encoded, attemptOnlineSwap: false, allowUntrustedMint: true)
        }
        #expect(!store.isMintTrusted("https://mint.example.com"))
        #expect(store.pendingClaimBalancesByUnit["sat"] == nil)
        #expect(store.proofs.isEmpty)
        #expect(store.transactions.isEmpty)
        #expect(!store.isTokenClaimed(encoded))
    }

    @Test func serverError500WithJSONDetailPreservesHTTPStatusInsteadOfMintRejected() async throws {
        // 500 with JSON detail MUST stay .httpError(500) so NUT-09 recovery intents are never deleted
        let client500 = CashuMintClient(dependencies: .init(
            isNetworkActivationAllowed: { true },
            isTorEnabled: { false },
            awaitTorReady: { true },
            performRequest: { req in
                let body = Data(#"{"detail":"internal database error","code":50000}"#.utf8)
                let resp = HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                return (body, resp)
            }
        ))
        await #expect(throws: CashuMintError.httpError(500)) {
            _ = try await client500.swap(mintURL: "https://mint.example.com", inputs: [], outputs: [])
        }

        // 400 with JSON detail IS a definitive client rejection
        let client400 = CashuMintClient(dependencies: .init(
            isNetworkActivationAllowed: { true },
            isTorEnabled: { false },
            awaitTorReady: { true },
            performRequest: { req in
                let body = Data(#"{"detail":"Token already spent"}"#.utf8)
                let resp = HTTPURLResponse(url: req.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
                return (body, resp)
            }
        ))
        await #expect(throws: CashuMintError.mintRejected("Token already spent")) {
            _ = try await client400.swap(mintURL: "https://mint.example.com", inputs: [], outputs: [])
        }
    }

    @Test @MainActor func spentOfflineClaimIsQuarantinedSoValidPendingClaimsStillSync() async throws {
        let mint = try MockCashuMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-spent-quarantine-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )

        // Receive two offline claims from the same mint
        let spentProof = try mint.mintProof(amount: 8, secret: "spent-elsewhere-secret")
        let validProof = try mint.mintProof(amount: 16, secret: "still-valid-secret")
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(mintURL: "https://mint.example.com", unit: "sat", memo: nil, proofs: [spentProof])),
            attemptOnlineSwap: false,
            allowUntrustedMint: true
        )
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(mintURL: "https://mint.example.com", unit: "sat", memo: nil, proofs: [validProof])),
            attemptOnlineSwap: false
        )
        #expect(store.pendingClaimBalancesByUnit["sat"] == 24)

        // First proof gets redeemed elsewhere before this device comes back online
        mint.markSpentElsewhere(secret: spentProof.secret)

        // Syncing MUST quarantine the spent proof and still settle the valid 16-sat proof!
        await store.syncPendingWithMints()
        #expect(store.pendingClaimBalancesByUnit["sat"] == nil)
        #expect(store.spendableBalance(unit: "sat") == 16)
        #expect(store.proofs.contains { $0.proof.secret == spentProof.secret && $0.status == .spent })
    }

    @Test @MainActor func partiallyRedeemedTransferRemainsReclaimableForUnspentRemainder() async throws {
        let mint = try MockCashuMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-partial-redeem-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )

        // Fund wallet with [4, 8] (12 sat) and send 12 sat (2 proofs in one outgoing transfer)
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: "https://mint.example.com",
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 4), try mint.mintProof(amount: 8)]
            )),
            attemptOnlineSwap: true,
            allowUntrustedMint: true
        )
        let outbound = try await store.prepareSendToken(amount: 12, unit: "sat", allowOnlineSplit: false)
        let sentToken = try #require(try CashuProtocol.decodeTokens(from: outbound).first)
        #expect(sentToken.proofs.count == 2)
        let txID = try #require(store.transactions.first(where: { $0.direction == .sent })?.id)

        // Recipient redeems ONLY the 4-sat proof, leaving the 8-sat proof unspent
        let fourProof = try #require(sentToken.proofs.first(where: { $0.amount == 4 }))
        mint.markSpentElsewhere(secret: fourProof.secret)

        // Sync MUST keep the transaction `.pendingRecipient` (NOT `.confirmed`) so the user can reclaim the 8-sat remainder!
        await store.syncPendingWithMints()
        let txAfterPartial = try #require(store.transactions.first(where: { $0.id == txID }))
        #expect(txAfterPartial.state == .pendingRecipient)

        // Reclaiming recovers the remaining 8 sat cleanly
        let reclaimed = try await store.reclaimSentTransaction(id: txID)
        #expect(reclaimed == 8)
        #expect(store.spendableBalance(unit: "sat") == 8)
    }

    @Test func onionMintURLAllowedOnlyWhenTorEnabled() {
        #expect(CashuMintClient.validatedMintBaseURL("http://examplemint123456.onion", allowOnion: true) != nil)
        #expect(CashuMintClient.validatedMintBaseURL("http://examplemint123456.onion", allowOnion: false) == nil)
        #expect(CashuMintClient.validatedMintBaseURL("http://127.0.0.1:3338", allowOnion: true) == nil)
        #expect(CashuMintClient.validatedMintBaseURL("https://mint.minibits.cash", allowOnion: false) != nil)
    }

    @Test @MainActor func transientTorHTTP429DoesNotQuarantinePendingClaimProofs() async throws {
        let mint = try MockCashuMint()
        let proof = try mint.mintProof(amount: 16)
        let token = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [proof]
        ))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-429-keep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        // Claim offline first so proof sits in `.pendingClaim`
        _ = try await store.claimToken(token, attemptOnlineSwap: false, allowUntrustedMint: true)
        #expect(store.proofs.filter { $0.status == .pendingClaim }.reduce(0) { $0 + $1.proof.amount } == 16)

        // Simulate transient Tor exit 429 during sync: proof must NOT be marked `.spent`
        mint.swapOverrideError = .httpError(429)
        await store.syncPendingWithMints()
        #expect(store.proofs.filter { $0.status == .pendingClaim }.reduce(0) { $0 + $1.proof.amount } == 16)
        #expect(store.proofs.allSatisfy { $0.status == .pendingClaim })

        // Once 429 clears, subsequent sync succeeds and promotes proof to `.unspent`
        mint.swapOverrideError = nil
        await store.syncPendingWithMints()
        #expect(store.spendableBalance(unit: "sat") == 16)
        #expect(store.proofs.filter { $0.status == .pendingClaim }.isEmpty)
    }

    @Test @MainActor func corruptWalletFileFailsClosedAndIsNotOverwritten() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let walletURL = tempDir.appendingPathComponent("wallet.sealed")
        let sentinel = Data("corrupt-or-locked-ciphertext".utf8)
        try sentinel.write(to: walletURL)

        let keychain = PreviewKeychainManager()
        _ = keychain.saveIdentityKey(Data(repeating: 0x42, count: 32), forKey: CashuWalletStore.keyAccount)
        let fileStore = AppSupportFileStore(
            fileURL: walletURL,
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: keychain, fileStore: fileStore, mintClient: try MockCashuMint())
        #expect(store.loadUnavailable)

        // Subsequent cache writes must fail closed without overwriting wallet.sealed
        store.cacheKeyset(mintURL: "https://mint.example.com", keysetID: "009a", keys: [1: "02aa"])
        #expect(try Data(contentsOf: walletURL) == sentinel)
    }

    @Test func transient4xxWithJSONDetailPreservesHTTPStatusInsteadOfMintRejected() async throws {
        // Transient proxy/Tor-exit 4xx statuses often include a JSON `detail` payload
        // (e.g. FastAPI 429 rate-limits, Cloudflare/WAF 403). They MUST preserve their
        // HTTP status code so `isDefinitiveRejection` never quarantines valid proofs.
        for code in [403, 404, 408, 429, 451] {
            let client = CashuMintClient(dependencies: .init(
                isNetworkActivationAllowed: { true },
                isTorEnabled: { false },
                awaitTorReady: { true },
                performRequest: { req in
                    let body = Data(#"{"detail":"Rate limit or proxy block"}"#.utf8)
                    let resp = HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
                    return (body, resp)
                }
            ))
            await #expect(throws: CashuMintError.httpError(code)) {
                _ = try await client.swap(mintURL: "https://mint.example.com", inputs: [], outputs: [])
            }
        }

        // 422 with JSON detail remains a definitive mint rejection.
        let client422 = CashuMintClient(dependencies: .init(
            isNetworkActivationAllowed: { true },
            isTorEnabled: { false },
            awaitTorReady: { true },
            performRequest: { req in
                let body = Data(#"{"detail":"Invalid blinded message"}"#.utf8)
                let resp = HTTPURLResponse(url: req.url!, statusCode: 422, httpVersion: nil, headerFields: nil)!
                return (body, resp)
            }
        ))
        await #expect(throws: CashuMintError.mintRejected("Invalid blinded message")) {
            _ = try await client422.swap(mintURL: "https://mint.example.com", inputs: [], outputs: [])
        }
    }

    @Test @MainActor func sameMintIndependentOfflineClaimsReconcileTransactionStatesIndependently() async throws {
        let mint = try MockCashuMint()
        let goodProof = try mint.mintProof(amount: 8)
        let spentProof = try mint.mintProof(amount: 4)
        let goodToken = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: "good",
            proofs: [goodProof]
        ))
        let spentToken = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: "spent",
            proofs: [spentProof]
        ))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-indep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        _ = try await store.claimToken(goodToken, attemptOnlineSwap: false, allowUntrustedMint: true)
        _ = try await store.claimToken(spentToken, attemptOnlineSwap: false)
        mint.markSpentElsewhere(secret: spentProof.secret)

        await store.syncPendingWithMints()

        let goodTx = try #require(store.transactions.first(where: { $0.memo == "good" }))
        let spentTx = try #require(store.transactions.first(where: { $0.memo == "spent" }))
        #expect(goodTx.state == .confirmed)
        #expect(spentTx.state == .failed)
        #expect(store.spendableBalance(unit: "sat") == 8)
    }

    @Test @MainActor func unspentPendingClaimsAreNotQuarantinedOnHTTP422OrMintRejectionAndBatchStillSplits() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let rejectedProof = try mint.mintProof(amount: 8, secret: "short-keyset-or-fee-race-8")
        let healthyProof = try mint.mintProof(amount: 16, secret: "healthy-sibling-16")
        let rejectedToken = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: "unspent-422",
            proofs: [rejectedProof]
        ))
        let healthyToken = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: "healthy",
            proofs: [healthyProof]
        ))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-unspent-422-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        _ = try await store.claimToken(rejectedToken, attemptOnlineSwap: false, allowUntrustedMint: true)
        _ = try await store.claimToken(healthyToken, attemptOnlineSwap: false)

        // 1. Plain HTTP 422 (e.g. cdk-mintd short keyset ID deserialization) on one entry:
        //    batch MUST split so healthyProof settles, while unspent rejectedProof stays .pendingClaim!
        mint.swapErrorByInputSecret[rejectedProof.secret] = .httpError(422)
        await store.syncPendingWithMints()
        #expect(store.spendableBalance(unit: "sat") == 16)
        #expect(store.proofs.contains { $0.proof.secret == rejectedProof.secret && $0.status == .pendingClaim })
        #expect(!store.proofs.contains { $0.proof.secret == rejectedProof.secret && $0.status == .spent })
        #expect(store.transactions.first { $0.memo == "unspent-422" }?.state == .pendingOffline)

        // 2. Non-spent .mintRejected (fee/keyset mismatch) and .invalidMintURL also keep unspent proof .pendingClaim.
        mint.swapErrorByInputSecret[rejectedProof.secret] = .mintRejected("Keyset is not known.")
        await store.syncPendingWithMints()
        #expect(store.proofs.contains { $0.proof.secret == rejectedProof.secret && $0.status == .pendingClaim })
        #expect(store.transactions.first { $0.memo == "unspent-422" }?.state == .pendingOffline)

        mint.swapErrorByInputSecret[rejectedProof.secret] = .invalidMintURL
        await store.syncPendingWithMints()
        #expect(store.proofs.contains { $0.proof.secret == rejectedProof.secret && $0.status == .pendingClaim })
        #expect(store.transactions.first { $0.memo == "unspent-422" }?.state == .pendingOffline)

        // 3. Once the mint/client rejection clears, the preserved proof settles cleanly without losing sats.
        mint.swapErrorByInputSecret.removeAll()
        await store.syncPendingWithMints()
        #expect(store.spendableBalance(unit: "sat") == 24)
        #expect(store.transactions.first { $0.memo == "unspent-422" }?.state == .confirmed)

        // 4. Conversely, if a proof races to spent right after pre-check, post-swap checkStates confirms .spent and quarantines it.
        let raceSpentProof = try mint.mintProof(amount: 4, secret: "race-spent-during-swap-4")
        let raceSpentToken = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: "race-spent",
            proofs: [raceSpentProof]
        ))
        _ = try await store.claimToken(raceSpentToken, attemptOnlineSwap: false)
        mint.checkStatesOverrideError = .httpError(503)
        mint.swapErrorByInputSecret[raceSpentProof.secret] = .mintRejected("Token already spent")
        // Pre-check fails 503, swap throws mintRejected, and if checkStates is still unreachable it stays .pendingClaim safely:
        await store.syncPendingWithMints()
        #expect(store.proofs.contains { $0.proof.secret == raceSpentProof.secret && $0.status == .pendingClaim })
        // Once checkStates confirms .spent, it quarantines to .spent and marks the tx .failed:
        mint.checkStatesOverrideError = nil
        mint.markSpentElsewhere(secret: raceSpentProof.secret)
        await store.syncPendingWithMints()
        #expect(store.proofs.contains { $0.proof.secret == raceSpentProof.secret && $0.status == .spent })
        #expect(store.transactions.first { $0.memo == "race-spent" }?.state == .failed)
    }

    @Test @MainActor func unstructuredHTTP400AfterUpstreamSwapCommitPreservesRecoveryIntent() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let keychain = PreviewKeychainManager()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-proxy-400-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: keychain, fileStore: fileStore, mintClient: mint)

        let incoming = CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: "proxy-400",
            proofs: [try mint.mintProof(amount: 16)]
        )
        let encoded = try CashuProtocol.encodeV4Token(incoming)

        // Upstream mint executes swap and burns input, then intermediary proxy returns unstructured HTTP 400.
        mint.dropNextSwapResponseError = .httpError(400)
        let outcome = try await store.claimToken(encoded, attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(outcome == .savedOfflinePendingSwap(amount: 16, unit: "sat", mintHost: "mint.example.com", dleqVerified: false))
        #expect(store.pendingSwaps.count == 1)

        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 16)
        #expect(store.transactions.first { $0.memo == "proxy-400" }?.state == .confirmed)
    }

    @Test @MainActor func swappedAndRecoveredProofsWithoutDLEQRecordFalseOfflineVerification() async throws {
        let mint = try MockCashuMint()
        mint.omitSignatureDLEQ = true
        let mintURL = "https://mint.example.com"
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-no-dleq-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        // 1. Online claim without mint DLEQ
        let tok16 = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 16, withDLEQ: false)]
        ))
        _ = try await store.claimToken(tok16, attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(store.proofs.allSatisfy { !$0.dleqVerifiedOffline && $0.proof.dleq == nil })

        // 2. Online split (16 -> 10 sent + 6 change) and reclaim without mint DLEQ
        _ = try await store.prepareSendToken(amount: 10, unit: "sat", allowOnlineSplit: true)
        #expect(store.proofs.filter { $0.status != .spent }.allSatisfy { !$0.dleqVerifiedOffline })
        let sentID = try #require(store.transactions.first { $0.direction == .sent }?.id)
        _ = try await store.reclaimSentTransaction(id: sentID)
        #expect(store.proofs.filter { $0.status == .unspent }.allSatisfy { !$0.dleqVerifiedOffline })

        // 3. Offline claim sync + NUT-09 recovery without mint DLEQ
        let tokOffline = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 4, withDLEQ: false)]
        ))
        _ = try await store.claimToken(tokOffline, attemptOnlineSwap: false)
        await store.syncPendingWithMints()
        #expect(store.proofs.filter { $0.status == .unspent }.allSatisfy { !$0.dleqVerifiedOffline })

        let tokRestore = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 8, withDLEQ: false)]
        ))
        mint.dropNextSwapResponse = true
        _ = try await store.claimToken(tokRestore, attemptOnlineSwap: true)
        await store.syncPendingWithMints()
        #expect(store.spendableBalance(unit: "sat") == 28)
        #expect(store.proofs.filter { $0.status == .unspent }.allSatisfy { !$0.dleqVerifiedOffline })
    }

    @Test @MainActor func concurrentMultiMintClaimReservesAllMintsUpfront() async throws {
        let mint = try MockCashuMint()
        let p1 = try mint.mintProof(amount: 8)
        let p2 = try mint.mintProof(amount: 4)
        let v3Payload: [String: Any] = [
            "unit": "sat",
            "token": [
                [
                    "mint": "https://mint-a.example.com",
                    "proofs": [[
                        "id": p1.id, "amount": p1.amount, "secret": p1.secret, "C": p1.C
                    ]]
                ],
                [
                    "mint": "https://mint-b.example.com",
                    "proofs": [[
                        "id": p2.id, "amount": p2.amount, "secret": p2.secret, "C": p2.C
                    ]]
                ]
            ]
        ]
        let json = try JSONSerialization.data(withJSONObject: v3Payload)
        let base64URL = json.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let rawToken = "cashuA\(base64URL)"

        let gate = CashuAsyncGate()
        mint.onFetchKeysets = {
            await gate.wait()
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-multimint-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        let firstTask = Task { try await store.claimToken(rawToken, attemptOnlineSwap: true, allowUntrustedMint: true) }
        await gate.waitUntilWaiting()

        // While Call 1 is paused mid-swap on mint-a, Call 2 MUST see both mint-a and mint-b as already in-flight.
        let secondOutcome = try await store.claimToken(rawToken, attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(secondOutcome == .alreadyClaimed)

        await gate.open()
        let firstOutcome = try await firstTask.value
        guard case .claimedOnline(let amount, let unit, _) = firstOutcome else {
            Issue.record("Expected online claim outcome, got \(firstOutcome)")
            return
        }
        #expect(amount == 12)
        #expect(unit == "sat")
        #expect(store.spendableBalance(unit: "sat") == 12)
    }

    @Test @MainActor func syncPendingWithMintsSkipsLockedReclaimInFlightSentProofs() async throws {
        let mint = try MockCashuMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-reclaim-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        let incoming = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 16)]
        )
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(incoming), attemptOnlineSwap: true, allowUntrustedMint: true)
        _ = try await store.prepareSendToken(amount: 16, unit: "sat", allowOnlineSplit: false)
        let sentTxID = try #require(store.transactions.first(where: { $0.direction == .sent })?.id)

        // Pause reclaim mid-swap right after the sent proof has been reserved.
        let gate = CashuAsyncGate()
        mint.onFetchKeysets = {
            await gate.wait()
        }

        let reclaimTask = Task { try await store.reclaimSentTransaction(id: sentTxID) }
        await gate.waitUntilWaiting()

        // Concurrent syncPendingWithMints MUST NOT poll NUT-07 for the locked pending-send proof.
        await store.syncPendingWithMints()
        #expect(mint.checkStatesCallCount == 0)

        await gate.open()
        let reclaimed = try await reclaimTask.value
        #expect(reclaimed == 16)
        #expect(store.spendableBalance(unit: "sat") == 16)
    }

    @Test @MainActor func recoverPendingSwapsReconcilesCrashedReclaimSentTransaction() async throws {
        let mint = try MockCashuMint()
        let keychain = PreviewKeychainManager()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-reclaim-crash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: keychain, fileStore: fileStore, mintClient: mint)

        let incoming = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 16)]
        )
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(incoming), attemptOnlineSwap: true, allowUntrustedMint: true)
        _ = try await store.prepareSendToken(amount: 16, unit: "sat", allowOnlineSplit: false)
        let sentTxID = try #require(store.transactions.first(where: { $0.direction == .sent })?.id)

        // Mint executes the reclaim swap and burns the input, then drops the HTTP response (simulating crash mid-settlement).
        mint.dropNextSwapResponse = true
        await #expect(throws: Error.self) {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
        }
        #expect(store.spendableBalance(unit: "sat") == 0)

        // Fresh wallet instance reloads from disk and recovers via NUT-09.
        let restarted = CashuWalletStore.makeForTesting(keychain: keychain, fileStore: fileStore, mintClient: mint)
        await restarted.syncPendingWithMints()

        #expect(restarted.spendableBalance(unit: "sat") == 16)
        let originalSentTx = try #require(restarted.transactions.first(where: { $0.id == sentTxID }))
        #expect(originalSentTx.state == .failed)
        let reclaimedTx = try #require(restarted.transactions.first(where: { $0.direction == .reclaimed }))
        #expect(reclaimedTx.state == .confirmed)
        #expect(reclaimedTx.amount == 16)
    }

    @Test @MainActor func wireLayerDuplicateCheckStateRowsKeepRecoveryClaimAndSendLocked() async throws {
        let mintURL = "https://mint.example.com"
        let keysetID = "00ad268c4d1f5826"
        let wireMint = try WireCheckStateStubMint(keysetID: keysetID)
        let realClient = CashuMintClient(dependencies: CashuMintClient.Dependencies(
            isNetworkActivationAllowed: { true },
            isTorEnabled: { false },
            awaitTorReady: { true },
            performRequest: { request in
                try await wireMint.handle(request)
            }
        ))

        let keychain = PreviewKeychainManager()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-wire-dup-\(UUID().uuidString)")
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu-wire-dup",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(keychain: keychain, fileStore: fileStore, mintClient: realClient)

        // 1. Step 0 (recoverPendingSwaps): empty /v1/restore + mixed-case [PENDING, SPENT] and
        //    [UNSPENT, SPENT] rows must keep the PendingSwapIntent locked.
        let pStep0 = try await wireMint.mintProof(amount: 4, secret: "wire-dup-step0-4")
        let step0PID = StoredCashuProof.makeID(mintURL: mintURL, keysetID: pStep0.id, secret: pStep0.secret)
        let tokenStep0 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [pStep0]))
        await wireMint.setFailNextSwap502(true)
        _ = try await store.claimToken(tokenStep0, attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(store.pendingSwaps.count == 1)
        await wireMint.setFailNextSwap502(false)

        let yStep0 = try CashuProtocol.secretPointY(for: pStep0.secret).hexEncodedString()
        try await wireMint.setCheckStateRows(
            forSecret: pStep0.secret,
            rows: [(yStep0.uppercased(), "PENDING"), (yStep0.lowercased(), "SPENT")]
        )
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 0)
        #expect(!store.claimedInputProofIDs.contains(step0PID))
        #expect(!store.proofs.contains { $0.id == step0PID && $0.status == .spent })
        #expect(store.transactions.first { $0.tokenString == tokenStep0 }?.state == .pendingOffline)

        try await wireMint.setCheckStateRows(
            forSecret: pStep0.secret,
            rows: [(yStep0.uppercased(), "UNSPENT"), (yStep0.lowercased(), "SPENT")]
        )
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(!store.claimedInputProofIDs.contains(step0PID))

        // Once the conflict clears back to UNSPENT, Step 0 + Step 1 settle the 4 sat.
        try await wireMint.setCheckStateRows(forSecret: pStep0.secret, rows: nil)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 4)
        #expect(store.transactions.first { $0.tokenString == tokenStep0 }?.state == .confirmed)

        // 2. Step 1 (.pendingClaim pre-check): conflicting [PENDING, SPENT] keeps pClaimLocked
        //    in .pendingClaim while healthy sibling pClaimGood settles.
        let pClaimLocked = try await wireMint.mintProof(amount: 4, secret: "wire-dup-claim-locked-4")
        let pClaimGood = try await wireMint.mintProof(amount: 8, secret: "wire-dup-claim-good-8")
        let tokClaimLocked = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [pClaimLocked]))
        let tokClaimGood = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [pClaimGood]))
        _ = try await store.claimToken(tokClaimLocked, attemptOnlineSwap: false)
        _ = try await store.claimToken(tokClaimGood, attemptOnlineSwap: false)

        let yClaimLocked = try CashuProtocol.secretPointY(for: pClaimLocked.secret).hexEncodedString()
        try await wireMint.setCheckStateRows(
            forSecret: pClaimLocked.secret,
            rows: [(yClaimLocked.uppercased(), "PENDING"), (yClaimLocked.lowercased(), "SPENT")]
        )
        await store.syncPendingWithMints()
        #expect(store.proofs.contains { $0.proof.secret == pClaimLocked.secret && $0.status == .pendingClaim })
        #expect(store.transactions.first { $0.tokenString == tokClaimLocked }?.state == .pendingOffline)
        #expect(store.transactions.first { $0.tokenString == tokClaimGood }?.state == .confirmed)
        #expect(store.spendableBalance(unit: "sat") == 12)

        try await wireMint.setCheckStateRows(forSecret: pClaimLocked.secret, rows: nil)
        await store.syncPendingWithMints()
        #expect(store.spendableBalance(unit: "sat") == 16)
        #expect(store.transactions.first { $0.tokenString == tokClaimLocked }?.state == .confirmed)

        // 3. Step 2 (.pendingSend refresh): conflicting [PENDING, SPENT] keeps sent4 .pendingSend
        //    and reclaimable while externally spent sent8 confirms.
        let send4Token = try await store.prepareSendToken(amount: 4, unit: "sat", allowOnlineSplit: false)
        let sent4TxID = try #require(store.transactions.first { $0.direction == .sent && $0.amount == 4 }?.id)
        let sent4Secret = try #require(try CashuProtocol.decodeTokens(from: send4Token).first?.proofs.first?.secret)
        let send8Token = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        let sent8TxID = try #require(store.transactions.first { $0.direction == .sent && $0.amount == 8 }?.id)
        let sent8Secret = try #require(try CashuProtocol.decodeTokens(from: send8Token).first?.proofs.first?.secret)

        await wireMint.markSpent(secret: sent8Secret)
        let ySent4 = try CashuProtocol.secretPointY(for: sent4Secret).hexEncodedString()
        try await wireMint.setCheckStateRows(
            forSecret: sent4Secret,
            rows: [(ySent4.uppercased(), "PENDING"), (ySent4.lowercased(), "SPENT")]
        )
        await store.syncPendingWithMints()
        #expect(store.proofs.contains { $0.proof.secret == sent4Secret && $0.status == .pendingSend })
        #expect(store.transactions.first { $0.id == sent4TxID }?.state == .pendingRecipient)
        #expect(store.transactions.first { $0.id == sent8TxID }?.state == .confirmed)

        try await wireMint.setCheckStateRows(forSecret: sent4Secret, rows: nil)
        let reclaimed = try await store.reclaimSentTransaction(id: sent4TxID)
        #expect(reclaimed == 4)
        #expect(store.spendableBalance(unit: "sat") == 8)
    }

    @Test @MainActor func mockMixedCaseConflictingCheckStatesProtectPendingSwapClaimAndSend() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-mock-mixed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        // Step 0: mixed-case dictionary [lower: .spent, upper: .pending] keeps intent intact.
        let pStep0 = try mint.mintProof(amount: 4, secret: "mock-conflict-step0-4")
        let tokStep0 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [pStep0]))
        mint.swapOverrideError = .httpError(502)
        _ = try await store.claimToken(tokStep0, attemptOnlineSwap: true, allowUntrustedMint: true)
        mint.swapOverrideError = nil
        mint.setMixedCaseConflictingCheckState(secret: pStep0.secret, states: (.spent, .pending))
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 0)

        mint.setMixedCaseConflictingCheckState(secret: pStep0.secret, states: nil)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 4)

        // Step 1: mixed-case [.spent, .pending] keeps offline claim .pendingClaim while sibling settles.
        let pLocked = try mint.mintProof(amount: 4, secret: "mock-conflict-claim-4")
        let pGood = try mint.mintProof(amount: 8, secret: "mock-conflict-good-8")
        let tokLocked = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [pLocked]))
        let tokGood = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [pGood]))
        _ = try await store.claimToken(tokLocked, attemptOnlineSwap: false)
        _ = try await store.claimToken(tokGood, attemptOnlineSwap: false)
        mint.setMixedCaseConflictingCheckState(secret: pLocked.secret, states: (.spent, .pending))
        await store.syncPendingWithMints()
        #expect(store.proofs.contains { $0.proof.secret == pLocked.secret && $0.status == .pendingClaim })
        #expect(store.transactions.first { $0.tokenString == tokLocked }?.state == .pendingOffline)
        #expect(store.transactions.first { $0.tokenString == tokGood }?.state == .confirmed)
        #expect(store.spendableBalance(unit: "sat") == 12)

        mint.setMixedCaseConflictingCheckState(secret: pLocked.secret, states: nil)
        await store.syncPendingWithMints()
        #expect(store.spendableBalance(unit: "sat") == 16)

        // Step 2: mixed-case [.spent, .pending] keeps sent proof .pendingSend while spent sibling confirms.
        let outbound4 = try await store.prepareSendToken(amount: 4, unit: "sat", allowOnlineSplit: false)
        let sent4TxID = try #require(store.transactions.first { $0.direction == .sent && $0.amount == 4 }?.id)
        let sent4Secret = try #require(try CashuProtocol.decodeTokens(from: outbound4).first?.proofs.first?.secret)
        let outbound8 = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        let sent8TxID = try #require(store.transactions.first { $0.direction == .sent && $0.amount == 8 }?.id)
        let sent8Secret = try #require(try CashuProtocol.decodeTokens(from: outbound8).first?.proofs.first?.secret)

        mint.markSpentElsewhere(secret: sent8Secret)
        mint.setMixedCaseConflictingCheckState(secret: sent4Secret, states: (.spent, .pending))
        await store.syncPendingWithMints()
        #expect(store.proofs.contains { $0.proof.secret == sent4Secret && $0.status == .pendingSend })
        #expect(store.transactions.first { $0.id == sent4TxID }?.state == .pendingRecipient)
        #expect(store.transactions.first { $0.id == sent8TxID }?.state == .confirmed)
    }

    @Test @MainActor func recoverPendingSwapsDefersFetchKeysUntilRestoreReturnsSignaturesAndPreservesCachedKeys() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let keychain = PreviewKeychainManager()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-defer-fetchkeys-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: keychain, fileStore: fileStore, mintClient: mint)

        // 1. Uncommitted intent with empty cachedKeysets and failing /v1/keys/{id} (HTTP 404):
        //    recoverPendingSwaps must skip fetchKeys when /v1/restore returns [] and fall through to /v1/checkstate.
        let p4 = try mint.mintProof(amount: 4, secret: "defer-keys-unspent-4")
        let token4 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p4]))
        mint.swapOverrideError = .httpError(502)
        _ = try await store.claimToken(token4, attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(store.pendingSwaps.count == 1)

        store.cachedKeysets.removeAll()
        mint.fetchKeysOverrideError = .httpError(404)
        let fetchKeysBefore = mint.fetchKeysCallCount
        await store.syncPendingWithMints()
        // Step 0 defers fetchKeys, resolves via /v1/checkstate into .pendingClaim, and Step 1 hits 404 on fetchKeys.
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.proofs.contains { $0.proof.secret == p4.secret && $0.status == .pendingClaim })
        // Now verify an externally spent uncommitted intent also clears with zero fetchKeys calls.
        let p2 = try mint.mintProof(amount: 2, secret: "defer-keys-spent-2")
        let token2 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p2]))
        store.cachedKeysets[mintURL] = [mint.keysetID: mint.keysetPublicKeys()]
        mint.markSpentElsewhere(secret: p2.secret)
        _ = try await store.claimToken(token2, attemptOnlineSwap: true)
        #expect(store.pendingSwaps.count == 1)

        // Remove p4 temporarily so Step 1 does not trigger fetchKeys, leaving only Step 0 recovery.
        store.proofs.removeAll { $0.proof.secret == p4.secret }
        store.cachedKeysets.removeAll()
        let fetchKeysBeforeSpent = mint.fetchKeysCallCount
        await store.syncPendingWithMints()
        #expect(mint.fetchKeysCallCount == fetchKeysBeforeSpent)
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.transactions.first { $0.tokenString == token2 }?.state == .failed)
        #expect(!store.isTokenClaimed(token2))

        // 2. Committed intent (dropNextSwapResponse = true) with partial cachedKeysets:
        //    fetchKeys runs on demand when /v1/restore returns signatures, validates completeness,
        //    and merges fetched keys without discarding existing cached denominations.
        mint.fetchKeysOverrideError = nil
        mint.swapOverrideError = nil
        let p8 = try mint.mintProof(amount: 8, secret: "defer-keys-restore-8")
        let token8 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p8]))
        mint.dropNextSwapResponse = true
        _ = try await store.claimToken(token8, attemptOnlineSwap: true)
        #expect(store.pendingSwaps.count == 1)

        // Cache only denomination 16 (missing needed 8) and omit 8 from fetchKeys -> must keep intent intact.
        let pub16 = try #require(mint.keysetPublicKeys()[16])
        store.cachedKeysets[mintURL] = [mint.keysetID: [16: pub16]]
        mint.omittedFetchKeyAmounts = [8]
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 0)

        // Now return complete keys (omitting 16 from fetchKeys to prove merge preserves cached 16).
        mint.omittedFetchKeyAmounts = [16]
        let fetchKeysBeforeRestore = mint.fetchKeysCallCount
        await store.syncPendingWithMints()
        #expect(mint.fetchKeysCallCount == fetchKeysBeforeRestore + 1)
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.cachedKeysets[mintURL]?[mint.keysetID]?[16] == pub16)
        #expect(store.cachedKeysets[mintURL]?[mint.keysetID]?[8] != nil)
        #expect(store.transactions.first { $0.tokenString == token8 }?.state == .confirmed)
        #expect(fetchKeysBefore >= 0)
    }

    @Test @MainActor func onlineClaimTransactionLinkageIsolatesIndependentClaimsAndPreservesAuditInvariants() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let keychain = PreviewKeychainManager()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-claim-tx-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: keychain, fileStore: fileStore, mintClient: mint)

        // Seed 8 sat spendable for an online split test.
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [try mint.mintProof(amount: 8)])),
            attemptOnlineSwap: true,
            allowUntrustedMint: true
        )

        // Create two independent ambiguous online-claim intents (Tx A commits and drops 502; Tx B fails 502 before commit).
        let pA = try mint.mintProof(amount: 4, secret: "linked-claim-a-4")
        let tokA = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: "txA", proofs: [pA]))
        mint.dropNextSwapResponse = true
        _ = try await store.claimToken(tokA, attemptOnlineSwap: true)

        let pB = try mint.mintProof(amount: 2, secret: "linked-claim-b-2")
        let tokB = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: "txB", proofs: [pB]))
        mint.swapOverrideError = .httpError(502)
        _ = try await store.claimToken(tokB, attemptOnlineSwap: true)

        // Also trigger an online split (8 -> 3 + 5) with dropped 502 response.
        mint.swapOverrideError = nil
        mint.dropNextSwapResponse = true
        await #expect(throws: CashuWalletError.self) {
            _ = try await store.prepareSendToken(amount: 3, unit: "sat", allowOnlineSplit: true)
        }
        #expect(store.pendingSwaps.count == 3)

        // Keep Tx B's swap failing 502 so Tx B stays .pendingOffline while Tx A and the online split recover via NUT-09.
        mint.swapOverrideError = .httpError(502)
        await store.syncPendingWithMints()
        #expect(store.transactions.first { $0.tokenString == tokA }?.state == .confirmed)
        #expect(store.transactions.first { $0.tokenString == tokB }?.state == .pendingOffline)
        #expect(store.spendableBalance(unit: "sat") == 12)

        // Now create Tx C (externally spent) while Tx B is still .pendingOffline:
        // clearing Tx C must fail ONLY Tx C, preserve knownSpentUnclaimedIDs (not claimedInputProofIDs), and keep Tx B pending.
        let pC = try mint.mintProof(amount: 1, secret: "linked-claim-c-spent-1")
        let tokC = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: "txC", proofs: [pC]))
        mint.markSpentElsewhere(secret: pC.secret)
        _ = try await store.claimToken(tokC, attemptOnlineSwap: true)

        await store.syncPendingWithMints()
        #expect(store.transactions.first { $0.tokenString == tokC }?.state == .failed)
        #expect(store.transactions.first { $0.tokenString == tokB }?.state == .pendingOffline)
        #expect(!store.isTokenClaimed(tokC))
        await #expect(throws: CashuWalletError.self) {
            _ = try await store.claimToken(tokC, attemptOnlineSwap: false)
        }

        // Multi-proof online claim [p4, p8] with p4 externally spent under /v1/restore HTTP 501:
        // narrowed PendingSwapIntent retains origin/claimTransactionID/drafts while p8 unfreezes with claimTransactionID.
        let pMixedSpent = try mint.mintProof(amount: 4, secret: "linked-mixed-spent-4")
        let pMixedValid = try mint.mintProof(amount: 8, secret: "linked-mixed-valid-8")
        let tokMixed = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: "txMixed", proofs: [pMixedSpent, pMixedValid])
        )
        mint.markSpentElsewhere(secret: pMixedSpent.secret)
        _ = try await store.claimToken(tokMixed, attemptOnlineSwap: true)
        let mixedTxID = try #require(store.transactions.first { $0.tokenString == tokMixed }?.id)

        mint.restoreOverrideError = .httpError(501)
        mint.swapOverrideError = nil
        await store.syncPendingWithMints()

        // pMixedValid settled (+8) and Tx B settled (+2) -> total 22; txMixed stays .pendingOffline while narrowed intent persists.
        #expect(store.spendableBalance(unit: "sat") == 22)
        #expect(store.transactions.first { $0.id == mixedTxID }?.state == .pendingOffline)
        #expect(store.transactions.first { $0.tokenString == tokB }?.state == .confirmed)
        #expect(store.pendingSwaps.count == 1)
        let narrowed = try #require(store.pendingSwaps.first)
        #expect(narrowed.inputProofs.map(\.secret) == [pMixedSpent.secret])
        #expect(narrowed.origin == .claim)
        #expect(narrowed.claimTransactionID == mixedTxID)

        // Once /v1/restore returns 200 [], narrowed intent marks the full 12-sat txMixed .failed,
        // keeps isTokenClaimed false, and records a separate 8-sat confirmed partial receive.
        mint.restoreOverrideError = nil
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.transactions.first { $0.id == mixedTxID }?.state == .failed)
        #expect(!store.isTokenClaimed(tokMixed))
        #expect(store.transactions.contains {
            $0.direction == .received && $0.amount == 8 && $0.state == .confirmed && $0.tokenString == nil && $0.memo == "txMixed"
        })
        #expect(store.proofs.contains { $0.proof.secret == pMixedSpent.secret && $0.status == .spent })
    }

    @Test @MainActor func syncPendingWithMintsHardensConcurrentReclaimRacesAndPostWipeErrors() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-sync-races-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        // 1. Step 2 concurrent reclaim race: suspend Step 2 inside checkStates while a concurrent reclaim
        //    commits at the mint and drops 502 (leaving an unresolved reclaim PendingSwapIntent).
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [try mint.mintProof(amount: 8)])),
            attemptOnlineSwap: true,
            allowUntrustedMint: true
        )
        _ = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        let sentTxID = try #require(store.transactions.first { $0.direction == .sent }?.id)

        let step2Gate = CashuAsyncGate()
        mint.onCheckStates = { await step2Gate.wait() }
        let syncTask = Task { @MainActor in
            await store.syncPendingWithMints()
        }
        await step2Gate.waitUntilWaiting()

        mint.dropNextSwapResponse = true
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
        }
        mint.onCheckStates = nil
        await step2Gate.open()
        await syncTask.value

        // Step 2 must not mark the reclaim-locked proof spent or confirm sentTxID before NUT-09 runs.
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .pendingRecipient)
        #expect(store.pendingSwaps.count == 1)

        // Next sync recovers the committed reclaim cleanly via NUT-09.
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .failed)

        // 2. Reverse concurrent ordering: recoverPendingSwaps receives stale .unspent from checkStates
        //    after a concurrent reclaimSentTransaction already succeeded and removed the proof from proofs.
        _ = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        let sentTx2ID = try #require(store.transactions.first { $0.direction == .sent && $0.state == .pendingRecipient }?.id)
        mint.swapOverrideError = .httpError(502)
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTx2ID)
        }
        mint.swapOverrideError = nil

        let staleGate = CashuAsyncGate()
        mint.forceCheckStatesUnspent = true
        mint.onCheckStates = { await staleGate.wait() }
        let staleSyncTask = Task { @MainActor in
            await store.syncPendingWithMints()
        }
        await staleGate.waitUntilWaiting()

        let reclaimed = try await store.reclaimSentTransaction(id: sentTx2ID)
        #expect(reclaimed == 8)
        mint.onCheckStates = nil
        await staleGate.open()
        await staleSyncTask.value
        mint.forceCheckStatesUnspent = false

        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(!store.proofs.contains { $0.status == .pendingClaim })
        #expect(store.transactions.first { $0.id == sentTx2ID }?.state == .failed)

        // 3. Panic wipe during suspended checkStates throwing HTTP 503 must not leak lastSyncError post-wipe.
        _ = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        let wipeGate = CashuAsyncGate()
        mint.onCheckStates = { await wipeGate.wait() }
        let wipeSyncTask = Task { @MainActor in
            await store.syncPendingWithMints()
        }
        await wipeGate.waitUntilWaiting()
        store.wipe()
        mint.checkStatesOverrideError = .httpError(503)
        mint.onCheckStates = nil
        await wipeGate.open()
        await wipeSyncTask.value
        #expect(store.lastSyncError == nil)

        // Also test wipe during Step 0 recoverPendingSwaps catch path.
        mint.checkStatesOverrideError = nil
        let p4 = try mint.mintProof(amount: 4, secret: "wipe-step0-4")
        mint.swapOverrideError = .httpError(502)
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p4])),
            attemptOnlineSwap: true,
            allowUntrustedMint: true
        )
        mint.swapOverrideError = nil
        let wipeStep0Gate = CashuAsyncGate()
        mint.onCheckStates = { await wipeStep0Gate.wait() }
        let wipeStep0Task = Task { @MainActor in
            await store.syncPendingWithMints()
        }
        await wipeStep0Gate.waitUntilWaiting()
        store.wipe()
        mint.checkStatesOverrideError = .httpError(503)
        mint.onCheckStates = nil
        await wipeStep0Gate.open()
        await wipeStep0Task.value
        #expect(store.lastSyncError == nil)
    }

    @Test @MainActor func claimTokenSelfReclaimAmbiguousSwapRecoversAsReclaimWithoutConfirmingUnrelatedClaims() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-self-reclaim-nut09-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [try mint.mintProof(amount: 16)])),
            attemptOnlineSwap: true,
            allowUntrustedMint: true
        )
        let outbound = try await store.prepareSendToken(amount: 16, unit: "sat", allowOnlineSplit: false)
        let sentTxID = try #require(store.transactions.first { $0.direction == .sent }?.id)

        // Unrelated offline claim waiting in .pendingOffline.
        let offlineTok = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: "unrelated-offline", proofs: [try mint.mintProof(amount: 4)])
        )
        _ = try await store.claimToken(offlineTok, attemptOnlineSwap: false)

        // Paste back own .pendingSend token; mint commits swap and drops 502.
        mint.dropNextSwapResponse = true
        _ = try await store.claimToken(outbound, attemptOnlineSwap: true)
        #expect(store.pendingSwaps.count == 1)
        #expect(store.pendingSwaps.first?.origin == .reclaim)
        #expect(store.pendingSwaps.first?.claimTransactionID == nil)
        #expect(store.pendingSwaps.first?.reclaimTransactionID == sentTxID)

        // Keep offlineTok's swap failing 502 while NUT-09 recovers the self-reclaim.
        mint.swapOverrideError = .httpError(502)
        await store.syncPendingWithMints()
        #expect(!store.pendingSwaps.contains { $0.origin == .reclaim })
        #expect(store.pendingSwaps.count == 1)
        #expect(store.pendingSwaps.first?.origin == .claim)
        #expect(store.spendableBalance(unit: "sat") == 16)
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .failed)
        #expect(store.transactions.contains { $0.direction == .reclaimed && $0.amount == 16 && $0.state == .confirmed })
        #expect(store.transactions.first { $0.tokenString == offlineTok }?.state == .pendingOffline)

        // Once the mint recovers, offlineTok settles independently to 20 sat.
        mint.swapOverrideError = nil
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 20)
        #expect(store.transactions.first { $0.tokenString == offlineTok }?.state == .confirmed)
    }

    @Test @MainActor func legacyMixedClaimRecoveryRestoresUntrackedInputsAndReconcilesTransactions() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-legacy-mixed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        // Seed three separate 4-sat proofs so each scenario can create an exact 4-sat offline send.
        for _ in 0..<3 {
            _ = try await store.claimToken(
                try CashuProtocol.encodeV4Token(CashuToken(
                    mintURL: mintURL,
                    unit: "sat",
                    memo: nil,
                    proofs: [try mint.mintProof(amount: 4)]
                )),
                attemptOnlineSwap: true,
                allowUntrustedMint: true
            )
        }

        // 1. All-unspent recovery on an upgraded origin == nil mixed claim ([.pendingSend, untracked new]):
        //    must restore the untracked 8-sat proof as .pendingClaim rather than dropping it.
        let send1 = try await store.prepareSendToken(amount: 4, unit: "sat", allowOnlineSplit: false)
        let pSent1 = try #require(try CashuProtocol.decodeTokens(from: send1).first?.proofs.first)
        let sentTx1ID = try #require(store.transactions.first { $0.direction == .sent && $0.tokenString == send1 }?.id)
        let pNew1 = try mint.mintProof(amount: 8, secret: "legacy-mixed-unspent-8")
        let mixedTok1 = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: "legacy-mixed-1", proofs: [pSent1, pNew1])
        )
        let draft12 = try CashuProtocol.blindMessage(amount: 8, keysetID: mint.keysetID)
        store.pendingSwaps.append(CashuWalletStore.PendingSwapIntent(
            id: "legacy-mixed-all-unspent",
            mintURL: mintURL,
            unit: "sat",
            keysetID: mint.keysetID,
            inputProofs: [pSent1, pNew1],
            drafts: [
                .init(
                    amount: 8,
                    keysetID: mint.keysetID,
                    secret: draft12.secret,
                    blindingFactorHex: draft12.blindingFactor.hexEncodedString(),
                    blindedMessageB_: draft12.message.B_
                )
            ],
            createdAt: Date()
        ))
        store.transactions.append(CashuWalletTransaction(
            id: UUID().uuidString,
            direction: .received,
            amount: 12,
            unit: "sat",
            mintURL: mintURL,
            memo: "legacy-mixed-1",
            peerNickname: nil,
            tokenString: mixedTok1,
            timestamp: Date(),
            state: .pendingOffline
        ))

        // First keep Step 1 swap failing 502 so we can directly observe Step 0 restoring pNew1 as .pendingClaim.
        mint.swapOverrideError = .httpError(502)
        await store.syncPendingWithMints()
        #expect(store.proofs.contains { $0.proof.secret == pNew1.secret && $0.status == .pendingClaim })
        #expect(store.proofs.contains { $0.proof.secret == pSent1.secret && $0.status == .pendingSend })

        // Clearing the swap error settles the restored 8-sat proof while pSent1 remains reclaimable.
        mint.swapOverrideError = nil
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 16)
        #expect(store.transactions.first { $0.id == sentTx1ID }?.state == .pendingRecipient)
        #expect(store.transactions.first { $0.tokenString == mixedTok1 }?.state == .confirmed)

        // 2. NUT-07 spent recovery on an origin == nil mixed claim ([.pendingSend unspent, untracked externally spent]):
        //    must mark pNew2 .spent without claiming it, fail the legacy .pendingOffline tx, and avoid phantom partial receipts.
        let send2 = try await store.prepareSendToken(amount: 4, unit: "sat", allowOnlineSplit: false)
        let pSent2 = try #require(try CashuProtocol.decodeTokens(from: send2).first?.proofs.first)
        let pNew2 = try mint.mintProof(amount: 8, secret: "legacy-mixed-spent-8")
        mint.markSpentElsewhere(secret: pNew2.secret)
        let mixedTok2 = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: "legacy-mixed-2", proofs: [pSent2, pNew2])
        )
        let draftSpent = try CashuProtocol.blindMessage(amount: 8, keysetID: mint.keysetID)
        store.pendingSwaps.append(CashuWalletStore.PendingSwapIntent(
            id: "legacy-mixed-spent",
            mintURL: mintURL,
            unit: "sat",
            keysetID: mint.keysetID,
            inputProofs: [pSent2, pNew2],
            drafts: [
                .init(
                    amount: 8,
                    keysetID: mint.keysetID,
                    secret: draftSpent.secret,
                    blindingFactorHex: draftSpent.blindingFactor.hexEncodedString(),
                    blindedMessageB_: draftSpent.message.B_
                )
            ],
            createdAt: Date()
        ))
        store.transactions.append(CashuWalletTransaction(
            id: UUID().uuidString,
            direction: .received,
            amount: 12,
            unit: "sat",
            mintURL: mintURL,
            memo: "legacy-mixed-2",
            peerNickname: nil,
            tokenString: mixedTok2,
            timestamp: Date(),
            state: .pendingOffline
        ))

        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.proofs.contains { $0.proof.secret == pNew2.secret && $0.status == .spent })
        #expect(store.proofs.contains { $0.proof.secret == pSent2.secret && $0.status == .pendingSend })
        #expect(store.transactions.first { $0.tokenString == mixedTok2 }?.state == .failed)
        #expect(!store.transactions.contains { $0.memo == "legacy-mixed-2" && $0.state == .confirmed })

        // 3. NUT-09 restore on an origin == nil mixed claim that committed at the mint:
        //    must recover all 12 sat, fail the reclaimed sent tx, confirm the legacy .pendingOffline tx,
        //    and avoid recording a duplicate .reclaimed tx.
        let send3 = try await store.prepareSendToken(amount: 4, unit: "sat", allowOnlineSplit: false)
        let pSent3 = try #require(try CashuProtocol.decodeTokens(from: send3).first?.proofs.first)
        let sentTx3ID = try #require(store.transactions.first { $0.direction == .sent && $0.tokenString == send3 }?.id)
        let pNew3 = try mint.mintProof(amount: 8, secret: "legacy-mixed-nut09-8")
        let mixedTok3 = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: "legacy-mixed-3", proofs: [pSent3, pNew3])
        )
        let out4 = try CashuProtocol.blindMessage(amount: 4, keysetID: mint.keysetID)
        let out8 = try CashuProtocol.blindMessage(amount: 8, keysetID: mint.keysetID)
        _ = try await mint.swap(mintURL: mintURL, inputs: [pSent3, pNew3], outputs: [out4.message, out8.message])
        store.pendingSwaps.append(CashuWalletStore.PendingSwapIntent(
            id: "legacy-mixed-nut09",
            mintURL: mintURL,
            unit: "sat",
            keysetID: mint.keysetID,
            inputProofs: [pSent3, pNew3],
            drafts: [
                .init(
                    amount: 4,
                    keysetID: mint.keysetID,
                    secret: out4.secret,
                    blindingFactorHex: out4.blindingFactor.hexEncodedString(),
                    blindedMessageB_: out4.message.B_
                ),
                .init(
                    amount: 8,
                    keysetID: mint.keysetID,
                    secret: out8.secret,
                    blindingFactorHex: out8.blindingFactor.hexEncodedString(),
                    blindedMessageB_: out8.message.B_
                )
            ],
            createdAt: Date()
        ))
        store.transactions.append(CashuWalletTransaction(
            id: UUID().uuidString,
            direction: .received,
            amount: 12,
            unit: "sat",
            mintURL: mintURL,
            memo: "legacy-mixed-3",
            peerNickname: nil,
            tokenString: mixedTok3,
            timestamp: Date(),
            state: .pendingOffline
        ))

        let balanceBeforeNUT09 = store.spendableBalance(unit: "sat")
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == balanceBeforeNUT09 + 12)
        #expect(store.transactions.first { $0.id == sentTx3ID }?.state == .failed)
        #expect(store.transactions.first { $0.tokenString == mixedTok3 }?.state == .confirmed)
        #expect(!store.transactions.contains { $0.direction == .reclaimed })
    }

    @Test @MainActor func partialMultiProofClaimStaysPendingAcrossRestartAndSeparatesPartialReceipt() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let keychain = PreviewKeychainManager()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-partial-claim-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: keychain, fileStore: fileStore, mintClient: mint)

        // 1. Ambiguous online claim of [p16 (externally spent), p2 (valid)] under /v1/restore 501 + disk restart:
        //    must stay .pendingOffline while narrowed intent exists, then mark the 18-sat token .failed
        //    and record a separate 2-sat confirmed receipt once /v1/restore returns 200 [].
        let pSpent16 = try mint.mintProof(amount: 16, secret: "partial-spent-16")
        let pValid2 = try mint.mintProof(amount: 2, secret: "partial-valid-2")
        let tok18 = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: "partial-18", proofs: [pSpent16, pValid2])
        )
        mint.markSpentElsewhere(secret: pSpent16.secret)
        mint.swapOverrideError = .httpError(502)
        _ = try await store.claimToken(tok18, attemptOnlineSwap: true, allowUntrustedMint: true)
        let tx18ID = try #require(store.transactions.first { $0.tokenString == tok18 }?.id)

        mint.swapOverrideError = nil
        mint.restoreOverrideError = .httpError(501)
        await store.syncPendingWithMints()
        #expect(store.spendableBalance(unit: "sat") == 2)
        #expect(store.pendingSwaps.count == 1)
        #expect(store.transactions.first { $0.id == tx18ID }?.state == .pendingOffline)

        // Reload from disk while narrowed intent is still active, then restore healthy /v1/restore (200 []).
        let restarted = CashuWalletStore.makeForTesting(keychain: keychain, fileStore: fileStore, mintClient: mint)
        #expect(restarted.transactions.first { $0.id == tx18ID }?.state == .pendingOffline)
        mint.restoreOverrideError = nil
        await restarted.syncPendingWithMints()

        #expect(restarted.pendingSwaps.isEmpty)
        #expect(restarted.spendableBalance(unit: "sat") == 2)
        #expect(restarted.transactions.first { $0.id == tx18ID }?.state == .failed)
        #expect(!restarted.isTokenClaimed(tok18))
        #expect(restarted.transactions.contains {
            $0.direction == .received && $0.amount == 2 && $0.state == .confirmed && $0.tokenString == nil && $0.memo == "partial-18"
        })

        // 2. Offline multi-proof claim [p8 (externally spent), p4 (valid)] where Step 1 quarantines p8 first and swaps p4 second:
        //    must also fail the 12-sat full-token tx and record a separate 4-sat confirmed partial receipt.
        let pSpent8 = try mint.mintProof(amount: 8, secret: "partial-offline-spent-8")
        let pValid4 = try mint.mintProof(amount: 4, secret: "partial-offline-valid-4")
        let tok12 = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: "partial-offline-12", proofs: [pSpent8, pValid4])
        )
        _ = try await restarted.claimToken(tok12, attemptOnlineSwap: false)
        let tx12ID = try #require(restarted.transactions.first { $0.tokenString == tok12 }?.id)
        mint.markSpentElsewhere(secret: pSpent8.secret)

        await restarted.syncPendingWithMints()
        #expect(restarted.spendableBalance(unit: "sat") == 6)
        #expect(restarted.transactions.first { $0.id == tx12ID }?.state == .failed)
        #expect(!restarted.isTokenClaimed(tok12))
        #expect(restarted.transactions.contains {
            $0.direction == .received && $0.amount == 4 && $0.state == .confirmed && $0.tokenString == nil && $0.memo == "partial-offline-12"
        })

        // 3. Offline multi-proof claim [p4 (transiently .pending at mint), p8 (valid)]:
        //    stays .pendingOffline after p8 swaps, then confirms the single 12-sat tx cleanly once p4 swaps.
        let pPending4 = try mint.mintProof(amount: 4, secret: "partial-pending-4")
        let pValid8 = try mint.mintProof(amount: 8, secret: "partial-valid-8")
        let tokAllValid12 = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: "all-valid-12", proofs: [pPending4, pValid8])
        )
        _ = try await restarted.claimToken(tokAllValid12, attemptOnlineSwap: false)
        let txAllValidID = try #require(restarted.transactions.first { $0.tokenString == tokAllValid12 }?.id)
        mint.setPendingAtMint(secret: pPending4.secret, isPending: true)

        await restarted.syncPendingWithMints()
        #expect(restarted.spendableBalance(unit: "sat") == 14)
        #expect(restarted.transactions.first { $0.id == txAllValidID }?.state == .pendingOffline)

        mint.setPendingAtMint(secret: pPending4.secret, isPending: false)
        await restarted.syncPendingWithMints()
        #expect(restarted.spendableBalance(unit: "sat") == 18)
        #expect(restarted.transactions.first { $0.id == txAllValidID }?.state == .confirmed)
        #expect(restarted.isTokenClaimed(tokAllValid12))
        #expect(restarted.transactions.filter { $0.memo == "all-valid-12" }.count == 1)
    }

    @Test @MainActor func sendMintChoiceSkipsMintThatInputFeesMakeShort() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-mint-choice-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: try MockCashuMint()
        )
        let feeMint = CashuProtocol.canonicalMintURL("https://fee-mint.example.com")
        let freeMint = CashuProtocol.canonicalMintURL("https://free-mint.example.com")
        let keysetID = "00aa00aa00aa00aa"
        func unspent(_ mintURL: String, _ amount: Int, _ secret: String) -> StoredCashuProof {
            StoredCashuProof(
                mintURL: mintURL,
                unit: "sat",
                proof: CashuProof(id: keysetID, amount: amount, secret: secret, C: "02" + String(repeating: "0", count: 64)),
                status: .unspent,
                dleqVerifiedOffline: false,
                addedAt: Date(),
                sentTokenID: nil
            )
        }

        // Neither mint has an exact 127 subset. The fee mint has the larger balance (129),
        // but 1 sat per input leaves at most 126; the free mint (128) can pay.
        store.proofs = [
            unspent(feeMint, 64, "fee-1"),
            unspent(feeMint, 64, "fee-2"),
            unspent(feeMint, 1, "fee-3"),
            unspent(freeMint, 128, "free-1")
        ]
        store.cachedKeysetFees = [feeMint: [keysetID: 1000], freeMint: [keysetID: 0]]

        #expect(store.selectMintForSend(amount: 127, unit: "sat") == freeMint)
    }

    @Test @MainActor func historyCapKeepsUnclaimedSendsReclaimable() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: try MockCashuMint()
        )

        store.recordTransaction(Self.historyEntry(id: "unclaimed-send", direction: .sent, state: .pendingRecipient))
        for index in 0..<CashuWalletStore.maxTransactions {
            store.recordTransaction(Self.historyEntry(id: "received-\(index)", direction: .received, state: .confirmed))
        }

        #expect(store.transactions.count == CashuWalletStore.maxTransactions)
        #expect(store.transactions.contains { $0.id == "unclaimed-send" })
        #expect(!store.transactions.contains { $0.id == "received-0" })
    }

    @Test @MainActor func historyCapKeepsNewActivityWhenUnclaimedSendsFillIt() {
        var history = (0..<CashuWalletStore.maxTransactions).map {
            Self.historyEntry(id: "unclaimed-send-\($0)", direction: .sent, state: .pendingRecipient)
        }
        history.insert(Self.historyEntry(id: "old-received", direction: .received, state: .confirmed), at: 0)
        for index in 0..<CashuWalletStore.recentHistoryCount {
            history.insert(Self.historyEntry(id: "received-\(index)", direction: .received, state: .confirmed), at: 0)
            history = CashuWalletStore.trimmedHistory(history)
        }

        #expect(history.filter(\.isReclaimablePendingSend).count == CashuWalletStore.maxTransactions)
        #expect(history.first?.id == "received-\(CashuWalletStore.recentHistoryCount - 1)")
        #expect(history.contains { $0.id == "received-0" })
        // The 21st newest entry is outside the kept recent window, so the cap drops it.
        #expect(!history.contains { $0.id == "old-received" })
    }

    @Test @MainActor func walletHistoryListsOlderUnclaimedSends() {
        var history = (0..<25).map { Self.historyEntry(id: "received-\($0)", direction: .received, state: .confirmed) }
        history.append(Self.historyEntry(id: "unclaimed-send", direction: .sent, state: .pendingRecipient))

        let rows = CashuWalletSheetView.historyRows(history)

        #expect(rows.count == 21)
        #expect(rows.last?.id == "unclaimed-send")
    }

    @Test @MainActor func walletHistoryRowsSayWhenAnEntryIsNotPlainMoneyInOrOut() {
        func status(
            _ direction: CashuWalletTransaction.Direction,
            _ state: CashuWalletTransaction.State
        ) -> CashuWalletSheetView.HistoryRowStatus? {
            CashuWalletSheetView.historyRowStatus(for: Self.historyEntry(id: "tx", direction: direction, state: state))
        }

        #expect(status(.received, .confirmed) == nil)
        #expect(status(.received, .pendingOffline) == .pending)
        // A refused token must not read as money received.
        #expect(status(.received, .failed) == .notReceived)
        #expect(status(.sent, .confirmed) == nil)
        #expect(status(.sent, .pendingRecipient) == nil)
        #expect(status(.sent, .failed) == .reclaimed)
        #expect(status(.reclaimed, .confirmed) == .reclaimed)
    }

    @Test @MainActor func ownPaymentChipNeverOffersClaim() {
        #expect(PaymentChipView.offersClaim(hasCashuToken: true, isOwnMessage: false, isAlreadyClaimed: false))
        #expect(!PaymentChipView.offersClaim(hasCashuToken: true, isOwnMessage: true, isAlreadyClaimed: false))
        #expect(!PaymentChipView.offersClaim(hasCashuToken: true, isOwnMessage: false, isAlreadyClaimed: true))
    }

    @Test @MainActor func walletSheetDismissMidSplitFencesChatSendAndKeepsTokenInHistory() async throws {
        let mint = try MockCashuMint()
        let (store, cleanup) = Self.makeSheetTestStore(mint: mint)
        defer { cleanup() }

        let mintURL = "https://mint.example.com"
        let proof16 = try mint.mintProof(amount: 16, secret: "sheet-dismiss-split-16")
        let seededToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [proof16])
        )
        _ = try await store.claimToken(seededToken, attemptOnlineSwap: true, allowUntrustedMint: true)

        let swapGate = CashuAsyncGate()
        mint.restoreOverrideError = .httpError(501)
        mint.onSwapAfterSigning = {
            try await swapGate.waitCancellable()
        }

        let coordinator = CashuWalletSheetView.ActionCoordinator()
        var sentTokens: [String] = []
        var copiedTokens: [String] = []
        var dismissCount = 0
        coordinator.copyToClipboard = { copiedTokens.append($0) }
        coordinator.sendAmountInput = "4"
        coordinator.sendMemoInput = "coffee"

        coordinator.createSendToken(
            wallet: store,
            onSendTokenToActiveChat: { sentTokens.append($0) },
            onDismiss: { dismissCount += 1 }
        )

        await swapGate.waitUntilWaiting()
        #expect(coordinator.isBusy)

        // Rapid re-entry while busy must not start a second split.
        coordinator.createSendToken(
            wallet: store,
            onSendTokenToActiveChat: { sentTokens.append($0) },
            onDismiss: { dismissCount += 1 }
        )
        #expect(coordinator.isBusy)

        // Dismissing mid-split fences chat delivery while shielding the live mint swap.
        coordinator.onDisappear()
        #expect(!coordinator.isPresented)
        #expect(!coordinator.isBusy)
        #expect(store.spendableBalance(unit: "sat") == 0)

        await swapGate.open()
        let recorded = await TestHelpers.waitUntil {
            store.transactions.contains { $0.direction == .sent && $0.amount == 4 }
        }
        #expect(recorded)
        #expect(store.pendingSwaps.isEmpty)
        #expect(sentTokens.isEmpty)
        #expect(copiedTokens.isEmpty)
        #expect(dismissCount == 0)
        #expect(coordinator.generatedToken == nil)
        #expect(coordinator.errorBanner == nil)
        #expect(store.spendableBalance(unit: "sat") == 12)

        // Re-appear and complete a fresh send to confirm the fenced task has exited
        // and cannot clobber subsequent coordinator state or deliver the old token.
        mint.onSwapAfterSigning = nil
        coordinator.onAppear()
        coordinator.sendAmountInput = "8"
        coordinator.createSendToken(
            wallet: store,
            onSendTokenToActiveChat: { sentTokens.append($0) },
            onDismiss: { dismissCount += 1 }
        )

        let secondDelivered = await TestHelpers.waitUntil {
            sentTokens.count == 1 && !coordinator.isBusy
        }
        #expect(secondDelivered)
        #expect(copiedTokens.isEmpty)
        #expect(dismissCount == 1)
        #expect(coordinator.errorBanner == nil)

        let decodedDelivered = try #require(CashuProtocol.decodeTokens(from: sentTokens[0]).first)
        #expect(decodedDelivered.proofs.reduce(0) { $0 + $1.amount } == 8)

        // The 4-sat token from the dismissed split stays safely reclaimable in wallet history.
        let fencedSendTx = try #require(store.transactions.first { $0.direction == .sent && $0.amount == 4 })
        #expect(fencedSendTx.isReclaimablePendingSend)
        #expect(store.spendableBalance(unit: "sat") == 4)
    }

    @Test @MainActor func walletSheetReopenedSendWhileDismissedSplitInFlightCannotDoubleSpend() async throws {
        let mint = try MockCashuMint()
        let (store, cleanup) = Self.makeSheetTestStore(mint: mint)
        defer { cleanup() }

        let mintURL = "https://mint.example.com"
        let proof16 = try mint.mintProof(amount: 16, secret: "sheet-reopen-split-16")
        let proof2 = try mint.mintProof(amount: 2, secret: "sheet-reopen-exact-2")
        let seededToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [proof16, proof2])
        )
        _ = try await store.claimToken(seededToken, attemptOnlineSwap: true, allowUntrustedMint: true)

        let swapGate = CashuAsyncGate()
        mint.restoreOverrideError = .httpError(501)
        mint.onSwapAfterSigning = {
            try await swapGate.waitCancellable()
        }

        let coordinator = CashuWalletSheetView.ActionCoordinator()
        var oldChatTokens: [String] = []
        var newChatTokens: [String] = []
        var dismissCount = 0
        coordinator.sendAmountInput = "4"

        coordinator.createSendToken(
            wallet: store,
            onSendTokenToActiveChat: { oldChatTokens.append($0) },
            onDismiss: { dismissCount += 1 }
        )
        await swapGate.waitUntilWaiting()
        #expect(store.spendableBalance(unit: "sat") == 2)

        // Dismiss and immediately reopen while the first shielded split is still awaiting the mint.
        coordinator.onDisappear()
        coordinator.onAppear()

        // Attempting to spend the reserved 16-sat proof must fail without double-spending.
        coordinator.sendAmountInput = "16"
        coordinator.createSendToken(
            wallet: store,
            onSendTokenToActiveChat: { newChatTokens.append($0) },
            onDismiss: { dismissCount += 1 }
        )
        let blockedDoubleSpend = await TestHelpers.waitUntil {
            coordinator.errorBanner != nil && !coordinator.isBusy
        }
        #expect(blockedDoubleSpend)
        #expect(newChatTokens.isEmpty)

        // An independent 2-sat exact send succeeds while the first split is still in flight.
        coordinator.sendAmountInput = "2"
        coordinator.createSendToken(
            wallet: store,
            onSendTokenToActiveChat: { newChatTokens.append($0) },
            onDismiss: { dismissCount += 1 }
        )
        let secondSent = await TestHelpers.waitUntil {
            newChatTokens.count == 1 && !coordinator.isBusy
        }
        #expect(secondSent)
        #expect(oldChatTokens.isEmpty)
        #expect(dismissCount == 1)

        // Let the first shielded split settle; it must store change + reclaimable history without touching UI callbacks.
        await swapGate.open()
        let firstRecorded = await TestHelpers.waitUntil {
            store.transactions.contains { $0.direction == .sent && $0.amount == 4 }
        }
        #expect(firstRecorded)
        #expect(store.pendingSwaps.isEmpty)
        #expect(oldChatTokens.isEmpty)
        #expect(newChatTokens.count == 1)
        #expect(dismissCount == 1)
        #expect(store.spendableBalance(unit: "sat") == 12)
        let firstTx = try #require(store.transactions.first { $0.direction == .sent && $0.amount == 4 })
        #expect(firstTx.isReclaimablePendingSend)
    }

    @Test @MainActor func walletSheetSendModeChangeMidSplitShieldsSwapAndFencesDelivery() async throws {
        let mint = try MockCashuMint()
        let (store, cleanup) = Self.makeSheetTestStore(mint: mint)
        defer { cleanup() }

        let mintURL = "https://mint.example.com"
        let proof16 = try mint.mintProof(amount: 16, secret: "sheet-mode-change-16")
        let seededToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [proof16])
        )
        _ = try await store.claimToken(seededToken, attemptOnlineSwap: true, allowUntrustedMint: true)

        let swapGate = CashuAsyncGate()
        mint.restoreOverrideError = .httpError(501)
        mint.onSwapAfterSigning = {
            try await swapGate.waitCancellable()
        }

        let coordinator = CashuWalletSheetView.ActionCoordinator()
        var sentTokens: [String] = []
        var copiedTokens: [String] = []
        var dismissCount = 0
        coordinator.copyToClipboard = { copiedTokens.append($0) }
        coordinator.sendAmountInput = "4"

        coordinator.createSendToken(
            wallet: store,
            onSendTokenToActiveChat: { sentTokens.append($0) },
            onDismiss: { dismissCount += 1 }
        )
        await swapGate.waitUntilWaiting()
        #expect(coordinator.isBusy)

        coordinator.invalidatePendingSend()
        #expect(coordinator.isPresented)
        #expect(!coordinator.isBusy)

        await swapGate.open()
        let recorded = await TestHelpers.waitUntil {
            store.transactions.contains { $0.direction == .sent && $0.amount == 4 }
        }
        #expect(recorded)
        #expect(store.pendingSwaps.isEmpty)
        #expect(sentTokens.isEmpty)
        #expect(copiedTokens.isEmpty)
        #expect(dismissCount == 0)
        #expect(coordinator.generatedToken == nil)
        #expect(coordinator.statusBanner == nil)
        #expect(coordinator.errorBanner == nil)
        #expect(store.spendableBalance(unit: "sat") == 12)
        let fencedTx = try #require(store.transactions.first { $0.direction == .sent && $0.amount == 4 })
        #expect(fencedTx.isReclaimablePendingSend)
    }

    @Test @MainActor func walletSheetCloseButtonMidFetchFencesClipboardAndErrors() async throws {
        let mint = try MockCashuMint()
        let (store, cleanup) = Self.makeSheetTestStore(mint: mint)
        defer { cleanup() }

        let mintURL = "https://mint.example.com"
        let proof16 = try mint.mintProof(amount: 16, secret: "sheet-close-fetch-16")
        let proof2 = try mint.mintProof(amount: 2, secret: "sheet-close-exact-2")
        let seededToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [proof16, proof2])
        )
        _ = try await store.claimToken(seededToken, attemptOnlineSwap: true, allowUntrustedMint: true)

        let swapGate = CashuAsyncGate()
        mint.dropNextSwapResponseError = .httpError(502)
        mint.onSwapAfterSigning = {
            try await swapGate.waitCancellable()
        }

        let coordinator = CashuWalletSheetView.ActionCoordinator()
        var copiedTokens: [String] = []
        var dismissCount = 0
        coordinator.copyToClipboard = { copiedTokens.append($0) }
        coordinator.sendAmountInput = "5"

        coordinator.createSendToken(
            wallet: store,
            onSendTokenToActiveChat: nil,
            onDismiss: { dismissCount += 1 }
        )

        await swapGate.waitUntilWaiting()
        #expect(coordinator.isBusy)

        coordinator.dismissSheet { dismissCount += 1 }
        #expect(!coordinator.isPresented)
        #expect(!coordinator.isBusy)
        #expect(dismissCount == 1)

        await swapGate.open()
        let swapThrew = await TestHelpers.waitUntil { !mint.hasPendingDropError }
        #expect(swapThrew)

        // Confirm error banner and clipboard stayed untouched even after the in-flight call failed,
        // and that a subsequent offline exact send still succeeds cleanly once re-presented.
        mint.onSwapAfterSigning = nil
        coordinator.onAppear()
        coordinator.sendAmountInput = "2"
        coordinator.createSendToken(
            wallet: store,
            onSendTokenToActiveChat: nil,
            onDismiss: { dismissCount += 1 }
        )
        let copiedOfflineExact = await TestHelpers.waitUntil {
            copiedTokens.count == 1 && !coordinator.isBusy
        }
        #expect(copiedOfflineExact)
        #expect(dismissCount == 1)
        #expect(coordinator.errorBanner == nil)
        #expect(coordinator.statusBanner != nil)
        #expect(store.transactions.filter { $0.direction == .sent }.count == 1)
    }

    @Test @MainActor func walletSheetSendCompletesWhenPresented() async throws {
        let mint = try MockCashuMint()
        let (store, cleanup) = Self.makeSheetTestStore(mint: mint)
        defer { cleanup() }

        let mintURL = "https://mint.example.com"
        let proof8 = try mint.mintProof(amount: 8, secret: "sheet-happy-8")
        let seededToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [proof8])
        )
        _ = try await store.claimToken(seededToken, attemptOnlineSwap: true, allowUntrustedMint: true)

        let coordinator = CashuWalletSheetView.ActionCoordinator()
        var sentTokens: [String] = []
        var copiedTokens: [String] = []
        var dismissCount = 0
        coordinator.copyToClipboard = { copiedTokens.append($0) }
        coordinator.sendAmountInput = "8"
        coordinator.sendMemoInput = "lunch"

        coordinator.createSendToken(
            wallet: store,
            onSendTokenToActiveChat: { sentTokens.append($0) },
            onDismiss: { dismissCount += 1 }
        )

        let finished = await TestHelpers.waitUntil {
            sentTokens.count == 1 && !coordinator.isBusy
        }
        #expect(finished)
        #expect(copiedTokens.isEmpty)
        #expect(dismissCount == 1)
        #expect(!coordinator.isPresented)
        #expect(coordinator.generatedToken == sentTokens.first)
        #expect(coordinator.sendAmountInput.isEmpty)
        #expect(coordinator.sendMemoInput.isEmpty)
    }

    @Test @MainActor func walletSheetReEntryGuardBlocksConcurrentClaimAndReclaim() async throws {
        let mint = try MockCashuMint()
        let (store, cleanup) = Self.makeSheetTestStore(mint: mint)
        defer { cleanup() }

        let mintURL = "https://mint.example.com"
        let proof16 = try mint.mintProof(amount: 16, secret: "sheet-reentry-16")
        let seededToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [proof16])
        )
        _ = try await store.claimToken(seededToken, attemptOnlineSwap: true, allowUntrustedMint: true)

        let incomingProof = try mint.mintProof(amount: 4, secret: "sheet-reentry-incoming-4")
        let incomingToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [incomingProof])
        )

        let fetchGate = CashuAsyncGate()
        mint.onFetchKeysets = {
            await fetchGate.wait()
        }

        let coordinator = CashuWalletSheetView.ActionCoordinator()
        var sentTokens: [String] = []
        coordinator.sendAmountInput = "4"
        coordinator.receiveTokenInput = incomingToken

        coordinator.createSendToken(
            wallet: store,
            onSendTokenToActiveChat: { sentTokens.append($0) },
            onDismiss: {}
        )
        await fetchGate.waitUntilWaiting()
        #expect(coordinator.isBusy)

        coordinator.claimInputToken(wallet: store)
        coordinator.reclaimTransaction("missing-tx-id", wallet: store)
        #expect(coordinator.isBusy)
        #expect(coordinator.receiveTokenInput == incomingToken)
        #expect(coordinator.errorBanner == nil)

        await fetchGate.open()
        let sent = await TestHelpers.waitUntil {
            sentTokens.count == 1 && !coordinator.isBusy
        }
        #expect(sent)
        #expect(store.spendableBalance(unit: "sat") == 12)
        #expect(!store.isTokenClaimed(incomingToken))
    }

    /// The mint has used the 16 sat proof when the restore happens. A cancelled
    /// request then throws, and a mint without `/v1/restore` cannot give the new
    /// outputs back. So the swap must finish, and only the delivery must stop.
    @Test @MainActor func identityRestoreDuringPayReturnsFundsWhenMintRequestObeysCancellation() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let mint = try MockCashuMint()
            let (store, cleanup) = Self.makeSheetTestStore(mint: mint)
            defer { cleanup() }
            let proof16 = try mint.mintProof(amount: 16, secret: "pay-restore-16")
            let seededToken = try CashuProtocol.encodeV4Token(
                CashuToken(mintURL: "https://mint.example.com", unit: "sat", memo: nil, proofs: [proof16])
            )
            _ = try await store.claimToken(seededToken, attemptOnlineSwap: true, allowUntrustedMint: true)

            let suiteName = "cashu-pay-restore-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)
            let transport = MockTransport()
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                locationManager: LocationChannelManager(storage: defaults),
                userDefaults: defaults,
                panicNetworkLifecycle: .noop
            )
            let model = PrivateConversationModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                nostrIdentityBridge: idBridge,
                hasLinkedDevicesProvider: { false }
            )
            let peerID = PeerID(str: "9988776655443322")
            transport.connectedPeers.insert(peerID)
            transport.peerNicknames[peerID] = "Carol"
            viewModel.startPrivateChat(with: peerID)

            let processor = viewModel.commandProcessor
            processor.cashuSpendableBalance = { store.spendableBalance(unit: $0) }
            processor.prepareCashuSendToken = { amount, unit, memo, allowOnlineSplit, maxBytes in
                try await store.prepareSendToken(
                    amount: amount,
                    unit: unit,
                    memo: memo,
                    allowOnlineSplit: allowOnlineSplit,
                    maxEncodedUTF8Bytes: maxBytes
                )
            }
            processor.cancelPreparedCashuSendToken = { _ = store.cancelUnsentPreparedToken($0) }

            let swapGate = CashuAsyncGate()
            mint.restoreOverrideError = .httpError(501)
            mint.onSwapAfterSigning = {
                try await swapGate.waitCancellable()
            }

            guard case .success = processor.process("/pay 4") else {
                Issue.record("Expected /pay 4 to start")
                return
            }
            await swapGate.waitUntilWaiting()

            _ = try idBridge.importNostrIdentity(identityB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)
            await swapGate.open()

            #expect(await TestHelpers.waitUntil(
                { processor.activePayTaskCount == 0 },
                timeout: TestConstants.settleTimeout
            ))
            #expect(store.spendableBalance(unit: "sat") == 16)
            #expect(store.pendingSwaps.isEmpty)
            #expect(!store.transactions.contains { $0.direction == .sent })
            #expect(transport.sentPrivateMessages.isEmpty)
        }
    }

    @MainActor
    private static func makeSheetTestStore(mint: MockCashuMint) -> (CashuWalletStore, () -> Void) {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-sheet-tests-\(UUID().uuidString)")
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore.makeForTesting(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)
        return (store, { try? FileManager.default.removeItem(at: tempDir) })
    }

    @Test @MainActor func cancelUnsentPreparedTokenRevertsOfflineAndOnlineSends() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let store = CashuWalletStore.makeForTesting(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )
        let proof16 = try mint.mintProof(amount: 16, secret: "cancel-16")
        let proof8 = try mint.mintProof(amount: 8, secret: "cancel-8")
        let seedToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [proof16, proof8])
        )
        _ = try await store.claimToken(seedToken, attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(store.spendableBalance(unit: "sat") == 24)

        // 1. Offline exact send -> cancel restores all proofs and removes pending tx
        let offlineToken = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        #expect(store.spendableBalance(unit: "sat") == 16)
        #expect(store.transactions.contains { $0.tokenString == offlineToken && $0.state == .pendingRecipient })
        #expect(store.cancelUnsentPreparedToken(offlineToken))
        #expect(store.spendableBalance(unit: "sat") == 24)
        #expect(!store.transactions.contains { $0.tokenString == offlineToken })

        // 2. Online split -> cancel converts freshly swapped outbound proofs to unspent
        let splitToken = try await store.prepareSendToken(amount: 5, unit: "sat", allowOnlineSplit: true)
        #expect(store.spendableBalance(unit: "sat") == 19)
        #expect(store.cancelUnsentPreparedToken(splitToken))
        #expect(store.spendableBalance(unit: "sat") == 24)
        #expect(!store.transactions.contains { $0.tokenString == splitToken })

        // 3. Re-canceling or canceling after wipe returns false
        #expect(!store.cancelUnsentPreparedToken(splitToken))
        let wipedToken = try await store.prepareSendToken(amount: 4, unit: "sat", allowOnlineSplit: true)
        store.wipe()
        #expect(!store.cancelUnsentPreparedToken(wipedToken))
    }

    @MainActor
    private static func makeTempWalletStore(
        mintClient: CashuMintClientProtocol,
        tempDir: URL
    ) -> CashuWalletStore {
        CashuWalletStore(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mintClient
        )
    }

    @Test @MainActor func v4TokenWithShortKeysetIDv2ExpandsBeforeFeeAndSwap() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.inputFeePPK = 1000 // 1 sat per input proof
        mint.requireExactKeysetIDInSwap = true

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-short-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let fullProof = try mint.mintProof(amount: 64, secret: "v2-short-online-64")
        let shortProof = CashuProof(
            id: shortV2ID,
            amount: fullProof.amount,
            secret: fullProof.secret,
            C: fullProof.C,
            dleq: fullProof.dleq
        )
        let rawToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: "v2-short", proofs: [shortProof])
        )

        let outcome = try await store.claimToken(rawToken, allowUntrustedMint: true)
        guard case .claimedOnline(let netAmount, let unit, _) = outcome else {
            Issue.record("Expected online claim after expanding short keyset ID v2, got \(outcome)")
            return
        }
        #expect(netAmount == 63)
        #expect(unit == "sat")
        #expect(mint.lastSwapInputKeysetIDs == [fullV2ID])
        #expect(store.spendableBalance() == 63)
        let unspentProofs = store.proofs.filter { $0.status == .unspent }
        #expect(!unspentProofs.isEmpty)
        #expect(unspentProofs.allSatisfy { $0.proof.id == fullV2ID })
        #expect(store.isTokenClaimed(rawToken))
    }

    @Test @MainActor func offlineV4ShortKeysetIDv2VerifiesDLEQAgainstCachedFullKeysetAndSyncsOnline() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.inputFeePPK = 1000
        mint.requireExactKeysetIDInSwap = true
        mint.isOffline = true

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-offline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)
        store.cacheKeyset(mintURL: mintURL, keysetID: fullV2ID, unit: "sat", keys: mint.keysetPublicKeys())

        let fullProof = try mint.mintProof(amount: 64, secret: "v2-short-offline-64", withDLEQ: true)
        let shortProof = CashuProof(
            id: shortV2ID,
            amount: fullProof.amount,
            secret: fullProof.secret,
            C: fullProof.C,
            dleq: fullProof.dleq
        )
        let rawToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: "v2-offline", proofs: [shortProof])
        )

        let offlineOutcome = try await store.claimToken(rawToken, attemptOnlineSwap: false, allowUntrustedMint: true)
        guard case .savedOfflinePendingSwap(let pendingAmount, let unit, _, let dleqVerified) = offlineOutcome else {
            Issue.record("Expected offline pending swap, got \(offlineOutcome)")
            return
        }
        #expect(pendingAmount == 64)
        #expect(unit == "sat")
        #expect(dleqVerified)

        mint.isOffline = false
        await store.syncPendingWithMints()
        #expect(store.lastSyncError == nil)
        #expect(mint.lastSwapInputKeysetIDs == [fullV2ID])
        #expect(store.pendingClaimBalancesByUnit.isEmpty)
        #expect(store.spendableBalance() == 63)
        #expect(store.transactions.first { $0.memo == "v2-offline" }?.state == .confirmed)
        #expect(store.isTokenClaimed(rawToken))
    }

    @Test @MainActor func unknownShortKeysetIDv2RejectsBeforeSwapWithSpecificError() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let unknownShortID = "01deadbeef010203"
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.requireExactKeysetIDInSwap = true
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-unknown-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let proof = try mint.mintProof(amount: 16, secret: "v2-unknown-16")
        let badToken = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [CashuProof(id: unknownShortID, amount: proof.amount, secret: proof.secret, C: proof.C, dleq: nil)]
            )
        )
        do {
            _ = try await store.claimToken(badToken, allowUntrustedMint: true)
            Issue.record("Expected unknown short keyset ID to fail before swap")
        } catch CashuWalletError.mintSwapFailed(let message) {
            #expect(message.contains("does not recognize"))
            #expect(mint.swapCallCount == 0)
        }
    }

    @Test @MainActor func ambiguousShortKeysetIDv2RejectsBeforeSwapWithSpecificError() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let collidingV2ID = "01fc0ec0e59cd6faaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.extraKeysets = [CashuKeysetInfo(id: collidingV2ID, unit: "sat", active: false, inputFeePPK: 0)]
        mint.requireExactKeysetIDInSwap = true
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-ambiguous-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let proof = try mint.mintProof(amount: 16, secret: "v2-ambiguous-16")
        let collidingToken = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [CashuProof(id: shortV2ID, amount: proof.amount, secret: proof.secret, C: proof.C, dleq: nil)]
            )
        )
        do {
            _ = try await store.claimToken(collidingToken, allowUntrustedMint: true)
            Issue.record("Expected ambiguous short keyset ID to fail before swap")
        } catch CashuWalletError.mintSwapFailed(let message) {
            #expect(message.contains("Ambiguous"))
            #expect(mint.swapCallCount == 0)
        }
    }

    @Test @MainActor func duplicateIdenticalKeysetRowInKeysetsDeduplicatesAndSwaps() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.extraKeysets = [CashuKeysetInfo(id: fullV2ID.uppercased(), unit: "sat", active: true, inputFeePPK: 0)]
        mint.requireExactKeysetIDInSwap = true
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-dup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let proof = try mint.mintProof(amount: 16, secret: "v2-dup-16")
        let token = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [CashuProof(id: shortV2ID, amount: proof.amount, secret: proof.secret, C: proof.C, dleq: nil)]
            )
        )
        let outcome = try await store.claimToken(token, allowUntrustedMint: true)
        guard case .claimedOnline(let amount, _, _) = outcome else {
            Issue.record("Expected duplicate keyset row to deduplicate cleanly, got \(outcome)")
            return
        }
        #expect(amount == 16)
        #expect(mint.lastSwapInputKeysetIDs == [fullV2ID])
    }

    @Test @MainActor func collidingKeysetOfDifferentUnitIsRejectedPerNUT00() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let collidingUSDID = "01fc0ec0e59cd6faaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.extraKeysets = [CashuKeysetInfo(id: collidingUSDID, unit: "usd", active: true, inputFeePPK: 0)]
        mint.requireExactKeysetIDInSwap = true
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-unit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let proof = try mint.mintProof(amount: 16, secret: "v2-unit-16")
        let token = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [CashuProof(id: shortV2ID, amount: proof.amount, secret: proof.secret, C: proof.C, dleq: nil)]
            )
        )
        do {
            _ = try await store.claimToken(token, allowUntrustedMint: true)
            Issue.record("Expected cross-unit short keyset ID collision to fail per NUT-00")
        } catch CashuWalletError.mintSwapFailed(let message) {
            #expect(message.contains("Ambiguous"))
            #expect(mint.swapCallCount == 0)
        }
    }

    @Test @MainActor func offlinePendingClaimBatchIsolatesUnknownShortKeysetIDSoHealthySiblingsSettle() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let unknownShortID = "01deadbeef010203"
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.requireExactKeysetIDInSwap = true
        mint.isOffline = true
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-poison-unknown-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let goodProof = try mint.mintProof(amount: 16, secret: "healthy-v2-16")
        let poisonProof = try mint.mintProof(amount: 8, secret: "poison-unknown-8")
        let goodToken = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: "good",
                proofs: [CashuProof(id: shortV2ID, amount: goodProof.amount, secret: goodProof.secret, C: goodProof.C, dleq: goodProof.dleq)]
            )
        )
        let poisonToken = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: "poison",
                proofs: [CashuProof(id: unknownShortID, amount: poisonProof.amount, secret: poisonProof.secret, C: poisonProof.C, dleq: nil)]
            )
        )
        _ = try await store.claimToken(goodToken, attemptOnlineSwap: false, allowUntrustedMint: true)
        _ = try await store.claimToken(poisonToken, attemptOnlineSwap: false, allowUntrustedMint: true)

        mint.isOffline = false
        await store.syncPendingWithMints()

        #expect(store.spendableBalance() == 16)
        #expect(store.pendingClaimBalancesByUnit["sat"] == 8)
        #expect(store.transactions.first { $0.memo == "good" }?.state == .confirmed)
        #expect(store.transactions.first { $0.memo == "poison" }?.state == .pendingOffline)
        #expect(store.proofs.contains { $0.proof.secret == poisonProof.secret && $0.status == .pendingClaim })
    }

    @Test @MainActor func offlinePendingClaimBatchIsolatesAmbiguousShortKeysetIDSoHealthySiblingsSettle() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let collidingA = "01abcdef0123456711111111111111111111111111111111111111111111111111"
        let collidingB = "01abcdef0123456722222222222222222222222222222222222222222222222222"
        let shortGood = String(fullV2ID.prefix(16))
        let shortAmbiguous = String(collidingA.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.extraKeysets = [
            CashuKeysetInfo(id: collidingA, unit: "sat", active: false, inputFeePPK: 0),
            CashuKeysetInfo(id: collidingB, unit: "sat", active: false, inputFeePPK: 0)
        ]
        mint.requireExactKeysetIDInSwap = true
        mint.isOffline = true
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-poison-ambig-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let goodProof = try mint.mintProof(amount: 16, secret: "healthy-ambig-16")
        let ambigProof = try mint.mintProof(amount: 4, secret: "poison-ambig-4")
        let goodToken = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: "good-ambig",
                proofs: [CashuProof(id: shortGood, amount: goodProof.amount, secret: goodProof.secret, C: goodProof.C, dleq: goodProof.dleq)]
            )
        )
        let ambigToken = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: "poison-ambig",
                proofs: [CashuProof(id: shortAmbiguous, amount: ambigProof.amount, secret: ambigProof.secret, C: ambigProof.C, dleq: nil)]
            )
        )
        _ = try await store.claimToken(goodToken, attemptOnlineSwap: false, allowUntrustedMint: true)
        _ = try await store.claimToken(ambigToken, attemptOnlineSwap: false, allowUntrustedMint: true)

        mint.isOffline = false
        await store.syncPendingWithMints()

        #expect(store.spendableBalance() == 16)
        #expect(store.pendingClaimBalancesByUnit["sat"] == 4)
        #expect(store.transactions.first { $0.memo == "good-ambig" }?.state == .confirmed)
        #expect(store.transactions.first { $0.memo == "poison-ambig" }?.state == .pendingOffline)
    }

    @Test @MainActor func claimingShortV2TokenBlocksFullIDReplayOfflineAndOnline() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.requireExactKeysetIDInSwap = true
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-replay-s2f-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)
        store.cacheKeyset(mintURL: mintURL, keysetID: fullV2ID, unit: "sat", keys: mint.keysetPublicKeys())

        let fullProof = try mint.mintProof(amount: 32, secret: "replay-s2f-32", withDLEQ: true)
        let shortProof = CashuProof(id: shortV2ID, amount: fullProof.amount, secret: fullProof.secret, C: fullProof.C, dleq: fullProof.dleq)
        let shortToken = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [shortProof]))
        let fullToken = try CashuProtocol.encodeV3Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [fullProof]))

        _ = try await store.claimToken(shortToken, allowUntrustedMint: true)
        #expect(store.isTokenClaimed(shortToken))
        #expect(store.isTokenClaimed(fullToken))

        let swapsBefore = mint.swapCallCount
        let offlineReplay = try await store.claimToken(fullToken, attemptOnlineSwap: false, allowUntrustedMint: true)
        let onlineReplay = try await store.claimToken(fullToken, attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(offlineReplay == .alreadyClaimed)
        #expect(onlineReplay == .alreadyClaimed)
        #expect(store.pendingClaimBalancesByUnit.isEmpty)
        #expect(store.spendableBalance() == 32)
        #expect(mint.swapCallCount == swapsBefore)
    }

    @Test @MainActor func claimingFullV2TokenBlocksShortIDReplayOfflineAndOnline() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.requireExactKeysetIDInSwap = true
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-replay-f2s-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)
        store.cacheKeyset(mintURL: mintURL, keysetID: fullV2ID, unit: "sat", keys: mint.keysetPublicKeys())

        let fullProof = try mint.mintProof(amount: 32, secret: "replay-f2s-32", withDLEQ: true)
        let shortProof = CashuProof(id: shortV2ID, amount: fullProof.amount, secret: fullProof.secret, C: fullProof.C, dleq: fullProof.dleq)
        let fullToken = try CashuProtocol.encodeV3Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [fullProof]))
        let shortToken = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [shortProof]))

        _ = try await store.claimToken(fullToken, allowUntrustedMint: true)
        #expect(store.isTokenClaimed(fullToken))
        #expect(store.isTokenClaimed(shortToken))

        let swapsBefore = mint.swapCallCount
        let offlineReplay = try await store.claimToken(shortToken, attemptOnlineSwap: false, allowUntrustedMint: true)
        let onlineReplay = try await store.claimToken(shortToken, attemptOnlineSwap: true, allowUntrustedMint: true)
        #expect(offlineReplay == .alreadyClaimed)
        #expect(onlineReplay == .alreadyClaimed)
        #expect(store.pendingClaimBalancesByUnit.isEmpty)
        #expect(store.spendableBalance() == 32)
        #expect(mint.swapCallCount == swapsBefore)
    }

    @Test @MainActor func spentShortV2ProofBlocksFullIDOfflineReplay() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.isOffline = true
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-spent-replay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)
        store.cacheKeyset(mintURL: mintURL, keysetID: fullV2ID, unit: "sat", keys: mint.keysetPublicKeys())

        let fullProof = try mint.mintProof(amount: 16, secret: "spent-elsewhere-16", withDLEQ: true)
        let shortProof = CashuProof(id: shortV2ID, amount: fullProof.amount, secret: fullProof.secret, C: fullProof.C, dleq: fullProof.dleq)
        let shortToken = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [shortProof]))
        let fullToken = try CashuProtocol.encodeV3Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [fullProof]))

        _ = try await store.claimToken(shortToken, attemptOnlineSwap: false, allowUntrustedMint: true)
        mint.markSpentElsewhere(secret: fullProof.secret)
        mint.isOffline = false
        await store.syncPendingWithMints()
        #expect(store.proofs.contains { $0.proof.secret == fullProof.secret && $0.status == .spent })

        do {
            _ = try await store.claimToken(fullToken, attemptOnlineSwap: false, allowUntrustedMint: true)
            Issue.record("Expected spent proof replayed with full keyset ID to throw already spent")
        } catch CashuWalletError.mintSwapFailed(let message) {
            #expect(message.contains("already been spent"))
            #expect(store.pendingClaimBalancesByUnit.isEmpty)
        }
    }

    @Test @MainActor func offlineDLEQRejectsAmbiguousCollidingShortV2Keysets() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let collidingV2ID = "01fc0ec0e59cd6faaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.isOffline = true
        let fullProof = try mint.mintProof(amount: 16, secret: "dleq-ambig-16", withDLEQ: true)
        let shortProof = CashuProof(id: shortV2ID, amount: fullProof.amount, secret: fullProof.secret, C: fullProof.C, dleq: fullProof.dleq)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-dleq-ambig-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)
        store.cacheKeyset(mintURL: mintURL, keysetID: fullV2ID, unit: "sat", keys: mint.keysetPublicKeys())
        store.cacheKeyset(mintURL: mintURL, keysetID: collidingV2ID, unit: "usd", keys: mint.keysetPublicKeys())
        let token = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [shortProof]))
        guard case .savedOfflinePendingSwap(_, _, _, let dleqVerified) = try await store.claimToken(token, attemptOnlineSwap: false, allowUntrustedMint: true) else {
            Issue.record("Expected offline pending swap")
            return
        }
        #expect(!dleqVerified)
    }

    @Test @MainActor func offlineDLEQRejectsUnknownShortV2Keyset() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let otherV2ID = "0199999999999999bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.isOffline = true
        let fullProof = try mint.mintProof(amount: 16, secret: "dleq-miss-16", withDLEQ: true)
        let shortProof = CashuProof(id: shortV2ID, amount: fullProof.amount, secret: fullProof.secret, C: fullProof.C, dleq: fullProof.dleq)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-dleq-miss-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)
        store.cacheKeyset(mintURL: mintURL, keysetID: otherV2ID, unit: "sat", keys: mint.keysetPublicKeys())
        let token = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [shortProof]))
        guard case .savedOfflinePendingSwap(_, _, _, let dleqVerified) = try await store.claimToken(token, attemptOnlineSwap: false, allowUntrustedMint: true) else {
            Issue.record("Expected offline pending swap")
            return
        }
        #expect(!dleqVerified)
    }

    @Test @MainActor func offlineDLEQFailsClosedWhenCachedV2KeysetLacksUnitMetadata() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.isOffline = true
        let fullProof = try mint.mintProof(amount: 16, secret: "dleq-nounit-16", withDLEQ: true)
        let shortProof = CashuProof(id: shortV2ID, amount: fullProof.amount, secret: fullProof.secret, C: fullProof.C, dleq: fullProof.dleq)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-dleq-nounit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)
        store.cacheKeyset(mintURL: mintURL, keysetID: fullV2ID, keys: mint.keysetPublicKeys())
        let token = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [shortProof]))
        guard case .savedOfflinePendingSwap(_, _, _, let dleqVerified) = try await store.claimToken(token, attemptOnlineSwap: false, allowUntrustedMint: true) else {
            Issue.record("Expected offline pending swap")
            return
        }
        #expect(!dleqVerified)
    }

    @Test @MainActor func offlineDLEQRejectsCrossUnitSpoofedShortV2Token() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.isOffline = true
        let fullProof = try mint.mintProof(amount: 16, secret: "dleq-xunit-16", withDLEQ: true)
        let shortProof = CashuProof(id: shortV2ID, amount: fullProof.amount, secret: fullProof.secret, C: fullProof.C, dleq: fullProof.dleq)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-dleq-xunit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)
        store.cacheKeyset(mintURL: mintURL, keysetID: fullV2ID, unit: "sat", keys: mint.keysetPublicKeys())
        let spoofedToken = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "usd", memo: nil, proofs: [shortProof]))
        guard case .savedOfflinePendingSwap(_, _, _, let dleqVerified) = try await store.claimToken(spoofedToken, attemptOnlineSwap: false, allowUntrustedMint: true) else {
            Issue.record("Expected offline pending swap")
            return
        }
        #expect(!dleqVerified)
    }

    @Test @MainActor func shortV2ExpansionRejectsInflatedFeeBetweenKeysetsAndVerifiedKeys() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.inputFeePPK = 5000 // advertised in /v1/keysets
        mint.verifiedMetadataFeeOverride = 0 // committed in /v1/keys/{id}
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-fee-spoof-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let proof = try mint.mintProof(amount: 64, secret: "fee-spoof-64")
        let token = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [CashuProof(id: shortV2ID, amount: proof.amount, secret: proof.secret, C: proof.C, dleq: nil)]
            )
        )
        do {
            _ = try await store.claimToken(token, allowUntrustedMint: true)
            Issue.record("Expected fee mismatch between /v1/keysets and /v1/keys/{id} to fail")
        } catch CashuWalletError.mintSwapFailed(let message) {
            #expect(message.contains("NUT-02 commitment"))
            #expect(mint.swapCallCount == 0)
        }
    }

    @Test @MainActor func shortV2ExpansionSavesPendingClaimWhenFetchVerifiedKeysetReturnsInvalidResponse() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.coinos.io"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.fetchVerifiedKeysetOverrideError = .invalidResponse
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-commit-fail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let proof = try mint.mintProof(amount: 64, secret: "commit-fail-64")
        let token = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: "coinos-64-key",
                proofs: [CashuProof(id: shortV2ID, amount: proof.amount, secret: proof.secret, C: proof.C, dleq: nil)]
            )
        )
        let outcome = try await store.claimToken(token, allowUntrustedMint: true)
        guard case .savedOfflinePendingSwap(let pendingAmount, let unit, _, _) = outcome else {
            Issue.record("Expected .invalidResponse from fetchVerifiedKeyset to save claim as .pendingClaim for retry, got \(outcome)")
            return
        }
        #expect(pendingAmount == 64)
        #expect(unit == "sat")
        #expect(mint.swapCallCount == 0)
        #expect(store.pendingClaimBalancesByUnit["sat"] == 64)
        #expect(store.proofs.contains { $0.proof.secret == proof.secret && $0.status == .pendingClaim })
    }

    @Test @MainActor func offlinePendingClaimBatchIsolatesUnreadableShortKeysetMetadataSoHealthySiblingsSettle() async throws {
        let healthyV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let brokenV2ID = "0199999999999999bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let shortHealthy = String(healthyV2ID.prefix(16))
        let shortBroken = String(brokenV2ID.prefix(16))
        let mintURL = "https://mint.coinos.io"

        let mint = try MockCashuMint(keysetID: healthyV2ID)
        mint.extraKeysets = [
            CashuKeysetInfo(id: brokenV2ID, unit: "sat", active: false, inputFeePPK: 0)
        ]
        mint.fetchVerifiedKeysetErrorByID[brokenV2ID] = .invalidResponse
        mint.requireExactKeysetIDInSwap = true
        mint.isOffline = true

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-poison-invalid-resp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let goodProof = try mint.mintProof(amount: 16, secret: "healthy-invalid-resp-16")
        let brokenProof = try mint.mintProof(amount: 8, secret: "broken-invalid-resp-8")
        let goodToken = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: "good-sibling",
                proofs: [CashuProof(id: shortHealthy, amount: goodProof.amount, secret: goodProof.secret, C: goodProof.C, dleq: goodProof.dleq)]
            )
        )
        let brokenToken = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: "broken-keyset",
                proofs: [CashuProof(id: shortBroken, amount: brokenProof.amount, secret: brokenProof.secret, C: brokenProof.C, dleq: nil)]
            )
        )
        _ = try await store.claimToken(goodToken, attemptOnlineSwap: false, allowUntrustedMint: true)
        _ = try await store.claimToken(brokenToken, attemptOnlineSwap: false, allowUntrustedMint: true)

        mint.isOffline = false
        await store.syncPendingWithMints()

        #expect(store.spendableBalance(unit: "sat", mintURL: mintURL) == 16)
        #expect(store.pendingClaimBalancesByUnit["sat"] == 8)
        #expect(store.transactions.first { $0.memo == "good-sibling" }?.state == .confirmed)
        #expect(store.transactions.first { $0.memo == "broken-keyset" }?.state == .pendingOffline)
        #expect(store.proofs.contains { $0.proof.secret == brokenProof.secret && $0.status == .pendingClaim })
    }

    @Test @MainActor func shortV2ExpansionWithWarmCachedKeysStillRejectsInflatedFeeFromKeysets() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.inputFeePPK = 0
        mint.requireExactKeysetIDInSwap = true
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-warm-bypass-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let p1 = try mint.mintProof(amount: 32, secret: "warm-legit-32")
        let token1 = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [CashuProof(id: shortV2ID, amount: p1.amount, secret: p1.secret, C: p1.C, dleq: nil)]
            )
        )
        _ = try await store.claimToken(token1, allowUntrustedMint: true)
        let swapsAfterFirst = mint.swapCallCount

        mint.inputFeePPK = 5000
        mint.verifiedMetadataFeeOverride = 0
        let p2 = try mint.mintProof(amount: 64, secret: "warm-inflated-64")
        let token2 = try CashuProtocol.encodeV4Token(
            CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [CashuProof(id: shortV2ID, amount: p2.amount, secret: p2.secret, C: p2.C, dleq: nil)]
            )
        )
        do {
            _ = try await store.claimToken(token2, allowUntrustedMint: true)
            Issue.record("Expected warm-cache keyset to still reject inflated /v1/keysets fee")
        } catch CashuWalletError.mintSwapFailed(let message) {
            #expect(message.contains("NUT-02 commitment"))
            #expect(mint.swapCallCount == swapsAfterFirst)
        }
    }

    @Test @MainActor func legacyBase64KeysetFeeIsPreservedAcrossMergeAndSwap() async throws {
        let activeHexID = "00ad268c4d1f5826"
        let legacyBase64ID = "AbCdEfGh1234"
        let mintURL = "https://mint.legacy.example"

        let mint = try MockCashuMint(keysetID: activeHexID)
        mint.inputFeePPK = 0
        mint.extraKeysets = [
            CashuKeysetInfo(id: legacyBase64ID, unit: "sat", active: false, inputFeePPK: 1000)
        ]

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-legacy-b64-fee-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let rawProof = try mint.mintProof(amount: 8, secret: "legacy-b64-8")
        let legacyProof = CashuProof(
            id: legacyBase64ID,
            amount: rawProof.amount,
            secret: rawProof.secret,
            C: rawProof.C,
            dleq: nil
        )
        let v3Token = try CashuProtocol.encodeV3Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: "legacy-b64", proofs: [legacyProof])
        )

        let outcome = try await store.claimToken(v3Token, allowUntrustedMint: true)
        guard case .claimedOnline(let netAmount, let unit, _) = outcome else {
            Issue.record("Expected legacy base64 keyset swap to succeed with 1 sat fee deducted, got \(outcome)")
            return
        }
        #expect(netAmount == 7)
        #expect(unit == "sat")
        #expect(store.spendableBalance(unit: "sat", mintURL: mintURL) == 7)
        #expect(store.cachedKeysetFees[mintURL]?[legacyBase64ID] == 1000)
    }

    @Test @MainActor func shortV2KeysetIDHelpersEnforceBoundariesASCIIHexInactiveKeysetsAndMixedBatches() throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let collidingV2ID = "01fc0ec0e59cd6faaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let shortV2ID = String(fullV2ID.prefix(16))
        let v1ID = "00ad268c4d1f5826"
        let base64ID = "AbCdEfGh1234"
        let dummyC = "02" + String(repeating: "11", count: 32)

        #expect(CashuWalletStore.isShortV2KeysetID(shortV2ID))
        #expect(CashuWalletStore.isShortV2KeysetID(shortV2ID.uppercased()))
        #expect(!CashuWalletStore.isShortV2KeysetID(String(shortV2ID.dropLast())))
        #expect(!CashuWalletStore.isShortV2KeysetID(shortV2ID + "0"))
        #expect(!CashuWalletStore.isShortV2KeysetID(fullV2ID))
        #expect(!CashuWalletStore.isShortV2KeysetID(v1ID))
        #expect(!CashuWalletStore.isShortV2KeysetID(base64ID))
        #expect(!CashuWalletStore.isShortV2KeysetID("02fc0ec0e59cd6fa"))
        #expect(!CashuWalletStore.isShortV2KeysetID("01fc0ec0e59cd6fz"))
        #expect(!CashuWalletStore.isShortV2KeysetID("01fc0ec0e59cd6f\u{FF10}"))

        #expect(CashuWalletStore.resolveShortKeysetID(shortV2ID, matching: [shortV2ID]) == .notFound)
        #expect(CashuWalletStore.resolveShortKeysetID(shortV2ID, matching: [fullV2ID, fullV2ID.uppercased()]) == .resolved(fullV2ID))
        #expect(CashuWalletStore.resolveShortKeysetID(shortV2ID, matching: [fullV2ID, collidingV2ID]) == .ambiguous)
        #expect(CashuWalletStore.resolveShortKeysetID(v1ID, matching: []) == .resolved(v1ID))
        #expect(CashuWalletStore.resolveShortKeysetID(fullV2ID, matching: []) == .resolved(fullV2ID))

        let inactiveKeysets = [
            CashuKeysetInfo(id: fullV2ID, unit: "sat", active: false, inputFeePPK: 100),
            CashuKeysetInfo(id: v1ID, unit: "sat", active: true, inputFeePPK: 0)
        ]
        let shortProof = CashuProof(id: shortV2ID, amount: 16, secret: "m1", C: dummyC, dleq: nil)
        let v1Proof = CashuProof(id: v1ID, amount: 8, secret: "m2", C: dummyC, dleq: nil)
        let fullProof = CashuProof(id: fullV2ID, amount: 4, secret: "m3", C: dummyC, dleq: nil)
        let expanded = try CashuWalletStore.expandShortKeysetIDs(
            in: [shortProof, v1Proof, fullProof],
            using: inactiveKeysets,
            unit: "sat"
        )
        #expect(expanded.map(\.id) == [fullV2ID, v1ID, fullV2ID])

        // Direct computeInputFee lookup handles full v2 (case-insensitive hex), v1, and case-sensitive base64.
        let feeMap = [fullV2ID: 1000, v1ID: 500, base64ID: 1000]
        let upperFullProof = CashuProof(id: fullV2ID.uppercased(), amount: 64, secret: "s1", C: dummyC, dleq: nil)
        let b64Proof = CashuProof(id: base64ID, amount: 8, secret: "s2", C: dummyC, dleq: nil)
        #expect(CashuWalletStore.computeInputFee(for: [upperFullProof], feePPKByKeysetID: feeMap) == 1)
        #expect(CashuWalletStore.computeInputFee(for: [v1Proof], feePPKByKeysetID: feeMap) == 1)
        #expect(CashuWalletStore.computeInputFee(for: [b64Proof], feePPKByKeysetID: feeMap) == 1)
    }

    @Test @MainActor func concurrentShortIDClaimAndFullIDReclaimCannotDoubleSubmitSameProofToMint() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.requireExactKeysetIDInSwap = true

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-race-reclaim-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let fullProof = try mint.mintProof(amount: 32, secret: "race-reclaim-32")
        let sentTxID = "sent-v2-race"
        store.proofs = [
            StoredCashuProof(
                mintURL: mintURL,
                unit: "sat",
                proof: fullProof,
                status: .pendingSend,
                dleqVerifiedOffline: false,
                addedAt: Date(),
                sentTokenID: sentTxID
            )
        ]
        store.transactions = [
            CashuWalletTransaction(
                id: sentTxID,
                direction: .sent,
                amount: 32,
                unit: "sat",
                mintURL: mintURL,
                memo: nil,
                peerNickname: nil,
                tokenString: nil,
                timestamp: Date(),
                state: .pendingRecipient
            )
        ]

        let shortProof = CashuProof(id: shortV2ID, amount: fullProof.amount, secret: fullProof.secret, C: fullProof.C, dleq: fullProof.dleq)
        let shortToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [shortProof])
        )

        let gate = CashuAsyncGate()
        defer { Task { await gate.open() } }
        mint.onFetchKeysets = { await gate.waitFirstOnly() }

        let claimTask = Task { @MainActor in
            try await store.claimToken(shortToken, allowUntrustedMint: true)
        }
        await gate.waitUntilWaiting()

        do {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
            Issue.record("Expected concurrent reclaimSentTransaction to be rejected while short-ID claim is in flight")
        } catch CashuWalletError.transactionNotReclaimable {
            // Expected synchronous rejection via unified mint||secret proof ID lock.
        }
        #expect(mint.swapCallCount == 0)

        await gate.open()

        let claimOutcome = try await claimTask.value
        guard case .claimedOnline(let amount, _, _) = claimOutcome else {
            Issue.record("Expected short-ID self-reclaim via claimToken to succeed, got \(claimOutcome)")
            return
        }
        #expect(amount == 32)
        #expect(mint.swapCallCount == 1)
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.reservedProofIDs.isEmpty)
        #expect(store.inFlightClaimProofIDs.isEmpty)
        #expect(store.spendableBalance(unit: "sat", mintURL: mintURL) == 32)
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .failed)
    }

    @Test @MainActor func concurrentFullIDReclaimBlocksShortIDClaimOnlineAndOffline() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.requireExactKeysetIDInSwap = true

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-race-reclaim-reverse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let fullProof = try mint.mintProof(amount: 32, secret: "race-reclaim-reverse-32")
        let sentTxID = "sent-v2-race-reverse"
        store.proofs = [
            StoredCashuProof(
                mintURL: mintURL,
                unit: "sat",
                proof: fullProof,
                status: .pendingSend,
                dleqVerifiedOffline: false,
                addedAt: Date(),
                sentTokenID: sentTxID
            )
        ]
        store.transactions = [
            CashuWalletTransaction(
                id: sentTxID,
                direction: .sent,
                amount: 32,
                unit: "sat",
                mintURL: mintURL,
                memo: nil,
                peerNickname: nil,
                tokenString: nil,
                timestamp: Date(),
                state: .pendingRecipient
            )
        ]

        let shortProof = CashuProof(id: shortV2ID, amount: fullProof.amount, secret: fullProof.secret, C: fullProof.C, dleq: fullProof.dleq)
        let shortToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [shortProof])
        )

        let gate = CashuAsyncGate()
        defer { Task { await gate.open() } }
        mint.onFetchKeysets = { await gate.waitFirstOnly() }

        let reclaimTask = Task { @MainActor in
            try await store.reclaimSentTransaction(id: sentTxID)
        }
        await gate.waitUntilWaiting()

        let offlineOutcome = try await store.claimToken(shortToken, attemptOnlineSwap: false, allowUntrustedMint: true)
        guard case .alreadyClaimed = offlineOutcome else {
            Issue.record("Expected offline short-ID claim during in-flight full-ID reclaim to return .alreadyClaimed, got \(offlineOutcome)")
            return
        }
        let onlineOutcome = try await store.claimToken(shortToken, attemptOnlineSwap: true, allowUntrustedMint: true)
        guard case .alreadyClaimed = onlineOutcome else {
            Issue.record("Expected online short-ID claim during in-flight full-ID reclaim to return .alreadyClaimed, got \(onlineOutcome)")
            return
        }
        #expect(store.pendingClaimBalancesByUnit.isEmpty)
        #expect(mint.swapCallCount == 0)

        await gate.open()

        let reclaimedAmount = try await reclaimTask.value
        #expect(reclaimedAmount == 32)
        #expect(mint.swapCallCount == 1)
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.reservedProofIDs.isEmpty)
        #expect(store.inFlightClaimProofIDs.isEmpty)
        #expect(store.spendableBalance(unit: "sat", mintURL: mintURL) == 32)
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .failed)
    }

    @Test @MainActor func concurrentSwapProofsWithMintRejectsShortAndFullKeysetAliasOfSameSecret() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.requireExactKeysetIDInSwap = true

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-race-swap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let fullProof = try mint.mintProof(amount: 16, secret: "race-swap-alias-16")
        let shortProof = CashuProof(id: shortV2ID, amount: fullProof.amount, secret: fullProof.secret, C: fullProof.C, dleq: fullProof.dleq)

        let gate = CashuAsyncGate()
        defer { Task { await gate.open() } }
        mint.onFetchKeysets = { await gate.waitFirstOnly() }
        let gen = store.wipeGeneration

        let firstSwap = Task { @MainActor in
            try await store.swapProofsWithMint(
                mintURL: mintURL,
                unit: "sat",
                inputProofs: [shortProof],
                generation: gen,
                origin: .claim
            ) { _ in [16] }
        }
        await gate.waitUntilWaiting()

        do {
            _ = try await store.swapProofsWithMint(
                mintURL: mintURL,
                unit: "sat",
                inputProofs: [fullProof],
                generation: gen,
                origin: .reclaim
            ) { _ in [16] }
            Issue.record("Expected concurrent full-ID swap for the same secret to be rejected by reservation")
        } catch CashuWalletError.insufficientBalance {
            // Expected synchronous unified proof ID reservation conflict.
        }
        #expect(mint.swapCallCount == 0)

        await gate.open()
        let result = try await firstSwap.value
        #expect(result.reduce(0) { $0 + $1.amount } == 16)
        #expect(mint.swapCallCount == 1)
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.reservedProofIDs.isEmpty)
    }

    @Test @MainActor func shortIDInFlightClaimAndPendingIntentTrackAliasesAcrossReclaimAndSync() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.requireExactKeysetIDInSwap = true

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-pending-intent-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let fullProof = try mint.mintProof(amount: 16, secret: "pending-intent-alias-16")
        let shortProof = CashuProof(id: shortV2ID, amount: fullProof.amount, secret: fullProof.secret, C: fullProof.C, dleq: fullProof.dleq)
        let unspentProof = try mint.mintProof(amount: 8, secret: "unspent-sheet-balance-8")
        let sentTxID = "sent-v2-pending-intent"
        store.proofs = [
            StoredCashuProof(
                mintURL: mintURL,
                unit: "sat",
                proof: fullProof,
                status: .pendingSend,
                dleqVerifiedOffline: false,
                addedAt: Date(),
                sentTokenID: sentTxID
            ),
            StoredCashuProof(
                mintURL: mintURL,
                unit: "sat",
                proof: unspentProof,
                status: .unspent,
                dleqVerifiedOffline: false,
                addedAt: Date(),
                sentTokenID: nil
            )
        ]
        store.transactions = [
            CashuWalletTransaction(
                id: sentTxID,
                direction: .sent,
                amount: 16,
                unit: "sat",
                mintURL: mintURL,
                memo: nil,
                peerNickname: nil,
                tokenString: nil,
                timestamp: Date(),
                state: .pendingRecipient
            )
        ]

        // 1. An in-flight short-ID claim must block both full-ID reclaim AND Step 2 of `syncPendingWithMints()`.
        let shortPID = StoredCashuProof.makeID(mintURL: mintURL, keysetID: shortV2ID, secret: fullProof.secret)
        let fullPID = StoredCashuProof.makeID(mintURL: mintURL, keysetID: fullV2ID, secret: fullProof.secret)
        #expect(shortPID == fullPID)
        store.inFlightClaimProofIDs.insert(shortPID)
        mint.markSpentElsewhere(secret: fullProof.secret)

        #expect(store.hasPendingReclaimWork(forTxID: sentTxID))
        do {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
            Issue.record("Expected reclaimSentTransaction to be rejected while short-ID claim is in flight")
        } catch CashuWalletError.transactionNotReclaimable {
            // Expected synchronous lock rejection via unified proof ID.
        }
        #expect(mint.swapCallCount == 0)

        await store.syncPendingWithMints()
        #expect(mint.checkStatesCallCount == 0)
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .pendingRecipient)
        #expect(store.proofs.first { $0.proof.secret == fullProof.secret }?.status == .pendingSend)

        store.inFlightClaimProofIDs.remove(shortPID)

        // 2. Unresolved short-ID PendingSwapIntent tracks hasPendingReclaimWork and isIntentActive across aliases.
        let draft = try CashuProtocol.blindMessage(amount: 16, keysetID: fullV2ID)
        let pendingIntent = CashuWalletStore.PendingSwapIntent(
            id: "short-claim-intent-1",
            mintURL: mintURL,
            unit: "sat",
            keysetID: fullV2ID,
            inputProofs: [shortProof],
            drafts: [
                CashuWalletStore.PendingSwapOutputDraft(
                    amount: draft.message.amount,
                    keysetID: draft.message.id,
                    secret: draft.secret,
                    blindingFactorHex: draft.blindingFactor.hexEncodedString(),
                    blindedMessageB_: draft.message.B_
                )
            ],
            createdAt: Date(),
            origin: .claim
        )
        store.pendingSwaps = [pendingIntent]
        #expect(store.hasPendingReclaimWork(forTxID: sentTxID))

        store.reservedProofIDs.insert(fullPID)
        #expect(store.isIntentActive(pendingIntent))
        store.reservedProofIDs.remove(fullPID)
        #expect(!store.isIntentActive(pendingIntent))

        // 3. CashuWalletSheetView.spendableBalancesByUnit automatically honors unified proof ID locks.
        let unspentShortPID = StoredCashuProof.makeID(mintURL: mintURL, keysetID: shortV2ID, secret: unspentProof.secret)
        #expect(CashuWalletSheetView.spendableBalancesByUnit(from: store)["sat"] == 8)
        store.reservedProofIDs.insert(unspentShortPID)
        #expect(store.spendableBalance(unit: "sat", mintURL: mintURL) == 0)
        #expect(CashuWalletSheetView.spendableBalancesByUnit(from: store)["sat"] == nil)
        store.reservedProofIDs.remove(unspentShortPID)
        #expect(CashuWalletSheetView.spendableBalancesByUnit(from: store)["sat"] == 8)
    }

    @Test @MainActor func recoverPendingSwapsReconcilesShortIDIntentAgainstStoredFullIDPendingSend() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.requireExactKeysetIDInSwap = true

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-recover-alias-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let spentFullProof = try mint.mintProof(amount: 16, secret: "recover-alias-spent-16")
        let spentShortProof = CashuProof(id: shortV2ID, amount: spentFullProof.amount, secret: spentFullProof.secret, C: spentFullProof.C, dleq: spentFullProof.dleq)
        let sentTxSpent = "sent-v2-recover-spent"
        mint.markSpentElsewhere(secret: spentFullProof.secret)

        let unspentFullProof = try mint.mintProof(amount: 32, secret: "recover-alias-unspent-32")
        let unspentShortProof = CashuProof(id: shortV2ID, amount: unspentFullProof.amount, secret: unspentFullProof.secret, C: unspentFullProof.C, dleq: unspentFullProof.dleq)
        let freshFullProof = try mint.mintProof(amount: 8, secret: "recover-alias-fresh-8")
        let freshShortProof = CashuProof(id: shortV2ID, amount: freshFullProof.amount, secret: freshFullProof.secret, C: freshFullProof.C, dleq: freshFullProof.dleq)
        let sentTxUnspent = "sent-v2-recover-unspent"

        store.proofs = [
            StoredCashuProof(
                mintURL: mintURL,
                unit: "sat",
                proof: spentFullProof,
                status: .pendingSend,
                dleqVerifiedOffline: false,
                addedAt: Date(),
                sentTokenID: sentTxSpent
            ),
            StoredCashuProof(
                mintURL: mintURL,
                unit: "sat",
                proof: unspentFullProof,
                status: .pendingSend,
                dleqVerifiedOffline: false,
                addedAt: Date(),
                sentTokenID: sentTxUnspent
            )
        ]
        store.transactions = [
            CashuWalletTransaction(
                id: sentTxSpent,
                direction: .sent,
                amount: 16,
                unit: "sat",
                mintURL: mintURL,
                memo: nil,
                peerNickname: nil,
                tokenString: nil,
                timestamp: Date(),
                state: .pendingRecipient
            ),
            CashuWalletTransaction(
                id: sentTxUnspent,
                direction: .sent,
                amount: 32,
                unit: "sat",
                mintURL: mintURL,
                memo: nil,
                peerNickname: nil,
                tokenString: nil,
                timestamp: Date(),
                state: .pendingRecipient
            )
        ]

        let draftSpent = try CashuProtocol.blindMessage(amount: 16, keysetID: fullV2ID)
        let draftMixed = try CashuProtocol.blindMessage(amount: 40, keysetID: fullV2ID)
        store.pendingSwaps = [
            CashuWalletStore.PendingSwapIntent(
                id: "short-reclaim-spent",
                mintURL: mintURL,
                unit: "sat",
                keysetID: fullV2ID,
                inputProofs: [spentShortProof],
                drafts: [
                    CashuWalletStore.PendingSwapOutputDraft(
                        amount: draftSpent.message.amount,
                        keysetID: draftSpent.message.id,
                        secret: draftSpent.secret,
                        blindingFactorHex: draftSpent.blindingFactor.hexEncodedString(),
                        blindedMessageB_: draftSpent.message.B_
                    )
                ],
                createdAt: Date(),
                origin: .reclaim,
                reclaimTransactionID: sentTxSpent
            ),
            CashuWalletStore.PendingSwapIntent(
                id: "short-mixed-unspent",
                mintURL: mintURL,
                unit: "sat",
                keysetID: fullV2ID,
                inputProofs: [unspentShortProof, freshShortProof],
                drafts: [
                    CashuWalletStore.PendingSwapOutputDraft(
                        amount: draftMixed.message.amount,
                        keysetID: draftMixed.message.id,
                        secret: draftMixed.secret,
                        blindingFactorHex: draftMixed.blindingFactor.hexEncodedString(),
                        blindedMessageB_: draftMixed.message.B_
                    )
                ],
                createdAt: Date(),
                origin: .claim
            )
        ]

        await store.syncPendingWithMints()

        #expect(store.pendingSwaps.isEmpty)
        let spentMatching = store.proofs.filter { $0.proof.secret == spentFullProof.secret }
        #expect(spentMatching.count == 1)
        #expect(spentMatching.first?.proof.id == fullV2ID)
        #expect(spentMatching.first?.status == .spent)
        #expect(store.transactions.first { $0.id == sentTxSpent }?.state == .confirmed)

        let unspentMatching = store.proofs.filter { $0.proof.secret == unspentFullProof.secret }
        #expect(unspentMatching.count == 1)
        #expect(unspentMatching.first?.proof.id == fullV2ID)
        #expect(unspentMatching.first?.status == .pendingSend)
        #expect(store.transactions.first { $0.id == sentTxUnspent }?.state == .pendingRecipient)
        #expect(store.spendableBalance(unit: "sat", mintURL: mintURL) == 8)
    }

    @Test @MainActor func ambiguousSwapDropWithShortKeysetIDv2RecoversViaNUT09AndReconcilesPendingClaim() async throws {
        let fullV2ID = "01fc0ec0e59cd6fa01b7a88f8cd77fce81fd1e64bca67d752e984992b7a3c3a821"
        let shortV2ID = String(fullV2ID.prefix(16))
        let mintURL = "https://mint.minibits.cash/Bitcoin"

        let mint = try MockCashuMint(keysetID: fullV2ID)
        mint.requireExactKeysetIDInSwap = true
        mint.isOffline = true

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-v2-nut09-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = Self.makeTempWalletStore(mintClient: mint, tempDir: tempDir)

        let fullProof = try mint.mintProof(amount: 32, secret: "v2-nut09-32")
        let shortProof = CashuProof(id: shortV2ID, amount: fullProof.amount, secret: fullProof.secret, C: fullProof.C, dleq: fullProof.dleq)
        let rawToken = try CashuProtocol.encodeV4Token(
            CashuToken(mintURL: mintURL, unit: "sat", memo: "v2-nut09", proofs: [shortProof])
        )
        _ = try await store.claimToken(rawToken, attemptOnlineSwap: false, allowUntrustedMint: true)

        mint.isOffline = false
        mint.dropNextSwapResponse = true
        await store.syncPendingWithMints()
        #expect(mint.lastSwapInputKeysetIDs == [fullV2ID])
        #expect(store.pendingSwaps.count == 1)
        #expect(store.pendingSwapInputIDs.contains(StoredCashuProof.makeID(mintURL: mintURL, keysetID: shortV2ID, secret: fullProof.secret)))

        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.pendingClaimBalancesByUnit.isEmpty)
        #expect(store.spendableBalance() == 32)
        #expect(store.transactions.first { $0.memo == "v2-nut09" }?.state == .confirmed)
        #expect(store.isTokenClaimed(rawToken))
    }

    private static func historyEntry(
        id: String,
        direction: CashuWalletTransaction.Direction,
        state: CashuWalletTransaction.State
    ) -> CashuWalletTransaction {
        CashuWalletTransaction(
            id: id,
            direction: direction,
            amount: 1,
            unit: "sat",
            mintURL: "https://mint.example.com",
            memo: nil,
            peerNickname: nil,
            tokenString: nil,
            timestamp: Date(),
            state: state
        )
    }
}

private actor WireCheckStateStubMint {
    private let keysetID: String
    private var failNextSwap502 = false
    private var privKeys: [Int: Data] = [:]
    private var pubKeys: [Int: String] = [:]
    private var spentSecrets: Set<String> = []
    private var overrideCheckStateRowsByY: [String: [(y: String, state: String)]] = [:]

    init(keysetID: String) throws {
        var generatedPriv: [Int: Data] = [:]
        var generatedPub: [Int: String] = [:]
        for amt in [1, 2, 4, 8, 16] {
            let key = try BitSecp256k1.SchnorrPrivateKey()
            let pub = try BitSecp256k1.publicKeyFromPrivateKey(key.dataRepresentation)
            generatedPriv[amt] = key.dataRepresentation
            generatedPub[amt] = pub.hexEncodedString()
        }
        self.privKeys = generatedPriv
        self.pubKeys = generatedPub
        self.keysetID = CashuMintClient.deriveNUT02V1KeysetID(from: generatedPub) ?? keysetID
    }

    func setFailNextSwap502(_ value: Bool) {
        failNextSwap502 = value
    }

    func markSpent(secret: String) {
        spentSecrets.insert(secret)
    }

    func setCheckStateRows(forSecret secret: String, rows: [(y: String, state: String)]?) throws {
        let yHex = try CashuProtocol.secretPointY(for: secret).hexEncodedString().lowercased()
        overrideCheckStateRowsByY[yHex] = rows
    }

    func mintProof(amount: Int, secret: String) throws -> CashuProof {
        let mintPriv = try #require(privKeys[amount])
        let mintPub = try BitSecp256k1.publicKeyFromPrivateKey(mintPriv)
        let draft = try CashuProtocol.blindMessage(amount: amount, keysetID: keysetID, secret: secret)
        let bPrime = try #require(Data(hexString: draft.message.B_))
        let cPrime = try CashuProtocol.signBlindedMessage(B_: bPrime, mintPrivateKey: mintPriv)
        let cPoint = try CashuProtocol.unblindSignature(C_: cPrime, blindingFactor: draft.blindingFactor, mintPublicKey: mintPub)
        let dleq = try CashuProtocol.createDLEQProof(B_: bPrime, C_: cPrime, mintPrivateKey: mintPriv, blindingFactor: draft.blindingFactor)
        return CashuProof(id: keysetID, amount: amount, secret: secret, C: cPoint.hexEncodedString(), dleq: dleq)
    }

    func handle(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        switch url.path {
        case "/v1/keysets":
            return try jsonResponse(
                url: url,
                status: 200,
                object: ["keysets": [["id": keysetID, "unit": "sat", "active": true, "input_fee_ppk": 0]]]
            )
        case "/v1/keys/\(keysetID)":
            let stringKeys = Dictionary(uniqueKeysWithValues: pubKeys.map { (String($0.key), $0.value) })
            return try jsonResponse(
                url: url,
                status: 200,
                object: ["keysets": [["id": keysetID, "unit": "sat", "keys": stringKeys]]]
            )
        case "/v1/swap":
            return try handleSwap(url: url, body: try #require(request.httpBody))
        case "/v1/checkstate":
            return try handleCheckState(url: url, body: try #require(request.httpBody))
        case "/v1/restore":
            return try jsonResponse(url: url, status: 200, object: ["outputs": [], "signatures": []])
        default:
            return try jsonResponse(url: url, status: 404, object: ["detail": "not found"])
        }
    }

    private func handleSwap(url: URL, body: Data) throws -> (Data, HTTPURLResponse) {
        if failNextSwap502 {
            return try jsonResponse(url: url, status: 502, object: ["detail": "upstream timeout"])
        }
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let inputs = try #require(json["inputs"] as? [[String: Any]])
        let outputs = try #require(json["outputs"] as? [[String: Any]])
        for input in inputs {
            let secret = try #require(input["secret"] as? String)
            if spentSecrets.contains(secret) {
                return try jsonResponse(url: url, status: 400, object: ["detail": "Token already spent"])
            }
        }
        for input in inputs {
            let secret = try #require(input["secret"] as? String)
            spentSecrets.insert(secret)
        }
        var sigObjects: [[String: Any]] = []
        for out in outputs {
            let amount = try #require(out["amount"] as? Int)
            let ks = try #require(out["id"] as? String)
            let bHex = try #require(out["B_"] as? String)
            let priv = try #require(privKeys[amount])
            let bPrime = try #require(Data(hexString: bHex))
            let cPrime = try CashuProtocol.signBlindedMessage(B_: bPrime, mintPrivateKey: priv)
            let dleq = try CashuProtocol.createDLEQProof(B_: bPrime, C_: cPrime, mintPrivateKey: priv)
            sigObjects.append([
                "amount": amount,
                "id": ks,
                "C_": cPrime.hexEncodedString(),
                "dleq": ["e": dleq.e, "s": dleq.s]
            ])
        }
        return try jsonResponse(url: url, status: 200, object: ["signatures": sigObjects])
    }

    private func handleCheckState(url: URL, body: Data) throws -> (Data, HTTPURLResponse) {
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let ys = try #require(json["Ys"] as? [String])
        var spentYs = Set<String>()
        for secret in spentSecrets {
            if let y = try? CashuProtocol.secretPointY(for: secret) {
                spentYs.insert(y.hexEncodedString().lowercased())
            }
        }
        var states: [[String: Any]] = []
        for y in ys {
            let lower = y.lowercased()
            if let overrideRows = overrideCheckStateRowsByY[lower] {
                for row in overrideRows {
                    states.append(["Y": row.y, "state": row.state, "witness": NSNull()])
                }
            } else {
                states.append([
                    "Y": lower.uppercased(),
                    "state": spentYs.contains(lower) ? "SPENT" : "UNSPENT",
                    "witness": NSNull()
                ])
            }
        }
        return try jsonResponse(url: url, status: 200, object: ["states": states])
    }

    private func jsonResponse(url: URL, status: Int, object: [String: Any]) throws -> (Data, HTTPURLResponse) {
        let data = try JSONSerialization.data(withJSONObject: object)
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil))
        return (data, response)
    }
}


private actor CashuAsyncGate {
    private var isOpen = false
    private var waitingCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var cancellableWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var observers: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        waitingCount += 1
        let obs = observers
        observers.removeAll()
        for o in obs { o.resume() }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func waitFirstOnly() async {
        if waitingCount > 0 || isOpen { return }
        await wait()
    }

    func waitCancellable() async throws {
        try Task.checkCancellation()
        if isOpen { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if isOpen {
                    cont.resume()
                    return
                }
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                waitingCount += 1
                let obs = observers
                observers.removeAll()
                for o in obs { o.resume() }
                cancellableWaiters[id] = cont
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let cont = cancellableWaiters.removeValue(forKey: id) {
            cont.resume(throwing: CancellationError())
        }
    }

    func waitUntilWaiting() async {
        if waitingCount > 0 || isOpen { return }
        await withCheckedContinuation { cont in
            observers.append(cont)
        }
    }

    func open() {
        isOpen = true
        let w = waiters
        waiters.removeAll()
        for cont in w { cont.resume() }
        let cw = Array(cancellableWaiters.values)
        cancellableWaiters.removeAll()
        for cont in cw { cont.resume() }
        let obs = observers
        observers.removeAll()
        for o in obs { o.resume() }
    }
}
