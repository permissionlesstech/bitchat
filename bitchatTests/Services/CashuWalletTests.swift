//
// CashuWalletTests.swift
// bitchatTests
//
// Tests for NUT-00 BDHKE, NUT-12 offline DLEQ, V3/V4 token encoding/decoding,
// offline-first receive/send, online NUT-03 swap/split, reclaim, and panic wipe.
//

import BitSecp256k1
import CryptoKit
import Foundation
import Testing
@testable import bitchat

/// Deterministic in-memory Cashu mint for unit-testing full BDHKE / NUT-03 / NUT-07 flows without network.
private final class MockCashuMint: CashuMintClientProtocol, @unchecked Sendable {
    let keysetID = "00ad268c4d1f5826"
    let unit = "sat"
    var isOffline = false
    var inputFeePPK = 0
    var dropNextSwapResponse = false
    var rejectSwapOnceForMintURL: String?
    var swapOverrideError: CashuMintError?
    var restoreOverrideError: CashuMintError?
    var checkStatesOverrideError: CashuMintError?
    var uppercaseCheckStateKeys = false
    var restorePairLimit: Int?
    var corruptRestoreDLEQ = false
    var forceCheckStatesUnspent = false
    var extraKeysets: [CashuKeysetInfo] = []
    var onFetchKeysets: (@Sendable () async -> Void)?
    var onSwapAfterSigning: (@Sendable () async -> Void)?
    var onCheckStates: (@Sendable () async -> Void)?
    private let lock = NSLock()
    private var privKeysByAmount: [Int: Data] = [:]
    private var pubKeysByAmount: [Int: String] = [:]
    private var spentSecrets: Set<String> = []
    private var pendingSecrets: Set<String> = []
    private var omittedCheckStateSecrets: Set<String> = []
    private var mixedCaseConflictingCheckStates: [String: (CashuProofState, CashuProofState)] = [:]
    private var issuedSignaturesByB: [String: (CashuBlindedMessage, CashuBlindSignature)] = [:]
    private var restoreCalls = 0
    private var checkStatesCalls = 0

