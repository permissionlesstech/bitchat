//
// CashuNearby.swift
// bitchat
//
// Nearby payments over the mesh, as the Cashu wallet app speaks them
// (docs/cashu-nearby.md): the receiver asks, the payer selects it, compares
// four emojis with the other person and sends a token; the receiver swaps it
// at the mint and answers. A receiver whose mint does not answer asks for
// ecash with device evidence instead and keeps it until it can be swapped
// (docs/cashu-attestation.md). One object for the app, so a payment from a
// private chat also arrives while the wallet is closed.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Observation

@MainActor @Observable
final class CashuNearby {
    static let shared = CashuNearby()

    /// What a payment needs from the wallet. Tests put their own in.
    struct Wallet {
        /// Empty until the wallet has been used: before that no mint hears from this device.
        var mints: @Sendable () async -> [String] = { CashuWallet.shared.exists ? await CashuWallet.shared.mints() : [] }
        var balances: @Sendable () async -> [String: Int] = {
            Dictionary(((try? await CashuWallet.shared.summary())?.mints ?? []).map { ($0.url, $0.balance) }, uniquingKeysWith: { $1 })
        }
        var reachable: @Sendable (String) async -> Bool = { await CashuWallet.shared.reachable($0) }
        var terms: @Sendable (String) -> (mint: String, sat: Bool, amount: Int)? = { CashuWallet.tokenTerms($0) }
        var receive: @Sendable (_ token: String, _ from: String) async throws -> Int = { try await CashuWallet.shared.receiveToken($0, from: $1) }
        var create: @Sendable (_ amount: Int, _ mint: String, _ peer: String) async throws -> String = {
            try await CashuWallet.shared.createToken(amount: $0, mint: $1, peer: $2)
        }
        var takeBack: @Sendable (String) async -> Bool = { await CashuWallet.shared.takeBack($0) }

        // Without the mint (docs/cashu-attestation.md).
        var offlineSending: @Sendable () -> Bool = { CashuWallet.shared.offlineSending }
        /// The evidence formats this device can make.
        var formats: @Sendable () -> [String] = { CashuDeviceAttestor.isSupported ? [CashuEvidence.apple] : [] }
        /// Deletes proofs worth exactly the amount and returns them sealed with evidence. `go` is asked last, before the delete.
        var sendOffline: @Sendable (_ amount: Int, _ mints: [String], _ id: String, _ att: CashuAttOption, _ peer: String,
                                    _ go: @escaping @Sendable () async -> Bool) async throws -> (key: Data, payload: String) = {
            try await CashuNearby.sealed(amount: $0, mints: $1, id: $2, att: $3, peer: $4, go: $5)
        }
        /// What a request can ask for while no mint answers: the mints whose keys are cached, the evidence
        /// formats that can be verified now and what the wallet still takes on evidence alone.
        var offlineTerms: @Sendable () async -> (mints: [String], formats: [String], max: Int) = {
            guard CashuWallet.shared.exists else { return ([], [], 0) }
            // Android evidence needs a fresh revocation list.
            var formats = [CashuEvidence.apple]
            if (try? CashuRevocations.load()?.check(serialNumbers: [], now: Date())) != nil { formats.insert(CashuEvidence.android, at: 0) }
            return (await CashuWallet.shared.offlineMints(), formats, await CashuWallet.shared.headroom())
        }
        /// Keeps a payment that came with evidence; returns the receipt's amount and status, or throws `Refused`.
        var keep: @Sendable (_ payload: CashuPayload, _ att: CashuAttOption, _ id: String, _ from: String, _ mints: [String]) async throws -> (amount: Int, status: UInt8) = {
            try await CashuWallet.shared.receiveOffline($0, att: $1, id: $2, from: $3, asked: $4)
        }
    }

    /// A payment with evidence that is not valid money, with the reason its receipt carries.
    struct Refused: Error {
        let reason: UInt8
    }

    /// Seconds. The wallet app's values; tests shorten them.
    struct Timing {
        var offer = 12.0, offerRetry = 2.0, quiet = 10.0
        var receipt = 15.0, tokenRetry = 3.5
        var verify = 2.0, verifyStale = 10.0, payerStale = 60.0
        var repeatGap = 0.35
        var rebroadcast = 3.5, stale = 25.0
        var direct = 120.0
    }

    enum Hidden: String { case closed, mint, bluetooth }

    enum Receiving: Equatable {
        case waiting, connected(String), checking(String, [CashuNearbyEmoji]), matched(String), settling, failed
    }

    /// A payment request seen nearby.
    struct Entry: Identifiable, Equatable {
        let id: String
        let peer: PeerID
        let name: String
        let request: CashuNearbyRequest
        var seen = Date()
    }

    /// The payment this device is making.
    struct Payment: Equatable {
        enum Phase { case connecting, checking, amount, sending }
        let id: String
        let peer: PeerID
        let name: String
        var phase = Phase.connecting
        var emojis: [CashuNearbyEmoji] = []
        /// The request the receiver confirmed over the Noise session.
        var request: CashuNearbyRequest?
        fileprivate var direct = false
        /// The receiver's key as its broadcast named it.
        fileprivate var announcedKey: String?
        fileprivate var matched: Bool?
        fileprivate var amount: Int?
        fileprivate var receipt: CashuNearbyMessage?
        fileprivate var stoppedByPeer = false
        fileprivate var tokenOut = false
        fileprivate var left = false
        /// The session the `select` went over and the nonce committed to there.
        fileprivate var hash: Data?
        fileprivate var nonce: Data?
        /// The receiver answered over that session; for an emoji check with its nonce.
        fileprivate var answered = false
        fileprivate var theirNonce: Data?
        fileprivate var heard = Date.distantPast
    }

    struct Outcome: Equatable {
        enum Result: Equatable {
            case paid, rejected(UInt8), unconfirmed, stopped(byMe: Bool), failed(String)
            /// A payment with evidence: kept by the receiver and counted, kept and not counted yet, or refused and gone.
            case pending, uncounted, lost(UInt8)
            /// The receiver has no internet and nothing was debited: offline sending is off, the amount is over its limit, no evidence it can check.
            case needsOptIn, overLimit(Int), noEvidence
        }
        var result: Result
        var amount = 0
        /// Whether the token came back: "true", "later" (at the next sync) or "false" (none was out, or it stays out).
        var takenBack = "false"

