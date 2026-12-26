//
// CashuWalletStorageTests.swift
// bitchatTests
//
// The wallet's own rules that need no mint: its mint list, its recovery
// phrase and where it is kept, what a panic wipe leaves, and what it never
// touches.
// This is free and unencumbered software released into the public domain.
//

import Cdk
import Foundation
import Testing
@testable import bitchat

struct CashuWalletStorageTests {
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

    private static let point = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"

    private func syntheticProof(_ secret: String, amount: UInt64 = 8) -> Proof {
        Proof(amount: Amount(value: amount), secret: secret, c: Self.point, keysetId: "0000000000000000", witness: nil, dleq: nil, p2pkE: nil)
    }

    private func add(_ proof: Proof, to db: WalletDatabase, mint: String = mint) async throws {
        try await db.updateProofs(added: [ProofInfo(proof: proof, y: PublicKey(hex: proofY(proof: proof)), mintUrl: MintUrl(url: mint), state: .unspent,
            spendingCondition: nil, unit: .sat, usedByOperation: nil, createdByOperation: nil)], removedYs: [])
    }

    private func syntheticToken(_ secret: String, mint: String = other) throws -> String {
        try CashuProtocol.encodeV4Token(CashuToken(mintURL: mint, unit: "sat", memo: nil,
                                                   proofs: [CashuProof(id: "0000000000000000", amount: 8, secret: secret, C: Self.point)]))
    }

