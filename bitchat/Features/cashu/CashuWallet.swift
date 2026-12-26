//
// CashuWallet.swift
// bitchat
//
// Multi-mint Cashu wallet on top of CDK (one database per mint). The ecash is
// derived from a recovery phrase the user can write down and restore from.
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

    /// A payment request names at most this many mints, so answering one never probes more.
    static let maxRequestMints = 8

    struct MintBalance: Equatable, Identifiable {
        let url: String
        let balance: Int
        var id: String { url }
    }

    /// One line of the wallet's history. `kind`: topup, token, claimed, paid, restored.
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

    struct Summary: Equatable {
        var balance = 0
        var mints: [MintBalance] = []
    }

    private struct Opened {
        let wallet: Wallet
        let db: WalletDatabase
        let mint: String
    }

    /// A keychain service the panic wipe does not list: the phrase stays with the ecash it backs.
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

    /// Adds a mint once it has answered with its keys.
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
        guard try await unspent(open(mint)).isEmpty else { throw CashuPaymentError("this mint still holds ecash") }
        try store(mints: mints().filter { $0 != mint })
        opened[mint] = nil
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

    private func saveSeed(_ words: String) throws {
        keychain.save(key: "phrase", data: Data(words.utf8), service: Self.seedService, accessible: nil)
        // Read back: ecash under a seed that was not kept could never be restored.
        guard try storedSeed("phrase") == words else { throw CashuPaymentError("the keychain did not keep the wallet's seed") }
    }

    private func mnemonic() throws -> String {
        if let words = try storedSeed("phrase") { return words }
        // The one seed of wallets from before the recovery phrase becomes the phrase.
        let words = try storedSeed("cashu.mnemonic", service: "chat.bitchat.cashu") ?? generateMnemonic()
        try saveSeed(words)
        return words
    }

    private func file(_ mint: String, prefix: String = "wallet-") -> URL {
        // A mint at the root of its host keeps the file name single-mint wallets used.
        let url = URL(string: mint)
        let path = (url?.path ?? "").replacingOccurrences(of: "[^A-Za-z0-9]+", with: "_", options: .regularExpression)
        let name = (url?.host ?? "mint") + (path.hasSuffix("_") ? String(path.dropLast()) : path)
        return directory.appendingPathComponent(prefix + name + ".sqlite")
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

    private func open(_ mint: String) throws -> Opened {
        _ = try route()
        if let o = opened[mint] { return o }
        try prepareDirectory()
        let db = try createWalletDb(backend: .sqlite(path: file(mint).path))
        let wallet = try Wallet(mintUrl: mint, unit: .sat, mnemonic: try mnemonic(), store: customWalletStore(db: db),
                                config: WalletConfig(targetProofCount: nil, rateLimit: nil))
        let o = Opened(wallet: wallet, db: db, mint: mint)
        opened[mint] = o
        return o
    }

    private func all() throws -> [Opened] { try mints().map(open) }

    private func unspent(_ o: Opened) async throws -> [ProofInfo] {
        try await o.db.getProofs(mintUrl: MintUrl(url: o.mint), unit: .sat, state: [.unspent], spendingConditions: nil)
    }

    // MARK: - Balance & funding

    func summary() async throws -> Summary {
        var summary = Summary()
        for o in try all() {
            let balance = try await unspent(o).reduce(0) { $0 + Int($1.proof.amount.value) }
            summary.mints.append(MintBalance(url: o.mint, balance: balance))
            summary.balance += balance
        }
        return summary
    }

    /// One session for every probe, so a warm connection answers in one round trip.
    private static func probe(seconds: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = seconds
        return URLSession(configuration: configuration)
    }
    private static let probe = probe(seconds: 2)
    /// For a sync: a phone that just came back online needs more than 2 s for its first connection.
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

    /// Mints every paid funding invoice. Returns sats minted.
    func claimFunding() async throws -> Int {
        try await mutation {
            var minted = 0
            for o in try all() {
                for quote in (try? await o.db.getMintQuotes()) ?? [] where CashuProtocol.canonicalMintURL(quote.mintUrl.url) == o.mint {
                    let state = (try? await o.wallet.checkMintQuote(quoteId: quote.id).state) ?? quote.state
                    if state == .paid {
                        guard let proofs = try? await o.wallet.mint(quoteId: quote.id, amountSplitTarget: .none, spendingConditions: nil) else { continue }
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
        for o in (try? all()) ?? [] {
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
                  (try? token.value()) != nil else { throw CashuPaymentError("this is not a Cashu token") }
            guard token.unit() == .sat else { throw CashuPaymentError("only sat ecash is supported") }
            let mint = CashuProtocol.canonicalMintURL(url)
            guard mints().contains(mint) else { throw CashuUnknownMint(mint: mint) }
            let o = try open(mint)
            let options = ReceiveOptions(amountSplitTarget: .none, p2pkSigningKeys: [], preimages: [], metadata: [:])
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

    private func fee(_ o: Opened, _ proofs: [Proof]) async throws -> Int {
        var total: UInt64 = 0
        for (keyset, group) in Dictionary(grouping: proofs, by: \.keysetId) {
            // Cached keyset first: the wallet call can wait on the mint.
            let cached = try? await o.db.getKeysetById(keysetId: Id(hex: keyset))?.inputFeePpk
            let ppk: UInt64
            if let cached { ppk = cached } else { ppk = try await o.wallet.getKeysetFeesById(keysetId: keyset) }
            total += UInt64(group.count) * ppk
        }
        return Int((total + 999) / 1000)
    }

    // MARK: - Recovery phrase

    /// The words that restore this wallet's ecash.
    func recoveryPhrase() throws -> [String] {
        try prepareDirectory()
        return try mnemonic().split(separator: " ").map(String.init)
    }

    /// Tokens this wallet handed out that were claimed since stop counting as its ecash. Needs the mint.
    func checkTokens() async {
        for mint in mints() where await reachable(mint, patient: true) {
            _ = try? await mutation { try await open(mint).wallet.checkAllPendingProofs() }
        }
    }

    /// Finishes or undoes what the wallet library was doing when the app last stopped.
    func recover() async {
        for o in (try? all()) ?? [] { _ = try? await o.wallet.recoverIncompleteSagas() }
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

    /// Looks up the ecash the mints still know under a recovery phrase. A different phrase replaces
    /// this wallet's, which is only allowed while the wallet holds nothing. Returns sats found.
    func restore(phrase: String) async throws -> Int {
        try await mutation {
            let words = phrase.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard (try? mnemonicToEntropy(mnemonic: words)) != nil else { throw CashuPaymentError("this is not a recovery phrase") }
            try prepareDirectory()
            if try words != mnemonic() {
                for o in try all() {
                    guard try await unspent(o).isEmpty else {
                        throw CashuPaymentError("this wallet holds ecash under its own phrase: spend it first")
                    }
                }
                try saveSeed(words)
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
    /// Removes what tells how the wallet was used and keeps the ecash: the phrase, unspent proofs,
    /// top-ups that may still be paid and tokens nobody claimed yet.
    func scrub() async {
        await mutation {
            var keep: [String] = []
            // A wallet that cannot be opened now is left alone, marker included: it is scrubbed when it can.
            guard let stores = try? all() else { return }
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
                // What the offline test builds left behind (a second store, receipts never swapped) keeps its mint listed.
                let unswapped = (try? await o.db.kvList(primaryNamespace: Self.kv, secondaryNamespace: "pending")) ?? []
                if !unswapped.isEmpty || FileManager.default.fileExists(atPath: file(o.mint, prefix: "offline-").path) { holds = true }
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