        /// The money reached the receiver for good: the wallet shows these with a checkmark.
        var good: Bool { result == .paid || result == .pending }

        /// What the payer reads.
        func words(_ name: String) -> String {
            switch result {
            case .paid: "paid \(walletSats(amount)) sat to \(name)"
            case .unconfirmed: "sent \(walletSats(amount)) sat to \(name), not confirmed yet"
            case .pending: "paid \(walletSats(amount)) sat to \(name). They settle it when they are online."
            case .uncounted: "sent \(walletSats(amount)) sat to \(name). They count it once their mint confirms it."
            case .lost: "\(name) refused the payment. It was already sent and cannot be taken back."
            case .needsOptIn: "\(name) has no internet. Turn on offline sending in the wallet to pay them."
            case .overLimit(let most): "\(name) has no internet and takes at most \(walletSats(most)) sat right now."
            case .noEvidence: "\(name) has no internet and this device can't prove itself to them right now."
            case .stopped(let byMe): byMe ? "Stopped. Nothing was sent." : "They said the emojis didn't match. Nothing was sent."
            case .failed(let text): text
            case .rejected where takenBack == "later": "\(name) did not take the payment. The ecash returns to your wallet at the next sync."
            case .rejected where takenBack == "false": "Could not connect to \(name). Is their request still open?"
            case .rejected(5): "\(name) could not claim the payment. The ecash is back in your wallet."
            case .rejected: "\(name) did not take the payment. The ecash is back in your wallet."
            }
        }

        var debugLine: String {
            let text = switch result {
            case .paid: "paid"
            case .rejected(let code), .lost(let code): "rejected:\(code)"
            case .unconfirmed: "unconfirmed"
            case .pending: "pending"
            case .uncounted: "uncounted"
            case .needsOptIn: "refused:optin"
            case .overLimit: "refused:limit"
            case .noEvidence: "refused:evidence"
            case .stopped(let byMe): "stopped:\(byMe ? "me" : "them")"
            case .failed(let text): "failed:\(text)"
            }
            return "nearby pay result=\(text) amount=\(amount) takenBack=\(takenBack)"
        }
    }

    private struct Open {
        let request: CashuNearbyRequest
        let creq: String
        /// A request made for a direct `SELECT` is for the Noise key that asked.
        var key: Data?
        var made = Date()
        /// Once it has asked for evidence: the secret of its `att` key, and the request as it last asked.
        var secret: Data?
        var asked: CashuNearbyRequest?
    }

    // MARK: - State

    @ObservationIgnored var mesh: Transport?
    @ObservationIgnored var wallet = Wallet()
    @ObservationIgnored var timing = Timing()
    /// A line for the private chat with a peer: a payment made with `/pay` has no wallet sheet to show it.
    @ObservationIgnored var chatLine: ((PeerID, String) -> Void)?
    var bluetoothOff = false

    /// Why the Nearby request is not on air; nil while it is.
    private(set) var hidden: Hidden? = .closed
    /// What the Nearby request takes on evidence while no mint answers; nil while it asks for a token.
    private(set) var offlineLimit: Int?
    /// The last payment that got no receipt in time: a late "rejected" still brings its token back.
    private var unconfirmed: (id: String, peer: PeerID, token: String)?
    private(set) var receiving = Receiving.waiting
    /// The notice of a payment that arrived for the Nearby request, until the wallet screen has shown it.
    var arrived: (words: String, good: Bool)?
    private(set) var list: [Entry] = []
    private(set) var payment: Payment?
    /// DEBUG builds: a state shown for a screenshot. Nothing is sent and nothing is paid.
    private(set) var preview: String?

    @ObservationIgnored private var asking: Task<Void, Never>?
    @ObservationIgnored private var open: Open?
    @ObservationIgnored private var direct: [String: Open] = [:]
    @ObservationIgnored private var payer: PeerID?
    /// Per payer of the open request: the session its `select` came over, the commitment it made there and our nonce for it.
    @ObservationIgnored private var selected: [PeerID: (hash: Data, commit: Data?, nonce: Data?)] = [:]
    @ObservationIgnored private var verifying: (peer: PeerID, hash: Data, last: Date)?
    @ObservationIgnored private var watchdog: Task<Void, Never>?
    /// The token being swapped, as request id and token hash.
    @ObservationIgnored private var settling: String?
    @ObservationIgnored private var receipts: [String: CashuNearbyMessage] = [:]
    @ObservationIgnored private var pruning: Task<Void, Never>?

    private var radio: MeshCashuPaying? { mesh as? MeshCashuPaying }
    private var isPreview: Bool { preview != nil }