    init(amounts: [Int] = [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024]) throws {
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
            _ = pendingSecrets.remove(secret)
            _ = spentSecrets.insert(secret)
        }
    }

    func markPendingAtMint(secret: String) {
        lock.withLock {
            _ = spentSecrets.remove(secret)
            _ = pendingSecrets.insert(secret)
        }
    }

    func clearPendingAtMint(secret: String) {
        lock.withLock {
            _ = pendingSecrets.remove(secret)
        }
    }

    func setOmittedCheckStateSecrets(_ secrets: Set<String>) {
        lock.withLock {
            omittedCheckStateSecrets = secrets
        }
    }

    func setMixedCaseConflictingCheckState(secret: String, states: (CashuProofState, CashuProofState)?) {
        lock.withLock {
            mixedCaseConflictingCheckStates[secret] = states
        }
    }

    var restoreCallCount: Int {
        lock.withLock { restoreCalls }
    }

    var checkStatesCallCount: Int {
        lock.withLock { checkStatesCalls }
    }

    func mintProof(
        amount: Int,
        secret: String = UUID().uuidString,
        withDLEQ: Bool = true,
        keysetID customKeysetID: String? = nil
    ) throws -> CashuProof {
        let targetKeysetID = customKeysetID ?? keysetID
        let mintPriv = try #require(privKeysByAmount[amount])
        let mintPub = try BitSecp256k1.publicKeyFromPrivateKey(mintPriv)
        let draft = try CashuProtocol.blindMessage(amount: amount, keysetID: targetKeysetID, secret: secret)
        let bPrime = try #require(Data(hexString: draft.message.B_))
        let cPrime = try CashuProtocol.signBlindedMessage(B_: bPrime, mintPrivateKey: mintPriv)
        let cPoint = try CashuProtocol.unblindSignature(C_: cPrime, blindingFactor: draft.blindingFactor, mintPublicKey: mintPub)
        let dleq = withDLEQ
            ? try CashuProtocol.createDLEQProof(B_: bPrime, C_: cPrime, mintPrivateKey: mintPriv, blindingFactor: draft.blindingFactor)
            : nil
        return CashuProof(id: targetKeysetID, amount: amount, secret: secret, C: cPoint.hexEncodedString(), dleq: dleq)
    }

    func fetchKeysets(mintURL _: String) async throws -> [CashuKeysetInfo] {
        let hook = lock.withLock { onFetchKeysets }
        if let hook {
            await hook()
        }
        if isOffline { throw CashuMintError.torUnavailable }
        let extra = lock.withLock { extraKeysets }
        return [CashuKeysetInfo(id: keysetID, unit: unit, active: true, inputFeePPK: inputFeePPK)] + extra
    }

    func fetchKeys(mintURL _: String, keysetID _: String) async throws -> [Int: String] {
        if isOffline { throw CashuMintError.torUnavailable }
        return pubKeysByAmount
    }

    func swap(mintURL: String, inputs: [CashuProof], outputs: [CashuBlindedMessage]) async throws -> [CashuBlindSignature] {
        if isOffline { throw CashuMintError.torUnavailable }
        if let override = lock.withLock({ swapOverrideError }) {
            throw override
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
        let expectedFee = inputFeePPK == 0 ? 0 : ((inputs.count * inputFeePPK) + 999) / 1000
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
            let dleq = try CashuProtocol.createDLEQProof(B_: bPrime, C_: cPrime, mintPrivateKey: priv)
            let sig = CashuBlindSignature(amount: out.amount, id: out.id, C_: cPrime.hexEncodedString(), dleq: dleq)
            lock.withLock {
                issuedSignaturesByB[out.B_.lowercased()] = (out, sig)
            }
            return sig
        }
        let afterSignHook = lock.withLock { onSwapAfterSigning }
        if let afterSignHook {
            await afterSignHook()
        }
        let shouldDrop = lock.withLock { () -> Bool in
            let drop = dropNextSwapResponse
            dropNextSwapResponse = false
            return drop
        }
        if shouldDrop {
            throw CashuMintError.httpError(502)
        }
        return sigs
    }

    func checkStates(mintURL _: String, ys: [String]) async throws -> [String: CashuProofState] {
        let hook = lock.withLock { onCheckStates }
        if let hook {
            await hook()
        }
        if isOffline { throw CashuMintError.torUnavailable }
        if let overrideError = lock.withLock({ checkStatesOverrideError }) {
            throw overrideError
        }
        let (spent, pending, omitted, mixedConflicting, useUpper, forceUnspent) = lock.withLock {
            checkStatesCalls += 1
            return (
                spentSecrets,
                pendingSecrets,
                omittedCheckStateSecrets,
                mixedCaseConflictingCheckStates,
                uppercaseCheckStateKeys,
                forceCheckStatesUnspent
            )
        }
        func ySet(for secrets: Set<String>) -> Set<String> {
            var set = Set<String>()
            for secret in secrets {
                if let y = try? CashuProtocol.secretPointY(for: secret) {
                    set.insert(y.hexEncodedString().lowercased())
                }
            }
            return set
        }
        let spentYs = ySet(for: spent)
        let pendingYs = ySet(for: pending)
        let omittedYs = ySet(for: omitted)
        var mixedConflictingByY: [String: (CashuProofState, CashuProofState)] = [:]
        for (secret, pair) in mixedConflicting {
            if let y = try? CashuProtocol.secretPointY(for: secret) {
                mixedConflictingByY[y.hexEncodedString().lowercased()] = pair
            }
        }
        var result: [String: CashuProofState] = [:]
        for y in ys {
            let key = y.lowercased()
            if omittedYs.contains(key) {
                continue
            }
            if let pair = mixedConflictingByY[key] {
                result[key] = pair.0
                result[key.uppercased()] = pair.1
                continue
            }
            let outKey = useUpper ? key.uppercased() : key
            if forceUnspent {
                result[outKey] = .unspent
            } else if spentYs.contains(key) {
                result[outKey] = .spent
            } else if pendingYs.contains(key) {
                result[outKey] = .pending
            } else {
                result[outKey] = .unspent
            }
        }
        return result
    }

    func restore(
        mintURL _: String,
        outputs: [CashuBlindedMessage]
    ) async throws -> [(CashuBlindedMessage, CashuBlindSignature)] {
        if isOffline { throw CashuMintError.torUnavailable }
        let (overrideError, limit, corruptDLEQ) = lock.withLock { () -> (CashuMintError?, Int?, Bool) in
            restoreCalls += 1
            return (restoreOverrideError, restorePairLimit, corruptRestoreDLEQ)
        }
        if let overrideError {
            throw overrideError
        }
        var pairs = lock.withLock {
            outputs.compactMap { issuedSignaturesByB[$0.B_.lowercased()] }
        }
        if corruptDLEQ {
            pairs = pairs.map { msg, sig in
                let badDLEQ = sig.dleq.map { dleq in
                    CashuDLEQ(
                        e: String(repeating: "0", count: max(dleq.e.count, 64)),
                        s: dleq.s,
                        r: dleq.r
                    )
                }
                let badSig = CashuBlindSignature(amount: sig.amount, id: sig.id, C_: sig.C_, dleq: badDLEQ)
                return (msg, badSig)
            }
        }
        if let limit {
            return Array(pairs.prefix(limit))
        }
        return pairs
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
        let store = CashuWalletStore(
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
        let store = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)

        let incoming = CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: "crash test",
            proofs: [try mint.mintProof(amount: 64), try mint.mintProof(amount: 32)]
        )
        let encoded = try CashuProtocol.encodeV4Token(incoming)

        // Simulate mint executing swap (spending inputs) and response getting lost (502 / disconnect)
        mint.dropNextSwapResponse = true
        let result = try await store.claimToken(encoded, fromPeer: "Alice", attemptOnlineSwap: true)
        #expect(result == .savedOfflinePendingSwap(amount: 96, unit: "sat", mintHost: "mint.example.com", dleqVerified: false))
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 0)

        // Simulate app restart by loading a brand-new store from the persisted encrypted wallet file
        let restartedStore = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
        #expect(restartedStore.pendingSwaps.count == 1)

        // Sync recovers the full 96 sat via NUT-09 /v1/restore without losing funds
        await restartedStore.syncPendingWithMints()
        #expect(restartedStore.pendingSwaps.isEmpty)
        #expect(restartedStore.spendableBalance(unit: "sat") == 96)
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
        let store = CashuWalletStore(
            keychain: PreviewKeychainManager(),
            fileStore: AppSupportFileStore(
                fileURL: tempDir.appendingPathComponent("wallet.sealed"),
                subdirectory: "cashu",
                fileName: "wallet.sealed",
                protection: .untilFirstUserAuthentication
            ),
            mintClient: mint
        )

        let outcome = try await store.claimToken(v3Multi, fromPeer: "Bob", attemptOnlineSwap: true)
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

        let store = CashuWalletStore(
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
        _ = try await store.claimToken(encodedIn, attemptOnlineSwap: true)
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
        let store = CashuWalletStore(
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
            _ = try await store.claimToken(v3Multi, attemptOnlineSwap: true)
            Issue.record("Expected HTTP 429 failure on mint B")
        } catch {
            // Expected partial failure after mint A succeeded
        }
        #expect(store.spendableBalance(unit: "sat", mintURL: "https://mint-a.example.com") == 16)
        #expect(!store.isTokenClaimed(v3Multi))

        // Retry skips already-claimed mint A (without re-submitting spent inputs) and finishes mint B!
        let retryOutcome = try await store.claimToken(v3Multi, attemptOnlineSwap: true)
        #expect(retryOutcome == .claimedOnline(amount: 32, unit: "sat", mintHost: "mint-b.example.com"))
        #expect(store.spendableBalance(unit: "sat") == 48)
        #expect(store.isTokenClaimed(v3Multi))
    }

    @Test @MainActor func concurrentPayCannotDoubleSpendProofWhileOnlineSplitAwaitsKeysets() async throws {
        let mint = try MockCashuMint()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-concurrent-pay-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore(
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
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(incoming), attemptOnlineSwap: true)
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
        let store = CashuWalletStore(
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
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(incoming), attemptOnlineSwap: true)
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
        let store = CashuWalletStore(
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
        let store = CashuWalletStore(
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
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(eightSat), attemptOnlineSwap: true)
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
        let store = CashuWalletStore(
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
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(eightSat), attemptOnlineSwap: true)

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
        let store = CashuWalletStore(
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
        let claimOutcome = try await store.claimToken(try CashuProtocol.encodeV4Token(incoming16), attemptOnlineSwap: true)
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
        let splitStore = CashuWalletStore(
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
            attemptOnlineSwap: true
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

        let store = CashuWalletStore(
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
            _ = try await store.claimToken(encoded, attemptOnlineSwap: false)
        }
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
        let store = CashuWalletStore(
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
            attemptOnlineSwap: false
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
        let store = CashuWalletStore(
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
            attemptOnlineSwap: true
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
        let store = CashuWalletStore(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        // Claim offline first so proof sits in `.pendingClaim`
        _ = try await store.claimToken(token, attemptOnlineSwap: false)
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
        let store = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: try MockCashuMint())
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
        let store = CashuWalletStore(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        _ = try await store.claimToken(goodToken, attemptOnlineSwap: false)
        _ = try await store.claimToken(spentToken, attemptOnlineSwap: false)
        mint.markSpentElsewhere(secret: spentProof.secret)

        await store.syncPendingWithMints()

        let goodTx = try #require(store.transactions.first(where: { $0.memo == "good" }))
        let spentTx = try #require(store.transactions.first(where: { $0.memo == "spent" }))
        #expect(goodTx.state == .confirmed)
        #expect(spentTx.state == .failed)
        #expect(store.spendableBalance(unit: "sat") == 8)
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
        let store = CashuWalletStore(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        let firstTask = Task { try await store.claimToken(rawToken, attemptOnlineSwap: true) }
        await gate.waitUntilWaiting()

        // While Call 1 is paused mid-swap on mint-a, Call 2 MUST see both mint-a and mint-b as already in-flight.
        let secondOutcome = try await store.claimToken(rawToken, attemptOnlineSwap: true)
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
        let store = CashuWalletStore(keychain: PreviewKeychainManager(), fileStore: fileStore, mintClient: mint)

        let incoming = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 16)]
        )
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(incoming), attemptOnlineSwap: true)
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
        let store = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)

        let incoming = CashuToken(
            mintURL: "https://mint.example.com",
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 16)]
        )
        _ = try await store.claimToken(try CashuProtocol.encodeV4Token(incoming), attemptOnlineSwap: true)
        _ = try await store.prepareSendToken(amount: 16, unit: "sat", allowOnlineSplit: false)
        let sentTxID = try #require(store.transactions.first(where: { $0.direction == .sent })?.id)

        // Mint executes the reclaim swap and burns the input, then drops the HTTP response (simulating crash mid-settlement).
        mint.dropNextSwapResponse = true
        await #expect(throws: Error.self) {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
        }
        #expect(store.spendableBalance(unit: "sat") == 0)

        // Fresh wallet instance reloads from disk and recovers via NUT-09.
        let restarted = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
        await restarted.syncPendingWithMints()

        #expect(restarted.spendableBalance(unit: "sat") == 16)
        let originalSentTx = try #require(restarted.transactions.first(where: { $0.id == sentTxID }))
        #expect(originalSentTx.state == .failed)
        let reclaimedTx = try #require(restarted.transactions.first(where: { $0.direction == .reclaimed }))
        #expect(reclaimedTx.state == .confirmed)
        #expect(reclaimedTx.amount == 16)
    }

    @MainActor
    private func makeIsolatedWalletStore(
        mint: MockCashuMint,
        keychain: PreviewKeychainManager = PreviewKeychainManager(),
        directoryName: String
    ) -> (store: CashuWalletStore, fileStore: AppSupportFileStore, tempDir: URL) {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("\(directoryName)-\(UUID().uuidString)")
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        let store = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
        return (store, fileStore, tempDir)
    }

    @Test @MainActor func partialExternalSpendInOfflineBatchSwapUnfreezesAndSettlesValidUnspentProof() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let keychain = PreviewKeychainManager()
        let (store, fileStore, tempDir) = makeIsolatedWalletStore(mint: mint, keychain: keychain, directoryName: "cashu-partial-batch")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let p4 = try mint.mintProof(amount: 4, secret: "batch-spent-4")
        let p8 = try mint.mintProof(amount: 8, secret: "batch-valid-8")
        let token4 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p4]))
        let token8 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p8]))
        _ = try await store.claimToken(token4, attemptOnlineSwap: false)
        _ = try await store.claimToken(token8, attemptOnlineSwap: false)
        #expect(store.pendingClaimBalancesByUnit["sat"] == 12)

        // Race: NUT-07 precheck sees [p4, p8] unspent, then p4 is spent externally while
        // swapPendingClaimEntries is fetching keysets before /v1/swap hits an ambiguous 502.
        mint.onFetchKeysets = {
            mint.onFetchKeysets = nil
            mint.markSpentElsewhere(secret: p4.secret)
        }
        mint.swapOverrideError = .httpError(502)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(store.pendingClaimBalancesByUnit["sat"] == 12)

        // Simulate app restart + mint recovery.
        mint.swapOverrideError = nil
        let restartedStore = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
        await restartedStore.syncPendingWithMints()

        #expect(restartedStore.pendingSwaps.isEmpty)
        #expect(restartedStore.spendableBalance(unit: "sat") == 8)
        #expect(restartedStore.pendingClaimBalancesByUnit["sat"] == nil)
        #expect(restartedStore.proofs.contains { $0.proof.secret == p4.secret && $0.status == .spent })
        #expect(restartedStore.transactions.first { $0.tokenString == token4 }?.state == .failed)
        #expect(restartedStore.transactions.first { $0.tokenString == token8 }?.state == .confirmed)

        let sent = try await restartedStore.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        #expect(sent.hasPrefix("cashuB"))
    }

    @Test @MainActor func partialExternalSpendInOnlineSplitPreservesRemainingProofAsUnspent() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-partial-split")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 4), try mint.mintProof(amount: 8)]
            )),
            attemptOnlineSwap: true
        )
        let stored4 = try #require(store.proofs.first { $0.status == .unspent && $0.proof.amount == 4 })
        let stored8 = try #require(store.proofs.first { $0.status == .unspent && $0.proof.amount == 8 })

        // Online split for 10 sat batches [stored8, stored4]. Simulate 502 while stored4 was spent externally.
        mint.markSpentElsewhere(secret: stored4.proof.secret)
        mint.swapOverrideError = .httpError(502)
        await #expect(throws: CashuWalletError.exactOfflineChangeUnavailable(availableOfflineAmounts: [4, 8])) {
            _ = try await store.prepareSendToken(amount: 10, unit: "sat", allowOnlineSplit: true)
        }
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 0)

        mint.swapOverrideError = nil
        await store.syncPendingWithMints()

        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.pendingClaimBalancesByUnit["sat"] == nil)
        #expect(store.proofs.contains { $0.id == stored8.id && $0.status == .unspent })
        #expect(store.proofs.contains { $0.id == stored4.id && $0.status == .spent })
    }

    @Test @MainActor func reclaimRecoveryHandlesPartialAndFullExternalSpendWithoutLeakingIntents() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-reclaim-partial")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 4), try mint.mintProof(amount: 8)]
            )),
            attemptOnlineSwap: true
        )
        let outbound = try await store.prepareSendToken(amount: 12, unit: "sat", allowOnlineSplit: false)
        let sentToken = try #require(try CashuProtocol.decodeTokens(from: outbound).first)
        let sent4 = try #require(sentToken.proofs.first { $0.amount == 4 })
        let sent8 = try #require(sentToken.proofs.first { $0.amount == 8 })
        let txID = try #require(store.transactions.first { $0.direction == .sent }?.id)

        // Recipient spends 4 sat; reclaim fails ambiguously with 502 leaving PendingSwapIntent([sent4, sent8]).
        mint.markSpentElsewhere(secret: sent4.secret)
        mint.swapOverrideError = .httpError(502)
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: txID)
        }
        #expect(store.pendingSwaps.count == 1)

        mint.swapOverrideError = nil
        await store.syncPendingWithMints()

        #expect(store.pendingSwaps.isEmpty)
        #expect(store.proofs.contains { $0.proof.secret == sent4.secret && $0.status == .spent })
        #expect(store.proofs.contains { $0.proof.secret == sent8.secret && $0.status == .pendingSend && $0.sentTokenID == txID })
        #expect(store.transactions.first { $0.id == txID }?.state == .pendingRecipient)

        let reclaimed = try await store.reclaimSentTransaction(id: txID)
        #expect(reclaimed == 8)
        #expect(store.spendableBalance(unit: "sat") == 8)

        // Now send the remaining 8 sat, let recipient redeem it, and fail reclaim ambiguously with 502.
        let outbound2 = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        let sent8b = try #require(try CashuProtocol.decodeTokens(from: outbound2).first?.proofs.first)
        let tx2ID = try #require(store.transactions.first { $0.direction == .sent && $0.state == .pendingRecipient }?.id)

        mint.markSpentElsewhere(secret: sent8b.secret)
        mint.swapOverrideError = .httpError(502)
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: tx2ID)
        }
        #expect(store.pendingSwaps.count == 1)

        mint.swapOverrideError = nil
        await store.syncPendingWithMints()

        #expect(store.pendingSwaps.isEmpty)
        #expect(store.proofs.contains { $0.proof.secret == sent8b.secret && $0.status == .spent })
        #expect(store.transactions.first { $0.id == tx2ID }?.state == .confirmed)
        await #expect(throws: CashuWalletError.transactionNotReclaimable) {
            _ = try await store.reclaimSentTransaction(id: tx2ID)
        }
    }

    @Test @MainActor func singleProofExternallySpentIntentClearsAndStopsPolling() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-single-spent")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Offline-claimed 1-proof token spent externally during fetchKeysets before swap hits 502
        let p8 = try mint.mintProof(amount: 8, secret: "single-offline-spent-8")
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p8])),
            attemptOnlineSwap: false
        )
        mint.onFetchKeysets = {
            mint.onFetchKeysets = nil
            mint.markSpentElsewhere(secret: p8.secret)
        }
        mint.swapOverrideError = .httpError(502)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(store.pendingClaimBalancesByUnit["sat"] == 8)

        mint.swapOverrideError = nil
        await store.syncPendingWithMints()

        #expect(store.pendingSwaps.isEmpty)
        #expect(store.pendingClaimBalancesByUnit["sat"] == nil)
        #expect(store.proofs.contains { $0.proof.secret == p8.secret && $0.status == .spent })
        #expect(store.transactions.first { $0.direction == .received }?.state == .failed)

        let restoreCallsBefore = mint.restoreCallCount
        let checkCallsBefore = mint.checkStatesCallCount
        await store.syncPendingWithMints()
        #expect(mint.restoreCallCount == restoreCallsBefore)
        #expect(mint.checkStatesCallCount == checkCallsBefore)

        // 2. Online claimToken ambiguous 502 with external spend (proof never added to store.proofs yet)
        let p4 = try mint.mintProof(amount: 4, secret: "single-online-spent-4")
        let encoded4 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p4]))
        mint.markSpentElsewhere(secret: p4.secret)
        mint.swapOverrideError = .httpError(502)
        let outcome = try await store.claimToken(encoded4, attemptOnlineSwap: true)
        #expect(outcome == .savedOfflinePendingSwap(amount: 4, unit: "sat", mintHost: "mint.example.com", dleqVerified: true))
        #expect(store.pendingSwaps.count == 1)

        mint.swapOverrideError = nil
        await store.syncPendingWithMints()

        #expect(store.pendingSwaps.isEmpty)
        #expect(store.transactions.first { $0.tokenString == encoded4 }?.state == .failed)
        #expect(store.isTokenClaimed(encoded4))
        let reClaimOutcome = try await store.claimToken(encoded4, attemptOnlineSwap: true)
        #expect(reClaimOutcome == .alreadyClaimed)
    }

    @Test @MainActor func pendingStatePreservesIntentAndSettlesOncePendingClears() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-preserve-intent")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // NUT-07 .pending must preserve intent (even alongside another .unspent input)
        let p4 = try mint.mintProof(amount: 4, secret: "preserve-pending-4")
        let p8 = try mint.mintProof(amount: 8, secret: "preserve-unspent-8")
        let token12 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p4, p8]))

        mint.swapOverrideError = .httpError(502)
        _ = try await store.claimToken(token12, attemptOnlineSwap: true)
        #expect(store.pendingSwaps.count == 1)

        mint.swapOverrideError = nil
        mint.markPendingAtMint(secret: p4.secret)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 0)

        // When mint aborts/clears the pending lock back to .unspent, next sync settles the full 12 sat
        mint.clearPendingAtMint(secret: p4.secret)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 12)
    }

    @Test @MainActor func pendingInputAndTransientRestoreErrorRecoverViaNUT09AndMissingStateWaits() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-preserve-nut09")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Real swap committed at mint (dropNextSwapResponse = true -> NUT-09 outputs exist),
        //    but inputs look .pending at first, then /v1/restore fails transiently with 502 while inputs are .spent:
        //    neither state may drop the intent, and once /v1/restore succeeds, NUT-09 restores full balance.
        let p16 = try mint.mintProof(amount: 16, secret: "nut09-restore-transient-16")
        let token16 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p16]))
        mint.dropNextSwapResponse = true
        _ = try await store.claimToken(token16, attemptOnlineSwap: true)
        #expect(store.pendingSwaps.count == 1)

        mint.restoreOverrideError = .httpError(502)
        mint.markPendingAtMint(secret: p16.secret)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 0)

        mint.markSpentElsewhere(secret: p16.secret)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 0)

        mint.restoreOverrideError = nil
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 16)

        // 2. Partial checkStates response omitting one input's Y while the other is .spent MUST preserve intent;
        //    once checkStates returns complete states (p4=.spent, p8=.unspent), p8 unfreezes and settles!
        let p4 = try mint.mintProof(amount: 4, secret: "partial-checkstate-4")
        let p8 = try mint.mintProof(amount: 8, secret: "partial-checkstate-8")
        let token12 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p4, p8]))
        mint.swapOverrideError = .httpError(502)
        _ = try await store.claimToken(token12, attemptOnlineSwap: true)
        #expect(store.pendingSwaps.count == 1)

        mint.swapOverrideError = nil
        mint.markSpentElsewhere(secret: p4.secret)
        mint.setOmittedCheckStateSecrets([p8.secret])
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 16)

        mint.setOmittedCheckStateSecrets([])
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 24)
    }

    @Test @MainActor func unrelatedPendingClaimTransactionStaysPendingWhenSeparateSpentIntentClears() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-unrelated-pending")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // First offline token p8 gets spent externally during fetchKeysets and enters pendingSwaps via 502
        let p8 = try mint.mintProof(amount: 8, secret: "unrelated-spent-8")
        let token8 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p8]))
        _ = try await store.claimToken(token8, attemptOnlineSwap: false)
        mint.onFetchKeysets = {
            mint.onFetchKeysets = nil
            mint.markSpentElsewhere(secret: p8.secret)
        }
        mint.swapOverrideError = .httpError(502)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)

        // Second valid offline token p16 arrives before next sync.
        // Keep swap failing with 502 during this sync so p16 stays .pendingClaim while
        // recoverPendingSwaps clears p8's spent intent: p16's .pendingOffline tx must NOT become .failed!
        let p16 = try mint.mintProof(amount: 16, secret: "unrelated-valid-16")
        let token16 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p16]))
        _ = try await store.claimToken(token16, attemptOnlineSwap: false)

        await store.syncPendingWithMints()
        #expect(!store.pendingSwaps.contains { $0.inputProofs.contains { $0.secret == p8.secret } })
        #expect(store.proofs.contains { $0.proof.secret == p8.secret && $0.status == .spent })
        #expect(store.pendingClaimBalancesByUnit["sat"] == 16)
        #expect(store.transactions.first { $0.tokenString == token8 }?.state == .failed)
        #expect(store.transactions.first { $0.tokenString == token16 }?.state == .pendingOffline)

        // Once 502 clears, p16 settles cleanly to spendable balance 16 while token8 stays .failed.
        mint.swapOverrideError = nil
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 16)
        #expect(store.pendingClaimBalancesByUnit["sat"] == nil)
        #expect(store.transactions.first { $0.tokenString == token8 }?.state == .failed)
        #expect(store.transactions.first { $0.tokenString == token16 }?.state == .confirmed)
    }

    @Test @MainActor func nut09PartialRestoreAndReclaimRecoveryProtectPendingAndOfflineTransactions() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-nut09-reclaim-tx")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Offline claim sits .pendingOffline while an unrelated online split swap commits with 502.
        //    NUT-09 recovering the online split MUST NOT prematurely confirm the offline claim!
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [try mint.mintProof(amount: 8)])),
            attemptOnlineSwap: true
        )
        let offlineToken = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 4, secret: "unrelated-offline-4")]
        ))
        _ = try await store.claimToken(offlineToken, attemptOnlineSwap: false)

        // Trigger online split 3 sat from 8 sat with dropNextSwapResponse = true (send 1+2 and change 1+4 = 4 outputs)
        mint.dropNextSwapResponse = true
        await #expect(throws: CashuWalletError.exactOfflineChangeUnavailable(availableOfflineAmounts: [8])) {
            _ = try await store.prepareSendToken(amount: 3, unit: "sat", allowOnlineSplit: true)
        }
        #expect(store.pendingSwaps.count == 1)

        // Partial NUT-09 restore (only 1 of 4 signatures returned while inputs are .spent) MUST preserve intent!
        mint.restorePairLimit = 1
        mint.swapOverrideError = .httpError(502) // Keep offlineToken in .pendingOffline during this sync
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.contains { $0.origin == .onlineSplit })
        #expect(store.transactions.first { $0.tokenString == offlineToken }?.state == .pendingOffline)

        // Full NUT-09 restore recovers online split (8 sat) without prematurely confirming offlineToken!
        mint.restorePairLimit = nil
        await store.syncPendingWithMints()
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.transactions.first { $0.tokenString == offlineToken }?.state == .pendingOffline)

        // Now settle offlineToken (4 sat -> total 12 sat)
        mint.swapOverrideError = nil
        await store.syncPendingWithMints()
        #expect(store.spendableBalance(unit: "sat") == 12)
        #expect(store.transactions.first { $0.tokenString == offlineToken }?.state == .confirmed)

        // 2. Reclaim with dropNextSwapResponse = true (mint committed reclaim, 502 dropped response):
        //    When /v1/restore fails transiently, Step 2 MUST NOT mark txID .confirmed!
        //    Once /v1/restore succeeds, NUT-09 restores reclaimed proofs, marks txID .failed, and records .reclaimed.
        let outbound = try await store.prepareSendToken(amount: 4, unit: "sat", allowOnlineSplit: false)
        #expect(outbound.hasPrefix("cashuB"))
        let sentTxID = try #require(store.transactions.first { $0.direction == .sent && $0.state == .pendingRecipient }?.id)

        mint.dropNextSwapResponse = true
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
        }
        #expect(store.pendingSwaps.count == 1)

        mint.restoreOverrideError = .httpError(502)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .pendingRecipient)

        mint.restoreOverrideError = nil
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 12)
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .failed)
        #expect(store.transactions.contains { $0.direction == .reclaimed && $0.amount == 4 && $0.state == .confirmed })

        // 3. Repeated reclaim after ambiguous 502 marks inputs .spent:
        //    stale first .reclaim intent clears cleanly while sentTx2ID stays .failed and offlineToken2 stays .pendingOffline.
        let offlineToken2 = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 2, secret: "unrelated-offline-2")]
        ))
        _ = try await store.claimToken(offlineToken2, attemptOnlineSwap: false)

        let outbound2 = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        #expect(outbound2.hasPrefix("cashuB"))
        let sentTx2ID = try #require(store.transactions.first { $0.direction == .sent && $0.state == .pendingRecipient }?.id)

        mint.swapOverrideError = .httpError(502)
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTx2ID)
        }
        #expect(store.pendingSwaps.count == 1)

        mint.swapOverrideError = nil
        let reclaimed2 = try await store.reclaimSentTransaction(id: sentTx2ID)
        #expect(reclaimed2 == 8)

        mint.swapOverrideError = .httpError(502) // Keep offlineToken2 unswapped during Step 0 recovery
        await store.syncPendingWithMints()
        #expect(!store.pendingSwaps.contains { $0.origin == .reclaim })
        #expect(store.transactions.first { $0.id == sentTx2ID }?.state == .failed)
        #expect(store.transactions.first { $0.tokenString == offlineToken2 }?.state == .pendingOffline)
    }

    @Test @MainActor func crossUnitClaimsDefinitiveRejectionUppercaseCheckStatesWipeAndLegacySnapshot() async throws {
        let mint = try MockCashuMint()
        let usdKeysetID = "00bd268c4d1f5827"
        mint.extraKeysets = [CashuKeysetInfo(id: usdKeysetID, unit: "usd", active: true, inputFeePPK: 0)]
        mint.uppercaseCheckStateKeys = true
        let mintURL = "https://mint.example.com"
        let keychain = PreviewKeychainManager()
        let (store, fileStore, tempDir) = makeIsolatedWalletStore(mint: mint, keychain: keychain, directoryName: "cashu-multiunit-legacy")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Cross-unit isolation on the same mint: spent sat claim must NOT fail pending usd claim!
        let satProof = try mint.mintProof(amount: 8, secret: "sat-spent-cross-unit")
        let usdProof = try mint.mintProof(amount: 4, secret: "usd-pending-cross-unit", keysetID: usdKeysetID)
        let satToken = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [satProof]))
        let usdToken = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "usd", memo: nil, proofs: [usdProof]))

        mint.markSpentElsewhere(secret: satProof.secret)
        mint.swapOverrideError = .httpError(502)
        _ = try await store.claimToken(satToken, attemptOnlineSwap: true)
        _ = try await store.claimToken(usdToken, attemptOnlineSwap: false)

        await store.syncPendingWithMints()
        #expect(store.transactions.first { $0.tokenString == satToken }?.state == .failed)
        #expect(store.transactions.first { $0.tokenString == usdToken }?.state == .pendingOffline)

        // Definitive mint rejection on usd swap marks usd transaction .failed
        mint.swapOverrideError = nil
        mint.rejectSwapOnceForMintURL = mintURL
        await store.syncPendingWithMints()
        #expect(store.proofs.contains { $0.proof.secret == usdProof.secret && $0.status == .spent })
        #expect(store.transactions.first { $0.tokenString == usdToken }?.state == .failed)

        // 2. Uppercase checkStates keys work in Step 2 (pendingSend -> spent -> confirmed)
        let sendable = try mint.mintProof(amount: 16, secret: "uppercase-sendable-16")
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [sendable])),
            attemptOnlineSwap: true
        )
        let outbound = try await store.prepareSendToken(amount: 16, unit: "sat", allowOnlineSplit: false)
        let outboundSecret = try #require(try CashuProtocol.decodeTokens(from: outbound).first?.proofs.first?.secret)
        let sentTxID = try #require(store.transactions.first { $0.direction == .sent }?.id)
        mint.markSpentElsewhere(secret: outboundSecret)
        await store.syncPendingWithMints()
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .confirmed)

        // 3. Wipe during suspended checkStates throwing error must NOT leak lastSyncError after wipe()
        let leakProof = try mint.mintProof(amount: 4, secret: "wipe-error-leak-4")
        mint.swapOverrideError = .httpError(502)
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [leakProof])),
            attemptOnlineSwap: true
        )
        mint.swapOverrideError = nil
        let gate = CashuAsyncGate()
        mint.onCheckStates = {
            await gate.wait()
        }
        let syncTask = Task { @MainActor in
            await store.syncPendingWithMints()
        }
        await gate.waitUntilWaiting()
        store.wipe()
        mint.checkStatesOverrideError = .httpError(503)
        await gate.open()
        await syncTask.value
        #expect(store.lastSyncError == nil)

        // 4. Legacy Snapshot JSON (without origin / claimTransactionID / reclaimTransactionID on intents or proofs)
        //    decodes cleanly and isolates legacy sat vs usd unit fallback.
        mint.checkStatesOverrideError = nil
        mint.onCheckStates = nil
        let legacyP4 = try mint.mintProof(amount: 4, secret: "legacy-spent-4")
        let legacyP8 = try mint.mintProof(amount: 8, secret: "legacy-valid-8")
        let legacyUsd = try mint.mintProof(amount: 4, secret: "legacy-usd-pending-4", keysetID: usdKeysetID)
        mint.markSpentElsewhere(secret: legacyP4.secret)
        mint.markPendingAtMint(secret: legacyUsd.secret)
        let draft1 = try CashuProtocol.blindMessage(amount: 4, keysetID: mint.keysetID)
        let draft2 = try CashuProtocol.blindMessage(amount: 8, keysetID: mint.keysetID)
        let legacyJSON: [String: Any] = [
            "version": 1,
            "proofs": [[
                "mintURL": mintURL,
                "unit": "usd",
                "proof": ["id": legacyUsd.id, "amount": legacyUsd.amount, "secret": legacyUsd.secret, "C": legacyUsd.C],
                "status": "pendingClaim",
                "dleqVerifiedOffline": false,
                "addedAt": 0
            ]],
            "cachedKeysets": [:],
            "cachedKeysetFees": [:],
            "transactions": [
                [
                    "id": "legacy-tx-1",
                    "direction": "received",
                    "amount": 12,
                    "unit": "sat",
                    "mintURL": mintURL,
                    "timestamp": 0,
                    "state": "pendingOffline"
                ],
                [
                    "id": "legacy-tx-usd",
                    "direction": "received",
                    "amount": 4,
                    "unit": "usd",
                    "mintURL": mintURL,
                    "timestamp": 0,
                    "state": "pendingOffline"
                ]
            ],
            "pendingSwaps": [[
                "id": "legacy-intent-1",
                "mintURL": mintURL,
                "unit": "sat",
                "keysetID": mint.keysetID,
                "inputProofs": [
                    ["id": legacyP4.id, "amount": legacyP4.amount, "secret": legacyP4.secret, "C": legacyP4.C],
                    ["id": legacyP8.id, "amount": legacyP8.amount, "secret": legacyP8.secret, "C": legacyP8.C]
                ],
                "drafts": [
                    [
                        "amount": 4,
                        "keysetID": mint.keysetID,
                        "secret": draft1.secret,
                        "blindingFactorHex": draft1.blindingFactor.hexEncodedString(),
                        "blindedMessageB_": draft1.message.B_
                    ],
                    [
                        "amount": 8,
                        "keysetID": mint.keysetID,
                        "secret": draft2.secret,
                        "blindingFactorHex": draft2.blindingFactor.hexEncodedString(),
                        "blindedMessageB_": draft2.message.B_
                    ]
                ],
                "createdAt": 0
            ]],
            "claimedInputProofIDs": []
        ]
        let legacyKey = SymmetricKey(size: .bits256)
        _ = keychain.saveIdentityKey(legacyKey.withUnsafeBytes { Data($0) }, forKey: CashuWalletStore.keyAccount)
        let sealedLegacy = try ChaChaPoly.seal(JSONSerialization.data(withJSONObject: legacyJSON), using: legacyKey)
        try fileStore.writeRaw(sealedLegacy.combined)

        let legacyStore = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
        #expect(legacyStore.pendingSwaps.count == 1)
        #expect(legacyStore.pendingSwaps.first?.origin == nil)
        #expect(legacyStore.proofs.count == 1)
        #expect(legacyStore.proofs.first?.claimTransactionID == nil)
        await legacyStore.syncPendingWithMints()
        #expect(legacyStore.pendingSwaps.isEmpty)
        #expect(legacyStore.spendableBalance(unit: "sat") == 8)
        #expect(legacyStore.transactions.first { $0.id == "legacy-tx-1" }?.state == .confirmed)
        #expect(legacyStore.transactions.first { $0.id == "legacy-tx-usd" }?.state == .pendingOffline)
    }

    @Test @MainActor func onlineMultiProofClaimPartialExternalSpendRecoversValidProofAndMarksTokenClaimed() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-online-partial-claim")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let p4 = try mint.mintProof(amount: 4, secret: "online-partial-spent-4")
        let p8 = try mint.mintProof(amount: 8, secret: "online-partial-valid-8")
        let token12 = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [p4, p8]
        ))

        mint.markSpentElsewhere(secret: p4.secret)
        mint.swapOverrideError = .httpError(502)
        let outcome = try await store.claimToken(token12, attemptOnlineSwap: true)
        if case .savedOfflinePendingSwap(let amount, let unit, _, _) = outcome {
            #expect(amount == 12)
            #expect(unit == "sat")
        } else {
            Issue.record("Expected .savedOfflinePendingSwap on ambiguous 502 online claim, got \(outcome)")
        }
        #expect(store.proofs.isEmpty)
        #expect(store.pendingSwaps.count == 1)
        #expect(store.pendingSwaps.first?.origin == .claim)
        #expect(store.pendingSwaps.first?.claimTransactionID != nil)
        #expect(store.transactions.first { $0.tokenString == token12 }?.state == .pendingOffline)

        // Step 0 inserts only p8 as .pendingClaim with claimTransactionID and records p4 in claimedInputProofIDs;
        // Step 1 immediately settles p8 into 8 sat spendable and confirms the claim transaction.
        mint.swapOverrideError = nil
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.pendingClaimBalancesByUnit["sat"] == nil)
        #expect(store.transactions.first { $0.tokenString == token12 }?.state == .confirmed)
        #expect(store.isTokenClaimed(token12))
        let duplicateOutcome = try await store.claimToken(token12, attemptOnlineSwap: true)
        #expect(duplicateOutcome == .alreadyClaimed)
    }

    @Test @MainActor func ambiguousSwapIntentsRoundTripAcrossColdRelaunchForAllOrigins() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let keychain = PreviewKeychainManager()
        let (store, fileStore, tempDir) = makeIsolatedWalletStore(
            mint: mint,
            keychain: keychain,
            directoryName: "cashu-cold-relaunch-origins"
        )
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Seed 14 sat: 2+8 for an online split (with 2 spent externally) and 4 for a committed reclaim.
        let seedToken = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [
                try mint.mintProof(amount: 2),
                try mint.mintProof(amount: 4),
                try mint.mintProof(amount: 8)
            ]
        ))
        _ = try await store.claimToken(seedToken, attemptOnlineSwap: true)
        #expect(store.spendableBalance(unit: "sat") == 14)

        // (a) Outbound 4 sat send + committed reclaim with dropped 502 response (.reclaim origin)
        _ = try await store.prepareSendToken(amount: 4, unit: "sat", allowOnlineSplit: false)
        let sentTxID = try #require(store.transactions.first { $0.direction == .sent }?.id)
        mint.dropNextSwapResponse = true
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
        }

        // (b) Online split of 9 sat from [2, 8] where 2 sat was spent externally (.onlineSplit origin)
        let spentSplitProof = try #require(store.proofs.first { $0.status == .unspent && $0.proof.amount == 2 })
        mint.markSpentElsewhere(secret: spentSplitProof.proof.secret)
        mint.swapOverrideError = .httpError(502)
        await #expect(throws: CashuWalletError.exactOfflineChangeUnavailable(availableOfflineAmounts: [2, 8])) {
            _ = try await store.prepareSendToken(amount: 9, unit: "sat", allowOnlineSplit: true)
        }

        // (c) Multi-proof online claim with partial external spend (.claim origin) + separate offline claim
        let c4 = try mint.mintProof(amount: 4, secret: "relaunch-claim-spent-4")
        let c8 = try mint.mintProof(amount: 8, secret: "relaunch-claim-valid-8")
        let claimToken = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [c4, c8]
        ))
        mint.markSpentElsewhere(secret: c4.secret)
        _ = try await store.claimToken(claimToken, attemptOnlineSwap: true)

        let offlineToken = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 1, secret: "relaunch-offline-1")]
        ))
        _ = try await store.claimToken(offlineToken, attemptOnlineSwap: false)

        // Simulate app restart by constructing a fresh CashuWalletStore from encrypted disk state.
        let reloaded = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
        #expect(reloaded.pendingSwaps.count == 3)
        #expect(Set(reloaded.pendingSwaps.compactMap(\.origin)) == Set([.claim, .onlineSplit, .reclaim]))
        #expect(reloaded.pendingSwaps.first { $0.origin == .onlineSplit }?.inputProofs.count == 2)
        #expect(reloaded.pendingSwaps.first { $0.origin == .claim }?.claimTransactionID != nil)
        #expect(reloaded.pendingSwaps.first { $0.origin == .reclaim }?.reclaimTransactionID == sentTxID)
        #expect(reloaded.proofs.first { $0.proof.secret == "relaunch-offline-1" }?.claimTransactionID != nil)

        mint.swapOverrideError = nil
        await reloaded.syncPendingWithMints()
        #expect(reloaded.pendingSwaps.isEmpty)
        #expect(reloaded.spendableBalance(unit: "sat") == 21) // 8 (split survivor) + 4 (reclaimed) + 8 (claim) + 1 (offline)
        #expect(reloaded.transactions.first { $0.tokenString == claimToken }?.state == .confirmed)
        #expect(reloaded.transactions.first { $0.tokenString == offlineToken }?.state == .confirmed)
        #expect(reloaded.transactions.first { $0.id == sentTxID }?.state == .failed)
        #expect(reloaded.transactions.contains { $0.direction == .reclaimed && $0.amount == 4 && $0.state == .confirmed })
    }

    @Test @MainActor func nonzeroFeePartialExternalSpendAndNUT09ReclaimRecordExactPostFeeBalances() async throws {
        let mint = try MockCashuMint()
        mint.inputFeePPK = 100 // 1 sat per 1-10 input proofs
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-fee-recovery")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Multi-proof online claim with partial external spend under 1 sat fee -> net 7 sat (1+2+4)
        let p4 = try mint.mintProof(amount: 4, secret: "fee-partial-spent-4")
        let p8 = try mint.mintProof(amount: 8, secret: "fee-partial-valid-8")
        let claimToken = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [p4, p8]
        ))
        mint.markSpentElsewhere(secret: p4.secret)
        mint.swapOverrideError = .httpError(502)
        _ = try await store.claimToken(claimToken, attemptOnlineSwap: true)

        mint.swapOverrideError = nil
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 7)

        // 2. Send 4 sat offline, reclaim with 1 sat fee -> mint commits 3 sat outputs and drops 502.
        _ = try await store.prepareSendToken(amount: 4, unit: "sat", allowOnlineSplit: false)
        let sentTxID = try #require(store.transactions.first { $0.direction == .sent }?.id)
        #expect(store.spendableBalance(unit: "sat") == 3)

        mint.dropNextSwapResponse = true
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
        }

        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 6) // 3 remaining + 3 reclaimed post-fee
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .failed)
        #expect(store.transactions.contains { $0.direction == .reclaimed && $0.amount == 3 && $0.state == .confirmed })
    }

    @Test @MainActor func invalidDLEQInNUT09RestorePreservesIntentUntilValidRestoreArrives() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-corrupt-restore-dleq")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let token8 = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 8, secret: "corrupt-dleq-8")]
        ))
        mint.dropNextSwapResponse = true
        _ = try await store.claimToken(token8, attemptOnlineSwap: true)
        #expect(store.pendingSwaps.count == 1)

        // Corrupt DLEQ in /v1/restore while inputs are .spent: recoverOutputsFromRestorePairs rejects it,
        // and non-empty restore stops before /v1/checkstate so the intent stays preserved (never dropped).
        mint.corruptRestoreDLEQ = true
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 0)
        #expect(store.transactions.first { $0.tokenString == token8 }?.state == .pendingOffline)

        // Once valid signatures arrive from /v1/restore, funds recover cleanly.
        mint.corruptRestoreDLEQ = false
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.transactions.first { $0.tokenString == token8 }?.state == .confirmed)
    }

    @Test @MainActor func concurrentLiveSwapDuringSuspendedCheckStatesPreventsRecoveryInterference() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-concurrent-reclaim-sync")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 8)]
            )),
            attemptOnlineSwap: true
        )
        _ = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        let sentTxID = try #require(store.transactions.first { $0.direction == .sent }?.id)

        // Create an unresolved .reclaim intent via 502 (did not execute at mint).
        mint.swapOverrideError = .httpError(502)
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
        }
        #expect(store.pendingSwaps.count == 1)
        mint.swapOverrideError = nil

        let checkStatesGate = CashuAsyncGate()
        let fetchKeysetsGate = CashuAsyncGate()
        mint.onCheckStates = { await checkStatesGate.wait() }
        mint.onFetchKeysets = { await fetchKeysetsGate.wait() }

        let syncTask = Task { @MainActor in
            await store.syncPendingWithMints()
        }
        await checkStatesGate.waitUntilWaiting()

        // Launch a live reclaim on the same inputs while recoverPendingSwaps is suspended in checkStates.
        let reclaimTask = Task { @MainActor in
            try await store.reclaimSentTransaction(id: sentTxID)
        }
        await fetchKeysetsGate.waitUntilWaiting()

        // Resume sync while live reclaim holds reservedProofIDs: recovery must yield via isIntentActive.
        await checkStatesGate.open()
        await syncTask.value
        #expect(store.pendingSwaps.count == 1)

        // Let live reclaim complete, then sync again: stale intent clears without flipping .failed tx to .confirmed.
        mint.onCheckStates = nil
        mint.onFetchKeysets = nil
        await fetchKeysetsGate.open()
        let reclaimed = try await reclaimTask.value
        #expect(reclaimed == 8)
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .failed)

        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .failed)
    }

    @Test @MainActor func step2ConcurrentReclaimRaceDoesNotPrematurelyConfirmSentTransaction() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-step2-reclaim-race")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 8)]
            )),
            attemptOnlineSwap: true
        )
        _ = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        let sentTxID = try #require(store.transactions.first { $0.direction == .sent }?.id)

        // Suspend Step 2 inside checkStates, then execute a concurrent reclaim that commits at the mint
        // and drops its HTTP response with 502 (leaving an unresolved .reclaim intent in pendingSwaps).
        let checkStatesGate = CashuAsyncGate()
        mint.onCheckStates = { await checkStatesGate.wait() }

        let syncTask = Task { @MainActor in
            await store.syncPendingWithMints()
        }
        await checkStatesGate.waitUntilWaiting()

        mint.dropNextSwapResponse = true
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
        }
        #expect(store.pendingSwaps.count == 1)

        // Resume Step 2: checkStates now observes the input as .spent (spent by our reclaim),
        // but Step 2 MUST re-check pendingSwapInputIDs so the proof stays .pendingSend and sentTxID stays .pendingRecipient.
        mint.onCheckStates = nil
        await checkStatesGate.open()
        await syncTask.value
        #expect(store.proofs.contains { $0.sentTokenID == sentTxID && $0.status == .pendingSend })
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .pendingRecipient)

        // Next sync recovers the reclaimed 8 sat via NUT-09, marks sentTxID .failed, and records .reclaimed.
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .failed)
        #expect(store.transactions.contains { $0.direction == .reclaimed && $0.amount == 8 && $0.state == .confirmed })
    }

    @Test @MainActor func overlappingReclaimIntentsPreservePendingRecipientUntilCommittedIntentRestores() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-overlapping-reclaims")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 4), try mint.mintProof(amount: 8)]
            )),
            attemptOnlineSwap: true
        )
        _ = try await store.prepareSendToken(amount: 12, unit: "sat", allowOnlineSplit: false)
        let sentTxID = try #require(store.transactions.first { $0.direction == .sent }?.id)

        // 1st reclaim fails with 502 before committing -> uncommitted intent1 persisted.
        mint.swapOverrideError = .httpError(502)
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
        }

        // 2nd reclaim commits at the mint and drops response with 502 -> committed intent2 persisted.
        mint.swapOverrideError = nil
        mint.dropNextSwapResponse = true
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
        }
        #expect(store.pendingSwaps.count == 2)

        // Sync #1 with partial NUT-09 restore (1 of 2 outputs for intent2):
        // Step 0 clears intent1 (uncommitted) while intent2 remains pending.
        // intent1 MUST NOT prematurely flip sentTxID to .confirmed while intent2 is still pending.
        mint.restorePairLimit = 1
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.count == 1)
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .pendingRecipient)

        // Sync #2 with full NUT-09 restore recovers all 12 sat, marks sentTxID .failed, and records .reclaimed.
        mint.restorePairLimit = nil
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 12)
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .failed)
        #expect(store.transactions.contains { $0.direction == .reclaimed && $0.amount == 12 && $0.state == .confirmed })
    }

    @Test @MainActor func orderDependentPartialClaimSettlementMarksCreditedTransactionConfirmed() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-order-partial-claim")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let validP8 = try mint.mintProof(amount: 8, secret: "order-valid-8")
        let validP4 = try mint.mintProof(amount: 4, secret: "order-forged-4")
        // Keep valid secret (so NUT-07 checkStates reports .unspent) but corrupt signature C so /v1/swap rejects it.
        let forgedC = String(repeating: "02", count: 1) + String(repeating: "aa", count: 32)
        let forgedP4 = CashuProof(id: validP4.id, amount: validP4.amount, secret: validP4.secret, C: forgedC, dleq: nil)
        let token12 = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [validP8, forgedP4]
        ))

        _ = try await store.claimToken(token12, attemptOnlineSwap: false)
        #expect(store.transactions.first { $0.tokenString == token12 }?.state == .pendingOffline)

        // Batch swap fails definitively -> individual fallback swaps validP8 FIRST (credits 8 sat),
        // then rejects forgedP4 SECOND. Transaction MUST end .confirmed (not overwritten to .failed).
        await store.syncPendingWithMints()
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.pendingClaimBalancesByUnit["sat"] == nil)
        #expect(store.transactions.first { $0.tokenString == token12 }?.state == .confirmed)
    }

    @Test @MainActor func nonEmptyFailedNUT09RestoreNeverCallsCheckStatesOrDropsIntent() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-nonempty-restore-no-checkstate")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Committed 7 sat claim (outputs 1+2+4 = 3 drafts) with dropped 502 response.
        let token7 = try CashuProtocol.encodeV4Token(CashuToken(
            mintURL: mintURL,
            unit: "sat",
            memo: nil,
            proofs: [try mint.mintProof(amount: 1), try mint.mintProof(amount: 2), try mint.mintProof(amount: 4)]
        ))
        mint.dropNextSwapResponse = true
        _ = try await store.claimToken(token7, attemptOnlineSwap: true)
        #expect(store.pendingSwaps.count == 1)

        // Simulate lagging/inconsistent checkStates reporting .unspent while /v1/restore returns partial pairs,
        // then corrupt DLEQ pairs: recoverPendingSwaps MUST NOT call checkStates or drop the intent.
        mint.forceCheckStatesUnspent = true
        mint.restorePairLimit = 1
        let checkStatesBefore = mint.checkStatesCallCount
        await store.syncPendingWithMints()
        #expect(mint.checkStatesCallCount == checkStatesBefore)
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 0)

        mint.restorePairLimit = nil
        mint.corruptRestoreDLEQ = true
        await store.syncPendingWithMints()
        #expect(mint.checkStatesCallCount == checkStatesBefore)
        #expect(store.pendingSwaps.count == 1)
        #expect(store.spendableBalance(unit: "sat") == 0)

        // Once valid full NUT-09 signatures arrive, all 7 sat recover cleanly.
        mint.corruptRestoreDLEQ = false
        mint.forceCheckStatesUnspent = false
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 7)
        #expect(store.transactions.first { $0.tokenString == token7 }?.state == .confirmed)
    }

    @Test @MainActor func staleCheckStatesAfterConcurrentReclaimNeverResurrectsPendingClaimOrFailsLegacyClaim() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let keychain = PreviewKeychainManager()
        let (store, fileStore, tempDir) = makeIsolatedWalletStore(
            mint: mint,
            keychain: keychain,
            directoryName: "cashu-stale-checkstates-reclaim"
        )
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Part A: Reverse concurrent ordering — recoverPendingSwaps receives stale .unspent from checkStates
        // after a concurrent reclaimSentTransaction already completed and released reservedProofIDs.
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 8)]
            )),
            attemptOnlineSwap: true
        )
        _ = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        let sentTxID = try #require(store.transactions.first { $0.direction == .sent }?.id)

        mint.swapOverrideError = .httpError(502)
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTxID)
        }
        mint.swapOverrideError = nil

        let checkStatesGate = CashuAsyncGate()
        mint.forceCheckStatesUnspent = true
        mint.onCheckStates = { await checkStatesGate.wait() }

        let syncTask = Task { @MainActor in
            await store.syncPendingWithMints()
        }
        await checkStatesGate.waitUntilWaiting()

        // Concurrent reclaim completes BEFORE checkStates resumes, spending the input and releasing reservedProofIDs.
        let reclaimed = try await store.reclaimSentTransaction(id: sentTxID)
        #expect(reclaimed == 8)
        #expect(store.spendableBalance(unit: "sat") == 8)

        mint.onCheckStates = nil
        await checkStatesGate.open()
        await syncTask.value

        // Stale .unspent MUST NOT resurrect the reclaimed input as a phantom .pendingClaim proof!
        mint.forceCheckStatesUnspent = false
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.pendingClaimBalancesByUnit["sat"] == nil)
        #expect(!store.proofs.contains { $0.status == .pendingClaim })
        #expect(store.transactions.first { $0.id == sentTxID }?.state == .failed)

        // Part B: Legacy snapshot with origin == nil reclaim intent + legacy .pendingOffline claim.
        // Retrying reclaimSentTransaction must mark the legacy sent proof .spent so the stale legacy reclaim intent
        // does not misclassify as a legacy claim, block confirmation, or later overwrite the credited claim to .failed.
        let legacySendProof = try mint.mintProof(amount: 8, secret: "legacy-reclaim-send-8")
        let legacyClaimProof = try mint.mintProof(amount: 4, secret: "legacy-offline-claim-4")
        let legacyReclaimDraft = try CashuProtocol.blindMessage(amount: 8, keysetID: mint.keysetID)
        let legacyJSON: [String: Any] = [
            "version": 1,
            "proofs": [
                [
                    "mintURL": mintURL,
                    "unit": "sat",
                    "proof": [
                        "id": legacySendProof.id,
                        "amount": legacySendProof.amount,
                        "secret": legacySendProof.secret,
                        "C": legacySendProof.C
                    ],
                    "status": "pendingSend",
                    "dleqVerifiedOffline": true,
                    "addedAt": 0,
                    "sentTokenID": "legacy-send-tx"
                ],
                [
                    "mintURL": mintURL,
                    "unit": "sat",
                    "proof": [
                        "id": legacyClaimProof.id,
                        "amount": legacyClaimProof.amount,
                        "secret": legacyClaimProof.secret,
                        "C": legacyClaimProof.C
                    ],
                    "status": "pendingClaim",
                    "dleqVerifiedOffline": false,
                    "addedAt": 0
                ]
            ],
            "cachedKeysets": [:],
            "cachedKeysetFees": [:],
            "transactions": [
                [
                    "id": "legacy-send-tx",
                    "direction": "sent",
                    "amount": 8,
                    "unit": "sat",
                    "mintURL": mintURL,
                    "timestamp": 0,
                    "state": "pendingRecipient"
                ],
                [
                    "id": "legacy-claim-tx",
                    "direction": "received",
                    "amount": 4,
                    "unit": "sat",
                    "mintURL": mintURL,
                    "timestamp": 0,
                    "state": "pendingOffline"
                ]
            ],
            "pendingSwaps": [[
                "id": "legacy-reclaim-intent",
                "mintURL": mintURL,
                "unit": "sat",
                "keysetID": mint.keysetID,
                "inputProofs": [[
                    "id": legacySendProof.id,
                    "amount": legacySendProof.amount,
                    "secret": legacySendProof.secret,
                    "C": legacySendProof.C
                ]],
                "drafts": [[
                    "amount": 8,
                    "keysetID": mint.keysetID,
                    "secret": legacyReclaimDraft.secret,
                    "blindingFactorHex": legacyReclaimDraft.blindingFactor.hexEncodedString(),
                    "blindedMessageB_": legacyReclaimDraft.message.B_
                ]],
                "createdAt": 0
            ]],
            "claimedInputProofIDs": []
        ]
        let legacyKey = SymmetricKey(size: .bits256)
        _ = keychain.saveIdentityKey(legacyKey.withUnsafeBytes { Data($0) }, forKey: CashuWalletStore.keyAccount)
        let sealedLegacy = try ChaChaPoly.seal(JSONSerialization.data(withJSONObject: legacyJSON), using: legacyKey)
        try fileStore.writeRaw(sealedLegacy.combined)

        let legacyStore = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: mint)
        let reclaimedLegacy = try await legacyStore.reclaimSentTransaction(id: "legacy-send-tx")
        #expect(reclaimedLegacy == 8)

        // Sync #1: /v1/restore transiently fails (stale legacy-reclaim-intent stays), while legacyClaimProof swaps.
        mint.restoreOverrideError = .httpError(502)
        await legacyStore.syncPendingWithMints()
        #expect(legacyStore.spendableBalance(unit: "sat") == 12)
        #expect(legacyStore.transactions.first { $0.id == "legacy-claim-tx" }?.state == .confirmed)

        // Sync #2: /v1/restore succeeds with [] -> stale legacy-reclaim-intent clears cleanly without corrupting history.
        mint.restoreOverrideError = nil
        await legacyStore.syncPendingWithMints()
        #expect(legacyStore.pendingSwaps.isEmpty)
        #expect(legacyStore.transactions.first { $0.id == "legacy-claim-tx" }?.state == .confirmed)
        #expect(legacyStore.transactions.first { $0.id == "legacy-send-tx" }?.state == .failed)
    }

    @Test @MainActor func nut09ReclaimRecoveryRepairsUpgradedConfirmedSentTxAndRecordsReclaimedWhenEvicted() async throws {
        let mint = try MockCashuMint()
        let mintURL = "https://mint.example.com"
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-reclaim-upgrade-evict")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Seed 12 sat (4 + 8)
        _ = try await store.claimToken(
            try CashuProtocol.encodeV4Token(CashuToken(
                mintURL: mintURL,
                unit: "sat",
                memo: nil,
                proofs: [try mint.mintProof(amount: 4), try mint.mintProof(amount: 8)]
            )),
            attemptOnlineSwap: true
        )

        // Part A: Committed reclaim intent whose original sent tx was already flipped to .confirmed on a pre-fix build.
        _ = try await store.prepareSendToken(amount: 4, unit: "sat", allowOnlineSplit: false)
        let sentTx4ID = try #require(store.transactions.first { $0.direction == .sent && $0.amount == 4 }?.id)
        mint.dropNextSwapResponse = true
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTx4ID)
        }
        // Simulate pre-fix Step 2 having prematurely marked sentTx4ID .confirmed before upgrade.
        if let idx = store.transactions.firstIndex(where: { $0.id == sentTx4ID }) {
            store.transactions[idx].state = .confirmed
        }

        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 12)
        #expect(store.transactions.first { $0.id == sentTx4ID }?.state == .failed)
        #expect(store.transactions.contains { $0.direction == .reclaimed && $0.amount == 4 && $0.state == .confirmed })

        // Part B: Committed reclaim intent whose original sent tx aged out (evicted from transactions).
        _ = try await store.prepareSendToken(amount: 8, unit: "sat", allowOnlineSplit: false)
        let sentTx8ID = try #require(store.transactions.first { $0.direction == .sent && $0.amount == 8 }?.id)
        mint.dropNextSwapResponse = true
        await #expect(throws: CashuMintError.httpError(502)) {
            _ = try await store.reclaimSentTransaction(id: sentTx8ID)
        }
        store.transactions.removeAll { $0.id == sentTx8ID }

        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 12)
        #expect(store.transactions.contains { $0.direction == .reclaimed && $0.amount == 8 && $0.state == .confirmed })
    }

    @Test @MainActor func wireLayerCashuMintClientRecoversPartialSpendAndDleqOmittedNUT09Restore() async throws {
        let mintURL = "https://mint.example.com"
        let keyset1 = "00ad268c4d1f5826"
        let keyset2 = "00be379d5e206937"
        let wireMint = try WireStubCashuMint(keysetIDs: [keyset1, keyset2], activeKeysetID: keyset1)
        let realClient = CashuMintClient(dependencies: CashuMintClient.Dependencies(
            isNetworkActivationAllowed: { true },
            isTorEnabled: { false },
            awaitTorReady: { true },
            performRequest: { request in
                try await wireMint.handle(request)
            }
        ))

        let keychain = PreviewKeychainManager()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-wire-layer-\(UUID().uuidString)")
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu-wire",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: realClient)

        // Part A: Multi-proof online claim over real CashuMintClient HTTP/JSON:
        // p4 spent elsewhere, /v1/swap returns HTTP 502 with JSON `detail` (must stay ambiguous, NOT .mintRejected).
        let p4 = try await wireMint.mintProof(amount: 4, secret: "wire-spent-4", keysetID: keyset1)
        let p8 = try await wireMint.mintProof(amount: 8, secret: "wire-valid-8", keysetID: keyset1)
        let token12 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p4, p8]))
        await wireMint.markSpent(secret: p4.secret)
        await wireMint.setSwapFailureMode(.fail502BeforeCommit)

        _ = try await store.claimToken(token12, attemptOnlineSwap: true)
        #expect(store.pendingSwaps.count == 1)
        #expect(store.transactions.first { $0.tokenString == token12 }?.state == .pendingOffline)

        // Sync hits real /v1/restore (empty) + real /v1/checkstate (uppercase Y + "witness": null) + real /v1/swap.
        await wireMint.setSwapFailureMode(.none)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 8)
        #expect(store.transactions.first { $0.tokenString == token12 }?.state == .confirmed)

        // Part B: Committed swap on keyset1 drops HTTP 502; mint rotates active keyset to keyset2;
        // cold reload with cleared key cache recovers via real /v1/restore (omitting optional `dleq`) + /v1/keys/keyset1.
        let p4b = try await wireMint.mintProof(amount: 4, secret: "wire-restore-nodleq-4", keysetID: keyset1)
        let token4 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [p4b]))
        await wireMint.setSwapFailureMode(.commitThenDrop502)
        _ = try await store.claimToken(token4, attemptOnlineSwap: true)
        #expect(store.pendingSwaps.count == 1)
        #expect(store.pendingSwaps.first?.keysetID == keyset1)

        await wireMint.setSwapFailureMode(.none)
        await wireMint.rotateActiveKeyset(to: keyset2)
        store.cachedKeysets.removeAll()
        store.persistToDisk()

        let reloaded = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: realClient)
        await reloaded.syncPendingWithMints()
        #expect(reloaded.pendingSwaps.isEmpty)
        #expect(reloaded.spendableBalance(unit: "sat") == 12)
        #expect(reloaded.transactions.first { $0.tokenString == token4 }?.state == .confirmed)
    }

    @Test @MainActor func wireLayerDuplicateCheckStateRowsKeepRecoveryClaimAndSendLocked() async throws {
        let mintURL = "https://mint.example.com"
        let keyset1 = "00ad268c4d1f5826"
        let wireMint = try WireStubCashuMint(keysetIDs: [keyset1], activeKeysetID: keyset1)
        let realClient = CashuMintClient(dependencies: CashuMintClient.Dependencies(
            isNetworkActivationAllowed: { true },
            isTorEnabled: { false },
            awaitTorReady: { true },
            performRequest: { request in
                try await wireMint.handle(request)
            }
        ))

        let keychain = PreviewKeychainManager()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cashu-wire-dup-checkstate-\(UUID().uuidString)")
        let fileStore = AppSupportFileStore(
            fileURL: tempDir.appendingPathComponent("wallet.sealed"),
            subdirectory: "cashu-wire-dup",
            fileName: "wallet.sealed",
            protection: .untilFirstUserAuthentication
        )
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CashuWalletStore(keychain: keychain, fileStore: fileStore, mintClient: realClient)

        // 1. Step 0 (recoverPendingSwaps): empty /v1/restore + mixed-case [PENDING, SPENT] and
        //    [UNSPENT, SPENT] rows must keep the PendingSwapIntent locked (no .spent or claimedInputProofIDs).
        let pStep0 = try await wireMint.mintProof(amount: 4, secret: "wire-dup-step0-4", keysetID: keyset1)
        let step0PID = "\(mintURL)|\(pStep0.id)|\(pStep0.secret)"
        let tokenStep0 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [pStep0]))
        await wireMint.setSwapFailureMode(.fail502BeforeCommit)
        _ = try await store.claimToken(tokenStep0, attemptOnlineSwap: true)
        #expect(store.pendingSwaps.count == 1)
        await wireMint.setSwapFailureMode(.none)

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

        // Once the mint clears conflict back to UNSPENT, Step 0 + Step 1 settle the 4 sat.
        try await wireMint.setCheckStateRows(forSecret: pStep0.secret, rows: nil)
        await store.syncPendingWithMints()
        #expect(store.pendingSwaps.isEmpty)
        #expect(store.spendableBalance(unit: "sat") == 4)
        #expect(store.transactions.first { $0.tokenString == tokenStep0 }?.state == .confirmed)

        // 2. Step 1 (.pendingClaim pre-check): conflicting [PENDING, SPENT] keeps pClaimLocked in
        //    .pendingClaim while healthy sibling pClaimGood in the same batch settles.
        let pClaimLocked = try await wireMint.mintProof(amount: 4, secret: "wire-dup-claim-locked-4", keysetID: keyset1)
        let pClaimGood = try await wireMint.mintProof(amount: 8, secret: "wire-dup-claim-good-8", keysetID: keyset1)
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
        let (store, _, tempDir) = makeIsolatedWalletStore(mint: mint, directoryName: "cashu-mock-mixed-conflict")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Step 0: mixed-case dictionary [lower: .spent, upper: .pending] keeps intent intact.
        let pStep0 = try mint.mintProof(amount: 4, secret: "mock-conflict-step0-4")
        let tokStep0 = try CashuProtocol.encodeV4Token(CashuToken(mintURL: mintURL, unit: "sat", memo: nil, proofs: [pStep0]))
        mint.swapOverrideError = .httpError(502)
        _ = try await store.claimToken(tokStep0, attemptOnlineSwap: true)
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
}

