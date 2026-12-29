//
// CashuOfflinePaymentTests.swift
// bitchatTests
//
// The wallet's own rules: denomination sets, exact selection, sending that
// deletes, receiving that counts only on evidence, and which mint is used.
// This is free and unencumbered software released into the public domain.
//

import Cdk
import Foundation
import Testing
@testable import bitchat

struct CashuOfflinePaymentTests {
    private static let mint = "https://mint.example"
    private static let other = "https://other.example"

    /// A wallet in a fresh directory that lists `mint`, and the database it will open for it.
    private func temporaryWallet(mint: String = mint) throws -> (wallet: CashuWallet, db: WalletDatabase, directory: URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([mint]).write(to: directory.appendingPathComponent("mints.json"))
        let host = try #require(URL(string: mint)?.host)
        let db = try createWalletDb(backend: .sqlite(path: directory.appendingPathComponent("wallet-\(host).sqlite").path))
        return (CashuWallet(keychain: MockKeychain(), directory: directory), db, directory)
    }

    private func syntheticProof(_ secret: String, amount: UInt64 = 8) -> Proof {
        let one = String(repeating: "0", count: 63) + "1"
        return Proof(amount: Amount(value: amount), secret: secret, c: "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798",
                     keysetId: "0000000000000000", witness: nil, dleq: ProofDleq(e: one, s: one, r: one), p2pkE: nil)
    }

    private func add(_ proof: Proof, to db: WalletDatabase, mint: String = mint) async throws {
        try await db.updateProofs(added: [ProofInfo(proof: proof, y: PublicKey(hex: proofY(proof: proof)), mintUrl: MintUrl(url: mint), state: .unspent,
            spendingCondition: nil, unit: .sat, usedByOperation: nil, createdByOperation: nil)], removedYs: [])
    }