    private func nickname(_ peer: PeerID) -> String { mesh?.peerNickname(peerID: peer) ?? "anon" }
    private func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000)) }
    private static func newID() -> String { Data((0..<8).map { _ in UInt8.random(in: 0...255) }).hexEncodedString() }

    private func send(_ type: NoisePayloadType, _ kind: CashuNearbyMessage.Kind, _ message: CashuNearbyMessage, to peer: PeerID) {
        guard let body = message.encode(kind) else { return }
        radio?.sendCashuPayload(type, body, to: peer)
    }

    /// Answers and stops go out three times, each encrypted anew: one lost frame must not stall a payment.
    private func thrice(_ send: @escaping @MainActor () -> Void, then: (@MainActor () -> Void)? = nil) {
        send()
        Task { [self] in
            for _ in 0..<2 {
                await pause(timing.repeatGap)
                send()
            }
            then?()
        }
    }

    /// Our mints that answer right now, in the wallet's order. The wallet reuses an answer for 10 s.
    private func reachableMints() async -> [String] {
        let mints = Array(await wallet.mints().prefix(CashuWallet.maxRequestMints))
        let reachable = wallet.reachable
        return await withTaskGroup(of: String?.self) { group in
            for mint in mints { group.addTask { await reachable(mint) ? mint : nil } }
            var online = Set<String>()
            for await mint in group { if let mint { online.insert(mint) } }
            return mints.filter(online.contains)
        }
    }

    /// What this device asks for right now: the mints that answer, or with `att` the ones whose ecash it
    /// can check without them. nil: it cannot be paid. `secret` is the key the request already has.
    private func requestTerms(secret: Data?) async -> (mints: [String], att: CashuAttOption?, secret: Data?)? {
        let mints = await reachableMints()
        if !mints.isEmpty { return (mints, nil, secret) }
        let offline = await wallet.offlineTerms()
        guard !offline.mints.isEmpty, !offline.formats.isEmpty, offline.max > 0,
              let secret = secret ?? (try? CashuEnvelope.randomBytes(32)), let k = try? CashuEnvelope.publicKey(secret) else { return nil }
        return (offline.mints, CashuAttOption(k: k.hexEncodedString(), f: offline.formats, mx: offline.max), secret)
    }

    /// The peer repeats its `stopped`. A session dropped before the repeats pass makes the mesh answer
    /// them with a recovery handshake, which collides with the peer's own reset.
    private func dropSessionAfterRepeats(_ peer: PeerID) {
        let hash = radio?.noiseHandshakeHash(for: peer)
        Task { [self] in
            await pause(timing.repeatGap * 3)
            if radio?.noiseHandshakeHash(for: peer) == hash { radio?.clearNoiseSession(for: peer) }
        }
    }

    /// The wallet app makes a new session for each payment and never answers a handshake. bitchat revalidates
    /// a session it kept when the peer returns, and while that runs the wallet's own handshake can go unanswered.
    private func forget(_ peer: PeerID) {
        if mesh?.peerCapabilities(peer).contains(.cashuNearby) != true { dropSessionAfterRepeats(peer) }
    }

    /// A payment has one waiter and its answers arrive on this actor, so a short sleep is all the signalling it needs.
    private func wait(_ limit: Double, every: Double, until done: () -> Bool, retry: () -> Void) async -> Bool {
        let start = Date()
        var next = every
        while !done() {
            let waited = Date().timeIntervalSince(start)
            guard waited < limit else { return false }
            if waited >= next {
                retry()
                next += every
            }
            await pause(min(0.05, every / 4))
        }
        return true
    }

    // MARK: - Being paid

    /// Opens the Nearby request, replacing the one before. It is on air while Bluetooth is on and the mint
    /// answers, or the wallet can take a payment on evidence.
    func ask(amount: Int?) {
        guard !isPreview else { return }
        stopAsking()
        receiving = .waiting
        asking = Task { [weak self] in
            while !Task.isCancelled, let self {
                await self.broadcast(amount: amount)
                await self.pause(self.timing.rebroadcast)
            }
        }
    }

    func stopAsking() {
        guard !isPreview else { return }
        asking?.cancel()
        asking = nil
        hide(.closed)
    }

    private func hide(_ reason: Hidden) {
        if let id = open?.request.id, let body = CashuNearbyMessage(id: id).encode(.cancel) {
            thrice { [weak self] in self?.radio?.broadcastCashu(.cashuPaymentCancel, payload: body) }
            open = nil
            selected = [:]
            offlineLimit = nil
            endCheck()
        }
        guard hidden != reason else { return }
        hidden = reason
        cashuDebugLog("nearby hidden reason=\(reason.rawValue)")
    }

    private func broadcast(amount: Int?) async {
        guard let mesh else { return }
        // A receiver that cannot reach a mint cannot swap there, so it asks only for the mints that answer.
        let terms = bluetoothOff ? nil : await requestTerms(secret: open?.secret)
        guard !Task.isCancelled else { return }
        guard let terms else { return hide(bluetoothOff ? .bluetooth : .mint) }
        if open?.request.mints != terms.mints || open?.request.att != terms.att {
            let request = CashuNearbyRequest(id: open?.request.id ?? Self.newID(), amount: amount, singleUse: true, mints: terms.mints,
                                             noiseKey: mesh.noiseStaticPublicKeyData().hexEncodedString(),
                                             signingKey: mesh.noiseSigningPublicKeyData().hexEncodedString(), att: terms.att)
            if open == nil || (open?.request.att == nil) != (terms.att == nil) {
                hidden = nil
                cashuDebugLog("nearby visible id=\(request.id) amount=\(amount.map(String.init) ?? "any")" + (terms.att.map { " offline=\($0.mx ?? 0)" } ?? ""))
            }
            offlineLimit = terms.att?.mx
            // A payer that was offered `att` may still answer it after the mint is back.
            open = Open(request: request, creq: request.encoded, secret: terms.secret, asked: terms.att == nil ? open?.asked : request)
        }
        guard settling == nil, let open, let body = CashuNearbyMessage(id: open.request.id, text: open.creq).encode(.request) else { return }
        radio?.broadcastCashu(.cashuPaymentRequest, payload: body)
    }

    /// The request a token or `SELECT` names, if it is open for this peer.
    private func openRequest(_ id: String, from peer: PeerID) -> (open: Open, direct: Bool)? {
        if let open, open.request.id == id { return (open, false) }
        if let made = direct[id], Date().timeIntervalSince(made.made) < timing.direct, made.key == mesh?.noiseSessionPublicKeyData(for: peer) {
            return (made, true)
        }
        return nil
    }

    private func sendReceipt(_ receipt: CashuNearbyMessage, to peer: PeerID) {
        let status = switch receipt.status {
        case CashuNearbyMessage.accepted: "accepted"
        case CashuNearbyMessage.pending: "pending"
        case CashuNearbyMessage.unconfirmed: "uncounted"
        default: "rejected:\(receipt.reason ?? 0)"
        }
        cashuDebugLog("nearby receipt \(status) id=\(receipt.id) to=\(peer.id)")
        thrice { [weak self] in self?.send(.cashuReceipt, .receipt, receipt, to: peer) }
        forget(peer)
    }

    private func reject(_ id: String, _ reason: UInt8, to peer: PeerID) {
        sendReceipt(CashuNearbyMessage(id: id, status: CashuNearbyMessage.rejected, reason: reason), to: peer)
    }

    /// The payer already chose us in a private chat: make a request for that one payment.
    private func offerDirect(_ id: String, to peer: PeerID) async {
        guard let mesh, let key = mesh.noiseSessionPublicKeyData(for: peer) else { return }
        direct = direct.filter { Date().timeIntervalSince($0.value.made) < timing.direct }
        if direct[id] == nil {
            let terms = await requestTerms(secret: nil)
            guard direct.count < 64, id != open?.request.id, let terms else {
                return reject(id, 1, to: peer)
            }
            let request = CashuNearbyRequest(id: id, singleUse: true, mints: terms.mints,
                                             noiseKey: mesh.noiseStaticPublicKeyData().hexEncodedString(),
                                             signingKey: mesh.noiseSigningPublicKeyData().hexEncodedString(), att: terms.att)
            direct[id] = direct[id] ?? Open(request: request, creq: request.encoded, key: key, secret: terms.secret, asked: terms.att == nil ? nil : request)
        }
        guard let made = direct[id], made.key == key else { return reject(id, 1, to: peer) }
        send(.cashuOffer, .offer, CashuNearbyMessage(id: id, text: made.creq), to: peer)
    }

    /// A payer that connected or matched and then went away without a word: the screen goes back to waiting.
    /// A token that still comes is taken.
    private func awaitPayer() {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            guard let self else { return }
            await self.pause(self.timing.payerStale)
            guard !Task.isCancelled else { return }
            switch self.receiving {
            case .connected, .matched: self.endCheck()
            default: break
            }
        }
    }

    private func endCheck() {
        verifying = nil
        payer = nil
        watchdog?.cancel()
        if receiving != .settling, receiving != .failed { receiving = .waiting }
    }

    /// The receiver says the emojis differ: nothing will be sent, and the next attempt shows new ones.
    func refuseCheck() {
        guard !isPreview, let check = verifying, let id = open?.request.id else { return }
        let stopped = CashuNearbyMessage(id: id, status: CashuNearbyMessage.stopped)
        thrice({ [weak self] in self?.send(.cashuVerify, .verify, stopped, to: check.peer) },
               then: { [weak self] in self?.radio?.clearNoiseSession(for: check.peer) })
        endCheck()
    }

    private func verify(_ message: CashuNearbyMessage, from peer: PeerID) {
        guard settling == nil, let hash = radio?.noiseHandshakeHash(for: peer) else { return }
        switch message.status {
        case CashuNearbyMessage.started:
            if case .matched = receiving, payer == peer { return }
            if let check = verifying, check.peer != peer, Date().timeIntervalSince(check.last) < timing.verifyStale { return }
            // Only for the nonce the payer committed to on this session before it saw ours. Both values are public by now.
            guard let known = selected[peer], known.hash == hash, let commit = known.commit, let ours = known.nonce, let theirs = message.sas,
                  CashuNearbyEmoji.commitment(handshakeHash: hash, id: message.id, payerNonce: theirs) == commit else { return }
            let fresh = verifying?.peer != peer || verifying?.hash != hash
            verifying = (peer, hash, Date())
            guard fresh else { return }
            payer = peer
            let emojis = CashuNearbyEmoji.code(handshakeHash: hash, id: message.id, payerNonce: theirs, receiverNonce: ours)
            cashuDebugLog("nearby verify started from=\(peer.id)")
            cashuDebugLog("nearby emojis \(emojis.map(\.label).joined(separator: ",")) role=receiver")
            receiving = .checking(nickname(peer), emojis)
            watchdog?.cancel()
            watchdog = Task { [weak self] in
                while !Task.isCancelled, let self, let check = self.verifying {
                    // The payer went away without a word.
                    if Date().timeIntervalSince(check.last) >= self.timing.verifyStale {
                        self.radio?.clearNoiseSession(for: check.peer)
                        return self.endCheck()
                    }
                    await self.pause(self.timing.verifyStale / 4)
                }
            }
        case CashuNearbyMessage.matched:
            guard verifying?.peer == peer else { return }
            cashuDebugLog("nearby verify matched from=\(peer.id)")
            verifying = nil
            receiving = .matched(nickname(peer))
            awaitPayer()
        default:
            guard verifying?.peer == peer || payer == peer else { return }
            cashuDebugLog("nearby verify stopped from=\(peer.id)")
            dropSessionAfterRepeats(peer)
            endCheck()
        }
    }

    private func take(_ message: CashuNearbyMessage, from peer: PeerID) {
        guard let body = message.text ?? message.payload else { return }
        let hash = Data(body.utf8).sha256Hash().hexEncodedString()
        let key = message.id + ":" + hash
        // The payer repeats the token until it hears a receipt: the same answer again, or silence while the swap runs.
        if let known = receipts[key] { return sendReceipt(known, to: peer) }
        if settling == key { return }
        guard let (found, isDirect) = openRequest(message.id, from: peer) else { return reject(message.id, 1, to: peer) }
        let request = found.request
        let terms = message.text.flatMap(wallet.terms)
        // Evidence is read only for a request that asked for it, with that request's key.
        let sealed: (payload: CashuPayload, att: CashuAttOption, mints: [String])? = {
            guard let c = message.payload, let sender = message.key, let secret = found.secret, let asked = found.asked, let att = asked.att,
                  let payload = try? JSONDecoder().decode(CashuPayload.self, from: CashuEnvelope.open(c, from: sender, secret: secret)) else { return nil }
            return (payload, att, asked.mints)
        }()
        guard terms != nil || sealed != nil else { return reject(message.id, 3, to: peer) }
        guard settling == nil else { return reject(message.id, 2, to: peer) }
        settling = key
        let name = nickname(peer)
        if isDirect {
            direct[message.id] = nil
        } else {
            // A token is the payer's word that the emojis matched.
            verifying = nil
            receiving = .settling
        }
        Task { [self] in
            var receipt = CashuNearbyMessage(id: message.id, status: CashuNearbyMessage.rejected, reason: 4)
            var amount: Int?
            if let sealed {
                do {
                    // Valid money is kept whatever its amount: the payer has already deleted it.
                    let kept = try await wallet.keep(sealed.payload, sealed.att, hash, name, sealed.mints)
                    amount = kept.amount
                    receipt = CashuNearbyMessage(id: message.id, status: kept.status, amount: kept.amount > 0 ? kept.amount : nil)
                } catch {
                    receipt.reason = (error as? Refused)?.reason ?? 3
                }
            } else if let terms, let token = message.text, terms.sat, request.mints.contains(terms.mint), terms.amount >= request.amount ?? 1 {
                do {
                    let received = try await wallet.receive(token, name)
                    amount = received
                    receipt = CashuNearbyMessage(id: message.id, status: CashuNearbyMessage.accepted, amount: received > 0 ? received : nil)
                } catch {
                    receipt.reason = 5
                }
            }
            settling = nil
            // shortcut: all receipts of the last 32 payments are forgotten at once; an older token repeated then reads "request not open". Evict one by one if that is ever seen.
            if receipts.count >= 32 { receipts = [:] }
            receipts[key] = receipt
            sendReceipt(receipt, to: peer)
            guard let amount else {
                if !isDirect, open?.request.id == message.id { receiving = .failed }
                return
            }
            let (state, words) = switch receipt.status {
            case CashuNearbyMessage.pending: (" state=pending", "received \(walletSats(amount)) sat from \(name), settles when online")
            case CashuNearbyMessage.unconfirmed: (" state=uncounted", "\(walletSats(amount)) sat from \(name), not counted until the mint settles it")
            default: ("", "received \(walletSats(amount)) sat from \(name)")
            }
            cashuDebugLog("nearby received \(amount) from=\(name) id=\(message.id)\(state)")
            let good = receipt.status != CashuNearbyMessage.unconfirmed
            if isDirect {
                chatLine?(peer, (good ? "✓ " : "") + words)
            } else if open?.request.id == message.id {
                receiving = .waiting
                stopAsking()
                arrived = (words, good)
            }
        }
    }

    // MARK: - Paying

    /// Pays a request from the nearby list. The emoji check and the amount are answered with `answerCheck` and `confirm`.
    func pay(_ entry: Entry) async -> Outcome {
        var payment = Payment(id: entry.id, peer: entry.peer, name: entry.name)
        payment.announcedKey = entry.request.noiseKey
        let outcome = await run(payment)
        // A late receipt still needs the session.
        if outcome.result != .unconfirmed { forget(entry.peer) }
        return outcome
    }

    /// Pays the person of a private chat: no broadcast and no emoji check, the peer makes a request for this payment.
    func pay(_ amount: Int, to peer: PeerID) async -> Outcome {
        var payment = Payment(id: Self.newID(), peer: peer.toShort(), name: nickname(peer.toShort()))
        payment.direct = true
        payment.amount = amount
        return await run(payment)
    }

    func answerCheck(match: Bool) {
        guard !isPreview, payment?.phase == .checking, !match || payment?.emojis.isEmpty == false else { return }
        payment?.matched = match
    }

    func confirm(amount: Int) {
        guard !isPreview, payment?.phase == .amount, amount > 0 else { return }
        payment?.amount = amount
    }

    /// The user left the payment. Past the point where the token went out this changes nothing.
    func leavePayment() {
        guard !isPreview else { return }
        payment?.left = true
    }

    private func run(_ start: Payment) async -> Outcome {
        guard !isPreview, payment == nil, let mesh, let radio else { return Outcome(result: .failed("Another payment is under way.")) }
        payment = start
        defer { payment = nil }
        let (id, peer, name) = (start.id, start.peer, start.name)
        let unreachable = Outcome(result: .failed("Could not connect to \(name). Is their request still open?"))
        var gone: Bool { payment?.left == true || payment?.stoppedByPeer == true }
        var stopped: Outcome { Outcome(result: payment?.receipt.map { .rejected($0.reason ?? 0) } ?? .stopped(byMe: payment?.stoppedByPeer != true)) }

        // Choosing a receiver runs a new handshake: a session takes one commitment, and the wallet app
        // checks emojis only on a young one. `/pay` in a private chat has no check and keeps its session.
        let offered = await reach(fresh: !start.direct)
        if payment?.left == true { return stopped }
        if let refused = payment?.receipt { return Outcome(result: .rejected(refused.reason ?? 0)) }
        guard offered, let request = payment?.request else { return unreachable }
        // The receiver has no internet. Nothing has left the wallet yet, so these refusals cost nothing.
        if let att = request.att {
            // Evidence says this device cannot recreate what it sends. Under the recovery phrase it could.
            guard wallet.offlineSending() else { return Outcome(result: .needsOptIn) }
            guard !Set(att.f).isDisjoint(with: wallet.formats()) else { return Outcome(result: .noEvidence) }
        }

        let balances = await wallet.balances()
        let accepted = request.mints.isEmpty ? Array(balances.keys) : request.mints.map(CashuProtocol.canonicalMintURL)
        guard let mint = accepted.filter({ balances[$0] != nil }).max(by: { balances[$0] ?? 0 < balances[$1] ?? 0 }) else {
            let hosts = request.mints.map(walletHost).joined(separator: ", ")
            return Outcome(result: .failed("\(name) takes ecash from \(hosts). Your wallet has none of these mints."))
        }

        if !start.direct {
            payment?.phase = .checking
            let status = { CashuNearbyMessage(id: id, status: $0) }
            let show = { [self] in
                // The emojis are one session's. A new handshake while checking asks again, and they come with its offer.
                guard payment?.answered == true, let hash = payment?.hash, hash == radio.noiseHandshakeHash(for: peer),
                      let mine = payment?.nonce, let theirs = payment?.theirNonce else {
                    mesh.triggerHandshake(with: peer)
                    return select()
                }
                if payment?.emojis.isEmpty == true {
                    let emojis = CashuNearbyEmoji.code(handshakeHash: hash, id: id, payerNonce: mine, receiverNonce: theirs)
                    payment?.emojis = emojis
                    cashuDebugLog("nearby emojis \(emojis.map(\.label).joined(separator: ",")) role=payer")
                }
                send(.cashuVerify, .verify, CashuNearbyMessage(id: id, status: CashuNearbyMessage.started, sas: mine), to: peer)
            }
            show()
            _ = await wait(.infinity, every: timing.verify, until: { payment?.matched != nil || gone }, retry: show)
            if payment?.stoppedByPeer == true {
                dropSessionAfterRepeats(peer)
                return stopped
            }
            guard payment?.matched == true, payment?.left != true else {
                thrice({ [weak self] in self?.send(.cashuVerify, .verify, status(CashuNearbyMessage.stopped), to: peer) },
                       then: { radio.clearNoiseSession(for: peer) })
                return Outcome(result: .stopped(byMe: true))
            }
            thrice { [weak self] in self?.send(.cashuVerify, .verify, status(CashuNearbyMessage.matched), to: peer) }
            payment?.phase = .amount
            _ = await wait(.infinity, every: .infinity, until: { payment?.amount != nil || gone }) {}
            if gone {
                if payment?.stoppedByPeer == true { dropSessionAfterRepeats(peer) }
                return stopped
            }
        }

        guard let amount = payment?.amount, request.amount == nil || request.amount == amount else {
            return Outcome(result: .failed("\(name) asks for a different amount."))
        }
        // A receiver that went quiet may have dropped the session, and a token sent into that is lost: ask again first.
        if Date().timeIntervalSince(payment?.heard ?? .distantPast) > timing.quiet, !(await reach(fresh: false)) {
            if let refused = payment?.receipt { return Outcome(result: .rejected(refused.reason ?? 0), amount: amount) }
            return gone ? stopped : unreachable
        }
        // The ecash goes to the key that was checked, over the session that holds it.
        guard request.noiseKey == mesh.noiseSessionPublicKeyData(for: peer)?.hexEncodedString() else { return unreachable }
        if let refused = payment?.receipt { return Outcome(result: .rejected(refused.reason ?? 0), amount: amount) }
        payment?.phase = .sending
        if let att = request.att {
            let most = min(att.mx ?? .max, CashuWallet.maxOfflineAmount)
            if amount > most { return Outcome(result: .overLimit(most), amount: amount) }
            if let expires = att.exp, Int64(Date().timeIntervalSince1970) >= expires {
                return Outcome(result: .failed("the receiver's request expired — try again"), amount: amount)
            }
            let sealed: (key: Data, payload: String)
            do {
                sealed = try await wallet.sendOffline(amount, accepted, id, att, name) { @MainActor [weak self] in
                    self?.payment?.receipt == nil && self?.payment?.stoppedByPeer != true
                }
            } catch is CancellationError {
                // Stopped or refused while the evidence was made: nothing was deleted.
                let result: Outcome.Result = payment?.receipt.map { .rejected($0.reason ?? 0) } ?? .stopped(byMe: false)
                return Outcome(result: result, amount: amount)
            } catch is CashuAttestationError {
                return Outcome(result: .noEvidence, amount: amount)
            } catch {
                return Outcome(result: .failed(error.localizedDescription), amount: amount)
            }
            // The proofs are deleted and nothing is written down: the message is repeated from memory, and nothing comes back.
            let evidence = CashuNearbyMessage(id: id, key: sealed.key, payload: sealed.payload)
            let sendEvidence = { [self] in send(.cashuToken, .token, evidence, to: peer) }
            payment?.tokenOut = true
            sendEvidence()
            guard await wait(timing.receipt, every: timing.tokenRetry, until: { payment?.receipt != nil }, retry: sendEvidence),
                  let receipt = payment?.receipt else { return Outcome(result: .unconfirmed, amount: amount) }
            if receipt.status != CashuNearbyMessage.rejected { list.removeAll { $0.id == id && $0.peer == peer } }
            let result: Outcome.Result = switch receipt.status {
            case CashuNearbyMessage.accepted: .paid
            case CashuNearbyMessage.pending: .pending
            case CashuNearbyMessage.unconfirmed: .uncounted
            default: .lost(receipt.reason ?? 0)
            }
            return Outcome(result: result, amount: amount)
        }
        let token: String
        do { token = try await wallet.create(amount, mint, name) } catch {
            return Outcome(result: .failed(error.localizedDescription), amount: amount)
        }
        // Stopped or refused while the token was made: it never leaves.
        let early = payment?.receipt
        guard early == nil, payment?.stoppedByPeer != true, CashuNearbyMessage(id: id, text: token).encode(.token) != nil else {
            let back = await wallet.takeBack(token) ? "true" : "later"
            let result: Outcome.Result = early.map { .rejected($0.reason ?? 0) } ?? (payment?.stoppedByPeer == true ? .stopped(byMe: false) : .failed("This amount makes a token too long to send."))
            return Outcome(result: result, amount: amount, takenBack: back)
        }
        let sendToken = { [self] in send(.cashuToken, .token, CashuNearbyMessage(id: id, text: token), to: peer) }
        payment?.tokenOut = true
        sendToken()
        guard await wait(timing.receipt, every: timing.tokenRetry, until: { payment?.receipt != nil }, retry: sendToken),
              let receipt = payment?.receipt else {
            unconfirmed = (id, peer, token)
            return Outcome(result: .unconfirmed, amount: amount)
        }
        if receipt.status == CashuNearbyMessage.accepted {
            list.removeAll { $0.id == id && $0.peer == peer }
            return Outcome(result: .paid, amount: amount)
        }
        // A receiver that answered "not claimed" may still hold the token: swap as soon as possible.
        return Outcome(result: .rejected(receipt.reason ?? 0), amount: amount, takenBack: await wallet.takeBack(token) ? "true" : "later")
    }

    /// The receiver's request, confirmed over the Noise session. Accepted only if it is bound to that session and to the announce.
    private func offer(_ message: CashuNearbyMessage, from peer: PeerID) {
        guard let current = payment, current.peer == peer, current.id == message.id,
              let request = CashuNearbyRequest(message.text ?? ""), request.id == message.id, request.unit ?? "sat" == "sat",
              let key = request.noiseKey, key == mesh?.noiseSessionPublicKeyData(for: peer)?.hexEncodedString(),
              current.announcedKey == nil || current.announcedKey == key,
              // The answer to the `select` of this session. An emoji check needs the receiver's nonce, and it stays the same.
              current.hash != nil, current.hash == radio?.noiseHandshakeHash(for: peer), current.direct || message.sas != nil,
              current.theirNonce == nil || current.theirNonce == message.sas,
              // A repeat says the receiver is still there: it cannot change what was confirmed.
              current.request == nil || current.request == request else { return }
        if let signing = request.signingKey, let announced = radio?.signingPublicKey(of: peer), signing != announced.hexEncodedString() { return }
        if current.request == nil {
            cashuDebugLog("nearby offer id=\(message.id) from=\(current.name) amount=\(request.amount.map(String.init) ?? "any") mints=\(request.mints.count)"
                          + (request.att.map { " offline=\($0.mx.map(String.init) ?? "any")" } ?? ""))
            payment?.request = request
        }
        payment?.theirNonce = message.sas
        payment?.answered = true
    }

    /// Sends the `select` for the session with the receiver as it is now. A commitment is bound to one
    /// handshake, so a new session gets a new nonce and waits for a new offer.
    private func select() {
        guard let current = payment, let hash = radio?.noiseHandshakeHash(for: current.peer) else { return }
        if current.hash != hash {
            payment?.hash = hash
            payment?.nonce = CashuNearbyEmoji.nonce()
            payment?.theirNonce = nil
            payment?.answered = false
            payment?.emojis = []
        }
        let commit = current.direct ? nil : payment?.nonce.map { CashuNearbyEmoji.commitment(handshakeHash: hash, id: current.id, payerNonce: $0) }
        send(.cashuSelect, .select, CashuNearbyMessage(id: current.id, direct: current.direct, sas: commit), to: current.peer)
    }

    /// Asks the receiver for its request until the offer comes back over the same session: over the
    /// session there is (a new one if `fresh`), then again, then over a new one.
    private func reach(fresh: Bool) async -> Bool {
        guard let mesh, let radio, let peer = payment?.peer else { return false }
        if fresh { radio.clearNoiseSession(for: peer) }
        payment?.answered = false
        mesh.triggerHandshake(with: peer)
        select()
        var rounds = 0
        _ = await wait(timing.offer, every: timing.offerRetry, until: {
            // The first `select` of a session goes out as soon as its handshake is through.
            if let hash = radio.noiseHandshakeHash(for: peer), payment?.hash != hash { select() }
            return payment?.answered == true || payment?.receipt != nil || payment?.left == true || payment?.stoppedByPeer == true
        }) {
            // Every second round starts over: the mesh does not resend a handshake that lost a frame,
            // and a session the receiver dropped never answers.
            rounds += 1
            if rounds % 2 == 0 { radio.clearNoiseSession(for: peer) }
            mesh.triggerHandshake(with: peer)
            select()
        }
        return payment?.answered == true
    }

    // MARK: - From the mesh

    /// A Noise payload of types `0x30`–`0x34` from a peer with an established session.
    func handle(_ type: NoisePayloadType, _ body: Data, from peerID: PeerID) {
        let peer = peerID.toShort()
        if payment?.peer == peer { payment?.heard = Date() }
        switch type {
        case .cashuSelect:
            guard let message = CashuNearbyMessage.decode(.select, body) else { return }
            cashuDebugLog("nearby select from=\(peer.id) direct=\(message.direct)")
            if message.direct {
                Task { [self] in await offerDirect(message.id, to: peer) }
            } else if let open, open.request.id == message.id, settling == nil {
                guard let hash = radio?.noiseHandshakeHash(for: peer) else { return }
                if selected[peer]?.hash != hash {
                    // shortcut: past 8 payers all are forgotten at once and select again. Evict one by one if a crowd is ever seen.
                    if selected.count >= 8 { selected = [:] }
                    selected[peer] = (hash, message.sas, message.sas == nil ? nil : CashuNearbyEmoji.nonce())
                }
                // A session takes one commitment: the payer cannot swap it after it has seen our nonce.
                guard let known = selected[peer], known.commit == message.sas else { return }
                send(.cashuOffer, .offer, CashuNearbyMessage(id: message.id, text: open.creq, sas: known.nonce), to: peer)
                switch receiving {
                case .waiting, .connected, .failed:
                    payer = peer
                    receiving = .connected(nickname(peer))
                    awaitPayer()
                default:
                    break
                }
            } else {
                reject(message.id, 1, to: peer)
            }
        case .cashuOffer:
            if let message = CashuNearbyMessage.decode(.offer, body) { offer(message, from: peer) }
        case .cashuVerify:
            guard let message = CashuNearbyMessage.decode(.verify, body), let status = message.status else { return }
            if let current = payment, current.peer == peer, current.id == message.id {
                // A late `stopped` after the token left changes nothing.
                guard status == CashuNearbyMessage.stopped, !current.tokenOut else { return }
                cashuDebugLog("nearby verify stopped from=\(peer.id)")
                payment?.stoppedByPeer = true
            } else if open?.request.id == message.id {
                verify(message, from: peer)
            }
        case .cashuToken:
            if let message = CashuNearbyMessage.decode(.token, body) { take(message, from: peer) }
        case .cashuReceipt:
            guard let message = CashuNearbyMessage.decode(.receipt, body) else { return }
            if let late = unconfirmed, late.peer == peer, late.id == message.id {
                // The answer to a payment we gave up waiting for: a refused token comes back.
                unconfirmed = nil
                cashuDebugLog("nearby late receipt \(message.status == CashuNearbyMessage.accepted ? "accepted" : "rejected") id=\(message.id)")
                if message.status != CashuNearbyMessage.accepted { Task { [wallet] in _ = await wallet.takeBack(late.token) } }
            }
            guard let current = payment, current.peer == peer, current.id == message.id, current.receipt == nil else { return }
            payment?.receipt = message
        default:
            break
        }
    }

    /// A signed request or cancel broadcast from a peer whose announce was verified; the keys are that announce's.
    func handleBroadcast(cancel: Bool, _ body: Data, from peerID: PeerID, name: String, noiseKey: Data, signingKey: Data) {
        let peer = peerID.toShort()
        if cancel {
            guard let message = CashuNearbyMessage.decode(.cancel, body) else { return }
            // The request being paid closed before the token left: stop here, nothing is made.
            if let current = payment, current.id == message.id, current.peer == peer, !current.tokenOut, current.receipt == nil {
                payment?.receipt = CashuNearbyMessage(id: message.id, status: CashuNearbyMessage.rejected, reason: 1)
                payment?.stoppedByPeer = true
            }
            return list.removeAll { $0.id == message.id && $0.peer == peer }
        }
        guard let message = CashuNearbyMessage.decode(.request, body),
              message.expires.map({ $0 >= Int64(Date().timeIntervalSince1970) }) ?? true,
              let request = CashuNearbyRequest(message.text ?? ""), request.id == message.id, request.unit ?? "sat" == "sat",
              request.noiseKey == noiseKey.hexEncodedString(),
              request.signingKey == nil || request.signingKey == signingKey.hexEncodedString() else { return }
        let entry = Entry(id: message.id, peer: peer, name: name, request: request)
        if let at = list.firstIndex(where: { $0.id == message.id }) {
            // An id stays with the peer that showed it first.
            if list[at].peer == peer { list[at] = entry }
            return
        }
        // One open request per receiver; 64 in all.
        list.removeAll { $0.peer == peer }
        if list.count >= 64 { list.removeFirst() }
        list.append(entry)
        cashuDebugLog("nearby request seen id=\(message.id) from=\(name)")
        guard pruning == nil else { return }
        pruning = Task { [weak self] in
            while let self, !self.list.isEmpty {
                await self.pause(1)
                let fresh = self.list.filter { Date().timeIntervalSince($0.seen) < self.timing.stale }
                if fresh.count != self.list.count { self.list = fresh }
            }
            self?.pruning = nil
        }
    }

    func peerLeft(_ peerID: PeerID) {
        let peer = peerID.toShort()
        if list.contains(where: { $0.peer == peer }) { list.removeAll { $0.peer == peer } }
        if verifying?.peer == peer || payer == peer { endCheck() }
    }

    #if DEBUG
    /// Shows one state of the Nearby screens without radio or money.
    func show(preview state: String) {
        preview = state
        let emojis = CashuNearbyEmoji.code(handshakeHash: Data(0..<32), id: "req-1", payerNonce: Data(repeating: 0x11, count: 32),
                                           receiverNonce: Data(repeating: 0x22, count: 32))
        let people: [(String, Int?)] = [("alice", 2100), ("bob", nil), ("carol", nil), ("dave", 500)]
        let entries = people.enumerated().map { index, entry in
            Entry(id: "preview\(index)", peer: PeerID(str: "000000000000000\(index)"), name: entry.0,
                  request: CashuNearbyRequest(id: "preview\(index)", amount: entry.1, att: entry.0 == "dave" ? CashuAttOption(k: "", f: []) : nil))
        }
        switch state {
        case "receive-visible": hidden = nil
        case "receive-unreachable": hidden = .mint
        case "receive-offline": (hidden, offlineLimit) = (nil, CashuWallet.maxOfflineAmount)
        case "receive-check": (hidden, receiving) = (nil, .checking("alice", emojis))
        case "receive-connected": (hidden, receiving) = (nil, .connected("alice"))
        case "receive-matched": (hidden, receiving) = (nil, .matched("alice"))
        case "receive-settling": (hidden, receiving) = (nil, .settling)
        case "arrived": arrived = ("received 2 100 sat from alice", true)
        case "send-list": list = entries
        case "send-check", "send-amount", "send-connecting", "send-sending":
            var payment = Payment(id: "preview1", peer: entries[1].peer, name: "bob")
            payment.phase = ["send-check": .checking, "send-amount": .amount, "send-sending": .sending][state] ?? .connecting
            payment.emojis = emojis
            payment.request = entries[1].request
            self.payment = payment
        default: break
        }
    }
    #endif
}

