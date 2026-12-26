//
// CashuNearbyTests.swift
// bitchatTests
//
// The branches of a nearby payment (docs/cashu-nearby.md), with a mesh that
// records and a wallet that answers what the test says: no radio, no mint.
// This is free and unencumbered software released into the public domain.
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

@MainActor
struct CashuNearbyTests {
    private nonisolated static let mint = "https://mint.example"

    /// What the wallet was asked, and a gate that holds a swap open.
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var received: [String] = [], takenBack: [String] = []
        var receivedTokens: [String] { lock.withLock { received } }
        var takenBackTokens: [String] { lock.withLock { takenBack } }
        func receive(_ token: String) { lock.withLock { received.append(token) } }
        func takeBack(_ token: String) { lock.withLock { takenBack.append(token) } }
    }

    private let mesh = MockTransport()
    private let nearby = CashuNearby()
    private let calls = Calls()
    private let peer = PeerID(str: "1122334455667788")
    private let peerKey = Data(repeating: 7, count: 32)
    private let peerSigningKey = Data(repeating: 5, count: 32)
    private let swap = AsyncStream<Void>.makeStream()

    init() {
        mesh.noiseSessionKeys[peer] = peerKey
        mesh.handshakeHashes[peer] = Data(0..<32)
        mesh.announcedSigningKeys[peer] = peerSigningKey
        mesh.peerNicknames[peer] = "alice"
        mesh.capabilities[peer] = .cashuNearby
        nearby.mesh = mesh
        // Only the waits a test is about are short: a loaded machine must not end a payment early.
        nearby.timing = CashuNearby.Timing(offer: 60, offerRetry: 0.1, receipt: 60, tokenRetry: 0.1, verify: 0.05, verifyStale: 0.3,
                                           repeatGap: 0.01, rebroadcast: 0.05)
        let (calls, swap) = (calls, swap.stream)
        nearby.wallet = CashuNearby.Wallet(
            mints: { [Self.mint] },
            balances: { [Self.mint: 100] },
            reachable: { _ in true },
            // "bad…" is not a token, "other…" is from a mint the request does not name, "held…" waits for the test.
            terms: { $0.hasPrefix("bad") ? nil : ($0.hasPrefix("other") ? "https://other.example" : Self.mint, true, 21) },
            receive: { token, _ in
                calls.receive(token)
                if token.hasPrefix("held") { for await _ in swap { break } }
                if token.hasPrefix("spent") { throw CashuPaymentError("already claimed") }
                return 20
            },
            create: { amount, _, _ in "token-\(amount)" },
            takeBack: { calls.takeBack($0); return true }
        )
    }

    private func until(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
        return condition()
    }

    private func sent(_ type: NoisePayloadType, _ kind: CashuNearbyMessage.Kind, to target: PeerID? = nil) -> [CashuNearbyMessage] {
        mesh.sentCashuPayloads.filter { $0.type == type && $0.peerID == target ?? peer }.compactMap { CashuNearbyMessage.decode(kind, $0.payload) }
    }

    private func deliver(_ type: NoisePayloadType, _ kind: CashuNearbyMessage.Kind, _ message: CashuNearbyMessage, from sender: PeerID? = nil) throws {
        nearby.handle(type, try #require(message.encode(kind)), from: sender ?? peer)
    }

    private let hash = Data(0..<32)
    private let payerNonce = Data(repeating: 0x11, count: 32)
    private let receiverNonce = Data(repeating: 0x22, count: 32)

    /// A payer's `select` with its commitment; returns the nonce our offer answered with.
    private func select(_ id: String) throws -> Data {
        let before = sent(.cashuOffer, .offer).count
        try deliver(.cashuSelect, .select, CashuNearbyMessage(id: id, sas: CashuNearbyEmoji.commitment(handshakeHash: hash, id: id, payerNonce: payerNonce)))
        return try #require(sent(.cashuOffer, .offer).dropFirst(before).last?.sas)
    }

    private func started(_ id: String, nonce: Data? = nil) -> CashuNearbyMessage {
        CashuNearbyMessage(id: id, status: CashuNearbyMessage.started, sas: nonce ?? payerNonce)
    }

    /// Opens the Nearby request and returns its id.
    private func ask(amount: Int? = 21) async throws -> String {
        // The cancels of an earlier request may still be going out, so only what follows counts.
        let before = mesh.cashuBroadcasts.count
        nearby.ask(amount: amount)
        #expect(await until { nearby.hidden == nil && mesh.cashuBroadcasts.dropFirst(before).contains { $0.type == .cashuPaymentRequest } })
        let broadcast = try #require(mesh.cashuBroadcasts.dropFirst(before).last { $0.type == .cashuPaymentRequest })
        let message = try #require(CashuNearbyMessage.decode(.request, broadcast.payload))
        let request = try #require(CashuNearbyRequest(message.text ?? ""))
        #expect(request.id == message.id && request.id.count == 16 && request.amount == amount && request.unit == "sat" && request.singleUse == true)
        #expect(request.mints == [Self.mint])
        #expect(request.noiseKey == mesh.noiseStaticPublicKeyData().hexEncodedString())
        #expect(request.signingKey == mesh.noiseSigningPublicKeyData().hexEncodedString())
        return message.id
    }

    // MARK: - Receiver

    @Test func aRequestIsOnAirOnlyWhileItsMintAnswersAndANewAmountReplacesIt() async throws {
        let first = try await ask()
        let second = try await ask(amount: nil)
        #expect(first != second)
        #expect(await until { mesh.cashuBroadcasts.contains { $0.type == .cashuPaymentCancel && CashuNearbyMessage.decode(.cancel, $0.payload)?.id == first } })
        nearby.wallet.reachable = { _ in false }
        #expect(await until { nearby.hidden == .mint })
        #expect(await until { mesh.cashuBroadcasts.contains { $0.type == .cashuPaymentCancel && CashuNearbyMessage.decode(.cancel, $0.payload)?.id == second } })
        nearby.wallet.reachable = { _ in true }
        nearby.bluetoothOff = true
        #expect(await until { nearby.hidden == .bluetooth })
        nearby.stopAsking()
        #expect(nearby.hidden == .closed)
    }

    @Test func selectGetsTheOfferOfTheOpenRequestAndARejectionForAnyOther() async throws {
        let id = try await ask()
        try deliver(.cashuSelect, .select, CashuNearbyMessage(id: id))
        let offer = try #require(sent(.cashuOffer, .offer).first)
        #expect(offer.id == id && CashuNearbyRequest(offer.text ?? "")?.id == id && offer.sas == nil)
        #expect(nearby.receiving == .connected("alice"))
        // A session takes one commitment: this one came without, so one that follows gets no answer.
        try deliver(.cashuSelect, .select, CashuNearbyMessage(id: id, sas: Data(count: 32)))
        #expect(sent(.cashuOffer, .offer).count == 1)
        // A new session: the commitment is answered with a nonce, the same one every time it is repeated.
        mesh.handshakeHashes[peer] = Data(repeating: 0xEE, count: 32)
        let nonce = try select(id)
        let repeated = try select(id)
        #expect(nonce.count == 32 && repeated == nonce && sent(.cashuOffer, .offer).count == 3)
        try deliver(.cashuSelect, .select, CashuNearbyMessage(id: "closed"))
        // Every receipt goes out three times.
        #expect(await until { sent(.cashuReceipt, .receipt).count == 3 })
        #expect(sent(.cashuReceipt, .receipt).allSatisfy { $0 == CashuNearbyMessage(id: "closed", status: 2, reason: 1) })
    }

    @Test func aPayerThatConnectedOrMatchedAndWentQuietFreesTheScreen() async throws {
        let id = try await ask()
        nearby.timing.payerStale = 0.2
        _ = try select(id)
        #expect(nearby.receiving == .connected("alice"))
        #expect(await until { nearby.receiving == .waiting })
        try deliver(.cashuVerify, .verify, started(id))
        try deliver(.cashuVerify, .verify, CashuNearbyMessage(id: id, status: CashuNearbyMessage.matched))
        #expect(nearby.receiving == .matched("alice"))
        #expect(await until { nearby.receiving == .waiting })
    }

    @Test func aWalletAppsSessionIsDroppedOnceItsPaymentIsOverAndAPeersIsKept() async throws {
        let id = try await ask()
        try deliver(.cashuToken, .token, CashuNearbyMessage(id: id, text: "bad"))
        #expect(await until { sent(.cashuReceipt, .receipt).count == 3 })
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(mesh.clearedNoiseSessions.isEmpty)
        // The wallet app announces no bitchat capability.
        mesh.capabilities[peer] = []
        try deliver(.cashuToken, .token, CashuNearbyMessage(id: id, text: "bad"))
        #expect(await until { mesh.clearedNoiseSessions == [peer] })
    }

    @Test func theEmojiCheckFollowsThePayerAndGivesUpWhenItGoesQuiet() async throws {
        let id = try await ask()
        // Not for a request that is not open, not without a session, and not before a commitment.
        try deliver(.cashuVerify, .verify, started("closed"))
        try deliver(.cashuVerify, .verify, started(id), from: PeerID(str: "ffeeddccbbaa0099"))
        try deliver(.cashuVerify, .verify, started(id))
        #expect(nearby.receiving == .waiting)

        let emojis = CashuNearbyEmoji.code(handshakeHash: hash, id: id, payerNonce: payerNonce, receiverNonce: try select(id))
        // Only the nonce that was committed to opens the check.
        try deliver(.cashuVerify, .verify, CashuNearbyMessage(id: id, status: CashuNearbyMessage.started))
        try deliver(.cashuVerify, .verify, started(id, nonce: receiverNonce))
        #expect(nearby.receiving == .connected("alice"))
        try deliver(.cashuVerify, .verify, started(id))
        #expect(nearby.receiving == .checking("alice", emojis))
        try deliver(.cashuVerify, .verify, CashuNearbyMessage(id: id, status: CashuNearbyMessage.matched))
        #expect(nearby.receiving == .matched("alice"))

        // Stopped by the payer: the session goes once its repeats have passed, so the next attempt shows other emojis.
        try deliver(.cashuVerify, .verify, CashuNearbyMessage(id: id, status: CashuNearbyMessage.stopped))
        #expect(nearby.receiving == .waiting && mesh.clearedNoiseSessions.isEmpty)
        #expect(await until { mesh.clearedNoiseSessions == [peer] })

        // Stopped by us: the payer hears it three times, then the session goes.
        try deliver(.cashuVerify, .verify, started(id))
        nearby.refuseCheck()
        #expect(nearby.receiving == .waiting)
        #expect(await until { mesh.clearedNoiseSessions.count == 2 })
        #expect(sent(.cashuVerify, .verify) == Array(repeating: CashuNearbyMessage(id: id, status: CashuNearbyMessage.stopped), count: 3))

        // A payer that goes quiet is given up on.
        try deliver(.cashuVerify, .verify, started(id))
        #expect(nearby.receiving == .checking("alice", emojis))
        #expect(await until { nearby.receiving == .waiting })
        #expect(mesh.clearedNoiseSessions.count == 3)
    }

    @Test func oneTokenIsSettledAtATimeAndItsReceiptIsTheSameEveryTime() async throws {
        let id = try await ask()
        func receipts() -> [CashuNearbyMessage] { sent(.cashuReceipt, .receipt) }
        func rejected(_ reason: UInt8, id: String = id) -> CashuNearbyMessage { CashuNearbyMessage(id: id, status: 2, reason: reason) }

        try deliver(.cashuToken, .token, CashuNearbyMessage(id: "closed", text: "token-a"))
        #expect(await until { receipts().count == 3 })
        #expect(receipts().last == rejected(1, id: "closed"))
        try deliver(.cashuToken, .token, CashuNearbyMessage(id: id, text: "bad"))
        #expect(await until { receipts().count == 6 })
        #expect(receipts().last == rejected(3))
        try deliver(.cashuToken, .token, CashuNearbyMessage(id: id, text: "other"))
        #expect(await until { receipts().count == 9 })
        #expect(receipts().last == rejected(4) && calls.receivedTokens.isEmpty)
        // Not claimed by the mint: the request stays open.
        try deliver(.cashuToken, .token, CashuNearbyMessage(id: id, text: "spent"))
        #expect(await until { receipts().count == 12 })
        #expect(receipts().last == rejected(5) && nearby.receiving == .failed && nearby.hidden == nil)

        // While a swap runs: the same token again gets silence, another one "busy".
        try deliver(.cashuToken, .token, CashuNearbyMessage(id: id, text: "held"))
        #expect(await until { calls.receivedTokens == ["spent", "held"] })
        #expect(nearby.receiving == .settling)
        try deliver(.cashuToken, .token, CashuNearbyMessage(id: id, text: "held"))
        try deliver(.cashuToken, .token, CashuNearbyMessage(id: id, text: "token-b"))
        #expect(await until { receipts().count == 15 })
        #expect(receipts().last == rejected(2))

        swap.continuation.yield()
        let accepted = CashuNearbyMessage(id: id, status: 1, amount: 20)
        #expect(await until { receipts().count == 18 })
        #expect(receipts().last == accepted)
        // Paid: the request is closed and withdrawn, and the wallet screen is told.
        #expect(nearby.hidden == .closed && nearby.arrived?.words == "received 20 sat from alice")
        #expect(await until { mesh.cashuBroadcasts.filter { $0.type == .cashuPaymentCancel }.count == 3 })
        // The payer did not hear it and sends the token again: the same receipt, no second swap.
        try deliver(.cashuToken, .token, CashuNearbyMessage(id: id, text: "held"))
        #expect(await until { receipts().count == 21 })
        #expect(receipts().last == accepted && calls.receivedTokens == ["spent", "held"])
    }

    @Test func aDirectSelectGetsARequestMadeForThatPayerAndUsedOnce() async throws {
        var lines: [String] = []
        nearby.chatLine = { _, text in lines.append(text) }
        try deliver(.cashuSelect, .select, CashuNearbyMessage(id: "direct-1", direct: true))
        #expect(await until { !sent(.cashuOffer, .offer).isEmpty })
        let request = try #require(CashuNearbyRequest(sent(.cashuOffer, .offer)[0].text ?? ""))
        #expect(request.id == "direct-1" && request.amount == nil && request.mints == [Self.mint])
        #expect(request.noiseKey == mesh.noiseStaticPublicKeyData().hexEncodedString())
        #expect(mesh.cashuBroadcasts.isEmpty)

        // Someone else cannot pay into it, or ask for it.
        let other = PeerID(str: "ffeeddccbbaa0099")
        mesh.noiseSessionKeys[other] = Data(repeating: 9, count: 32)
        try deliver(.cashuToken, .token, CashuNearbyMessage(id: "direct-1", text: "token-a"), from: other)
        #expect(await until { sent(.cashuReceipt, .receipt, to: other).count == 3 })
        #expect(sent(.cashuReceipt, .receipt, to: other).last == CashuNearbyMessage(id: "direct-1", status: 2, reason: 1))

        try deliver(.cashuToken, .token, CashuNearbyMessage(id: "direct-1", text: "token-a"))
        #expect(await until { sent(.cashuReceipt, .receipt).count == 3 })
        #expect(sent(.cashuReceipt, .receipt).last == CashuNearbyMessage(id: "direct-1", status: 1, amount: 20))
        #expect(lines == ["✓ received 20 sat from alice"])
        try deliver(.cashuToken, .token, CashuNearbyMessage(id: "direct-1", text: "token-b"))
        #expect(await until { sent(.cashuReceipt, .receipt).count == 6 })
        #expect(sent(.cashuReceipt, .receipt).last == CashuNearbyMessage(id: "direct-1", status: 2, reason: 1))

        // A wallet that cannot reach its mint does not ask.
        nearby.wallet.reachable = { _ in false }
        try deliver(.cashuSelect, .select, CashuNearbyMessage(id: "direct-2", direct: true))
        #expect(await until { sent(.cashuReceipt, .receipt).count == 9 })
        #expect(sent(.cashuOffer, .offer).count == 1)
    }

    // MARK: - Payer

    /// A request as `peer` would broadcast it, listed.
    private func listed(id: String = "0f1e2d3c4b5a6978", amount: Int? = nil) throws -> (entry: CashuNearby.Entry, request: CashuNearbyRequest) {
        let request = CashuNearbyRequest(id: id, amount: amount, singleUse: true, mints: [Self.mint],
                                         noiseKey: peerKey.hexEncodedString(), signingKey: peerSigningKey.hexEncodedString())
        let body = try #require(CashuNearbyMessage(id: id, text: request.encoded).encode(.request))
        nearby.handleBroadcast(cancel: false, body, from: peer, name: "alice", noiseKey: peerKey, signingKey: peerSigningKey)
        return (try #require(nearby.list.first { $0.id == id }), request)
    }

    @Test func aBroadcastIsListedOnlyUnderTheKeysOfItsAnnounce() throws {
        let (entry, request) = try listed(amount: 21)
        #expect(entry.name == "alice" && entry.request == request && nearby.list.count == 1)
        let body = try #require(CashuNearbyMessage(id: "other", text: CashuNearbyRequest(
            id: "other", noiseKey: peerKey.hexEncodedString(), signingKey: peerSigningKey.hexEncodedString()).encoded).encode(.request))
        let stranger = PeerID(str: "ffeeddccbbaa0099")
        nearby.handleBroadcast(cancel: false, body, from: stranger, name: "mallory", noiseKey: Data(repeating: 1, count: 32), signingKey: peerSigningKey)
        nearby.handleBroadcast(cancel: false, body, from: stranger, name: "mallory", noiseKey: peerKey, signingKey: Data(repeating: 1, count: 32))
        #expect(nearby.list.count == 1)
        // Only its own peer withdraws a request.
        let cancel = try #require(CashuNearbyMessage(id: entry.id).encode(.cancel))
        nearby.handleBroadcast(cancel: true, cancel, from: stranger, name: "mallory", noiseKey: peerKey, signingKey: peerSigningKey)
        #expect(nearby.list.count == 1)
        nearby.handleBroadcast(cancel: true, cancel, from: peer, name: "alice", noiseKey: peerKey, signingKey: peerSigningKey)
        #expect(nearby.list.isEmpty)
    }

    @Test func anOfferCountsOnlyIfItIsBoundToTheSessionAndTheAnnounce() async throws {
        let (entry, request) = try listed()
        let payment = Task { await nearby.pay(entry) }
        // Choosing a receiver starts over a new session, and the select commits to a nonce it keeps to itself.
        #expect(await until { sent(.cashuSelect, .select).count == 1 })
        let commit = try #require(sent(.cashuSelect, .select)[0].sas)
        #expect(sent(.cashuSelect, .select)[0].id == entry.id && commit.count == 32 && mesh.clearedNoiseSessions == [peer])
        func offer(_ change: (inout CashuNearbyRequest) -> Void, id: String? = nil, from sender: PeerID? = nil, nonce: Data? = Data(repeating: 0x22, count: 32)) throws {
            var changed = request
            change(&changed)
            try deliver(.cashuOffer, .offer, CashuNearbyMessage(id: id ?? entry.id, text: changed.encoded, sas: nonce), from: sender)
        }
        try offer({ $0.id = "another" })
        try offer({ $0.id = "another" }, id: "another")
        try offer({ $0.noiseKey = Data(repeating: 9, count: 32).hexEncodedString() })
        try offer({ $0.signingKey = Data(repeating: 9, count: 32).hexEncodedString() })
        try offer({ $0.unit = "usd" })
        try offer({ _ in }, from: PeerID(str: "ffeeddccbbaa0099"))
        // An emoji check needs the receiver's nonce.
        try offer({ _ in }, nonce: nil)
        #expect(nearby.payment?.request == nil && nearby.payment?.phase == .connecting)
        // No answer: the same select is repeated, then asked over another new session.
        #expect(await until { mesh.clearedNoiseSessions.count >= 2 })
        #expect(sent(.cashuSelect, .select).count >= 3 && sent(.cashuSelect, .select).allSatisfy { $0.sas == commit })

        try offer({ _ in })
        #expect(await until { nearby.payment?.phase == .checking })
        #expect(nearby.payment?.request == request)
        // `started` reveals the nonce of the commitment, and the emojis are made of both nonces.
        #expect(await until { sent(.cashuVerify, .verify).count >= 2 })
        #expect(sent(.cashuVerify, .verify).allSatisfy { $0.status == CashuNearbyMessage.started })
        let revealed = try #require(sent(.cashuVerify, .verify)[0].sas)
        #expect(CashuNearbyEmoji.commitment(handshakeHash: hash, id: entry.id, payerNonce: revealed) == commit)
        #expect(nearby.payment?.emojis == CashuNearbyEmoji.code(handshakeHash: hash, id: entry.id, payerNonce: revealed, receiverNonce: receiverNonce))
        // The receiver cannot change its nonce on that session.
        try offer({ _ in }, nonce: Data(repeating: 0x33, count: 32))
        #expect(nearby.payment?.emojis == CashuNearbyEmoji.code(handshakeHash: hash, id: entry.id, payerNonce: revealed, receiverNonce: receiverNonce))

        // A new handshake while checking: the check starts over with a new nonce, and the emojis wait for the new offer.
        let other = Data(repeating: 0xFF, count: 32)
        mesh.handshakeHashes[peer] = other
        #expect(await until { sent(.cashuSelect, .select).last?.sas != commit && nearby.payment?.emojis.isEmpty == true })
        nearby.answerCheck(match: true)
        #expect(nearby.payment?.phase == .checking)
        try offer({ _ in }, nonce: Data(repeating: 0x33, count: 32))
        #expect(await until { nearby.payment?.emojis.isEmpty == false })
        let again = try #require(sent(.cashuVerify, .verify).last?.sas)
        #expect(again != revealed && CashuNearbyEmoji.commitment(handshakeHash: other, id: entry.id, payerNonce: again) == sent(.cashuSelect, .select).last?.sas)
        #expect(nearby.payment?.emojis == CashuNearbyEmoji.code(handshakeHash: other, id: entry.id, payerNonce: again, receiverNonce: Data(repeating: 0x33, count: 32)))

        nearby.answerCheck(match: true)
        #expect(await until { nearby.payment?.phase == .amount })
        #expect(sent(.cashuVerify, .verify).contains { $0.status == CashuNearbyMessage.matched })
        nearby.confirm(amount: 21)
        #expect(await until { sent(.cashuToken, .token) == [CashuNearbyMessage(id: entry.id, text: "token-21")] })
        // A late "stopped" after the token left changes nothing.
        try deliver(.cashuVerify, .verify, CashuNearbyMessage(id: entry.id, status: CashuNearbyMessage.stopped))
        try deliver(.cashuReceipt, .receipt, CashuNearbyMessage(id: entry.id, status: 1, amount: 20))
        let outcome = await payment.value
        #expect(outcome == CashuNearby.Outcome(result: .paid, amount: 21))
        #expect(outcome.words("alice") == "paid 21 sat to alice")
        #expect(outcome.debugLine == "nearby pay result=paid amount=21 takenBack=false")
        #expect(nearby.payment == nil && nearby.list.isEmpty && calls.takenBackTokens.isEmpty)
    }

    @Test func aRejectedTokenIsTakenBackAndASilentReceiverLeavesItUnconfirmed() async throws {
        let (entry, request) = try listed(amount: 21)
        func pay(match: Bool = true) async throws -> Task<CashuNearby.Outcome, Never> {
            let payment = Task { await nearby.pay(entry) }
            #expect(await until { nearby.payment?.phase == .connecting })
            try deliver(.cashuOffer, .offer, CashuNearbyMessage(id: entry.id, text: request.encoded, sas: receiverNonce))
            #expect(await until { nearby.payment?.phase == .checking && nearby.payment?.emojis.isEmpty == false })
            nearby.answerCheck(match: match)
            return payment
        }

        var payment = try await pay()
        #expect(await until { nearby.payment?.phase == .amount })
        nearby.confirm(amount: 21)
        #expect(await until { !sent(.cashuToken, .token).isEmpty })
        try deliver(.cashuReceipt, .receipt, CashuNearbyMessage(id: entry.id, status: 2, reason: 5))
        var outcome = await payment.value
        #expect(outcome == CashuNearby.Outcome(result: .rejected(5), amount: 21, takenBack: "true"))
        #expect(outcome.words("alice") == "alice could not claim the payment. The ecash is back in your wallet.")
        #expect(calls.takenBackTokens == ["token-21"])

        // No receipt: the token is repeated, then the payment is left as sent.
        nearby.timing.receipt = 2 // long enough for a repeat on a busy test machine
        payment = try await pay()
        #expect(await until { nearby.payment?.phase == .amount })
        nearby.confirm(amount: 21)
        outcome = await payment.value
        #expect(outcome == CashuNearby.Outcome(result: .unconfirmed, amount: 21))
        #expect(outcome.words("alice") == "sent 21 sat to alice, not confirmed yet")
        #expect(sent(.cashuToken, .token).count >= 3 && calls.takenBackTokens == ["token-21"])
        nearby.timing.receipt = 60
        // The receiver's "rejected" arrives after all: the token comes back.
        try deliver(.cashuReceipt, .receipt, CashuNearbyMessage(id: entry.id, status: 2, reason: 5))
        #expect(await until { calls.takenBackTokens == ["token-21", "token-21"] })

        // The emojis differ: nothing is made, the receiver is told and the session goes.
        let cleared = mesh.clearedNoiseSessions.count
        payment = try await pay(match: false)
        #expect(await payment.value == CashuNearby.Outcome(result: .stopped(byMe: true)))
        #expect(await until { mesh.clearedNoiseSessions.count == cleared + 2 })
        #expect(sent(.cashuVerify, .verify).filter { $0.status == CashuNearbyMessage.stopped }.count == 3)

        // The receiver says they differ.
        payment = Task { await nearby.pay(entry) }
        #expect(await until { nearby.payment?.phase == .connecting })
        try deliver(.cashuOffer, .offer, CashuNearbyMessage(id: entry.id, text: request.encoded, sas: receiverNonce))
        #expect(await until { nearby.payment?.phase == .checking })
        try deliver(.cashuVerify, .verify, CashuNearbyMessage(id: entry.id, status: CashuNearbyMessage.stopped))
        outcome = await payment.value
        #expect(outcome == CashuNearby.Outcome(result: .stopped(byMe: false)))
        #expect(outcome.words("alice") == "They said the emojis didn't match. Nothing was sent.")

        // The receiver closes its request during the check: nothing is made.
        payment = Task { await nearby.pay(entry) }
        #expect(await until { nearby.payment?.phase == .connecting })
        try deliver(.cashuOffer, .offer, CashuNearbyMessage(id: entry.id, text: request.encoded, sas: receiverNonce))
        #expect(await until { nearby.payment?.phase == .checking })
        nearby.handleBroadcast(cancel: true, try #require(CashuNearbyMessage(id: entry.id).encode(.cancel)), from: peer, name: "alice",
                               noiseKey: peerKey, signingKey: peerSigningKey)
        outcome = await payment.value
        #expect(outcome == CashuNearby.Outcome(result: .rejected(1)))
        #expect(outcome.words("alice") == "Could not connect to alice. Is their request still open?")
        #expect(sent(.cashuToken, .token).count >= 3 && calls.takenBackTokens == ["token-21", "token-21"])
    }

    @Test func aReceiverThatWentQuietIsAskedAgainBeforeTheTokenLeaves() async throws {
        let (entry, request) = try listed(amount: 21)
        nearby.timing.quiet = 0
        let payment = Task { await nearby.pay(entry) }
        #expect(await until { nearby.payment?.phase == .connecting })
        let offer = CashuNearbyMessage(id: entry.id, text: request.encoded, sas: receiverNonce)
        try deliver(.cashuOffer, .offer, offer)
        #expect(await until { nearby.payment?.emojis.isEmpty == false })
        nearby.answerCheck(match: true)
        #expect(await until { nearby.payment?.phase == .amount })
        let selects = sent(.cashuSelect, .select).count
        nearby.confirm(amount: 21)
        // The same select again, and no token before its offer.
        #expect(await until { sent(.cashuSelect, .select).count > selects })
        #expect(Set(sent(.cashuSelect, .select).map(\.sas)).count == 1 && sent(.cashuToken, .token).isEmpty)
        // Another nonce on the same session is not an answer.
        try deliver(.cashuOffer, .offer, CashuNearbyMessage(id: entry.id, text: request.encoded, sas: payerNonce))
        #expect(await until { sent(.cashuSelect, .select).count > selects + 1 } && sent(.cashuToken, .token).isEmpty)
        try deliver(.cashuOffer, .offer, offer)
        #expect(await until { !sent(.cashuToken, .token).isEmpty })
        try deliver(.cashuReceipt, .receipt, CashuNearbyMessage(id: entry.id, status: 1, amount: 20))
        #expect(await payment.value == CashuNearby.Outcome(result: .paid, amount: 21))
    }

    @Test func aPaymentFromAChatAsksForItsOwnRequestAndSkipsTheCheck() async throws {
        let payment = Task { await nearby.pay(21, to: peer) }
        #expect(await until { !sent(.cashuSelect, .select).isEmpty })
        let select = sent(.cashuSelect, .select)[0]
        #expect(select.direct && select.id.count == 16)
        let request = CashuNearbyRequest(id: select.id, singleUse: true, mints: ["https://elsewhere.example"],
                                         noiseKey: peerKey.hexEncodedString(), signingKey: peerSigningKey.hexEncodedString())
        try deliver(.cashuOffer, .offer, CashuNearbyMessage(id: select.id, text: request.encoded))
        let outcome = await payment.value
        #expect(outcome.result == .failed("alice takes ecash from elsewhere.example. Your wallet has none of these mints."))
        #expect(sent(.cashuVerify, .verify).isEmpty && sent(.cashuToken, .token).isEmpty)

        // The receiver has no request for us: nothing is made.
        let second = Task { await nearby.pay(21, to: peer) }
        #expect(await until { sent(.cashuSelect, .select).count >= 2 })
        let id = try #require(sent(.cashuSelect, .select).last?.id)
        try deliver(.cashuReceipt, .receipt, CashuNearbyMessage(id: id, status: 2, reason: 1))
        let refused = await second.value
        #expect(refused == CashuNearby.Outcome(result: .rejected(1)))
        #expect(refused.words("alice") == "Could not connect to alice. Is their request still open?")
        #expect(refused.debugLine == "nearby pay result=rejected:1 amount=0 takenBack=false")
    }
}