private actor WireStubCashuMint {
    enum SwapFailureMode {
        case none
        case fail502BeforeCommit
        case commitThenDrop502
    }

    private let keysetIDs: [String]
    private var activeKeysetID: String
    private var swapFailureMode: SwapFailureMode = .none
    private var privKeysByKeyset: [String: [Int: Data]] = [:]
    private var pubKeysByKeyset: [String: [Int: String]] = [:]
    private var spentSecrets: Set<String> = []
    private var overrideCheckStateRowsByY: [String: [(y: String, state: String)]] = [:]
    private var issuedRestorePairsByB: [String: (output: [String: Any], signatureNoDLEQ: [String: Any])] = [:]

    init(keysetIDs: [String], activeKeysetID: String) throws {
        self.keysetIDs = keysetIDs
        self.activeKeysetID = activeKeysetID
        for ks in keysetIDs {
            var privs: [Int: Data] = [:]
            var pubs: [Int: String] = [:]
            for amt in [1, 2, 4, 8, 16] {
                let key = try BitSecp256k1.SchnorrPrivateKey()
                let pub = try BitSecp256k1.publicKeyFromPrivateKey(key.dataRepresentation)
                privs[amt] = key.dataRepresentation
                pubs[amt] = pub.hexEncodedString()
            }
            privKeysByKeyset[ks] = privs
            pubKeysByKeyset[ks] = pubs
        }
    }

    func markSpent(secret: String) {
        spentSecrets.insert(secret)
    }

    func setCheckStateRows(forSecret secret: String, rows: [(y: String, state: String)]?) throws {
        let yHex = try CashuProtocol.secretPointY(for: secret).hexEncodedString().lowercased()
        overrideCheckStateRowsByY[yHex] = rows
    }

    func setSwapFailureMode(_ mode: SwapFailureMode) {
        swapFailureMode = mode
    }

    func rotateActiveKeyset(to keysetID: String) {
        activeKeysetID = keysetID
    }

    func mintProof(amount: Int, secret: String, keysetID: String) throws -> CashuProof {
        let mintPriv = try #require(privKeysByKeyset[keysetID]?[amount])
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
        let path = url.path
        if path == "/v1/keysets" {
            let payload: [String: Any] = [
                "keysets": keysetIDs.map { ks in
                    ["id": ks, "unit": "sat", "active": ks == activeKeysetID, "input_fee_ppk": 0]
                }
            ]
            return try jsonResponse(url: url, status: 200, object: payload)
        }
        if path.hasPrefix("/v1/keys/") {
            let ks = String(path.dropFirst("/v1/keys/".count))
            let pubs = try #require(pubKeysByKeyset[ks])
            let stringKeys = Dictionary(uniqueKeysWithValues: pubs.map { (String($0.key), $0.value) })
            let payload: [String: Any] = ["keysets": [["id": ks, "unit": "sat", "keys": stringKeys]]]
            return try jsonResponse(url: url, status: 200, object: payload)
        }
        if path == "/v1/swap" {
            return try handleSwap(url: url, body: try #require(request.httpBody))
        }
        if path == "/v1/checkstate" {
            return try handleCheckState(url: url, body: try #require(request.httpBody))
        }
        if path == "/v1/restore" {
            return try handleRestore(url: url, body: try #require(request.httpBody))
        }
        return try jsonResponse(url: url, status: 404, object: ["detail": "not found"])
    }

    private func handleSwap(url: URL, body: Data) throws -> (Data, HTTPURLResponse) {
        if swapFailureMode == .fail502BeforeCommit {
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
            let priv = try #require(privKeysByKeyset[ks]?[amount])
            let bPrime = try #require(Data(hexString: bHex))
            let cPrime = try CashuProtocol.signBlindedMessage(B_: bPrime, mintPrivateKey: priv)
            let dleq = try CashuProtocol.createDLEQProof(B_: bPrime, C_: cPrime, mintPrivateKey: priv)
            let sigNoDLEQ: [String: Any] = ["amount": amount, "id": ks, "C_": cPrime.hexEncodedString()]
            let sigWithDLEQ: [String: Any] = [
                "amount": amount,
                "id": ks,
                "C_": cPrime.hexEncodedString(),
                "dleq": ["e": dleq.e, "s": dleq.s]
            ]
            issuedRestorePairsByB[bHex.lowercased()] = (out, sigNoDLEQ)
            sigObjects.append(sigWithDLEQ)
        }
        if swapFailureMode == .commitThenDrop502 {
            swapFailureMode = .none
            return try jsonResponse(url: url, status: 502, object: ["detail": "gateway reset"])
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
                    states.append([
                        "Y": row.y,
                        "state": row.state,
                        "witness": NSNull()
                    ])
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

    private func handleRestore(url: URL, body: Data) throws -> (Data, HTTPURLResponse) {
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let outputs = try #require(json["outputs"] as? [[String: Any]])
        var matchedOutputs: [[String: Any]] = []
        var matchedSigs: [[String: Any]] = []
        for out in outputs {
            if let bHex = out["B_"] as? String,
               let pair = issuedRestorePairsByB[bHex.lowercased()] {
                matchedOutputs.append(pair.output)
                matchedSigs.append(pair.signatureNoDLEQ)
            }
        }
        return try jsonResponse(url: url, status: 200, object: ["outputs": matchedOutputs, "signatures": matchedSigs])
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
        let obs = observers
        observers.removeAll()
        for o in obs { o.resume() }
    }
}