extension CashuNearby {
    /// The payer's side of a payment on evidence: the wallet picks exact proofs, this makes the evidence over
    /// them and seals both to the request's key, and the wallet deletes the proofs when it returns. Whatever
    /// is thrown before that leaves the balance untouched.
    nonisolated static func sealed(amount: Int, mints: [String], id: String, att: CashuAttOption, peer: String,
                                   go: @escaping @Sendable () async -> Bool) async throws -> (key: Data, payload: String) {
        #if os(iOS)
        guard let k = Data(hexString: att.k), att.f.contains(CashuEvidence.apple) else { throw CashuAttestationError.unsupported }
        // Enrolling needs Apple; a key enrolled within the week signs without the network.
        try? await CashuDeviceAttestor.prepare(keychain: KeychainManager())
        guard CashuDeviceAttestor.isReady(keychain: KeychainManager()) else { throw CashuAttestationError.unsupported }
        return try await CashuWallet.shared.send(amount: amount, accepted: mints, peer: peer) { mint, proofs in
            var payload = CashuPayload(id: id, mint: mint, proofs: proofs)
            let sealed: (E: String, c: String)
            do {
                let digest = try CashuAttestationVerifier.paymentDigest(k: k, secrets: proofs.map(\.secret))
                payload.att = try await CashuDeviceAttestor.evidence(digest: digest, keychain: KeychainManager())
                sealed = try CashuEnvelope.seal(try JSONEncoder().encode(payload), to: k)
            } catch {
                throw CashuAttestationError.unsupported
            }
            // A message too long to send must fail here, while the proofs still exist.
            guard let key = Data(hexString: sealed.E), CashuNearbyMessage(id: id, key: key, payload: sealed.c).encode(.token) != nil else {
                throw CashuAttestationError.unsupported
            }
            guard await go() else { throw CancellationError() }
            return (key, sealed.c)
        }
        #else
        throw CashuAttestationError.unsupported
        #endif
    }
}
