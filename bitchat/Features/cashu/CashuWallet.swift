//
// CashuWallet.swift
// bitchat
//
// Multi-mint Cashu wallet on top of CDK (one database per mint). It makes and
// claims bearer tokens through the wallet library, and is shaped for offline
// payments (docs/cashu-attestation.md):
//  - proofs are kept in complete 1…512 denomination sets so exact amounts can
//    be paid without contacting the mint;
//  - sending deletes the proofs before the message leaves (no change, no
//    reclaim, no resend: a payment lost in transit is lost);
//  - offline-received ecash is verified locally (NUT-12 DLEQ) and held as
//    pending until it can be swapped at the mint.
// The ecash is kept under one of two seeds. By default it is the recovery
// phrase, which the user can write down and restore from. Offline sending is
// opt-in and moves the ecash under a seed that never leaves this device: ecash
// a payer can recreate from a phrase is not deleted by deleting it (NUT-XX).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Cdk
import CryptoKit
import Foundation
import Tor

struct CashuPaymentError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// Ecash from a mint this wallet does not hold yet. The user decides whether to add the mint.
struct CashuUnknownMint: LocalizedError {
    let mint: String
    var errorDescription: String? { "ecash from a mint this wallet doesn't use yet" }
}

actor CashuWallet {
    static let shared = CashuWallet(proxy: CashuTor.proxy)

    /// Which seed backs a store. `phrase`: the recovery phrase; the mint can restore its ecash.
    /// `device`: a seed that is never shown, exported or backed up, for offline sending.
    enum Purse: String { case phrase, device }

    /// One complete denomination set; its sum is the largest exact offline payment.
    static let setAmounts = (0...9).map { 1 << $0 }
    static let maxOfflineAmount = setAmounts.reduce(0, +)
    /// A payment request names at most this many mints, so answering one never probes more.
    static let maxRequestMints = 8

    struct MintBalance: Equatable, Identifiable {
        let url: String
        let balance: Int
        var id: String { url }
    }

    /// One line of the wallet's history. `kind`: topup, sent, received, token, claimed, paid, restored.
    struct Entry: Codable, Equatable, Identifiable {
        let id: String
        let time: Date
        let kind: String
        let amount: Int
        var mint = ""
        var peer: String?
        /// A bearer token this wallet made, so it can be shown again or taken back.
        var token: String?
    }

    struct LightningQuote: Equatable {
        let id: String
        let mint: String
        let amount: Int
        let fee: Int
    }

    /// Offline-received ecash waiting to be swapped at the mint.
    struct Pending: Codable, Equatable {
        let id: String
        var sender: String
        let amount: Int
        var proofs: [CashuProof]?
        /// How entries from before the mint list kept their proofs.
        var token: String?
        /// The mint refused it: already spent, or not its ecash.
        var doubleSpent = false
        /// Whether it arrived with accepted evidence. Absent on entries from before NUT-XX, which all did.
        var attested: Bool?

        var wire: [CashuProof] { proofs ?? (try? CashuProtocol.decodeTokens(from: token ?? ""))?.first?.proofs ?? [] }
        var counts: Bool { !doubleSpent && attested != false }
    }

    struct Summary: Equatable {
        var balance = 0
        /// Received with accepted evidence, waiting to be swapped.
        var pending = 0
        /// Received without it: counts only once the mint has swapped it.
        var unconfirmed = 0
        var doubleSpent: [Pending] = []
        var mints: [MintBalance] = []
        /// Received and not swapped yet.
        var waiting: [Pending] = []
        /// Still under the other seed after offline sending was switched: follows once its mint answers.
        var moving = 0
    }

    /// What one `settle` did: sats that landed in the balance, the payments swapped and the ones the mint refused.
    struct Settled {
        var amount = 0
        var ids: Set<String> = []
        var refused: Set<String> = []
    }

    private struct Opened {
        let wallet: Wallet
        let db: WalletDatabase
        let mint: String
        let purse: Purse
    }

    /// A keychain service the panic wipe does not list: the seeds stay with the ecash they back.
    private static let seedService = "chat.bitchat.cashu.seed"
    private static let kv = "bitchat"
    private static let historyLimit = 100

    private let keychain: KeychainManagerProtocol
    let directory: URL
    // Actors can reenter at database awaits; serialize the whole balance-changing operation.
    private var mutating = false
    private var mutationWaiters: [CheckedContinuation<Void, Never>] = []
    private var opened: [String: Opened] = [:]
    private var probes: [String: (at: TimeInterval, online: Bool)] = [:]
    /// The proxy the wallet library must use, nil for a direct connection. Tests keep to nil.
    private let proxy: @Sendable () throws -> String?
    private var routed: String?

    init(keychain: KeychainManagerProtocol = KeychainManager(), directory: URL? = nil,
         proxy: @escaping @Sendable () throws -> String? = { nil }) {
        self.proxy = proxy
        self.keychain = keychain
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cashu", isDirectory: true)
    }

    private func mutation<T>(_ body: () async throws -> T) async rethrows -> T {
        if mutating { await withCheckedContinuation { mutationWaiters.append($0) } } else { mutating = true }
        defer { if mutationWaiters.isEmpty { mutating = false } else { mutationWaiters.removeFirst().resume() } }
        return try await body()
    }

    // MARK: - Pure helpers

    /// Denominations to request for `incoming` sats so the wallet ends up with as
    /// many complete sets as its new total allows. The mint splits any remainder.
    static func splitTarget(incoming: Int, have: [Int: Int]) -> [Int] {
        let total = have.reduce(incoming) { $0 + $1.key * $1.value }
        let sets = total / maxOfflineAmount
        var remaining = incoming
        var target: [Int] = []
        for amount in setAmounts.reversed() {
            var missing = sets - (have[amount] ?? 0)
            while missing > 0, remaining >= amount {
                target.append(amount)
                remaining -= amount
                missing -= 1
            }
        }
        return target
    }

    /// Indices of proofs summing exactly to `amount`. Mint denominations are powers
    /// of two, so largest-first finds an exact subset whenever one exists.
    static func selectExact(amount: Int, from amounts: [Int]) -> [Int]? {
        var remaining = amount
        var picked: [Int] = []
        for index in amounts.indices.sorted(by: { amounts[$0] > amounts[$1] }) where amounts[index] <= remaining {
            picked.append(index)
            remaining -= amounts[index]
        }
        return remaining == 0 ? picked : nil
    }

    /// The binary parts of `amount`; with these as proofs the amount can be paid exactly.
    static func parts(_ amount: Int) -> [Int] { setAmounts.filter { amount & $0 != 0 } }

    static func wire(_ proof: Proof) -> CashuProof {
        CashuProof(id: proof.keysetId, amount: Int(proof.amount.value), secret: proof.secret, C: proof.c,
                   dleq: proof.dleq.map { CashuDLEQ(e: $0.e, s: $0.s, r: $0.r) })
    }

    static func proof(_ wire: CashuProof) -> Proof {
        // Without the blinding factor the signature proof cannot be checked, so it is no use to keep.
        var dleq: ProofDleq?
        if let d = wire.dleq, let r = d.r { dleq = ProofDleq(e: d.e, s: d.s, r: r) }
        return Proof(amount: Amount(value: UInt64(max(0, wire.amount))), secret: wire.secret, c: wire.C, keysetId: wire.id,
                     witness: nil, dleq: dleq, p2pkE: nil)
    }

    private static func amounts(_ values: [Int]) -> SplitTarget { .values(amounts: values.map { Amount(value: UInt64($0)) }) }

    // MARK: - Mints

    private var mintsFile: URL { directory.appendingPathComponent("mints.json") }

    /// The wallet's mints, none until the user adds one; the first one is the default for top-ups.
    func mints() -> [String] {
        if let data = try? Data(contentsOf: mintsFile), let list = try? JSONDecoder().decode([String].self, from: data), !list.isEmpty {
            return list
        }
        // Wallets from before the mint list held one mint, the debug override.
        #if DEBUG
        if let override = UserDefaults.standard.string(forKey: "cashu.debugMintURL"), !override.isEmpty {
            return [CashuProtocol.canonicalMintURL(override)]
        }
        #endif
        return []
    }

    private func firstMint() throws -> String {
        guard let mint = mints().first else { throw CashuPaymentError("add a mint first") }
        return mint
    }

    private func store(mints: [String]) throws {
        try prepareDirectory()
        try JSONEncoder().encode(mints).write(to: mintsFile, options: .atomic)
    }

    /// Puts `url` first in the mint list, adding it if needed. No network.
    func useMint(_ url: String) throws {
        let mint = CashuProtocol.canonicalMintURL(url)
        try store(mints: [mint] + mints().filter { $0 != mint })
    }

    /// Adds a mint once it has answered with its keys, so its ecash can be verified offline from then on.
    @discardableResult
    func addMint(_ url: String) async throws -> String {
        let mint = CashuProtocol.canonicalMintURL(url)
        guard mint.hasPrefix("https://"), URL(string: mint)?.host?.isEmpty == false else {
            throw CashuPaymentError("a mint address starts with https://")
        }
        if mints().contains(mint) { return mint }
        guard await reachable(mint), (try? await open(mint).wallet.keysets(policy: .refresh))?.isEmpty == false else {
            throw CashuPaymentError("this mint did not answer")
        }
        try store(mints: mints().filter { $0 != mint } + [mint])
        return mint
    }

    /// Removes a mint that holds nothing. Its database stays on disk, empty.
    func removeMint(_ url: String) async throws {
        let mint = CashuProtocol.canonicalMintURL(url)
        for o in try stores(mint) {
            guard try await unspent(o).isEmpty, try await pendingTokens(o).allSatisfy(\.doubleSpent) else {
                throw CashuPaymentError("this mint still holds ecash")
            }
        }
        try store(mints: mints().filter { $0 != mint })
        for purse in [Purse.phrase, .device] { opened[Self.key(mint, purse)] = nil }
    }

    /// True once the wallet has been used; nothing touches the mint or disk before that.
    nonisolated var exists: Bool { FileManager.default.fileExists(atPath: directory.path) }

    // MARK: - Opening

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Never back the wallet up: a restored copy would re-issue spent proofs.
        var dir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
    }

    private func storedSeed(_ key: String, service: String = seedService) throws -> String? {
        switch keychain.loadWithResult(key: key, service: service) {
        case .success(let data): return String(data: data, encoding: .utf8)
        case .itemNotFound: return nil
        // Locked or failing keychain: making a new seed now could replace the one the ecash is under.
        default: throw CashuPaymentError("the wallet's seed can't be read right now")
        }
    }

    private func saveSeed(_ words: String, _ purse: Purse) throws {
        keychain.save(key: purse.rawValue, data: Data(words.utf8), service: Self.seedService, accessible: nil)
        // Read back: ecash under a seed that was not kept could never be restored.
        guard try storedSeed(purse.rawValue) == words else { throw CashuPaymentError("the keychain did not keep the wallet's seed") }
    }

    private func mnemonic(_ purse: Purse) throws -> String {
        if let words = try storedSeed(purse.rawValue) { return words }
        // The one seed of wallets from before the recovery phrase becomes the phrase.
        let legacy = purse == .phrase ? try storedSeed("cashu.mnemonic", service: "chat.bitchat.cashu") : nil
        let words = try legacy ?? generateMnemonic()
        try saveSeed(words, purse)
        return words
    }

    private var offlineMarker: URL { directory.appendingPathComponent("offline") }

    /// Whether the ecash is kept under the device seed, which offline sending needs.
    nonisolated var offlineSending: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("offline").path)
    }

    private var active: Purse { offlineSending ? .device : .phrase }

    private static func key(_ mint: String, _ purse: Purse) -> String { purse.rawValue + " " + mint }

    private func file(_ mint: String, _ purse: Purse) -> URL {
        // A mint at the root of its host keeps the file name single-mint wallets used.
        let url = URL(string: mint)
        let path = (url?.path ?? "").replacingOccurrences(of: "[^A-Za-z0-9]+", with: "_", options: .regularExpression)
        let name = (url?.host ?? "mint") + (path.hasSuffix("_") ? String(path.dropLast()) : path)
        return directory.appendingPathComponent((purse == .phrase ? "wallet-" : "offline-") + name + ".sqlite")
    }

    /// The wallet library has one way to take a proxy that works: it reads `https_proxy` at every
    /// request. Set before each use of it, so mint traffic follows bitchat's Tor setting. A throw
    /// keeps the request from going out directly.
    /// shortcut: cdk 0.18's own proxy option rejects every address with a port, switch to it once it parses one.
    private func route() throws -> Bool {
        let proxy = try proxy()
        if proxy != routed {
            if let proxy { setenv("https_proxy", proxy, 1) } else { unsetenv("https_proxy") }
            routed = proxy
            probes = [:]
        }
        return proxy != nil
    }

    /// The store of `mint` under the active seed, or under `purse`.
    private func open(_ mint: String, _ purse: Purse? = nil) throws -> Opened {
        _ = try route()
        let purse = purse ?? active
        if let o = opened[Self.key(mint, purse)] { return o }
        try prepareDirectory()
        let db = try createWalletDb(backend: .sqlite(path: file(mint, purse).path))
        let wallet = try Wallet(mintUrl: mint, unit: .sat, mnemonic: try mnemonic(purse), store: customWalletStore(db: db),
                                config: WalletConfig(targetProofCount: nil, rateLimit: nil))
        let o = Opened(wallet: wallet, db: db, mint: mint, purse: purse)
        opened[Self.key(mint, purse)] = o
        return o
    }

    private func open(_ mint: String) throws -> Opened { try open(mint, nil) }

    /// The store under the other seed, if the wallet ever used it for this mint.
    private func other(_ mint: String) throws -> Opened? {
        let purse: Purse = active == .phrase ? .device : .phrase
        return FileManager.default.fileExists(atPath: file(mint, purse).path) ? try open(mint, purse) : nil
    }

    /// Both stores of a mint, the active one first. Spending uses the active one only; what the
    /// other still holds (unswapped ecash, paid top-ups, history) is kept working until it has moved.
    private func stores(_ mint: String) throws -> [Opened] { try [open(mint)] + [other(mint)].compactMap { $0 } }

    private func all() throws -> [Opened] { try mints().map(open) }

    private func every() throws -> [Opened] { try mints().flatMap(stores) }

    private func unspent(_ o: Opened) async throws -> [ProofInfo] {
        try await o.db.getProofs(mintUrl: MintUrl(url: o.mint), unit: .sat, state: [.unspent], spendingConditions: nil)
    }

    private func inventory(_ o: Opened) async throws -> [Int: Int] {
        try await unspent(o).reduce(into: [:]) { $0[Int($1.proof.amount.value), default: 0] += 1 }
    }

    // MARK: - Balance & funding

    func summary() async throws -> Summary {
        var summary = Summary()
        for o in try every() {
            let balance = try await unspent(o).reduce(0) { $0 + Int($1.proof.amount.value) }
            if o.purse == active {
                summary.mints.append(MintBalance(url: o.mint, balance: balance))
                summary.balance += balance
            } else {
                summary.moving += balance
            }
            let pending = try await pendingTokens(o)
            summary.pending += pending.filter(\.counts).reduce(0) { $0 + $1.amount }
            summary.unconfirmed += pending.filter { !$0.doubleSpent && $0.attested == false }.reduce(0) { $0 + $1.amount }
            summary.doubleSpent += pending.filter(\.doubleSpent)
            summary.waiting += pending.filter { !$0.doubleSpent }
        }
        return summary
    }

    /// Caches every mint's keysets/keys so offline receive can verify signatures. Needs network.
    func refreshMintKeys() async {
        for o in (try? all()) ?? [] where await reachable(o.mint) {
            _ = try? await o.wallet.keysets(policy: .refresh)
        }
    }

    /// One session for every probe, so a warm connection answers in one round trip.
    private static func probe(seconds: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = seconds
        return URLSession(configuration: configuration)
    }
    private static let probe = probe(seconds: 2)
    /// For settling: a phone that just came back online needs more than 2 s for its first connection.
    private static let patientProbe = probe(seconds: 6)

    /// Whether the mint answers within 2 seconds, or within 8 through Tor, where a new circuit
    /// alone takes a few. A slow or captive network counts as offline. The answer is reused for
    /// 10 seconds, so a peer asking repeatedly cannot make this device poll the mint.
    func reachable(_ mint: String, patient: Bool = false) async -> Bool {
        #if DEBUG
        // Test devices only: a debug script plays an unreachable mint without taking the phone offline.
        if UserDefaults.standard.bool(forKey: "cashu.debugOffline") { return false }
        #endif
        let now = ProcessInfo.processInfo.systemUptime
        if let last = probes[mint], now - last.at <= 10 { return last.online }
        // Asked directly: the wallet library answers from its cache, without an error, when the mint is unreachable.
        var online = false
        if let url = URL(string: mint)?.appendingPathComponent("v1/info"), let (data, response) = await answer(url, patient: patient) {
            online = (response as? HTTPURLResponse)?.statusCode == 200 && (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
        }
        probes[mint] = (ProcessInfo.processInfo.systemUptime, online)
        return online
    }

    private func answer(_ url: URL, patient: Bool) async -> (Data, URLResponse)? {
        guard let tor = try? route() else { return nil }
        guard tor else { return try? await (patient ? Self.patientProbe : Self.probe).data(from: url) }
        let limit: TimeInterval = patient ? 24 : 8
        let start = ProcessInfo.processInfo.systemUptime
        guard await CashuTor.ready(within: limit) else { return nil }
        let left = limit - (ProcessInfo.processInfo.systemUptime - start)
        guard left > 0 else { return nil }
        // bitchat's reader makes the task in Tor's session, and no task once Tor is switched off.
        let fetch = Task {
            try await BoundedHTTPDataReader.fetchResponse(request: URLRequest(url: url), using: TorURLSession.shared, context: .cashu,
                                                          maximumBytes: 262_144, requireTorProxy: true)
        }
        let deadline = Task { try await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)); fetch.cancel() }
        defer { deadline.cancel() }
        guard let (data, response) = try? await fetch.value else { return nil }
        return (data, response)
    }

    /// Returns a bolt11 invoice at `mint` (the default one if nil); paying it lets `claimFunding` mint the ecash.
    func fundingInvoice(amount: Int, mint: String? = nil) async throws -> String {
        guard amount > 0 else { throw CashuPaymentError("enter an amount") }
        let o = try open(mint ?? firstMint())
        return try await o.wallet.mintQuote(paymentMethod: .bolt11, amount: Amount(value: UInt64(amount)), description: nil, extra: nil).request
    }

    /// Mints every paid funding invoice into complete denomination sets. Returns sats minted.
    func claimFunding() async throws -> Int {
        try await mutation {
            var minted = 0
            for o in try every() {
                for quote in (try? await o.db.getMintQuotes()) ?? [] where CashuProtocol.canonicalMintURL(quote.mintUrl.url) == o.mint {
                    let state = (try? await o.wallet.checkMintQuote(quoteId: quote.id).state) ?? quote.state
                    if state == .paid, let amount = quote.amount.map({ Int($0.value) }) {
                        let target = Self.amounts(Self.splitTarget(incoming: amount, have: try await inventory(o)))
                        guard let proofs = try? await o.wallet.mint(quoteId: quote.id, amountSplitTarget: target, spendingConditions: nil) else { continue }
                        let sum = proofs.reduce(0) { $0 + Int($1.amount.value) }
                        minted += sum
                        await record(o, Entry(id: quote.id, time: Date(), kind: "topup", amount: sum))
                    }
                    if state == .issued || state == .paid || quote.expiry < UInt64(Date().timeIntervalSince1970) {
                        try? await o.db.removeMintQuote(quoteId: quote.id)
                    }
                }
            }
            return minted
        }
    }

    // MARK: - History

    private func record(_ o: Opened, _ entry: Entry) async {
        guard let data = try? JSONEncoder().encode(entry) else { return }
        let key = String(format: "%013lld-", Int64(entry.time.timeIntervalSince1970 * 1000)) + String(entry.id.prefix(40))
        try? await o.db.kvWrite(primaryNamespace: Self.kv, secondaryNamespace: "history", key: key, value: data)
    }

    /// Newest first. Older lines than the last `historyLimit` per mint are dropped.
    func history() async -> [Entry] {
        var entries: [Entry] = []
        for o in (try? every()) ?? [] {
            let keys = ((try? await o.db.kvList(primaryNamespace: Self.kv, secondaryNamespace: "history")) ?? []).sorted()
            for old in keys.dropLast(Self.historyLimit) {
                try? await o.db.kvRemove(primaryNamespace: Self.kv, secondaryNamespace: "history", key: old)
            }
            for key in keys.suffix(Self.historyLimit) {
                guard let data = try? await o.db.kvRead(primaryNamespace: Self.kv, secondaryNamespace: "history", key: key),
                      var entry = try? JSONDecoder().decode(Entry.self, from: data) else { continue }
                entry.mint = o.mint
                entries.append(entry)
            }
        }
        return entries.sorted { $0.time > $1.time }
    }

    // MARK: - Bearer tokens and Lightning

    /// A bearer token worth `amount` from `mint`, or from the first mint that holds enough. Asks
    /// the mint for change when the exact amount is not at hand. `peer` names who it is for.
    func createToken(amount: Int, mint: String? = nil, memo: String? = nil, peer: String? = nil) async throws -> String {
        try await mutation {
            guard amount > 0 else { throw CashuPaymentError("enter an amount") }
            var o = try open(mint ?? firstMint())
            if mint == nil {
                for other in try all() where try await unspent(other).reduce(0, { $0 + Int($1.proof.amount.value) }) >= amount {
                    o = other
                    break
                }
            }
            let options = SendOptions(memo: nil, conditions: nil, amountSplitTarget: .none, sendKind: .onlineExact, includeFee: false,
                                      useP2bk: false, maxProofs: nil, metadata: [:], p2pkSigningKeys: [], p2pkLockedProofSendMode: .swap)
            let token: String
            do {
                let prepared = try await o.wallet.prepareSend(amount: Amount(value: UInt64(amount)), options: options)
                // Whoever claims the token pays the mint's fee: one the fee eats can be neither claimed nor taken back.
                if let fee = try? await fee(o, prepared.proofs()), fee >= amount {
                    try? await prepared.cancel()
                    throw CashuPaymentError("too small: this mint's fee would take all of it")
                }
                token = try await prepared.confirm(memo: memo).encode()
            } catch let error as CashuPaymentError {
                throw error
            } catch {
                let balance = ((try? await unspent(o)) ?? []).reduce(0) { $0 + Int($1.proof.amount.value) }
                throw CashuPaymentError(balance < amount ? "not enough ecash at this mint" : "the mint has to make change for this amount and did not answer")
            }
            await record(o, Entry(id: UUID().uuidString, time: Date(), kind: peer == nil ? "token" : "sent", amount: amount, peer: peer, token: token))
            return token
        }
    }

    /// The mint of a bearer token, if it is one this wallet can take.
    nonisolated static func tokenMint(_ text: String) -> String? {
        guard let token = try? Token.decode(encodedToken: bare(text)), token.unit() == .sat, let mint = try? token.mintUrl().url else { return nil }
        return CashuProtocol.canonicalMintURL(mint)
    }

    /// What a bearer token is worth and where, if it can be read at all.
    nonisolated static func tokenTerms(_ text: String) -> (mint: String, sat: Bool, amount: Int)? {
        guard let token = try? Token.decode(encodedToken: bare(text)), let mint = try? token.mintUrl().url,
              let value = try? token.value().value else { return nil }
        return (CashuProtocol.canonicalMintURL(mint), token.unit() == .sat, Int(value))
    }

    private nonisolated static func bare(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.lowercased().hasPrefix("cashu:") ? String(trimmed.dropFirst(6)) : trimmed
    }

    /// Swaps a bearer token into the wallet. Needs the token's mint. Returns sats received after the mint's fee.
    @discardableResult
    func receiveToken(_ text: String, from: String? = nil) async throws -> Int {
        try await mutation {
            guard let token = try? Token.decode(encodedToken: Self.bare(text)), let url = try? token.mintUrl().url,
                  let value = try? token.value().value else { throw CashuPaymentError("this is not a Cashu token") }
            guard token.unit() == .sat else { throw CashuPaymentError("only sat ecash is supported") }
            let mint = CashuProtocol.canonicalMintURL(url)
            guard mints().contains(mint) else { throw CashuUnknownMint(mint: mint) }
            #if DEBUG
            // Test devices only: the played unreachable mint (see `reachable`) does not swap either.
            if UserDefaults.standard.bool(forKey: "cashu.debugOffline") { throw CashuPaymentError("the mint is out of reach") }
            #endif
            let o = try open(mint)
            // The mint takes its fee before it splits: asked for more than is left, it refuses the token.
            let proofs = (try? token.proofs(mintKeysets: (try? await o.db.getMintKeysets(mintUrl: MintUrl(url: o.mint))) ?? [])) ?? []
            let fee = proofs.isEmpty ? nil : try? await fee(o, proofs)
            let net = fee.map { max(Int(value) - $0, 0) } ?? 0
            let options = ReceiveOptions(amountSplitTarget: Self.amounts(Self.splitTarget(incoming: net, have: try await inventory(o))),
                                         p2pkSigningKeys: [], preimages: [], metadata: [:])
            let received: Amount
            do { received = try await o.wallet.receive(token: token, options: options) } catch {
                cashuDebugLog("receive failed: \(error)")
                throw CashuPaymentError("the mint did not take this token: already claimed, or the mint is out of reach")
            }
            await record(o, Entry(id: UUID().uuidString, time: Date(), kind: from == nil ? "claimed" : "received", amount: Int(received.value), peer: from))
            return Int(received.value)
        }
    }

    private var takeBackFile: URL { directory.appendingPathComponent("takeback.json") }

    /// Swaps a token this wallet made back in, at its mint's fee. False: the mint is out of reach,
    /// and the token waits for the next sync.
    func takeBack(_ token: String) async -> Bool {
        if let mint = Self.tokenMint(token), await reachable(mint), (try? await receiveToken(token)) != nil { return true }
        var waiting = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: takeBackFile))) ?? []
        if !waiting.contains(token) { waiting.append(token) }
        try? JSONEncoder().encode(waiting).write(to: takeBackFile, options: .atomic)
        return false
    }

    /// Tries the waiting tokens once their mint answers. One the mint then refuses was claimed
    /// after all; it stays in the history either way.
    func retryTakeBacks() async {
        guard var waiting = try? JSONDecoder().decode([String].self, from: Data(contentsOf: takeBackFile)) else { return }
        for token in waiting {
            if let mint = Self.tokenMint(token) {
                guard await reachable(mint, patient: true) else { continue }
                _ = try? await receiveToken(token)
            }
            waiting.removeAll { $0 == token }
        }
        if waiting.isEmpty { try? FileManager.default.removeItem(at: takeBackFile) } else { try? JSONEncoder().encode(waiting).write(to: takeBackFile, options: .atomic) }
    }

    /// What paying a Lightning invoice from `mint` would cost.
    func lightningQuote(invoice: String, mint: String) async throws -> LightningQuote {
        var request = invoice.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.lowercased().hasPrefix("lightning:") { request = String(request.dropFirst(10)) }
        guard let quote = try? await open(mint).wallet.meltQuote(method: .bolt11, request: request, options: nil, extra: nil) else {
            throw CashuPaymentError("the mint could not quote this invoice")
        }
        return LightningQuote(id: quote.id, mint: mint, amount: Int(quote.amount.value), fee: Int(quote.feeReserve.value))
    }

    /// Pays a quoted Lightning invoice. Returns sats spent, fee included.
    @discardableResult
    func payLightning(_ quote: LightningQuote) async throws -> Int {
        try await mutation {
            let o = try open(quote.mint)
            guard let paid = try? await o.wallet.prepareMelt(quoteId: quote.id).confirm() else {
                throw CashuPaymentError("the payment did not go through")
            }
            let spent = Int(paid.amount.value + paid.feePaid.value)
            await record(o, Entry(id: quote.id, time: Date(), kind: "paid", amount: spent))
            return spent
        }
    }

    // MARK: - Sending

    /// Picks proofs worth exactly `amount` at the first of the `accepted` mints that has them, lets
    /// `seal` build the message from them, then deletes them and returns the message. Sending
    /// deletes: the proofs are gone before the message can leave, and nothing readable is kept.
    /// If `seal` throws (no evidence, no signature) nothing is deleted. A message that is then
    /// lost in transit loses the coins.
    func send<Message>(amount: Int, accepted: [String], peer: String? = nil,
                       seal: @Sendable (_ mint: String, _ proofs: [CashuProof]) async throws -> Message) async throws -> Message {
        try await mutation {
            guard amount > 0, amount <= Self.maxOfflineAmount else {
                throw CashuPaymentError("offline payments are limited to \(Self.maxOfflineAmount) sat")
            }
            let own = mints()
            let shared = accepted.map(CashuProtocol.canonicalMintURL).filter(own.contains)
            guard !shared.isEmpty else { throw CashuPaymentError("the receiver uses a different mint") }
            var enough = false
            for mint in shared {
                let o = try open(mint)
                // A receiver checks the mint's signature itself, which takes the DLEQ proof.
                var candidates = try await unspent(o).filter { $0.proof.dleq != nil }
                guard candidates.reduce(0, { $0 + Int($1.proof.amount.value) }) >= amount else { continue }
                enough = true
                var picked = Self.selectExact(amount: amount, from: candidates.map { Int($0.proof.amount.value) })
                if picked == nil, await reachable(mint) {
                    // Online, the mint makes the change: one swap that leaves the exact amount as its own proofs.
                    try? await makeChange(o, amount: amount)
                    candidates = try await unspent(o).filter { $0.proof.dleq != nil }
                    picked = Self.selectExact(amount: amount, from: candidates.map { Int($0.proof.amount.value) })
                }
                guard let chosen = picked?.map({ candidates[$0] }) else { continue }
                if let fee = try? await fee(o, chosen.map(\.proof)), fee >= amount {
                    throw CashuPaymentError("too small: this mint's fee would take all of it")
                }
                let message = try await seal(mint, chosen.map { Self.wire($0.proof) })
                try await o.db.updateProofs(added: [], removedYs: chosen.map(\.y))
                await record(o, Entry(id: UUID().uuidString, time: Date(), kind: "sent", amount: amount, peer: peer))
                return message
            }
            throw CashuPaymentError(enough
                ? "can't make that exact amount from the ecash on this device — top up or settle while online"
                : "not enough ecash at a mint the receiver accepts")
        }
    }

    private func makeChange(_ o: Opened, amount: Int) async throws {
        let all = try await unspent(o).map(\.proof)
        let rest = all.reduce(0) { $0 + Int($1.amount.value) } - (try await fee(o, all)) - amount
        guard rest >= 0 else { return }
        _ = try await o.wallet.swap(amount: nil, amountSplitTarget: Self.amounts(Self.parts(amount) + Self.splitTarget(incoming: rest, have: [:])),
                                    inputProofs: all, spendingConditions: nil, includeFees: false)
    }

    // MARK: - Receiving

    private func pendingTokens(_ o: Opened) async throws -> [Pending] {
        var result: [Pending] = []
        for key in try await o.db.kvList(primaryNamespace: Self.kv, secondaryNamespace: "pending") {
            if let data = try await o.db.kvRead(primaryNamespace: Self.kv, secondaryNamespace: "pending", key: key),
               let pending = try? JSONDecoder().decode(Pending.self, from: data) {
                result.append(pending)
            }
        }
        return result
    }

    private func store(_ pending: Pending, _ o: Opened) async throws {
        try await o.db.kvWrite(primaryNamespace: Self.kv, secondaryNamespace: "pending", key: pending.id, value: try JSONEncoder().encode(pending))
    }

    /// Whether the cached mint keys confirm this proof's signature. nil: its keyset is not cached.
    private func signedByMint(_ proof: CashuProof, _ o: Opened) async -> Bool? {
        guard proof.amount > 0, let hex = (try? await o.db.getKeys(id: Id(hex: proof.id)))?.keys[UInt64(proof.amount)],
              let key = Data(hexString: hex) else { return nil }
        return CashuProtocol.verifyDLEQ(proof: proof, mintPublicKey: key)
    }

    private static func seenKey(_ secret: String) -> String {
        Data(SHA256.hash(data: Data(secret.utf8))).hexEncodedString()
    }

    private func held() async -> Int {
        var held = 0
        for o in (try? every()) ?? [] {
            held += ((try? await pendingTokens(o)) ?? []).filter(\.counts).reduce(0) { $0 + $1.amount }
        }
        return held
    }

    /// Takes a payment without the network if it is valid money: a mint this device asked for, mint
    /// signature on every proof, no secret seen before. It is then kept and swapped when the mint is
    /// reachable. `evidenceAccepted` and the ceiling only decide whether it counts before that swap.
    @discardableResult
    func accept(mint: String, proofs: [CashuProof], id: String, sender: String, evidenceAccepted: Bool,
                ceiling: Int = CashuTrust.offlineCeiling, asked: [String]? = nil) async throws -> (amount: Int, attested: Bool, why: String?) {
        try await mutation {
            let mint = CashuProtocol.canonicalMintURL(mint)
            guard (asked ?? mints()).map(CashuProtocol.canonicalMintURL).contains(mint), mints().contains(mint) else {
                throw CashuPaymentError("ecash is from a different mint")
            }
            let o = try open(mint)
            guard !proofs.isEmpty, proofs.allSatisfy({ $0.amount > 0 && $0.amount <= Self.maxOfflineAmount }) else {
                throw CashuPaymentError("malformed ecash")
            }
            var verified = true
            for proof in proofs {
                guard proof.dleq?.r != nil else { throw CashuPaymentError("ecash carries no mint signature proof") }
                switch await signedByMint(proof, o) {
                case false?: throw CashuPaymentError("ecash is not signed by the mint")
                // A keyset this device has not cached cannot be checked offline. The payer has already
                // deleted the proofs, so keep them uncounted; `settle` checks them once the keys are here.
                case nil: verified = false
                default: break
                }
            }
            let amount = proofs.reduce(0) { $0 + $1.amount }
            guard Set(proofs.map(\.secret)).count == proofs.count, amount <= Self.maxOfflineAmount else {
                throw CashuPaymentError("malformed ecash")
            }
            let ys = try proofs.map { PublicKey(hex: try proofY(proof: Self.proof($0))) }
            for known in try stores(mint) {
                guard try await !pendingTokens(known).contains(where: { $0.id == id }), try await known.db.getProofsByYs(ys: ys).isEmpty else {
                    throw CashuPaymentError("this ecash was already received")
                }
                for proof in proofs where try await known.db.kvRead(primaryNamespace: Self.kv, secondaryNamespace: "seen", key: Self.seenKey(proof.secret)) != nil {
                    throw CashuPaymentError("this ecash was already received")
                }
            }
            // Why it does not count yet although its evidence may be fine.
            let over = await held() + amount > ceiling
            let why = !verified ? "this device has not cached the mint keys for it" : over ? "over the receiver's offline limit" : nil
            let attested = evidenceAccepted && why == nil
            // Secrets first: a crash in between loses this payment but can never let it in twice.
            for proof in proofs {
                try await o.db.kvWrite(primaryNamespace: Self.kv, secondaryNamespace: "seen", key: Self.seenKey(proof.secret), value: Data([1]))
            }
            try await store(Pending(id: id, sender: sender, amount: amount, proofs: proofs, attested: attested), o)
            await record(o, Entry(id: id, time: Date(), kind: "received", amount: amount, peer: sender))
            return (amount, attested, why)
        }
    }

    /// A nearby payment that came with evidence (docs/cashu-attestation.md, "Receiving"). Valid money
    /// is kept; if its mint answers after all it is swapped at once. Returns what the receipt says:
    /// the amount and the status accepted, pending or unconfirmed. Throws `CashuNearby.Refused`
    /// with the receipt's reason if it is not valid money or the mint refused it.
    func receiveOffline(_ payload: CashuPayload, att: CashuAttOption, id: String, from: String, asked: [String]) async throws -> (amount: Int, status: UInt8) {
        let mint = CashuProtocol.canonicalMintURL(payload.mint)
        guard payload.unit == "sat", asked.map(CashuProtocol.canonicalMintURL).contains(mint) else { throw CashuNearby.Refused(reason: 4) }
        var evidence = false
        if let proof = payload.att, att.f.contains(proof.f), let k = Data(hexString: att.k) {
            do {
                try CashuAttestationVerifier.verify(proof, k: k, secrets: payload.proofs.map(\.secret))
                evidence = true
            } catch { cashuDebugLog("nearby evidence \(proof.f) not accepted: \(error)") }
        }
        guard let kept = try? await accept(mint: mint, proofs: payload.proofs, id: id, sender: from, evidenceAccepted: evidence, asked: asked) else {
            throw CashuNearby.Refused(reason: 4)
        }
        // The probe's answer is at most 10 s old, so a payer waiting for its receipt is not kept waiting.
        if await reachable(mint) {
            let settled = await settle()
            if settled.refused.contains(id) { throw CashuNearby.Refused(reason: 5) }
            // What arrived after the mint's fee, as for a token; the swap may have carried other payments too.
            if settled.ids.contains(id) { return (max(1, kept.amount - (await settleFee(mint: mint, proofs: payload.proofs))), CashuNearbyMessage.accepted) }
        }
        return (kept.amount, kept.attested ? CashuNearbyMessage.pending : CashuNearbyMessage.unconfirmed)
    }

    /// Ecash this device may still take on evidence alone.
    func headroom(ceiling: Int = CashuTrust.offlineCeiling) async -> Int {
        min(Self.maxOfflineAmount, max(0, ceiling - (await held())))
    }

    /// The mints whose active keysets all have their keys cached, i.e. whose ecash can be verified
    /// offline; the default mint first. Asked before a challenge goes out: a payer deletes what it
    /// sends, so a payment this device could not verify would be lost.
    func offlineMints() async -> [String] {
        var result: [String] = []
        for o in (try? all()) ?? [] {
            guard let keysets = try? await o.db.getMintKeysets(mintUrl: MintUrl(url: o.mint)) else { continue }
            let active = keysets.filter { $0.active && $0.unit == .sat }
            var cached = !active.isEmpty
            for keyset in active where (try? await o.db.getKeys(id: Id(hex: keyset.id))) == nil { cached = false }
            if cached { result.append(o.mint) }
        }
        return Array(result.prefix(Self.maxRequestMints))
    }

    private func fee(_ o: Opened, _ proofs: [Proof]) async throws -> Int {
        var total: UInt64 = 0
        for (keyset, group) in Dictionary(grouping: proofs, by: \.keysetId) {
            // Cached keyset first: the wallet call can wait on the mint, which stalls offline receive.
            let cached = try? await o.db.getKeysetById(keysetId: Id(hex: keyset))?.inputFeePpk
            let ppk: UInt64
            if let cached { ppk = cached } else { ppk = try await o.wallet.getKeysetFeesById(keysetId: keyset) }
            total += UInt64(group.count) * ppk
        }
        return Int((total + 999) / 1000)
    }

    /// Fee the mint will take when these proofs are settled on their own.
    func settleFee(mint: String, proofs: [CashuProof]) async -> Int {
        guard let o = try? open(CashuProtocol.canonicalMintURL(mint)) else { return 0 }
        return (try? await fee(o, proofs.map(Self.proof))) ?? 0
    }

    /// Swaps all pending ecash at every mint in reach, one batch (one fee) per mint. Ecash the
    /// mint did not sign or reports as already spent is flagged, not retried.
    @discardableResult
    func settle() async -> Settled {
        var total = Settled()
        // Probe first: offline, a swap attempt would hold the wallet until the HTTP timeout.
        for mint in mints() where await reachable(mint, patient: true) {
            for o in (try? stores(mint)) ?? [] {
                guard let settled = try? await mutation({ try await settle(o) }) else { continue }
                total.amount += settled.amount
                total.ids.formUnion(settled.ids)
                total.refused.formUnion(settled.refused)
            }
        }
        return total
    }

    private func settle(_ o: Opened) async throws -> Settled {
        // Tokens this wallet handed out that were claimed since: stop counting them.
        _ = try? await o.wallet.checkAllPendingProofs()
        var settled = Settled()
        var live: [Pending] = []
        var proofs: [Proof] = []
        let waiting = try await pendingTokens(o).filter { !$0.doubleSpent }
        guard !waiting.isEmpty else { return settled }
        // Fetches the keys of keysets that appeared while offline, so ecash kept unverified is
        // checked here. One proof the mint never signed would otherwise fail the whole batch.
        _ = try await o.wallet.keysets(policy: .refresh)
        for var pending in waiting {
            let wire = pending.wire
            guard !wire.isEmpty else { continue }
            var signed = true
            for proof in wire where await signedByMint(proof, o) != true { signed = false }
            let tokenProofs = wire.map(Self.proof)
            if signed { signed = try await !o.wallet.checkProofsSpent(proofs: tokenProofs).contains(true) }
            if signed {
                live.append(pending)
                proofs += tokenProofs
            } else {
                pending.doubleSpent = true
                try await store(pending, o)
                settled.refused.insert(pending.id)
            }
        }
        let gross = proofs.reduce(0) { $0 + Int($1.amount.value) }
        let fee = try await fee(o, proofs)
        // Dust stays pending until a later batch makes it worth more than its fee.
        guard gross > fee else { return settled }
        let options = ReceiveOptions(amountSplitTarget: Self.amounts(Self.splitTarget(incoming: gross - fee, have: try await inventory(o))),
                                     p2pkSigningKeys: [], preimages: [], metadata: [:])
        settled.amount = Int(try await o.wallet.receiveProofs(proofs: proofs, options: options, memo: nil, token: nil).value)
        for pending in live {
            try? await o.db.kvRemove(primaryNamespace: Self.kv, secondaryNamespace: "pending", key: pending.id)
        }
        settled.ids = Set(live.map(\.id))
        return settled
    }

    // MARK: - Recovery phrase and offline sending

    /// The words that restore this wallet's ecash. nil while offline sending is on: that ecash
    /// is under the device seed, which no phrase restores.
    func recoveryPhrase() throws -> [String]? {
        guard !offlineSending else { return nil }
        try prepareDirectory()
        return try mnemonic(.phrase).split(separator: " ").map(String.init)
    }

    /// Finishes or undoes what the wallet library was doing when the app last stopped.
    func recover() async {
        for o in (try? every()) ?? [] { _ = try? await o.wallet.recoverIncompleteSagas() }
    }

    /// Switches offline sending and moves the ecash under the seed that goes with it. Returns the
    /// sats that arrived. Needs every mint that holds ecash: the store that takes over is first
    /// checked against its mint, so nothing an interrupted move already spent is offered again.
    @discardableResult
    func setOfflineSending(_ on: Bool) async throws -> Int {
        guard on != offlineSending else { return await sweep() }
        try await mutation {
            try prepareDirectory()
            // The seed first: without it there is nothing to move the ecash under.
            _ = try mnemonic(on ? .device : .phrase)
            for mint in mints() {
                let current = try open(mint)
                let next = try other(mint)
                var held = try await unspent(current).count
                if let next { held += try await unspent(next).count }
                guard held > 0 else { continue }
                guard await reachable(mint, patient: true) else {
                    throw CashuPaymentError("switching needs the internet: \(URL(string: mint)?.host ?? mint) did not answer")
                }
                if let next { _ = try await reconcile(next, counterpart: current) }
            }
            if on {
                guard FileManager.default.createFile(atPath: offlineMarker.path, contents: nil) else {
                    throw CashuPaymentError("could not switch offline sending on")
                }
            } else {
                try FileManager.default.removeItem(at: offlineMarker)
            }
        }
        let moved = await sweep()
        // The stores under this seed may not have every mint's keys yet; offline receiving needs them.
        await refreshMintKeys()
        return moved
    }

    /// Moves ecash left under the other seed to the active one, at every mint in reach.
    @discardableResult
    func sweep() async -> Int {
        var moved = 0
        for mint in mints() {
            guard let from = try? other(mint), ((try? await unspent(from)) ?? []).isEmpty == false,
                  await reachable(mint, patient: true) else { continue }
            moved += (try? await mutation { try await sweep(from, into: try open(mint)) }) ?? 0
        }
        return moved
    }

    /// The wallet library's restore marks everything the mint has not seen spent as spendable,
    /// also the ecash in a token this wallet handed out. Those proofs keep their state.
    private func rescan(_ o: Opened) async throws {
        let held = try await o.db.getProofs(mintUrl: nil, unit: nil, state: [.pending, .reserved, .pendingSpent], spendingConditions: nil)
        _ = try await o.wallet.restore()
        for (state, group) in Dictionary(grouping: held, by: \.state) {
            try await o.db.updateProofsState(ys: group.map(\.y), state: state)
        }
    }

    /// The unspent proofs of `store` that the mint has not seen spent. The spent ones are the
    /// inputs of a move that finished at the mint but not here: they are dropped, once
    /// `counterpart` has fetched that move's outputs from the mint.
    private func reconcile(_ store: Opened, counterpart: Opened) async throws -> [ProofInfo] {
        let infos = try await unspent(store)
        var gone: [ProofInfo] = []
        // Batches: a mint caps the proofs of one request.
        for start in stride(from: 0, to: infos.count, by: 100) {
            let batch = Array(infos[start..<min(start + 100, infos.count)])
            gone += zip(batch, try await counterpart.wallet.checkProofsSpent(proofs: batch.map(\.proof))).filter(\.1).map(\.0)
        }
        guard !gone.isEmpty else { return infos }
        try await rescan(counterpart)
        try await store.db.updateProofs(added: [], removedYs: gone.map(\.y))
        return try await unspent(store)
    }

    /// The active wallet swaps the other store's proofs at the mint, as it does with received
    /// ecash. Nothing is copied or deleted before that swap: until it is done the ecash is in
    /// `from`, afterwards in `to`. A swap cut short is finished or undone by the wallet library
    /// (`recover`), and `reconcile` covers the case that it is not.
    private func sweep(_ from: Opened, into to: Opened) async throws -> Int {
        var moved = 0
        let infos = try await reconcile(from, counterpart: to)
        for start in stride(from: 0, to: infos.count, by: 100) {
            let batch = Array(infos[start..<min(start + 100, infos.count)])
            let gross = batch.reduce(0) { $0 + Int($1.proof.amount.value) }
            let fee = try await fee(to, batch.map(\.proof))
            // Dust stays where it is: swapping it would cost more than it is worth.
            guard gross > fee else { continue }
            let options = ReceiveOptions(amountSplitTarget: Self.amounts(Self.splitTarget(incoming: gross - fee, have: try await inventory(to))),
                                         p2pkSigningKeys: [], preimages: [], metadata: [:])
            moved += Int(try await to.wallet.receiveProofs(proofs: batch.map(\.proof), options: options, memo: nil, token: nil).value)
            try await from.db.updateProofs(added: [], removedYs: batch.map(\.y))
        }
        return moved
    }

    /// Looks up the ecash the mints still know under a recovery phrase. A different phrase replaces
    /// this wallet's, which is only allowed while the wallet holds nothing. Returns sats found.
    func restore(phrase: String) async throws -> Int {
        try await mutation {
            let words = phrase.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard (try? mnemonicToEntropy(mnemonic: words)) != nil else { throw CashuPaymentError("this is not a recovery phrase") }
            guard !offlineSending else { throw CashuPaymentError("turn offline sending off first") }
            try prepareDirectory()
            if try words != mnemonic(.phrase) {
                for o in try every() {
                    guard try await unspent(o).isEmpty, try await pendingTokens(o).allSatisfy(\.doubleSpent) else {
                        throw CashuPaymentError("this wallet holds ecash under its own phrase: spend it first")
                    }
                }
                try saveSeed(words, .phrase)
                opened = [:]
            }
            var found = 0
            for mint in mints() where await reachable(mint, patient: true) {
                let o = try open(mint)
                // What the wallet gained: the mint also reports the ecash that was here already.
                let before = try await unspent(o).reduce(0) { $0 + Int($1.proof.amount.value) }
                try await rescan(o)
                let gained = try await unspent(o).reduce(0) { $0 + Int($1.proof.amount.value) } - before
                if gained > 0 { await record(o, Entry(id: UUID().uuidString, time: Date(), kind: "restored", amount: gained)) }
                found += max(gained, 0)
            }
            return found
        }
    }

    // MARK: - Panic wipe

    nonisolated var scrubMarker: URL { directory.appendingPathComponent("scrub") }

    /// A token this wallet made is still its ecash until someone claims it.
    private func unclaimed(_ entry: Entry, _ o: Opened) async -> Bool {
        guard let token = try? Token.decode(encodedToken: entry.token ?? ""),
              let proofs = try? token.proofs(mintKeysets: (try? await o.db.getMintKeysets(mintUrl: MintUrl(url: o.mint))) ?? []),
              let ys = try? proofs.map({ PublicKey(hex: try proofY(proof: $0)) }),
              let known = try? await o.db.getProofsByYs(ys: ys) else { return false }
        return known.contains { $0.state != .spent }
    }

    // shortcut: rows are deleted through the wallet library, so their bytes stay in the database
    // file's free pages until SQLite reuses them, and databases of removed mints are not visited.
    // Upgrade to a rewrite of the files if the wipe must hold against forensic recovery.
    /// Removes what tells how the wallet was used and keeps the ecash: the seeds, unspent proofs,
    /// ecash waiting for its swap, top-ups that may still be paid and tokens nobody claimed yet.
    func scrub() async {
        await mutation {
            var keep: [String] = []
            // A wallet that cannot be opened now is left alone, marker included: it is scrubbed when it can.
            guard let stores = try? every() else { return }
            for o in stores {
                // Unreadable counts as holding ecash: its mint stays in the list.
                var holds = (try? await unspent(o).isEmpty) != true
                for key in (try? await o.db.kvList(primaryNamespace: Self.kv, secondaryNamespace: "history")) ?? [] {
                    if let data = try? await o.db.kvRead(primaryNamespace: Self.kv, secondaryNamespace: "history", key: key),
                       let entry = try? JSONDecoder().decode(Entry.self, from: data), await unclaimed(entry, o) {
                        holds = true
                        // The token stays; who it was for does not.
                        if entry.peer != nil, let bare = try? JSONEncoder().encode(Entry(id: entry.id, time: entry.time, kind: "token", amount: entry.amount, token: entry.token)) {
                            try? await o.db.kvWrite(primaryNamespace: Self.kv, secondaryNamespace: "history", key: key, value: bare)
                        }
                    } else {
                        try? await o.db.kvRemove(primaryNamespace: Self.kv, secondaryNamespace: "history", key: key)
                    }
                }
                for var pending in (try? await pendingTokens(o)) ?? [] {
                    if pending.doubleSpent {
                        try? await o.db.kvRemove(primaryNamespace: Self.kv, secondaryNamespace: "pending", key: pending.id)
                    } else {
                        holds = true
                        pending.sender = ""
                        try? await store(pending, o)
                    }
                }
                for transaction in (try? await o.db.listTransactions(mintUrl: nil, direction: nil, unit: nil)) ?? [] {
                    try? await o.db.removeTransaction(transactionId: transaction.id)
                }
                let now = UInt64(Date().timeIntervalSince1970)
                for quote in (try? await o.db.getMintQuotes()) ?? [] {
                    if quote.state == .issued || quote.expiry < now { try? await o.db.removeMintQuote(quoteId: quote.id) } else { holds = true }
                }
                // A Lightning payment under way keeps its quote: its change still has to come back.
                for quote in (try? await o.db.getMeltQuotes()) ?? [] where quote.state != .pending {
                    try? await o.db.removeMeltQuote(quoteId: quote.id)
                }
                let spent = (try? await o.db.getProofs(mintUrl: nil, unit: nil, state: [.spent], spendingConditions: nil)) ?? []
                if !spent.isEmpty { try? await o.db.updateProofs(added: [], removedYs: spent.map(\.y)) }
                if holds, !keep.contains(o.mint) { keep.append(o.mint) }
            }
            // Mints that hold nothing say where the user has been.
            if keep.isEmpty { try? FileManager.default.removeItem(at: mintsFile) } else { try? store(mints: keep) }
            probes = [:]
            try? FileManager.default.removeItem(at: scrubMarker)
        }
    }
}

/// Panic keeps the ecash and removes the traces of its use.
extension CashuWallet: PanicWipeable {
    nonisolated var panicWipeID: String { "CashuWallet" }
    nonisolated var panicWipePhase: PanicWipePhase { .persistentStores }

    @MainActor
    func wipeForPanic() {
        guard exists else { return }
        // The marker makes a scrub that was cut short run again before the wallet is next used.
        FileManager.default.createFile(atPath: scrubMarker.path, contents: nil)
        CashuTor.forgetHold()
        Task { await scrub() }
    }
}