    @Test func aNewWalletHasNoMintUntilOneIsAdded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wallet = CashuWallet(keychain: MockKeychain(), directory: directory)
        #expect(await wallet.mints().isEmpty)
        await #expect(throws: CashuPaymentError.self) { try await wallet.fundingInvoice(amount: 1) }
        // The only mint can go again once it holds nothing.
        try await wallet.useMint(Self.other)
        try await wallet.removeMint(Self.other)
        #expect(await wallet.mints().isEmpty)
    }

    @Test func theWalletKeepsAListOfMintsEachWithItsOwnBalance() async throws {
        let (wallet, _, directory) = try temporaryWallet()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(await wallet.mints() == [Self.mint])
        // Adding a mint needs its answer: one that is not https stays out.
        await #expect(throws: CashuPaymentError.self) { try await wallet.addMint("http://plain.example") }
        try await wallet.useMint(Self.other + "/")
        #expect(await wallet.mints() == [Self.other, Self.mint])
        // Each mint has its own database; the balance is the sum, listed per mint.
        let otherDB = try createWalletDb(backend: .sqlite(path: directory.appendingPathComponent("wallet-other.example.sqlite").path))
        try await add(syntheticProof("synthetic-other", amount: 4), to: otherDB, mint: Self.other)
        let summary = try await wallet.summary()
        #expect(summary.balance == 4 && summary.mints == [.init(url: Self.other, balance: 4), .init(url: Self.mint, balance: 0)])
        // A mint that holds ecash cannot be dropped; an empty one can.
        await #expect(throws: CashuPaymentError.self) { try await wallet.removeMint(Self.other) }
        try await wallet.removeMint(Self.mint)
        #expect(await wallet.mints() == [Self.other])
        await #expect(throws: CashuPaymentError.self) { try await wallet.removeMint(Self.other) }
    }

    @Test func aTokenIsReadBeforeItIsClaimedAndAnUnknownMintIsNotAddedSilently() async throws {
        let (wallet, _, directory) = try temporaryWallet()
        defer { try? FileManager.default.removeItem(at: directory) }
        let token = try syntheticToken("synthetic-token")
        #expect(CashuWallet.tokenMint("cashu:" + token) == Self.other)
        #expect(CashuWallet.tokenMint("not a token") == nil)
        let terms = try #require(CashuWallet.tokenTerms(token))
        #expect(terms.mint == Self.other && terms.sat && terms.amount == 8)
        #expect(CashuWallet.tokenTerms("not a token") == nil)
        await #expect(throws: CashuUnknownMint.self) { try await wallet.receiveToken(token) }
        await #expect(throws: CashuPaymentError.self) { try await wallet.receiveToken("not a token") }
    }

    @Test func aTokenThatCannotBeTakenBackNowWaitsForTheNextSync() async throws {
        let (wallet, _, directory) = try temporaryWallet()
        defer { try? FileManager.default.removeItem(at: directory) }
        // The debug switch that plays an unreachable mint keeps this off the network.
        UserDefaults.standard.set(true, forKey: "cashu.debugOffline")
        defer { UserDefaults.standard.removeObject(forKey: "cashu.debugOffline") }
        try await wallet.useMint(Self.other)
        let token = try syntheticToken("synthetic-out")
        let waiting = directory.appendingPathComponent("takeback.json")
        #expect(await wallet.takeBack(token) == false)
        #expect(await wallet.takeBack(token) == false)
        #expect(try JSONDecoder().decode([String].self, from: Data(contentsOf: waiting)) == [token])
        // Still out of reach: it keeps waiting.
        await wallet.retryTakeBacks()
        #expect(try JSONDecoder().decode([String].self, from: Data(contentsOf: waiting)) == [token])
    }

    @Test func theWalletLivesUnderItsRecoveryPhraseAndLeavesTheOtherSeedAlone() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // The one seed of a wallet from before the recovery phrase becomes the phrase.
        let keychain = MockKeychain()
        let legacy = try generateMnemonic()
        keychain.save(key: "cashu.mnemonic", data: Data(legacy.utf8), service: "chat.bitchat.cashu", accessible: nil)
        // What a test build with offline sending left behind: a second seed, its store and its marker.
        let device = Data("synthetic device seed".utf8)
        keychain.save(key: "device", data: device, service: "chat.bitchat.cashu.seed", accessible: nil)
        let marker = directory.appendingPathComponent("offline"), store = directory.appendingPathComponent("offline-other.example.sqlite")
        FileManager.default.createFile(atPath: marker.path, contents: nil)
        FileManager.default.createFile(atPath: store.path, contents: Data("synthetic".utf8))

        let wallet = CashuWallet(keychain: keychain, directory: directory)
        try await wallet.useMint(Self.other)
        #expect(try await wallet.recoveryPhrase().joined(separator: " ") == legacy)
        #expect(keychain.load(key: "phrase", service: "chat.bitchat.cashu.seed").flatMap { String(bytes: $0, encoding: .utf8) } == legacy)
        // The ecash is where the phrase-mode wallet kept it.
        let db = try createWalletDb(backend: .sqlite(path: directory.appendingPathComponent("wallet-other.example.sqlite").path))
        try await add(syntheticProof("synthetic-phrase"), to: db, mint: Self.other)
        #expect(try await wallet.summary().balance == 8)
        // Not a phrase, or another wallet's phrase while this one holds ecash: refused.
        await #expect(throws: CashuPaymentError.self) { try await wallet.restore(phrase: "not a phrase") }
        await #expect(throws: CashuPaymentError.self) { try await wallet.restore(phrase: try generateMnemonic()) }

        await wallet.scrub()
        #expect(keychain.load(key: "device", service: "chat.bitchat.cashu.seed") == device)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        #expect(try Data(contentsOf: store) == Data("synthetic".utf8))
        #expect(await wallet.mints() == [Self.other])
        #expect(try await wallet.summary().balance == 8)
    }

    @Test func aPanicKeepsTheEcashAndRemovesTheHistory() async throws {
        let (wallet, _, directory) = try temporaryWallet()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await wallet.useMint(Self.other)
        try await wallet.useMint("https://unused.example")
        let db = try createWalletDb(backend: .sqlite(path: directory.appendingPathComponent("wallet-other.example.sqlite").path))
        try await add(syntheticProof("synthetic-kept"), to: db, mint: Self.other)
        let line = CashuWallet.Entry(id: "one", time: Date(), kind: "claimed", amount: 8, peer: "synthetic")
        try await db.kvWrite(primaryNamespace: "bitchat", secondaryNamespace: "history", key: "0000000000001-one", value: JSONEncoder().encode(line))
        #expect(await wallet.history().map(\.peer) == ["synthetic"])

        await MainActor.run { wallet.wipeForPanic() }
        #expect(FileManager.default.fileExists(atPath: wallet.scrubMarker.path))
        await wallet.scrub()
        #expect(!FileManager.default.fileExists(atPath: wallet.scrubMarker.path))
        #expect(try await wallet.summary().balance == 8)
        #expect(await wallet.history().isEmpty)
        // A mint that holds nothing is forgotten; the one with ecash stays.
        #expect(await wallet.mints() == [Self.other])
    }

    @Test func pastedTextLosesLineBreaksAndLinkPrefixes() {
        #expect(walletPasted(" cashuBabc\n def \n") == "cashuBabcdef")
        #expect(walletPasted("cashu:cashuBabc") == "cashuBabc")
        #expect(walletPasted("LIGHTNING:LNBC10N1ABC") == "LNBC10N1ABC")
        #expect(walletPasted("lightning://lnbc10n1abc") == "lnbc10n1abc")
        #expect(walletPasted("https://mint.example/path") == "https://mint.example/path")
    }
}