    @Test func sendingDeletesTheCoinsAndAFailedSealKeepsThem() async throws {
        let (wallet, db, directory) = try temporaryWallet()
        defer { try? FileManager.default.removeItem(at: directory) }
        let proof = syntheticProof("synthetic-send")
        try await add(proof, to: db)
        #expect(try await wallet.summary().balance == 8)

        // No evidence, no signature: nothing may be deleted.
        struct SealFailed: Error {}
        await #expect(throws: SealFailed.self) { try await wallet.send(amount: 8, accepted: [Self.mint]) { _, _ in throw SealFailed() } }
        #expect(try await wallet.summary().balance == 8)
        // A receiver that takes none of this wallet's mints is not paid.
        await #expect(throws: CashuPaymentError.self) { try await wallet.send(amount: 8, accepted: [Self.other]) { _, proofs in proofs } }

        // Once the message exists the coins are gone: no outbox, no second copy, no second payment.
        let message = try await wallet.send(amount: 8, accepted: [Self.other, Self.mint + "/"], peer: "synthetic") { mint, proofs in [mint] + proofs.map(\.secret) }
        #expect(message == [Self.mint, "synthetic-send"])
        #expect(try await wallet.summary().balance == 0)
        #expect(try await db.getProofsByYs(ys: [PublicKey(hex: proofY(proof: proof))]).isEmpty)
        await #expect(throws: CashuPaymentError.self) { try await wallet.send(amount: 8, accepted: [Self.mint]) { _, proofs in proofs } }
        let history = await wallet.history()
        #expect(history.map(\.kind) == ["sent"] && history.first?.amount == 8 && history.first?.peer == "synthetic" && history.first?.mint == Self.mint)

        // Two interleaved payments can take the next coin only once.
        try await add(syntheticProof("synthetic-concurrent"), to: db)
        let sent = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<2 { group.addTask { (try? await wallet.send(amount: 8, accepted: [Self.mint]) { _, proofs in proofs }) != nil } }
            var successes = 0
            for await success in group where success { successes += 1 }
            return successes
        }
        #expect(sent == 1)
    }

    @Test func receivedEcashIsKeptOnceAndCountsOnlyWithVerifiedEvidence() async throws {
        let (wallet, _, directory) = try temporaryWallet()
        defer { try? FileManager.default.removeItem(at: directory) }
        let mint = Self.mint
        let proofs = [CashuWallet.wire(syntheticProof("synthetic-received"))]
        #expect(await wallet.offlineMints().isEmpty)
        // Mint keys are not cached, so the mint signature cannot be checked: kept, never counted,
        // even with accepted evidence. The payer has already deleted it; the mint will decide.
        let first = try await wallet.accept(mint: mint, proofs: proofs, id: "one", sender: "synthetic", evidenceAccepted: true)
        #expect(first.amount == 8 && !first.attested && first.why != nil)
        let summary = try await wallet.summary()
        #expect(summary.unconfirmed == 8 && summary.pending == 0 && summary.balance == 0)
        #expect(summary.waiting.map(\.id) == ["one"] && summary.waiting.first?.wire == proofs)
        #expect(await wallet.headroom() == CashuWallet.maxOfflineAmount)
        #expect(await wallet.headroom(ceiling: 100) == 100)
        // The same secrets never get in twice, under the same or another payment id.
        await #expect(throws: CashuPaymentError.self) { try await wallet.accept(mint: mint, proofs: proofs, id: "one", sender: "synthetic", evidenceAccepted: false) }
        await #expect(throws: CashuPaymentError.self) { try await wallet.accept(mint: mint, proofs: proofs, id: "two", sender: "synthetic", evidenceAccepted: false) }
        // Ecash from a mint the wallet does not use, or that this request did not name, is refused.
        let stranger = [CashuWallet.wire(syntheticProof("synthetic-stranger"))]
        await #expect(throws: CashuPaymentError.self) { try await wallet.accept(mint: Self.other, proofs: stranger, id: "three", sender: "synthetic", evidenceAccepted: false) }
        await #expect(throws: CashuPaymentError.self) { try await wallet.accept(mint: mint, proofs: stranger, id: "three", sender: "synthetic", evidenceAccepted: false, asked: [Self.other]) }
        let bare = syntheticProof("synthetic-unsigned")
        let unsigned = CashuProof(id: bare.keysetId, amount: 8, secret: bare.secret, C: bare.c, dleq: nil)
        await #expect(throws: CashuPaymentError.self) { try await wallet.accept(mint: mint, proofs: [unsigned], id: "four", sender: "synthetic", evidenceAccepted: false) }
    }

    @Test func theWalletKeepsAListOfMintsAndPaysFromTheOneTheReceiverTakes() async throws {
        let (wallet, _, directory) = try temporaryWallet()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(await wallet.mints() == [Self.mint])
        // Adding a mint needs its answer: one that is not https, or does not answer, stays out.
        await #expect(throws: CashuPaymentError.self) { try await wallet.addMint("http://plain.example") }
        try await wallet.useMint(Self.other + "/")
        #expect(await wallet.mints() == [Self.other, Self.mint])
        // Each mint has its own database; the balance is the sum, listed per mint.
        let otherDB = try createWalletDb(backend: .sqlite(path: directory.appendingPathComponent("wallet-other.example.sqlite").path))
        try await add(syntheticProof("synthetic-other", amount: 4), to: otherDB, mint: Self.other)
        let summary = try await wallet.summary()
        #expect(summary.balance == 4 && summary.mints == [.init(url: Self.other, balance: 4), .init(url: Self.mint, balance: 0)])
        // The receiver names its mints in its order; the first one with the exact amount pays.
        let paidFrom = try await wallet.send(amount: 4, accepted: [Self.mint, Self.other]) { mint, _ in mint }
        #expect(paidFrom == Self.other)
        // A mint that holds ecash cannot be dropped; an empty one can, but never the last.
        try await add(syntheticProof("synthetic-kept", amount: 2), to: otherDB, mint: Self.other)
        await #expect(throws: CashuPaymentError.self) { try await wallet.removeMint(Self.other) }
        try await wallet.removeMint(Self.mint)
        #expect(await wallet.mints() == [Self.other])
        await #expect(throws: CashuPaymentError.self) { try await wallet.removeMint(Self.other) }
    }

    @Test func theWalletStartsUnderItsRecoveryPhraseAndOfflineSendingIsOptIn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // The one seed of a wallet from before the recovery phrase becomes the phrase.
        let keychain = MockKeychain()
        let legacy = try generateMnemonic()
        keychain.save(key: "cashu.mnemonic", data: Data(legacy.utf8), service: "chat.bitchat.cashu", accessible: nil)
        let wallet = CashuWallet(keychain: keychain, directory: directory)
        try await wallet.useMint(Self.other)
        #expect(!wallet.offlineSending)
        #expect(try await wallet.recoveryPhrase()?.joined(separator: " ") == legacy)
        let db = try createWalletDb(backend: .sqlite(path: directory.appendingPathComponent("wallet-other.example.sqlite").path))
        try await add(syntheticProof("synthetic-phrase"), to: db, mint: Self.other)
        #expect(try await wallet.summary().balance == 8)
        // Not a phrase, or another wallet's phrase while this one holds ecash: refused.
        await #expect(throws: CashuPaymentError.self) { try await wallet.restore(phrase: "not a phrase") }
        await #expect(throws: CashuPaymentError.self) { try await wallet.restore(phrase: try generateMnemonic()) }

        // The switch needs the mint of every coin: out of reach, nothing changes.
        await #expect(throws: CashuPaymentError.self) { try await wallet.setOfflineSending(true) }
        #expect(!wallet.offlineSending)
        #expect(try await wallet.summary().balance == 8)

        // A move that was interrupted (here: the switch without its swap). The ecash stays in the
        // store it is in and is not spent from there; it shows as on the move.
        FileManager.default.createFile(atPath: directory.appendingPathComponent("offline").path, contents: nil)
        #expect(wallet.offlineSending)
        let summary = try await wallet.summary()
        #expect(summary.balance == 0 && summary.moving == 8)
        #expect(try await wallet.recoveryPhrase() == nil)
        await #expect(throws: CashuPaymentError.self) { try await wallet.send(amount: 8, accepted: [Self.other]) { _, proofs in proofs } }
        await #expect(throws: CashuPaymentError.self) { try await wallet.restore(phrase: legacy) }
        await #expect(throws: CashuPaymentError.self) { try await wallet.removeMint(Self.other) }
        #expect(await wallet.sweep() == 0)
        await #expect(throws: CashuPaymentError.self) { try await wallet.setOfflineSending(false) }
        // The device seed is its own; the phrase is untouched.
        #expect(keychain.load(key: "device", service: "chat.bitchat.cashu.seed").flatMap { String(bytes: $0, encoding: .utf8) } != legacy)
        #expect(keychain.load(key: "phrase", service: "chat.bitchat.cashu.seed").flatMap { String(bytes: $0, encoding: .utf8) } == legacy)
    }

    @Test func aPanicKeepsTheEcashAndRemovesTheTracesOfItsUse() async throws {
        let (wallet, _, directory) = try temporaryWallet()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await wallet.useMint(Self.other)
        try await wallet.useMint("https://unused.example")
        let db = try createWalletDb(backend: .sqlite(path: directory.appendingPathComponent("wallet-other.example.sqlite").path))
        try await add(syntheticProof("synthetic-kept"), to: db, mint: Self.other)
        try await add(syntheticProof("synthetic-paid", amount: 4), to: db, mint: Self.other)
        _ = try await wallet.send(amount: 4, accepted: [Self.other], peer: "synthetic") { _, proofs in proofs }
        let received = [CashuWallet.wire(syntheticProof("synthetic-received"))]
        _ = try await wallet.accept(mint: Self.mint, proofs: received, id: "one", sender: "synthetic", evidenceAccepted: true)
        #expect(await wallet.history().count == 2)

        await MainActor.run { wallet.wipeForPanic() }
        #expect(FileManager.default.fileExists(atPath: wallet.scrubMarker.path))
        await wallet.scrub()
        #expect(!FileManager.default.fileExists(atPath: wallet.scrubMarker.path))
        let summary = try await wallet.summary()
        #expect(summary.balance == 8 && summary.unconfirmed == 8)
        #expect(summary.waiting.map(\.sender) == [""] && summary.waiting.first?.wire == received)
        #expect(await wallet.history().isEmpty)
        // A mint that holds nothing is forgotten; the ones with ecash stay.
        #expect(await wallet.mints() == [Self.other, Self.mint])
        // Ecash that was received once is still refused a second time.
        await #expect(throws: CashuPaymentError.self) { try await wallet.accept(mint: Self.mint, proofs: received, id: "two", sender: "synthetic", evidenceAccepted: false) }
    }

    @Test func splitTargetBuildsCompleteSets() {
        // Empty wallet, 2100 sat: two full 1…512 sets, mint splits the 54 left over.
        let target = CashuWallet.splitTarget(incoming: 2100, have: [:])
        #expect(target.sorted() == (CashuWallet.setAmounts + CashuWallet.setAmounts).sorted())
        // Below one set nothing is forced.
        #expect(CashuWallet.splitTarget(incoming: 500, have: [:]).isEmpty)
        // One set minus the 64 and the 1; receiving 100 restores both.
        var have = Dictionary(uniqueKeysWithValues: CashuWallet.setAmounts.map { ($0, 1) })
        have[64] = nil
        have[1] = nil
        #expect(CashuWallet.splitTarget(incoming: 100, have: have).sorted() == [1, 64])
        // Too little to complete the set: nothing is forced.
        #expect(CashuWallet.splitTarget(incoming: 40, have: have).isEmpty)
    }

    @Test func oneSetPaysEveryAmountExactly() {
        let amounts = CashuWallet.setAmounts
        for amount in 1...CashuWallet.maxOfflineAmount {
            let picked = CashuWallet.selectExact(amount: amount, from: amounts)
            #expect(picked?.reduce(0) { $0 + amounts[$1] } == amount)
            // The change the mint is asked for when the exact amount is not at hand.
            #expect(CashuWallet.parts(amount).reduce(0, +) == amount)
        }
        #expect(CashuWallet.parts(37) == [1, 4, 32])
        #expect(CashuWallet.selectExact(amount: 1024, from: amounts) == nil)
        #expect(CashuWallet.selectExact(amount: 3, from: [2, 2, 4]) == nil)
        #expect(CashuWallet.selectExact(amount: 12, from: [4, 4, 4, 8])?.count == 2)
    }
}
